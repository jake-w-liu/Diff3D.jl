using Test, Diff3D

# Oracle: three.js r186 examples/jsm/loaders (ColladaLoader.js with
# collada/ColladaParser.js and ColladaComposer.js) run in headless Chromium
# (chrome-headless-shell 1243, its own DOMParser, querySelector and fflate)
# on the same bytes as the fixtures below, which are built here from strings.
# The numbers marked "three.js" are what those loaders returned.

# Every call either returns or throws an ArgumentError.
function _lm_returns_or_argument_error(f, data)
    try
        f(data)
        return true
    catch err
        err isa ArgumentError && return true
        @info "non-ArgumentError" typeof(err) sprint(showerror, err)
        return false
    end
end

# A fixed-seed generator (Knuth's MMIX linear congruential constants), so the
# mutations do not depend on the Random stdlib's stream.
mutable struct _LMRng
    state::UInt64
end
function _lm_next!(rng::_LMRng, n::Int)
    rng.state = rng.state * 0x5851f42d4c957f2d + 0x14057b7ef767814f
    return Int((rng.state >> 33) % UInt64(n)) + 1
end
_lm_rand(rng::_LMRng, r::UnitRange{Int}) = first(r) + _lm_next!(rng, length(r)) - 1
_lm_rand(rng::_LMRng, v::AbstractVector) = v[_lm_next!(rng, length(v))]
_lm_rand(rng::_LMRng, ::Type{UInt8}) = UInt8(_lm_next!(rng, 256) - 1)

# Mutate seeds by overwriting, truncating, inserting and deleting bytes
# (inserted bytes come from `alphabet`), checking `f` on each result.
function _lm_fuzz(f, seeds::Vector{Vector{UInt8}}, n::Int, seed::Int; alphabet=UInt8.(collect("0123456789 -.e<>/\"=&;_#")))
    rng = _LMRng(UInt64(seed))
    for _ in 1:n
        b = copy(seeds[_lm_rand(rng, 1:length(seeds))])
        for _ in 1:_lm_rand(rng, 1:4)
            isempty(b) && break
            k = _lm_rand(rng, 1:length(b))
            op = _lm_rand(rng, 1:4)
            if op == 1
                b[k] = _lm_rand(rng, UInt8)
            elseif op == 2
                resize!(b, k - 1)
            elseif op == 3
                insert!(b, k, _lm_rand(rng, alphabet))
            else
                deleteat!(b, k)
            end
        end
        _lm_returns_or_argument_error(f, b) || return false
    end
    return true
end

function _lm_allocations(f, data)
    f(data)
    return @allocations f(data)
end

# position, quaternion and scale of an object, three.js Object3D order.
function _lm_pose(o)
    q = Diff3D._object_quaternion(o)
    return [o.position.x, o.position.y, o.position.z, q.x, q.y, q.z, q.w, o.scale.x, o.scale.y, o.scale.z]
end

function _lm_named(root, name)
    found = Any[]
    Diff3D.traverse(root, o -> o.name == name && push!(found, o))
    return found
end

# ======================= Collada kinematics =======================

