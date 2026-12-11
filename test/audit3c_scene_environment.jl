using Test, Diff3D

# Scene.environment and textured Scene.background
# against three.js r186 (src/scenes/Scene.js, src/renderers/WebGLRenderer.js,
# src/renderers/webgl/WebGLBackground.js, WebGLMaterials.js). Pixel oracles are
# readPixels-equivalent screenshots of three.js r186 in headless Chromium
# (SwiftShader, 64x64, outputColorSpace = LinearSRGBColorSpace, no tone
# mapping, antialias off unless stated); matrix oracles were printed by
# three.js r186 under Node.

const _SE = Diff3D

# Linear face colours (+x, -x, +y, -y, +z, -z) of the test cube texture.
const _SE_FACES = (Color3(1.0, 0.2, 0.2), Color3(0.2, 1.0, 0.2), Color3(0.2, 0.2, 1.0),
                   Color3(1.0, 1.0, 0.2), Color3(0.2, 1.0, 1.0), Color3(1.0, 0.2, 1.0))

function _se_cube(n::Int=64)
    return CubeTexture(ntuple(i -> begin
        data = zeros(n, n, 3)
        data[:, :, 1] .= _SE_FACES[i].r
        data[:, :, 2] .= _SE_FACES[i].g
        data[:, :, 3] .= _SE_FACES[i].b
        Texture(data; colorspace=:linear, filter=:bilinear)
    end, 6))
end

@noinline function _se_cached_environment_refs()
    cube = _se_cube(16)
    map = _SE._cube_uv_map(cube)
    return (WeakRef.(cube.faces)..., WeakRef(map.data))
end

@testset "PMREM cache follows texture lifetimes and edits" begin
    cube = _se_cube(16)
    map = _SE._cube_uv_map(cube)
    references = _se_cached_environment_refs()
    GC.gc(true)
    @test _SE._cube_uv_map(cube) === map
    GC.gc(true)
    @test all(ref -> ref.value === nothing, references)

    shared = CubeTexture((cube.faces[1], _se_cube(16).faces[2:end]...))
    @test _SE._cube_uv_map(shared) !== map
    before = _SE._cube_uv_map(cube)
    cube.faces[2].data[:, :, 1] .= 0.75
    after = _SE._cube_uv_map(cube)
    @test after !== before && after.data != before.data
    cube.faces[2].mag_filter = :nearest
    @test _SE._cube_uv_map(cube) !== after
end

@testset "Seamless cube sampling respects face data and filtering" begin
    linear = 0.5
    srgb = _SE.linear_to_srgb(linear)
    mixed = CubeTexture(ntuple(i -> i in (3, 5) ?
        Texture(fill(srgb, 2, 2, 3); colorspace=:srgb) :
        Texture(fill(linear, 2, 2, 3); colorspace=:linear), 6))
    for d in (Vec3(1.0, 1.0, 0.0), Vec3(0.999, 1.0, 0.0), Vec3(1.0, 1.0, 1.0))
        color = _SE._sample_cube_seamless(mixed, d)
        @test all(channel -> isapprox(channel, linear; atol=2eps(linear), rtol=0),
                  (color.r, color.g, color.b))
    end

    pixels = reshape([0.0, 0.0, 1.0, 1.0], 2, 2, 1)
    face = Texture(pixels; filter=:bilinear, mag_filter=:nearest)
    cube = CubeTexture(ntuple(_ -> face, 6))
    @test _SE._sample_cube_seamless(cube, Vec3(1.0, 0.0, 0.0)).r == 1.0
    @test sample_cube(cube, Vec3(1.0, 0.0, 0.0)).r == 0.5

    for dims in ((0, 2, 3), (2, 0, 3), (2, 2, 0))
        invalid = Texture(zeros(dims))
        valid = Texture(fill(0.5, 2, 2, 3))
        bad_origin = CubeTexture(ntuple(i -> i == 1 ? invalid : valid, 6))
        bad_neighbor = CubeTexture(ntuple(i -> i == 3 ? invalid : valid, 6))
        @test_throws ArgumentError _SE._sample_cube_seamless(bad_origin, Vec3(1.0, 0.0, 0.0))
        @test_throws ArgumentError _SE._sample_cube_seamless(bad_neighbor, Vec3(1.0, 1.0, 0.0))
    end
end

# Patterned linear faces: smooth gradients that differ per face, every value
# k/255 (so three.js's 8-bit upload holds them exactly), and a bright square
# near each face's top-left corner, so a flipped or swapped face shows. The
# three.js pages upload the mirror image (+x and -x swapped, every face flipped
# left-right), since three.js mirrors CubeTexture lookups in x.
function _se_pattern_cube(n::Int=32; seed::Int=1, colorspace::Symbol=:linear)
    q(x) = round(Int, clamp(x, 0, 1) * 255) / 255
    bases = ((0.9, 0.2, 0.1), (0.1, 0.8, 0.2), (0.2, 0.3, 0.9),
             (0.9, 0.9, 0.2), (0.2, 0.9, 0.9), (0.8, 0.2, 0.8))
    return CubeTexture(ntuple(i -> begin
        data = zeros(n, n, 3)
        b = bases[i]
        for r in 1:n, c in 1:n
            x = (c - 0.5) / n
            y = (r - 0.5) / n
            data[r, c, 1] = q(b[1] * (0.55 + 0.45x))
            data[r, c, 2] = q(b[2] * (0.55 + 0.45y))
            data[r, c, 3] = q(b[3] * (0.6 + 0.4 * sin(3x + 2y + seed)))
        end
        m = max(1, n ÷ 8)
        data[m:2m, m:2m, :] .= 1.0
        Texture(data; colorspace=colorspace, filter=:bilinear)
    end, 6))
end

function _se_camera()
    camera = PerspectiveCamera(fov=deg2rad(45.0), aspect=1.0, near=0.1, far=100.0)
    camera.position = Vec3(0.0, 0.0, 4.0)
    look_at!(camera, Vec3(0.0, 0.0, 0.0))
    return camera
