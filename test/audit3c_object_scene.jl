using Test, Diff3D

# Object3D and Scene state against three.js r186 (src/core/Object3D.js,
# src/scenes/Scene.js). Oracle numbers were printed by three.js r186 under
# Node (`import * as THREE from ".../build/three.module.js"`).

const _OS = Diff3D

_os_quat(o) = (r = o.rotation; _OS.quat_from_euler(r.x, r.y, r.z; order=r.order))
_os_t(v::Vec3) = (v.x, v.y, v.z)
_os_t(q::_OS.Quaternion) = (q.x, q.y, q.z, q.w)
_os_t(v::Tuple) = v
_os_close(a, b; atol=1e-12) = all(abs.(collect(_os_t(a)) .- collect(_os_t(b))) .<= atol)

# A user-defined node type with no Object3D state field.
mutable struct _OSPlainNode <: AbstractObject3D
    position::Vec3{Float64}
    rotation::Euler{Float64}
    scale::Vec3{Float64}
    parent::Union{Nothing,AbstractObject3D}
    children::Vector{AbstractObject3D}
    visible::Bool
end
_OSPlainNode() = _OSPlainNode(Vec3(), Euler(), Vec3(1.0, 1.0, 1.0), nothing,
                              AbstractObject3D[], true)

# Every built-in node type, built through its public constructor.
function _os_all_nodes()
    geo = BoxGeometry()
    mat = MeshBasicMaterial()
    bone = Bone()
    return AbstractObject3D[
        Object3D(), Scene(), Group(), Mesh(geo, mat),
        _OS.LineObject(geo, LineBasicMaterial()), _OS.PointsObject(geo, PointsMaterial()),
        _OS.InstancedMesh(geo, mat, 2), _OS.LineSegments(geo, LineBasicMaterial()),
        _OS.LineLoop(geo, LineBasicMaterial()), _OS.Sprite(_OS.SpriteMaterial()),
        _OS.LOD(), bone,
        _OS.SkinnedMesh(geo, mat, _OS.Skeleton([bone]),
                        [ntuple(_ -> 1, 4) for _ in 1:geo.n_vertices],
                        [(1.0, 0.0, 0.0, 0.0) for _ in 1:geo.n_vertices]),
        AmbientLight(), DirectionalLight(), PointLight(), SpotLight(),
        _OS.HemisphereLight(), _OS.RectAreaLight(), _OS.LightProbe(),
        PerspectiveCamera(), OrthographicCamera(),
    ]
end

@testset "Scene node listeners observe hierarchy changes" begin
    for node in _os_all_nodes()
        seen = Any[]
        listener = event -> push!(seen, event)
        @test !has_event_listener(node, :ready, listener)
        @test _OS._object3d_listeners(node) === nothing
        @test add_event_listener!(node, :ready, listener) === node
        @test has_event_listener(node, :ready, listener)
        dispatch_event!(node, (type=:ready, value=7))
        @test only(seen) == (type=:ready, value=7, target=node)
        @test remove_event_listener!(node, :ready, listener) === node
        @test !has_event_listener(node, :ready, listener)
    end

    parent, other, child = Group(), LOD(), Object3D()
    seen = Symbol[]
    add_event_listener!(child, :added, event -> begin
        @test event.target === child
        @test child in event.target.parent.children
        push!(seen, :added)
    end)
    add_event_listener!(child, :removed, event -> begin
        @test event.target === child
        @test child.parent === nothing
        push!(seen, :removed)
    end)
    for node in (parent, other)
        add_event_listener!(node, :childadded, event -> begin
            @test event.target === node
            @test event.child === child
            @test child.parent === node
            push!(seen, :childadded)
        end)
        add_event_listener!(node, :childremoved, event -> begin
            @test event.target === node
            @test event.child === child
            @test child ∉ node.children
            node isa LOD && @test isempty(node.levels)
            push!(seen, :childremoved)
        end)
    end
    add!(parent, child)
    add!(parent, child)
    @test seen == [:added, :childadded]
    @test_throws ArgumentError add!(child, parent)
    add_lod_level!(other, 0, child)
    @test seen == [:added, :childadded, :removed, :childremoved, :added, :childadded]
    @test lod_select(other, 0) === child
    old_world = compute_world_matrix(child)
    parent.position = Vec3(3.0, 4.0, 5.0)
    attach!(parent, child)
    @test compute_world_matrix(child) == old_world
    clear_children!(parent)
    @test seen[7:end] == [:removed, :childremoved, :added, :childadded, :removed, :childremoved]

    listener = identity
    add_event_listener!(child, :ready, listener)
    @test !has_event_listener(clone(child), :ready, listener)
    copy!(child, Object3D())
    @test has_event_listener(child, :ready, listener)
end

@testset "Hierarchy stays consistent when a listener edits the tree or throws" begin
    p, q, r = Group(), Group(), Group()
    child = Object3D()
    add!(p, child)
    add_event_listener!(p, :childremoved, event -> add!(r, event.child))
    @test_throws ArgumentError add!(q, child)
    @test child.parent === r
    @test only(r.children) === child
    @test isempty(p.children) && isempty(q.children)

    lod = LOD()
    add_lod_level!(lod, 0, child)
    later = Object3D()
    add_lod_level!(lod, 1, later)
    failure = ErrorException("listener failed")
    add_event_listener!(child, :removed, _ -> throw(failure))
    @test_throws failure clear_children!(lod)
    @test child.parent === nothing
    @test only(lod.children) === later
    @test lod_select(lod, 2) === later

    newcomer = Object3D()
    add_event_listener!(later, :removed, _ -> add_lod_level!(lod, 2, newcomer))
    clear_children!(lod)
    @test only(lod.children) === newcomer
    @test lod_select(lod, 2) === newcomer
end