const _LM_KIN_DAE = """<?xml version="1.0" encoding="utf-8"?>
<COLLADA xmlns="http://www.collada.org/2008/03/COLLADASchema" version="1.5.0">
<asset><unit meter="1"/><up_axis>Y_UP</up_axis></asset>
<library_joints>
 <joint id="lj" name="LJ"><prismatic sid="p" name="slide"><axis>0 1 0</axis><limits><min>-1</min><max>2</max></limits></prismatic></joint>
</library_joints>
<library_kinematics_models>
 <kinematics_model id="km" name="Robot"><technique_common>
  <joint sid="j1" name="J1"><revolute sid="axis0"><axis>0 0 2</axis><limits><min>-90</min><max>90</max></limits></revolute></joint>
  <instance_joint url="#lj" sid="j2"/>
  <joint sid="j3"><revolute sid="a"><axis>1 0 0</axis><limits><min>0</min><max>0</max></limits></revolute></joint>
  <joint sid="7"><prismatic sid="b"><axis>1 0 1</axis><limits><min>-1</min><max>1</max></limits></prismatic></joint>
  <joint sid="2"><revolute sid="c"><axis>0 1</axis></revolute></joint>
  <instance_joint url="#nosuch" sid="ghost"/>
  <link sid="base"><attachment_full joint="km/j1"><translate>0 1 0</translate><link sid="l2"/></attachment_full></link>
 </technique_common></kinematics_model>
</library_kinematics_models>
<library_visual_scenes><visual_scene id="vs" name="VS">
 <node id="n1" name="Base"><translate sid="t">1 2 3</translate><rotate sid="n1_j1_axis0">0 0 1 0</rotate><scale sid="s">1 2 1</scale>
   <node id="n2" name="Arm"><rotate sid="r">1 0 0 30</rotate><translate sid="n2_j2_axis0">0 0 0</translate><matrix sid="m">1 0 0 0.5 0 1 0 0 0 0 1 0 0 0 0 1</matrix>
     <node id="n3" name="Tip"><rotate sid="n3_j3_axis0">1 0 0 0</rotate></node>
   </node>
   <node id="n4" name="Probe"><rotate sid="q">0 1 0 90</rotate><translate sid="n4_7_axis0">0 0 0</translate><translate sid="n4_7_extra">5 0 0</translate></node>
 </node>
</visual_scene></library_visual_scenes>
<scene><instance_visual_scene url="#vs"/>
 <instance_kinematics_scene url="#ks"><bind_kinematics_model node="kmodel0_inst"><param>kscene_kmodel0_inst</param></bind_kinematics_model>
  <bind_joint_axis target="n1/n1_j1_axis0"><axis><param>kscene_kmodel0_inst_j1_axis0</param></axis></bind_joint_axis>
  <bind_joint_axis target="n2/n2_j2_axis0"><axis><param>kscene_kmodel0_inst_j2_axis0</param></axis></bind_joint_axis>
  <bind_joint_axis target="n3/n3_j3_axis0"><axis><param>kscene_kmodel0_inst_j3_axis0</param></axis></bind_joint_axis>
  <bind_joint_axis target="n4/n4_7_axis0"><axis><param>kscene_kmodel0_inst_7_axis0</param></axis></bind_joint_axis>
  <bind_joint_axis target="n9/missing"><axis><param>kscene_kmodel0_inst_j1_axis0</param></axis></bind_joint_axis>
 </instance_kinematics_scene>
</scene></COLLADA>
"""

const _LM_KIN_HEAD = """<?xml version="1.0"?><COLLADA xmlns="http://www.collada.org/2005/11/COLLADASchema" version="1.4.1"><asset/>"""
_lm_kin_joint(sid) = "<joint sid=\"$sid\"><revolute><axis>0 1 0</axis><limits><min>-10</min><max>10</max></limits></revolute></joint>"
_lm_kin_bind(target, param) = "<bind_joint_axis target=\"$target\"><axis><param>$param</param></axis></bind_joint_axis>"
function _lm_kin_doc(model, nodes, binds; extra="", libnodes="")
    return _LM_KIN_HEAD * extra * libnodes *
           "<library_kinematics_models><kinematics_model id=\"km\"><technique_common>" * model *
           "</technique_common></kinematics_model></library_kinematics_models>" *
           "<library_visual_scenes><visual_scene id=\"vs\" name=\"VS\">" * nodes * "</visual_scene></library_visual_scenes>" *
           "<scene><instance_visual_scene url=\"#vs\"/><instance_kinematics_scene url=\"#ks\">" * binds *
           "</instance_kinematics_scene></scene></COLLADA>"
end

