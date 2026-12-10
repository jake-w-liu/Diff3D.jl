using Test, Diff3D

# Per-object `frustum_culled`, `cast_shadow` and `receive_shadow` against
# three.js r186 (src/core/Object3D.js, src/renderers/WebGLRenderer.js,
# src/renderers/webgl/WebGLShadowMap.js). Oracle values were printed by three.js
# r186 under Node (`import * as THREE from ".../build/three.module.js"`).

const _OF = Diff3D

# A user-defined node type with no Object3D state field.
mutable struct _OFPlainNode <: AbstractObject3D
    position::Vec3{Float64}
    rotation::Euler{Float64}
    scale::Vec3{Float64}
    parent::Union{Nothing,AbstractObject3D}
    children::Vector{AbstractObject3D}
    visible::Bool
end
_OFPlainNode() = _OFPlainNode(Vec3(), Euler(), Vec3(1.0, 1.0, 1.0), nothing,
                              AbstractObject3D[], true)

function _of_skinned(geo, mat)
    bone = Bone()
    return _OF.SkinnedMesh(geo, mat, _OF.Skeleton([bone]),
                           [ntuple(_ -> 1, 4) for _ in 1:geo.n_vertices],
                           [(1.0, 0.0, 0.0, 0.0) for _ in 1:geo.n_vertices])
end

# Every built-in node type, built through its public constructor.
function _of_all_nodes()
    geo = BoxGeometry()
    mat = MeshBasicMaterial()
    return AbstractObject3D[
        Object3D(), Scene(), Group(), Mesh(geo, mat),
        _OF.LineObject(geo, LineBasicMaterial()), _OF.PointsObject(geo, PointsMaterial()),
        _OF.InstancedMesh(geo, mat, 2), _OF.LineSegments(geo, LineBasicMaterial()),
        _OF.LineLoop(geo, LineBasicMaterial()), _OF.Sprite(_OF.SpriteMaterial()),
        _OF.LOD(), Bone(), _of_skinned(geo, mat),
        AmbientLight(), DirectionalLight(), PointLight(), SpotLight(),
        _OF.HemisphereLight(), _OF.RectAreaLight(), _OF.LightProbe(),
        PerspectiveCamera(), OrthographicCamera(),
    ]
end

# One node of each type `_of_all_nodes` builds.
function _of_node_like(node)
    kind = typeof(node)
    for candidate in _of_all_nodes()
        typeof(candidate) === kind && return candidate
    end
    error("no node of type $kind")
end

