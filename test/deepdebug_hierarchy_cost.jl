using Test, Diff3D

# Per-frame hierarchy costs (Diff3D 2.1): render-order keys and shadow-map
# world matrices (also those of the WebGL export's shadow maps) must cost O(1)
# per node on a deep hierarchy, as one top-down traversal (three.js
# WebGLRenderer.projectObject passes groupOrder down the traversal,
# src/renderers/WebGLRenderer.js:1860-1975; Object3D.updateMatrixWorld forms
# each world matrix once from its parent's, src/core/Object3D.js:1201-1240).
# Processor times compare inputs 16x apart and accept up to 4x the linear
# ratio (< 64); the O(n * depth) cost these replace measured 135x-476x (wall
# time) on release-2.1.

const _HIER_TRIANGLE = BufferGeometry([0.0, 0, 0, 0.01, 0, 0, 0, 0.01, 0],
                                      [0.0, 0, 1, 0, 0, 1, 0, 0, 1], Float64[],
                                      [1, 2, 3], 3, 1)

function _hier_camera()
    camera = PerspectiveCamera(fov=0.9, aspect=1.0, near=0.1, far=1e4)
    camera.position = Vec3(0.0, 0.0, 30.0)
    return camera
end

# `n` one-triangle meshes, each the child of the previous one (depth n), or all
# children of the scene.
function _hier_scene(n; chain=true, Material=MeshBasicMaterial, shadows=false,
                     orders=false)
    scene = Scene()
    current = scene
    for index in 1:n
        mesh = Mesh(_HIER_TRIANGLE, Material())
        mesh.position = chain ? Vec3(0.001, 0.0, 0.0) : Vec3(0.001index, 0.0, 0.0)
        mesh.cast_shadow = shadows
        orders && (mesh.render_order = Float64(index % 3))
        add!(current, mesh)
        chain && (current = mesh)
    end
    light = DirectionalLight()
    light.cast_shadow = shadows
    add!(scene, light)
    return scene, light
end

# Processor time of this process in clock ticks (C `clock()`). Unlike wall
# time it does not count time spent preempted, which on a loaded machine
# inflates a long call far more than a short one (Windows' clock() is wall
# time, so there it is no better than @elapsed). Ratios of tick counts need
# no CLOCKS_PER_SEC (10^6 on POSIX, 10^3 on Windows).
_hier_clock() = ccall(:clock, Clong, ())

# Ticks per call of `f`, repeating it for at least 50 ticks and 50 ms; capped
# at 5 s so a clock that does not advance fails the comparison (0 ticks)
# instead of hanging.
function _hier_ticks_per_call(f)
    calls = 0
    start_ticks = _hier_clock()
    start_ns = time_ns()
    while true
        f()
        calls += 1
        ticks = _hier_clock() - start_ticks
        wall = time_ns() - start_ns
        done = (ticks >= 50 && wall >= 50_000_000) || wall >= 5_000_000_000
        done && return ticks / calls
    end
end

# Minimum over interleaved rounds of the processor time per call of `small`
# and `large`.
function _hier_cpu_times(small, large; rounds=3)
    small(); large()
    best_small = Inf
    best_large = Inf
    for _ in 1:rounds
        best_small = min(best_small, _hier_ticks_per_call(small))
        best_large = min(best_large, _hier_ticks_per_call(large))
    end
    return best_small, best_large
end

