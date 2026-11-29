using Test, Diff3D

# Deep-debug fixes of the CPU render pipeline (Diff3D 2.1): render_tiled!
# per-frame work, render_pooled!/render_tiled! parity with render!, cached
# allocation bounds, world-matrix reuse, line and point shadow casters and
# per-object layer masks.

const _PIPELINE_ALLOC_CHECKS = Base.JLOptions().opt_level > 0

const _SHADER_CALLS = Threads.Atomic{Int}(0)

function _counting_shader(normal, view_dir, position, uniforms)
    Threads.atomic_add!(_SHADER_CALLS, 1)
    return Color3(0.5 + 0.5normal.x, 0.5 + 0.5normal.y, 0.5 + 0.5normal.z)
end

function _pipeline_camera(; z=5.0)
    camera = PerspectiveCamera(fov=0.9, aspect=1.0, near=0.1, far=50.0)
    camera.position = Vec3(0.0, 0.0, z)
    return camera
end

function _tiled_shader_scene()
    scene = Scene()
    add!(scene, AmbientLight(intensity=0.3))
    for index in 1:3
        mesh = Mesh(SphereGeometry(radius=0.6, width_segments=12, height_segments=8),
                    ShaderMaterial(program=_counting_shader))
        mesh.position = Vec3(-1.2 + 1.2(index - 1), 0.3(index - 2), -0.4index)
        add!(scene, mesh)
    end
    instances = InstancedMesh(BoxGeometry(width=0.3, height=0.3, depth=0.3),
                              ShaderMaterial(program=_counting_shader), 4)
    for index in 1:4
        set_instance_matrix!(instances, index, mat4_translation(-1.5 + index, -1.2, 0.0))
    end
    add!(scene, instances)
    return scene
end

function _shader_calls(render)
    _SHADER_CALLS[] = 0
    render()
    return _SHADER_CALLS[]
end

function _tiled_frame_allocations(target, scene, camera, tiles, caches)
    render_tiled!(target, scene, camera; tiles=tiles, cache=caches)
    return @allocated render_tiled!(target, scene, camera; tiles=tiles, cache=caches)
end

@testset "render_tiled! shades every flat face once per frame (RP-1)" begin
    # A flat ShaderMaterial face runs its CPU program once per drawn face
    # (rasterizer.jl `_shade_flat_shader_face`), so the call count measures the
    # per-frame shading work. Row bands split pixels only: the work and the image
    # must not depend on `tiles`.
    scene = _tiled_shader_scene()
    camera = _pipeline_camera()
    reference = RenderTarget(40, 36)
    one_band = _shader_calls(() -> render_tiled!(reference, scene, camera; tiles=1))
    @test one_band > 0
    @test maximum(reference.color) > 0.5
    for tiles in (2, 3, 7, 36, 50)
        target = RenderTarget(40, 36)
        caches = [RenderCache() for _ in 1:Threads.nthreads()]
        calls = _shader_calls(() -> render_tiled!(target, scene, camera; tiles=tiles,
                                                  cache=caches))
        @test calls == one_band
        @test target.color == reference.color
        @test isequal(target.depth, reference.depth)
    end
    # Fogged flat meshes take the recorded path too, and its records are reused,
    # so a frame allocates the same whatever the mesh count. (A ShaderMaterial
    # program call allocates its result per face in the shader itself, so the
    # budget uses built-in materials.)
    budgets = Int[]
    for count in (4, 32)
        scene = Scene()
        add!(scene, DirectionalLight())
        add!(scene, AmbientLight(intensity=0.2))
        scene.fog = Fog(color=Color3(0.5, 0.5, 0.5), near=2.0, far=8.0)
        for index in 1:count
            mesh = Mesh(BoxGeometry(width=0.2, height=0.2, depth=0.2),
                        isodd(index) ? MeshLambertMaterial() : MeshBasicMaterial())
            mesh.position = Vec3(-1.5 + 3index / count, 0.1sin(index), -0.05index)
            add!(scene, mesh)
        end
        target = RenderTarget(32, 32)
        caches = [RenderCache() for _ in 1:Threads.nthreads()]
        expected = RenderTarget(32, 32)
        render_tiled!(expected, scene, camera; tiles=1, cache=[RenderCache()])
        render_tiled!(target, scene, camera; tiles=4, cache=caches)
        @test target.color == expected.color
        if _PIPELINE_ALLOC_CHECKS
            _tiled_frame_allocations(target, scene, camera, 4, caches)
            push!(budgets, _tiled_frame_allocations(target, scene, camera, 4, caches))
        end
    end
    if _PIPELINE_ALLOC_CHECKS
        # Threaded runs spawn one task set for the pre-pass and one for the
        # bands; neither grows with the mesh count.
        @test budgets[2] <= budgets[1] + 256
        @test budgets[2] <= 32768
    end
    # More faces than one record window (renderer_extra.jl `_TILED_WINDOW_FACES`)
    # split the frame into several record/replay windows; per-pixel meshes,
    # wireframes and render-order buckets keep their place between them.
    scene = Scene()
    add!(scene, AmbientLight(intensity=0.3))
    add!(scene, DirectionalLight())
    spheres = InstancedMesh(SphereGeometry(radius=0.2, width_segments=32, height_segments=16),
                            MeshLambertMaterial(color=Color3(0.8, 0.5, 0.3)), 90)
    for index in 1:90
        set_instance_matrix!(spheres, index,
                             mat4_translation(0.3mod(index, 10) - 1.4,
                                              0.3div(index, 10) - 1.3, -0.02index))
    end
    add!(scene, spheres)
    late = Mesh(BoxGeometry(width=0.8, height=0.8, depth=0.8),
                MeshBasicMaterial(color=Color3(0.1, 0.9, 0.2), depth_test=false))
    late.render_order = 1.0
    add!(scene, late)
    smooth = Mesh(SphereGeometry(radius=0.5), MeshPhongMaterial())
    smooth.flat_shading = false
    smooth.position = Vec3(0.8, 0.5, 0.3)
    add!(scene, smooth)
    add!(scene, Mesh(TorusGeometry(radius=0.6, tube=0.1),
                     MeshBasicMaterial(wireframe=true)))
    @test 90 * spheres.geometry.n_faces > Diff3D._TILED_WINDOW_FACES
    expected = RenderTarget(40, 40)
    render_tiled!(expected, scene, camera; tiles=1, cache=[RenderCache()])
    for tiles in (2, 3, 40)
        target = RenderTarget(40, 40)
        render_tiled!(target, scene, camera; tiles=tiles,
                      cache=[RenderCache() for _ in 1:Threads.nthreads()])
        @test target.color == expected.color
        @test isequal(target.depth, expected.depth)
    end
