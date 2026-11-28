using Test, Diff3D

# Deep-debug wave 2: the exported WebGL viewer against three.js r186. Nothing in Julia parses
# the viewer, so each test pins the corrected source and, where node is installed, runs the
# viewer's own functions (or its GLSL transcribed to JavaScript) and compares them with
# three.js r186 numbers or with Diff3D's Julia implementation. The pixel values cited beside
# the expectations were read from headless Chromium (SwiftShader) rendering the exported page
# and a three.js r186 page of the same scene.

_ddv_viewer_html() = Diff3D._webgl_html("{\"cases\":[]}", "deepdebug-viewer")

# The exported page for `cases`, as save_webgl_html writes it.
function _ddv_page(cases)
    mktempdir() do dir
        path = joinpath(dir, "page.html")
        save_webgl_html(path, cases; chrome=false)
        return read(path, String)
    end
end

# The top-level viewer function `name`: its one line, or through the line that closes it at
# the viewer's two-space indentation.
function _ddv_function(html::AbstractString, name::AbstractString)
    lines = split(html, '\n')
    first = findfirst(line -> startswith(line, "  function $name("), lines)
    first === nothing && error("viewer function $name not found")
    endswith(rstrip(lines[first]), "}") && return String(lines[first])
    last = findnext(==("  }"), lines, first + 1)
    last === nothing && error("viewer function $name is not closed")
    return join(lines[first:last], "\n")
end

_ddv_has_function(html::AbstractString, name::AbstractString) =
    any(line -> startswith(line, "  function $name("), split(html, '\n'))

# Runs `body` (JavaScript printing one JSON value) under node after `prelude` and the named
# viewer functions; nothing when node is not installed.
function _ddv_node_json(html::AbstractString, names, body::AbstractString; prelude::AbstractString="")
    node = Sys.which("node")
    node === nothing && return nothing
    path = tempname() * ".js"
    try
        write(path, prelude * "\n" * join((_ddv_function(html, n) for n in names), "\n") * "\n" * body)
        return Diff3D._json_parse(read(`$node $path`, String))
    finally
        rm(path; force=true)
    end
end

@testset "exported background clears in the output colour space" begin
    html = _ddv_viewer_html()
    # three.js WebGLBackground.setClear (:239-243) converts scene.background to the output
    # colour space (getUnlitUniformColorSpace, UniformsUtils.js:128-136) with
    # ColorManagement.LinearToSRGB (:211-215); the clear colour is never tone-mapped.
    @test _ddv_has_function(html, "backgroundClearColor")
    @test !occursin("gl.clearColor(active.background[0]", html)
    @test count("gl.clearColor(bg[0],bg[1],bg[2],1)", html) == 2
    if _ddv_has_function(html, "backgroundClearColor")
        r = _ddv_node_json(html, ["linearToSrgb", "backgroundClearColor"], """
            const out={};
            out.srgb=backgroundClearColor({background:[0.1,0.2,0.3],outputColorSpaceMode:1,toneMappingMode:3});
            out.linear=backgroundClearColor({background:[0.1,0.2,0.3],outputColorSpaceMode:0});
            out.dark=backgroundClearColor({background:[0.002,0,1],outputColorSpaceMode:1});
            console.log(JSON.stringify(out));""")
        if r !== nothing
            # three.js r186 in headless Chromium clears Color(0.1,0.2,0.3) to (89,124,149)
            # under SRGBColorSpace, as render! + output_pass(:srgb) does; before the fix the
            # export showed the raw (26,51,77). ACES tone mapping does not touch it.
            @test round.(Int, 255 .* r["srgb"]) == [89, 124, 149]
            @test r["srgb"] ≈ [linear_to_srgb(0.1), linear_to_srgb(0.2), linear_to_srgb(0.3)] atol=2e-4
            # LinearSRGBColorSpace output keeps the working-space values.
            @test r["linear"] == [0.1, 0.2, 0.3]
            # Below 0.0031308 LinearToSRGB is the linear segment 12.92 c.
            @test r["dark"][1] ≈ 0.002 * 12.92
            @test r["dark"][3] ≈ 1.0
        end
    end
end

# The GLSL between `start` and the first `stop` after it in the mesh fragment shader.
function _ddv_shader_branch(html::AbstractString, start::AbstractString, stop::AbstractString="return; }")
    a = findfirst(start, html)
    a === nothing && error("shader branch $start not found")
    b = findnext(stop, html, last(a))
    return html[first(a):last(b)]
end

