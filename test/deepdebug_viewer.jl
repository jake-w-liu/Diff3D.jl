using Test, Diff3D

# Deep-debug wave 2: the exported WebGL viewer against three.js r186. Nothing in Julia parses
# the viewer, so each test pins the corrected source and, where node is installed, runs the
# viewer's own functions (or its GLSL transcribed to JavaScript) and compares them with
# three.js r186 numbers or with Diff3D's Julia implementation. The pixel values cited beside
# the expectations were read from headless Chromium (SwiftShader) rendering the exported page
# and a three.js r186 page of the same scene.

# Every optional viewer group on, as an export that uses each feature gets it.
const _DDV_ALL_FEATURES = (light_probes=true, shadow_settings=true, camera_offsets=true,
                           srgb_textures=true, dfg_lut=true)
_ddv_viewer_html(; viewer_features=_DDV_ALL_FEATURES) =
    Diff3D._webgl_html("{\"cases\":[]}", "deepdebug-viewer"; viewer_features)

# The exported page for `cases`, as save_webgl_html writes it.
function _ddv_page(cases)
    mktempdir() do dir
        path = joinpath(dir, "page.html")
        save_webgl_html(path, cases; chrome=false)
        return read(path, String)
    end
end

@testset "The viewer enables stencil only for materials that use it" begin
    scene = Scene()
    mesh = Mesh(BoxGeometry(), MeshBasicMaterial(stencil_func=:never))
    add!(scene, mesh)
    cases = [WebGLExportCase("stencil", "Stencil", "", scene)]
    @test !Diff3D._web_cases_viewer_features(cases).stencil
    plain = _ddv_page(cases)
    @test !occursin("stencil:true", plain)
    @test !occursin("\"stencil\":", plain)

    mesh.material = MeshBasicMaterial(transparent=true, blending=:additive, alpha_to_coverage=true,
                                      stencil_write=true, stencil_func=:greater,
                                      stencil_ref=0xa5, stencil_func_mask=0xf0,
                                      stencil_write_mask=0x0f, stencil_fail=:zero,
                                      stencil_z_fail=:decrement_wrap, stencil_z_pass=:invert)
    scene.background = Texture(zeros(1, 1, 3); colorspace=:linear)
    @test Diff3D._web_cases_viewer_features(cases).stencil
    @test Diff3D._web_node_has_material_state(scene)
    io = IOBuffer()
    Diff3D._web_write_data_json(io, cases)
    data = String(take!(io))
    @test Diff3D._web_data_viewer_features(data).stencil
    stencil = only(only(Diff3D._json_parse(data)["cases"])["objects"])["materialState"]["stencil"]
    @test stencil == Dict("writeMask" => 15, "func" => 0x0204, "ref" => 165,
                          "funcMask" => 240, "fail" => 0, "zFail" => 0x8508,
                          "zPass" => 0x150a)
    page = _ddv_page(cases)
    for (needle, replacement) in Diff3D._WEB_STENCIL_REWRITES
        @test count(needle, plain) == 1
        @test occursin(replacement, page)
    end
    @test count("gl.STENCIL_BUFFER_BIT", page) == 2
end

@testset "Only sharp sRGB cube backgrounds select native color cube uploads" begin
    srgb = Texture(fill(0.5, 4, 4, 3); colorspace=:srgb)
    linear = Texture(fill(0.5, 4, 4, 3); colorspace=:linear)
    cube = CubeTexture(ntuple(_ -> srgb, 6))
    raw = add!(Scene(), Mesh(PlaneGeometry(), MeshBasicMaterial(envmap=cube)))
    for (scene, needs_color_upload) in (
            (Scene(background=cube), true),
            (Scene(background=CubeTexture(ntuple(_ -> linear, 6))), false),
            (Scene(background=cube, background_blurriness=0.5), false),
            (raw, false))
        cases = [WebGLExportCase("cube", "Cube", "", scene)]
        @test Diff3D._web_cases_viewer_features(cases).srgb_cube_background == needs_color_upload
        io = IOBuffer()
        Diff3D._web_write_data_json(io, cases)
        data = String(take!(io))
        @test Diff3D._web_data_viewer_features(data).srgb_cube_background == needs_color_upload
        html = _ddv_page(cases)
        @test occursin("function makeCubeTexture(env,colors=false)", html) == needs_color_upload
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

function _ddv_probe_scene(probes...)
    scene = Scene()
    add!(scene, Mesh(SphereGeometry(radius=1.0), MeshLambertMaterial()))
    foreach(p -> add!(scene, p), probes)
    return scene
end