end

function _parity_texture()
    data = zeros(4, 4, 4)
    for row in 1:4, column in 1:4
        data[row, column, 1] = row / 4
        data[row, column, 2] = column / 4
        data[row, column, 3] = 0.5
        data[row, column, 4] = isodd(row + column) ? 1.0 : 0.2
    end
    return Texture(data; filter=:nearest)
end

function _lit_scene()
    scene = Scene()
    add!(scene, AmbientLight(intensity=0.25))
    light = DirectionalLight(intensity=1.4)
    light.position = Vec3(1.0, 2.0, 3.0)
    add!(scene, light)
    return scene
end

# One opaque feature per scene, so draw order cannot decide a pixel.
function _flat_parity_scenes()
    clip = [Plane(Vec3(-1.0, 0.0, 0.0), 0.1)]
    scenes = Pair{String,Scene}[]
    let s = _lit_scene()
        add!(s, Mesh(SphereGeometry(radius=1.0), MeshLambertMaterial(clipping_planes=clip)))
        push!(scenes, "material clipping" => s)
    end
    let s = _lit_scene()
        s.fog = Fog(color=Color3(0.6, 0.6, 0.7), near=3.0, far=7.0)
        add!(s, Mesh(SphereGeometry(radius=1.0), MeshPhongMaterial(clipping_planes=clip)))
        push!(scenes, "clipping with fog" => s)
    end
    let s = _lit_scene()
        material = MeshBasicMaterial(map=_parity_texture(), alpha_test=0.5, side=:double,
                                     clipping_planes=clip)
        add!(s, Mesh(PlaneGeometry(width=2.0, height=2.0), material))
        push!(scenes, "clipping with alpha test" => s)
    end
    let s = _lit_scene()
        instances = InstancedMesh(BoxGeometry(width=0.6, height=0.6, depth=0.6),
                                  MeshStandardMaterial(clipping_planes=clip), 3)
        for index in 1:3
            set_instance_matrix!(instances, index, mat4_translation(0.7(index - 2), 0.0, 0.0))
            set_instance_color!(instances, index, Color3(index / 3, 0.5, 1 - index / 3))
        end
        add!(s, instances)
        push!(scenes, "instanced clipping" => s)
    end
    let s = _lit_scene()
        s.fog = FogExp2(color=Color3(0.3, 0.3, 0.3), density=0.15)
        add!(s, Mesh(TorusGeometry(radius=0.8, tube=0.3), MeshToonMaterial()))
        push!(scenes, "fog" => s)
    end
    let s = _lit_scene()
        add!(s, Mesh(PlaneGeometry(width=2.0, height=2.0),
                     MeshBasicMaterial(map=_parity_texture(), alpha_test=0.5)))
        push!(scenes, "alpha test" => s)
    end
    let s = _lit_scene()
        geometry = BoxGeometry()
        colors = Float64[]
        for vertex in 1:geometry.n_vertices
            append!(colors, (mod(vertex, 3) / 2, mod(vertex, 5) / 4, 0.5))
        end
        set_attribute!(geometry, :color, colors, 3)
        mesh = Mesh(geometry, MeshLambertMaterial(vertex_colors=true))
        mesh.rotation = Euler(0.4, 0.6, 0.0)
        add!(s, mesh)
        push!(scenes, "vertex colours" => s)
    end
    let s = _lit_scene()
        mesh = Mesh(SphereGeometry(radius=1.0), MeshPhongMaterial(side=:back))
        mesh.scale = Vec3(-1.0, 1.0, 1.0)
        add!(s, mesh)
        push!(scenes, "back side, mirrored" => s)
    end
    let s = _lit_scene()
        add!(s, Mesh(SphereGeometry(radius=1.0),
                     MeshBasicMaterial(color=Color3(0.2, 0.9, 0.4), depth_write=false)))
        push!(scenes, "depth_write=false" => s)
    end
    let s = _lit_scene()
        add!(s, Mesh(TorusKnotGeometry(), MeshDepthMaterial()))
        push!(scenes, "depth material" => s)
    end
    let s = _lit_scene()
        add!(s, Mesh(SphereGeometry(radius=1.0), MeshNormalMaterial()))
        push!(scenes, "normal material" => s)
    end
    return scenes
end

function _parity_cameras()
    perspective = PerspectiveCamera(fov=0.9, aspect=1.0, near=0.1, far=40.0)
    perspective.position = Vec3(0.4, 0.3, 4.0)
    orthographic = OrthographicCamera(left=-2.0, right=2.0, bottom=-2.0, top=2.0,
                                      near=0.1, far=40.0)
    orthographic.position = Vec3(0.0, 0.0, 4.0)
    return (perspective, orthographic)
end

@testset "render_pooled!/render_tiled! match render! on flat opaque features (XB-2, ARO-1)" begin
    # render_pooled!/render_tiled! promise the render! image for what they draw
    # (renderer_extra.jl docstrings). three.js applies material.clippingPlanes
    # per fragment (clipping_planes_fragment.glsl.js), so the clipped half of a
    # flat mesh or instance must be discarded on every path.
    for (name, scene) in _flat_parity_scenes(), camera in _parity_cameras(),
        logarithmic_depth in (false, true)
        expected = RenderTarget(36, 30)
        render!(expected, scene, camera; logarithmic_depth=logarithmic_depth)
        # A perspective MeshDepthMaterial writes three.js `1 - gl_FragCoord.z`
        # (depth.glsl.js), about 0.03 at 4 units with near 0.1 and far 40.
        @test maximum(expected.color) > (name == "depth material" ? 0.01 : 0.05)
        pooled = RenderTarget(36, 30)
        render_pooled!(pooled, scene, camera, RenderCache();
                       logarithmic_depth=logarithmic_depth)
        @test pooled.color == expected.color
        @test isequal(pooled.depth, expected.depth)
        for tiles in (1, 3, 30)
            tiled = RenderTarget(36, 30)
            render_tiled!(tiled, scene, camera; tiles=tiles,
                          logarithmic_depth=logarithmic_depth)
            @test tiled.color == expected.color
            @test isequal(tiled.depth, expected.depth)
        end
    end
    # The clipped half is empty: the plane keeps x <= 0.1 (normal -x).
    scene = last(first(_flat_parity_scenes()))
    camera = first(_parity_cameras())
    target = RenderTarget(36, 30)
    render_pooled!(target, scene, camera, RenderCache())
    @test all(iszero, target.color[:, 20:end, :])
    @test any(>(0.05), target.color[:, 1:14, :])
