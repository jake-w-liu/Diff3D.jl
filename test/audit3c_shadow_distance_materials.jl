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
    # Lines, points and line-mode instances are not drawn per fragment with a
    # shadow mask (an InstancedMesh of triangles is: see the instancing testset).
    for object in (InstancedMesh(PlaneGeometry(), _SD_SM(), 2; draw_mode=:lines),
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

const _SD_DM = Diff3D.MeshDistanceMaterial

# Mirrors three/distance_oracle.html: a 4 x 4 plane turned 0.3 rad about y,
# the reference position (0.5, 0.3, 1.0) with near 0.5 and far 3.0 (the
# light's world position and shadow camera planes that
# WebGLMaterials.refreshUniformsDistance reads), camera at (0, 0, 3).
function _sd_distance_scene(; fog=false, material=_SD_DM(reference_position=Vec3(0.5, 0.3, 1.0),
                                                        near_distance=0.5, far_distance=3.0))
    scene = Scene(background=Color3(0.0, 0.0, 1.0))
    fog && (scene.fog = Fog(Color3(0.0, 1.0, 0.0), 1.0, 4.0))
    plane = Mesh(PlaneGeometry(width=4.0, height=4.0), material)
    plane.rotation = Euler(0.0, 0.3, 0.0)
    add!(scene, plane)
    camera = PerspectiveCamera(fov=pi / 3, aspect=1.0, near=0.1, far=100.0)
    camera.position = Vec3(0.0, 0.0, 3.0)
    look_at!(camera, Vec3(0.0, 0.0, 0.0))
    return scene, camera
end

# three.js r186 FloatType render-target values at (row, column), rows from the
# top: distance.glsl.js:44-50 writes vec4(saturate((dist - near) / (far - near)), 0, 0, 1).
# The CPU values agree with the whole three.js image to within 3.6e-4.
const _SD_DISTANCE_ORACLE = [(8, 8) => 0.593933, (20, 40) => 0.281536, (32, 32) => 0.262391,
                             (40, 20) => 0.418806, (56, 56) => 0.791852, (32, 10) => 0.49557]

@testset "MeshDistanceMaterial construction (MeshDistanceMaterial.js)" begin
    m = _SD_DM()
    # ShaderLib.js distance uniforms: referencePosition (0, 0, 0), nearDistance 1, farDistance 1000.
    @test m.reference_position == Vec3(0.0, 0.0, 0.0)
    @test (m.near_distance, m.far_distance) == (1.0, 1000.0)
    @test m.side === :front && m.depth_test && m.depth_write && isempty(m.clipping_planes)
    # WebGLPrograms useFog: the distance shader has no fog chunk.
    @test !Diff3D.material_state(m).fog
    @test !is_transparent_material(m) && material_opacity(m) == 1.0
    # MeshDistanceMaterial.js: map, alphaMap and displacementMap null,
    # displacementScale 1, displacementBias 0; Material.alphaTest 0.
    @test m.map === nothing && m.alpha_map === nothing && m.alpha_test == 0.0
    @test m.displacement_map === nothing && m.displacement_scale == 1.0 && m.displacement_bias == 0.0
    @test !hasproperty(m, :fog) && hasproperty(m, :reference_position)
    @test_throws ArgumentError _SD_DM(map=1.0)
    @test_throws ArgumentError _SD_DM(alpha_map="a")
    @test_throws ArgumentError _SD_DM(alpha_test=1.5)
    @test_throws ArgumentError _SD_DM(alpha_test=NaN)
    @test_throws ArgumentError _SD_DM(displacement_map=Color3(0.0, 0.0, 0.0))
    @test_throws ArgumentError _SD_DM(displacement_scale=Inf)
    @test_throws ArgumentError _SD_DM(displacement_bias=true)
    s = _SD_DM(reference_position=Vec3(1.0, 2.0, 3.0), near_distance=0.25, far_distance=4,
               side=:double, name="distance", depth_func=:less)
    @test s.reference_position == Vec3(1.0, 2.0, 3.0) && s.far_distance === 4.0
    @test Diff3D.material_state(s).name == "distance" && Diff3D.material_state(s).depth_func === :less
    # Like MeshDepthMaterial, the struct holds its clipping-plane vector, so
    # == compares that vector by identity; a clone has equal fields.
    c = clone(s)
    @test c isa _SD_DM && all(f -> isequal(getfield(c, f), getfield(s, f)), fieldnames(_SD_DM))
    @test _SD_DM((getfield(s, f) for f in fieldnames(_SD_DM))...) == s
    @test_throws ArgumentError _SD_DM(near_distance=2.0, far_distance=1.0)
    @test_throws ArgumentError _SD_DM(near_distance=NaN)
    @test_throws ArgumentError _SD_DM(far_distance=true)
    @test_throws ArgumentError _SD_DM(reference_position=(0.0, 0.0, 0.0))
    @test_throws ArgumentError _SD_DM(reference_position=Vec3(Inf, 0.0, 0.0))
    @test_throws ArgumentError _SD_DM(side=:left)
    @test_throws MethodError _SD_DM(fog=true)
end

@testset "MeshDistanceMaterial matches three.js r186" begin
    scene, camera = _sd_distance_scene()
    images = Dict{String,Array{Float64,3}}()
    for (label, draw!) in (
            "flat" => rt -> render!(rt, scene, camera),
            "smooth" => rt -> render!(rt, scene, camera; shading=:smooth),
            "msaa" => rt -> render_msaa!(rt, scene, camera; samples=1),
            "pooled" => rt -> render_pooled!(rt, scene, camera, RenderCache()),
            "tiled" => rt -> render_tiled!(rt, scene, camera; tiles=3))
        rt = RenderTarget(64, 64)
        draw!(rt)
        images[label] = copy(rt.color)
        for ((row, col), d) in _SD_DISTANCE_ORACLE
            @test isapprox(rt.color[row, col, :], [d, 0.0, 0.0]; atol=5e-4)
        end
    end
    # Every renderer evaluates the distance per pixel.
    @test images["flat"] == images["smooth"] == images["msaa"] == images["pooled"] == images["tiled"]
    # flat_shading = true does not make it per face.
    scene.children[1].flat_shading = true
    rt = RenderTarget(64, 64)
    render!(rt, scene, camera)
    @test rt.color == images["flat"]
    # Scene fog has no effect (distance.glsl.js has no fog chunk); the renderer
    # plane x >= -0.2 clips it (clipping_planes_fragment): the oracle shows the
    # blue background at (8, 8), (40, 20) and (32, 10) and unchanged values elsewhere.
    fogged, camera = _sd_distance_scene(fog=true)
    rt = RenderTarget(64, 64)
    render!(rt, fogged, camera; clipping_planes=[Plane(Vec3(1.0, 0.0, 0.0), 0.2)])
    for ((row, col), d) in _SD_DISTANCE_ORACLE
        expected = (row, col) in ((8, 8), (40, 20), (32, 10)) ? [0.0, 0.0, 1.0] : [d, 0.0, 0.0]
        @test isapprox(rt.color[row, col, :], expected; atol=5e-4)
    end
    # The material's own clipping planes clip it as well.
    clipped, camera = _sd_distance_scene(material=_SD_DM(reference_position=Vec3(0.5, 0.3, 1.0),
        near_distance=0.5, far_distance=3.0, clipping_planes=[Plane(Vec3(1.0, 0.0, 0.0), 0.2)]))
    rt2 = RenderTarget(64, 64)
    render!(rt2, clipped, camera)
    @test rt2.color == rt.color
end

@testset "MeshDistanceMaterial rejections, raycasting and casting" begin
    scene, camera = _sd_distance_scene()
    @test_throws ArgumentError soft_render_scene(scene, camera, 8, 8)
    for object in (InstancedMesh(PlaneGeometry(), _SD_DM(), 2; draw_mode=:points),
                   PointsObject(BufferGeometry([0.0, 0.0, 0.0], Float64[], Float64[], Int[],
                                               1, 0), _SD_DM()))
        s = Scene()
        add!(s, object)
        @test_throws ArgumentError render!(RenderTarget(8, 8), s, camera)
        mktempdir() do dir
            @test_throws ArgumentError save_webgl_html(joinpath(dir, "x.html"),
                [WebGLExportCase("c", "c", "", s; camera=camera)]; chrome=false)
        end
    end
    mktempdir() do dir
        @test_throws ArgumentError Diff3D.save_gltf(joinpath(dir, "d.glb"), scene)
    end
    rc = Raycaster(Vec3(0.3, 0.6, 5.0), Vec3(0.0, 0.0, -1.0))
    @test length(raycast(rc, scene)) == 1
    caster = Scene()
    add!(caster, Mesh(PlaneGeometry(width=2.0, height=2.0), _SD_DM(); cast_shadow=true))
    light = DirectionalLight(position=Vec3(0.0, 0.0, 5.0), cast_shadow=true)
    add!(caster, light)
    @test any(isfinite, compute_shadow_map(caster, light; resolution=16).depth)
    # PropertyBinding resolves material fields by name.
    mesh = Mesh(PlaneGeometry(), _SD_DM(near_distance=1.0, far_distance=2.0))
    mixer = AnimationMixer(AnimationClip("far", 1.0, [
        NumberKeyframeTrack(mesh, "material.far_distance", [0.0, 1.0], [2.0, 4.0])]))
    mixer_set_time!(mixer, 0.5)
    @test mesh.material isa _SD_DM && mesh.material.far_distance ≈ 3.0
end

@testset "MeshDistanceMaterial WebGL export" begin
    scene, camera = _sd_distance_scene()
    mktempdir() do dir
        path = joinpath(dir, "distance.html")
        save_webgl_html(path, [WebGLExportCase("d", "d", "", scene; camera=camera)]; chrome=false)
        html = read(path, String)
        @test occursin("\"materialType\":\"distance\"", html)
        ref = match(r"\"distanceRef\":\[([^\]]*)\]", html)
        @test ref !== nothing && parse.(Float64, split(ref.captures[1], ',')) == [0.5, 0.3, 1.0]
        @test occursin("\"depthNear\":0.5", html) && occursin("\"depthFar\":3", html)
        @test occursin("if(uMaterialMode==9){", html)
        @test occursin("uniform3v(p,\"uDistanceRef\",o.distanceRef)", html)
        # Animated distances drive the uniforms the viewer reads (depthNear,
        # depthFar), as MeshDepthMaterial's near and far do.
        mesh = scene.children[1]
        clip = AnimationClip("far", 1.0, [
            NumberKeyframeTrack(mesh, "material.far_distance", [0.0, 1.0], [3.0, 4.0])])
        path3 = joinpath(dir, "animated.html")
        save_webgl_html(path3, [WebGLExportCase("a", "a", "", scene; camera=camera,
                                                animations=[clip])]; chrome=false)
        @test occursin("\"property\":\"depthFar\"", read(path3, String))
        plain = Scene()
        add!(plain, Mesh(BoxGeometry(), MeshBasicMaterial()))
        path2 = joinpath(dir, "plain.html")
        save_webgl_html(path2, [WebGLExportCase("p", "p", "", plain; camera=camera)]; chrome=false)
        html2 = read(path2, String)
        @test !occursin("uDistanceRef", html2) && !occursin("distanceRef", html2)
    end
end

# --- Review additions: several shadow-casting lights, instancing, the viewer's
# point-shadow cells, MeshDistanceMaterial maps and displacement, animation.
# Oracles are three.js r186 in headless Chromium (SwiftShader, BasicShadowMap,
# 1024 maps, antialias off, FloatType target read back linear, 64 x 64) for the
# scenes below; three.js keeps its default shadow cameras.

function _sd_multi_scene(name; instanced=false)
    scene = Scene(background=Color3(0.55, 0.6, 0.65))
    name == "fog" && (scene.fog = Fog(Color3(0.9, 0.9, 0.95), 4.0, 12.0))
    mat = _SD_SM(color=Color3(0.3, 0.1, 0.0), opacity=0.8)
    geo = PlaneGeometry(width=5.0, height=5.0)
    ground = instanced ? InstancedMesh(geo, mat, [Mat4{Float64}()]; receive_shadow=true) :
             Mesh(geo, mat; receive_shadow=true)
    # Instance colours do not reach ShadowMaterial (shadow.glsl.js has no color chunk).
    instanced && (ground.instance_colors[1] = Color3(0.0, 1.0, 0.0))
    ground.rotation = Euler(-pi / 2, 0.0, 0.0)
    add!(scene, ground)
    for (size, pos, color) in ((Vec3(1.0, 0.6, 1.0), Vec3(-0.6, 1.0, 0.0), Color3(0.2, 0.7, 0.3)),
                               (Vec3(0.6, 0.6, 0.6), Vec3(0.7, 0.8, 0.4), Color3(0.8, 0.7, 0.1)))
        box = Mesh(BoxGeometry(width=size.x, height=size.y, depth=size.z),
                   MeshBasicMaterial(color=color); cast_shadow=true)
        box.position = pos
        add!(scene, box)
    end
    if name == "point2"
        add!(scene, PointLight(position=Vec3(0.5, 3.0, 0.5), cast_shadow=true,
                               shadow_pcf_radius=0, shadow_intensity=0.6))
    else
        add!(scene, SpotLight(position=Vec3(-2.0, 4.0, 1.5), angle=0.7, penumbra=0.0,
                              cast_shadow=true, shadow_pcf_radius=0, shadow_intensity=0.5))
    end
    add!(scene, DirectionalLight(position=Vec3(1.0, 4.0, 2.0), cast_shadow=true,
                                 shadow_pcf_radius=0, shadow_intensity=0.7))
    camera = PerspectiveCamera(fov=pi / 4, aspect=1.0, near=0.1, far=100.0)
    camera.position = Vec3(0.0, 5.0, 5.0)
    look_at!(camera, Vec3(0.0, 0.0, 0.0))
    return scene, camera
end

# getShadowMask (shadowmask_pars_fragment.glsl.js) multiplies the visibilities,
# each mix(1, shadow, intensity) (shadowmap_pars_fragment.glsl.js); alpha =
# 0.8 (1 - mask) over the (0.55, 0.6, 0.65) background with colour (0.3, 0.1, 0):
# spot only 0.8 * 0.5 = 0.4 -> (0.45, 0.4, 0.39); directional only 0.8 * 0.7 =
# 0.56 -> (0.41, 0.32, 0.286); both 0.8 (1 - 0.5 * 0.3) = 0.68 -> (0.38, 0.26,
# 0.208); point only 0.8 * 0.6 -> (0.43, 0.36, 0.338); point and directional
# 0.8 (1 - 0.4 * 0.3) -> (0.374, 0.248, 0.1924). Each value is the three.js pixel
# at that position; "fog" is "multi" with Fog(4, 12), mixed into rgb only.
const _SD_MULTI_ORACLE = Dict(
    "multi" => [(24, 33) => [0.45, 0.4, 0.39], (32, 53) => [0.45, 0.4, 0.39],
                (31, 35) => [0.38, 0.26, 0.208], (32, 26) => [0.38, 0.26, 0.208],
                (32, 20) => [0.41, 0.32, 0.286], (15, 4) => [0.55, 0.6, 0.65]],
    "point2" => [(29, 12) => [0.43, 0.36, 0.338], (35, 17) => [0.43, 0.36, 0.338],
                 (32, 21) => [0.374, 0.248, 0.1924], (32, 25) => [0.374, 0.248, 0.1924],
                 (31, 35) => [0.41, 0.32, 0.286]],
    "fog" => [(32, 26) => [0.517611, 0.443482, 0.425884],
              (24, 33) => [0.567593, 0.556791, 0.576189],
              (32, 20) => [0.523327, 0.471103, 0.465434]])

@testset "ShadowMaterial composes several shadow-casting lights (three.js r186, $name)" for name in
        ("multi", "point2", "fog")
    # Away from shadow and box outlines every CPU pixel equals the three.js
    # image (worst 5.6e-17 over the interior, Mesh and InstancedMesh alike), and
    # so does every viewer byte. With fog, whose factor varies per pixel, the
    # CPU values at these pixels are within 7.6e-5 of three.js.
    tol = name == "fog" ? 2e-4 : 1e-5
    for instanced in (false, true), shading in (:flat, :smooth)
        scene, camera = _sd_multi_scene(name; instanced=instanced)
        rt = RenderTarget(64, 64)
        render!(rt, scene, camera; shadows=true, shading=shading, shadow_resolution=1024)
        for ((row, col), want) in _SD_MULTI_ORACLE[name]
            @test isapprox(rt.color[row, col, :], want; atol=tol)
        end
    end
end

@testset "No clipping plane clips ShadowMaterial (three.js r186)" begin
    # shadow.glsl.js has no clipping_planes chunk: in three.js a material plane
    # (localClippingEnabled) leaves the "multi" image unchanged, and the renderer
    # plane z >= 0 removes the part of the green box at z < 0 but no ground pixel.
    scene, camera = _sd_multi_scene("multi")
    rt = RenderTarget(64, 64)
    # WebGLClipping.beginShadows drops the renderer planes. The hidden part
    # of the green box still casts the spot shadow at (24, 33).
    for (shading, cache) in ((:flat, nothing), (:smooth, RenderCache()))
        render!(rt, scene, camera; shadows=true, shadow_resolution=1024, shading=shading,
                cache=cache, clipping_planes=[Plane(Vec3(0.0, 0.0, 1.0), 0.0)])
        for ((row, col), want) in _SD_MULTI_ORACLE["multi"]
            @test isapprox(rt.color[row, col, :], want; atol=1e-5)
        end
    end
    @test !hasproperty(_SD_SM(), :clipping_planes)
    @test_throws MethodError _SD_SM(clipping_planes=[Plane(Vec3(1.0, 0.0, 0.0), 0.0)])
end

@testset "ShadowMaterial and MeshDistanceMaterial on InstancedMesh" begin
    # Both three.js shaders transform by instanceMatrix (project_vertex,
    # worldpos_vertex), so an InstancedMesh draws like its instances as meshes.
    scene, camera = _sd_multi_scene("multi")
    iscene, _ = _sd_multi_scene("multi"; instanced=true)
    for draw! in ((rt, s) -> render!(rt, s, camera; shadows=true),
                  (rt, s) -> render!(rt, s, camera; shadows=true, cache=RenderCache()),
                  (rt, s) -> render!(rt, s, camera; shadows=true, shading=:smooth),
                  (rt, s) -> render_msaa!(rt, s, camera; samples=4, shadows=true),
                  (rt, s) -> render_pooled!(rt, s, camera, RenderCache()),
                  (rt, s) -> render_tiled!(rt, s, camera; tiles=3))
        a = RenderTarget(48, 48); draw!(a, scene)
        b = RenderTarget(48, 48); draw!(b, iscene)
        @test a.color == b.color
    end
    # Two instances against two meshes, for the distance material too.
    function pair_scene(material, instanced)
        s = Scene(background=Color3(0.0, 0.0, 1.0))
        offsets = (Vec3(-0.8, 0.0, 0.0), Vec3(0.9, 0.2, -0.5))
        if instanced
            add!(s, InstancedMesh(BoxGeometry(), material,
                                  [Mat4{Float64}(mat4_translation(o.x, o.y, o.z)) for o in offsets]))
        else
            for o in offsets
                m = Mesh(BoxGeometry(), material); m.position = o; add!(s, m)
            end
        end
        return s
    end
    dist = _SD_DM(reference_position=Vec3(0.2, 0.4, 2.0), near_distance=1.0, far_distance=4.0)
    for draw! in ((rt, s) -> render!(rt, s, camera), (rt, s) -> render!(rt, s, camera; shading=:smooth),
                  (rt, s) -> render_msaa!(rt, s, camera; samples=4))
        a = RenderTarget(40, 40); draw!(a, pair_scene(dist, false))
        b = RenderTarget(40, 40); draw!(b, pair_scene(dist, true))
        @test a.color == b.color
    end
    # render_pooled! and render_tiled! shade instances per face: the distance
    # varies across a face, so they reject it rather than flatten it.
    @test_throws ArgumentError render_pooled!(RenderTarget(8, 8), pair_scene(dist, true), camera, RenderCache())
    @test_throws ArgumentError render_tiled!(RenderTarget(8, 8), pair_scene(dist, true), camera; tiles=2)
    mktempdir() do dir
        path = joinpath(dir, "d.html")
        save_webgl_html(path, [WebGLExportCase("d", "d", "", pair_scene(dist, true); camera=camera)];
                        chrome=false)
        @test occursin("\"materialType\":\"distance\"", read(path, String))
        # A transparent instance is exported as its own draw; its colour stays
        # the material colour although the instance colour is green.
        path = joinpath(dir, "t.html")
        save_webgl_html(path, [WebGLExportCase("t", "t", "", iscene; camera=camera)]; chrome=false)
        html = read(path, String)
        @test occursin("\"materialType\":\"shadow\"", html)
        @test occursin("\"color\":" * Diff3D._js_color(Color3(0.3, 0.1, 0.0)), html)
        @test !occursin("\"color\":" * Diff3D._js_color(Color3(0.0, 0.1, 0.0)), html)
    end
end

const _SD_POINT_CELL = "clamp(uv+off,pointAtlasOffset(i)/vec2(4.0,2.0)"

@testset "Viewer point-shadow lookups stay inside their cube face" begin
    # The viewer packs the six point-shadow faces in a 4 x 2 atlas. The
    # bilinear depth taps of a lookup within half a texel of a face edge read
    # the neighbouring face: in the three.js r186 comparison of
    # _sd_shadow_scene("point") the ground pixel (26, 20), whose light-to-point
    # offset has |x| = 0.9997 |y| (the -X/-Y seam), was lit inside the shadow
    # ((203, 203, 203) against three.js (135, 81, 171)). With the taps clamped
    # to the face cell it equals three.js and only 7 outline pixels differ.
    scene, camera = _sd_shadow_scene("point"), _sd_camera()
    mktempdir() do dir
        path = joinpath(dir, "p.html")
        save_webgl_html(path, [WebGLExportCase("p", "p", "", scene; camera=camera)]; chrome=false)
        html = read(path, String)
        @test count(_SD_POINT_CELL, html) == 2
        @test !occursin("shadowDepth0(clamp(uv+off,0.0,1.0),vec2(uShadowTexel[0]*0.25", html)
        # Exports without a shadow-casting point light keep their page bytes.
        dir_scene, _ = _sd_multi_scene("multi")
        path2 = joinpath(dir, "d.html")
        save_webgl_html(path2, [WebGLExportCase("d", "d", "", dir_scene; camera=camera)]; chrome=false)
        @test !occursin(_SD_POINT_CELL, read(path2, String))
    end
    @test Diff3D._web_cases_viewer_features([WebGLExportCase("p", "p", "", scene; camera=camera)]).point_shadows
    lit = Scene(); add!(lit, PointLight(position=Vec3(0.0, 1.0, 0.0)))
    @test !Diff3D._web_cases_viewer_features([WebGLExportCase("l", "l", "", lit; camera=camera)]).point_shadows
end

function _sd_rgba_texture(values)
    data = zeros(1, length(values), 4)
    for (i, v) in enumerate(values)
        data[1, i, :] .= v
    end
    return Texture(data; wrap_s=:clamp, wrap_t=:clamp, filter=:nearest, colorspace=:linear)
end

function _sd_mapped_distance_scene(; maps=true, displacement=true)
    scene = Scene(background=Color3(0.1, 0.2, 0.3))
    # map alpha (255, 51, 255, 179)/255 and alpha-map green (255, 153)/255
    # across u; heights (0, 128, 255, 64)/255 across u.
    material = _SD_DM(reference_position=Vec3(0.4, 1.5, -0.3), near_distance=0.5,
        far_distance=3.5,
        map=maps ? _sd_rgba_texture([(1, 1, 1, 1), (1, 1, 1, 51 / 255), (1, 1, 1, 1),
                                     (1, 1, 1, 179 / 255)]) : nothing,
        alpha_map=maps ? _sd_rgba_texture([(0, 1, 0, 1), (0, 153 / 255, 0, 1)]) : nothing,
        alpha_test=0.5,
        displacement_map=displacement ? _sd_rgba_texture([(0, 0, 0, 1), (128 / 255, 0, 0, 1),
            (1, 0, 0, 1), (64 / 255, 0, 0, 1)]) : nothing,
        displacement_scale=0.6, displacement_bias=0.1,
        clipping_planes=[Plane(Vec3(1.0, 0.0, 0.0), 0.8)])
    plane = Mesh(PlaneGeometry(width=3.0, height=3.0, width_segments=5, height_segments=5), material)
    plane.rotation = Euler(-pi / 2, 0.0, 0.0)
    add!(scene, plane)
    camera = PerspectiveCamera(fov=pi / 4, aspect=1.0, near=0.1, far=100.0)
    camera.position = Vec3(0.0, 3.5, 3.0)
    look_at!(camera, Vec3(0.0, 0.0, 0.0))
    return scene, camera
end
const _SD_MAPPED_PLANES = [Plane(Vec3(0.0, 0.0, -1.0), 0.9)]

# three.js r186 values (FloatType target) of _sd_mapped_distance_scene with the
# renderer plane above: distance.glsl.js runs map_fragment, alphamap_fragment
# and alphatest_fragment on diffuseColor = vec4(1) (map.a * alphaMap.g below 0.5
# discards the second and fourth quarters of u), and its material and renderer
# clipping chunks; displacementmap_vertex lifts the vertices. Every CPU pixel is
# within 2e-3 of three.js, and so is every viewer byte (within 2 of 255).
const _SD_MAPPED_ORACLE = [
    (10, 37) => 0.261665, (14, 40) => 0.229192, (17, 40) => 0.167976, (20, 38) => 0.103009,
    (23, 35) => 0.143754, (25, 41) => 0.153258, (28, 35) => 0.187378, (30, 40) => 0.199684,
    (32, 44) => 0.2471, (35, 35) => 0.284616, (37, 43) => 0.30776]
const _SD_MAPPED_BACKGROUND = [(30, 24), (24, 50), (40, 40), (30, 10), (20, 20)]

@testset "MeshDistanceMaterial maps, alpha test, displacement and clipping (three.js r186)" begin
    scene, camera = _sd_mapped_distance_scene()
    images = map((rt -> render!(rt, scene, camera; clipping_planes=_SD_MAPPED_PLANES),
                  rt -> render!(rt, scene, camera; shading=:smooth, clipping_planes=_SD_MAPPED_PLANES),
                  rt -> render!(rt, scene, camera; cache=RenderCache(), clipping_planes=_SD_MAPPED_PLANES))) do draw!
        rt = RenderTarget(64, 64)
        draw!(rt)
        rt.color
    end
    @test images[1] == images[2] == images[3]
    for ((row, col), d) in _SD_MAPPED_ORACLE
        @test isapprox(images[1][row, col, :], [d, 0.0, 0.0]; atol=2e-3)
    end
    for (row, col) in _SD_MAPPED_BACKGROUND
        @test images[1][row, col, :] == [0.1, 0.2, 0.3]
    end
    # Without the renderer plane, render_pooled!, render_tiled! (which take
    # none) and render_msaa! draw what render! draws.
    plain = RenderTarget(64, 64); render!(plain, scene, camera)
    for draw! in (rt -> render_pooled!(rt, scene, camera, RenderCache()),
                  rt -> render_tiled!(rt, scene, camera; tiles=3),
                  rt -> render_msaa!(rt, scene, camera; samples=1))
        rt = RenderTarget(64, 64); draw!(rt)
        @test rt.color == plain.color
    end
    # Each input matters: without the maps the cut quarters are drawn, and
    # without the displacement the distances change.
    nomaps, _ = _sd_mapped_distance_scene(maps=false)
    a = RenderTarget(64, 64); render!(a, nomaps, camera; clipping_planes=_SD_MAPPED_PLANES)
    # (Distance pixels have blue 0; the background has blue 0.3.)
    @test count(==(0.0), a.color[:, :, 3]) > count(==(0.0), images[1][:, :, 3])
    flat, _ = _sd_mapped_distance_scene(displacement=false)
    b = RenderTarget(64, 64); render!(b, flat, camera; clipping_planes=_SD_MAPPED_PLANES)
    @test maximum(abs.(b.color .- images[1])) > 0.05
    # A caster with this material casts the cut-out shape (WebGLShadowMap
    # getDepthMaterial copies map, alphaMap and alphaTest into the depth material).
    m = scene.children[1]
    function caster_depth(material)
        s = Scene()
        c = Mesh(PlaneGeometry(width=3.0, height=3.0, width_segments=5, height_segments=5),
                 material; cast_shadow=true)
        c.rotation = m.rotation
        add!(s, c)
        light = DirectionalLight(position=Vec3(0.0, 5.0, 0.0), cast_shadow=true)
        add!(s, light)
        return compute_shadow_map(s, light; resolution=32).depth
    end
    @test count(isfinite, caster_depth(m.material)) < count(isfinite, caster_depth(_SD_DM()))
    # Viewer: mode 9 runs mode 2's alpha test before writing the distance.
    mktempdir() do dir
        path = joinpath(dir, "m.html")
        save_webgl_html(path, [WebGLExportCase("m", "m", "", scene; camera=camera,
                                               clipping_planes=_SD_MAPPED_PLANES)]; chrome=false)
        @test occursin("if(distanceAlpha<uAlphaTest) discard;", read(path, String))
    end
    # An instance draws the displaced geometry, as a mesh at the same place does.
    function drawn(object)
        s = Scene()
        object.rotation = m.rotation
        add!(s, object)
        target = RenderTarget(24, 24)
        render!(target, s, camera)
        return copy(target.color), copy(target.depth)
    end
    instance = drawn(InstancedMesh(PlaneGeometry(), m.material, 1))
    single = drawn(Mesh(PlaneGeometry(), m.material))
    @test instance[1] ≈ single[1] atol = 1e-12
    @test count(isfinite, instance[2]) == count(isfinite, single[2]) > 0
end

@testset "MeshDistanceMaterial reference_position animation" begin
    # PropertyBinding sets material.referencePosition, a Vector3; a vector track
    # on it raised a MethodError (it was converted to a colour).
    mesh = Mesh(PlaneGeometry(), _SD_DM())
    clip = AnimationClip("ref", 1.0, AbstractKeyframeTrack[
        KeyframeTrack(mesh, "material.reference_position", [0.0, 1.0],
                      [Vec3(0.0, 0.0, 0.0), Vec3(2.0, -4.0, 6.0)]),
        NumberKeyframeTrack(mesh, "material.near_distance", [0.0, 1.0], [1.0, 2.0])])
    mixer = AnimationMixer(clip)
    mixer_set_time!(mixer, 0.5)
    @test mesh.material isa _SD_DM
    @test mesh.material.reference_position == Vec3(1.0, -2.0, 3.0)
    @test mesh.material.near_distance ≈ 1.5
    camera = PerspectiveCamera(fov=pi / 3, aspect=1.0, near=0.1, far=100.0)
    camera.position = Vec3(0.0, 0.0, 3.0)
    # A non-finite position cannot be animated in (tracks reject it), and one
    # built with the positional constructor is caught when the material is drawn.
    @test_throws ArgumentError KeyframeTrack(mesh, "material.reference_position", [0.0, 1.0],
                                             [Vec3(NaN, 0.0, 0.0), Vec3(NaN, 0.0, 0.0)])
    good = _SD_DM()
    bad_material = _SD_DM(Vec3(NaN, 0.0, 0.0), 1.0, 2.0, nothing, nothing, 0.0, nothing,
                          1.0, 0.0, :front, true, true, Plane{Float64}[], good.state)
    bad_scene = Scene(); add!(bad_scene, Mesh(PlaneGeometry(), bad_material))
    @test_throws ArgumentError render!(RenderTarget(8, 8), bad_scene, camera)
    # The viewer drives uDistanceRef, uDepthNear and uDepthFar from these
    # tracks: in headless Chromium a clip holding reference (1.2, 1, -0.8), near
    # 0.5 and far 2.5 draws, away from the plane outline, the bytes of render!
    # with those values on the material.
    s = Scene(); add!(s, mesh)
    mktempdir() do dir
        path = joinpath(dir, "a.html")
        save_webgl_html(path, [WebGLExportCase("a", "a", "", s; camera=camera,
                                               animations=[clip])]; chrome=false)
        html = read(path, String)
        @test occursin("\"property\":\"distanceRef\"", html)
        @test occursin("\"property\":\"depthNear\"", html)
    end
end