@testset "exported LightProbe lights the mesh with its order-1 and SH9 terms" begin
    sh = ntuple(j -> Color3(0.05j, -0.02j, 0.01j), 9)
    page = _ddv_page([WebGLExportCase("probe", "Probe", "", _ddv_probe_scene(LightProbe(sh=sh, intensity=1.3)))])
    # lights_fragment_begin.glsl.js:110 adds getLightProbeIrradiance to the ambient irradiance
    # of every lit material; the viewer's 2.0 probe line was never reached (it rewrote text the
    # mesh shader no longer had), so probes were dropped.
    @test occursin("vec3 irradiance=uAmbientColor+lightMapIrradiance+probeIrradiance(n);", page)
    @test !occursin("vec3 diffuse=uAmbientColor; diffuse+=max(uProbeCoeff[0]", page)
    # shGetIrradianceAt (lights_pars_begin.glsl.js:42-60): the three.js SH9 weights.
    @test occursin("uProbeSH[0]*0.886227+uProbeSH[1]*(2.0*0.511664*n.y)", page)
    @test occursin("uProbeSH[6]*(0.743125*n.z*n.z-0.247708)", page)
    @test occursin("uProbeSH[8]*(0.429043*(n.x*n.x-n.y*n.y))", page)
    # The SH9 coefficients reach the page instead of being refused.
    n = Diff3D._js_num
    @test occursin("\"sh\":[[$(n(0.05)),$(n(-0.02)),$(n(0.01))],[$(n(0.1)),$(n(-0.04)),$(n(0.02))]", page)
    # A probe whose order-1 term is non-negative for every normal (|(x,y,z)| <= DC) sums
    # unclamped; render! clamps each probe on its own (shading.jl _fill_color).
    @test Diff3D._web_light_probe_order1_nonnegative(LightProbe(Color3(0.2, 0.2, 0.2)))
    @test !Diff3D._web_light_probe_order1_nonnegative(LightProbe(
        coeffs=(Color3(0.3, 0.3, 0.3), Color3(0.5, 0.0, 0.0), Color3(0.0, 0.0, 0.0), Color3(0.0, 0.0, 0.0))))
    signed = LightProbe(coeffs=(Color3(0.3, 0.25, 0.2), Color3(0.5, 0.0, 0.1),
                                Color3(0.0, 0.4, 0.0), Color3(0.1, 0.0, -0.45)))
    one = _ddv_page([WebGLExportCase("one", "One", "", _ddv_probe_scene(signed, LightProbe(Color3(0.2, 0.2, 0.2))))])
    @test occursin("const int MAX_PROBE=1;", one) && occursin("const MAX_PROBE=1;", one)
    # Each probe that can go negative gets its own clamp, so two of them export with two slots.
    two = _ddv_page([WebGLExportCase("two", "Two", "", _ddv_probe_scene(signed, LightProbe(coeffs=signed.coeffs)))])
    @test occursin("const int MAX_PROBE=2;", two) && occursin("const MAX_PROBE=2;", two)
    @test occursin("for(int i=0;i<MAX_PROBE;i++){ if(i>=uProbeCount) break; o1+=max(uProbeSigned[4*i]+uProbeSigned[4*i+1]*n.x+uProbeSigned[4*i+2]*n.y+uProbeSigned[4*i+3]*n.z,vec3(0.0)); }", two)
    @test Diff3D._web_light_caps([WebGLExportCase("two", "Two", "", _ddv_probe_scene(signed, LightProbe(coeffs=signed.coeffs), LightProbe(Color3(0.2, 0.2, 0.2))))]).probe == 2
    # Headless Chromium against three.js r186 (SH9 probe, intensity 1.3, sphere, sRGB output):
    # MeshLambert and MeshPhong match at every sampled pixel, MeshStandard within 2/255.
    # Before, SH9 was refused and an order-1 probe was dropped: the probe-lit sphere read 0
    # where render! gives 137/255; the export now matches render! within 3/255.
end

function _ddv_shadow_scene(light)
    scene = Scene()
    floor = Mesh(BoxGeometry(width=4.0, height=0.2, depth=4.0), MeshLambertMaterial(); receive_shadow=true)
    box = Mesh(BoxGeometry(width=1.0, height=1.0, depth=1.0), MeshLambertMaterial(); cast_shadow=true)
    box.position = Vec3(0.0, 1.0, 0.0)
    add!(scene, floor); add!(scene, box); add!(scene, light)
    return scene
end