end

_se_sphere(material) =
    Mesh(SphereGeometry(radius=1.0, width_segments=32, height_segments=16), material)

_se_metal(; kwargs...) = MeshStandardMaterial(; color=Color3(1.0, 1.0, 1.0), metalness=1.0,
                                              roughness=0.0, kwargs...)

function _se_bytes(scene, camera; shading=:smooth, size=64)
    target = RenderTarget(size, size)
    render!(target, scene, camera; shading=shading)
    return Int.(render_to_rgb8(target))
end

# Every CPU path that shades triangle meshes; each returns the target colours.
const _SE_PATHS = (
    ("render! flat", (t, s, c) -> render!(t, s, c)),
    ("render! smooth", (t, s, c) -> render!(t, s, c; shading=:smooth)),
    ("render! cached", (t, s, c) -> render!(t, s, c; cache=RenderCache())),
    ("render_msaa!", (t, s, c) -> render_msaa!(t, s, c; samples=4)),
    ("render_pooled!", (t, s, c) -> render_pooled!(t, s, c, RenderCache())),
    ("render_tiled!", (t, s, c) -> render_tiled!(t, s, c; tiles=2)),
)

function _se_path_colors(path, scene, camera; size=24)
    target = RenderTarget(size, size)
    path(target, scene, camera)
    return copy(target.color)
end

@testset "Scene environment properties follow three.js Scene" begin
    scene = Scene()
    # Scene.js constructor: environment null, environmentIntensity 1,
    # environmentRotation a zero Euler.
    @test scene.environment === nothing
    @test scene.environment_intensity === 1.0
    @test scene.environment_rotation == Euler(0.0, 0.0, 0.0, :XYZ)
    # The state is out of line and stays uncreated until a property is set.
    @test getfield(scene, :_scene) === nothing
    @test all(name -> name in propertynames(scene),
              (:environment, :environment_intensity, :environment_rotation))
    @test hasproperty(scene, :environment)
    cube = _se_cube(4)
    scene.environment = cube
    @test scene.environment === cube
    scene.environment_intensity = 2
    @test scene.environment_intensity === 2.0
    scene.environment_rotation = Euler(0.1, 0.2, 0.3, :ZYX)
    @test scene.environment_rotation == Euler(0.1, 0.2, 0.3, :ZYX)
    scene.environment = nothing
    @test scene.environment === nothing
    @test_throws ArgumentError (scene.environment = Texture(zeros(2, 2, 3)))
    @test_throws ArgumentError (scene.environment_intensity = NaN)
    @test_throws ArgumentError (scene.environment_intensity = true)
    @test_throws ArgumentError (scene.environment_rotation = Euler(Inf, 0.0, 0.0))
    @test_throws ArgumentError (scene.environment_rotation = Euler(0.0, 0.0, 0.0, :ABC))
    @test_throws ArgumentError (scene.environment_rotation = (0.0, 0.0, 0.0))
    keyword = Scene(environment=cube, environment_intensity=0.5,
                    environment_rotation=Euler(0.0, 1.0, 0.0))
    @test keyword.environment === cube && keyword.environment_intensity === 0.5
    @test keyword.environment_rotation == Euler(0.0, 1.0, 0.0)
    # Default keywords create no state.
    @test getfield(Scene(environment_intensity=1.0), :_scene) === nothing
    # Every earlier positional field layout still builds a scene.
    base = (Vec3(), Euler(), Vec3(1.0, 1.0, 1.0), nothing, AbstractObject3D[], true, "S", 7,
            Color3(0.0, 0.0, 0.0), nothing)
    for extra in ((), (0.0,), (0.0, Layers()), (0.0, Layers(), nothing),
                  (0.0, Layers(), nothing, nothing))
        positional = Scene(base..., extra...)
        @test positional.environment === nothing && positional.id == 7
    end
end

@testset "copy! and clone copy the environment as three.js Scene.copy" begin
    cube = _se_cube(4)
    source = Scene(environment=cube, environment_intensity=0.25,
                   environment_rotation=Euler(0.0, 0.5, 0.0))
    copied = clone(source)
    # Scene.js copy: environment.clone(), intensity and rotation copied.
    @test copied.environment isa CubeTexture && copied.environment !== cube
    @test copied.environment.faces[1] !== cube.faces[1]
    @test copied.environment.faces[3].data == cube.faces[3].data
    @test copied.environment_intensity === 0.25
    @test copied.environment_rotation == Euler(0.0, 0.5, 0.0)
    # The clone owns its state: changing it leaves the source alone.
    copied.environment_intensity = 3.0
    @test source.environment_intensity === 0.25
    # A source without an environment leaves the destination's environment
    # (`if ( source.environment !== null )`) and resets intensity and rotation.
    dest = Scene(environment=cube, environment_intensity=4.0)
    copy!(dest, Scene())
    @test dest.environment === cube
    @test dest.environment_intensity === 1.0
    @test dest.environment_rotation == Euler()
end

