using Test, Diff3D

# Scene.environment, textured Scene.background and Scene.overrideMaterial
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

@testset "Lambert and Phong without an envmap raise under a scene environment" begin
    camera = _se_camera()
    for material in (MeshLambertMaterial(), MeshPhongMaterial())
        scene = Scene(environment=_se_cube(2))
        add!(scene, _se_sphere(material))
        target = RenderTarget(8, 8)
        @test_throws ArgumentError render!(target, scene, camera)
        @test_throws ArgumentError render_pooled!(target, scene, camera, RenderCache())
        @test_throws ArgumentError render_tiled!(target, scene, camera; tiles=2)
        @test_throws ArgumentError soft_render_scene(scene, camera, 8, 8)
        @test_throws ArgumentError save_webgl_html(tempname() * ".html",
                                                   [WebGLExportCase("l", "L", "", scene;
                                                                    camera=camera)])
    end
    # With their own envmap they keep it and render.
    lit = Scene(environment=_se_cube(2))
    add!(lit, _se_sphere(MeshPhongMaterial(envmap=_se_cube(2))))
    @test render!(RenderTarget(8, 8), lit, camera) isa RenderTarget
    # Materials three.js does not give the environment (WebGLRenderer.js:2205:
    # only Standard, Lambert and Phong) ignore it.
    basic = Scene(environment=_se_cube(2)); add!(basic, _se_sphere(MeshBasicMaterial()))
    plain = Scene(); add!(plain, _se_sphere(MeshBasicMaterial()))
    @test _se_path_colors(_SE_PATHS[1][2], basic, camera) ==
          _se_path_colors(_SE_PATHS[1][2], plain, camera)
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