end

function _order_scenes()
    scenes = Pair{String,Scene}[]
    # cross-backend repro_9: an opaque depth_test=false mesh behind a normal
    # one, added first. render! (and three.js, which draws the opaque list
    # front to back, WebGLRenderLists.js painterSortStable) draws it last.
    let s = Scene()
        overlay = Mesh(BoxGeometry(), MeshBasicMaterial(color=Color3(0.0, 1.0, 0.0),
                                                        depth_test=false))
        overlay.position = Vec3(0.2, 0.0, -1.0)
        near = Mesh(BoxGeometry(), MeshBasicMaterial(color=Color3(1.0, 0.0, 0.0)))
        near.position = Vec3(0.0, 0.0, 1.0)
        add!(s, overlay)
        add!(s, near)
        push!(scenes, "depth_test=false behind" => s)
    end
    # Coplanar planes at equal depth: the later draw wins under LessEqual
    # (rasterizer.jl `_depth_passes`), and equal depths draw in id order.
    let s = Scene()
        second = Mesh(PlaneGeometry(width=2.0, height=2.0),
                      MeshBasicMaterial(color=Color3(0.0, 0.0, 1.0)))
        first = Mesh(PlaneGeometry(width=2.0, height=2.0),
                     MeshBasicMaterial(color=Color3(1.0, 1.0, 0.0)))
        add!(s, first)
        add!(s, second)
        # Reverse the traversal order of the two ids.
        s.children[1], s.children[2] = s.children[2], s.children[1]
        push!(scenes, "coplanar" => s)
    end
    # Per-pixel and flat meshes with depth_write=false: each list is sorted.
    let s = _lit_scene()
        for index in 1:4
            mesh = Mesh(SphereGeometry(radius=0.6),
                        MeshPhongMaterial(color=Color3(index / 4, 0.3, 1 - index / 4),
                                          depth_write=false))
            mesh.position = Vec3(0.25index - 0.6, 0.0, 0.4index - 1.0)
            isodd(index) && (mesh.flat_shading = false)
            add!(s, mesh)
        end
        push!(scenes, "depth_write=false stack" => s)
    end
    # render_order buckets keep their own front-to-back order.
    let s = Scene()
        for index in 1:3
            mesh = Mesh(PlaneGeometry(width=1.5, height=1.5),
                        MeshBasicMaterial(color=Color3(index / 3, 1 - index / 3, 0.5),
                                          depth_test=false))
            mesh.position = Vec3(0.3index - 0.6, 0.0, -0.5index)
            mesh.render_order = index == 2 ? 1.0 : 0.0
            add!(s, mesh)
        end
        push!(scenes, "render_order" => s)
    end
    return scenes
end

@testset "render_pooled!/render_tiled! draw opaque meshes in render!'s order (XB-3)" begin
    camera = first(_parity_cameras())
    for (name, scene) in _order_scenes()
        expected = RenderTarget(30, 24)
        render!(expected, scene, camera)
        pooled = RenderTarget(30, 24)
        render_pooled!(pooled, scene, camera, RenderCache())
        @test pooled.color == expected.color
        for tiles in (1, 2, 24)
            tiled = RenderTarget(30, 24)
            render_tiled!(tiled, scene, camera; tiles=tiles)
            @test tiled.color == expected.color
        end
    end
    # The repro_9 centre pixel is the green overlay, as in render!.
    scene = last(first(_order_scenes()))
    target = RenderTarget(30, 24)
    render_pooled!(target, scene, camera, RenderCache())
    @test target.color[12, 15, :] == [0.0, 1.0, 0.0]
end

function _cached_frame_bytes(frame::F, scene, camera) where {F}
    target = RenderTarget(48, 48)
    cache = RenderCache()
    frame(target, scene, camera, cache)
    frame(target, scene, camera, cache)
    return minimum(@allocated(frame(target, scene, camera, cache)) for _ in 1:3)
end

# Steady-state bytes per frame added by each extra object.
function _bytes_per_object(frame::F, build, camera; small=20, large=80) where {F}
    return (_cached_frame_bytes(frame, build(large), camera) -
            _cached_frame_bytes(frame, build(small), camera)) / (large - small)
end

function _shadow_caster_scene(count, light_type)
    scene = Scene()
    add!(scene, AmbientLight(intensity=0.5))
    for index in 1:count
        mesh = Mesh(BoxGeometry(width=0.2, height=0.2, depth=0.2), MeshStandardMaterial())
        mesh.position = Vec3(0.04index - 1, 0.0, -0.01index)
        mesh.cast_shadow = true
        mesh.receive_shadow = true
        add!(scene, mesh)
    end
    instances = InstancedMesh(BoxGeometry(width=0.1, height=0.1, depth=0.1),
                              MeshLambertMaterial(), count)
    instances.cast_shadow = true
    for index in 1:count
        set_instance_matrix!(instances, index, mat4_translation(0.04index - 1, 0.4, 0.0))
    end
    add!(scene, instances)
    light = light_type()
    light.position = Vec3(1.0, 3.0, 2.0)
    light.cast_shadow = true
    add!(scene, light)
    return scene
end

function _transparent_instance_scene(count, material; shadows=false)
    scene = Scene()
    add!(scene, AmbientLight(intensity=0.5))
    light = DirectionalLight()
    light.cast_shadow = shadows
    add!(scene, light)
    instances = InstancedMesh(BoxGeometry(width=0.3, height=0.3, depth=0.3),
                              material, count)
    instances.cast_shadow = shadows
    instances.receive_shadow = shadows
    for index in 1:count
        set_instance_matrix!(instances, index,
                             mat4_translation(0.02index - 0.8, 0.0, -0.01index))
    end
    add!(scene, instances)
    return scene
end

function _sprite_scene(count)
    scene = Scene()
    for index in 1:count
        sprite = Sprite(SpriteMaterial(opacity=0.5))
        sprite.position = Vec3(0.02index - 0.8, 0.0, -0.01index)
        sprite.scale = Vec3(0.1, 0.1, 1.0)
        add!(scene, sprite)
    end
    return scene
end

_primitive_geometry() = BufferGeometry([0.0, 0.0, 0.0, 0.1, 0.05, 0.0, 0.05, 0.12, 0.0],
                                        Float64[], Float64[], Int[], 3, 0)