# A scene exercising every CPU drawing path, with copies of each drawable
# placed outside the view frustum (behind the camera, beyond the far plane and
# to the side) so culling has something to remove.
function _of_scene()
    scene = Scene()
    add!(scene, AmbientLight(intensity=0.3))
    sun = DirectionalLight(intensity=1.5, cast_shadow=true)
    sun.position = Vec3(2.0, 4.0, 3.0)
    add!(scene, sun)
    placements = (Vec3(0.0, 0.0, 0.0), Vec3(0.0, 0.0, 9.0), Vec3(0.0, 0.0, -40.0),
                  Vec3(9.0, 0.0, 0.0))
    for (k, base) in enumerate(placements)
        lit = Mesh(SphereGeometry(radius=0.6), MeshStandardMaterial(color=Color3(0.8, 0.3, 0.2));
                   cast_shadow=true, receive_shadow=true)
        lit.position = base + Vec3(-1.2, 0.4, 0.0)
        add!(scene, lit)
        smooth = Mesh(BoxGeometry(), MeshPhongMaterial(color=Color3(0.2, 0.7, 0.3));
                      flat_shading=false, receive_shadow=true)
        smooth.position = base + Vec3(1.2, 0.4, 0.0)
        add!(scene, smooth)
        glass = Mesh(BoxGeometry(width=0.7, height=0.7, depth=0.7),
                     MeshBasicMaterial(color=Color3(0.2, 0.3, 0.9), transparent=true, opacity=0.5))
        glass.position = base + Vec3(0.0, 1.0, 0.5)
        add!(scene, glass)
        wire = Mesh(BoxGeometry(width=0.5, height=0.5, depth=0.5),
                    MeshBasicMaterial(color=Color3(1.0, 1.0, 0.0), wireframe=true))
        wire.position = base + Vec3(0.0, -0.8, 0.5)
        add!(scene, wire)
        blended_wire = Mesh(BoxGeometry(width=0.4, height=0.4, depth=0.4),
                            MeshBasicMaterial(color=Color3(0.0, 1.0, 1.0), wireframe=true,
                                              transparent=true, opacity=0.6))
        blended_wire.position = base + Vec3(-0.6, -0.8, 0.5)
        add!(scene, blended_wire)
        inst = _OF.InstancedMesh(BoxGeometry(width=0.3, height=0.3, depth=0.3),
                                 MeshLambertMaterial(color=Color3(0.9, 0.9, 0.9)), 3;
                                 cast_shadow=true, receive_shadow=true)
        for i in 1:3
            _OF.set_instance_matrix!(inst, i, mat4_translation(0.5 * (i - 2), -0.4, 0.8))
        end
        inst.position = base
        add!(scene, inst)
        inst_glass = _OF.InstancedMesh(BoxGeometry(width=0.25, height=0.25, depth=0.25),
                                       MeshBasicMaterial(color=Color3(1.0, 0.5, 0.0),
                                                         transparent=true, opacity=0.4), 2)
        for i in 1:2
            _OF.set_instance_matrix!(inst_glass, i, mat4_translation(0.6 * (i - 1), 1.3, 0.0))
        end
        inst_glass.position = base
        add!(scene, inst_glass)
        skinned = _of_skinned(BoxGeometry(width=0.4, height=0.4, depth=0.4),
                              MeshLambertMaterial(color=Color3(0.6, 0.2, 0.8)))
        skinned.position = base + Vec3(0.8, -0.9, 0.3)
        add!(scene, skinned)
        line = _OF.LineObject(BoxGeometry(width=0.3, height=0.3, depth=0.3),
                              LineBasicMaterial(color=Color3(1.0, 0.0, 1.0)))
        line.position = base + Vec3(-1.6, -0.9, 0.0)
        add!(scene, line)
        points = _OF.PointsObject(BoxGeometry(width=0.3, height=0.3, depth=0.3),
                                  PointsMaterial(color=Color3(1.0, 1.0, 1.0), size=3.0,
                                                 size_attenuation=false))
        points.position = base + Vec3(1.7, -0.9, 0.0)
        add!(scene, points)
        sprite = _OF.Sprite(_OF.SpriteMaterial(color=Color3(0.3, 1.0, 0.3)))
        sprite.position = base + Vec3(0.0, 1.6, 0.0)
        sprite.scale = Vec3(0.3, 0.3, 1.0)
        add!(scene, sprite)
    end
    floor = Mesh(PlaneGeometry(width=8.0, height=8.0), MeshStandardMaterial(); receive_shadow=true)
    floor.rotation = Euler(-pi / 2, 0.0, 0.0)
    floor.position = Vec3(0.0, -1.3, 0.0)
    add!(scene, floor)
    return scene
end

function _of_camera()
    camera = PerspectiveCamera(fov=deg2rad(50.0), aspect=1.0, near=0.5, far=30.0)
    camera.position = Vec3(0.0, 1.0, 6.0)
    return camera
end

_of_set_all!(scene, value::Bool) =
    traverse(scene, node -> (node.frustum_culled = value; nothing))