@testset "Collada kinematics joints match ColladaLoader" begin
    asset = Diff3D.parse_collada(_LM_KIN_DAE)
    k = asset.kinematics
    @test k isa Diff3D.ColladaKinematics
    # three.js Object.keys(kinematics.joints): integer keys first.
    @test k.joint_names == ["2", "7", "j1", "j2", "j3", "ghost"]
    @test k.joints["ghost"] === nothing                    # instance_joint of an undefined joint
    j1 = k.joints["j1"]
    @test j1 isa Diff3D.ColladaJoint
    @test (j1.sid, j1.name, j1.type, j1.static) == ("axis0", "", "revolute", false)
    @test j1.axis == Vec3(0.0, 0.0, 2.0)                    # not normalised
    @test j1.limits == (min=-90.0, max=90.0) && j1.zero_position == 0.0 && j1.middle_position == 0.0
    j2 = k.joints["j2"]                                    # from library_joints
    @test (j2.sid, j2.name, j2.type, j2.limits, j2.middle_position) == ("p", "slide", "prismatic", (min=-1.0, max=2.0), 0.5)
    @test k.joints["j3"].static                            # min >= max
    j7 = k.joints["2"]                                     # axis "0 1": z undefined; no limits: 0, 0
    @test j7.axis.x == 0.0 && j7.axis.y == 1.0 && isnan(j7.axis.z) && j7.static && j7.limits == (min=0.0, max=0.0)

    base, arm, probe = (only(_lm_named(asset.scene, n)) for n in ("Base", "Arm", "Probe"))
    @test _lm_pose(base) ≈ [1, 2, 3, 0, 0, 0, 1, 1, 2, 1] atol = 1e-12
    @test Diff3D.collada_joint_value(asset, "j1") == 0.0  # zeroPosition
    # three.js setJointValue('j1', 45): the revolute about (0, 0, 2) is not a
    # rotation, so decompose gives a scale.
    @test Diff3D.collada_set_joint_value!(asset, "j1", 45) === asset
    @test Diff3D.collada_joint_value(asset, "j1") == 45.0
    @test _lm_pose(base) ≈ [1, 2, 3, 0, 0, 0.5257311121191336, 0.8506508083520399,
                            1.5811388300841895, 3.162277660168379, 1.8786796564403572] atol = 1e-12
    Diff3D.collada_set_joint_value!(asset, "j2", 1.5)
    @test _lm_pose(arm) ≈ [0.5, 1.299038105676658, 0.7499999999999999, 0.2588190451025207, 0, 0,
                           0.9659258262890684, 1, 1, 1] atol = 1e-12
    # three.js warns and changes nothing: static, outside the limits, unknown.
    @test_throws ArgumentError Diff3D.collada_set_joint_value!(asset, "j3", 0)
    @test_throws ArgumentError Diff3D.collada_set_joint_value!(asset, "j1", 100)
    @test_throws ArgumentError Diff3D.collada_set_joint_value!(asset, "zz", 1)
    @test_throws ArgumentError Diff3D.collada_joint_value(asset, "zz")
    @test Diff3D.collada_joint_value(asset, "j1") == 45.0
    @test Diff3D.collada_joint_value(asset, "j3") == 0.0
    # An integer joint index is its decimal string; both translates of Probe
    # have sids containing "7", so both become the joint's motion.
    Diff3D.collada_set_joint_value!(asset, 7, 0.5)
    @test _lm_pose(probe) ≈ [1, 0, -0.9999999999999999, 0, 0.7071067811865475, 0, 0.7071067811865476, 1, 1, 1] atol = 1e-12
    Diff3D.collada_set_joint_value!(asset, "7", -0.25)
    @test Diff3D.collada_joint_value(asset, 7) == -0.25
    @test _lm_pose(probe) ≈ [-0.5, 0, 0.49999999999999994, 0, 0.7071067811865475, 0, 0.7071067811865476, 1, 1, 1] atol = 1e-12
    Diff3D.collada_set_joint_value!(asset, "j2", -1)
    @test _lm_pose(arm) ≈ [0.5, -0.8660254037844387, -0.49999999999999994, 0.2588190451025207, 0, 0,
                           0.9659258262890684, 1, 1, 1] atol = 1e-12
    # The asset's scene holds the driven objects.
    @test base.parent === asset.scene
    # A non-finite value raises and leaves the object as it was.
    @test_throws ArgumentError Diff3D.collada_set_joint_value!(asset, "j1", NaN)
    @test Diff3D.collada_joint_value(asset, "j1") == 45.0
end