@testset "attach! commits the local pose only if linking succeeds" begin
    for redirect in (false, true)
        parent, destination, other = Group(), Group(), Group()
        child = Object3D()
        child.position = Vec3(2.0, 0.0, 0.0)
        destination.position = Vec3(9.0, 0.0, 0.0)
        destination.rotation = Euler(0.0, 0.5, 0.0)
        destination.scale = Vec3(2.0, 2.0, 2.0)
        add!(parent, child)
        pose = (child.position, child.rotation, child.scale)
        if redirect
            add_event_listener!(parent, :childremoved, event -> add!(other, event.child))
            @test_throws ArgumentError attach!(destination, child)
            @test child.parent === other
        else
            add_event_listener!(child, :removed, _ -> error("removal failed"))
            @test_throws "removal failed" attach!(destination, child)
            @test child.parent === nothing
        end
        @test isempty(destination.children)
        @test (child.position, child.rotation, child.scale) == pose
    end
end

const _OS_MINI_FBX = """
; FBX 7.4.0 project file
FBXHeaderExtension:  {
\tFBXVersion: 7400
}
Objects:  {
\tModel: 10, "Model::Alpha", "Null" {
\t}
\tModel: 11, "Model::Beta", "Null" {
\t}
\tAnimationStack: 20, "AnimStack::Take1", "" {
\t}
\tAnimationLayer: 21, "AnimLayer::Base", "" {
\t}
\tAnimationCurveNode: 22, "AnimCurveNode::T", "" {
\t\tProperties70:  {
\t\t\tP: "d|X", "Number", "", "A",0
\t\t}
\t}
\tAnimationCurve: 23, "AnimCurve::", "" {
\t\tKeyTime: *2 {
\t\t\ta: 0,46186158000
\t\t}
\t\tKeyValueFloat: *2 {
\t\t\ta: 0,5
\t\t}
\t}
}
Connections:  {
\tC: "OO",10,0
\tC: "OO",11,0
\tC: "OO",21,20
\tC: "OO",22,21
\tC: "OP",22,10, "Lcl Translation"
\tC: "OP",23,22, "d|X"
}
"""

const _OS_MINI_DAE = """<?xml version="1.0" encoding="utf-8"?>
<COLLADA xmlns="http://www.collada.org/2005/11/COLLADASchema" version="1.4.1">
 <asset><unit meter="1"/><up_axis>Y_UP</up_axis></asset>
 <library_animations>
  <animation id="a1">
   <source id="a1-in"><float_array id="a1-in-a" count="2">0 1</float_array>
    <technique_common><accessor source="#a1-in-a" count="2" stride="1"><param name="TIME" type="float"/></accessor></technique_common></source>
   <source id="a1-out"><float_array id="a1-out-a" count="6">0 0 0 1 2 3</float_array>
    <technique_common><accessor source="#a1-out-a" count="2" stride="3"><param name="X" type="float"/><param name="Y" type="float"/><param name="Z" type="float"/></accessor></technique_common></source>
   <source id="a1-int"><Name_array id="a1-int-a" count="2">LINEAR LINEAR</Name_array>
    <technique_common><accessor source="#a1-int-a" count="2" stride="1"><param name="INTERPOLATION" type="name"/></accessor></technique_common></source>
   <sampler id="a1-s"><input semantic="INPUT" source="#a1-in"/><input semantic="OUTPUT" source="#a1-out"/><input semantic="INTERPOLATION" source="#a1-int"/></sampler>
   <channel source="#a1-s" target="n1/location"/>
  </animation>
 </library_animations>
 <library_visual_scenes>
  <visual_scene id="vs" name="S"><node id="n1" name="N1"><translate sid="location">0 0 0</translate></node></visual_scene>
 </library_visual_scenes>
 <scene><instance_visual_scene url="#vs"/></scene>
</COLLADA>
"""

@testset "Object3D uuid, user_data, animations, up" begin
    for node in _os_all_nodes()
        kind = nameof(typeof(node))
        # Object3D.js:93-101 (uuid generated once), :138 (up = DEFAULT_UP),
        # :334 (animations = []), :378 (userData = {}).
        id = _OS.object_uuid(node)
        @test occursin(r"^[0-9a-f]{8}-[0-9a-f]{4}-4[0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$", id)
        @test _OS.object_uuid(node) === id
        @test node.up == Vec3(0.0, 1.0, 0.0)
        @test isempty(_OS.object_user_data(node)) && isempty(_OS.object_animations(node))
        _OS.object_user_data(node)["tag"] = Any[1, Dict("a" => 2)]
        push!(_OS.object_animations(node), AnimationClip("c", 1.0, AbstractKeyframeTrack[]))
        # Object3D.copy (Object3D.js:1605-1652): uuid kept, userData deep
        # copied (JSON round trip), animations sliced; clone gets a new uuid.
        copied = clone(node)
        @test _OS.object_uuid(copied) != id
        @test _OS.object_user_data(copied) == _OS.object_user_data(node)
        @test _OS.object_user_data(copied)["tag"] !== _OS.object_user_data(node)["tag"]
        @test _OS.object_user_data(copied)["tag"][2] !== _OS.object_user_data(node)["tag"][2]
        @test _OS.object_animations(copied) == _OS.object_animations(node)
        @test _OS.object_animations(copied) !== _OS.object_animations(node)
        node isa AbstractCamera || (node.up = Vec3(0.0, 0.0, 1.0))
        target = clone(node; recursive=false)
        target_id = _OS.object_uuid(target)
        copy!(target, node)
        @test _OS.object_uuid(target) == target_id
        @test target.up == node.up
        # Assigning a uuid, user data and clips as properties.
        node.uuid = "fixed"
        @test _OS.object_uuid(node) == "fixed" && node.uuid == "fixed"
        node.user_data = Dict{String,Any}("k" => 1)
        @test _OS.object_user_data(node) == Dict{String,Any}("k" => 1)
        node.animations = [AnimationClip("d", 1.0, AbstractKeyframeTrack[])]
        @test node.animations[1].name == "d"
    end
    # The state is created only when a property is assigned or read, so a
    # node keeps its release 2.1 size; reading the default `up` creates none.
    fresh = Mesh(BoxGeometry(), MeshBasicMaterial())
    @test fresh.up == Vec3(0.0, 1.0, 0.0)
    @test getfield(fresh, :_object3d) === nothing
    # A user-defined node type without the state field cannot hold them.
    plain = _OSPlainNode()
    @test_throws ArgumentError _OS.object_uuid(plain)
    @test plain.up == Vec3(0.0, 1.0, 0.0)
    @test_throws ArgumentError (plain.up = Vec3(0.0, 0.0, 1.0))
    # Concurrent first reads agree on one uuid.
    for _ in 1:20
        node = Group()
        ids = fetch.([Threads.@spawn _OS.object_uuid(node) for _ in 1:8])
        @test all(==(ids[1]), ids)
    end
    # Field layouts of release 2.1 positional constructors still build nodes
    # with the three.js defaults.
    old = Mesh(Vec3(), Euler(), Vec3(1.0, 1.0, 1.0), nothing, AbstractObject3D[], true,
               "m", 1, BoxGeometry(), MeshBasicMaterial(), nothing, false, false,
               Float64[], String[], 0.0, nothing, _OS.Layers())
    @test old.up == Vec3(0.0, 1.0, 0.0) && getfield(old, :_object3d) === nothing
    inst = _OS.InstancedMesh(Vec3(), Euler(), Vec3(1.0, 1.0, 1.0), nothing, AbstractObject3D[],
                             true, "i", 2, BoxGeometry(), MeshBasicMaterial(), false, false,
                             [Mat4{Float64}()], [Color3(1.0, 1.0, 1.0)], :triangles, 0.0,
                             _OS.Layers())
    @test inst.up == Vec3(0.0, 1.0, 0.0) && isempty(inst.animations)