@testset "exported shadows honour shadow_intensity and shadow_normal_bias" begin
    for Light in (DirectionalLight, PointLight, SpotLight)
        light = Light(position=Vec3(0.5, 3.0, 0.2), cast_shadow=true,
                      shadow_intensity=0.4, shadow_normal_bias=0.25)
        page = _ddv_page([WebGLExportCase("shadow", "Shadow", "", _ddv_shadow_scene(light))])
        @test occursin("\"intensity\":" * Diff3D._js_num(0.4) * ",\"normalBias\":0.25", page)
    end
    # shadowmap_pars_fragment.glsl.js getShadow returns mix(1.0, shadow, shadowIntensity);
    # shadowmap_vertex.glsl.js offsets the lookup position by normal * normalBias.
    set = _ddv_page([WebGLExportCase("shadow", "Shadow", "", _ddv_shadow_scene(
        SpotLight(position=Vec3(0.5, 3.0, 0.2), cast_shadow=true, shadow_normal_bias=0.1)))])
    for page in (set, _ddv_viewer_html())
        @test occursin("vec3 q=p+gShadowN*uShadowNormalBias[0]; sh*=mix(1.0,uShadowMode[0]==1?pointShadowSample0(q):shadowSample0(q),uShadowIntensity[0]);", page)
        @test occursin("uniform1fv(p,\"uShadowIntensity[0]\",su.intensity);", page)
        @test occursin("gShadowN=n; vec3 irradiance=", page)
    end
    # Default settings write neither field, and the page keeps the shadow code without them.
    plain = _ddv_page([WebGLExportCase("shadow", "Shadow", "", _ddv_shadow_scene(
        DirectionalLight(position=Vec3(0.5, 3.0, 0.2), cast_shadow=true)))])
    @test !occursin("\"normalBias\":", plain)
    @test !occursin("uShadowNormalBias", plain) && !occursin("uShadowIntensity", plain)
    @test !occursin("gShadowN", plain)
    @test occursin("sh*=uShadowMode[0]==1?pointShadowSample0(p):shadowSample0(p);", plain)
    # Headless Chromium against three.js r186 (BasicShadowMap, 484 sampled pixels): at the
    # pixels where the default-setting shadows of the two agree, shadow intensity 0.4
    # (directional) and 0.6 (spot) match at every pixel, and a normal bias of 0.2-0.25 leaves
    # at most 2 pixels apart, on the shadow edge. The export refused both settings before.
end

# The viewer's M4 perspective and orthographic builders, for running its projection code.
function _ddv_m4_prelude(html::AbstractString)
    lines = split(html, '\n')
    pick(prefix) = strip(lines[findfirst(l -> startswith(l, "    $prefix("), lines)])
    return "const M4={" * pick("perspective") * "\n" * pick("orthographic") * "};"
end

@testset "exported off-axis cameras project as projection_matrix" begin
    persp = PerspectiveCamera(fov=0.8, aspect=1.25, near=0.1, far=100.0)
    persp.film_offset = -3.0; persp.zoom = 1.3
    set_view_offset!(persp, 1000.0, 600.0, 300.0, 50.0, 500.0, 500.0)
    ortho = OrthographicCamera(left=-2.0, right=2.0, bottom=-1.5, top=2.5, near=0.1, far=100.0)
    ortho.zoom = 1.25
    set_view_offset!(ortho, 800.0, 800.0, 100.0, 250.0, 400.0, 400.0)
    stereo = StereoCamera(eye_sep=0.4)
    base = PerspectiveCamera(fov=0.8, aspect=1.0, near=0.1, far=100.0); base.focus = 6.0
    stereo_update!(stereo, base)
    # The refusals are gone: each camera exports.
    page = _ddv_page([WebGLExportCase("p", "P", "", Scene(); camera=persp),
                      WebGLExportCase("o", "O", "", Scene(); camera=ortho),
                      WebGLExportCase("l", "L", "", Scene(); camera=stereo.cameraL)])
    @test occursin("\"viewOffset\":[1000,600,300,50,500,500]", page)
    @test occursin("\"viewOffset\":[800,800,100,250,400,400]", page)
    @test occursin("\"filmOffset\":-3", page)
    # PerspectiveCamera.updateProjectionMatrix (PerspectiveCamera.js:366-393) and
    # OrthographicCamera.updateProjectionMatrix (OrthographicCamera.js:195-223), as the
    # viewer's offAxisPerspective / viewOffsetOrthographic compute them, against Julia.
    cams = [persp, stereo.cameraL, stereo.cameraR]
    js_cams = join(["{fov:$(c.fov),aspect:$(c.aspect),zoom:$(c.zoom),near:$(c.near),far:$(c.far),filmOffset:$(c.film_offset),filmGauge:$(c.film_gauge),viewOffset:" *
                    (Diff3D._camera_view_active(c.view) ? "[$(c.view.full_width),$(c.view.full_height),$(c.view.offset_x),$(c.view.offset_y),$(c.view.width),$(c.view.height)]" : "null") * "}"
                    for c in cams], ",")
    html = _ddv_viewer_html()
    r = _ddv_node_json(html, ["offAxisPerspective", "viewOffsetOrthographic"], """
        const out=[]; for(const c of [$js_cams]){ const fov=2*Math.atan(Math.tan(c.fov*.5)/c.zoom); out.push(offAxisPerspective(M4.perspective(fov,c.aspect,c.near,c.far),c,c.fov,c.aspect,c.zoom,c.near)); }
        out.push(viewOffsetOrthographic([800,800,100,250,400,400],-2,2,-1.5,2.5,1/1.25,0.1,100));
        console.log(JSON.stringify(out));"""; prelude=_ddv_m4_prelude(html))
    if r !== nothing
        for (m, c) in zip(r, [cams; ortho])
            @test maximum(abs.(Float64.(m) .- collect(projection_matrix(c).e))) < 1e-12
        end
    end
    # In headless Chromium the exported pages match three.js r186 pixel for pixel for a
    # setViewOffset, a filmOffset with zoom, both together, an orthographic setViewOffset
    # and both StereoCamera eyes; the export refused all of them before.