# Every CPU renderer's image of `scene`, keyed by entry point.
function _of_images(scene, camera)
    images = Dict{String,Any}()
    for shading in (:flat, :smooth), shadows in (false, true)
        rt = RenderTarget(48, 48)
        render!(rt, scene, camera; shading=shading, shadows=shadows)
        images["render! $shading $shadows"] = copy(rt.color)
        cache = RenderCache()
        render!(rt, scene, camera; shading=shading, shadows=shadows, cache=cache)
        render!(rt, scene, camera; shading=shading, shadows=shadows, cache=cache)
        images["render! cached $shading $shadows"] = copy(rt.color)
        render!(rt, scene, camera; shading=shading, shadows=shadows, sort_objects=false)
        images["render! unsorted $shading $shadows"] = copy(rt.color)
        render_msaa!(rt, scene, camera; samples=4, shading=shading, shadows=shadows)
        images["render_msaa! $shading $shadows"] = copy(rt.color)
    end
    rt = RenderTarget(48, 48)
    render_pooled!(rt, scene, camera, RenderCache())
    images["render_pooled!"] = copy(rt.color)
    render_tiled!(rt, scene, camera; tiles=2)
    images["render_tiled!"] = copy(rt.color)
    render_tiled!(rt, scene, camera; tiles=2, cache=[RenderCache(), RenderCache()])
    images["render_tiled! cached"] = copy(rt.color)
    return images
end

@testset "frustum_culled is an Object3D property, default true" begin
    # Object3D.js:315 (`this.frustumCulled = true`) on every node type;
    # Node: `new THREE.<Type>().frustumCulled` is true for Object3D, Group,
    # Mesh, Line, LineSegments, LineLoop, Points, Sprite, InstancedMesh,
    # SkinnedMesh and PointLight.
    for node in _of_all_nodes()
        kind = nameof(typeof(node))
        @test node.frustum_culled === true
        @test :frustum_culled in propertynames(node) && hasproperty(node, :frustum_culled)
        @test allunique(propertynames(node))
        # Reading or assigning the default creates no out-of-line state.
        @test getfield(node, :_object3d) === nothing
        node.frustum_culled = true
        @test getfield(node, :_object3d) === nothing
        node.frustum_culled = false
        @test node.frustum_culled === false
        @test_throws ArgumentError (node.frustum_culled = 0)
        @test_throws ArgumentError (node.frustum_culled = nothing)
        @test node.frustum_culled === false
        node.frustum_culled = true
        @test node.frustum_culled === true
    end
    # A user-defined node without the state field reads the default and
    # cannot hold another value.
    plain = _OFPlainNode()
    @test plain.frustum_culled === true && hasproperty(plain, :frustum_culled)
    @test_throws ArgumentError (plain.frustum_culled = false)
end

@testset "copy! and clone carry frustum_culled" begin
    # Object3D.copy (Object3D.js:1632) copies frustumCulled; clone is
    # `new this.constructor().copy(this)`. Node, for every type above:
    # o.frustumCulled = false; o.clone().frustumCulled -> false, and
    # t.frustumCulled = false; t.copy(new Type()).frustumCulled -> true.
    for node in _of_all_nodes()
        node isa Scene && continue  # a Scene is never cloned into a subtree
        node.frustum_culled = false
        @test clone(node; recursive=false).frustum_culled === false
        target = _of_node_like(node)
        @test copy!(target, node; recursive=false).frustum_culled === false
        @test copy!(target, _of_node_like(node); recursive=false).frustum_culled === true
    end
    scene = Scene()
    scene.frustum_culled = false
    @test clone(scene).frustum_culled === false
    # A recursive clone carries each child's flag.
    root = Group()
    child = Mesh(BoxGeometry(), MeshBasicMaterial())
    child.frustum_culled = false
    add!(root, child)
    @test only(get_children(clone(root))).frustum_culled === false
end