# Line strips, segment pairs and loops, and point clouds; a third of each kind
# blends, so both the opaque and the transparent primitive pass run.
function _primitive_scene(count; points=false)
    scene = Scene()
    for index in 1:count
        material = points ?
            PointsMaterial(size=3.0, transparent=index % 3 == 0, opacity=0.6) :
            LineBasicMaterial(opacity=index % 3 == 0 ? 0.6 : 1.0)
        object = points ? PointsObject(_primitive_geometry(), material) :
                 (LineObject, LineSegments, LineLoop)[index % 3 + 1](_primitive_geometry(),
                                                                    material)
        object.position = Vec3(0.02index - 0.8, 0.0, -0.01index)
        add!(scene, object)
    end
    return scene
end

_shadow_frame!(target, scene, camera, cache) =
    render!(target, scene, camera; cache=cache, shadows=true, shadow_resolution=32)
_plain_frame!(target, scene, camera, cache) = render!(target, scene, camera; cache=cache)
_smooth_frame!(target, scene, camera, cache) =
    render!(target, scene, camera; cache=cache, shading=:smooth)

@testset "cached render! allocation does not grow with object count (RP-4)" begin
    # RenderCache docstring (renderer_extra.jl): repeated frames reuse scratch
    # buffers so per-frame allocation is bounded. Before the fix each shadow
    # caster cost about 420 B, each transparent instance about 1.1 KB and each
    # sprite about 210 B per frame (boxed matrices, materials and keyword
    # tuples, and a `sizehint!` that shrank the transparent list every frame).
    camera = _pipeline_camera(z=4.0)
    cases = [
        "directional shadow casters" =>
            (_shadow_frame!, count -> _shadow_caster_scene(count, DirectionalLight)),
        "point-light cube shadow casters" =>
            (_shadow_frame!, count -> _shadow_caster_scene(count, PointLight)),
        "transparent Basic instances" =>
            (_plain_frame!, count -> _transparent_instance_scene(
                count, MeshBasicMaterial(transparent=true, opacity=0.5))),
        "transparent Standard instances, smooth" =>
            (_smooth_frame!, count -> _transparent_instance_scene(
                count, MeshStandardMaterial(transparent=true, opacity=0.5))),
        "transparent instances receiving shadows" =>
            (_shadow_frame!, count -> _transparent_instance_scene(
                count, MeshLambertMaterial(transparent=true, opacity=0.5); shadows=true)),
        "transparent wireframe instances" =>
            (_plain_frame!, count -> _transparent_instance_scene(
                count, MeshBasicMaterial(wireframe=true, transparent=true,
                                         opacity=0.5))),
        "sprites" => (_plain_frame!, _sprite_scene),
        "lines" => (_plain_frame!, _primitive_scene),
        "points" => (_plain_frame!, count -> _primitive_scene(count; points=true)),
        "sprites, smooth" => (_smooth_frame!, _sprite_scene),
    ]
    for (name, (frame, build)) in cases
        # The scenes draw what they claim to.
        target = RenderTarget(48, 48)
        frame(target, build(20), camera, RenderCache())
        @test maximum(target.color) > 0.05
        if _PIPELINE_ALLOC_CHECKS
            per_object = _bytes_per_object(frame, build, camera)
            @test per_object <= 8
            per_object <= 8 || @info "per-object allocation" name per_object
        end
    end
    # The opaque instanced and transparent passes are reached by static calls:
    # their only union-typed arguments are the shadow query and the frustum.
    # When three or more arguments were unions the calls were dynamic and boxed
    # the matrices, target and scalars they were passed, a fixed 400 to 650 B a
    # frame (release-2.1 allowed 384 B for one sprite).
    if _PIPELINE_ALLOC_CHECKS
        for (frame, build) in ((_plain_frame!, _sprite_scene),
                               (_smooth_frame!, _sprite_scene),
                               (_plain_frame!, _primitive_scene),
                               (_plain_frame!, count -> _transparent_instance_scene(
                                    count, MeshBasicMaterial(transparent=true,
                                                             opacity=0.5))))
            @test _cached_frame_bytes(frame, build(12), camera) <= 128
        end
    end
end

# A user-defined group node that counts how often its transform is read, so a
# test can tell one scene traversal from a walk to the root per drawable.
mutable struct _CountingGroup <: AbstractObject3D
    position::Vec3{Float64}
    rotation::Euler{Float64}
    scale::Vec3{Float64}
    parent::Union{Nothing,AbstractObject3D}
    children::Vector{AbstractObject3D}
    visible::Bool
    name::String
    id::Int
    render_order::Float64
end

const _COUNTING_GROUP_READS = Threads.Atomic{Int}(0)

_CountingGroup() = _CountingGroup(Vec3(0.1, 0.0, 0.0), Euler(0.0, 0.2, 0.0),
                                  Vec3(1.0, 1.0, 1.0), nothing, AbstractObject3D[],
                                  true, "counting", 0, 0.0)

function Diff3D.get_position(node::_CountingGroup)
    Threads.atomic_add!(_COUNTING_GROUP_READS, 1)
    return node.position
end
Diff3D.get_rotation(node::_CountingGroup) = node.rotation
Diff3D.get_scale(node::_CountingGroup) = node.scale
Diff3D.get_children(node::_CountingGroup) = node.children
Diff3D.get_parent(node::_CountingGroup) = node.parent
Diff3D.is_visible(node::_CountingGroup) = node.visible
Diff3D.set_parent!(node::_CountingGroup, parent) = (node.parent = parent)

function _counting_group_scene(count)
    scene = Scene()
    add!(scene, AmbientLight(intensity=0.3))
    group = _CountingGroup()
    add!(scene, group)
    for index in 1:count
        mesh = Mesh(BoxGeometry(width=0.2, height=0.2, depth=0.2), MeshLambertMaterial())
        mesh.position = Vec3(0.3index - 1.0, 0.0, 0.0)
        mesh.cast_shadow = true
        mesh.receive_shadow = true
        add!(group, mesh)
    end
    instances = InstancedMesh(BoxGeometry(width=0.1, height=0.1, depth=0.1),
                              MeshLambertMaterial(), 2)
    instances.cast_shadow = true
    add!(group, instances)
    for light in (DirectionalLight(), PointLight())
        light.position = Vec3(1.0, 3.0, 2.0)
        light.cast_shadow = true
        add!(scene, light)
    end
    return scene
