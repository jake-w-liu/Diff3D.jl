using Test, Diff3D

# ShadowMaterial and MeshDistanceMaterial (three.js r186, 0.186.0). Pixel
# oracles come from three.js r186 rendered by headless Chromium (SwiftShader,
# WebGLRenderer with antialias off, a 64x64 canvas, BasicShadowMap, no tone
# mapping): `linear` values are read back from a FloatType WebGLRenderTarget,
# whose colour three.js leaves linear as the CPU RenderTarget is. The three.js
# scenes use the shadow camera Diff3D fits (shadows.jl _light_view_proj) and
# shadow.bias = -0.0015, Diff3D's NDC bias 3e-3 in [0, 1] depth.

const _SD_SM = Diff3D.ShadowMaterial

function _sd_shadow_scene(name; material=nothing, receive=true)
    scene = Scene(background=Color3(0.6, 0.6, 0.6))
    opacity = name == "fog_intensity" ? 1.0 : 0.6
    name == "fog_intensity" && (scene.fog = Fog(Color3(0.2, 0.4, 0.9), 3.0, 9.0))
    mat = material === nothing ? _SD_SM(color=Color3(0.1, 0.0, 0.3), opacity=opacity) : material
    ground = Mesh(PlaneGeometry(width=4.0, height=4.0), mat; receive_shadow=receive)
    ground.rotation = Euler(-pi / 2, 0.0, 0.0)
    add!(scene, ground)
    box = Mesh(BoxGeometry(width=0.8, height=0.8, depth=0.8),
               MeshBasicMaterial(color=Color3(0.8, 0.2, 0.2)); cast_shadow=true)
    box.position = Vec3(0.0, 0.6, 0.0)
    add!(scene, box)
    light = if name == "spot"
        SpotLight(position=Vec3(2.5, 3.0, 1.0), angle=0.6, penumbra=0.0, cast_shadow=true,
                  shadow_pcf_radius=0)
    elseif name == "point"
        PointLight(position=Vec3(1.2, 2.2, 0.6), cast_shadow=true, shadow_pcf_radius=0)
    else
        DirectionalLight(position=Vec3(3.0, 3.0, 1.0), cast_shadow=true, shadow_pcf_radius=0,
                         shadow_intensity=name == "fog_intensity" ? 0.5 : 1.0)
    end
    add!(scene, light)
    return scene
end

_sd_planes(name) = name == "clip" ? [Plane(Vec3(0.0, 0.0, 1.0), 0.45)] : Plane{Float64}[]

function _sd_camera()
    camera = PerspectiveCamera(fov=pi / 4, aspect=1.0, near=0.1, far=100.0)
    camera.position = Vec3(0.0, 4.0, 4.0)
    look_at!(camera, Vec3(0.0, 0.0, 0.0))
    return camera
end

# Linear three.js r186 values at (row, column), rows from the top, 1-based.
# shadow.glsl.js:37-52 writes vec4(color, opacity * (1 - getShadowMask())),
# then premultiplied_alpha_fragment and fog_fragment (rgb only); with
# NormalBlending over the 0.6 grey background a fully shadowed texel is
# 0.6 * (1 - 0.6) + (0.1, 0.0, 0.3) * 0.6 = (0.3, 0.24, 0.42).
const _SD_SHADOWED = [0.3, 0.24, 0.42]
const _SD_ORACLE = Dict(
    "dir" => [(27, 19) => _SD_SHADOWED, (31, 17) => _SD_SHADOWED, (34, 25) => _SD_SHADOWED,
              (10, 32) => [0.6, 0.6, 0.6], (50, 32) => [0.6, 0.6, 0.6]],
    # shadow.intensity 0.5 (shadowmap_pars_fragment.glsl.js:
    # mix(1, shadow, shadowIntensity)), opacity 1 and Fog(3, 9): the fog
    # colour is mixed into rgb only, so the unshadowed ground stays invisible.
    "fog_intensity" => [(27, 19) => [0.376141, 0.404563, 0.606844],
                        (31, 17) => [0.372124, 0.388498, 0.582747],
                        (34, 25) => [0.369413, 0.37765, 0.566476],
                        (50, 32) => [0.6, 0.6, 0.6]],
    "spot" => [(25, 12) => _SD_SHADOWED, (30, 10) => _SD_SHADOWED, (35, 25) => _SD_SHADOWED,
               (50, 32) => [0.6, 0.6, 0.6]],
    "point" => [(24, 13) => _SD_SHADOWED, (30, 13) => _SD_SHADOWED, (35, 25) => _SD_SHADOWED,
                (50, 32) => [0.6, 0.6, 0.6]],
    # The renderer plane z >= -0.45 does not clip ShadowMaterial (shadow.glsl.js
    # has no clipping_planes chunk): rows 26-28 at column 19 lie at z < -0.45.
    "clip" => [(26, 19) => _SD_SHADOWED, (27, 19) => _SD_SHADOWED, (34, 25) => _SD_SHADOWED])