@testset "Standard and Physical materials take the scene environment on every CPU path" begin
    cube = _se_cube(8)
    camera = _se_camera()
    for make in ((; kw...) -> _se_metal(; kw...),
                 (; kw...) -> MeshPhysicalMaterial(; color=Color3(0.9, 0.8, 0.7),
                                                   metalness=0.6, roughness=0.3,
                                                   clearcoat=0.5, kw...))
        # WebGLRenderer.js:2209 `material.envMap || environment` and :2736-2740
        # (envMapIntensity = scene.environmentIntensity): the scene environment
        # renders as the material's own envmap with that intensity would.
        own = Scene(); add!(own, _se_sphere(make(envmap=cube, env_map_intensity=0.7)))
        shared = Scene(environment=cube, environment_intensity=0.7)
        add!(shared, _se_sphere(make()))
        for (name, path) in _SE_PATHS
            @test _se_path_colors(path, own, camera) == _se_path_colors(path, shared, camera) ||
                  (println("environment mismatch on $name"); false)
        end
        @test soft_render_scene(own, camera, 16, 16) == soft_render_scene(shared, camera, 16, 16)
        # A material with its own envmap keeps it and its own intensity.
        other = _se_cube(8)
        both = Scene(environment=other, environment_intensity=5.0)
        add!(both, _se_sphere(make(envmap=cube, env_map_intensity=0.7)))
        @test _se_path_colors(_SE_PATHS[2][2], both, camera) ==
              _se_path_colors(_SE_PATHS[2][2], own, camera)
    end
    # InstancedMesh draws take it too.
    geo = SphereGeometry(radius=0.5, width_segments=16, height_segments=8)
    function instanced_scene(material, environment)
        scene = Scene(environment=environment, environment_intensity=0.6)
        im = InstancedMesh(geo, material, 2)
        im.instance_matrices[1] = mat4_translation(-0.6, 0.0, 0.0)
        im.instance_matrices[2] = mat4_translation(0.6, 0.0, 0.0)
        add!(scene, im)
        return scene
    end
    own = instanced_scene(_se_metal(envmap=cube, env_map_intensity=0.6), nothing)
    shared = instanced_scene(_se_metal(), cube)
    for (name, path) in _SE_PATHS
        @test _se_path_colors(path, own, camera) == _se_path_colors(path, shared, camera) ||
              (println("instanced environment mismatch on $name"); false)
    end
end

@testset "environment_rotation rotates the lookup as three.js envMapRotation" begin
    # three.js r186: Matrix3.setFromMatrix4(Matrix4.makeRotationFromEuler(e))
    # .transpose() (WebGLMaterials.js:245), column-major, and that matrix
    # applied to (0.2, -0.5, 0.8).
    oracles = (
        (Euler(0.3, 0.9, 0.2, :XYZ),
         (0.6092191543550328, -0.12349483641187213, 0.7833269096274834,
          0.41667062462410487, 0.8903036127316221, -0.18369830628609546,
          -0.6747129853073061, 0.43830183953142016, 0.5938466846931758),
         Vec3(-0.6262618696868908, -0.1192093020230493, 0.7235918828230852)),
        (Euler(0.3, 0.9, 0.2, :ZYX),
         (0.6092191543550328, 0.03707850266673002, 0.792134588694959,
          0.12349483641187213, 0.9822831144367764, -0.14095711571961095,
          -0.7833269096274834, 0.18369830628609546, 0.5938466846931758),
         Vec3(-0.5665651150369163, -0.33676721165616585, 0.703982823353338)),
    )
    for (euler, elements, expected) in oracles
        env = _SE._RotatedEnvironmentMap(_se_cube(2), euler)
        v = _SE._environment_lookup(env, Vec3(0.2, -0.5, 0.8))
        @test norm(v - expected) < 1e-14
        scene = Scene(environment=_se_cube(2), environment_rotation=euler)
        add!(scene, _se_sphere(_se_metal()))
        json = _SE._web_case_json(WebGLExportCase("r", "R", "", scene; camera=_se_camera()))
        m = match(r"\"envRotation\":\[([^\]]*)\]", json)
        @test m !== nothing
        written = parse.(Float64, split(m.captures[1], ','))
        @test isapprox(written, collect(elements); atol=1e-15)
    end
    # A zero rotation samples exactly as the material's own map: the material
    # copy holds the CubeTexture itself.
    cube = _se_cube(2)
    @test _SE._scene_render_environment(Scene(environment=cube)) === cube
    @test _SE._scene_render_environment(Scene()) === nothing
end

@testset "CPU environment render matches three.js r186 pixels" begin
    # three.js r186 page: the same cube (face images swapped +x <-> -x, since
    # three.js mirrors cube lookups in x, WebGLMaterials.js:248-252), a
    # metalness 1 / roughness 0 white MeshStandardMaterial sphere with no
    # envMap under scene.environment, and the camera of `_se_camera`. Pixels
    # (row, column) away from cube-face seams; seam pixels differ where the
    # face boundary falls inside a pixel (at most 93 of 4096 pixels over 8
    # levels; away from seams the worst difference is 1 level).
    points = ((33, 33), (33, 21), (21, 33), (45, 33), (33, 45), (27, 27), (39, 27))
    oracles = (
        (Euler(), 1.0, ((51, 255, 255), (51, 255, 51), (51, 51, 255), (255, 255, 51),
                        (255, 51, 51), (51, 255, 255), (51, 255, 255))),
        (Euler(), 0.5, ((25, 128, 128), (25, 127, 25), (25, 25, 127), (127, 127, 25),
                        (127, 25, 25), (25, 128, 128), (25, 128, 128))),
        (Euler(0.3, 0.9, 0.2), 1.0, ((51, 255, 51), (51, 255, 51), (51, 51, 255),
                                     (255, 255, 51), (51, 255, 255), (51, 51, 255),
                                     (51, 255, 51))),
    )
    for (rotation, intensity, expected) in oracles
        scene = Scene(environment=_se_cube(), environment_intensity=intensity,
                      environment_rotation=rotation)
        add!(scene, _se_sphere(_se_metal()))
        bytes = _se_bytes(scene, _se_camera())
        for ((row, col), want) in zip(points, expected)
            got = (bytes[row, col, 1], bytes[row, col, 2], bytes[row, col, 3])
            # 1 level: rounding of 0.5 * 0.2 * 255 = 25.5.
            @test maximum(abs.(got .- want)) <= 1
        end
    end
end

# Pixels (row, column) inside the sphere of `_se_camera`, away from its silhouette.
const _SE_SPHERE_POINTS = ((33, 33), (22, 33), (44, 33), (33, 22), (33, 44), (25, 25), (41, 41))

_se_fine_sphere(material) =
    Mesh(SphereGeometry(radius=1.0, width_segments=48, height_segments=24), material)

function _se_check_sphere(bytes, expected; tolerance=1)
    for ((row, col), want) in zip(_SE_SPHERE_POINTS, expected)
        got = (bytes[row, col, 1], bytes[row, col, 2], bytes[row, col, 3])
        @test maximum(abs.(got .- want)) <= tolerance
    end
