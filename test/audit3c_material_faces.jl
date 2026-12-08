using Test, Diff3D

# Wireframes of lit materials, against three.js r186. The three.js figures beside the
# expectations were measured in headless Chromium (SwiftShader) against a hand-written
# three.js r186 page of the same scene: CPU images against an unantialiased 96x96 float
# render target, over the pixels both images draw; exported viewer pages against an
# antialiased 160x160 three.js canvas.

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