# Shadowed-ground pixel counts in the same three.js images.
const _SD_SHADOW_COUNTS = Dict("dir" => 115, "fog_intensity" => 115, "spot" => 226,
                               "point" => 240, "clip" => 115)

@testset "ShadowMaterial construction (ShadowMaterial.js)" begin
    m = _SD_SM()
    # ShadowMaterial.js:48-60: color 0x000000, transparent true, fog true.
    @test m.color == Color3(0.0, 0.0, 0.0)
    @test m.opacity == 1.0 && m.transparent && m.side === :front
    @test m.depth_test && m.depth_write
    @test Diff3D.material_state(m).fog
    @test Diff3D.material_blending(m) == Diff3D.MaterialBlending()
    @test is_transparent_material(m)
    @test !hasproperty(m, :clipping_planes) && !hasproperty(m, :map) && hasproperty(m, :color)
    @test material_alpha_test(m) == 0.0 && !material_wireframe(m)
    s = _SD_SM(color=Color3(0.2, 0.3, 0.4), opacity=0.25, side=:double, name="catcher",
               fog=false, blending=:additive)
    @test (s.color, s.opacity, s.side) == (Color3(0.2, 0.3, 0.4), 0.25, :double)
    @test Diff3D.material_state(s).name == "catcher" && !Diff3D.material_state(s).fog
    @test Diff3D.material_blending(s).mode === :additive
    # Material.copy / clone: an equal material of the same type.
    @test clone(s) == s && clone(s) isa _SD_SM
    @test isequal(_SD_SM(opacity=0.5), _SD_SM(opacity=0.5))
    @test _SD_SM((getfield(s, f) for f in fieldnames(_SD_SM))...) == s
    @test_throws ArgumentError _SD_SM(opacity=1.5)
    @test_throws ArgumentError _SD_SM(color=(1.0, 0.0, 0.0))
    @test_throws ArgumentError _SD_SM(side=:left)
    @test_throws ArgumentError _SD_SM(transparent=1)
    @test_throws ArgumentError _SD_SM(depth_func=:sometimes)
    @test_throws ArgumentError _SD_SM(blending=:multiply)
end

