using Test, Diff3D

@testset "Coincident triangles stay distinct without redundant octree splits" begin
    a, b, c = Vec3(0.,0.,0.), Vec3(1.,0.,0.), Vec3(0.,1.,0.)
    tree = Octree()
    for i in 1:3, t in (Triangle(a,b,c), Triangle(b,c,a), Triangle(a,c,b))
        octree_add_triangle!(tree, t)
    end
    # Limit the recursion even on an implementation without the guard.
    octree_calc_box!(tree)
    octree_split!(tree, 10)
    @test !isempty(tree.sub_trees) && all(sub -> isempty(sub.sub_trees), tree.sub_trees)
    ray = Ray(Vec3(.1,.2,1.), Vec3(0.,0.,-1.))
    @test length(octree_ray_triangles(tree, ray)) == 9
    @test octree_ray_intersect(tree, ray).distance ≈ 1
    miss = Ray(Vec3(.8,.8,1.), Vec3(0.,0.,-1.))
    @test octree_ray_intersect(tree, miss) === nothing

    # The same explosion occurs inside the common area of distinct faces.
    overlap = Octree()
    for y in range(0.85, 1.0; length=9)
        octree_add_triangle!(overlap, Triangle(a, b, Vec3(0., y, 0.)))
    end
    octree_calc_box!(overlap)
    octree_split!(overlap, 10)
    cells(t) = 1 + sum(cells, t.sub_trees; init=0)
    @test cells(overlap) < 256
    @test length(octree_ray_triangles(overlap, ray)) == 9
    @test octree_ray_intersect(overlap, ray).distance ≈ 1
    @test octree_ray_intersect(overlap, miss) === nothing
end

# A user-defined node without a `layers` field: its mask lives in the store.
mutable struct DeepdebugLayerProbe <: Diff3D.AbstractObject3D
    id::Int
end

@testset "ray parallel to a line segment reports the three.js hit" begin
    # three.js Ray.distanceSqToSegment (Ray.js:274-277): for a ray parallel to
    # the segment every overlapping point is equally close, and the segment end
    # farthest along the ray is reported. r186 under node gives distance 3 and
    # point (0.05, 0, -3) for all three layouts.
    for points in (((0.05, 0.0, -1.0), (0.05, 0.0, -3.0)),      # along the ray
                   ((0.05, 0.0, -3.0), (0.05, 0.0, -1.0)),      # against it
                   ((0.05, 0.0, 1.0), (0.05, 0.0, -3.0)))       # origin beside the segment
        positions = Float64[]
        foreach(p -> append!(positions, p), points)
        line = LineObject(BufferGeometry(positions, Float64[], Float64[], Int[], 2, 0),
                          LineBasicMaterial())
        raycaster = Raycaster(Vec3(0.0, 0.0, 0.0), Vec3(0.0, 0.0, -1.0); line_threshold=0.1)
        hits = raycast(raycaster, line)
        @test length(hits) == 1
        @test hits[1].distance ≈ 3.0 atol=1e-12
        @test hits[1].point.x ≈ 0.05 atol=1e-12
        @test hits[1].point.z ≈ -3.0 atol=1e-12
    end
    # A segment wholly behind the origin is still a miss, and the generic
    # (non-Float64) method makes the same choice.
    behind = LineObject(BufferGeometry([0.05, 0.0, 1.0, 0.05, 0.0, 3.0], Float64[], Float64[],
                                       Int[], 2, 0), LineBasicMaterial())
    raycaster = Raycaster(Vec3(0.0, 0.0, 0.0), Vec3(0.0, 0.0, -1.0); line_threshold=0.1)
    @test isempty(raycast(raycaster, behind))
    t, distance, point = Diff3D._ray_segment_distance(
        Vec3(big(0.0), big(0.0), big(0.0)), Vec3(big(0.0), big(0.0), big(-1.0)),
        Vec3(big(0.05), big(0.0), big(-1.0)), Vec3(big(0.05), big(0.0), big(-3.0)))
    @test t == 3 && point.z == -3 && distance ≈ 0.05
    # Non-parallel segments are unaffected: closest approach of a crossing line.
    crossing = LineObject(BufferGeometry([-1.0, 0.02, -2.0, 1.0, 0.02, -2.0], Float64[],
                                         Float64[], Int[], 2, 0), LineBasicMaterial())
    hits = raycast(raycaster, crossing)
    @test length(hits) == 1
    @test hits[1].distance ≈ 2.0 atol=1e-12
end

function deepdebug_raycast_allocations(raycaster, object)
    raycast(raycaster, object)
    raycast(raycaster, object)
    return @allocated raycast(raycaster, object)
end

@testset "Short and nearly parallel lines remain pickable" begin
    for width in (2.0^-30, 2.0^-500), depth in (0.0, 1.0), order in (-1, 1)
        a = Vec3(order * width, 0.0, -2.0 + depth)
        b = Vec3(-order * width, 0.0, -2.0 - depth)
        geometry = BufferGeometry([a.x, a.y, a.z, b.x, b.y, b.z],
                                  Float64[], Float64[], Int[], 2, 0)
        line = LineSegments(geometry, LineBasicMaterial())
        raycaster = Raycaster(Vec3(), Vec3(0.0, 0.0, -1.0); line_threshold=width / 4)
        hit = only(raycast(raycaster, line))
        @test hit.point == Vec3(0.0, 0.0, -2.0)
        @test hit.distance == 2.0
    end
end