end

@testset "look_at! uses the object's up" begin
    # three.js: o.position.set(1,2,3); o.up.set(0,0,1); o.lookAt(4,-1,2)
    # (Object3D.js:700-735 passes this.up to Matrix4.lookAt).
    o = Object3D()
    o.position = Vec3(1.0, 2.0, 3.0)
    o.up = Vec3(0.0, 0.0, 1.0)
    _OS.look_at!(o, Vec3(4.0, -1.0, 2.0))
    @test _os_close(_os_quat(o), (0.7243521133033076, 0.3000364692638428,
                                         0.23753889474865653, 0.5734696212933217))
    # An explicit keyword still wins.
    p = Object3D()
    p.up = Vec3(0.0, 0.0, 1.0)
    _OS.look_at!(p, Vec3(0.0, 0.0, 5.0); up=Vec3(0.0, 1.0, 0.0))
    q = Object3D()
    _OS.look_at!(q, Vec3(0.0, 0.0, 5.0))
    @test p.rotation == q.rotation
end

@testset "get_objects_by_property" begin
    # Object3D.getObjectsByProperty (Object3D.js:974-988): pre-order, root first.
    r = Group(); r.name = "a"
    c1 = Object3D(name="b"); c2 = Object3D(name="a"); c3 = Object3D(name="a")
    add!(r, c1); add!(c1, c2); add!(r, c3)
    found = _OS.get_objects_by_property(r, :name, "a")
    @test length(found) == 3 && found[1] === r && found[2] === c2 && found[3] === c3
    @test isempty(_OS.get_objects_by_property(r, :name, "zz"))
    result = AbstractObject3D[c1]
    @test _OS.get_objects_by_property(r, :name, "b", result) === result
    @test length(result) == 2 && result[2] === c1
    # uuid lookups match only uuids that exist; a search does not create them.
    id = _OS.object_uuid(c2)
    @test only(_OS.get_objects_by_property(r, :uuid, id)) === c2
    @test _OS.get_object_by_property(r, :uuid, id) === c2
    @test getfield(r, :_object3d) === nothing && getfield(c3, :_object3d) === nothing
    # A track names its node by uuid (PropertyBinding.findNode).
    track = _OS.track_from_json(Dict{String,Any}("name" => "$id.position", "type" => "vector",
                                                 "times" => [0.0], "values" => [1.0, 2.0, 3.0]), r)
    @test track.target === c2
end

@testset "apply_matrix4! and apply_quaternion!" begin
    # three.js: m.position.set(0.5,-1,2); m.rotation.set(0.3,-0.7,1.1,'YXZ');
    # m.scale.set(2,1,0.5); m.applyMatrix4(new Matrix4().compose((1,2,-3),
    # quat(Euler(0.2,0.4,-0.6)), (1.5,1.5,1.5))) (Object3D.js:449-457).
    m = Object3D()
    m.position = Vec3(0.5, -1.0, 2.0)
    m.rotation = Euler(0.3, -0.7, 1.1, :YXZ)
    m.scale = Vec3(2.0, 1.0, 0.5)
    M = _OS.mat4_compose(Vec3(1.0, 2.0, -3.0), _OS.quat_from_euler(0.2, 0.4, -0.6),
                         Vec3(1.5, 1.5, 1.5))
    @test _OS.apply_matrix4!(m, M) === m
    @test _os_close(m.position, (1.9582881216147512, -0.19496229366716067, -0.5349798367251704))
    @test m.rotation.order === :YXZ
    @test _os_close((m.rotation.x, m.rotation.y, m.rotation.z),
                    (0.08447480525876798, -0.3450118922366236, 0.5832446457475784))
    @test _os_close(m.scale, (2.9999999999999996, 1.4999999999999996, 0.75))
    # n.rotation.set(0.3,-0.7,1.1,'ZYX'); n.applyQuaternion(axis (0,0.6,0.8), 0.9)
    # (Object3D.js:465-471).
    n = Object3D()
    n.rotation = Euler(0.3, -0.7, 1.1, :ZYX)
    _OS.apply_quaternion!(n, _OS.quat_from_axis_angle(Vec3(0.0, 0.6, 0.8), 0.9))
    @test _os_close((n.rotation.x, n.rotation.y, n.rotation.z),
                    (0.9257044658684606, -0.5435874758847712, 1.4639382507323366))
    # A target-aimed camera keeps its aim form: position, target and up move
    # with the matrix and rotation follows.
    cam = PerspectiveCamera()
    cam.position = Vec3(0.0, 0.0, 5.0)
    _OS.apply_matrix4!(cam, _OS.mat4_translation(1.0, 0.0, 0.0))
    @test _os_close(cam.position, (1.0, 0.0, 5.0)) && _os_close(cam.target, (1.0, 0.0, 0.0))
    _OS.apply_quaternion!(cam, _OS.quat_from_axis_angle(Vec3(0.0, 1.0, 0.0), pi / 2))
    @test _os_close(cam.target, (-4.0, 0.0, 5.0)) && _os_close(cam.up, (0.0, 1.0, 0.0))
    @test _os_close(_OS.get_world_direction(cam), (-1.0, 0.0, 0.0))
    # Invalid input raises and leaves the node unchanged.
    before = (n.position, n.rotation, n.scale)
    @test_throws ArgumentError _OS.apply_matrix4!(n, Mat4{Float64}(ntuple(i -> i == 1 ? NaN : 0.0, 16)))
    @test_throws ArgumentError _OS.apply_quaternion!(n, _OS.Quaternion(0.0, 0.0, 0.0, 0.0))
    @test (n.position, n.rotation, n.scale) == before