@testset "get_object_by_property matches frustum_culled" begin
    # Object3D.getObjectByProperty (Object3D.js:948-967) compares `this[name]`.
    root = Group()
    a = Mesh(BoxGeometry(), MeshBasicMaterial())
    b = Mesh(BoxGeometry(), MeshBasicMaterial())
    add!(root, a)
    add!(root, b)
    b.frustum_culled = false
    @test _OF.get_object_by_property(root, :frustum_culled, false) === b
    @test _OF.get_object_by_property(root, :frustum_culled, true) === root
    @test length(_OF.get_objects_by_property(root, :frustum_culled, true)) == 2
    # The search creates no state.
    @test getfield(a, :_object3d) === nothing
end

@testset "frustum_culled = false skips the culling test" begin
    # WebGLRenderer.js:1892/1914 and WebGLShadowMap.js:526 test
    # `! object.frustumCulled || object.intersectsFrustum(frustum)`. The CPU
    # culling test records each tested geometry's bounds in the cache; with
    # `sort_objects=false` nothing else does for these opaque drawables.
    camera = _of_camera()
    for build in (() -> Mesh(BoxGeometry(), MeshBasicMaterial()),
                  () -> _OF.InstancedMesh(BoxGeometry(), MeshBasicMaterial(), 2),
                  () -> _of_skinned(BoxGeometry(), MeshBasicMaterial())),
        shading in (:flat, :smooth)
        scene = Scene()
        node = build()
        node.position = Vec3(0.0, 0.0, -100.0)  # beyond the far plane
        add!(scene, node)
        tested(fc; frustum_cull=true) = begin
            node.frustum_culled = fc
            cache = RenderCache()
            render!(RenderTarget(16, 16), scene, camera; shading=shading,
                    sort_objects=false, frustum_cull=frustum_cull, cache=cache)
            !isempty(cache.bounds)
        end
        @test tested(true)
        @test !tested(false)
        # The global keyword still wins: frustum_cull=false culls nothing.
        @test !tested(true; frustum_cull=false)
    end
    # A blended instanced mesh is culled per instance by the transparent pass.
    scene = Scene()
    inst = _OF.InstancedMesh(BoxGeometry(), MeshBasicMaterial(transparent=true, opacity=0.5), 2)
    inst.position = Vec3(0.0, 0.0, -100.0)
    add!(scene, inst)
    for fc in (true, false)
        inst.frustum_culled = fc
        cache = RenderCache()
        render!(RenderTarget(16, 16), scene, camera; cache=cache)
        # The transparent pass records the sort centre either way; the
        # culling test drops every instance only when it runs.
        @test isempty(cache.transparent_items) == fc
    end
    # render_tiled!'s blended wireframes follow the same rule.
    scene = Scene()
    wire = Mesh(BoxGeometry(), MeshBasicMaterial(wireframe=true, transparent=true, opacity=0.5))
    wire.position = Vec3(0.0, 0.0, -100.0)
    add!(scene, wire)
    for fc in (true, false)
        wire.frustum_culled = fc
        cache = RenderCache()
        render_tiled!(RenderTarget(16, 16), scene, camera; tiles=1, cache=[cache])
        @test isempty(cache.transparent_items) == fc
    end
end

@testset "a skinned mesh's render proxy carries frustum_culled" begin
    sm = _of_skinned(BoxGeometry(), MeshBasicMaterial())
    proxy = _OF._skinned_render_mesh(sm)
    @test proxy.frustum_culled === true && getfield(proxy, :_object3d) === nothing
    sm.frustum_culled = false
    proxy = _OF._skinned_render_mesh(sm)
    @test proxy.frustum_culled === false
    # The proxy holds its own state: the source's pivot does not reach the
    # world-space proxy.
    sm.pivot = Vec3(1.0, 0.0, 0.0)
    @test _OF._update_skinned_render_mesh!(proxy, sm).pivot === nothing
    @test proxy.frustum_culled === false
    sm.frustum_culled = true
    @test _OF._update_skinned_render_mesh!(proxy, sm).frustum_culled === true
end

