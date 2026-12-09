using Test, Diff3D

# Wireframes of lit materials and normal maps on back faces, against three.js r186. The
# three.js figures beside the expectations were measured in headless Chromium (SwiftShader)
# against a hand-written three.js r186 page of the same scene: CPU images against an
# unantialiased 96x96 float render target, over the pixels both images draw; exported viewer
# pages against an antialiased 160x160 three.js canvas.

# The exported page for `cases`, as save_webgl_html writes it.
function _mf_page(cases)
    mktempdir() do dir
        path = joinpath(dir, "page.html")
        save_webgl_html(path, cases; chrome=false)
        return read(path, String)
    end
end

_mf_camera(position) = (c = PerspectiveCamera(fov=pi / 4, aspect=1.0, near=0.1, far=100.0);
                        c.position = position; look_at!(c, Vec3(0.0, 0.0, 0.0)); c)

# The scenes of the three.js comparison: a 16x12 sphere wireframe under a directional light
# (3, 4, 5) of intensity 2, optionally a point light (-2, 1, 2) of intensity 6 and an
# ambient light, seen from (0, 0.5, 3.2) at fov 45 degrees.
function _mf_wire_sphere(material; point=false, ambient=0.0)
    scene = Scene()
    add!(scene, Mesh(SphereGeometry(radius=1.0, width_segments=16, height_segments=12), material))
    add!(scene, DirectionalLight(intensity=2.0, position=Vec3(3.0, 4.0, 5.0)))
    point && add!(scene, PointLight(intensity=6.0, distance=0.0, decay=2.0,
                                    position=Vec3(-2.0, 1.0, 2.0)))
    ambient > 0 && add!(scene, AmbientLight(intensity=ambient))
    return scene, _mf_camera(Vec3(0.0, 0.5, 3.2))
end

function _mf_render(scene, camera, path; size=96)
    rt = RenderTarget(size, size)
    if path === :smooth
        render!(rt, scene, camera; shading=:smooth)
    elseif path === :flat
        render!(rt, scene, camera; shading=:flat)
    elseif path === :shadows
        render!(rt, scene, camera; shading=:smooth, shadows=true)
    elseif path === :msaa
        render_msaa!(rt, scene, camera; samples=4, shading=:smooth)
    elseif path === :tiled
        render_tiled!(rt, scene, camera; tiles=3)
    else
        throw(ArgumentError("unknown render path $path"))
    end
    return rt.color
end

# Largest channel difference between `image` and the three.js colours at the sampled
# pixels (row, column, rgb).
_mf_worst(image, samples) =
    maximum(maximum(abs.(image[y, x, :] .- rgb)) for (y, x, rgb) in samples)

# A white Lambert wireframe (a 4x4-segment plane facing +z) lit only by a red directional
# light from the camera side: every lit edge fragment is red, an unlit one would be white.
# The light's intensity pi cancels BRDF_Lambert's 1/pi (common.glsl.js:103-107), so a lit
# edge facing it is pure red.
function _mf_red_wire_scene(; transparent=false, instanced=false, receive_shadow=false,
                            material=MeshLambertMaterial(color=Color3(1.0, 1.0, 1.0),
                                                         wireframe=true,
                                                         transparent=transparent,
                                                         opacity=transparent ? 0.7 : 1.0))
    scene = Scene(background=Color3(0.0, 0.0, 0.0))
    light = DirectionalLight(color=Color3(1.0, 0.0, 0.0), intensity=pi,
                             position=Vec3(0.0, 0.0, 5.0), cast_shadow=receive_shadow)
    add!(scene, light)
    geo = PlaneGeometry(width=2.0, height=2.0, width_segments=4, height_segments=4)
    if instanced
        add!(scene, InstancedMesh(geo, material, [Diff3D.mat4_translation(0.0, 0.0, 0.0)]))
    else
        add!(scene, Mesh(geo, material; receive_shadow=receive_shadow))
    end
    camera = OrthographicCamera(left=-1.25, right=1.25, top=1.25, bottom=-1.25,
                                near=0.1, far=10.0)
    camera.position = Vec3(0.0, 0.0, 5.0)
    return scene, camera