@testset "ShadowMaterial without shadows, receivers and opaque use" begin
    camera = _sd_camera()
    function scene_without_ground()
        scene = _sd_shadow_scene("dir")
        remove!(scene, scene.children[1])
        return scene
    end
    reference = RenderTarget(64, 64)
    render!(reference, scene_without_ground(), camera; shadows=true)
    # getShadowMask() is 1 without USE_SHADOWMAP and for a mesh whose
    # receiveShadow is false (shadowmask_pars_fragment.glsl.js:5-17), so the
    # alpha `opacity * (1 - mask)` is 0 everywhere: the colour is unchanged.
    for (receive, shadows) in ((true, false), (false, true))
        rt = RenderTarget(64, 64)
        render!(rt, _sd_shadow_scene("dir"; receive=receive), camera; shadows=shadows)
        @test rt.color == reference.color
    end
    # Opaque (transparent = false, NormalBlending): WebGLState.setMaterial
    # disables blending, so the surface takes `color` (alpha is not used).
    # (50, 32) is unshadowed ground and (31, 17) shadowed ground at 64 x 64
    # (see the three.js oracle below).
    opaque = _sd_shadow_scene("dir"; material=_SD_SM(color=Color3(0.1, 0.0, 0.3), transparent=false))
    rt = RenderTarget(64, 64)
    render!(rt, opaque, camera; shadows=true)
    @test rt.color[50, 32, :] == [0.1, 0.0, 0.3] && rt.color[31, 17, :] == [0.1, 0.0, 0.3]
    # render_pooled! and render_tiled! draw an opaque one in `color` as render!
    # does without shadow maps (they take none).
    unshadowed = RenderTarget(64, 64)
    render!(unshadowed, opaque, camera)
    @test unshadowed.color == rt.color
    for pooled in (true, false)
        out = RenderTarget(64, 64)
        pooled ? render_pooled!(out, opaque, camera, RenderCache()) :
                 render_tiled!(out, opaque, camera; tiles=3)
        @test out.color == unshadowed.color
    end
    # render_pooled! and render_tiled! skip transparent meshes, ShadowMaterial
    # among them (docs/src/compatibility.md, Rendering backends).
    plain = RenderTarget(64, 64)
    render!(plain, scene_without_ground(), camera)
    pooled = RenderTarget(64, 64)
    render_pooled!(pooled, _sd_shadow_scene("dir"), camera, RenderCache())
    @test pooled.color == plain.color
    tiled = RenderTarget(64, 64)
    render_tiled!(tiled, _sd_shadow_scene("dir"), camera; tiles=4)
    @test tiled.color == plain.color
    # The mesh's flat_shading does not change it: the mask is per fragment and
    # three.js ShadowMaterial has no flatShading.
    flat_scene = _sd_shadow_scene("dir")
    flat_scene.children[1].flat_shading = true
    a = RenderTarget(64, 64); render!(a, flat_scene, camera; shadows=true)
    b = RenderTarget(64, 64); render!(b, _sd_shadow_scene("dir"), camera; shadows=true)
    @test a.color == b.color
    # render_msaa! with one sample per pixel is render!.
    m = RenderTarget(64, 64); render_msaa!(m, _sd_shadow_scene("dir"), camera; samples=1, shadows=true)
    @test m.color == b.color
    # With 4 samples the per-sample alpha is resolved: a pixel well inside the
    # shadow and one outside it keep their single-sample values.
    m4 = RenderTarget(64, 64); render_msaa!(m4, _sd_shadow_scene("dir"), camera; samples=4, shadows=true)
    @test isapprox(m4.color[31, 17, :], _SD_SHADOWED; atol=1e-9)
    @test isapprox(m4.color[50, 32, :], [0.6, 0.6, 0.6]; atol=1e-9)
end

@testset "ShadowMaterial rejections" begin
    camera = _sd_camera()
    # The soft image model has no shadow maps.
    @test_throws ArgumentError soft_render_scene(_sd_shadow_scene("dir"), camera, 8, 8)
    # Instances, lines and points are not drawn per fragment with a shadow mask.
    for object in (InstancedMesh(PlaneGeometry(), _SD_SM(), 2),
                   LineObject(BufferGeometry([0.0, 0.0, 0.0, 1.0, 0.0, 0.0], Float64[],
                                             Float64[], Int[], 2, 0), _SD_SM()),
                   PointsObject(BufferGeometry([0.0, 0.0, 0.0], Float64[], Float64[], Int[],
                                               1, 0), _SD_SM()))
        scene = Scene()
        add!(scene, object)
        @test_throws ArgumentError render!(RenderTarget(8, 8), scene, camera)
        @test_throws ArgumentError render_pooled!(RenderTarget(8, 8), scene, camera, RenderCache())
        @test_throws ArgumentError render_tiled!(RenderTarget(8, 8), scene, camera; tiles=2)
        mktempdir() do dir
            @test_throws ArgumentError save_webgl_html(joinpath(dir, "x.html"),
                [WebGLExportCase("c", "c", "", scene; camera=camera)]; chrome=false)
        end
    end
    # glTF has no shadow-catcher material; GLTFExporter would write an opaque
    # baseColor material instead.
    mktempdir() do dir
        @test_throws ArgumentError Diff3D.save_gltf(joinpath(dir, "s.glb"), _sd_shadow_scene("dir"))
    end
end