end

@testset "exported bump maps perturb the shading normal" begin
    bump = Texture(fill(0.5, 4, 4, 4); colorspace=:linear)
    scene = Scene()
    add!(scene, Mesh(PlaneGeometry(), MeshStandardMaterial(bump_map=bump, bump_scale=0.75)))
    page = _ddv_page([WebGLExportCase("bump", "Bump", "", scene)])
    # The export refused bump_map before; the bump map now fills the normal-map slot (it is
    # active only without a normal map, normal_fragment_maps.glsl.js:30-34) with its scale.
    @test occursin("\"bumpScale\":0.75", page)
    # bumpmap_pars_fragment.glsl.js dHdxy_fwd and perturbNormalArb (:16-59).
    @test occursin("float dBx=uBumpScale*texture2D(uNormalMap,uv+dSTdx).x-hll;", page)
    @test occursin("float fDet=dot(sx,r1)*(gl_FrontFacing?1.0:-1.0); vec3 grad=sign(fDet)*(dBx*r1+dBy*r2); return safeNormal(abs(fDet)*n-grad);", page)
    @test occursin("if(uUseBumpMap>0.5) return bumpNormal(n,uv);", page)
    # A material without a bump map keeps the plain page, which has none of it.
    plain = _ddv_page([WebGLExportCase("plain", "Plain", "", Scene())])
    @test !occursin("bumpNormal", plain)
    # A normal map wins over the bump map, as in three.js.
    normal = Texture(fill(0.5, 4, 4, 4); colorspace=:linear)
    both = Scene()
    add!(both, Mesh(PlaneGeometry(), MeshStandardMaterial(bump_map=bump, normal_map=normal)))
    @test !occursin("\"bumpScale\"", _ddv_page([WebGLExportCase("both", "Both", "", both)]))
    # Headless Chromium against three.js r186 (a 64x64 sine height field on a lit plane, bump
    # scale 12 or 20, 187 sampled pixels; the bumps swing the Lambert shade over 150-184/255):
    # MeshLambert and MeshPhong match exactly, MeshStandard within 1/255.
end

