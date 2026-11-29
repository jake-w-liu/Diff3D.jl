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
    @test_throws ArgumentError (scene.background_blurriness = 1.5)
    @test_throws ArgumentError (scene.background_blurriness = -0.1)
    @test_throws ArgumentError (scene.background_blurriness = NaN)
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
    # out (183 of 4096 pixels on face seams differ by more than 8 levels: the
    # GPU filters across faces).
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
    # backgroundBlurriness 0.5: Diff3D prefilters with its own `generate_pmrem`
    # (5 levels, sampled at mip 2), not three.js's PMREMGenerator, so the blur
    # differs: worst 46 levels over the image, mean 13.5.
    blurred = _se_bg_bytes(Scene(background=_se_cube(), background_blurriness=0.5),
                           _se_corner_camera())
    _se_check_pixels(blurred, ((138, 51, 250), (137, 51, 173), (252, 51, 242), (252, 51, 66),
                               (175, 51, 161), (242, 51, 218), (224, 51, 165)); tolerance=46)
    sharp = _se_bg_bytes(Scene(background=_se_cube()), _se_corner_camera())
    @test count(!=(0), blurred .- sharp) > 1000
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
        # cell and face edges it matches the single-sample image.
        msaa = _se_path_colors(_SE_PATHS[4][2], scene, camera)
        @test isapprox(msaa[4, 4, :], reference[4, 4, :]; atol=1e-12)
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
    # 0.15) for the corner cube; the blurred case differs as the CPU one does
    # (worst 46, mean 13.5).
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
    blurred = Scene(background=_se_cube(8), background_blurriness=0.5)
    json = _SE._web_case_json(WebGLExportCase("b", "B", "", blurred; camera=_se_camera()))
    @test occursin("\"lod\":2", json)
    @test occursin("\"minFilter\":\"linear_mipmap_linear\"", json)
end