end

_mf_drawn(image) = [(y, x) for y in axes(image, 1), x in axes(image, 2) if any(>(0.0), image[y, x, :])]
_mf_red_only(image) = !isempty(_mf_drawn(image)) &&
    all(p -> image[p..., 2] == 0.0 && image[p..., 3] == 0.0, _mf_drawn(image))

@testset "CPU wireframes of lit materials take the material's lighting" begin
    # three.js draws a wireframe with the mesh material's own program as GL lines
    # (WebGLRenderer.js:1211-1218, :1272-1275), so each line fragment runs the material's
    # lighting. render! drew the edges unlit in the material colour. Against three.js on the
    # 16x12 sphere scenes of the export testset below (96x96, mean / worst channel
    # difference over the pixels both draw, before -> after): Lambert 0.54/0.72 ->
    # 0.037/0.48, Phong 0.46/1.09 -> 0.054/0.73, Standard 0.53/0.95 -> 0.036/0.75,
    # Standard roughness 1 0.51/0.80 -> 0.023/0.46, Physical 0.37/1.31 -> 0.036/0.79, Toon
    # 0.42/0.50 -> 0.015/0.17, emissive Lambert 0.38/0.50 -> 0.023/0.30, Normal 0.72/1.00 ->
    # 0.085/0.99, BackSide Lambert 0.66/0.75 -> 0.031/0.50, vertex-coloured Standard
    # 0.89/1.00 -> 0.034/0.47. The worst pixels are where the two line rasterizers cover
    # different fragments of crossing or adjacent edges.
    for path in (:flat, :smooth, :msaa, :tiled), kind in (:mesh, :instanced, :transparent)
        scene, camera = _mf_red_wire_scene(instanced=kind === :instanced,
                                           transparent=kind === :transparent)
        image = _mf_render(scene, camera, path; size=24)
        @testset "$path $kind" begin
            # Lit by the red light alone: red edges, nothing green or blue.
            @test _mf_red_only(image) && maximum(image[:, :, 1]) > 0.5
        end
    end
    # A MeshNormalMaterial edge takes its normal's colour, packNormalToRGB((0, 0, 1)) =
    # (0.5, 0.5, 1) on a plane facing the camera (meshnormal.glsl.js); it was white.
    scene, camera = _mf_red_wire_scene(material=MeshNormalMaterial(wireframe=true))
    for path in (:flat, :smooth, :tiled)
        image = _mf_render(scene, camera, path; size=24)
        drawn = _mf_drawn(image)
        @test !isempty(drawn) && all(p -> image[p..., :] ≈ [0.5, 0.5, 1.0], drawn)
    end
end

@testset "lit CPU wireframes receive shadows" begin
    # A line fragment samples the shadow map like any fragment of the material
    # (lights_fragment_begin.glsl.js getShadow): a box between the light and the left half
    # of the wireframe plane leaves those edges black. The unlit edges were white everywhere.
    scene, camera = _mf_red_wire_scene(receive_shadow=true)
    blocker = Mesh(BoxGeometry(width=1.0, height=3.0, depth=0.2),
                   MeshBasicMaterial(color=Color3(0.0, 0.0, 0.0)); cast_shadow=true)
    blocker.position = Vec3(-0.8, 0.0, 2.0)
    # The camera's near plane at 3.2 clips the box (2.9 to 3.1 from the camera) out of
    # view, so only its shadow shows: pixel columns up to 6 lie at x <= -0.6.
    camera.near = 3.2
    add!(scene, blocker)
    shadowed = _mf_render(scene, camera, :shadows; size=24)
    unshadowed = _mf_render(scene, camera, :smooth; size=24)
    @test _mf_red_only(shadowed) && _mf_red_only(unshadowed) &&
          !any(p -> p[2] <= 6, _mf_drawn(shadowed)) &&
          any(p -> p[2] <= 6, _mf_drawn(unshadowed)) &&
          any(p -> p[2] >= 14, _mf_drawn(shadowed))
end