@testset "Frame bounds follow geometry identity and mutations" begin
    scene = Scene()
    first, second = PlaneGeometry(), PlaneGeometry()
    material = MeshBasicMaterial()
    add!(scene, Mesh(first, material))
    add!(scene, Mesh(first, material))
    add!(scene, Mesh(second, material))
    target, camera, cache = RenderTarget(32, 32), _of_camera(), RenderCache()
    render!(target, scene, camera; cache)
    @test any(isfinite, target.depth)
    @test cache.bounds.first_geometry === first
    @test length(cache.bounds.others) == 1
    @test cache.bounds.first_sphere == cache.bounds.others[second]

    for geometry in (first, second)
        for i in 1:3:length(geometry.positions)
            geometry.positions[i] += 100.0
        end
    end
    render!(target, scene, camera; cache)
    @test all(isinf, target.depth)
    @test cache.bounds.first_sphere.center.x == 100.0
    @test cache.bounds.others[second].center.x == 100.0

    render!(target, Scene(), camera; cache)
    @test isempty(cache.bounds)
    @test isempty(cache.bounds.others)
end

@testset "frustum_culled never changes a CPU image" begin
    # The CPU renderers cull with the bounds of the geometry they draw this
    # frame, so a node that opts out of culling draws exactly what culling
    # kept; off-screen copies of every drawable kind are in the scene.
    camera = _of_camera()
    scene = _of_scene()
    culled = _of_images(scene, camera)
    _of_set_all!(scene, false)
    unculled = _of_images(scene, camera)
    for (key, image) in culled
        @test unculled[key] == image
    end
    # The scene draws something on every path.
    @test all(image -> any(!iszero, image), values(culled))
end

function _of_cached_frame_allocations(rt, scene, camera, cache)
    render!(rt, scene, camera; cache=cache)
    return @allocated render!(rt, scene, camera; cache=cache)
end

@testset "cached frames allocate the same with frustum_culled = false" begin
    if Base.JLOptions().opt_level > 0
        camera = _of_camera()
        scene = _of_scene()
        rt = RenderTarget(48, 48)
        cache = RenderCache()
        _of_cached_frame_allocations(rt, scene, camera, cache)
        culled = _of_cached_frame_allocations(rt, scene, camera, cache)
        _of_set_all!(scene, false)
        _of_cached_frame_allocations(rt, scene, camera, cache)
        unculled = _of_cached_frame_allocations(rt, scene, camera, cache)
        @test unculled <= culled
    end
end

# ------------------------- cast_shadow / receive_shadow -------------------------

# Drawables that held no field for a shadow flag before 2.1: the flag lives in
# the node's Object3D state.
_of_state_flag_nodes() = (
    (_OF.Sprite(_OF.SpriteMaterial()), (:cast_shadow, :receive_shadow)),
    (_OF.LineObject(BoxGeometry(), LineBasicMaterial()), (:receive_shadow,)),
    (_OF.LineSegments(BoxGeometry(), LineBasicMaterial()), (:receive_shadow,)),
    (_OF.LineLoop(BoxGeometry(), LineBasicMaterial()), (:receive_shadow,)),
    (_OF.PointsObject(BoxGeometry(), PointsMaterial()), (:receive_shadow,)),
)