end

@testset "loaders attach animations and user data" begin
    # FBXLoader.js:1013-1025 sets sceneGraph.animations; three.js r186 gives
    # one clip "Take1" and userData.originalName "Alpha" / "Beta" here.
    asset = _OS.parse_fbx(Vector{UInt8}(_OS_MINI_FBX))
    @test length(asset.animations) == 1 && asset.animations[1].name == "Take1"
    @test _OS.object_animations(asset.scene) == asset.animations
    @test [_OS.object_user_data(c)["originalName"] for c in get_children(asset.scene)] ==
          ["Alpha", "Beta"]
    @test _OS.object_user_data(get_children(asset.scene)[1]) ===
          asset.user_data[get_children(asset.scene)[1]]
    # ColladaLoader.js:124: scene.animations = animations.
    dae = _OS.parse_collada(_OS_MINI_DAE)
    @test length(dae.animations) == 1
    @test _OS.object_animations(dae.scene) == dae.animations
end

# r186 Object3D.pivot (Object3D.js:381-388), applied by updateMatrix
# (Object3D.js:1144-1166): local = T(position) T(pivot) R S T(-pivot).
function _os_pivot_scene()
    parent = Group()
    parent.position = Vec3(0.5, 0.0, -1.0)
    parent.rotation = Euler(0.0, 0.3, 0.0)
    m = Mesh(BoxGeometry(width=1.0, height=2.0, depth=0.5), MeshBasicMaterial())
    m.position = Vec3(1.0, 2.0, 3.0)
    m.rotation = Euler(0.4, -0.2, 0.9)
    m.scale = Vec3(1.5, 0.5, 2.0)
    m.pivot = Vec3(0.25, -0.5, 1.0)
    add!(parent, m)
    return parent, m
end

@testset "pivot: world matrix, bounds, raycast, apply_matrix4!, clone" begin
    parent, m = _os_pivot_scene()
    # three.js: parent.updateMatrixWorld(true); m.matrixWorld.elements
    world = (1.0586544700773426, 1.010101061297263, 0.3300705363273178, 0.0,
             -0.3521238313582571, 0.3165715793829566, 0.16059652087315632, 0.0,
             0.1539407071512126, -0.7633118041900965, 1.8421881956699875, 0.0,
             2.2815851977026886, 2.169072328557259, 0.6075381288605111, 1.0)
    @test _os_close(compute_world_matrix(m).e, world)
    @test _os_close(compute_world_matrices(parent)[m].e, world)
    @test _os_close(_OS.local_to_world(m, Vec3()), world[13:15])
    # new Box3().setFromObject(parent)
    box = _OS.box3_from_object(parent)
    @test _os_close((box.min.x, box.min.y, box.min.z, box.max.x, box.max.y, box.max.z),
                    (1.361648954517957, 1.1566222674781468, -0.17864070909380103,
                     3.2015214408874204, 3.1815223896363714, 1.3937169668148233))
    # Raycaster((10, 2.17, 0.6), (-1, 0, 0)).intersectObject(parent, true)
    hits = _OS.raycast(_OS.Raycaster(Vec3(10.0, 2.17, 0.6), Vec3(-1.0, 0.0, 0.0)), parent)
    @test length(hits) == 1 && isapprox(hits[1].distance, 7.0110412735472405; atol=1e-12)
    # o.pivot=(1,0,0); o.rotation.z=0.5; o.applyMatrix4(makeTranslation(0,1,0))
    o = Object3D()
    o.pivot = Vec3(1.0, 0.0, 0.0)
    o.rotation = Euler(0.0, 0.0, 0.5)
    _OS.apply_matrix4!(o, _OS.mat4_translation(0.0, 1.0, 0.0))
    @test _os_close((o.position.x, o.position.y, o.position.z, o.rotation.z),
                    (0.12241743810962724, 0.520574461395797, 0.0, 0.5000000000000001))
    # Object3D.copy clones the pivot (Object3D.js:1616).
    c = clone(m)
    @test c.pivot == m.pivot
    @test clone(Group()).pivot === nothing
    # A non-finite pivot is rejected like a non-finite transform.
    bad = Group(); bad.pivot = Vec3(NaN, 0.0, 0.0)
    @test_throws ArgumentError compute_local_matrix(bad)
end