@testset "exported sRGB colour textures decode before filtering with EXT_sRGB" begin
    html = _ddv_viewer_html()
    # three.js uploads an SRGBColorSpace texture as SRGB8_ALPHA8 (WebGLTextures.js
    # getInternalFormat), so the GPU decodes each texel before filtering. With EXT_sRGB the
    # viewer does the same for colour slots; data slots keep the raw RGBA upload.
    @test occursin("const format=srgb?srgbExt.SRGB_ALPHA_EXT:gl.RGBA;", html)
    @test occursin("o.tex=makeColorTexture(o.texture);", html)
    @test occursin("o.emissiveTex=makeColorTexture(o.emissiveTexture);", html)
    @test occursin("o.normalTex=makeTexture(o.normalTexture);", html)
    r = _ddv_node_json(html, ["isPow2", "usesMipmaps", "srgbUpload", "textureColorSpace"], """
        const t=(w,h,minFilter,colorspace)=>({width:w,height:h,minFilter:minFilter,colorspace:colorspace});
        const cases=[t(4,4,"linear","srgb"),t(3,2,"linear_mipmap_linear","srgb"),t(4,4,"linear_mipmap_linear","srgb"),t(4,4,"linear","linear")];
        const withExt=cases.map(c=>[srgbUpload(c),textureColorSpace(c)]);
        srgbExt=null;
        const without=cases.map(c=>[srgbUpload(c),textureColorSpace(c)]);
        console.log(JSON.stringify({withExt,without}));"""; prelude="let srgbExt={SRGB_ALPHA_EXT:0x8C42};")
    if r !== nothing
        # With EXT_sRGB every sRGB colour texture decodes in hardware, a mipmapped one with the
        # mip chain built in linear light (uploadSrgbMipmaps, as EXT_sRGB has no
        # generateMipmap); without it the shader decodes after filtering (the documented
        # fallback). A linear texture is never decoded.
        @test r["withExt"] == [[true, 0], [true, 0], [true, 0], [false, 0]]
        @test r["without"] == [[false, 1], [false, 1], [false, 1], [false, 0]]
    end
    # The mip chain of a black/white texel pair averages in linear light: level 1 of a 2x1
    # texture is linear 0.5, sRGB byte 188, where averaging the encoded bytes gives 128.
    m = _ddv_node_json(html, ["linearToSrgb", "srgbToLinear", "uploadSrgbMipmaps"], """
        const levels=[]; const gl={TEXTURE_2D:0x0DE1,UNSIGNED_BYTE:0x1401,texImage2D:(target,level,f,w,h,b,f2,type,data)=>levels.push([level,w,h,Array.from(data)])};
        uploadSrgbMipmaps({width:2,height:1,data:[0,0,0,255,255,255,255,255]});
        console.log(JSON.stringify(levels));"""; prelude="const srgbExt={SRGB_ALPHA_EXT:0x8C42}; let srgbMipDecode=null;")
    m === nothing || @test m == [[1, 1, 1, [188, 188, 188, 255]]]
    # Headless Chromium against three.js r186 (black/white one-texel stripes in sRGB: a
    # magnified 2x2, an NPOT 3x2, a mipmapped 4x4 and a minified mipmapped 64x64): every
    # sampled pixel matches; the shader decode after filtering was up to 74/255 darker.
end

@testset "exported physical materials sample the DFG table and add geometryRoughness" begin
    html = _ddv_viewer_html()
    # WebGLRenderer.js binds DFGLUTData (16x16 RG half floats, LinearFilter) as dfgLUT; the
    # viewer carries the same table, Julia's _DFG_LUT, as 16-bit fixed point.
    bytes = Int.(Diff3D._WEB_DFG_LUT_BYTES)
    @test length(bytes) == 1024
    decoded = [(bytes[2i - 1] * 256 + bytes[2i]) / 65535 for i in 1:512]
    @test maximum(abs.(decoded .- Diff3D._DFG_LUT)) <= 0.5 / 65535
    # The page carries the bytes in base64 (1368 characters, decoded by atob).
    @test length(Diff3D._WEB_DFG_LUT_BASE64) == 1368
    @test Diff3D.base64_decode(Diff3D._WEB_DFG_LUT_BASE64) == Diff3D._WEB_DFG_LUT_BYTES
    @test occursin("const DFG_LUT_RGBA=Uint8Array.from(atob(\"" * Diff3D._WEB_DFG_LUT_BASE64 * "\"),c=>c.charCodeAt(0));", html)
    @test occursin("vec2 dfg=DFG(ndv,rough);", html) && occursin("vec2 ccDfg=DFG(ccNV,ccRough);", html)
    # The shader's lookup (dfgLutShader), transcribed to JavaScript, against Julia's
    # texture2D(dfgLUT, vec2(roughness, dotNV)) emulation _dfg_lut.
    @test occursin("vec2 x=clamp(vec2(roughness,dotNV)*16.0-0.5,0.0,15.0); vec2 i=min(floor(x),14.0); vec2 f=x-i;", html)
    pts = [(r, nv) for r in (0.0525, 0.1, 0.37, 0.5, 0.93, 1.0) for nv in (0.0, 0.02, 0.31, 0.5, 0.77, 1.0)]
    node = Sys.which("node")
    if node !== nothing
        js = """
            const L=Uint8Array.from(atob("$(Diff3D._WEB_DFG_LUT_BASE64)"),c=>c.charCodeAt(0));
            const tex=(ix,iy)=>{ const b=4*(iy*16+ix); return [(L[b]*256+L[b+1])/65535,(L[b+2]*256+L[b+3])/65535]; };
            const mix=(a,b,t)=>[a[0]+(b[0]-a[0])*t,a[1]+(b[1]-a[1])*t];
            const dfg=(r,nv)=>{ const x=[Math.min(Math.max(r*16-0.5,0),15),Math.min(Math.max(nv*16-0.5,0),15)]; const i=[Math.min(Math.floor(x[0]),14),Math.min(Math.floor(x[1]),14)]; const f=[x[0]-i[0],x[1]-i[1]];
              return mix(mix(tex(i[0],i[1]),tex(i[0]+1,i[1]),f[0]),mix(tex(i[0],i[1]+1),tex(i[0]+1,i[1]+1),f[0]),f[1]); };
            console.log(JSON.stringify($(repr([[r, nv] for (r, nv) in pts])).map(p=>dfg(p[0],p[1]))));"""
        path = tempname() * ".js"
        try
            write(path, js)
            got = Diff3D._json_parse(read(`$node $path`, String))
            for ((r, nv), g) in zip(pts, got)
                ref = Diff3D._dfg_lut(r, nv)
                @test abs(g[1] - ref[1]) < 1e-4 && abs(g[2] - ref[2]) < 1e-4
            end
        finally
            rm(path; force=true)
        end
    end
    # lights_physical_fragment.glsl.js:7-12: the largest view-space derivative of the
    # unperturbed normal is added to roughness and clearcoat roughness, then clamped to 1.
    @test occursin("vec3 geometryDxy=max(abs(uViewNormalMat*dFdx(geometryN)),abs(uViewNormalMat*dFdy(geometryN)));", html)
    @test occursin("float ccRough=min(max(clearcoatRough,0.0525)+geometryRoughness,1.0);", html)
    # Headless Chromium against three.js r186 (lit sphere): MeshStandard metal at roughness
    # 0.05, 0.2 and 0.6, a dielectric at 0.3, a clearcoat of roughness 0.08 and a 10x6
    # low-poly sphere at roughness 0.08 match within 1/255; with DFGFit and no
    # geometryRoughness the metal at roughness 0.05 was 29/255 off and at 0.2 10/255.