end

function _counted_reads(frame, scene)
    frame(scene)
    Threads.atomic_xchg!(_COUNTING_GROUP_READS, 0)
    frame(scene)
    return _COUNTING_GROUP_READS[]
end

@testset "shadowed render! and soft_render_scene reuse one traversal's world matrices (RP-5)" begin
    # three.js updates every matrixWorld once per frame (Object3D
    # updateMatrixWorld, called from WebGLRenderer.render) and the shadow pass
    # reads object.matrixWorld. Transform reads of a shared ancestor must not
    # grow with the number of drawables below it.
    camera = _pipeline_camera(z=4.0)
    frames = [
        "render! shadows, cached" => scene -> render!(
            RenderTarget(24, 24), scene, camera; shadows=true, shadow_resolution=16,
            cache=RenderCache()),
        "render! shadows, uncached" => scene -> render!(
            RenderTarget(24, 24), scene, camera; shadows=true, shadow_resolution=16),
        "soft_render_scene" => scene -> soft_render_scene(scene, camera, 16, 16),
        "soft_render_scene, workspace" => scene -> soft_render_scene(
            scene, camera, 16, 16; workspace=SoftRenderSceneWorkspace()),
    ]
    for (name, frame) in frames
        few = _counted_reads(frame, _counting_group_scene(2))
        many = _counted_reads(frame, _counting_group_scene(12))
        @test many == few
        many == few || @info "ancestor transform reads" name few many
    end
end

_primitive_geometry(positions::Vector{Float64}) =
    BufferGeometry(positions, Float64[], Float64[], Int[], length(positions) ÷ 3, 0)

# A receiving ground plane at y = 0, `casters`, and a shadow-casting `light`.
function _primitive_shadow_scene(light, casters...)
    scene = Scene()
    add!(scene, AmbientLight(intensity=0.2))
    ground = Mesh(PlaneGeometry(width=4.0, height=4.0), MeshLambertMaterial())
    ground.rotation = Euler(-π / 2, 0.0, 0.0)
    ground.receive_shadow = true
    add!(scene, ground)
    foreach(caster -> add!(scene, caster), casters)
    light.cast_shadow = true
    add!(scene, light)
    return scene
end

function _overhead_light()
    light = DirectionalLight()
    light.position = Vec3(0.0, 5.0, 0.0)
    return light
end

# The square x, z in {-1, 1} at height 1; a loop closes it along x = -1.
_square_line(type; cast_shadow=true, linewidth=4.0) =
    type(_primitive_geometry(Float64[-1, 1, -1, 1, 1, -1, 1, 1, 1, -1, 1, 1]),
         LineBasicMaterial(linewidth=linewidth); cast_shadow=cast_shadow)

function _primitive_visibility(light, point, casters...; resolution=128)
    scene = _primitive_shadow_scene(light, casters...)
    return shadow_visibility(compute_shadow_map(scene, light; resolution=resolution), point)
end

@testset "line and point objects cast shadows when cast_shadow is set" begin
    # three.js Object3D.castShadow defaults to false, and WebGLShadowMap's
    # renderObject draws `isMesh || isLine || isPoints` objects that cast.
    segment = _primitive_geometry(Float64[0, 0, 0, 1, 0, 0])
    for type in (LineObject, LineSegments, LineLoop)
        line = type(segment, LineBasicMaterial())
        @test line.cast_shadow === false
        @test type(segment, LineBasicMaterial(); cast_shadow=true).cast_shadow
        # Field layouts from before `render_order` and before `cast_shadow`.
        old = type(Vec3(), Euler(), Vec3(1.0, 1.0, 1.0), nothing, AbstractObject3D[],
                   true, "old", 1, segment, LineBasicMaterial(), Float64[], String[])
        @test old.render_order == 0.0 && old.cast_shadow === false
        ordered = type(Vec3(), Euler(), Vec3(1.0, 1.0, 1.0), nothing,
                       AbstractObject3D[], true, "ordered", 2, segment,
                       LineBasicMaterial(), Float64[], String[], 2.0)
        @test ordered.render_order == 2.0 && ordered.cast_shadow === false
        line.cast_shadow = true
        @test clone(line).cast_shadow
        @test copy!(type(segment, LineBasicMaterial()), line).cast_shadow
    end
    @test PointsObject(segment, PointsMaterial()).cast_shadow === false
    @test PointsObject(segment, PointsMaterial(); cast_shadow=true).cast_shadow

    # Segments follow the colour pass: the loop's closing edge (x = -1)
    # shadows the ground under it, the strip through the same vertices has no
    # segment there, and a non-casting line leaves the ground lit.
    below_closing_edge = Vec3(-1.0, 0.0, 0.0)
    below_first_edge = Vec3(0.0, 0.0, -1.0)
    @test _primitive_visibility(_overhead_light(), below_closing_edge,
                                _square_line(LineLoop)) == 0.0
    @test _primitive_visibility(_overhead_light(), below_first_edge,
                                _square_line(LineLoop)) == 0.0
    @test _primitive_visibility(_overhead_light(), below_closing_edge,
                                _square_line(LineObject)) == 1.0
    @test _primitive_visibility(_overhead_light(), below_first_edge,
                                _square_line(LineObject)) == 0.0
    @test _primitive_visibility(_overhead_light(), below_first_edge,
                                _square_line(LineSegments)) == 0.0
    @test _primitive_visibility(_overhead_light(), below_first_edge,
                                _square_line(LineLoop; cast_shadow=false)) == 1.0

    # Points are 1-pixel depth samples (depth.glsl.js writes no gl_PointSize);
    # under a point light the shadow falls where the light's ray through the
    # point meets the ground, on the six-face cube map.
    point = PointsObject(_primitive_geometry(Float64[0.2, 1.0, 0.1]),
                         PointsMaterial(size=20.0); cast_shadow=true)
    point_light = PointLight()
    point_light.position = Vec3(0.0, 3.0, 0.0)
    @test _primitive_visibility(point_light, Vec3(0.3, 0.0, 0.15), point) == 0.0
    @test _primitive_visibility(point_light, Vec3(0.6, 0.0, 0.15), point) == 1.0
    @test _primitive_visibility(_overhead_light(), Vec3(0.2, 0.0, 0.1), point) == 0.0

    # A segment that rises past the spot light's height crosses its near
    # plane; the part in front still casts. The ray from the light (0, 4, 0) to
    # the ground point (1, 0, 0) meets the segment at (0.5, 2, 0).
    crossing = LineSegments(_primitive_geometry(Float64[0.5, 1.0, 0.0, 0.5, 6.0, 0.0]),
                            LineBasicMaterial(linewidth=4.0); cast_shadow=true)
    spot = SpotLight()
    spot.position = Vec3(0.0, 4.0, 0.0)
    @test _primitive_visibility(spot, Vec3(1.0, 0.0, 0.0), crossing) == 0.0
    @test _primitive_visibility(spot, Vec3(0.3, 0.0, 0.0), crossing) == 1.0

    # Non-casting lines and points leave the map bit-identical to a scene
    # without them.
    light_a = _overhead_light()
    light_b = _overhead_light()
    plain = compute_shadow_map(_primitive_shadow_scene(light_a), light_a; resolution=64)
    with_primitives = compute_shadow_map(
        _primitive_shadow_scene(light_b, _square_line(LineLoop; cast_shadow=false),
                                PointsObject(_primitive_geometry(Float64[0.0, 1.0, 0.0]),
                                             PointsMaterial())),
        light_b; resolution=64)
    @test isequal(plain.depth, with_primitives.depth)
    @test plain.light_vp == with_primitives.light_vp

    # render! uses the same casters, cached and uncached alike. Smooth shading
    # evaluates the shadow per pixel; flat shading samples it once per ground
    # triangle, away from the thin line shadow.
    camera = PerspectiveCamera(fov=0.9, aspect=1.0, near=0.1, far=30.0)
    camera.position = Vec3(0.0, 4.0, 3.0)
    look_at!(camera, Vec3(0.0, 0.0, 0.0))
    frames = map((true, false)) do casts
        scene = _primitive_shadow_scene(_overhead_light(),
                                        _square_line(LineLoop; cast_shadow=casts))
        uncached = RenderTarget(48, 48)
        render!(uncached, scene, camera; shading=:smooth, shadows=true,
                shadow_resolution=128)
        cached = RenderTarget(48, 48)
        render!(cached, scene, camera; shading=:smooth, shadows=true,
                shadow_resolution=128, cache=RenderCache())
        @test cached.color == uncached.color
        uncached
    end
    @test sum(frames[1].color) < sum(frames[2].color)

    # The WebGL export has no line or point shadow caster; it must not drop one.
    scene = _primitive_shadow_scene(_overhead_light(), _square_line(LineLoop))
    path = tempname() * ".html"
    @test_throws ArgumentError save_webgl_html(
        path, [WebGLExportCase("lines", "Lines", "", scene)]; chrome=false)
    @test !isfile(path)

    if _PIPELINE_ALLOC_CHECKS
        build = count -> begin
            casters = [begin
                line = _square_line(LineSegments)
                line.position = Vec3(0.0, 0.01index, 0.0)
                line
            end for index in 1:count]
            _primitive_shadow_scene(_overhead_light(), casters...)
        end
        @test _bytes_per_object(_shadow_frame!, build, _pipeline_camera(z=4.0)) <= 8
    end