# Minimal LWO2 file: one layer whose LAYR pivot is (1, 2, 3), one triangle
# tagged with surface "A" (no SURF chunk).
_os_be16(x) = UInt8[(x >> 8) & 0xff, x & 0xff]
_os_be32(x) = UInt8[(x >> 24) & 0xff, (x >> 16) & 0xff, (x >> 8) & 0xff, x & 0xff]
_os_f32(xs...) = reduce(vcat, [_os_be32(reinterpret(UInt32, Float32(x))) for x in xs])
_os_chunk(id, body) = vcat(Vector{UInt8}(id), _os_be32(length(body)), body)
function _os_lwo_with_pivot()
    layr = _os_chunk("LAYR", vcat(_os_be16(0), _os_be16(0), _os_f32(1, 2, 3), Vector{UInt8}("L\0")))
    pnts = _os_chunk("PNTS", _os_f32(0, 0, 0, 1, 0, 0, 0, 1, 0))
    pols = _os_chunk("POLS", vcat(Vector{UInt8}("FACE"), _os_be16(3), _os_be16(0),
                                  _os_be16(1), _os_be16(2)))
    tags = _os_chunk("TAGS", Vector{UInt8}("A\0"))
    ptag = _os_chunk("PTAG", vcat(Vector{UInt8}("SURF"), _os_be16(0), _os_be16(0)))
    body = vcat(Vector{UInt8}("LWO2"), tags, layr, pnts, pols, ptag)
    return vcat(Vector{UInt8}("FORM"), _os_be32(length(body)), body)
end

@testset "pivot: loaders, exporters, lights and cameras" begin
    # LWOLoader.js:210-214 sets mesh.pivot to the layer pivot, whose x the
    # parser negates (LWO2Parser / IFFParser parseLayer).
    asset = _OS.parse_lwo(_os_lwo_with_pivot())
    mesh = only(asset.meshes)
    @test mesh.pivot == Vec3(-1.0, 2.0, 3.0) && asset.pivots[mesh] == mesh.pivot
    # GLTFExporter.js:2570-2685: a container node at position + pivot with the
    # rotation, scale and extras.pivot, and a child at -pivot with the mesh.
    parent, m = _os_pivot_scene()
    scene = Scene(); add!(scene, parent)
    path = tempname() * ".gltf"
    save_gltf(path, scene)
    json = _OS._json_parse(read(path, String))
    container = only(n for n in json["nodes"] if haskey(get(n, "extras", Dict()), "pivot"))
    @test container["extras"]["pivot"] == [0.25, -0.5, 1.0]
    @test container["translation"] == [1.25, 1.5, 4.0] && container["scale"] == [1.5, 0.5, 2.0]
    child = json["nodes"][Int(container["children"][1]) + 1]
    @test child["translation"] == [-0.25, 0.5, -1.0] && haskey(child, "mesh")
    # GLTFLoader.js:4309-4329 rebuilds the pivot: the same world matrix.
    loaded = load_gltf(path)
    pivoted = only(_OS.get_objects_by_property(loaded, :pivot, Vec3(0.25, -0.5, 1.0)))
    @test _os_close(pivoted.position, (1.0, 2.0, 3.0))
    drawn = only(filter(o -> o isa Mesh, _OS.get_objects_by_property(loaded, :visible, true)))
    @test _os_close(compute_world_matrix(drawn).e, compute_world_matrix(m).e; atol=1e-6)
    rm(path; force=true)
    # Skins, instancing and lights cannot use the container (their glTF data
    # would sit on the wrong node).
    light_scene = Scene(); light = PointLight(); light.pivot = Vec3(1.0, 0.0, 0.0)
    add!(light_scene, light)
    @test_throws ArgumentError save_gltf(tempname() * ".gltf", light_scene)
    # The WebGL viewer composes T(basePosition) R S, so a pivoted node exports
    # the translation of its local matrix (Object3D.updateMatrix).
    html = tempname() * ".html"
    cam = PerspectiveCamera(); cam.position = Vec3(0.0, 0.0, 10.0)
    save_webgl_html(html, [WebGLExportCase("p", "P", "", scene; camera=cam)]; chrome=false)
    local_matrix = compute_local_matrix(m)
    expected = IOBuffer()
    _OS._js_write_vec(expected, Vec3(local_matrix.e[13], local_matrix.e[14], local_matrix.e[15]),
                      Vector{UInt8}(undef, 64))
    @test occursin("\"basePosition\":" * String(take!(expected)), read(html, String))
    # Animating a pivoted node's transform in the viewer would need the pivot
    # applied per frame: refused.
    spin = AnimationClip("spin", 1.0, AbstractKeyframeTrack[
        _OS.KeyframeTrack(m, :position, [0.0, 1.0], [Vec3(), Vec3(1.0, 0.0, 0.0)], :linear)])
    @test_throws ArgumentError save_webgl_html(html, [WebGLExportCase("p", "P", "", scene;
                                                                      camera=cam,
                                                                      animations=[spin])];
                                               chrome=false)
    rm(html; force=true)
    # An unparented light's world position is its local matrix translation.
    sun = DirectionalLight(); sun.position = Vec3(1.0, 2.0, 3.0)
    sun.rotation = Euler(0.0, 0.0, 0.5); sun.pivot = Vec3(1.0, 0.0, 0.0)
    world = compute_local_matrix(sun)
    @test _os_close(_OS._light_world_position(sun), (world.e[13], world.e[14], world.e[15]))
    @test !_os_close(_OS._light_world_position(sun), (1.0, 2.0, 3.0))
    # A camera aimed by target and up has no rotation to pivot about.
    aimed = PerspectiveCamera(); aimed.pivot = Vec3(1.0, 0.0, 0.0)
    @test_throws ArgumentError _OS.view_matrix(aimed)
    # A rotation-driven camera pivots like any node (Object3D.updateMatrix).
    driven = PerspectiveCamera(); driven.rotation_driven = true
    driven.position = Vec3(0.0, 0.0, 5.0); driven.rotation = Euler(0.0, 0.4, 0.0)
    driven.pivot = Vec3(0.0, 0.0, -5.0)
    expected = compute_local_matrix(driven)
    @test _os_close(_OS.mat4_inverse(_OS.view_matrix(driven)).e, expected.e; atol=1e-12)
end

# ---- Review additions ----