@testset "exported MeshNormalMaterial writes unencoded, unfogged view-space normals" begin
    html = _ddv_viewer_html()
    branch = _ddv_shader_branch(html, "if(uMaterialMode==1){")
    # meshnormal.glsl.js fragment: gl_FragColor = vec4(normalize(normal)*0.5+0.5, opacity) with
    # the view-space normal of normal_fragment_begin, and no fog_fragment or
    # colorspace_fragment include. Headless Chromium, camera on +X looking at a unit sphere:
    # three.js r186 (69,127,241) at canvas (130,200); the export showed (249,187,222) (sRGB of
    # the world normal) before, and matches three.js within 1/255 now, as it does for an
    # oblique camera, flat shading, a red FogExp2 (three.js ignores it) and both sides of a
    # rotated double-sided or back-sided plane. A zero normal (a singular skin, the
    # skin_normals_singular fixture) keeps packing to 0.5 grey through safeNormal.
    @test occursin("vec3 vn=safeNormal(uViewNormalMat*n); gl_FragColor=vec4(vn*.5+.5,uOpacity)", branch)
    @test !occursin("outputColor", branch)
    @test !occursin("uFogColor", branch)
    @test !occursin("fogFactor", branch)
end

@testset "exported MeshDepthMaterial keeps its packed alpha" begin
    html = _ddv_viewer_html()
    branch = _ddv_shader_branch(html, "if(uMaterialMode==2){")
    # depth.glsl.js:57-80 writes the packing as is: RGBADepthPacking stores a depth byte in
    # alpha (packDepthToRGBA, packing.glsl.js:21-31), RGB and RG packings alpha 1, and only
    # BasicDepthPacking the opacity. The viewer overwrote alpha with the map-scaled opacity:
    # a unit sphere at distance 4 read (248,105,114,255) where three.js r186 reads
    # (248,105,113,0).
    @test occursin("gl_FragColor=depthColor(vViewZ); return; }", branch)
    @test !occursin("dc.a=", branch)
    # The alpha test still sees opacity x map alpha x alpha map (alphatest_fragment).
    @test occursin("if(depthAlpha<uAlphaTest) discard;", branch)
    @test occursin("return vec4(vec3(1.0-d),uOpacity);", html)
end

@testset "exported fog blends in the output colour space with the encoded fog colour" begin
    html = _ddv_viewer_html()
    # fog_fragment follows tonemapping_fragment and colorspace_fragment in every ShaderLib
    # shader that has fog (meshbasic.glsl.js:109-111, meshlambert.glsl.js:119-121,
    # meshphong.glsl.js:121-123, meshphysical.glsl.js:221-223, meshtoon.glsl.js:111-113,
    # meshmatcap.glsl.js:105-107, linedashed.glsl.js:70-72, points.glsl.js:81-83,
    # sprite.glsl.js:74-76): the mesh, line, point and sprite fragment shaders each define it.
    fog_output = "vec3 fogOutput(vec3 c,float d){ return mix(outputColor(toneMap(c)),uFogColor,fogFactor(d)); }"
    @test count(fog_output, html) == 4
    @test !occursin("uFogColor,fogFactor(viewDistance)); gl_FragColor=vec4(outputColor", html)
    @test !occursin("uFogColor,fogFactor(max(-vViewZ,0.0))); gl_FragColor=vec4(outputColor", html)
    for call in ("gl_FragColor=vec4(fogOutput(mc,viewDistance),matcapAlpha);",
                 "gl_FragColor=vec4(fogOutput(bc,viewDistance),outAlpha);",
                 "gl_FragColor=vec4(fogOutput(c,max(-vViewZ,0.0)),outAlpha); }",
                 "gl_FragColor=vec4(fogOutput(uColor*vColor,max(-vViewZ,0.0)),uOpacity); }",
                 "gl_FragColor=vec4(fogOutput(uColor*vColor*tex.rgb,max(-vViewZ,0.0)),outAlpha); }",
                 "gl_FragColor=vec4(fogOutput(base,max(-vViewZ,0.0)),outAlpha); }")
        @test occursin(call, html)
    end
    # NoToneMapping is not a clamp in three.js (WebGLProgram.js:774 defines TONE_MAPPING only
    # for other modes), so an over-bright colour reaches fog unclamped.
    @test count("vec3 toneMap(vec3 c){ c=max(c,vec3(0.0)); if(uToneMapping==0) return c;", html) == 4
    if _ddv_has_function(html, "fog")
        r = _ddv_node_json(html, ["linearToSrgb", "fog"], """
            const out={};
            out.srgb=fog({fog:{type:"exp2",color:[0.6,0.6,0.6],density:0.15},outputColorSpaceMode:1});
            out.linear=fog({fog:{type:"linear",color:[0.2,0.3,0.9],near:2.5,far:5},outputColorSpaceMode:0});
            out.none=fog({outputColorSpaceMode:1});
            console.log(JSON.stringify(out));""")
        if r !== nothing
            # WebGLMaterials.js:27 uploads fog.color through getRGB(..., getUnlitUniformColorSpace),
            # i.e. LinearToSRGB(0.6)=0.7979 (ColorManagement.js:211-215) for an sRGB canvas.
            @test r["srgb"]["color"] ≈ fill(linear_to_srgb(0.6), 3) atol=2e-4
            @test r["srgb"]["type"] == 2 && r["srgb"]["density"] == 0.15
            @test r["linear"]["color"] == [0.2, 0.3, 0.9]
            @test r["linear"]["type"] == 1 && r["linear"]["near"] == 2.5 && r["linear"]["far"] == 5
            @test r["none"]["type"] == 0
        end
    end