end

function _instanced_square(draw_mode; cast_shadow=true, offset=0.0)
    positions = draw_mode === :points ?
        Float64[-0.9, 1, -0.9, 0.9, 1, -0.9, 0.9, 1, 0.9, -0.9, 1, 0.9] :
        Float64[-1, 1, -1, 1, 1, -1, 1, 1, 1, -1, 1, 1]
    material = draw_mode === :points ? PointsMaterial(size=20.0) :
               LineBasicMaterial(linewidth=4.0)
    instances = InstancedMesh(_primitive_geometry(positions), material, 2;
                              draw_mode=draw_mode, cast_shadow=cast_shadow)
    set_instance_matrix!(instances, 1, mat4_translation(offset, 0.0, 0.0))
    set_instance_matrix!(instances, 2, mat4_translation(offset + 0.5, 0.0, 0.0))
    return instances
end

_instanced_square_line(type, offset) = begin
    line = _square_line(type)
    line.position = Vec3(offset, 0.0, 0.0)
    line
end

@testset "InstancedMesh points and lines cast shadows when cast_shadow is set" begin
    # An InstancedMesh drawn as points or lines (`draw_mode`) is a point or
    # line drawable in the colour pass, so with cast_shadow (three.js
    # WebGLShadowMap renderObject draws every casting isLine/isPoints object)
    # each instance casts exactly what the matching point or line object
    # placed at that instance's transform casts.
    for (mode, type) in ((:lines, LineSegments), (:line_strip, LineObject),
                         (:line_loop, LineLoop), (:points, PointsObject))
        for light in (_overhead_light, () -> (l = PointLight(); l.position = Vec3(0.2, 3.0, 0.1); l),
                      () -> (l = SpotLight(); l.position = Vec3(0.0, 4.0, 0.5); l))
            light_a = light(); light_b = light()
            instanced = _primitive_shadow_scene(light_a, _instanced_square(mode))
            separate = if mode === :points
                objects = map((0.0, 0.5)) do offset
                    object = PointsObject(_primitive_geometry(
                        Float64[-0.9, 1, -0.9, 0.9, 1, -0.9, 0.9, 1, 0.9, -0.9, 1, 0.9]),
                        PointsMaterial(size=20.0); cast_shadow=true)
                    object.position = Vec3(offset, 0.0, 0.0)
                    object
                end
                _primitive_shadow_scene(light_b, objects...)
            else
                _primitive_shadow_scene(light_b, _instanced_square_line(type, 0.0),
                                        _instanced_square_line(type, 0.5))
            end
            a = compute_shadow_map(instanced, light_a; resolution=64)
            b = compute_shadow_map(separate, light_b; resolution=64)
            @test any(isfinite, a.depth)
            @test isequal(a.depth, b.depth)
            @test a.light_vp == b.light_vp
        end
        # Without cast_shadow the map stays empty.
        light = _overhead_light()
        silent = compute_shadow_map(
            _primitive_shadow_scene(light, _instanced_square(mode; cast_shadow=false)),
            light; resolution=64)
        @test all(isinf, silent.depth)
        # The WebGL export has no such caster and raises rather than drop it.
        scene = _primitive_shadow_scene(_overhead_light(), _instanced_square(mode))
        path = tempname() * ".html"
        @test_throws "shadow-casting lines or points" save_webgl_html(
            path, [WebGLExportCase("instanced", "Instanced", "", scene)]; chrome=false)
        @test !isfile(path)
    end
end