@testset "Every drawable has cast_shadow and receive_shadow, default false" begin
    # Object3D.js:299/307 (castShadow = receiveShadow = false); Node prints
    # [frustumCulled, castShadow, receiveShadow] = [true, false, false] for
    # Mesh, Line, LineSegments, LineLoop, Points, Sprite, InstancedMesh and
    # SkinnedMesh.
    for node in _of_all_nodes()
        hasfield(typeof(node), :material) || continue
        @test node.cast_shadow === false && node.receive_shadow === false
        @test hasproperty(node, :cast_shadow) && hasproperty(node, :receive_shadow)
        @test _OF.object_casts_shadow(node) === false
        @test _OF.object_receives_shadow(node) === false
        @test allunique(propertynames(node))
    end
    # Node types that draw nothing have no shadow flags.
    for node in (Object3D(), Group(), Scene(), Bone(), _OF.LOD())
        @test !hasproperty(node, :cast_shadow) && !hasproperty(node, :receive_shadow)
    end
    for (node, names) in _of_state_flag_nodes()
        # Reading or assigning the default creates no out-of-line state.
        for name in names
            @test getproperty(node, name) === false
            setproperty!(node, name, false)
        end
        @test getfield(node, :_object3d) === nothing
        for name in names
            @test_throws ArgumentError setproperty!(node, name, 1)
            setproperty!(node, name, true)
            @test getproperty(node, name) === true
            @test getfield(node, :_object3d) !== nothing
        end
        @test _OF.object_receives_shadow(node) === true
        # copy! and clone carry the flags (Object3D.js:1629-1630); copying a
        # default node resets them. Node: o.receiveShadow = true;
        # o.clone().receiveShadow -> true; t.copy(new Type()) -> false.
        copied = clone(node; recursive=false)
        @test all(name -> getproperty(copied, name) === true, names)
        fresh = typeof(node) === _OF.Sprite ? _OF.Sprite(_OF.SpriteMaterial()) :
                typeof(node)(BoxGeometry(), node.material)
        copy!(copied, fresh; recursive=false)
        @test all(name -> getproperty(copied, name) === false, names)
        @test _OF.get_object_by_property(node, :receive_shadow, true) === node
    end
end

# The three_flags scene of the visual check: a Lambert floor and box under a
# shadow-casting directional light, a sprite above the floor, and a line and
# points lying on the floor across the box's shadow.
function _of_flag_scene(flag::Bool; line_material=LineBasicMaterial(color=Color3(1.0, 1.0, 0.0)))
    scene = Scene()
    light = DirectionalLight(color=Color3(1.0, 1.0, 1.0), intensity=2.0, cast_shadow=true)
    light.position = Vec3(2.0, 5.0, 1.0)
    add!(scene, light)
    floor = Mesh(PlaneGeometry(width=6.0, height=6.0),
                 MeshLambertMaterial(color=Color3(0.8, 0.8, 0.8)); receive_shadow=true)
    floor.rotation = Euler(-pi / 2, 0.0, 0.0)
    add!(scene, floor)
    box = Mesh(BoxGeometry(), MeshLambertMaterial(color=Color3(0.8, 0.2, 0.2)); cast_shadow=true)
    box.position = Vec3(0.0, 0.5, 0.0)
    add!(scene, box)
    sprite = _OF.Sprite(_OF.SpriteMaterial(color=Color3(0.2, 0.9, 0.2)))
    sprite.position = Vec3(-1.5, 1.2, 0.0)
    sprite.scale = Vec3(0.6, 0.6, 1.0)
    sprite.cast_shadow = flag
    add!(scene, sprite)
    line_geo = BufferGeometry(Float64[-2.5, 0.02, -1.5, 0.5, 0.02, 0.8,
                                      -2.5, 0.02, 0.0, 1.0, 0.02, -1.0],
                              Float64[], Float64[], Int[], 4, 0)
    line = _OF.LineSegments(line_geo, line_material)
    line.receive_shadow = flag
    add!(scene, line)
    points_geo = BufferGeometry(Float64[-1.2, 0.02, -0.6, -0.8, 0.02, -0.3, 1.5, 0.02, 1.5],
                                Float64[], Float64[], Int[], 3, 0)
    points = _OF.PointsObject(points_geo, PointsMaterial(color=Color3(0.3, 0.6, 1.0), size=4.0,
                                                         size_attenuation=false))
    points.receive_shadow = flag
    add!(scene, points)
    traverse(scene, node -> (node.frustum_culled = !flag; nothing))
    return scene
end

function _of_flag_camera()
    camera = PerspectiveCamera(fov=deg2rad(50.0), aspect=1.0, near=0.5, far=30.0)
    camera.position = Vec3(0.0, 3.0, 6.0)
    look_at!(camera, Vec3(0.0, 0.0, 0.0))
    return camera