@testset "sprite and LOD raycasts do not box matrices" begin
    camera = PerspectiveCamera(fov=pi / 3, aspect=1.0, near=0.1, far=50.0)
    camera.position = Vec3(0.0, 0.0, 5.0)
    raycaster = Raycaster(Vec3(0.0, 0.0, 5.0), Vec3(0.0, 0.0, -1.0); camera)
    sprite = Sprite(SpriteMaterial(color=Color3(1.0, 0.8, 0.3)))
    mesh = Mesh(BoxGeometry(), MeshBasicMaterial())
    lod = LOD()
    far_level = Mesh(BoxGeometry(), MeshBasicMaterial())
    far_level.position = Vec3(40.0, 0.0, 0.0)       # the ray misses it
    add_lod_level!(lod, 0.0, far_level)
    nested = LOD()
    add_lod_level!(nested, 0.0, lod)
    hits = raycast(raycaster, sprite)
    @test length(hits) == 1
    @test hits[1].distance ≈ 5.0 atol=1e-12
    @test hits[1].uv.x ≈ 0.5 atol=1e-12
    @test isempty(raycast(raycaster, lod))
    @test isempty(raycast(raycaster, nested))
    # The matrix stack is balanced after hits, misses and errors.
    @test isempty(raycaster.worlds) || all(isfinite, raycaster.worlds[end].e)
    depth = length(raycaster.worlds)
    raycast(raycaster, sprite); raycast(raycaster, nested)
    @test length(raycaster.worlds) == depth
    no_camera = Raycaster(Vec3(0.0, 0.0, 5.0), Vec3(0.0, 0.0, -1.0))
    @test_throws ArgumentError raycast(no_camera, sprite)
    @test isempty(no_camera.worlds)
    # A sprite under a moved parent is still hit where it is drawn.
    group = Group(); group.position = Vec3(0.0, 0.25, 0.0)
    child = Sprite(SpriteMaterial()); add!(group, child)
    moved = raycast(raycaster, group)
    @test length(moved) == 1 && moved[1].object === child
    if Base.JLOptions().opt_level > 0
        # One result vector with one Intersection, as for a mesh hit; a miss
        # allocates only the empty result. Boxed matrices used to add 700 B.
        mesh_hit = deepdebug_raycast_allocations(raycaster, mesh)
        @test deepdebug_raycast_allocations(raycaster, sprite) <= mesh_hit
        @test deepdebug_raycast_allocations(raycaster, lod) <= 64
        @test deepdebug_raycast_allocations(raycaster, nested) <= 64
    end
end

@testset "layer masks are read without the global lock until layers are used" begin
    # Objects that never had layers assigned share the default mask.
    mesh = Mesh(BoxGeometry(), MeshBasicMaterial())
    @test Diff3D._object_layer_mask(mesh) == Diff3D._DEFAULT_OBJECT_LAYER_MASK
    layered = Mesh(BoxGeometry(), MeshBasicMaterial())
    layers_set!(object_layers(layered), 3)
    # Built-in nodes keep the mask in their `layers` field; a node type without
    # one uses the store, which arms the flag.
    @test object_layers(layered) === layered.layers
    probe = DeepdebugLayerProbe(1)
    layers_set!(object_layers(probe), 4)
    @test Diff3D._OBJECT_LAYER_STORE_USED[]
    @test Diff3D._object_layer_mask(probe) == UInt32(1) << 4
    @test Diff3D._object_layer_mask(layered) == UInt32(1) << 3
    @test Diff3D._object_layer_mask(mesh) == Diff3D._DEFAULT_OBJECT_LAYER_MASK
    # Off the face diagonal, so exactly one triangle is hit.
    raycaster = Raycaster(Vec3(0.1, 0.2, 5.0), Vec3(0.0, 0.0, -1.0))
    @test length(raycast(raycaster, mesh)) == 1
    @test isempty(raycast(raycaster, layered))            # channel 3 is not watched
    layers_set!(raycaster.layers, 3)
    @test length(raycast(raycaster, layered)) == 1
    # Lookups from many tasks agree with the serial answer.
    objects = [Mesh(BoxGeometry(), MeshBasicMaterial()) for _ in 1:64]
    foreach(i -> layers_set!(object_layers(objects[i]), i % 5), 1:2:64)
    expected = [Diff3D._object_layer_mask(o) for o in objects]
    results = fetch.([Threads.@spawn [Diff3D._object_layer_mask(o) for o in objects] for _ in 1:8])
    @test all(==(expected), results)
end

@testset "cached render! does not regrow its transparent list or box render-order keys" begin
    # A sprite is drawn in the transparent pass. The cached item list used to be
    # shrunk by a size hint every frame and regrown by the push, and the
    # render-order key of each line, point or sprite object was boxed by a
    # dynamically dispatched call.
    camera = PerspectiveCamera(fov=π / 4, aspect=1.0, near=0.1, far=100.0)
    texture = Texture(ones(Float64, 2, 2, 3); filter=:nearest, colorspace=:linear)
    scene = Scene(background=Color3(0.0, 0.0, 0.0))
    add!(scene, Sprite(SpriteMaterial(color=Color3(1.0, 1.0, 1.0), map=texture)))
    direct = RenderTarget(32, 32)
    render!(direct, scene, camera)
    target = RenderTarget(32, 32)
    cache = RenderCache()
    probe = () -> render!(target, scene, camera; cache=cache)
    probe(); probe()
    @test target.color == direct.color
    if Base.JLOptions().opt_level > 0 && Base.JLOptions().code_coverage == 0
        @test (@allocated probe()) <= 384
    end
end