end

@testset "Lambert and Phong take the scene environment's PMREM irradiance" begin
    # WebGLRenderer.js:2205-2209: a Lambert or Phong material without an envMap
    # gets the scene environment as a PMREM (usePMREM), so envmap_fragment adds
    # no reflection (ENVMAP_TYPE_CUBE_UV) and lights_fragment_maps adds
    # getIBLIrradiance(normal) = PI * textureCubeUV(envMap, envMapRotation * n, 1)
    # * environmentIntensity to the indirect diffuse light. Oracles: three.js
    # r186 pages with the mirrored `_se_pattern_cube()` as scene.environment and
    # a 48x24 sphere seen by `_se_camera`. Over the whole image the worst
    # difference is 1 level except at two silhouette pixels.
    camera = _se_camera()
    cases = (
        (MeshLambertMaterial(color=Color3(0.9, 0.7, 0.5)), 1.0, Euler(),
         ((64, 103, 41), (56, 90, 46), (82, 110, 34), (53, 108, 44), (83, 90, 34),
          (50, 98, 47), (89, 100, 31))),
        (MeshPhongMaterial(color=Color3(0.6, 0.8, 0.7), shininess=40.0), 1.0, Euler(),
         ((43, 117, 58), (38, 103, 64), (54, 126, 47), (36, 124, 61), (55, 103, 47),
          (33, 112, 66), (59, 114, 44))),
        (MeshLambertMaterial(color=Color3(1.0, 1.0, 1.0)), 0.6, Euler(0.0, 1.2, 0.4),
         ((29, 81, 51), (30, 68, 59), (35, 91, 41), (35, 74, 48), (30, 87, 55),
          (33, 67, 56), (33, 93, 47))),
    )
    for (material, intensity, rotation, expected) in cases
        scene = Scene(environment=_se_pattern_cube(), environment_intensity=intensity,
                      environment_rotation=rotation)
        add!(scene, _se_fine_sphere(material))
        _se_check_sphere(_se_bytes(scene, camera), expected)
    end
    # With lights, an ambient-occlusion map (which attenuates the irradiance
    # with the rest of the indirect diffuse light), an sRGB colour map, and a
    # rotated, scaled environment; and on 16-wide faces (CUBEUV_MAX_MIP 4).
    q(x) = round(Int, clamp(x, 0, 1) * 255) / 255
    ao = [q(0.25 + 0.7 * ((r + c) % 4) / 3) for r in 1:8, c in 1:8, _ in 1:3]
    albedo = zeros(8, 8, 3)
    for r in 1:8, c in 1:8
        albedo[r, c, :] .= (q(0.3 + 0.08c), q(0.2 + 0.09r), q(0.5))
    end
    function lit_scene(material, environment; rotation=Euler(), intensity=1.0)
        scene = Scene(environment=environment, environment_rotation=rotation,
                      environment_intensity=intensity)
        add!(scene, _se_fine_sphere(material))
        add!(scene, AmbientLight(color=Color3(1.0, 0.9, 0.8), intensity=0.3))
        sun = DirectionalLight(color=Color3(1.0, 1.0, 1.0), intensity=1.2)
        sun.position = Vec3(2.0, 3.0, 4.0)
        add!(scene, sun)
        return scene
    end
    lambert_ao = MeshLambertMaterial(color=Color3(0.9, 0.8, 0.7),
                                     ao_map=Texture(ao; colorspace=:linear), ao_map_intensity=0.8)
    _se_check_sphere(_se_bytes(lit_scene(lambert_ao, _se_pattern_cube()), camera),
                     ((130, 160, 104), (140, 163, 122), (92, 109, 61), (110, 162, 99),
                      (138, 140, 94), (117, 152, 109), (104, 109, 67)))
    phong_map = MeshPhongMaterial(color=Color3(1.0, 1.0, 1.0),
                                  map=Texture(albedo; colorspace=:srgb), shininess=30.0)
    _se_check_sphere(_se_bytes(lit_scene(phong_map, _se_pattern_cube();
                                         rotation=Euler(0.5, -0.7, 0.1), intensity=1.4),
                               camera),
                     ((50, 79, 41), (51, 53, 48), (46, 107, 30), (30, 81, 40), (73, 72, 38),
                      (36, 60, 46), (64, 93, 32)))
    white = MeshLambertMaterial(color=Color3(1.0, 1.0, 1.0))
    small = Scene(environment=_se_pattern_cube(16; seed=2)); add!(small, _se_fine_sphere(white))
    _se_check_sphere(_se_bytes(small, camera),
                     ((73, 147, 58), (64, 129, 64), (92, 157, 50), (61, 155, 58), (93, 129, 53),
                      (57, 141, 63), (100, 143, 49)))
    # Faces narrower than 16 texels: PMREMGenerator still samples 16-texel
    # tiles (LOD_MIN 4) that the 4 * cubeSize-high atlas does not hold, and
    # three.js r186 reads the atlas's unwritten texels: black.
    tiny_faces = Scene(environment=_se_pattern_cube(8; seed=3))
    add!(tiny_faces, _se_fine_sphere(white))
    _se_check_sphere(_se_bytes(tiny_faces, camera), ntuple(_ -> (0, 0, 0), 7))
    # Every path renders it: the default-shading paths as render! does, the
    # smooth one and the multisampled one with the light added.
    for material in (MeshLambertMaterial(color=Color3(0.9, 0.7, 0.5)),
                     MeshPhongMaterial(color=Color3(0.6, 0.8, 0.7)))
        scene = Scene(environment=_se_pattern_cube(16), environment_intensity=0.8)
        add!(scene, _se_sphere(material))
        dark = Scene(); add!(dark, _se_sphere(material))
        reference = _se_path_colors(_SE_PATHS[1][2], scene, camera)
        @test reference != _se_path_colors(_SE_PATHS[1][2], dark, camera)
        for (name, path) in _SE_PATHS
            name in ("render! cached", "render_pooled!", "render_tiled!") || continue
            @test _se_path_colors(path, scene, camera) == reference ||
                  (println("Lambert/Phong environment mismatch on $name"); false)
        end
        @test isapprox(_se_path_colors(_SE_PATHS[4][2], scene, camera)[12, 12, :],
                       reference[12, 12, :]; atol=0.02)
        @test _se_path_colors(_SE_PATHS[2][2], scene, camera) !=
              _se_path_colors(_SE_PATHS[2][2], dark, camera)
        soft = soft_render_scene(scene, camera, 12, 12)
        @test all(isfinite, soft) && soft != soft_render_scene(dark, camera, 12, 12)
        @test occursin("\"envIrradiance\":{",
                       _SE._web_case_json(WebGLExportCase("l", "L", "", scene; camera=camera)))
    end
    # With their own envmap they keep it (classic reflection, no irradiance).
    own = Scene(); add!(own, _se_sphere(MeshPhongMaterial(envmap=_se_cube(8))))
    lit = Scene(environment=_se_pattern_cube(16))
    add!(lit, _se_sphere(MeshPhongMaterial(envmap=_se_cube(8))))
    @test _se_path_colors(_SE_PATHS[2][2], lit, camera) ==
          _se_path_colors(_SE_PATHS[2][2], own, camera)
    @test !occursin("envIrradiance",
                    _SE._web_case_json(WebGLExportCase("o", "O", "", lit; camera=camera)))
    # Materials three.js does not give the environment (WebGLRenderer.js:2205:
    # only Standard, Lambert and Phong) ignore it.
    basic = Scene(environment=_se_cube(2)); add!(basic, _se_sphere(MeshBasicMaterial()))
    plain = Scene(); add!(plain, _se_sphere(MeshBasicMaterial()))
    @test _se_path_colors(_SE_PATHS[1][2], basic, camera) ==
          _se_path_colors(_SE_PATHS[1][2], plain, camera)
    # PMREMGenerator's face planes have a one-texel border of texel size
    # 1 / (size - 2): faces narrower than 4 texels cannot be prefiltered.
    tiny = Scene(environment=_se_cube(2)); add!(tiny, _se_sphere(MeshLambertMaterial()))
    @test_throws ArgumentError render!(RenderTarget(8, 8), tiny, camera)