end

@testset "Sprite cast_shadow and unlit receive_shadow change nothing, as in three.js" begin
    # three.js r186 in headless Chromium (64x64, antialias off, linear output,
    # PCFShadowMap): the scene with sprite.castShadow, line.receiveShadow and
    # points.receiveShadow set (and frustumCulled cleared everywhere) reads back
    # identical to the scene without them, worst difference 0 levels, and so
    # does the antialiased canvas. WebGLShadowMap.js:524 draws only meshes,
    # lines and points into shadow maps; linedashed/meshbasic/points/sprite
    # shaders have no receiveShadow term. The CPU render (smooth, shadows on)
    # and the exported viewer read back the same with and without the flags too
    # (worst difference 0 for each). Against three.js the CPU image differs by
    # up to 255 levels only where a line pixel lands one pixel apart (Diff3D
    # samples lines at integer pixel positions), mean 0.74 levels; the viewer
    # against antialiased three.js: worst 66 levels at line edges, mean 0.18.
    # Every line pixel three.js draws is the unshadowed (255, 255, 0), as is
    # every CPU line pixel, though the line crosses the box's shadow.
    camera = _of_flag_camera()
    rt = RenderTarget(64, 64)
    render!(rt, _of_flag_scene(true), camera; shading=:smooth, shadows=true)
    bytes = Int.(render_to_rgb8(rt))
    line_pixels = [Tuple(bytes[r, c, :]) for r in 1:64, c in 1:64
                   if bytes[r, c, 3] == 0 && bytes[r, c, 1] == bytes[r, c, 2] && bytes[r, c, 1] > 0]
    @test length(line_pixels) >= 28
    @test all(==((255, 255, 0)), line_pixels)
    for shading in (:flat, :smooth), shadows in (false, true)
        images = map((false, true)) do flag
            rt = RenderTarget(64, 64)
            render!(rt, _of_flag_scene(flag), camera; shading=shading, shadows=shadows)
            render_to_rgb8(rt)
        end
        @test images[1] == images[2]
        rt = RenderTarget(64, 64)
        render_msaa!(rt, _of_flag_scene(true), camera; shading=shading, shadows=shadows)
        on_bytes = render_to_rgb8(rt)
        render_msaa!(rt, _of_flag_scene(false), camera; shading=shading, shadows=shadows)
        @test on_bytes == render_to_rgb8(rt)
    end
end

@testset "A primitive receiving shadows with a lit material raises" begin
    camera = _of_flag_camera()
    lit = MeshLambertMaterial(color=Color3(1.0, 1.0, 0.0))
    scene = _of_flag_scene(true; line_material=lit)
    rt = RenderTarget(32, 32)
    @test_throws ArgumentError render!(rt, scene, camera; shadows=true)
    @test_throws ArgumentError render!(rt, scene, camera; shadows=true, cache=RenderCache())
    @test_throws ArgumentError render_msaa!(rt, scene, camera; shadows=true)
    path = tempname() * ".html"
    @test_throws ArgumentError save_webgl_html(
        path, [WebGLExportCase("c", "C", "", scene; camera=camera)]; chrome=false)
    # Without shadow maps the flag has nothing to apply: three.js reads
    # receiveShadow only with shadow-casting lights.
    @test render!(rt, scene, camera; shadows=false) === rt
    # render_pooled! and render_tiled! do not draw standalone lines.
    @test render_pooled!(rt, scene, camera, RenderCache()) === rt
    @test render_tiled!(rt, scene, camera; tiles=1) === rt
    # Not receiving, or receiving with an unlit material, draws as before.
    traverse(scene, node -> (node isa _OF.LineSegments && (node.receive_shadow = false); nothing))
    @test render!(rt, scene, camera; shadows=true) === rt
    save_webgl_html(path, [WebGLExportCase("c", "C", "", scene; camera=camera)]; chrome=false)
    @test isfile(path)
    rm(path; force=true)
    # A sprite with a lit material is checked the same way.
    sprite_scene = Scene()
    light = DirectionalLight(cast_shadow=true)
    light.position = Vec3(0.0, 4.0, 2.0)
    add!(sprite_scene, light)
    sprite = _OF.Sprite(MeshStandardMaterial())
    sprite.receive_shadow = true
    add!(sprite_scene, sprite)
    @test_throws ArgumentError render!(rt, sprite_scene, camera; shadows=true)
    sprite.material = _OF.SpriteMaterial()
    @test render!(rt, sprite_scene, camera; shadows=true) === rt