@testset "Drawable collection records whether a Group order can apply" begin
    # projectObject (WebGLRenderer.js:1868-1871) hands a drawable its nearest
    # Group's renderOrder; with every such order 0 the key's group part is 0.
    target = RenderCache()
    collect!(root) = Diff3D._collect_render_drawables_worlds_into!(
        target.meshes, target.mesh_worlds, target.instanced, target.instanced_worlds,
        root, target.primitive_flags, target.primitives, target.primitive_worlds)
    scene, _ = _hier_scene(4; orders=true)
    @test collect!(scene) === false
    group = Group()
    add!(scene, group)
    @test collect!(scene) === false
    group.render_order = -0.0
    @test collect!(scene) === false
    # A Group with an order counts only when the traversal reaches it.
    group.render_order = 2.0
    @test collect!(scene) === false        # no children: nothing inherits it
    add!(group, Mesh(_HIER_TRIANGLE, MeshBasicMaterial()))
    @test collect!(scene) === true
    group.visible = false
    @test collect!(scene) === false
    group.visible = true
    group.render_order = NaN               # left to the walk, which rejects it
    @test collect!(scene) === true
    @test_throws ArgumentError render!(RenderTarget(4, 4), scene, _hier_camera())
    group.render_order = 0.0
    # The nearest Group above the rendered root counts too.
    outer = Group()
    outer.render_order = 3.0
    add!(outer, scene)
    @test collect!(scene) === true
    middle = Group()
    add!(outer, middle)
    add!(middle, scene)
    @test collect!(scene) === false        # the nearest Group above has order 0
    # Keys found with and without the walk agree whenever the flag allows it.
    meshes = copy(target.meshes)
    count, keys = Diff3D._render_order_buckets(Float64[], meshes, InstancedMesh[], (), false)
    walked_count, walked_keys = Diff3D._render_order_buckets(nothing, meshes, InstancedMesh[])
    @test count == walked_count == 3
    @test keys[1:6] == walked_keys[1:6] == [0.0, 0.0, 0.0, 1.0, 0.0, 2.0]
    @test all(Diff3D._in_render_order_bucket(mesh, keys, findfirst(
                  bucket -> keys[2bucket] == mesh.render_order, 1:count), count)
              for mesh in meshes)
end

@testset "render! render-order keys cost O(1) per drawable on a deep chain" begin
    camera = _hier_camera()
    target = RenderTarget(32, 32)
    for orders in (false, true)
        small_scene, _ = _hier_scene(125; orders)
        large_scene, _ = _hier_scene(2000; orders)
        small_cache = RenderCache()
        large_cache = RenderCache()
        small_time, large_time = _hier_cpu_times(
            () -> render!(target, small_scene, camera; cache=small_cache),
            () -> render!(target, large_scene, camera; cache=large_cache))
        # 16x the drawables: linear cost is 16x; the ancestor walk per drawable
        # made it quadratic on release-2.1.
        @test large_time / small_time < 64
        small_time, large_time = _hier_cpu_times(
            () -> render_pooled!(target, small_scene, camera, small_cache),
            () -> render_pooled!(target, large_scene, camera, large_cache))
        @test large_time / small_time < 64
        small_tiles = [RenderCache()]
        large_tiles = [RenderCache()]
        small_time, large_time = _hier_cpu_times(
            () -> render_tiled!(target, small_scene, camera; tiles=1, cache=small_tiles),
            () -> render_tiled!(target, large_scene, camera; tiles=1, cache=large_tiles))
        @test large_time / small_time < 64
    end
end

@testset "compute_shadow_map forms each world matrix once on a deep chain" begin
    # The shadow maps of compute_shadow_map and the WebGL export walked every
    # caster to the root, twice (bounds and raster): O(n * depth).
    small_scene, small_light = _hier_scene(125; Material=MeshStandardMaterial, shadows=true)
    large_scene, large_light = _hier_scene(2000; Material=MeshStandardMaterial, shadows=true)
    small_time, large_time = _hier_cpu_times(
        () -> compute_shadow_map(small_scene, small_light; resolution=16),
        () -> compute_shadow_map(large_scene, large_light; resolution=16))
    @test large_time / small_time < 64
    # The memoised matrices are the products compute_world_matrix forms.
    meshes = collect_meshes(large_scene)
    memo = Diff3D._WorldMatrixMemo()
    @test all(Diff3D._drawable_world(memo, meshes, index).e ===
              compute_world_matrix(meshes[index]).e for index in (2000, 1, 977))
    flat_scene, flat_light = _hier_scene(2000; chain=false, Material=MeshStandardMaterial,
                                         shadows=true)
    @test compute_shadow_map(large_scene, large_light; resolution=32).depth ==
          Diff3D._compute_shadow_map_from_drawables(
              collect_meshes(large_scene), nothing, InstancedMesh[], nothing, large_light,
              Matrix{Float64}(undef, 32, 32); resolution=32).depth
    @test compute_shadow_map(flat_scene, flat_light; resolution=32).depth ==
          Diff3D._compute_shadow_map_from_drawables(
              collect_meshes(flat_scene), nothing, InstancedMesh[], nothing, flat_light,
              Matrix{Float64}(undef, 32, 32); resolution=32).depth
end