end

function _se_page(scene)
    path = tempname() * ".html"
    save_webgl_html(path, [WebGLExportCase("p", "P", "", scene; camera=_se_camera())];
                    chrome=false)
    text = read(path, String)
    rm(path)
    return text
end

@testset "Viewer export carries the environment and its rotation" begin
    # Viewer vs three.js r186 (antialias on both): worst difference 47 levels
    # at silhouette and seam pixels, mean 0.23 levels, 5 levels inside the
    # sphere; the rotated case renders through the uEnvRotation rewrite.
    plain = Scene(environment=_se_cube(2)); add!(plain, _se_sphere(_se_metal()))
    json = _SE._web_case_json(WebGLExportCase("p", "P", "", plain; camera=_se_camera()))
    @test occursin("\"envTexture\":{", json)
    @test !occursin("\"envRotation\"", json)
    @test !occursin("uEnvRotation", _se_page(plain))
    rotated = Scene(environment=_se_cube(2), environment_rotation=Euler(0.0, 0.4, 0.0))
    add!(rotated, _se_sphere(_se_metal()))
    @test occursin("uniform mat3 uEnvRotation", _se_page(rotated))
end

# ------------------------- Texture backgrounds -------------------------

# 4x4 linear cells (row 1 is the top of the image), as the three.js page's
# canvas texture (NearestFilter, ClampToEdge).
function _se_cells(; kwargs...)
    data = zeros(4, 4, 3)
    for r in 0:3, c in 0:3
        data[r + 1, c + 1, :] .= (0.1 + 0.25c, 0.15 + 0.2r, isodd(r + c) ? 0.9 : 0.2)
    end
    return Texture(data; colorspace=:linear, filter=:nearest, wrap_s=:clamp, wrap_t=:clamp,
                   kwargs...)
end

# Camera at the origin looking at the corner where +x, +y and -z meet.
function _se_corner_camera()
    camera = PerspectiveCamera(fov=deg2rad(45.0), aspect=1.0, near=0.1, far=100.0)
    camera.position = Vec3(0.0, 0.0, 0.0)
    look_at!(camera, Vec3(1.0, 0.8, -1.0))
    return camera
end

function _se_ortho_camera()
    camera = OrthographicCamera(left=-1.0, right=1.0, top=1.0, bottom=-1.0, near=0.1,
                                far=100.0)
    camera.position = Vec3(0.2, 0.1, 4.0)
    look_at!(camera, Vec3(0.2, 0.1, 0.0))
    return camera
end

# Pixels (row, column) of the 64x64 oracles.
const _SE_BG_POINTS = ((6, 6), (6, 59), (59, 6), (59, 59), (21, 41), (41, 21), (33, 33))

function _se_check_pixels(bytes, expected; tolerance=1)
    for ((row, col), want) in zip(_SE_BG_POINTS, expected)
        want === nothing && continue
        got = (bytes[row, col, 1], bytes[row, col, 2], bytes[row, col, 3])
        @test maximum(abs.(got .- want)) <= tolerance
    end
end

function _se_bg_bytes(scene, camera)
    target = RenderTarget(64, 64)
    render!(target, scene, camera; shading=:smooth)
    return Int.(render_to_rgb8(target))
end