@testset "exported lit wireframes are drawn by the material's program" begin
    # three.js draws the wireframe with the mesh program as GL lines (WebGLRenderer.js:1211-1218,
    # :1272-1275); the export drew a LineBasic copy in the material colour.
    lit = Scene()
    add!(lit, Mesh(SphereGeometry(), MeshLambertMaterial(color=Color3(0.8, 0.3, 0.2), wireframe=true)))
    add!(lit, DirectionalLight(intensity=2.0, position=Vec3(3.0, 4.0, 5.0)))
    case = WebGLExportCase("w", "W", "", lit)
    json = Diff3D._web_case_json(case)
    page = _mf_page([case])
    basic = Scene()
    add!(basic, Mesh(SphereGeometry(), MeshBasicMaterial(color=Color3(0.8, 0.3, 0.2), wireframe=true)))
    basic_case = WebGLExportCase("b", "B", "", basic)
    basic_page = _mf_page([basic_case])
    # The drawable keeps the material and its edge index buffer and is flagged `wireframe`;
    # the viewer draws it with gl.LINES, and only exports with such a drawable carry that
    # code. A MeshBasicMaterial wireframe stays a "lines" drawable.
    @test occursin("\"mode\":\"triangles\",\"wireframe\":true", json) &&
          occursin("\"materialType\":\"lambert\"", json) &&
          occursin("const mode=o.wireframe?gl.LINES:", page) &&
          !occursin("o.wireframe", basic_page) &&
          occursin("\"mode\":\"lines\"", Diff3D._web_case_json(basic_case))
    # Headless Chromium against an antialiased three.js r186 canvas (160x160, the 16x12
    # sphere scenes above): the Lambert, Phong, Standard (roughness 0.4 and 1), Physical,
    # Toon, emissive Lambert, Normal and BackSide Lambert wireframes are within 1/255 of
    # three.js; a Standard wireframe with vertex colours is within 39/255 at 22 of 25600
    # pixels, where edges of different colours cross, and equal elsewhere.
end

# A uniform tangent-space normal map holding `n` (each component in [-1, 1]).
_mf_normal_texture(n) =
    Texture(cat(fill(0.5 + 0.5 * n[1], 4, 4), fill(0.5 + 0.5 * n[2], 4, 4),
                fill(0.5 + 0.5 * n[3], 4, 4); dims=3); colorspace=:linear)

# Centre pixel of a 2x2 plane in z = 0 (front face +z, u along +x, v along +y) seen from
# behind by a camera on -z, lit by one directional light on the camera side; and the colour
# shade_face gives the material for the shading normal `n`.
function _mf_back_plane_pixel(material, path; tangents=false)
    geo = PlaneGeometry(width=2.0, height=2.0)
    tangents && compute_tangents!(geo)
    scene = Scene()
    light = DirectionalLight(position=Vec3(0.3, 0.5, -1.0), intensity=1.0)
    add!(scene, light)
    add!(scene, Mesh(geo, material))
    camera = PerspectiveCamera(fov=0.8, aspect=1.0, near=0.1, far=100.0)
    camera.position = Vec3(0.0, 0.0, -3.0)
    look_at!(camera, Vec3(0.0, 0.0, 0.0))
    return _mf_render(scene, camera, path; size=17)[9, 9, :], light
end

function _mf_back_shade(material, light, n)
    c = shade_face(normalize(n), Vec3(0.0, 0.0, -1.0), Vec3(0.0, 0.0, 0.0), material,
                   AbstractLight[light])
    return [c.r, c.g, c.b]
end