@testset "Collada kinematics binding rules match ColladaLoader" begin
    # An empty joint index matches every non-empty sid; the id-less node gets
    # a generated id; of two objects named Dup the last one is driven.
    doc = _lm_kin_doc(_lm_kin_joint("") * "<joint><prismatic><axis>1 0 0</axis><limits><min>-1</min><max>1</max></limits></prismatic></joint>",
                      "<node name=\"Dup\"><translate sid=\"tA\">1 0 0</translate><rotate sid=\"rr\">0 1 0 10</rotate><scale>1 1 1</scale></node>" *
                      "<node id=\"d2\" name=\"Dup\"><translate sid=\"x\">0 0 1</translate></node>",
                      _lm_kin_bind("whatever/tA", "k_inst_axis0"))
    asset = Diff3D.parse_collada(doc)
    @test asset.kinematics.joint_names == ["", "null"]
    Diff3D.collada_set_joint_value!(asset, "", 5)
    first_dup, second_dup = _lm_named(asset.scene, "Dup")
    @test _lm_pose(first_dup) ≈ [1, 0, 0, 0, 0.08715574274765818, 0, 0.9961946980917455, 1, 1, 1] atol = 1e-12
    @test _lm_pose(second_dup) ≈ [0, 0, 0, 0, 0.08715574274765817, 0, 0.9961946980917455, 1, 1, 1] atol = 1e-12
    # querySelector('[id="g1"]') finds a geometry before the node: its
    # transforms are the ones composed.
    doc = _lm_kin_doc(_lm_kin_joint("a"), "<node id=\"g1\" name=\"G\"><translate sid=\"n_a\">0 0 0</translate></node>",
                      _lm_kin_bind("n_a", "x_inst_a_axis");
                      extra="<library_geometries><geometry id=\"g1\" name=\"G\"><rotate sid=\"zz\">1 0 0 90</rotate><translate>0 5 0</translate></geometry></library_geometries>")
    asset = Diff3D.parse_collada(doc)
    Diff3D.collada_set_joint_value!(asset, "a", 3)
    @test _lm_pose(only(_lm_named(asset.scene, "G"))) ≈
          [0, 3.061616997868383e-16, 5, 0.7071067811865475, 0, 0, 0.7071067811865476, 1, 1, 1] atol = 1e-12
    # The first kinematics model in key order ("5" before "km").
    doc = replace(_lm_kin_doc(_lm_kin_joint("a"), "<node id=\"n\" name=\"N\"><rotate sid=\"n_a\">0 0 1 0</rotate></node>",
                              _lm_kin_bind("n_a", "x_inst_a_axis")),
                  "<kinematics_model id=\"km\">" => "<kinematics_model id=\"5\"><technique_common><joint sid=\"a\"><prismatic>" *
                  "<axis>1 0 0</axis><limits><min>-3</min><max>3</max></limits></prismatic></joint></technique_common></kinematics_model><kinematics_model id=\"km\">")
    asset = Diff3D.parse_collada(doc)
    Diff3D.collada_set_joint_value!(asset, "a", 2)
    @test _lm_pose(only(_lm_named(asset.scene, "N"))) ≈ [2, 0, 0, 0, 0, 0, 1, 1, 1, 1] atol = 1e-12
    # A joint with no bind_joint_axis: three.js "Joint a does not exist."
    asset = Diff3D.parse_collada(_lm_kin_doc(_lm_kin_joint("a"), "<node id=\"n\" name=\"N\"/>", ""))
    @test asset.kinematics.joint_names == ["a"]
    @test_throws ArgumentError Diff3D.collada_set_joint_value!(asset, "a", 1)
    # No instance_kinematics_scene: three.js kinematics is {}.
    @test Diff3D.parse_collada(_LM_KIN_HEAD * "<library_kinematics_models><kinematics_model id=\"km\"><technique_common>" *
                               _lm_kin_joint("a") * "</technique_common></kinematics_model></library_kinematics_models>" *
                               "<library_visual_scenes><visual_scene id=\"vs\"/></library_visual_scenes>" *
                               "<scene><instance_visual_scene url=\"#vs\"/></scene></COLLADA>").kinematics === nothing
    @test_throws ArgumentError Diff3D.collada_joint_value(Diff3D.parse_collada(_LM_KIN_HEAD *
        "<library_visual_scenes><visual_scene id=\"vs\"/></library_visual_scenes><scene><instance_visual_scene url=\"#vs\"/></scene></COLLADA>"), "a")
    # NaN limits are not static (three.js: the rotation about (0, 1, NaN) is
    # NaN; Diff3D raises and keeps the pose); a joint without limits is static.
    doc = _lm_kin_doc("<joint sid=\"a\"><revolute><axis>0 1</axis><limits><min>x</min><max>1</max></limits></revolute></joint><joint sid=\"b\"><prismatic/></joint>",
                      "<node id=\"n\" name=\"N\"><rotate sid=\"n_a\">0 1 0 0</rotate></node><node id=\"m\" name=\"M\"><translate sid=\"m_b\">0 0 0</translate></node>",
                      _lm_kin_bind("n_a", "x_inst_a_axis") * _lm_kin_bind("m_b", "x_inst_b_axis"))
    asset = Diff3D.parse_collada(doc)
    @test isnan(asset.kinematics.joints["a"].limits.min) && !asset.kinematics.joints["a"].static
    @test_throws ArgumentError Diff3D.collada_set_joint_value!(asset, "a", 0.5)
    @test _lm_pose(only(_lm_named(asset.scene, "N"))) == [0, 0, 0, 0, 0, 0, 1, 1, 1, 1]
    @test_throws ArgumentError Diff3D.collada_set_joint_value!(asset, "b", 0.5)
    # The sid Chromium's querySelector('[sid="' + t + '"]') matches for each
    # target t: CSS escapes decoded, a final backslash escaping the quote.
    for (t, v) in ("a\\" => "a\"]", "n\\31 _a" => "n1_a", "a\\\"b" => "a\"b", "x\\0y" => "x�y",
                   "x\\d800y" => "x�y", "a\\\nb" => "ab", "a\\62" => "ab", "a\\000062" => "ab",
                   "a\\20 b" => "a b", "a\\ b" => "a b", "a\\\\" => "a\\", "a\tb" => "a\tb")
        @test Diff3D._dae_css_string(t, "target") == v
    end
    for t in ("a\"b", "a\nb", "a\rb")                         # SyntaxError in Chromium
        @test_throws ArgumentError Diff3D._dae_css_string(t, "target")
    end
    doc = _lm_kin_doc(_lm_kin_joint("a"), "<node id=\"n\" name=\"N\"><rotate sid=\"n1_a\">0 0 1 0</rotate></node>",
                      _lm_kin_bind("n\\31 _a", "x_inst_a_axis"))
    @test haskey(Diff3D.parse_collada(doc).kinematics.bindings, "a")