@testset "Object3D state properties are listed by propertynames" begin
    # Every name getproperty answers is listed, so `hasproperty` agrees with
    # property access (Base: hasproperty(x, s) = s in propertynames(x)).
    for node in _os_all_nodes()
        names = propertynames(node)
        for name in (:uuid, :user_data, :animations, :up, :pivot)
            @test name in names && hasproperty(node, name)
        end
        @test all(name -> (getproperty(node, name); true), names)
        @test !hasproperty(node, :no_such_property)
        @test allunique(names)
    end
    @test hasproperty(PointLight(), :power) && hasproperty(SpotLight(), :uuid)
    # A user-defined node without the state field reads `up` and `pivot` as
    # their defaults but holds no uuid, user data or clips.
    plain = _OSPlainNode()
    @test hasproperty(plain, :up) && hasproperty(plain, :pivot) && plain.pivot === nothing
    @test !hasproperty(plain, :uuid) && !hasproperty(plain, :user_data)
end

# A pivoted node under a pivoted ancestor, checked against three.js r186 under
# Node (Object3D.updateMatrix with pivot, Object3D.js:1144-1166, then
# updateMatrixWorld, Box3.setFromObject, Raycaster.intersectObject with a
# camera for the sprite, lookAt): the same objects built in three.js, numbers
# printed with full precision.
function _os_pivot_tree()
    setT!(o, p, r, order, s, pv) = (o.position = Vec3(p...); o.rotation = Euler(r..., order);
                                     o.scale = Vec3(s...); o.pivot = Vec3(pv...))
    A = Group(); A.name = "A"
    setT!(A, (0.3, -0.2, 0.5), (0.2, -0.4, 0.1), :XYZ, (1.2, 0.8, 1.1), (0.5, 0.25, -0.3))
    B = Mesh(BoxGeometry(width=1.0, height=0.6, depth=0.8), MeshBasicMaterial()); B.name = "B"
    setT!(B, (1.0, 0.5, -0.25), (0.7, 0.1, -0.3), :YXZ, (0.9, 1.3, 0.7), (-0.4, 0.2, 0.6))
    add!(A, B)
    C = _OS.Sprite(_OS.SpriteMaterial()); C.name = "C"
    setT!(C, (0.2, 0.8, 0.1), (0.3, 0.2, 0.1), :XYZ, (0.5, 0.3, 1.0), (0.1, -0.1, 0.2))
    add!(B, C)
    D = _OS.InstancedMesh(BoxGeometry(width=0.3, height=0.3, depth=0.3), MeshBasicMaterial(), 2)
    D.name = "D"
    setT!(D, (-0.8, 0.1, 0.2), (0.0, 0.5, 0.0), :XYZ, (1.0, 1.5, 1.0), (0.2, 0.2, 0.2))
    D.instance_matrices[1] = _OS.mat4_translation(0.1, 0.0, 0.0)
    D.instance_matrices[2] = _OS.mat4_translation(-0.2, 0.4, 0.1)
    add!(A, D)
    F = PointLight(); F.name = "F"
    setT!(F, (0.1, 0.2, 0.3), (0.4, 0.0, 0.0), :XYZ, (1.0, 1.0, 1.0), (0.3, 0.0, -0.2))
    add!(B, F)
    G = PerspectiveCamera(fov=deg2rad(50), near=0.1, far=100.0, rotation_driven=true); G.name = "G"
    setT!(G, (0.0, 0.5, 3.0), (-0.1, 0.2, 0.0), :XYZ, (1.0, 1.0, 1.0), (0.0, 0.0, -1.0))
    add!(A, G)
    line_geometry = BufferGeometry()
    _OS.set_from_points!(line_geometry, [Vec3(-1.0, 0.0, 0.0), Vec3(1.0, 0.2, 0.0)])
    L = _OS.LineObject(line_geometry, LineBasicMaterial()); L.name = "L"
    setT!(L, (0.0, -0.6, 0.4), (0.0, 0.0, 0.3), :XYZ, (1.0, 1.0, 1.0), (0.5, 0.0, 0.0))
    add!(A, L)
    return (; A, B, C, D, F, G, L)
end