@testset "CPU normal maps take three.js r186's frame on back faces" begin
    # normal_fragment_begin.glsl.js:12-47: a DOUBLE_SIDED back face negates the normal
    # (:14-18), builds the frame about it (getTangentFrame, normalmap_pars_fragment.glsl.js:
    # 20-40, or the tangent attribute) and then negates T and B (:42-47). Seen from behind,
    # getTangentFrame about the camera-facing normal -z gives T = +x, B = +y, so
    # mapN = (0.4, 0.3, 0.6) shades with normalize(-0.4, -0.3, -0.6): the mirror image of
    # the front face. With the tangent attribute (+x, w = 1), vBitangent =
    # cross(vNormal, vTangent) = +y (normal_vertex.glsl.js:8-9), the same frame. A BackSide
    # material (FLIP_SIDED) negates the vertex normal (defaultnormal_vertex.glsl.js:48-52)
    # and the bitangent (normal_vertex.glsl.js:11-15) but not T and B; it negates
    # normalScale instead (WebGLMaterials.js:186-198), so it shades the same. render! kept
    # the 2.1 frame on back faces: up to 0.81 from three.js in the Chromium comparison of
    # these cases (a tilted 2x2-segment plane seen from behind).
    tex = _mf_normal_texture((0.4, 0.3, 0.6))
    for side in (:double, :back), path in (:smooth, :flat, :tiled, :msaa), tangents in (false, true)
        n = Vec3(-0.4, -0.3, -0.6)
        material = MeshLambertMaterial(normal_map=tex, side=side)
        px, light = _mf_back_plane_pixel(material, path; tangents=tangents)
        @testset "$side $path tangents=$tangents" begin
            @test px ≈ _mf_back_shade(material, light, n) atol = 1e-6
        end
    end
end

# The three.js comparison scene for back-face normal maps: a 2x2-segment 2x2 plane turned
# by Euler(0.3, 2.6, 0) so its back face looks at the camera on +z, under directional
# lights (1, 2, 3) of intensity 2 and (-2, -1, -3) of intensity 1.5; the normal map holds
# the texel (191, 153, 217) / 255 everywhere.
function _mf_nm_plane(material; tangents=false)
    scene = Scene()
    geo = PlaneGeometry(width=2.0, height=2.0, width_segments=2, height_segments=2)
    tangents && compute_tangents!(geo)
    mesh = Mesh(geo, material)
    mesh.rotation = Euler(0.3, 2.6, 0.0)
    add!(scene, mesh)
    add!(scene, DirectionalLight(intensity=2.0, position=Vec3(1.0, 2.0, 3.0)))
    add!(scene, DirectionalLight(intensity=1.5, position=Vec3(-2.0, -1.0, -3.0)))
    return scene, _mf_camera(Vec3(0.0, 0.0, 4.0))
end

_mf_texel(; repeat=Vec2(1.0, 1.0)) =
    Texture(fill(0.0, 2, 2, 3) .+ reshape([191, 153, 217] ./ 255, 1, 1, 3);
            colorspace=:linear, repeat=repeat)

@testset "back-face normal maps match three.js r186 pixels" begin
    # three.js r186 in headless Chromium, rendered to an unantialiased 96x96 float target:
    # pixels (row, column, linear rgb) of the plane's back face. A DOUBLE_SIDED back face
    # negates T and B (normal_fragment_begin.glsl.js:42-47, :63-68 for the clearcoat
    # frame); a BackSide material negates normalScale and clearcoatNormalScale instead
    # (WebGLMaterials.js:186-198, :462-474), so both sides shade alike. Over the whole
    # image render! was up to 0.81 (Standard, either side, with or without tangents), 0.37
    # (Phong) and 0.86 (clearcoat) from three.js; the DOUBLE_SIDED cases are now within 1e-4
    # on the smooth path and 8e-4 on the flat one.
    std(side; repeat=Vec2(1.0, 1.0)) =
        MeshStandardMaterial(color=Color3(0.7, 0.7, 0.7), roughness=0.35, metalness=0.0,
                             normal_map=_mf_texel(repeat=repeat), side=side)
    cc(side) = MeshPhysicalMaterial(color=Color3(0.6, 0.6, 0.6), roughness=0.6,
                                    clearcoat=1.0, clearcoat_roughness=0.1,
                                    clearcoat_normal_map=_mf_texel(), side=side)
    phong = MeshPhongMaterial(color=Color3(0.7, 0.7, 0.7), shininess=40.0,
                              specular=Color3(0.5, 0.5, 0.5), normal_map=_mf_texel(),
                              side=:double)
    standard = [(18, 25, 0.1891), (32, 60, 0.1890), (46, 50, 0.1890), (60, 65, 0.1889)]
    repeated = [(18, 25, 0.2435), (32, 60, 0.2433), (46, 50, 0.2431), (60, 65, 0.2430)]
    coated = [(18, 25, 0.1368), (32, 60, 0.1371), (46, 50, 0.1368), (60, 65, 0.1366)]
    phonged = [(18, 25, 0.1965), (32, 60, 0.1965), (46, 50, 0.1965), (60, 65, 0.1965)]
    cases = [("standard double", std(:double), false, standard),
             ("standard back", std(:back), false, standard),
             ("standard double tangents", std(:double), true, standard),
             ("standard back tangents", std(:back), true, standard),
             ("standard double repeat 3x1", std(:double; repeat=Vec2(3.0, 1.0)), false, repeated),
             ("standard back repeat 3x1", std(:back; repeat=Vec2(3.0, 1.0)), false, repeated),
             ("phong double", phong, false, phonged),
             ("clearcoat double", cc(:double), false, coated),
             ("clearcoat back", cc(:back), false, coated)]
    for (name, material, tangents, samples) in cases, path in (:smooth, :flat)
        scene, camera = _mf_nm_plane(material; tangents=tangents)
        image = _mf_render(scene, camera, path)
        @testset "$name $path" begin
            @test _mf_worst(image, [(y, x, fill(v, 3)) for (y, x, v) in samples]) < 2e-3
        end
    end