# Two instances of a dense patch of segments or points (spacing 0.01) at
# height 1, so the shadow they cast is an area rather than thin lines.
function _dense_instanced_patch(draw_mode; cast_shadow=true)
    positions = Float64[]
    for i in 0:40
        if draw_mode === :points
            for j in 0:40
                append!(positions, (-0.2 + 0.01i, 1.0, -0.2 + 0.01j))
            end
        else
            append!(positions, (-0.2, 1.0, -0.2 + 0.01i, 0.2, 1.0, -0.2 + 0.01i))
        end
    end
    material = draw_mode === :points ? PointsMaterial(size=1.0) : LineBasicMaterial()
    instances = InstancedMesh(_primitive_geometry(positions), material, 2;
                              draw_mode=draw_mode, cast_shadow=cast_shadow)
    set_instance_matrix!(instances, 1, mat4_translation(-0.5, 0.0, 0.0))
    set_instance_matrix!(instances, 2, mat4_translation(0.5, 0.0, 0.0))
    return instances
end

@testset "render! and render_msaa! draw instanced point and line shadows" begin
    camera = PerspectiveCamera(fov=0.9, aspect=1.0, near=0.1, far=30.0)
    camera.position = Vec3(0.0, 3.0, 2.0)
    look_at!(camera, Vec3(0.0, 0.0, 0.0))
    for mode in (:lines, :points)
        frames = map((true, false)) do casts
            scene = _primitive_shadow_scene(_overhead_light(),
                                            _dense_instanced_patch(mode; cast_shadow=casts))
            uncached = RenderTarget(40, 40)
            render!(uncached, scene, camera; shading=:smooth, shadows=true)
            cached = RenderTarget(40, 40)
            render!(cached, scene, camera; shading=:smooth, shadows=true,
                    cache=RenderCache())
            @test cached.color == uncached.color
            msaa = RenderTarget(40, 40)
            render_msaa!(msaa, scene, camera; samples=4, shading=:smooth, shadows=true)
            (uncached, msaa)
        end
        # Casting only darkens: every pixel is at most as bright, and the
        # shadowed ground is a patch, not a few pixels.
        for k in 1:2
            @test all(frames[1][k].color .<= frames[2][k].color)
            @test count(frames[1][k].color .< frames[2][k].color) > 60
        end
    end
end

@testset "render_tiled! records draw depth and normal materials without fog" begin
    # three.js MeshDepthMaterial and MeshNormalMaterial have no fog
    # (depth.glsl.js, meshnormal.glsl.js include no fog chunk), so render!
    # draws them unfogged. render_tiled!'s recorded multi-band path must too,
    # including with material clipping planes (recorded with world positions)
    # and an orthographic camera (linear depth).
    for material in (MeshDepthMaterial(), MeshNormalMaterial(),
                     MeshDepthMaterial(clipping_planes=[Plane(Vec3(-1.0, 0.0, 0.0), 0.2)]),
                     MeshNormalMaterial(clipping_planes=[Plane(Vec3(0.0, 1.0, 0.0), 0.1)]))
        scene = Scene()
        scene.fog = Fog(color=Color3(0.9, 0.1, 0.1), near=1.0, far=6.0)
        add!(scene, Mesh(TorusKnotGeometry(), material))
        instances = InstancedMesh(BoxGeometry(width=0.4, height=0.4, depth=0.4), material, 2)
        set_instance_matrix!(instances, 1, mat4_translation(-1.2, 0.8, 0.5))
        set_instance_matrix!(instances, 2, mat4_translation(1.2, -0.8, -0.5))
        add!(scene, instances)
        for camera in _parity_cameras(), logarithmic_depth in (false, true)
            expected = RenderTarget(36, 30)
            render!(expected, scene, camera; logarithmic_depth=logarithmic_depth)
            @test maximum(expected.color[:, :, 2]) > 0.01      # fog would be red
            for tiles in (2, 5, 30)
                tiled = RenderTarget(36, 30)
                render_tiled!(tiled, scene, camera; tiles=tiles,
                              cache=[RenderCache() for _ in 1:Threads.nthreads()],
                              logarithmic_depth=logarithmic_depth)
                @test tiled.color == expected.color
                @test isequal(tiled.depth, expected.depth)
            end
        end
    end
end

# A user-defined node without a `layers` field.
mutable struct _PlainUserNode <: AbstractObject3D
    position::Vec3{Float64}
    rotation::Euler{Float64}
    scale::Vec3{Float64}
    parent::Union{Nothing,AbstractObject3D}
    children::Vector{AbstractObject3D}
    visible::Bool
end
_PlainUserNode() = _PlainUserNode(Vec3(), Euler(), Vec3(1.0, 1.0, 1.0), nothing,
                                  AbstractObject3D[], true)
Diff3D.get_position(node::_PlainUserNode) = node.position
Diff3D.get_rotation(node::_PlainUserNode) = node.rotation
Diff3D.get_scale(node::_PlainUserNode) = node.scale
Diff3D.get_children(node::_PlainUserNode) = node.children
Diff3D.get_parent(node::_PlainUserNode) = node.parent
Diff3D.is_visible(node::_PlainUserNode) = node.visible
Diff3D.set_parent!(node::_PlainUserNode, parent) = (node.parent = parent)

function _every_node_type()
    geometry = BoxGeometry()
    line_geometry = BufferGeometry(Float64[0, 0, 0, 1, 0, 0], Float64[], Float64[],
                                   Int[], 2, 0)
    bone = Bone()
    skeleton = Skeleton([bone])
    skin = fill((1, 1, 1, 1), geometry.n_vertices)
    weights = fill((1.0, 0.0, 0.0, 0.0), geometry.n_vertices)
    return AbstractObject3D[
        Object3D(Vec3(), Euler(), Vec3(1.0, 1.0, 1.0), nothing, AbstractObject3D[],
                 true, "object", 1),
        Scene(), Group(), Mesh(geometry, MeshBasicMaterial()),
        LineObject(line_geometry, LineBasicMaterial()),
        PointsObject(line_geometry, PointsMaterial()),
        InstancedMesh(geometry, MeshBasicMaterial(), 2),
        LineSegments(line_geometry, LineBasicMaterial()),
        LineLoop(line_geometry, LineBasicMaterial()),
        Sprite(SpriteMaterial()), LOD(), bone,
        SkinnedMesh(geometry, MeshBasicMaterial(), skeleton, skin, weights),
        AmbientLight(), DirectionalLight(), PointLight(), SpotLight(),
        HemisphereLight(), RectAreaLight(), LightProbe(),
        PerspectiveCamera(), OrthographicCamera(),
    ]