end

@testset "exported MeshToonMaterial without gradient steps uses three.js's two-tone gradient" begin
    html = _ddv_viewer_html()
    # getGradientIrradiance (gradientmap_pars_fragment.glsl.js): without a gradient map,
    # coord = dotNL*0.5+0.5, fw = fwidth(coord)*0.5, mix(0.7, 1.0, smoothstep(0.7-fw, 0.7+fw, coord)).
    @test occursin("if(uToonSteps<0.5){ float fw=fwidth(coord)*0.5; return mix(0.7,1.0,smoothstep(0.7-fw,0.7+fw,coord)); }", html)
    # A gradient map is still sampled at dotNL*0.5+0.5, and a positive step count keeps
    # Diff3D's ceil banding.
    @test occursin("if(uUseGradientMap>0.5) return texture2D(uGradientMap,vec2(clamp(d*.5+.5,0.0,1.0),0.0)).r;", html)
    @test occursin("return ceil(clamp(max(d,0.0),0.0,1.0)*uToonSteps)/uToonSteps; }", html)
    # `gradient_steps` of nothing or 0 (no explicit step request) selects the three.js default:
    # a unit sphere lit by DirectionalLight(intensity 2) from (1,1,1) then matches three.js r186
    # MeshToonMaterial exactly at all 289 samples of a 17x17 grid in headless Chromium, where
    # the three-band export differed by up to 107/255 ((64,55,44) against (171,150,125)).
    @test Diff3D._web_material_toon_steps((gradient_steps=nothing,)) == 0.0
    @test Diff3D._web_material_toon_steps((gradient_steps=0,)) == 0.0
    @test Diff3D._web_material_toon_steps((gradient_steps=4,)) == 4.0
    @test Diff3D._web_material_toon_steps(MeshToonMaterial(gradient_steps=2)) == 2.0
    @test Diff3D._web_material_toon_steps(MeshLambertMaterial()) == 3.0
end

@testset "exported skeletons compute each bone world matrix once" begin
    # A 120-bone chain: each bone's exported world and parent matrices must equal
    # compute_world_matrix bit for bit (the JSON writes the shortest round-trip form), while the
    # memo holds one entry per bone, so the skeleton costs one local-matrix product per bone
    # rather than one root walk per bone (RP-5; three.js updateMatrixWorld is one traversal).
    nb = 120
    bones = [Bone() for _ in 1:nb]
    for i in 2:nb
        add!(bones[i-1], bones[i])
        bones[i].position = Vec3(0.0, 0.01, 0.0)
        bones[i].rotation = Euler(0.001i, 0.0, 0.002)
        bones[i].scale = Vec3(1.0 + 1e-3i, 1.0, 1.0)
    end
    root = Group(); root.position = Vec3(0.5, -0.25, 1.0); add!(root, bones[1])
    worlds = IdDict{Diff3D.AbstractObject3D,Mat4{Float64}}()
    @test Diff3D._web_memo_world_matrix!(worlds, bones[end]) === compute_world_matrix(bones[end])
    @test length(worlds) == nb + 1
    @test all(b -> worlds[b] === compute_world_matrix(b), bones)
    geo = BoxGeometry(width=0.2, height=0.2, depth=0.2)
    skin = SkinnedMesh(geo, MeshStandardMaterial(),
                       Skeleton(bones, [mat4_inverse(compute_world_matrix(b)) for b in bones]),
                       fill((1, nb, 1, 1), geo.n_vertices), fill((0.5, 0.5, 0.0, 0.0), geo.n_vertices))
    io = IOBuffer()
    Diff3D._web_write_skin_json(io, skin, geo, Diff3D._web_num_buffer())
    parsed = Diff3D._json_parse("{" * String(take!(io)) * "}")
    exported = parsed["skin"]["bones"]
    @test length(exported) == nb
    @test all(i -> Float64.(exported[i]["matrix"]) == collect(compute_world_matrix(bones[i]).e), 1:nb)
    @test all(i -> Float64.(exported[i]["parentMatrix"]) ==
                   collect(compute_world_matrix(get_parent(bones[i])).e), 1:nb)
end