end

@testset "exported normal maps take three.js r186's frame on back faces" begin
    # The viewer negates T and B on back faces like three.js (see above): the cotangent
    # frame's columns, and the tangent attribute's t (the bitangent cross(n, t) has already
    # turned with the negated normal).
    scene = Scene()
    geo = PlaneGeometry(width=2.0, height=2.0)
    compute_tangents!(geo)
    add!(scene, Mesh(geo, MeshStandardMaterial(normal_map=_mf_texel(), side=:double)))
    page = _mf_page([WebGLExportCase("n", "N", "", scene)])
    @test count("mat3 f=tangentFrame(n,uv); if(!gl_FrontFacing){ f[0]=-f[0]; f[1]=-f[1]; } return normalize(f*map); }", page) == 3 &&
          occursin("vec3 b=normalize(cross(n,t)*vTangent.w); if(!gl_FrontFacing) t=-t; return normalize(mat3(t,b,n)*map);", page)
    # Headless Chromium against an antialiased three.js r186 canvas (160x160, the scenes of
    # the testset above): the DOUBLE_SIDED and BackSide Standard and the DOUBLE_SIDED Phong
    # back faces, with the cotangent frame, with tangents and with a 3x1 map repeat, are
    # pixel-identical, and the clearcoat ones within 1/255 at 35 pixels. Before, the tangent
    # cases were up to 135/255 off and the repeated-map ones 15/255.
end

@testset "exported lit wireframes draw three.js's wireframe index" begin
    # three.js draws a wireframe from WebGLGeometries updateWireframeAttribute
    # (WebGLGeometries.js:79-125): the edges a-b, b-c and c-a of every triangle in order, so
    # an edge two triangles share is drawn twice, once each way. With depthFunc LEQUAL the
    # last coincident edge sets a pixel's colour, which differs between edges when vertex
    # colours or the lighting vary along them. The export deduplicated the edges; in
    # headless Chromium against three.js r186 a vertex-coloured Standard sphere went from
    # 39/255 (75 pixels differing) to 31/255 (62), and 16 of the 18 pixels still over 8/255
    # are ones where three.js's own LEQUAL and LESS renders differ (coincident edges).
    # A 2x1-segment plane: four triangles, 24 indices.
    geo = PlaneGeometry(width=2.0, height=1.0, width_segments=2, height_segments=1)
    scene = Scene()
    add!(scene, Mesh(geo, MeshStandardMaterial(wireframe=true)))
    json = Diff3D._web_case_json(WebGLExportCase("w", "W", "", scene))
    expected = Int[]
    for f in 1:geo.n_faces
        a, b, c = get_face(geo, f) .- 1
        append!(expected, (a, b, b, c, c, a))
    end
    m = match(r"\"mode\":\"triangles\",\"wireframe\":true.*?\"indices\":\[([0-9,]*)\]", json)
    @test m !== nothing && parse.(Int, split(m.captures[1], ',')) == expected