end

@testset "A sprite receiving shadows with a ShadowMaterial raises in the export" begin
    # shadow.glsl.js (ShadowMaterial) writes `opacity * (1.0 - getShadowMask())`
    # and getShadowMask() reads `receiveShadow`, so three.js draws a receiving
    # object's shadows with it whatever the object type. three.js r186 in
    # headless Chromium (64x64, antialias off, orthographic view of a Line and
    # of Points with a ShadowMaterial under a box casting a directional-light
    # shadow): with receiveShadow the shadowed pixels read 255 (the line row
    # 0 0 0 ... 255 x17 ... 0), without it every pixel reads 0. The viewer draws
    # a sprite unlit, so it cannot draw those shadows and must not drop the flag.
    camera = _of_flag_camera()
    scene = Scene()
    light = DirectionalLight(cast_shadow=true)
    light.position = Vec3(0.0, 4.0, 2.0)
    add!(scene, light)
    sprite = _OF.Sprite(ShadowMaterial())
    add!(scene, sprite)
    path = tempname() * ".html"
    case() = [WebGLExportCase("c", "C", "", scene; camera=camera)]
    sprite.receive_shadow = true
    @test_throws ArgumentError save_webgl_html(path, case(); chrome=false)
    sprite.receive_shadow = false
    save_webgl_html(path, case(); chrome=false)
    @test isfile(path)
    rm(path; force=true)
end

function _of_instanced_frame_allocations(rt, scene, camera, cache; kw...)
    render!(rt, scene, camera; cache=cache, kw...)
    render!(rt, scene, camera; cache=cache, kw...)
    return minimum(_ -> (@allocated render!(rt, scene, camera; cache=cache, kw...)), 1:3)
end

@testset "an instanced mesh adds no per-frame allocation for either frustum_culled" begin
    # Passing `frustum_culled ? frustum : nothing` to the opaque instanced
    # draw allocated 784 bytes per InstancedMesh per cached frame on Julia
    # 1.10 (64 -> 848 bytes flat, 352 -> 1136 smooth with shadows), where
    # release-2.1 adds nothing over a scene without the instanced mesh.
    if Base.JLOptions().opt_level > 0
        camera = _of_camera()
        rt = RenderTarget(32, 32)
        lit_scene() = begin
            scene = Scene()
            add!(scene, AmbientLight(intensity=0.4))
            sun = DirectionalLight(cast_shadow=true)
            sun.position = Vec3(1.0, 4.0, 2.0)
            add!(scene, sun)
            scene
        end
        empty_scene = lit_scene()
        for kw in ((;), (shading=:smooth, shadows=true))
            reference = _of_instanced_frame_allocations(rt, empty_scene, camera, RenderCache(); kw...)
            for culled in (true, false)
                scene = lit_scene()
                im = _OF.InstancedMesh(BoxGeometry(width=0.3, height=0.3, depth=0.3),
                                       MeshLambertMaterial(), 4)
                for i in 1:4
                    _OF.set_instance_matrix!(im, i, mat4_translation(0.5 * i - 1.0, 0.0, 0.0))
                end
                im.frustum_culled = culled
                add!(scene, im)
                @test _of_instanced_frame_allocations(rt, scene, camera, RenderCache(); kw...) <=
                      reference
            end
        end
    end
end