end

@testset "Collada kinematics input three.js throws on raises ArgumentError" begin
    node = "<node id=\"n\" name=\"N\"><rotate sid=\"s\">0 1 0 0</rotate></node>"
    cases = [
        # TypeError: Cannot read properties of null (reading 'childNodes'):
        # the element holding the target has no id (library node, root).
        _lm_kin_doc(_lm_kin_joint("a"), "<node id=\"n\" name=\"L\"/>", _lm_kin_bind("lj", "x_inst_a_");
                    libnodes="<library_nodes><node name=\"L\"><rotate sid=\"lj\">0 1 0 0</rotate></node></library_nodes>"),
        replace(_lm_kin_doc(_lm_kin_joint("a"), "<node id=\"n\" name=\"N\"/>", _lm_kin_bind("rootsid", "x_inst_a_axis")),
                "<asset/>" => "<asset/><library_x sid=\"rootsid\"/>"),
        # TypeError (reading 'zeroPosition'): a bound joint the model does not define.
        _lm_kin_doc("<instance_joint url=\"#nope\" sid=\"g\"/>", node, _lm_kin_bind("s", "x_inst_g_axis")),
        _lm_kin_doc("<joint sid=\"g\"/>", node, _lm_kin_bind("s", "x_inst_g_axis")),
        _lm_kin_doc("<instance_joint url=\"#nope\" sid=\"g\"/>", node, _lm_kin_bind("s", "x_inst_h_axis")),
        # SyntaxError: '[sid="a"b"]' is not a valid selector.
        _lm_kin_doc(_lm_kin_joint("a"), "<node id=\"n\" name=\"N\"/>", _lm_kin_bind("a&quot;b", "x_inst_a_axis")),
        _lm_kin_doc(_lm_kin_joint("a"), "<node id=\"n\" name=\"N\"/>", _lm_kin_bind("a&#10;b", "x_inst_a_axis")),
        # TypeError (reading 'textContent'): limits without max; axis without param.
        _lm_kin_doc("<joint sid=\"a\"><revolute><limits><min>0</min></limits></revolute></joint>", "<node id=\"n\" name=\"N\"/>", ""),
        _lm_kin_doc(_lm_kin_joint("a"), "<node id=\"n\" name=\"N\"/>", "<bind_joint_axis target=\"n/x\"><axis/></bind_joint_axis>"),
        # TypeError (reading 'split'): attachment_full without joint, at any
        # depth; bind_joint_axis without target.
        _lm_kin_doc(_lm_kin_joint("a") * "<link><attachment_full><link/></attachment_full></link>", "<node id=\"n\" name=\"N\"/>", ""),
        _lm_kin_doc(_lm_kin_joint("a") * "<link><attachment_full joint=\"a\"><link><attachment_full/></link></attachment_full></link>",
                    "<node id=\"n\" name=\"N\"/>", ""),
        _lm_kin_doc(_lm_kin_joint("a"), "<node id=\"n\" name=\"N\"/>", "<bind_joint_axis><axis><param>x</param></axis></bind_joint_axis>"),
        # TypeError (reading 'substring'): instance_kinematics_scene without url.
        replace(_lm_kin_doc(_lm_kin_joint("a"), "<node id=\"n\" name=\"N\"/>", ""),
                "<instance_kinematics_scene url=\"#ks\">" => "<instance_kinematics_scene>"),
        # Links nested past the XML depth limit.
        _lm_kin_doc(_lm_kin_joint("a") * "<link><attachment_full joint=\"a\">"^400 * "</attachment_full></link>"^400,
                    "<node id=\"n\" name=\"N\"/>", ""),
    ]
    for doc in cases
        @test_throws ArgumentError Diff3D.parse_collada(doc)
    end
    @test_throws ArgumentError Diff3D.collada_set_joint_value!(Diff3D.parse_collada(_LM_KIN_DAE), "j1", Inf)
    # A mutation fuzz over the kinematics document, driving every joint that loads.
    drive(bytes) = begin
        asset = Diff3D.parse_collada(String(copy(bytes)))
        asset.kinematics === nothing && return nothing
        for name in asset.kinematics.joint_names, v in (-1.0, 0.5, 30.0)
            try
                Diff3D.collada_set_joint_value!(asset, name, v)
                Diff3D.collada_joint_value(asset, name) == v || error("joint value not kept")
            catch err
                err isa ArgumentError || rethrow()
            end
        end
    end
    @test _lm_fuzz(drive, [Vector{UInt8}(_LM_KIN_DAE)], 1500, 20261129)