end

@testset "lit CPU wireframes of Lambert and Phong materials with environment maps" begin
    # The edges take no environment map (see the doc note on lit wireframes), the material's
    # or the scene's; Lambert and Phong carry no env_map_intensity, which made render! throw
    # a FieldError on such a wireframe. Lit by the red light alone, every edge is red.
    # 4x4 faces: the scene environment's PMREM needs at least four texels a side.
    cube = CubeTexture(ntuple(_ -> Texture(fill(0.5, 4, 4, 3); colorspace=:linear), 6))
    for M in (MeshLambertMaterial, MeshPhongMaterial), on_scene in (false, true)
        material = on_scene ? M(color=Color3(1.0, 1.0, 1.0), wireframe=true) :
                   M(color=Color3(1.0, 1.0, 1.0), wireframe=true, envmap=cube)
        scene, camera = _mf_red_wire_scene(material=material)
        on_scene && (scene.environment = cube)
        image = _mf_render(scene, camera, :smooth; size=24)
        plain, _ = _mf_red_wire_scene(material=M(color=Color3(1.0, 1.0, 1.0), wireframe=true))
        @testset "$M scene environment=$on_scene" begin
            @test _mf_red_only(image) && image == _mf_render(plain, camera, :smooth; size=24)
        end
    end
end

@testset "exported flat-shaded normal maps leave the tangent attribute out" begin
    # three.js defines USE_TANGENT only when flatShading is false (WebGLProgram.js:567), so a
    # flat-shaded material's normal map takes getTangentFrame even on a mesh with tangents.
    # In headless Chromium against three.js r186, a flat-shaded BackSide half-cylinder with
    # tangents went from 52/255 (3253 pixels over 8/255) to 1/255.
    scene = Scene()
    geo = PlaneGeometry(width=2.0, height=2.0)
    compute_tangents!(geo)
    add!(scene, Mesh(geo, MeshStandardMaterial(normal_map=_mf_texel()); flat_shading=true))
    page = _mf_page([WebGLExportCase("n", "N", "", scene)])
    @test occursin("uniform1i(p,\"uUseTangents\",o.hasTangents&&!(o.flatShading&&derivativesExt)?1:0);", page) &&
          !occursin("uniform1i(p,\"uUseTangents\",o.hasTangents?1:0);", page)
end

function _mf_clearcoat_frame_allocations(segments)
    scene = Scene()
    nmap = _mf_texel()
    plane = Mesh(PlaneGeometry(width=2.0, height=2.0, width_segments=segments,
                               height_segments=segments),
                 MeshPhysicalMaterial(clearcoat=1.0, clearcoat_normal_map=nmap,
                                      normal_map=nmap, side=:double))
    plane.rotation = Euler(0.3, 2.6, 0.0)   # the camera sees the back faces
    add!(scene, plane)
    add!(scene, DirectionalLight(intensity=2.0, position=Vec3(1.0, 2.0, 3.0)))
    camera = _mf_camera(Vec3(0.3, 0.5, 4.0))
    rt = RenderTarget(48, 48)
    cache = RenderCache()
    render!(rt, scene, camera; shading=:flat, cache=cache)
    render!(rt, scene, camera; shading=:flat, cache=cache)
    return @allocated render!(rt, scene, camera; shading=:flat, cache=cache)
end

@testset "flat clearcoat normal maps allocate nothing per face" begin
    # The flat path passed clearcoat_normal_scale (a Union{Float64,Vec2} field) straight
    # into the per-face frame call, which then dispatched dynamically and boxed its
    # arguments: 288 bytes a face (a 4x4-segment plane took 19152 bytes a frame, against
    # 944 for the same plane with a Standard material's normal map).
    @test _mf_clearcoat_frame_allocations(1) == _mf_clearcoat_frame_allocations(8)
end
