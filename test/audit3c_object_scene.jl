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