@testset "pivot on every node kind under a pivoted ancestor (three.js oracle)" begin
    n = _os_pivot_tree()
    worlds = compute_world_matrices(n.A)
    expected = Dict{AbstractObject3D,NTuple{16,Float64}}(
        n.B => (1.0467962084255955, -0.08736988989102186, 0.12152351365104763, 0.0, 0.11377391075833582, 0.6059611032012908, 1.0952556823216884, 0.0, -0.1362393358561276, -0.46048009217763614, 0.49703110707916687, 0.0, 1.0761453712928057, 0.3956580459913774, 0.482167782327905, 1.0),
        n.C => (0.5300055929577059, 0.04068334073004972, 0.10387411154338164, 0.0, -0.011274419115519286, 0.13106250674108305, 0.35351014992521546, 0.0, 0.04745403784516061, -0.6240063697064195, 0.1722915910488414, 0.0, 1.3653353618181265, 0.7893150141540708, 1.4249184318005663, 1.0),
        n.D => (1.1704894862710127, 0.11847357907130164, -0.05525521482984902, 0.0, -0.11034319916571805, 1.1794727850564861, 0.19148975875740942, 0.0, 0.15132750081138374, -0.16464088422874623, 1.1012985978215544, 0.0, -0.9555515614704, -0.3057860290629988, 0.12650658133774428, 1.0),
        n.F => (1.0467962084255955, -0.08736988989102186, 0.12152351365104763, 0.0, 0.05173861500834363, 0.3788077418797161, 1.202350317241125, 0.0, -0.16979038583142125, -0.6601026197318415, 0.031283313322850115, 0.0, 1.1559977635351355, 0.33004474447840143, 0.7693310435298342, 1.0),
        n.G => (1.1639655144415024, 0.04873199735385358, 0.2711222246320827, 0.0, -0.03042996854061651, 0.8024818813835543, 0.02789036358627127, 0.0, -0.20643482157103946, -0.11437749020921825, 1.0760686045956878, 0.0, -0.9599294761110051, -0.34327336930880903, 3.3520675080002684, 1.0),
        n.L => (1.0288935739486746, 0.2562910760711568, 0.4958095841926443, 0.0, -0.3952753597097588, 0.7437965642053757, -0.019743736189686, 0.0, -0.4283601765395155, -0.20128522842998578, 0.9929712060130061, 0.0, 0.04822890230857531, -0.8874131094685773, 0.5386641888169168, 1.0))
    for (node, world) in expected
        @test _os_close(compute_world_matrix(node).e, world; atol=1e-14)
        @test _os_close(worlds[node].e, world; atol=1e-14)
    end
    # The light's world position and the rotation-driven camera's eye (the
    # view drops the parent's scale, which three.js keeps, also unpivoted).
    @test _os_close(_OS._light_world_position(n.F), expected[n.F][13:15]; atol=1e-14)
    @test _os_close(_OS.mat4_inverse(_OS.view_matrix(n.G)).e[13:15], expected[n.G][13:15]; atol=1e-12)
    # localToWorld / worldToLocal / Box3.setFromObject.
    @test _os_close(_OS.local_to_world(n.B, Vec3(0.1, 0.2, 0.3)),
                    (1.1627079735301942, 0.3699692499892425, 0.8624806022810976); atol=1e-14)
    @test _os_close(_OS.world_to_local(n.B, Vec3(0.4, -0.5, 1.2)),
                    (-0.3916250789714515, -0.13620185115186403, 1.8401257218971403); atol=1e-13)
    box = _OS.box3_from_object(n.A)
    # three.js BoxGeometry positions are Float32.
    @test _os_close((box.min.x, box.min.y, box.min.z, box.max.x, box.max.y, box.max.z),
                    (-1.448610779010474, -1.143704185539734, -0.10598313804479353,
                     1.6881713852438958, 0.8751879378896372, 1.653610562534865); atol=1e-7)
    # Raycasts (Line threshold 0.05 as in the three.js run): the mesh, the
    # camera-facing sprite and an instance.
    cam = PerspectiveCamera(fov=deg2rad(50), near=0.1, far=100.0); cam.position = Vec3(0.0, 0.0, 8.0)
    cast(o, d) = [(hit.object.name, hit.distance)
                  for hit in _OS.raycast(_OS.Raycaster(o, d; line_threshold=0.05, camera=cam), n.A)]
    matches(got, want) = length(got) == length(want) &&
        all(g[1] == w[1] && isapprox(g[2], w[2]; atol=1e-7) for (g, w) in zip(got, want))
    @test matches(cast(Vec3(0.6 + 3 * 0.13, 0.4 - 2 * 0.13, 6.0), normalize(Vec3(-0.03, -0.016, -1.0))),
                  [("B", 5.659978248329975)])
    @test matches(cast(Vec3(0.6 + 6 * 0.13, 0.4 + 2 * 0.13, 6.0), normalize(Vec3(-0.06, 0.016, -1.0))),
                  [("C", 4.583893838607704), ("B", 5.384120267707799)])
    origin = Vec3(0.0, 0.0, 6.0)
    toward = _OS.mat4_transform_point(compute_world_matrix(n.D), Vec3(0.1, 0.0, 0.0))
    hits = _OS.raycast(_OS.Raycaster(origin, normalize(toward - origin); line_threshold=0.05, camera=cam), n.A)
    @test length(hits) == 1 && hits[1].object === n.D && hits[1].instance_id == 1 &&
          isapprox(hits[1].distance, 5.773559807500301; atol=1e-7)
    # lookAt from the pivoted world position (Object3D.js:609-643).
    look_at!(n.B, Vec3(2.0, 1.0, 3.0))
    q = _os_quat(n.B)
    q = q.w < 0 ? _OS.Quaternion(-q.x, -q.y, -q.z, -q.w) : q
    @test _os_close(q, (-0.183169130754432, 0.37232966367199943, -0.0026899219849269955,
                        0.9098419947486907); atol=1e-14)
end

@testset "pivot set after a cached render of a morphed mesh" begin
    # The cached morph proxy shares the mesh's Object3D state: a pivot set
    # after the first cached frame (which built the proxy) moves the proxy as
    # it moves the mesh. `_prepare_morph_render_meshes!` is the step every
    # renderer runs on a RenderCache's proxies.
    geometry = BoxGeometry()
    set_attribute!(geometry, :morphPosition0, repeat([0.2, 0.0, 0.0], geometry.n_vertices), 3)
    mesh = Mesh(geometry, MeshBasicMaterial(); morph_target_influences=[0.5])
    mesh.rotation = Euler(0.0, 0.0, 0.8)
    proxies = Mesh[]
    _OS._prepare_morph_render_meshes!(Mesh[mesh], proxies)
    proxy = only(proxies)
    @test proxy !== mesh && proxy.pivot === nothing
    mesh.pivot = Vec3(1.0, 1.0, 0.0)
    _OS._prepare_morph_render_meshes!(Mesh[mesh], proxies)
    @test only(proxies) === proxy && proxy.pivot == mesh.pivot
    @test compute_world_matrix(proxy).e == compute_world_matrix(mesh).e
end