end

@testset "Collada kinematics setup is linear in the document" begin
    function kin_doc(n)
        joints = join("<joint sid=\"j$k\"><revolute><axis>0 0 1</axis><limits><min>-90</min><max>90</max></limits></revolute></joint>" for k in 1:n)
        nodes = join("<node id=\"n$k\" name=\"N$k\"><translate sid=\"t\">$k 0 0</translate><rotate sid=\"n$(k)_j$(k)_axis0\">0 0 1 0</rotate></node>" for k in 1:n)
        binds = join(_lm_kin_bind("n$k/n$(k)_j$(k)_axis0", "kscene_kmodel0_inst_j$(k)_axis0") for k in 1:n)
        return _lm_kin_doc(joints, nodes, binds)
    end
    small = kin_doc(200)
    large = kin_doc(1600)
    asset = Diff3D.parse_collada(large)
    @test length(asset.kinematics.bindings) == 1600
    Diff3D.collada_set_joint_value!(asset, "j1600", 90)
    @test _lm_pose(only(_lm_named(asset.scene, "N1600")))[1:3] ≈ [1600, 0, 0]
    # 8 times the joints cost about 8 times the allocations of the small
    # document (a joint, a binding and a transform list each), not 64.
    @test _lm_allocations(Diff3D.parse_collada, large) < 10 * _lm_allocations(Diff3D.parse_collada, small)
end