end

@testset "exported viewer frames reuse their skinning, animation and lighting arrays" begin
    html = _ddv_viewer_html()
    lines = split(html, '\n')
    m4line(prefix) = strip(lines[findfirst(l -> startswith(l, "    $prefix("), lines)])
    # Per-frame products write into existing storage: the shader-skin uniform array, the bone
    # texture and the CPU skin's bone matrices.
    @test occursin("M4.mulInto(out,i*16,o.skin.bones[i].matrix,o.skin.bindInverses[i]); } } return out; }", html)
    @test occursin("M4.mulInto(out,i*16,o.skin.bones[i].matrix,o.skin.bindInverses[i]); } return out; }", html)
    @test occursin("M4.mulInto(mats[i],0,sc.t2,bind);", html)
    # The shader-skin palette is typed, so the doubles mulInto stores are not boxed.
    @test occursin("o.boneMatrices=new Float64Array(MAX_BONES*16)", html)
    @test !occursin("p=new Array(base.length).fill(0)", html)
    @test occursin("sc=o.skinScratch={p:new Float64Array(np),n:new Float64Array(nn),", html)
    @test occursin("gl.bufferSubData(gl.ARRAY_BUFFER,0,sc.p32);", html)
    # applyAnimations copies the base TRS into the animated arrays instead of slicing them.
    @test occursin("n.animPos=copyInto(n.animPos,n.basePosition);", html)
    @test !occursin("o.animQuat=o.baseQuaternion.slice(); o.matrix=o.baseMatrix;", html)
    # An element alias marks its base array uniform stale instead of discarding its buffers.
    @test occursin("if(u.base){ u.base.value=undefined; staleUniform(u.base); }", html)
    @test !occursin("u.base.exact=null", html)
    @test occursin("function lighting(c,layerMask=null){ if(lighting.pool) lighting.pool.slot=0; ", html)
    # FSH_EMISSIVE_CORE's first rewrite looked for ",uUsePhysicalScalarMap,uUsePhysicalScalar2Map,
    # uUseSheenColorMap,..." while the declaration lists uUseClearcoatMap after
    # uUsePhysicalScalar2Map, so it never matched (String.prototype.replace instrumented in
    # headless Chromium: the only string needle of the page that matched nothing); it is gone.
    @test !occursin(".replace(\",uUsePhysicalScalarMap,uUsePhysicalScalar2Map,uUseSheenColorMap", html)
    r = _ddv_node_json(html, ["copyInto", "padded3", "padded1", "staleUniform"], """
        const a=[[1,2,0,0, 0,1,0,0, 0,0,1,0, 3,4,5,1],[2,0,0,0, 0,3,0,0, 1,0,4,0, 0,0,0,1]];
        const into=new Array(20).fill(7); M4.mulInto(into,4,a[0],a[1]);
        const dst=[9,9,9], kept=copyInto(dst,[1,2,3]);
        const p1=padded3([{v:[1,2,3]}],2,l=>l.v), d1=padded1([{d:5}],2,l=>l.d,2);
        lighting.pool.slot=0; const p2=padded3([{v:[4,5,6]},{v:[7,8,9]}],2,l=>l.v), d2=padded1([],2,l=>l.d,2);
        console.log(JSON.stringify({mul:M4.mul(a[0],a[1]),into:into.slice(4,20),head:into.slice(0,4),
            kept:kept===dst,dst,grown:copyInto([1],[1,2]),p2,d2,samePool:p1===p2&&d1===d2,stale:(()=>{ const b={exact:[1,2]}, kept=b.exact; staleUniform(b); return b.exact===kept&&b.exact.every(Number.isNaN); })()}));""";
        prelude="const M4={" * m4line("mul") * "\n" * m4line("mulInto") * "}; function lighting(){}")
    if r !== nothing
        @test r["into"] == r["mul"] && r["head"] == [7, 7, 7, 7]
        @test r["kept"] && r["dst"] == [1, 2, 3] && r["grown"] == [1, 2]
        @test r["p2"] == [4, 5, 6, 7, 8, 9] && r["d2"] == [2, 2] && r["samePool"]
        # A stale base keeps its cached array, filled with NaN so no element compares equal.
        @test r["stale"]
    end
    # CDP heap sampling in headless Chromium (HeapProfiler.startSampling, 64-byte interval,
    # 4 s after a 2.5 s warm-up), bytes allocated per frame, release-2.1 -> this viewer:
    # skin_world_animated 48,938 -> 35,251 (skinMatrices 11,705 -> 0, padded arrays 972 -> 0),
    # skin_world_cpu 23,060 -> 13,229 (writeBoneTextureData 4,855 -> 0, padded 1,253 -> 0),
    # skin_wireframe_animated 38,846 -> 25,683, and skin_world_animated forced onto CPU skinning
    # (MAX_BONES=1, no OES_texture_float) 45,702 -> 28,566 (updateSkin plus the M4 products,
    # 22,464 -> 7,044). writeUniform's ~13 KB a frame is unchanged.