@testset "pivot and user data in exports and SceneUtils" begin
    # USDZExporter.js:635-693: static translate:pivot ops; the lines below are
    # three.js r186 output for this scene (USDZExporter.parseAsync, model.usda).
    scene = Scene()
    p = Group(); p.name = "P"
    p.position = Vec3(0.5, -1.25, 2.0); p.rotation = Euler(0.3, -0.2, 0.7)
    p.scale = Vec3(1.5, 0.5, 2.0); p.pivot = Vec3(0.25, 1.0, -0.75)
    m = Mesh(BoxGeometry(), MeshStandardMaterial()); m.name = "M"; m.pivot = Vec3(-0.5, 0.0, 0.125)
    add!(p, m); add!(scene, p)
    path = tempname() * ".usdz"
    save_usdz(path, scene)
    ops = [strip(l) for l in split(String(read(path)), '\n') if occursin("xformOp", l)]
    order = "uniform token[] xformOpOrder = [\"xformOp:translate\", \"xformOp:translate:pivot\", " *
            "\"xformOp:orient\", \"xformOp:scale\", \"!invert!xformOp:translate:pivot\"]"
    @test ops == ["float3 xformOp:translate = (0.5000000, -1.250000, 2.000000)",
                  "float3 xformOp:translate:pivot = (0.2500000, 1.000000, -0.7500000)",
                  "quatf xformOp:orient = (0.9293000, 0.1058285, -0.1437137, 0.3233392)",
                  "float3 xformOp:scale = (1.500000, 0.5000000, 2.000000)", order,
                  "float3 xformOp:translate = (0.000000, 0.000000, 0.000000)",
                  "float3 xformOp:translate:pivot = (-0.5000000, 0.000000, 0.1250000)",
                  "quatf xformOp:orient = (1.000000, 0.000000, 0.000000, 0.000000)",
                  "float3 xformOp:scale = (1.000000, 1.000000, 1.000000)", order]
    rm(path; force=true)
    # GLTFExporter.serializeUserData (GLTFExporter.js:772-806) writes userData
    # as node extras; three.js r186 gives G {"a":1,"b":[1.5,"x",null,true],
    # "c":{"d":"e"}} and no extras on the mesh. GLTFLoader merges extras back
    # (assignExtrasToUserData, GLTFLoader.js:2360-2376).
    scene = Scene()
    g = Group(); g.name = "G"
    g.user_data = Dict{String,Any}("a" => 1, "b" => Any[1.5, "x", nothing, true],
                                   "c" => Dict{String,Any}("d" => "e"))
    add!(scene, g); add!(g, Mesh(BoxGeometry(), MeshBasicMaterial()))
    piv = Group(); piv.name = "P"; piv.pivot = Vec3(1.0, 0.0, 0.0)
    piv.user_data = Dict{String,Any}("k" => 2); add!(piv, Group()); add!(scene, piv)
    path = tempname() * ".gltf"
    save_gltf(path, scene)
    json = _OS._json_parse(read(path, String))
    extras = Dict(get(nd, "name", "") => get(nd, "extras", nothing) for nd in json["nodes"])
    @test extras["G"] == Dict{String,Any}("a" => 1, "b" => Any[1.5, "x", nothing, true],
                                         "c" => Dict{String,Any}("d" => "e"))
    @test extras["Mesh"] === nothing
    # three.js replaces the container's extras.pivot by the user data (and
    # loses the pivot on reload); Diff3D keeps both.
    @test extras["P"] == Dict{String,Any}("k" => 2, "pivot" => [1.0, 0.0, 0.0])
    loaded = load_gltf(path)
    @test get_object_by_name(loaded, "G").user_data == extras["G"]
    reloaded = get_object_by_name(loaded, "P")
    @test reloaded.user_data == Dict{String,Any}("k" => 2) && reloaded.pivot == Vec3(1.0, 0.0, 0.0)
    rm(path; force=true)
    bad = Group(); bad.user_data = Dict{String,Any}("v" => Vec3(1.0, 2.0, 3.0))
    s = Scene(); add!(s, bad)
    @test_throws ArgumentError save_gltf(tempname() * ".gltf", s)
    clash = Group(); clash.pivot = Vec3(1.0, 0.0, 0.0); clash.user_data = Dict{String,Any}("pivot" => 1)
    s = Scene(); add!(s, clash)
    @test_throws ArgumentError save_gltf(tempname() * ".gltf", s)
    # A pivot container stores position + pivot, so translation (and
    # morph-weight) tracks of a pivoted node are refused.
    mover = Mesh(BoxGeometry(), MeshBasicMaterial()); mover.pivot = Vec3(1.0, 0.0, 0.0)
    s = Scene(); add!(s, mover)
    slide = AnimationClip("slide", 1.0, AbstractKeyframeTrack[
        _OS.KeyframeTrack(mover, :position, [0.0, 1.0], [Vec3(), Vec3(1.0, 0.0, 0.0)], :linear)])
    @test_throws ArgumentError save_gltf(tempname() * ".gltf", s; animations=[slide])
    # SceneUtils.createMeshesFromInstancedMesh: group.copy(instancedMesh)
    # (SceneUtils.js:48; Object3D.copy, Object3D.js:1605-1652) copies up,
    # pivot, userData (deeply) and animations.
    inst = _OS.InstancedMesh(BoxGeometry(), MeshBasicMaterial(), 2)
    inst.pivot = Vec3(0.5, 0.0, 0.0); inst.up = Vec3(0.0, 0.0, 1.0)
    inst.user_data = Dict{String,Any}("tag" => Any[1])
    group = _OS.create_meshes_from_instanced_mesh(inst)
    @test group.pivot == inst.pivot && group.up == inst.up
    @test group.user_data == inst.user_data && group.user_data["tag"] !== inst.user_data["tag"]
    # A camera aimed by its target has no rotation to pivot about.
    aimed = PerspectiveCamera(); aimed.position = Vec3(0.0, 0.0, 5.0); aimed.pivot = Vec3(1.0, 0.0, 0.0)
    @test_throws ArgumentError _OS.apply_matrix4!(aimed, _OS.mat4_translation(1.0, 0.0, 0.0))
    @test_throws ArgumentError _OS.apply_quaternion!(aimed,
                                                     _OS.quat_from_axis_angle(Vec3(0.0, 1.0, 0.0), 0.3))
end

@testset "clone allocates no more than release 2.1" begin
    # Before the generated shell, release 2.1 allocated 512 B for a Group,
    # 2512 B for a Mesh and 2672 B for a SpotLight on Julia 1.13.
    clone_bytes(x) = (clone(x); @allocated clone(x))
    if Base.JLOptions().opt_level > 0
        @test clone_bytes(Group()) <= 512
        @test clone_bytes(Mesh(BoxGeometry(), MeshBasicMaterial())) <= 512
        @test clone_bytes(SpotLight()) <= 640
    end
end