@testset "ShadowMaterial casting, raycasting and animation" begin
    # A ShadowMaterial mesh casts like any mesh (WebGLShadowMap.renderObject
    # draws every visible castShadow object with the depth material).
    scene = Scene()
    caster = Mesh(PlaneGeometry(width=2.0, height=2.0), _SD_SM(); cast_shadow=true)
    add!(scene, caster)
    light = DirectionalLight(position=Vec3(0.0, 0.0, 5.0), cast_shadow=true)
    add!(scene, light)
    @test any(isfinite, compute_shadow_map(scene, light; resolution=16).depth)
    # Mesh.raycast reads only material.side (Mesh.js:330-366).
    rc = Raycaster(Vec3(0.3, 0.6, 5.0), Vec3(0.0, 0.0, -1.0))
    @test length(raycast(rc, scene)) == 1
    back = Raycaster(Vec3(0.3, 0.6, -5.0), Vec3(0.0, 0.0, 1.0))
    @test isempty(raycast(back, scene))
    caster.material = _SD_SM(side=:double)
    @test length(raycast(back, scene)) == 1
    # PropertyBinding writes material.opacity and material.color.
    mesh = Mesh(PlaneGeometry(), _SD_SM(opacity=0.2))
    clip = AnimationClip("fade", 1.0, [
        NumberKeyframeTrack(mesh, "material.opacity", [0.0, 1.0], [0.2, 0.8]),
        NumberKeyframeTrack(mesh, "material.color.g", [0.0, 1.0], [0.0, 1.0])])
    mixer = AnimationMixer(clip)
    mixer_set_time!(mixer, 0.5)
    @test mesh.material isa _SD_SM
    @test mesh.material.opacity ≈ 0.5 && mesh.material.color.g ≈ 0.5
    @test mesh.material.transparent && Diff3D.material_state(mesh.material).fog
end

function _sd_shadow_count(rt)
    count(CartesianIndices((rt.height, rt.width))) do I
        px = rt.color[I[1], I[2], :]
        !all(abs.(px .- 0.6) .< 1e-6) && !(px[1] > px[3] + 0.05)
    end
end

@testset "ShadowMaterial matches three.js r186 ($name)" for name in
        ("dir", "fog_intensity", "spot", "point", "clip")
    images = map((:flat, :smooth)) do shading
        rt = RenderTarget(64, 64)
        render!(rt, _sd_shadow_scene(name), _sd_camera(); shadows=true, shading=shading,
                clipping_planes=_sd_planes(name))
        rt
    end
    # The ground is shaded per fragment in both modes (the fogged box is not:
    # flat shading fogs it per face).
    ground = [!(images[k].color[r, c, 1] > images[k].color[r, c, 3] + 0.05)
              for r in 1:64, c in 1:64, k in 1:2]
    @test ground[:, :, 1] == ground[:, :, 2]
    @test all(images[1].color[r, c, :] == images[2].color[r, c, :]
              for r in 1:64, c in 1:64 if ground[r, c, 1])
    rt = images[1]
    for ((row, col), expected) in _SD_ORACLE[name]
        @test isapprox(rt.color[row, col, :], expected; atol=1e-3)
    end
    # Shadow-map texel edges may move a pixel or two.
    @test abs(_sd_shadow_count(rt) - _SD_SHADOW_COUNTS[name]) <= 3
end

@testset "ShadowMaterial WebGL export" begin
    mktempdir() do dir
        path = joinpath(dir, "shadow.html")
        save_webgl_html(path, [WebGLExportCase("s", "s", "", _sd_shadow_scene("dir");
                                               camera=_sd_camera())]; chrome=false)
        html = read(path, String)
        @test occursin("\"materialType\":\"shadow\"", html)
        @test occursin("o.materialType===\"shadow\"?8:0", html)
        @test occursin("uMaterialMode!=8&&clipped(vWorld)", html)
        @test occursin("uOpacity*(1.0-shadowMask)", html)
        plain = Scene()
        add!(plain, Mesh(BoxGeometry(), MeshBasicMaterial()))
        path2 = joinpath(dir, "plain.html")
        save_webgl_html(path2, [WebGLExportCase("p", "p", "", plain; camera=_sd_camera())];
                        chrome=false)
        html2 = read(path2, String)
        @test !occursin("shadowMask", html2) && !occursin("\"shadow\"?8", html2)
    end
end