@testset "Scene background texture properties follow three.js Scene" begin
    scene = Scene()
    # Scene.js: backgroundBlurriness 0, backgroundIntensity 1, backgroundRotation zero.
    @test scene.background_intensity === 1.0
    @test scene.background_blurriness === 0.0
    @test scene.background_rotation == Euler()
    @test all(name -> name in propertynames(scene),
              (:background, :background_intensity, :background_blurriness,
               :background_rotation))
    @test getfield(scene, :_scene) === nothing
    cells = _se_cells()
    scene.background = cells
    @test scene.background === cells
    cube = _se_cube(2)
    scene.background = cube
    @test scene.background === cube
    # A colour replaces the texture.
    scene.background = Color3(0.1, 0.2, 0.3)
    @test scene.background == Color3(0.1, 0.2, 0.3)
    scene.background_intensity = 2
    @test scene.background_intensity === 2.0
    scene.background_blurriness = 0.25
    @test scene.background_blurriness === 0.25
    scene.background_rotation = Euler(0.0, 1.0, 0.0, :YXZ)
    @test scene.background_rotation == Euler(0.0, 1.0, 0.0, :YXZ)
    # three.js stores any number (Scene.js); the lookup clamps it (see below).
    scene.background_blurriness = 1.5
    @test scene.background_blurriness === 1.5
    scene.background_blurriness = -0.1
    @test scene.background_blurriness === -0.1
    @test_throws ArgumentError (scene.background_blurriness = NaN)
    @test_throws ArgumentError (scene.background_blurriness = Inf)
    @test_throws ArgumentError (scene.background_intensity = Inf)
    @test_throws ArgumentError (scene.background_rotation = Euler(NaN, 0.0, 0.0))
    @test_throws ArgumentError (scene.background = Texture(zeros(1, 1, 1)))
    keyword = Scene(background=cube, background_intensity=0.5, background_blurriness=0.2,
                    background_rotation=Euler(0.1, 0.0, 0.0))
    @test keyword.background === cube
    @test (keyword.background_intensity, keyword.background_blurriness) == (0.5, 0.2)
    @test keyword.background_rotation == Euler(0.1, 0.0, 0.0)
    @test getfield(Scene(background_intensity=1.0, background_blurriness=0.0), :_scene) ===
          nothing
    # Scene.js copy: background.clone(), intensity, blurriness and rotation copied.
    copied = clone(keyword)
    @test copied.background isa CubeTexture && copied.background !== cube
    @test copied.background.faces[2].data == cube.faces[2].data
    @test (copied.background_intensity, copied.background_blurriness) == (0.5, 0.2)
    @test copied.background_rotation == Euler(0.1, 0.0, 0.0)
    dest = Scene(background=cells)
    copy!(dest, Scene(background=Color3(0.4, 0.5, 0.6)))
    @test dest.background == Color3(0.4, 0.5, 0.6)
end

@testset "CPU texture backgrounds match three.js r186 pixels" begin
    # background.glsl.js: the texture through its uv transform, times intensity.
    _se_check_pixels(_se_bg_bytes(Scene(background=_se_cells(), background_intensity=0.7),
                                  _se_camera()),
                     ((18, 27, 36), (152, 27, 161), (18, 134, 161), (152, 134, 36),
                      (107, 62, 161), (62, 98, 161), (107, 98, 36)))
    shifted = _se_cells(repeat=Vec2(2.0, 1.0), offset=Vec2(0.25, 0.0), wrap_s=:repeat)
    _se_check_pixels(_se_bg_bytes(Scene(background=shifted), _se_camera()),
                     ((89, 38, 230), (26, 38, 51), (89, 191, 51), (26, 191, 230),
                      (153, 89, 230), (217, 140, 230), (89, 140, 230)))
    # backgroundCube.glsl.js: the cube along each pixel's ray. The three.js page
    # swaps its +x and -x face images (three.js mirrors cube backgrounds in x);
    # the centre pixel sits on the corner where three faces meet and is left
    # out (the seams are checked on patterned faces below).
    _se_check_pixels(_se_bg_bytes(Scene(background=_se_cube()), _se_corner_camera()),
                     ((51, 51, 255), (51, 51, 255), (255, 51, 255), (255, 51, 51),
                      (255, 51, 51), (255, 51, 255), nothing))
    rotated = Scene(background=_se_cube(), background_rotation=Euler(0.3, 0.9, 0.2),
                    background_intensity=0.5)
    _se_check_pixels(_se_bg_bytes(rotated, _se_corner_camera()), ntuple(_ -> (128, 26, 26), 7))
    # An orthographic camera sees the camera-centred unit box (BoxGeometry(1,1,1))
    # and the black clear colour around it.
    _se_check_pixels(_se_bg_bytes(Scene(background=_se_cube()), _se_ortho_camera()),
                     ((0, 0, 0), (0, 0, 0), (0, 0, 0), (0, 0, 0), (255, 51, 255),
                      (255, 51, 255), (255, 51, 255)))
    # Meshes draw over it (depthTest/depthWrite false, drawn first).
    behind = Scene(background=_se_cube())
    add!(behind, _se_sphere(MeshBasicMaterial(color=Color3(1.0, 0.0, 0.0))))
    _se_check_pixels(_se_bg_bytes(behind, _se_camera()),
                     ((255, 51, 255), (255, 51, 255), (255, 51, 255), (255, 51, 255),
                      (255, 0, 0), (255, 0, 0), (255, 0, 0)))
end

# Camera at the origin looking slightly down and to the right along -z.
function _se_front_camera()
    camera = PerspectiveCamera(fov=deg2rad(45.0), aspect=1.0, near=0.1, far=100.0)
    camera.position = Vec3(0.0, 0.0, 0.0)
    look_at!(camera, Vec3(0.3, -0.2, -1.0))
    return camera
end