end

@testset "exported viewer splices each new feature in only when the export uses it" begin
    groups = (light_probes=Diff3D._WEB_LIGHT_PROBE_REWRITES,
              shadow_settings=Diff3D._WEB_SHADOW_SETTING_REWRITES,
              camera_offsets=Diff3D._WEB_CAMERA_OFFSET_REWRITES,
              srgb_textures=Diff3D._WEB_SRGB_TEXTURE_REWRITES,
              dfg_lut=Diff3D._WEB_DFG_LUT_REWRITES)
    plain = _ddv_viewer_html(; viewer_features=Diff3D._WEB_NO_VIEWER_FEATURES)
    full = _ddv_viewer_html()
    for (name, group) in pairs(groups)
        # Each splice has exactly one site in the plain page, so it neither misses nor
        # duplicates code; the plain page has none of the group's code and the full page all.
        for (needle, replacement) in group
            @test count(needle, plain) == 1
            @test !occursin(replacement, plain)
            @test occursin(replacement, full)
        end
        only = _ddv_viewer_html(; viewer_features=merge(Diff3D._WEB_NO_VIEWER_FEATURES, NamedTuple{(name,)}((true,))))
        @test all(r -> occursin(last(r), only), group)
    end
    @test !occursin("srgbExt", plain) && !occursin("dfgLutTex", plain) && !occursin("uProbe", plain)
    @test !occursin("offAxisPerspective", plain) && !occursin("uShadowNormalBias", plain)
    # A plain export keeps release-2.1's page size: the new code is all in the groups.
    @test sizeof(plain) < sizeof(full) - 9_000

    features(scene; camera=nothing) =
        Diff3D._web_cases_viewer_features([WebGLExportCase("c", "C", "", scene; camera=camera)])
    mesh_scene(mat) = (s = Scene(); add!(s, Mesh(BoxGeometry(), mat)); s)
    @test features(mesh_scene(MeshPhongMaterial())) == Diff3D._WEB_NO_VIEWER_FEATURES
    @test features(mesh_scene(MeshStandardMaterial())).dfg_lut
    @test features(mesh_scene(MeshPhysicalMaterial(clearcoat=1.0))).dfg_lut
    @test !features(mesh_scene(MeshLambertMaterial())).dfg_lut
    # Sprites, points and lines have their own shaders, without the DFG term.
    sprites = Scene(); add!(sprites, Sprite(SpriteMaterial(map=Texture(fill(0.5, 2, 2, 4); colorspace=:srgb))))
    @test !features(sprites).dfg_lut && features(sprites).srgb_textures
    points = Scene(); add!(points, PointsObject(BoxGeometry(), PointsMaterial()))
    @test !features(points).dfg_lut
    srgb =Texture(fill(0.5, 4, 2, 2); colorspace=:srgb)
    linear = Texture(fill(0.5, 4, 2, 2); colorspace=:linear)
    @test features(mesh_scene(MeshLambertMaterial(map=srgb))).srgb_textures
    @test !features(mesh_scene(MeshLambertMaterial(map=linear))).srgb_textures
    @test features(mesh_scene(MeshPhongMaterial(emissive_map=srgb))).srgb_textures
    # A featured node deeper in the tree or in an LOD level still switches the group on.
    lod = LOD(); add_lod_level!(lod, 0.0, Mesh(BoxGeometry(), MeshStandardMaterial(map=srgb)))
    g = Group(); add!(g, lod); s = Scene(); add!(s, g)
    @test features(s).dfg_lut && features(s).srgb_textures
    @test features(_ddv_probe_scene(LightProbe(Color3(0.2, 0.2, 0.2)))).light_probes
    @test features(_ddv_shadow_scene(DirectionalLight(cast_shadow=true, shadow_intensity=0.5))).shadow_settings
    @test features(_ddv_shadow_scene(PointLight(cast_shadow=true, shadow_normal_bias=0.1))).shadow_settings
    @test !features(_ddv_shadow_scene(SpotLight(cast_shadow=true))).shadow_settings
    persp = PerspectiveCamera(); persp.film_offset = 1.0
    @test features(Scene(); camera=persp).camera_offsets
    ortho = OrthographicCamera(); set_view_offset!(ortho, 200.0, 100.0, 0.0, 0.0, 100.0, 100.0)
    @test features(Scene(); camera=ortho).camera_offsets
    @test features(Scene(); camera=ArrayCamera([PerspectiveCamera(), persp], [(0, 0, 160, 240), (160, 0, 160, 240)])).camera_offsets
    @test !features(Scene(); camera=ArrayCamera([PerspectiveCamera(), PerspectiveCamera()], [(0, 0, 160, 240), (160, 0, 160, 240)])).camera_offsets
    @test !features(Scene(); camera=PerspectiveCamera()).camera_offsets
    # _webgl_html reads the same groups back from the data JSON, so it writes the page
    # save_webgl_html writes for those cases.
    function data_json(scene; camera=nothing)
        io = IOBuffer()
        Diff3D._web_write_data_json(io, [WebGLExportCase("c", "C", "", scene; camera=camera)])
        return String(take!(io))
    end
    far_camera = PerspectiveCamera(); far_camera.far = Inf
    for (scene, camera) in ((mesh_scene(MeshPhongMaterial()), nothing), (mesh_scene(MeshStandardMaterial()), nothing),
                            (points, nothing), (sprites, nothing),
                            (mesh_scene(MeshLambertMaterial(map=srgb)), nothing), (mesh_scene(MeshLambertMaterial(map=linear)), nothing),
                            (s, nothing), (_ddv_probe_scene(LightProbe(Color3(0.2, 0.2, 0.2))), nothing),
                            (_ddv_shadow_scene(DirectionalLight(cast_shadow=true, shadow_intensity=0.5)), nothing),
                            (_ddv_shadow_scene(PointLight(cast_shadow=true, shadow_normal_bias=0.1)), nothing),
                            (_ddv_shadow_scene(SpotLight(cast_shadow=true)), nothing), (Scene(), persp), (Scene(), ortho),
                            (Scene(), ArrayCamera([PerspectiveCamera(), persp], [(0, 0, 160, 240), (160, 0, 160, 240)])),
                            (mesh_scene(MeshStandardMaterial()), far_camera))
        @test Diff3D._web_data_viewer_features(data_json(scene; camera=camera)) == features(scene; camera=camera)
    end
    @test Diff3D._web_data_viewer_features("{\"cases\":[]}") == Diff3D._WEB_NO_VIEWER_FEATURES
    mktempdir() do dir
        featured = WebGLExportCase("f", "F", "", _ddv_probe_scene(LightProbe(Color3(0.2, 0.2, 0.2))))
        path = joinpath(dir, "f.html")
        save_webgl_html(path, [featured]; title="F")
        io = IOBuffer(); Diff3D._web_write_data_json(io, [featured])
        @test read(path, String) == Diff3D._webgl_html(String(take!(io)), "F"; light_caps=Diff3D._web_light_caps([featured]))
    end
    # save_webgl_html wires the scan in: a probe export carries the probe code, a plain one not.
    @test occursin("probeIrradiance(n)", _ddv_page([WebGLExportCase("p", "P", "", _ddv_probe_scene(LightProbe(Color3(0.2, 0.2, 0.2))))]))
    page = _ddv_page([WebGLExportCase("m", "M", "", mesh_scene(MeshPhongMaterial()))])
    @test !occursin("probeIrradiance", page) && !occursin("dfgLutShader", page) && !occursin("srgbExt", page)
end