end

@testset "built-in nodes store their layer mask (layer lookups)" begin
    # three.js Object3D owns `this.layers = new Layers()` (Object3D.js
    # constructor); Diff3D's built-in nodes keep the mask in a `layers` field,
    # so per-object lookups never take the global store's lock.
    for node in _every_node_type()
        @test hasfield(typeof(node), :layers)
        layers = object_layers(node)
        @test layers === getfield(node, :layers)
        @test layers.mask == UInt32(1)
        layers_set!(layers, 3)
        @test object_layers(node).mask == UInt32(1) << 3
        @test !haskey(Diff3D._OBJECT_LAYER_STORE, node)
        # three.js copy() copies layers.mask into the copy's own Layers.
        copied = clone(node; recursive=false)
        @test object_layers(copied) !== layers
        @test object_layers(copied).mask == layers.mask
        layers_enable!(object_layers(copied), 5)
        @test layers.mask == UInt32(1) << 3
        target = clone(node; recursive=false)
        target_layers = object_layers(target)
        layers_set!(layers, 7)
        copy!(target, node; recursive=false)
        @test object_layers(target) === target_layers
        @test target_layers.mask == UInt32(1) << 7
    end
    # Each node gets its own default mask, including the old positional layouts.
    first_group = Group()
    second_group = Group()
    @test object_layers(first_group) !== object_layers(second_group)
    old_mesh = Mesh(Vec3(), Euler(), Vec3(1.0, 1.0, 1.0), nothing, AbstractObject3D[],
                    true, "old", 1, BoxGeometry(), MeshBasicMaterial(), nothing, false,
                    false, Float64[], String[])
    @test object_layers(old_mesh).mask == UInt32(1)
    # Lights and cameras too: the field layouts from before `layers`.
    old_light = AmbientLight(Vec3(), Euler(), Vec3(1.0, 1.0, 1.0), nothing,
                             AbstractObject3D[], true, "old", 1, Color3(1.0, 1.0, 1.0), 1.0)
    @test object_layers(old_light).mask == UInt32(1)
    old_camera = PerspectiveCamera(Vec3(), Euler(), Vec3(1.0, 1.0, 1.0), nothing,
                                   AbstractObject3D[], true, "old", 1, 0.9, 1.0, 0.1,
                                   10.0, Vec3(0.0, 0.0, -1.0), Vec3(0.0, 1.0, 0.0))
    @test object_layers(old_camera).mask == UInt32(1)
    @test object_layers(old_camera) !== object_layers(PerspectiveCamera())

    # Types without the field keep the persistent store.
    user = _PlainUserNode()
    @test !hasfield(typeof(user), :layers)
    layers_set!(object_layers(user), 2)
    @test object_layers(user).mask == UInt32(1) << 2
    @test haskey(Diff3D._OBJECT_LAYER_STORE, user)
    # copy! between the two storage kinds carries the mask both ways.
    stored_to_field = copy!(Group(), Group(); recursive=false)
    @test object_layers(stored_to_field).mask == UInt32(1)
    group = Group()
    layers_set!(object_layers(group), 9)
    other_user = _PlainUserNode()
    Diff3D._copy_object_layers!(other_user, group)
    @test object_layers(other_user).mask == UInt32(1) << 9
    Diff3D._copy_object_layers!(group, user)
    @test object_layers(group).mask == UInt32(1) << 2

    # Rendering and raycasting test the stored masks.
    scene = Scene()
    near_mesh = Mesh(PlaneGeometry(width=4.0, height=4.0), MeshBasicMaterial(color=Color3(1.0, 0.0, 0.0)))
    near_mesh.position = Vec3(0.0, 0.0, 1.0)
    layers_set!(object_layers(near_mesh), 1)
    far_mesh = Mesh(PlaneGeometry(width=4.0, height=4.0), MeshBasicMaterial(color=Color3(0.0, 0.0, 1.0)))
    add!(scene, near_mesh)
    add!(scene, far_mesh)
    camera = _pipeline_camera(z=4.0)
    target = RenderTarget(8, 8)
    render!(target, scene, camera)
    @test target.color[4, 4, :] == [0.0, 0.0, 1.0]
    layers_enable!(object_layers(camera), 1)
    render!(target, scene, camera; cache=RenderCache())
    @test target.color[4, 4, :] == [1.0, 0.0, 0.0]
    ray = Raycaster(Vec3(0.0, 0.0, 4.0), Vec3(0.0, 0.0, -1.0))
    hits = raycast(ray, scene)
    @test !isempty(hits) && all(hit.object === far_mesh for hit in hits)
    layers_enable!(ray.layers, 1)
    @test first(raycast(ray, scene)).object === near_mesh

    # Light layers filter lighting (three.js WebGLRenderer.projectObject tests
    # every light's layers against the camera's) on every renderer.
    lit_scene = Scene()
    add!(lit_scene, Mesh(PlaneGeometry(width=4.0, height=4.0), MeshLambertMaterial()))
    sun = DirectionalLight(position=Vec3(0.0, 0.0, 5.0))
    add!(lit_scene, sun)
    lit_camera = _pipeline_camera(z=4.0)
    lit = RenderTarget(8, 8)
    render!(lit, lit_scene, lit_camera)
    @test lit.color[4, 4, 1] > 0.3      # Lambert: intensity / π
    layers_set!(object_layers(sun), 4)
    for draw! in ((t, s, c) -> render!(t, s, c), (t, s, c) -> render!(t, s, c; cache=RenderCache()),
                  (t, s, c) -> render_pooled!(t, s, c, RenderCache()),
                  (t, s, c) -> render_tiled!(t, s, c; tiles=2))
        dark = RenderTarget(8, 8)
        draw!(dark, lit_scene, lit_camera)
        @test dark.color[4, 4, 1] == 0.0
    end
    layers_enable!(object_layers(lit_camera), 4)
    relit = RenderTarget(8, 8)
    render!(relit, lit_scene, lit_camera)
    @test relit.color == lit.color

    # Concurrent mask reads and writes on distinct nodes of both storage kinds.
    nodes = AbstractObject3D[i % 2 == 0 ? PointLight() : _PlainUserNode() for i in 1:64]
    Threads.@threads for i in eachindex(nodes)
        layers_set!(object_layers(nodes[i]), i % 31)
    end
    @test all(object_layers(nodes[i]).mask == UInt32(1) << (i % 31) for i in eachindex(nodes))
end