@testset "Cube backgrounds match three.js r186 on patterned faces" begin
    # Patterned faces catch flipped or swapped faces, which uniform ones hide.
    # Sharp cube: WebGL 2 samples cube maps seamlessly, a footprint past a face
    # edge reading the neighbouring face and one past a corner the average of
    # the three texels there. Worst difference over each whole image, the
    # corner where three faces meet included: 1 level (also on 8-texel faces,
    # where the filter footprint spans much of the image).
    _se_check_pixels(_se_bg_bytes(Scene(background=_se_pattern_cube()), _se_front_camera()),
                     ((160, 38, 101), (126, 38, 184), (161, 46, 54), (123, 47, 131),
                      (138, 40, 141), (152, 43, 86), (144, 42, 114)))
    _se_check_pixels(_se_bg_bytes(Scene(background=_se_pattern_cube()), _se_corner_camera()),
                     ((43, 44, 146), (50, 53, 47), (135, 37, 168), (204, 37, 7),
                      (215, 28, 11), (237, 224, 247), (198, 31, 58)))
    rotated = Scene(background=_se_pattern_cube(), background_rotation=Euler(0.3, 0.9, 0.2),
                    background_intensity=0.6)
    _se_check_pixels(_se_bg_bytes(rotated, _se_front_camera()),
                     ((134, 27, 4), (109, 26, 5), (121, 126, 6), (130, 103, 6), (115, 28, 3),
                      (133, 125, 9), (119, 29, 3)))
    # backgroundBlurriness > 0 (WebGLBackground.js usePMREM): the cube's PMREM
    # (PMREMGenerator.fromCubemap) sampled with textureCubeUV at roughness =
    # blurriness. Worst difference over each whole image: 1 level.
    blur02 = _se_bg_bytes(Scene(background=_se_pattern_cube(), background_blurriness=0.2),
                          _se_front_camera())
    _se_check_pixels(blur02, ((159, 38, 101), (126, 38, 183), (161, 46, 54), (123, 47, 131),
                              (139, 40, 141), (152, 43, 87), (144, 42, 114)))
    blur05 = _se_bg_bytes(Scene(background=_se_pattern_cube(), background_blurriness=0.5),
                          _se_corner_camera())
    _se_check_pixels(blur05, ((87, 46, 152), (105, 46, 43), (142, 43, 158), (199, 38, 15),
                              (139, 43, 56), (165, 82, 172), (170, 55, 100)))
    blur10 = _se_bg_bytes(Scene(background=_se_pattern_cube(), background_blurriness=1.0),
                          _se_front_camera())
    _se_check_pixels(blur10, ((134, 74, 86), (148, 64, 77), (146, 101, 61), (163, 90, 55),
                              (150, 71, 77), (149, 86, 69), (152, 78, 72)))
    # textureCubeUV clamps the mip: three.js draws blurriness 1.5 exactly as 1,
    # and blurriness <= 0 is the sharp cube (usePMREM is false).
    @test _se_bg_bytes(Scene(background=_se_pattern_cube(), background_blurriness=1.5),
                       _se_front_camera()) == blur10
    @test _se_bg_bytes(Scene(background=_se_pattern_cube(), background_blurriness=-0.5),
                       _se_front_camera()) ==
          _se_bg_bytes(Scene(background=_se_pattern_cube()), _se_front_camera())
    # sRGB faces are decoded before filtering (three.js samples an SRGB8_ALPHA8
    # cube); the PMREM of an sRGB cube is linear.
    _se_check_pixels(_se_bg_bytes(Scene(background=_se_pattern_cube(colorspace=:srgb)),
                                  _se_front_camera()),
                     ((89, 5, 33), (53, 5, 122), (91, 7, 9), (51, 7, 58), (65, 5, 68),
                      (80, 6, 24), (71, 6, 43)))
    _se_check_pixels(_se_bg_bytes(Scene(background=_se_pattern_cube(colorspace=:srgb),
                                        background_blurriness=0.4), _se_corner_camera()),
                     ((28, 8, 88), (48, 8, 7), (65, 7, 100), (153, 5, 2), (104, 6, 13),
                      (128, 89, 170), (134, 24, 74)))
    # backgroundRotation applies to the blurred lookup as to the sharp one.
    _se_check_pixels(_se_bg_bytes(Scene(background=_se_pattern_cube(), background_blurriness=0.25,
                                        background_rotation=Euler(0.2, 1.0, -0.3)),
                                  _se_front_camera()),
                     ((214, 37, 6), (176, 36, 15), (209, 46, 5), (171, 43, 10), (186, 38, 10),
                      (198, 42, 6), (190, 41, 8)))
    _se_check_pixels(_se_bg_bytes(Scene(background=_se_pattern_cube(16; seed=2),
                                        background_blurriness=0.7), _se_corner_camera()),
                     ((104, 53, 81), (114, 50, 48), (151, 50, 77), (182, 44, 27), (134, 51, 56),
                      (154, 59, 85), (153, 56, 70)))
    # 8-wide faces: sharp as usual, blurred black (see the Lambert test above).
    _se_check_pixels(_se_bg_bytes(Scene(background=_se_pattern_cube(8; seed=3)),
                                  _se_corner_camera()),
                     ((67, 40, 54), (84, 48, 121), (135, 37, 44), (204, 37, 13), (154, 36, 51),
                      (202, 165, 175), (237, 129, 120)))
    _se_check_pixels(_se_bg_bytes(Scene(background=_se_pattern_cube(8; seed=3),
                                        background_blurriness=0.3), _se_front_camera()),
                     ntuple(_ -> (0, 0, 0), 7))
end

@testset "Every CPU path draws the texture background" begin
    camera = _se_corner_camera()
    for background in (_se_cells(), _se_cube(8))
        scene = Scene(background=background)
        reference = _se_path_colors(_SE_PATHS[1][2], scene, camera)
        @test reference != zeros(size(reference))
        for (name, path) in _SE_PATHS[2:end]
            name == "render_msaa!" && continue
            @test _se_path_colors(path, scene, camera) == reference ||
                  (println("background mismatch on $name"); false)
        end
        # render_msaa! renders at the sample resolution and averages: away from
        # cell and face edges (pixels whose eight neighbours have their colour;
        # seamless filtering blends colours across a face edge) it matches the
        # single-sample image.
        msaa = _se_path_colors(_SE_PATHS[4][2], scene, camera)
        n = size(reference, 1)
        flat = [(r, c) for r in 2:(n - 1), c in 2:(n - 1)
                if all(reference[r + i, c + j, :] == reference[r, c, :] for i in -1:1, j in -1:1)]
        @test length(flat) > 100
        @test all(((r, c),) -> isapprox(msaa[r, c, :], reference[r, c, :]; atol=1e-12), flat)
    end
    @test_throws ArgumentError soft_render_scene(Scene(background=_se_cells()), camera, 8, 8)
end

@testset "Texture backgrounds follow viewports and scissors" begin
    width, height = 30, 20
    for background in (_se_cells(), _se_cube(8))
        scene = Scene(background=background)
        left = _se_camera()
        right = _se_corner_camera()
        viewports = [(0, 0, 14, 20), (14, 3, 16, 12)]
        target = RenderTarget(width, height)
        render!(target, scene, ArrayCamera([left, right], viewports))
        # Each view shows the background as a render of the viewport alone
        # (WebGLRenderer draws the background per sub-camera viewport); the
        # rest is the black clear colour.
        for (camera, (x, y, w, h)) in zip((left, right), viewports)
            tile = RenderTarget(w, h)
            render!(tile, scene, camera)
            @test isapprox(target.color[(y + 1):(y + h), (x + 1):(x + w), :], tile.color;
                           atol=1e-9)
        end
        @test target.color[1, 20, :] == [0.0, 0.0, 0.0]
        # The scissor box limits the background like any clear.
        scissored = RenderTarget(width, height)
        clear!(scissored, Color3(0.5, 0.5, 0.5))
        render!(scissored, scene, _se_camera(); scissor=(2, 3, 5, 4), scissor_test=true)
        @test scissored.color[1, 1, :] == [0.5, 0.5, 0.5]
        full = RenderTarget(width, height)
        render!(full, scene, _se_camera())
        @test scissored.color[4:7, 3:7, :] == full.color[4:7, 3:7, :]
    end
end

@testset "Viewer export draws the texture background" begin
    plain = Scene(background=Color3(0.2, 0.3, 0.4))
    json = _SE._web_case_json(WebGLExportCase("p", "P", "", plain; camera=_se_camera()))
    @test !occursin("backgroundTexture", json)
    @test !occursin("drawBackgroundTexture", _se_page(plain))
    # Viewer vs three.js r186 (antialias on both): exact for the texture,
    # rotated, orthographic and occluded cases; 43 levels at face seams (mean
    # 0.15) for the corner cube.
    for (background, kind) in ((_se_cells(), "2d"), (_se_cube(2), "cube"))
        scene = Scene(background=Color3(0.2, 0.3, 0.4))
        scene.background = background
        scene.background_intensity = 0.5
        json = _SE._web_case_json(WebGLExportCase("t", "T", "", scene; camera=_se_camera()))
        # WebGLBackground clears with the renderer's clear colour under a texture.
        @test occursin("\"background\":[0,0,0]", json)
        @test occursin("\"backgroundTexture\":{\"intensity\":0.5,\"kind\":\"$kind\"", json)
        # Tone mapped only when the texture is not sRGB (WebGLBackground.js
        # `toneMapped = getTransfer( colorSpace ) !== SRGBTransfer`).
        @test occursin("\"toneMapped\":true", json)
        @test occursin("drawBackgroundTexture(active.backgroundTexture", _se_page(scene))
    end
    srgb = Scene(background=Texture(fill(0.5, 2, 2, 3); colorspace=:srgb))
    @test occursin("\"toneMapped\":false",
                   _SE._web_case_json(WebGLExportCase("s", "S", "", srgb; camera=_se_camera())))
    # A blurred cube is drawn from its PMREM atlas (cubeUV, CUBEUV_MAX_MIP =
    # floor(log2(8)) = 3), which is linear, so it is tone mapped even when the
    # faces are sRGB; a sharp sRGB cube is not.
    blurred = Scene(background=_se_pattern_cube(8; colorspace=:srgb), background_blurriness=0.5)
    json = _SE._web_case_json(WebGLExportCase("b", "B", "", blurred; camera=_se_camera()))
    @test occursin("\"cubeUV\":{", json)
    @test occursin("\"maxMip\":3,\"blurriness\":0.5", json)
    @test occursin("\"toneMapped\":true", json)
    @test !occursin("\"env\":", json)
    @test occursin("cubeUVTexture(uCubeUV", _se_page(blurred))
    sharp = Scene(background=_se_pattern_cube(8; colorspace=:srgb))
    json = _SE._web_case_json(WebGLExportCase("s", "S", "", sharp; camera=_se_camera()))
    @test occursin("\"toneMapped\":false", json) && !occursin("cubeUV", json)
end

@testset "Viewer environment and background groups splice in once, with every other group" begin
    html(features) = _SE._webgl_html("{\"cases\":[]}", "scene-environment"; viewer_features=features)
    plain = html(_SE._WEB_NO_VIEWER_FEATURES)
    every = html(map(_ -> true, _SE._WEB_NO_VIEWER_FEATURES))
    for (name, group, combined) in (
            (:scene_irradiance, _SE._WEB_SCENE_IRRADIANCE_REWRITES,
                                _SE._WEB_SCENE_IRRADIANCE_REWRITES),
            (:background_texture, _SE._WEB_BACKGROUND_TEXTURE_REWRITES,
                                  _SE._WEB_BACKGROUND_TEXTURE_THREE_TONE_REWRITES))
        only = html(merge(_SE._WEB_NO_VIEWER_FEATURES, NamedTuple{(name,)}((true,))))
        for ((needle, replacement), (combined_needle, combined_replacement)) in zip(group, combined)
            @test needle == combined_needle
            @test count(needle, plain) == 1
            @test !occursin(replacement, plain)
            @test occursin(replacement, only)
            # No other group's splice swallows this one's site.
            @test occursin(combined_replacement, every)
        end
    end
    # Only exports with a scene environment get the irradiance code.
    lambert = Scene(); add!(lambert, _se_sphere(MeshLambertMaterial()))
    @test !occursin("sceneIrradiance", _se_page(lambert))
    lit = Scene(environment=_se_pattern_cube(16)); add!(lit, _se_sphere(MeshLambertMaterial()))
    page = _se_page(lit)
    @test occursin("vec3 sceneIrradiance(vec3 n)", page) && occursin("\"envIrradiance\":{", page)
end
