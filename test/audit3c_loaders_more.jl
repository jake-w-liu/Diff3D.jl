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

# ---- 3MF beam lattices ----
# Oracle: three.js r186 examples/jsm/loaders/3MFLoader.js (ThreeMFLoader.parse
# with its fflate) in the same headless Chromium, on the zips built below.
# three.js stores positions, normals and uvs as Float32Array, so the numbers
# below are float32 values and are compared to within float32 rounding.

_lm_le16(x) = UInt8[x & 0xff, (x >> 8) & 0xff]
_lm_le32(x) = UInt8[x & 0xff, (x >> 8) & 0xff, (x >> 16) & 0xff, (x >> 24) & 0xff]

# A zip archive of stored entries (APPNOTE 4.3: local headers, central
# directory, end of central directory record).
function _lm_zip(entries)
    out = UInt8[]
    central = UInt8[]
    for (name, contents) in entries
        data = Vector{UInt8}(contents)
        offset = length(out)
        fn = Vector{UInt8}(name)
        common = vcat(_lm_le16(20), _lm_le16(0x0800), _lm_le16(0), _lm_le16(0), _lm_le16(0),
                      _lm_le32(Diff3D._crc32(data)), _lm_le32(length(data)), _lm_le32(length(data)),
                      _lm_le16(length(fn)), _lm_le16(0))
        append!(out, _lm_le32(0x04034b50), common, fn, data)
        append!(central, _lm_le32(0x02014b50), _lm_le16(20), common, _lm_le16(0), _lm_le16(0),
                _lm_le16(0), _lm_le32(0), _lm_le32(offset), fn)
    end
    cd = length(out)
    append!(out, central)
    append!(out, _lm_le32(0x06054b50), _lm_le16(0), _lm_le16(0), _lm_le16(length(entries)),
            _lm_le16(length(entries)), _lm_le32(length(central)), _lm_le32(cd), _lm_le16(0))
    return out
end

const _LM_RELS = """<?xml version="1.0" encoding="UTF-8"?>
<Relationships xmlns="http://schemas.openxmlformats.org/package/2006/relationships"><Relationship Target="/3D/3dmodel.model" Id="rel0" Type="http://schemas.microsoft.com/3dmanufacturing/2013/01/3dmodel"/></Relationships>"""
const _LM_BL = "http://schemas.microsoft.com/3dmanufacturing/beamlattice/2017/02"
const _LM_BB = "http://schemas.microsoft.com/3dmanufacturing/beamlattice/balls/2020/07"

_lm_3mf_model(resources, build) = """<?xml version="1.0" encoding="UTF-8"?>
<model unit="millimeter" xmlns="http://schemas.microsoft.com/3dmanufacturing/core/2015/02" xmlns:b="$_LM_BL" xmlns:b2="$_LM_BB">
 <resources>$resources</resources>
 <build>$build</build>
</model>"""
_lm_3mf(model) = _lm_zip([("_rels/.rels", _LM_RELS), ("3D/3dmodel.model", model)])

_lm_vertices(vs) = "<vertices>" * join("<vertex x=\"$(v[1])\" y=\"$(v[2])\" z=\"$(v[3])\"/>" for v in vs) * "</vertices>"
_lm_beams(bs) = "<b:beams>" * join("<b:beam v1=\"$(b[1])\" v2=\"$(b[2])\" $(length(b) > 2 ? b[3] : "")/>" for b in bs) * "</b:beams>"
const _LM_LATTICE_VERTICES = [(0, 0, 0), (10, 0, 0), (10, 10, 0), (0, 10, 5), (0, -10, 0), (0, 0, 0.1)]
const _LM_LV = _lm_vertices(_LM_LATTICE_VERTICES)
_lm_lattice_object(id, name, lattice_attrs, beams, extra=""; triangles="") =
    "<object id=\"$id\" type=\"model\" name=\"$name\"><mesh>$_LM_LV$triangles" *
    "<b:beamlattice $lattice_attrs>$(_lm_beams(beams))$extra</b:beamlattice></mesh></object>"
_lm_obj(id, body; name="o") = "<object id=\"$id\" type=\"model\" name=\"$name\"><mesh>$_LM_LV$body</mesh></object>"
_lm_lat(attrs, inner) = "<b:beamlattice $attrs>$inner</b:beamlattice>"
_lm_one(body) = _lm_3mf_model(_lm_obj(1, body), "<item objectid=\"1\"/>")

const _LM_TMF_MODELS = Dict(
    # sphere caps with minlength (beam 0-5 is 0.1 long and skipped), ballmode
    # "mixed" with explicit balls, a beam along -y (the antiparallel branch of
    # setFromUnitVectors); butt caps with ballmode "all" and a zero top radius;
    # a lattice in a prefix it declares itself after a beamlattice of another
    # namespace, whose unprefixed ballmode is not the balls extension's.
    "lattice" => _lm_3mf_model(
        _lm_lattice_object(1, "spheres", "radius=\"1\" minlength=\"0.5\" b2:ballmode=\"mixed\" b2:ballradius=\"1.5\"",
            [(0, 1), (1, 2, "r1=\"0.5\" r2=\"0.25\""), (2, 3, "r1=\"0.8\""), (0, 4), (0, 5)],
            "<b2:balls><b2:ball vindex=\"3\" r=\"2\"/><b2:ball vindex=\"5\"/></b2:balls>";
            triangles="<triangles><triangle v1=\"0\" v2=\"1\" v3=\"2\"/></triangles>") *
        _lm_lattice_object(2, "butt", "radius=\"0.5\" cap=\"butt\" b2:ballmode=\"all\" b2:ballradius=\"0.3\"",
            [(0, 1, "r1=\"1\" r2=\"0\""), (1, 2)]) *
        "<object id=\"3\" type=\"model\"><mesh>$_LM_LV" *
        "<x:beamlattice xmlns:x=\"urn:not-a-lattice\" radius=\"9\"><x:beams><x:beam v1=\"0\" v2=\"2\"/></x:beams></x:beamlattice>" *
        "<q:beamlattice xmlns:q=\"$_LM_BL\" radius=\"0.2\" ballmode=\"all\" ballradius=\"4\"><q:beams><q:beam v1=\"0\" v2=\"3\"/></q:beams></q:beamlattice></mesh></object>",
        "<item objectid=\"1\"/><item objectid=\"2\" transform=\"1 0 0 0 1 0 0 0 1 0 0 20\"/><item objectid=\"3\"/>"),
    # parseInt(…, 10) reads "1.9" as 1 and "0x2" as 0; a negative and a zero radius
    "parse" => _lm_one(_lm_lat("radius=\"0.5\"", _lm_beams([("1.9", "0x2"), (2, 3, "r1=\"-1\" r2=\"0.75\""), (3, 4, "r1=\"0\"")]))),
    # every beam shorter than minlength: only the explicit ball is built
    "minlength" => _lm_one(_lm_lat("radius=\"1\" minlength=\"100\" b2:ballradius=\"0.5\"",
                                   _lm_beams([(0, 1), (1, 2)]) * "<b2:balls><b2:ball vindex=\"2\"/></b2:balls>")),
    # ballmode / ballradius in prefixes the lattice element declares; a ball
    # radius below a cap sphere's (Math.max keeps the larger); clipping only warns
    "ns" => _lm_one("<c:beamlattice xmlns:c=\"$_LM_BL\" xmlns:z=\"$_LM_BB\" radius=\"0.3\" cap=\"hemisphere\" z:ballmode=\"all\" z:ballradius=\"0.1\" clippingmode=\"inside\">" *
                    "<c:beams><c:beam v1=\"0\" v2=\"2\"/><c:beam v1=\"2\" v2=\"3\" r1=\"0.6\"/></c:beams>" *
                    "<z:balls><z:ball vindex=\"0\" r=\"0.05\"/><z:ball vindex=\"4\" r=\"0.7\"/></z:balls></c:beamlattice>"),
    # an object without an id is the object "undefined"
    "noid" => _lm_3mf_model("<object type=\"model\" name=\"anon\"><mesh>$_LM_LV<triangles><triangle v1=\"0\" v2=\"1\" v3=\"2\"/></triangles></mesh></object>",
                            "<item objectid=\"undefined\"/>"),
    # a build item and a component without objectid refer to the object "null"
    "nullid" => _lm_3mf_model(_lm_obj("null", "<triangles><triangle v1=\"0\" v2=\"1\" v3=\"2\"/></triangles>"; name="n") *
                              "<object id=\"7\" type=\"model\" name=\"c\"><components><component/></components></object>",
                              "<item/><item objectid=\"7\"/>"),
)

# three.js: children names; per mesh (traversal order) name, flatShading,
# vertex and index counts, sum(index[k] * (k % 7 + 1)) over the 0-based index,
# sums of |position|, |normal| and |uv| components, the world translation, and
# the position, normal and uv of sample vertices.
const _LM_TRI = (name="", flat=true, nv=6, nidx=3, ck=8, abs_pos=55.100000001490116, abs_nrm=0.0, abs_uv=0.0, t=[0, 0, 0],
                 sample=[0, 3, 5], p=[[0.0, 0.0, 0.0], [0.0, 10.0, 5.0], [0.0, 0.0, 0.10000000149011612]], n=nothing, uv=nothing)
const _LM_TMF_ORACLE = Dict(
    "lattice" => (children=["spheres", "butt", ""], meshes=[
        merge(_LM_TRI, (name="spheres",)),
        (name="spheres", flat=false, nv=450, nidx=1632, ck=1528135, abs_pos=4644.581972524524, abs_nrm=586.2554586976767, abs_uv=450.7500008046627, t=[0, 0, 0], sample=[0, 17, 225, 449], p=[[10.0, 1.1102230246251565e-15, 1.0], [8.881784197001252e-16, -8.65293654108123e-16, 1.0], [9.199999809265137, 10.0, 0.0], [0.0, -1.5, 0.10000000149011612]], n=[[0.0, 0.0, 1.0], [-5.438524531099133e-32, 2.4492937051703357e-16, 1.0], [-1.0, 6.123234262925839e-17, 0.0], [0.0, -1.0, 0.0]], uv=[[0.0, 1.0], [1.0, 0.0], [0.0, 0.5], [0.9375, 0.0]]),
        (name="butt", flat=false, nv=276, nidx=864, ck=546232, abs_pos=2839.0279461741447, abs_nrm=342.3938434571028, abs_uv=277.8750007599592, t=[0, 0, 20], sample=[0, 17, 138, 275], p=[[10.0, 1.1102230246251565e-15, 0.0], [8.881784197001252e-16, -8.65293654108123e-16, 1.0], [2.7554552528805052e-17, -0.25980761647224426, -0.15000000596046448], [10.0, 9.699999809265137, 0.0]], n=[[0.09950371831655502, 2.209426382217106e-17, 0.9950371980667114], [0.09950371831655502, 2.6580809739214163e-16, 0.9950371980667114], [9.184850732644269e-17, -0.8660253882408142, -0.5], [0.0, -1.0, 0.0]], uv=[[0.0, 1.0], [1.0, 0.0], [0.75, 0.1666666716337204], [0.9375, 0.0]]),
        (name="", flat=false, nv=144, nidx=528, ck=155881, abs_pos=1104.4072165517011, abs_nrm=190.0169221162796, abs_uv=144.2500002682209, t=[0, 0, 0], sample=[0, 17, 72, 143], p=[[0.0, 9.91055679321289, 5.178885459899902], [-4.8985870794684264e-17, -0.08944268524646759, 0.17888545989990234], [0.0, -0.20000000298023224, 0.0], [0.0, 9.800000190734863, 5.0]], n=[[0.0, -0.4472135901451111, 0.8944271802902222], [-2.4492937051703357e-16, -0.4472135901451111, 0.8944271802902222], [0.0, -1.0, 0.0], [0.0, -1.0, 0.0]], uv=[[0.0, 1.0], [1.0, 0.0], [-0.0625, 0.0], [0.9375, 0.0]])]),
    "parse" => (children=["o"], meshes=[
        (name="o", flat=false, nv=369, nidx=1272, ck=1016432, abs_pos=4199.412276119997, abs_nrm=319.70156428567134, abs_uv=369.62500067055225, t=[0, 0, 0], sample=[0, 17, 184, 368], p=[[8.881784197001252e-16, 1.1102230246251565e-15, 0.5], [10.0, -1.2326876834138937e-15, 0.5], [10.0, 10.0, 0.0], [0.0, -10.0, 0.0]], n=[[0.0, 0.0, 1.0], [-5.438524531099133e-32, -2.4492937051703357e-16, 1.0], [0.0, 0.0, 0.0], [0.0, 0.0, 0.0]], uv=[[0.0, 1.0], [1.0, 0.0], [0.5625, 1.0], [0.9375, 0.0]])]),
    "minlength" => (children=["o"], meshes=[
        (name="o", flat=false, nv=63, nidx=240, ck=29698, abs_pos=1267.1439417600632, abs_nrm=82.36037850379944, abs_uv=63.12500013411045, t=[0, 0, 0], sample=[0, 17, 31, 62], p=[[10.0, 10.5, 0.0], [9.75, 10.433012962341309, -6.123234262925839e-17], [10.5, 10.0, 6.123234262925839e-17], [10.0, 9.5, 0.0]], n=[[0.0, 1.0, 0.0], [-0.5, 0.8660253882408142, -1.2246468525851679e-16], [1.0, 6.123234262925839e-17, 1.2246468525851679e-16], [0.0, -1.0, 0.0]], uv=[[0.0625, 1.0], [1.0, 0.8333333134651184], [0.5, 0.5], [0.9375, 0.0]])]),
    "ns" => (children=["o"], meshes=[
        (name="o", flat=false, nv=288, nidx=1056, ck=627138, abs_pos=3414.8177762108216, abs_nrm=382.464082300663, abs_uv=288.5000005364418, t=[0, 0, 0], sample=[0, 17, 144, 287], p=[[10.0, 10.0, 0.30000001192092896], [1.2776579794149256e-09, 1.2776588675933453e-09, 0.30000001192092896], [9.699999809265137, 9.480384826660156, 0.0], [0.0, -10.699999809265137, 0.0]], n=[[0.0, 0.0, 1.0], [-1.7319122530342089e-16, 1.7319122530342089e-16, 1.0], [-0.5, -0.8660253882408142, 0.0], [0.0, -1.0, 0.0]], uv=[[0.0, 1.0], [1.0, 0.0], [0.0, 0.1666666716337204], [0.9375, 0.0]])]),
    "noid" => (children=["anon"], meshes=[merge(_LM_TRI, (name="anon",))]),
    "nullid" => (children=["n", "c"], meshes=[merge(_LM_TRI, (name="n",)), merge(_LM_TRI, (name="n",))]),
)

function _lm_meshes(root)
    out = Any[]
    Diff3D.traverse(root, o -> o isa Diff3D.Mesh && push!(out, o))
    return out
end

# float32 rounding of the three.js buffers: within 2^-22 of the magnitude,
# with a floor of 16 for components that are zero up to rounding.
_lm_f32(a, b) = abs(a - b) <= 2.0^-22 * max(abs(b), 16.0)

@testset "3MF beam lattices match ThreeMFLoader" begin
    for (name, want) in _LM_TMF_ORACLE
        group = Diff3D.parse_3mf(_lm_3mf(_LM_TMF_MODELS[name]))
        @test [c.name for c in group.children] == want.children
        meshes = _lm_meshes(group)
        @test length(meshes) == length(want.meshes)
        for (mesh, w) in zip(meshes, want.meshes)
            geo = mesh.geometry
            nv = geo.n_vertices
            idx = geo.indices[1:3geo.n_faces] .- 1
            @test (mesh.name, mesh.flat_shading, nv, length(idx)) == (w.name, w.flat, w.nv, w.nidx)
            @test sum(idx[k] * ((k - 1) % 7 + 1) for k in eachindex(idx)) == w.ck
            @test isapprox(sum(abs, geo.positions[1:3nv]), w.abs_pos; rtol=1e-6)
            @test mesh.material isa Diff3D.MeshPhongMaterial
            @test collect(Diff3D.compute_world_matrix(mesh).e[13:15]) == w.t
            for (s, p) in zip(w.sample, w.p)
                @test all(_lm_f32.(geo.positions[3s+1:3s+3], p))
            end
            w.n === nothing && continue
            @test isapprox(sum(abs, geo.normals[1:3nv]), w.abs_nrm; rtol=1e-6)
            @test isapprox(sum(abs, geo.uvs[1:2nv]), w.abs_uv; rtol=1e-6)
            for (s, n, uv) in zip(w.sample, w.n, w.uv)
                @test all(_lm_f32.(geo.normals[3s+1:3s+3], n))
                @test all(_lm_f32.(geo.uvs[2s+1:2s+2], uv))
            end
        end
    end
    # Placed clones share the lattice geometry.
    g = Diff3D.parse_3mf(_lm_3mf(_lm_3mf_model(_lm_obj(1, _lm_lat("radius=\"1\"", _lm_beams([(0, 1)]))),
                                               "<item objectid=\"1\"/><item objectid=\"1\"/>")))
    @test g.children[1].children[1].geometry === g.children[2].children[1].geometry
end

@testset "3MF beam lattice input three.js throws on raises ArgumentError" begin
    cases = [
        # TypeError (reading 'index'): mergeGeometries([])
        "has no beam or ball" => _lm_one(_lm_lat("radius=\"1\"", "<b:beams/>")),
        "has no beam or ball" => _lm_one(_lm_lat("radius=\"1\" minlength=\"50\"", _lm_beams([(0, 1)]))),
        # TypeError (reading 'isVector3'): a vertex index past the list
        "beam 0 refers to vertex 6 of 6" => _lm_one(_lm_lat("radius=\"1\"", _lm_beams([(0, 6)]))),
        "beam 0 refers to vertex NaN" => _lm_one(_lm_lat("radius=\"1\"", "<b:beams><b:beam v2=\"1\"/></b:beams>")),
        "ball 0 refers to vertex -1" => _lm_one(_lm_lat("radius=\"1\"", "<b2:balls><b2:ball vindex=\"-1\"/></b2:balls>")),
        # TypeError (reading 'clone'): a build item without objectid and no object "null"
        "refers to object null" => _lm_3mf_model(_lm_obj(1, ""), "<item/>"),
        # NaN geometry in three.js: no radius, an empty r2, a ball without a
        # ballradius, a kept zero-length beam
        "beam 0 has a radius that is not a finite number" => _lm_one(_lm_lat("", _lm_beams([(0, 1)]))),
        "beam 0 has a radius that is not a finite number" => _lm_one(_lm_lat("radius=\"1\"", _lm_beams([(0, 1, "r2=\"\"")]))),
        "sphere at vertex 1 has a radius" => _lm_one(_lm_lat("radius=\"1\" cap=\"butt\"", _lm_beams([(0, 1)]) * "<b2:balls><b2:ball vindex=\"1\"/></b2:balls>")),
        "beam 0 has length 0" => _lm_one(_lm_lat("radius=\"1\"", _lm_beams([(0, 0)]))),
        # Vertices past floatmax(Float32) are Infinity in meshData.vertices, a
        # Float32Array (3MFLoader.js:554): three.js builds 144 vertices with
        # Infinity and NaN positions for both lattices (checked in Chromium).
        "beam 0 has length NaN" => _lm_3mf_model(
            "<object id=\"1\" type=\"model\"><mesh>" * _lm_vertices([("1e308", 0, 0), ("1e308", 1, 0)]) *
            _lm_lat("radius=\"1\"", _lm_beams([(0, 1)])) * "</mesh></object>", "<item objectid=\"1\"/>"),
        "beam 0 has length NaN" => _lm_3mf_model(
            "<object id=\"1\" type=\"model\"><mesh>" * _lm_vertices([("1e308", 0, 0), ("1.5e308", 0, 0)]) *
            _lm_lat("radius=\"1\"", _lm_beams([(0, 1)])) * "</mesh></object>", "<item objectid=\"1\"/>"),
        # an absurd size: 161320 closed beams of 52 vertices each, refused
        # before the buffers are allocated
        "more than 8388608 vertices" => _lm_one(_lm_lat("radius=\"1\" cap=\"butt\"", "<b:beams>" * "<b:beam v1=\"0\" v2=\"1\"/>"^161320 * "</b:beams>")),
    ]
    for (message, model) in cases
        @test_throws message Diff3D.parse_3mf(_lm_3mf(model))
        @test_throws ArgumentError Diff3D.parse_3mf(_lm_3mf(model))
    end
    # One beam fewer than the budget allows builds.
    @test only(_lm_meshes(Diff3D.parse_3mf(_lm_3mf(_lm_one(_lm_lat("radius=\"1\" cap=\"butt\"",
        "<b:beams>" * "<b:beam v1=\"0\" v2=\"1\"/>"^161319 * "</b:beams>")))))).geometry.n_vertices == 161319 * 52
    # A mutation fuzz over the lattice models (mutating the XML inside the zip).
    seeds = [Vector{UInt8}(_LM_TMF_MODELS[k]) for k in ("lattice", "ns", "parse", "nullid")]
    @test _lm_fuzz(b -> Diff3D.parse_3mf(_lm_3mf(copy(b))), seeds, 1500, 20261130)
end

@testset "3MF beam lattice building is linear in the lattice" begin
    function grid(n)
        v = join("<vertex x=\"$i\" y=\"$j\" z=\"0\"/>" for j in 0:n-1 for i in 0:n-1)
        beams = join("<b:beam v1=\"$(j*n+i)\" v2=\"$(j*n+i+1)\"/>" for j in 0:n-1 for i in 0:n-2)
        return _lm_3mf(_lm_3mf_model("<object id=\"1\" type=\"model\"><mesh><vertices>$v</vertices>" *
                                     _lm_lat("radius=\"0.1\"", "<b:beams>$beams</b:beams>") * "</mesh></object>",
                                     "<item objectid=\"1\"/>"))
    end
    small, large = grid(20), grid(64)
    geo = only(_lm_meshes(Diff3D.parse_3mf(large))).geometry
    @test geo.n_vertices == 64 * 63 * 18 + 64 * 64 * 63
    # Ten times the beams: the same handful of buffers, not an allocation per
    # beam or vertex.
    @test _lm_allocations(Diff3D.parse_3mf, large) < 2 * _lm_allocations(Diff3D.parse_3mf, small)
end

# ---- KMZ ----
# Oracle: three.js r186 examples/jsm/loaders/KMZLoader.js (with ColladaLoader,
# TGALoader and fflate) in the same headless Chromium, on the archives built
# below; textures were read once their images had loaded.

function _lm_png(w, h, rgb)
    mktempdir() do dir
        file = joinpath(dir, "i.png")
        img = zeros(Float64, h, w, 3)
        for c in 1:3
            img[:, :, c] .= rgb[c]
        end
        Diff3D.save_png(file, img)
        return read(file)
    end
end

# An uncompressed true-colour TGA (type 2, 24 bits, bottom-up rows of BGR).
_lm_tga(w, h, bgr) = vcat(UInt8[0, 0, 2, 0, 0, 0, 0, 0, 0, 0, 0, 0, w, 0, h, 0, 24, 0],
                          repeat(UInt8[bgr...], w * h))

const _LM_DAE_TEX = """<?xml version="1.0"?>
<COLLADA xmlns="http://www.collada.org/2005/11/COLLADASchema" version="1.4.1">
<asset><unit meter="0.5"/><up_axis>Z_UP</up_axis></asset>
<library_images><image id="imgA"><init_from>tex/a.png</init_from></image><image id="img5"><init_from>5</init_from></image><image id="imgT"><init_from>t.tga</init_from></image></library_images>
<library_effects>
<effect id="fx"><profile_COMMON><newparam sid="surf"><surface type="2D"><init_from>imgA</init_from></surface></newparam><newparam sid="samp"><sampler2D><source>surf</source></sampler2D></newparam><technique sid="common"><lambert><diffuse><texture texture="samp" texcoord="UV"/></diffuse></lambert></technique></profile_COMMON></effect>
<effect id="fx5"><profile_COMMON><technique sid="common"><phong><diffuse><texture texture="img5" texcoord="UV"/></diffuse></phong></technique></profile_COMMON></effect>
<effect id="fxT"><profile_COMMON><technique sid="common"><phong><diffuse><texture texture="imgT" texcoord="UV"/></diffuse></phong></technique></profile_COMMON></effect>
</library_effects>
<library_materials><material id="m" name="m"><instance_effect url="#fx"/></material><material id="m5"><instance_effect url="#fx5"/></material><material id="mT"><instance_effect url="#fxT"/></material></library_materials>
<library_geometries><geometry id="g"><mesh>
<source id="p"><float_array id="pa" count="9">0 0 0 1 0 0 0 1 0</float_array><technique_common><accessor source="#pa" count="3" stride="3"><param name="X" type="float"/><param name="Y" type="float"/><param name="Z" type="float"/></accessor></technique_common></source>
<vertices id="v"><input semantic="POSITION" source="#p"/></vertices>
<triangles material="mat" count="1"><input semantic="VERTEX" source="#v" offset="0"/><p>0 1 2</p></triangles>
</mesh></geometry></library_geometries>
<library_visual_scenes><visual_scene id="vs">
<node id="n" name="tri"><translate>1 2 3</translate><instance_geometry url="#g"><bind_material><technique_common><instance_material symbol="mat" target="#m"/></technique_common></bind_material></instance_geometry></node>
<node id="n5" name="tri5"><instance_geometry url="#g"><bind_material><technique_common><instance_material symbol="mat" target="#m5"/></technique_common></bind_material></instance_geometry></node>
<node id="nT" name="triT"><instance_geometry url="#g"><bind_material><technique_common><instance_material symbol="mat" target="#mT"/></technique_common></bind_material></instance_geometry></node>
</visual_scene></library_visual_scenes>
<scene><instance_visual_scene url="#vs"/></scene>
</COLLADA>"""
const _LM_DAE_PLAIN = replace(_LM_DAE_TEX, r"<library_images>.*</library_materials>"s => "",
                              r"<bind_material>.*?</bind_material>" => "")

_lm_kml(placemark) = """<?xml version="1.0" encoding="UTF-8"?>
<kml xmlns="http://www.opengis.net/kml/2.2"><Document><name>d</name>$placemark</Document></kml>"""
_lm_kml_href(href) = _lm_kml("<Placemark><name>p</name><Model><Location/><Link><href>$href</href></Link></Model></Placemark>")

function _lm_kmz_fixtures()
    tex = [("models/tex/a.png", _lm_png(2, 1, (1, 0, 0))), ("other/tex/a.png", _lm_png(1, 3, (0, 1, 0))),
           ("x5", _lm_png(4, 1, (0, 0, 1))), ("5", _lm_png(1, 4, (1, 1, 0))), ("models/t.tga", _lm_tga(3, 2, (0, 0, 255)))]
    plain = Vector{UInt8}(_LM_DAE_PLAIN)
    bom = vcat(UInt8[0xef, 0xbb, 0xbf], plain)
    return Dict(
        # textures found by suffix, the first in key order (the integer-like
        # name "5" before "x5", models/ before other/), a TGA by extension
        "basic" => _lm_zip([("doc.kml", _lm_kml_href("models/m.dae")), ("models/m.dae", _LM_DAE_TEX), tex...]),
        # no doc.kml: the first entry whose extension is dae, in any case
        # ("dae" has no dot, so all of it is the extension)
        "nokml" => _lm_zip([("readme.txt", "x"), ("dae", plain), ("a/Model.DAE", replace(_LM_DAE_PLAIN, "\"tri\"" => "\"upper\"")), ("b.dae", plain)]),
        "nokml_upper" => _lm_zip([("readme.txt", "x"), ("a/Model.DAE", replace(_LM_DAE_PLAIN, "\"tri\"" => "\"upper\"")), ("b.dae", plain)]),
        # the first href below Link below Model below Placemark, any prefix,
        # CDATA in its text; a byte order mark before the model
        "nested" => _lm_zip([("doc.kml", "<?xml version=\"1.0\"?><k:kml xmlns:k=\"http://www.opengis.net/kml/2.2\"><k:Document>" *
                               "<k:Link><k:href>wrong.dae</k:href></k:Link><k:Model><k:Link><k:href>wrong.dae</k:href></k:Link></k:Model>" *
                               "<k:Placemark><k:Model><k:x><k:Link><k:y><k:href>m<![CDATA[.d]]>ae</k:href></k:y></k:Link></k:x></k:Model></k:Placemark>" *
                               "</k:Document></k:kml>"),
                             ("wrong.dae", "not xml"), ("m.dae", bom)]),
        # no Placemark Model Link href (type selectors are case-sensitive in
        # XML), no dae: an empty Group
        "nohref" => _lm_zip([("doc.kml", _lm_kml("<Model><Link><href>m.dae</href></Link></Model>")), ("m.dae", plain)]),
        "case" => _lm_zip([("doc.kml", _lm_kml("<placemark><Model><Link><href>m.dae</href></Link></Model></placemark>")), ("m.dae", plain)]),
        "nodae" => _lm_zip([("readme.txt", "x"), ("m.dae.txt", plain)]),
        # an href naming no entry (its whitespace is kept), or a model that
        # decodes to "": an empty Scene
        "missing" => _lm_zip([("doc.kml", _lm_kml_href(" m.dae")), ("m.dae", plain)]),
        "bomonly" => _lm_zip([("doc.kml", _lm_kml_href("m.dae")), ("m.dae", UInt8[0xef, 0xbb, 0xbf])]),
    )
end

# three.js: scene type, then per object in traversal order its type, name
# (nothing where three.js leaves it undefined) and, for meshes, the material
# type and the texture's width, height and first pixel (RGB bytes).
const _LM_KMZ_SCENE = [("Group", nothing, nothing),
                       ("Mesh", "tri", ("MeshLambertMaterial", 2, 1, [255, 0, 0])),
                       ("Mesh", "tri5", ("MeshPhongMaterial", 1, 4, [255, 255, 0])),
                       ("Mesh", "triT", ("MeshPhongMaterial", 3, 2, [255, 0, 0]))]
_lm_untextured(name1) = [("Group", nothing, nothing), ("Mesh", name1, ("MeshBasicMaterial",)),
                         ("Mesh", "tri5", ("MeshBasicMaterial",)), ("Mesh", "triT", ("MeshBasicMaterial",))]
const _LM_KMZ_ORACLE = Dict(
    "basic" => ("Group", _LM_KMZ_SCENE),
    "nokml" => ("Group", _lm_untextured("tri")),
    "nokml_upper" => ("Group", _lm_untextured("upper")),
    "nested" => ("Group", _lm_untextured("tri")),
    "nohref" => ("Group", [("Group", "", nothing)]),
    "case" => ("Group", [("Group", "", nothing)]),
    "nodae" => ("Group", [("Group", "", nothing)]),
    "missing" => ("Scene", [("Scene", "", nothing)]),
    "bomonly" => ("Scene", [("Scene", "", nothing)]),
)
# three.js matrixWorld of "tri": unit meter 0.5, Z_UP, translate 1 2 3.
const _LM_KMZ_TRI_WORLD = [0.5, 0, 0, 0, 0, 1.1102230246251565e-16, -0.5, 0, 0, 0.5, 1.1102230246251565e-16, 0,
                           0.5, 1.5000000000000002, -0.9999999999999997, 1]

@testset "KMZ archives load as KMZLoader loads them" begin
    fixtures = _lm_kmz_fixtures()
    for (name, (scene_type, want)) in _LM_KMZ_ORACLE
        asset = Diff3D.parse_kmz(fixtures[name])
        @test asset isa Diff3D.ColladaAsset
        @test string(nameof(typeof(asset.scene))) == scene_type
        objs = Any[]
        Diff3D.traverse(asset.scene, o -> push!(objs, o))
        @test length(objs) == length(want)
        for (o, (type, oname, mesh)) in zip(objs, want)
            @test string(nameof(typeof(o))) == type
            oname === nothing || @test o.name == oname
            mesh === nothing && continue
            @test string(nameof(typeof(o.material))) == mesh[1]
            if length(mesh) == 1
                @test o.material.map === nothing
            else
                img = o.material.map.data
                @test (size(img, 2), size(img, 1)) == (mesh[2], mesh[3])
                @test round.(Int, 255 .* img[1, 1, 1:3]) == mesh[4]
            end
        end
        if name == "basic"
            @test collect(Diff3D.compute_world_matrix(objs[2]).e) ≈ _LM_KMZ_TRI_WORLD atol = 1e-15
        end
    end
    # load_kmz and KMZLoader read the file.
    mktempdir() do dir
        file = joinpath(dir, "a.kmz")
        write(file, fixtures["basic"])
        @test [c.name for c in Diff3D.KMZLoader(file).scene.children] == ["tri", "tri5", "triT"]
        @test [c.name for c in Diff3D.load_kmz(file).scene.children] == ["tri", "tri5", "triT"]
    end
    # findFile: the first name in key order ending with the URL, against a
    # direct scan, on names sharing suffixes.
    rng = _LMRng(UInt64(7))
    names = unique([String(rand_chars) for rand_chars in
                    ([_lm_rand(rng, collect("ab/1.")) for _ in 1:_lm_rand(rng, 0:6)] for _ in 1:400)])
    order = Diff3D._js_key_order(names)
    index = Diff3D._KMZIndex(order)
    for url in vcat(["", "a", "1", "/", ".a"], names[1:50])
        scan = isempty(url) ? findfirst(isempty, order) : findfirst(n -> endswith(n, url), order)
        @test Diff3D._kmz_find(index, url) == (scan === nothing ? nothing : order[scan])
    end
end

@testset "KMZ input three.js throws on raises ArgumentError" begin
    plain = Vector{UInt8}(_LM_DAE_PLAIN)
    basic = _lm_kmz_fixtures()["basic"]
    cases = [
        # TypeError: Failed to execute 'decode' on 'TextDecoder'
        "an Object.prototype key" => _lm_zip([("doc.kml", _lm_kml_href("constructor")), ("m.dae", plain)]),
        "an Object.prototype key" => _lm_zip([("doc.kml", _lm_kml_href("__proto__")), ("m.dae", plain)]),
        # unzipSync makes an entry named __proto__ the result's prototype
        # (three.js then looks names up through it); refused
        "named __proto__" => _lm_zip([("__proto__", "x"), ("m.dae", plain)]),
        # ColladaLoader.parse returns null (a parsererror document)
        "is not closed" => _lm_zip([("doc.kml", _lm_kml_href("m.dae")), ("m.dae", "<COLLADA><asset/>")]),
        # DOMParser's error document (three.js reads what came before the error)
        "KMZ doc.kml" => _lm_zip([("doc.kml", "<kml><Placemark><Model><Link><href>m.dae</href></Link></Model></Placemark>"), ("m.dae", plain)]),
        # an image the archive does not hold (three.js: an empty texture)
        "is not in the archive" => _lm_zip([("doc.kml", _lm_kml_href("m.dae")), ("m.dae", _LM_DAE_TEX)]),
        # unzipSync: not an archive, truncated
        "KMZ: the data is not a zip archive" => UInt8[],
        "KMZ: the data is not a zip archive" => Vector{UInt8}("PK not a zip archive at all, no end record"),
        "KMZ: the data is not a zip archive" => basic[1:end-30],
        # an end record counting more central headers than there are
        # (three.js: unknown compression type 200)
        "KMZ: the zip archive is truncated" => (t = copy(basic); t[end-13:end-10] = UInt8[200, 0, 200, 0]; t),
    ]
    # an inflate bomb: a deflate entry declaring 2^31 bytes (three.js:
    # RangeError: Array buffer allocation failed)
    bomb = _lm_zip([("doc.kml", _lm_kml_href("m.dae")), ("m.dae", plain)])
    k = findfirst(Vector{UInt8}("PK\x01\x02"), bomb)[1] - 1          # central header of doc.kml
    l = 0                                                              # its local header
    for (off, val) in ((10, _lm_le16(8)), (24, _lm_le32(2^31)))
        bomb[k + off + 1:k + off + length(val)] = val
        bomb[l + off - 2 + 1:l + off - 2 + length(val)] = val
    end
    push!(cases, "KMZ: zip entry doc.kml inflates to 2147483648 bytes" => bomb)
    for (message, bytes) in cases
        @test_throws message Diff3D.parse_kmz(bytes)
        @test_throws ArgumentError Diff3D.parse_kmz(bytes)
    end
    # Deep doc.kml nesting stops at the XML depth limit.
    deep = _lm_zip([("doc.kml", "<kml>" * "<Placemark>"^600 * "</Placemark>"^600 * "</kml>")])
    @test_throws ArgumentError Diff3D.parse_kmz(deep)
    # A mutation fuzz over the archives' bytes (unzipSync does not check CRCs).
    seeds = [basic, _lm_kmz_fixtures()["nested"], _lm_kmz_fixtures()["nokml"]]
    @test _lm_fuzz(Diff3D.parse_kmz, seeds, 1500, 20261131)
    # and over doc.kml inside an archive that holds the models
    kmls = [Vector{UInt8}(_lm_kml_href("m.dae")), Vector{UInt8}(_lm_kml_href("w.dae"))]
    @test _lm_fuzz(b -> Diff3D.parse_kmz(_lm_zip([("doc.kml", copy(b)), ("m.dae", plain), ("w.dae", _LM_DAE_TEX)])),
                   kmls, 1000, 20261132)
end

@testset "KMZ reading is linear in the archive" begin
    function kmz(n)
        images = join("<image id=\"i$k\"><init_from>t$k.png</init_from></image>" for k in 1:n)
        effects = join("<effect id=\"e$k\"><profile_COMMON><technique sid=\"c\"><phong><diffuse><texture texture=\"i$k\" texcoord=\"UV\"/></diffuse></phong></technique></profile_COMMON></effect>" for k in 1:n)
        materials = join("<material id=\"m$k\"><instance_effect url=\"#e$k\"/></material>" for k in 1:n)
        dae = replace(_LM_DAE_PLAIN, "</asset>" => "</asset><library_images>$images</library_images><library_effects>$effects</library_effects><library_materials>$materials</library_materials>")
        png = _lm_png(1, 1, (0, 0, 1))
        return _lm_zip(vcat([("doc.kml", _lm_kml_href("m.dae")), ("m.dae", dae)],
                            [("textures/t$k.png", png) for k in 1:n], [("unused/$k.bin", "x") for k in 1:4n]))
    end
    small, large = kmz(100), kmz(800)
    @test length(Diff3D.parse_kmz(large).scene.children) == 3
    # 8 times the images and entries: about 8 times the allocations (an image
    # decode, a material and an index node each), not 64.
    @test _lm_allocations(Diff3D.parse_kmz, large) < 10 * _lm_allocations(Diff3D.parse_kmz, small)
end

# ---------------------------------------------------------------- LWO
# Oracle: three.js r186 examples/jsm/loaders/LWOLoader.js (with lwo/IFFParser.js,
# LWO2Parser.js and LWO3Parser.js) in the same headless Chromium:
# `new LWOLoader().parse(buffer, "", "model")` on the files built below, with
# TextureLoader.load replaced by one that records the URL it is given.

_lw_u16(x) = UInt8[(x >> 8) & 0xff, x & 0xff]
_lw_u32(x) = UInt8[(x >> 24) & 0xff, (x >> 16) & 0xff, (x >> 8) & 0xff, x & 0xff]
# Bytes of strings, byte vectors and generators of them, in order.
_lw_append!(out, p::AbstractString) = append!(out, codeunits(p))
_lw_append!(out, p::AbstractVector{UInt8}) = append!(out, p)
_lw_append!(out, p) = (foreach(q -> _lw_append!(out, q), p); out)
_lw_cat(parts...) = (out = UInt8[]; foreach(p -> _lw_append!(out, p), parts); out)
_lw_f(xs...) = _lw_cat((_lw_u32(reinterpret(UInt32, Float32(x))) for x in xs))
_lw_d(xs...) = _lw_cat((reverse(reinterpret(UInt8, [Float64(x)])) for x in xs))
_lw_s(s) = (b = vcat(Vector{UInt8}(s), 0x00); isodd(length(b)) ? push!(b, 0x00) : b)
_lw_vx(i) = i < 0xff00 ? _lw_u16(i) : UInt8[0xff, (i >> 16) & 0xff, (i >> 8) & 0xff, i & 0xff]
# A chunk with a 4-byte length, an LWO2 surface sub-chunk with a 2-byte one,
# and a FORM.
_lw_ck(id, parts...) = (b = _lw_cat(parts...); _lw_cat(id, _lw_u32(length(b)), b))
_lw_sub(id, parts...) = (b = _lw_cat(parts...); _lw_cat(id, _lw_u16(length(b)), b))
_lw_form(type, parts...) = (b = _lw_cat(type, parts...); _lw_cat("FORM", _lw_u32(length(b)), b))
_lw_layr(n, name; pivot=(0, 0, 0), parent=nothing) =
    _lw_ck("LAYR", _lw_u16(n), _lw_u16(0), _lw_f(pivot...), _lw_s(name), parent === nothing ? UInt8[] : _lw_u16(parent))
_lw_pnts(pts) = _lw_ck("PNTS", (_lw_f(p...) for p in pts))
_lw_pols(polys; type="FACE") = _lw_ck("POLS", type, (_lw_cat(_lw_u16(length(p)), (_lw_vx(i) for i in p)) for p in polys))
_lw_ptag(tags) = _lw_ck("PTAG", "SURF", (_lw_cat(_lw_vx(k - 1), _lw_u16(t)) for (k, t) in enumerate(tags)))
_lw_tags(names) = _lw_ck("TAGS", (_lw_s(t) for t in names))
_lw_vmap(type, dim, name, entries) =
    _lw_ck("VMAP", type, _lw_u16(dim), _lw_s(name), (_lw_cat(_lw_vx(i), _lw_f(v...)) for (i, v) in entries))
_lw_vmad(type, dim, name, entries) =
    _lw_ck("VMAD", type, _lw_u16(dim), _lw_s(name), (_lw_cat(_lw_vx(i), _lw_vx(p), _lw_f(v...)) for (i, p, v) in entries))

# LWO2: three layers (polygons, then lines and points layers parented below
# it), UV and morph vertex maps, skipped VMAD and RGB maps, and two surfaces.
const _LW2_POINTS = [(0, 0, 0), (1, 0, 0), (1, 1, 0), (0, 1, 0), (2, 0, 0.5), (2, 1, 1), (1.5, 2, 0.25)]
_lw2_surf(name, subs...) = _lw_ck("SURF", _lw_s(name), _lw_s(""), subs...)
_lw2_value(id, x) = _lw_sub(id, _lw_f(x), _lw_u16(0))
function _lw_lwo2(; layers=true)
    surfaces = (_lw2_surf("Red", _lw_sub("COLR", _lw_f(0.8, 0.2, 0.1), _lw_u16(0)), _lw2_value("DIFF", 0.9),
                          _lw2_value("SPEC", 0.5), _lw2_value("GLOS", 0.4), _lw_sub("SIDE", _lw_u16(3)),
                          _lw_sub("SMAN", _lw_f(1.0))),
                _lw2_surf("Blue", _lw_sub("COLR", _lw_f(0.1, 0.2, 0.9), _lw_u16(0)), _lw2_value("LUMI", 0.3),
                          _lw2_value("REFL", 0.25), _lw_sub("SIDE", _lw_u16(2)), _lw2_value("TRAN", 0.5),
                          _lw_sub("VCOL", _lw_f(1.0), _lw_u16(0), "RGB ", _lw_s("c")), _lw_sub("XTRA", "ab")))
    layers || return _lw_form("LWO2", _lw_tags(["Red", "Blue"]), surfaces...)
    return _lw_form("LWO2",
        _lw_tags(["Red", "Blue", "Unused"]),
        _lw_layr(0, ""; pivot=(1, 2, 3)),
        _lw_pnts(_LW2_POINTS),
        _lw_ck("BBOX", _lw_f(0, 0, 0, 2, 2, 1)),
        _lw_pols([[0, 1, 2, 3], [1, 4, 5], [0, 1, 4, 5, 6], [2, 3, 6], [3, 6, 5]]),
        _lw_ptag([0, 1, 0, 2, 1]),
        _lw_vmap("TXUV", 2, "uv", [(0, (0, 0)), (1, (1, 0)), (2, (1, 1)), (3, (0, 1)), (6, (0.5, 0.75))]),
        _lw_vmap("TXUV", 2, "uv2", [(4, (0.25, 0.5))]),
        _lw_vmad("TXUV", 2, "uvd", [(0, 0, (0.5, 0.5))]),
        _lw_vmap("RGB ", 3, "col", [(0, (1, 0, 0))]),
        _lw_vmap("MORF", 3, "bend", [(1, (0, 0.5, 0)), (4, (0.25, 0, 1))]),
        _lw_vmap("SPOT", 3, "abs", [(2, (3, 3, 3))]),
        _lw_layr(1, "child"; parent=0),
        _lw_pnts([(0, 0, 0), (1, 1, 1), (2, 0, 1), (3, 1, 0)]),
        _lw_pols([[0, 1], [1, 2], [2, 3]]),
        _lw_ptag([0, 0, 1]),
        _lw_layr(2, ""; pivot=(0.5, 0, 0), parent=1),
        _lw_pnts([(0, 0, 0), (1, 0, 0), (0, 1, 0)]),
        _lw_pols([[0], [1], [2]]),
        _lw_ptag([1, 1, 1]),
        surfaces...)
end

# LWO3: node surfaces. A node (NTAG) has a name (NRNM), a reference name
# (NNME) and attributes (ATTR) of entries (ENTR) holding values (VALU).
_lw3_valu(type, payload...) = _lw_form("VALU", zeros(UInt8, 8), _lw_s(type), payload...)
_lw3_num(x) = _lw3_valu("vparam", zeros(UInt8, 24), _lw_d(x))
_lw3_vec(x...) = _lw3_valu("vparam3", zeros(UInt8, 24), _lw_d(x...))
_lw3_entr(name, value, extra...) = _lw_form("ENTR", _lw_ck("NAME", _lw_s(name)), value, extra...)
_lw3_node(name, ref, parts...) = _lw_form("NTAG", _lw_ck("NRNM", _lw_s(name)), _lw_ck("NNME", _lw_s(ref)), parts...)
_lw3_attr(entries...) = _lw_form("ATTR", entries...)
# connections: (node, input, input node) triples
_lw3_ncon(links...) = _lw_form("NCON", (_lw_cat(_lw_ck("INME", _lw_s(n)), _lw_ck("IINN", _lw_s(src)), _lw_ck("IINM", _lw_s(input)))
                                        for (n, input, src) in links))
_lw3_surf(name, parts...) = _lw_form("SURF", zeros(UInt8, 8), _lw_s(name), _lw_s(""), parts...)
_lw3_ibmp(x) = _lw_form("IBMP", zeros(UInt8, 48), _lw_f(x), zeros(UInt8, 2))
function _lw_lwo3()
    mat = _lw3_surf("Mat", _lw_ck("SIDE", _lw_u16(3)), _lw_ck("SMAN", _lw_f(1.0)),
        _lw_form("NODS", _lw_form("NNDS",
            _lw3_node("Principled BSDF", "Principled BSDF (1)", _lw3_attr(
                _lw3_entr("Color", _lw3_vec(0.5, 0.6, 0.7)), _lw3_entr("Roughness", _lw3_num(0.4)),
                _lw3_entr("Metallic", _lw3_num(0.2)), _lw3_entr("Luminous", _lw3_num(0.5)),
                _lw3_entr("Luminous Color", _lw3_vec(1, 0.5, 0)), _lw3_entr("Sides", _lw3_valu("int", _lw_u32(2))))),
            _lw3_node("Image", "Image (1)", _lw_ck("IUTL", _lw_u32(1)), _lw_ck("IVTL", _lw_u32(2)),
                      _lw_form("CLIP", "FORM", zeros(UInt8, 16), _lw_s("tex/a.png"))),
            _lw3_node("Image", "Image (2)", _lw_ck("FNAM", _lw_s("tex/n.png")), _lw3_ibmp(0.75)),
            _lw3_node("Surface", "Surface")),
            _lw3_ncon(("Surface", "Material", "Principled BSDF (1)"), ("Principled BSDF (1)", "Color", "Image (1)"),
                      ("Principled BSDF (1)", "Normal", "Image (2)"))))
    glass = _lw3_surf("Glass",
        _lw_form("NODS", _lw_form("NNDS",
            _lw3_node("Principled BSDF", "Principled BSDF (2)", _lw_ck("FNAM", _lw_s("tex/env.png")), _lw3_attr(
                _lw3_entr("Color", _lw3_vec(0.9, 0.9, 1)), _lw3_entr("Clearcoat", _lw3_num(0.5)),
                _lw3_entr("Clearcoat Gloss", _lw3_num(0.8)), _lw3_entr("Roughness", _lw3_num(0.1)),
                _lw3_entr("Transparency", _lw3_num(0.25)), _lw3_entr("Reflection", _lw3_num(0.3)),
                _lw3_entr("Refraction Index", _lw3_num(1.4))))),
            _lw3_ncon(("Surface", "Material", "Principled BSDF (2)"))))
    imap = _lw_form("IMAP", zeros(UInt8, 10), _lw_ck("IMAG", _lw_vx(1)), _lw_ck("WRAP", _lw_u16(1), _lw_u16(2)))
    plastic = _lw3_surf("Plastic", _lw_ck("SIDE", _lw_u16(1)),
        _lw_form("NODS", _lw_form("NNDS",
            _lw3_node("Standard", "Standard (1)", _lw3_attr(
                _lw3_entr("Color", _lw3_vec(0.2, 0.4, 0.6), imap), _lw3_entr("Diffuse", _lw3_num(0.8)),
                _lw3_entr("Specular", _lw3_num(0.6)), _lw3_entr("Glossiness", _lw3_num(0.5)),
                _lw3_entr("Color Highlight", _lw3_num(0.5)), _lw3_entr("Luminosity", _lw3_num(0.2)),
                _lw3_entr("Bump Height", _lw3_num(2)), _lw3_entr("Refraction Index", _lw3_num(1.5)),
                _lw3_entr("Reflection", _lw3_num(0.1))))),
            _lw3_ncon(("Surface", "Material", "Standard (1)"))))
    cube = [(0, 0, 0), (1, 0, 0), (1, 1, 0), (0, 1, 0), (0, 0, 1), (1, 0, 1), (1, 1, 1), (0, 1, 1)]
    return _lw_form("LWO3",
        _lw_tags(["Mat", "Glass", "Plastic"]),
        _lw_form("CLIP", _lw_u32(0), _lw_u32(0), _lw_u32(1), _lw_form("STIL", zeros(UInt8, 8), _lw_s("tex/p.png"))),
        _lw_layr(0, "body"),
        _lw_pnts(cube),
        _lw_pols([[0, 3, 2, 1], [4, 5, 6, 7], [0, 1, 5, 4], [2, 3, 7, 6], [1, 2, 6, 5], [3, 0, 4, 7]]),
        _lw_ptag([0, 0, 1, 1, 2, 2]),
        _lw_vmap("TXUV", 2, "UVMap", [(0, (0, 0)), (1, (1, 0)), (2, (1, 1)), (3, (0, 1))]),
        _lw_layr(1, ""; pivot=(0, 1, 0), parent=0),
        _lw_pnts([(0, 2, 0), (1, 2, 0), (0, 3, 0)]),
        _lw_pols([[0, 1, 2]]),
        _lw_ptag([0]),
        mat, glass, plastic)
end
const _LW_TEXTURES = ("tex/a.png", "tex/n.png", "tex/p.png")

# Hostile and edge-case files: where three.js builds, its result is in
# _LW_ORACLE; where it throws, the error is noted next to the case.
function _lw_cases()
    tri(; tags=["A"], ptag=[0], pols=[[0, 1, 2]], pts=[(0, 0, 0), (1, 0, 0), (0, 1, 0)], surf=true, extra=UInt8[],
        layr=_lw_layr(0, "L")) =
        _lw_form("LWO2", _lw_tags(tags), layr, _lw_pnts(pts), _lw_pols(pols), ptag === nothing ? UInt8[] : _lw_ptag(ptag),
                 extra, surf ? _lw2_surf("A", _lw_sub("COLR", _lw_f(1, 0, 0), _lw_u16(0))) : UInt8[])
    l3(nodes, links...) = _lw_form("LWO3", _lw3_surf("S", _lw_form("NODS", _lw_form("NNDS", nodes...), _lw3_ncon(links...))))
    standard(entries...) = _lw3_node("Standard", "Standard (1)", _lw3_attr(_lw3_entr("Color", _lw3_vec(1, 0, 0)), entries...))
    l2 = _lw_lwo2()
    return Dict(
        # three.js builds these (results in _LW_ORACLE)
        "order" => _lw_form("LWO2", _lw_tags(["B", "2", "1"]), _lw_layr(0, "L"),
                            _lw_pnts([(0, 0, 0), (1, 0, 0), (0, 1, 0), (1, 1, 0)]),
                            _lw_pols([[0, 1, 2], [1, 3, 2], [0, 2, 1]]), _lw_ptag([0, 1, 2]),
                            _lw2_surf("B", _lw_sub("COLR", _lw_f(0, 0, 1), _lw_u16(0))),
                            _lw2_surf("2", _lw_sub("COLR", _lw_f(0, 1, 0), _lw_u16(0))),
                            _lw2_surf("1", _lw_sub("COLR", _lw_f(1, 0, 0), _lw_u16(0)))),
        "dupsurf" => _lw_form("LWO2", _lw_tags(["A"]), _lw2_surf("A", _lw_sub("COLR", _lw_f(1, 0, 0), _lw_u16(0))),
                              _lw2_surf("Z", _lw_sub("COLR", _lw_f(0, 0, 1), _lw_u16(0))),
                              _lw2_surf("A", _lw_sub("COLR", _lw_f(0, 1, 0), _lw_u16(0)))),
        "proto_tag" => tri(tags=["constructor", "A"]),
        "proto_tag2" => tri(tags=["A", "toString"], ptag=[0, 1], pols=[[0, 1, 2], [0, 2, 1]]),
        "lines_odd" => tri(pols=[[0, 1], [2]], ptag=[0, 0]),
        "points_odd" => tri(pols=[[0], [1], [2], [0, 1]], ptag=[0, 0, 0, 0]),
        "uvout" => tri(extra=_lw_vmap("TXUV", 2, "uv", [(1, (0.5, 0.5)), (7, (1, 1))])),
        "morphout" => tri(extra=_lw_vmap("MORF", 3, "m", [(1, (0.5, 0.5, 0.5)), (7, (1, 1, 1))])),
        "layer_utf" => _lw_form("LWO2", _lw_tags(["A"]), _lw_ck("LAYR", _lw_u16(3), _lw_u16(0), _lw_f(0, 0, 0), _lw_s("é\xff")),
                                _lw_pnts([(0, 0, 0), (1, 0, 0), (0, 1, 0)]), _lw_pols([[0, 1, 2]]), _lw_ptag([0]), _lw2_surf("A")),
        "side9" => _lw_form("LWO2", _lw2_surf("A", _lw_sub("SIDE", _lw_u16(9)))),
        "smooth_neg" => _lw_form("LWO2", _lw2_surf("A", _lw_sub("SMAN", _lw_f(-1)))),
        "selfparent" => _lw_form("LWO2", _lw_tags(["A"]), _lw_layr(0, "L"), _lw_pnts([(0, 0, 0), (1, 0, 0), (0, 1, 0)]),
                                 _lw_pols([[0, 1, 2]]), _lw_ptag([0]),
                                 _lw_layr(0, "M"; parent=0), _lw_pnts([(0, 0, 0), (1, 0, 0), (0, 1, 0)]),
                                 _lw_pols([[0, 1, 2]]), _lw_ptag([0])),
        "pnts16" => _lw_form("LWO2", _lw_tags(["A"]), _lw_layr(0, "L"), _lw_ck("PNTS", _lw_f(1, 2, 3, 4)), _lw_f(5, 6),
                             _lw_pols([[0, 1, 0]]), _lw_ptag([0])),
        "mesh_nosurf" => tri(surf=false),
        "transp" => _lw_form("LWO2", _lw2_surf("A", _lw2_value("TRAN", 0.5))),
        # three.js throws on these
        "notform" => Vector{UInt8}("XXXX\0\0\0\4LWO2"),                  # reading 'materials' of undefined
        "lwob" => _lw_form("LWOB", _lw_tags(["A"])),                     # reading 'materials' of undefined
        "trunc" => l2[1:end-7],                                          # Invalid typed array length
        "trunc_mid" => l2[1:300],                                        # Invalid typed array length
        "emptytags" => _lw_form("LWO2", _lw_ck("TAGS")),                 # reading 'split' of undefined
        "noptag" => tri(ptag=nothing),                                   # reading '0' of undefined
        "ptag_first" => _lw_form("LWO2", _lw_tags(["A"]), _lw_layr(0, "L"), _lw_ptag([0])),   # setting 'materialIndices'
        "nopols" => _lw_form("LWO2", _lw_tags(["A"]), _lw_layr(0, "L"), _lw_pnts([(0, 0, 0)])),  # reading 'points'
        "badparent" => tri(layr=_lw_layr(0, "L"; parent=5)),             # reading 'add' of undefined
        "layer_emoji" => tri(layr=_lw_ck("LAYR", _lw_u16(3), _lw_u16(0), _lw_f(0, 0, 0), _lw_s("\U1F600"))),  # reading 'add'
        "noterm" => _lw_form("LWO2", _lw_ck("LAYR", _lw_u16(0), _lw_u16(0), _lw_f(0, 0, 0), "abc")),  # Invalid typed array length: -37
        "proto_surf" => _lw_form("LWO2", _lw2_surf("__proto__", _lw_sub("COLR", _lw_f(1, 0, 0), _lw_u16(0)))),  # reading 'side'
        "unknownform" => _lw_form("LWO2", _lw_cat("FORM", _lw_u32(5000), "ZZZZ")),   # Invalid typed array length: -4
        "lines_nosurf" => tri(pols=[[0, 1], [1, 2]], ptag=[0, 0], surf=false),       # reading 'color' of undefined
        "l3_noncon" => _lw_form("LWO3", _lw3_surf("S", _lw_form("NODS"))),         # reading 'forEach' of undefined
        "l3_nofile" => l3((standard(), _lw3_node("Image", "Image (1)", _lw_ck("IUTL", _lw_u32(1)))),
                          ("Surface", "Material", "Standard (1)"), ("Standard (1)", "Color", "Image (1)")),  # reading 'map'
        "l3_nomatnode" => l3((standard(),), ("Surface", "Material", "Missing (1)")),   # reading 'attributes'
        "l3_nomaterial" => l3((standard(),), ("Surface", "Other", "Standard (1)")),    # reading 'Color'
        "l3_undefattr" => l3((_lw3_node("Standard", "Standard (1)", _lw3_attr(_lw_ck("ZZZZ"), _lw3_entr("Color", _lw3_vec(1, 0, 0)))),),
                             ("Surface", "Material", "Standard (1)")),               # reading 'maps' of undefined
        # three.js builds NaN or undefined data from these
        "badindex" => tri(pols=[[0, 1, 9]]),
        "nan" => tri(pts=[(NaN, 0, 0), (1, 0, 0), (0, 1, 0)]),
        "mixed" => tri(pols=[[0, 1, 2], [0, 1]], ptag=[0, 0]),
        "l3_wrap7" => l3((standard(), _lw3_node("Image", "Image (1)", _lw_ck("FNAM", _lw_s("a.png")), _lw_ck("IUTL", _lw_u32(7)))),
                         ("Surface", "Material", "Standard (1)"), ("Standard (1)", "Color", "Image (1)")),
        "l3_text" => l3((standard(_lw3_entr("Specular", _lw3_valu("int", _lw_u32(1))), _lw3_entr("Glossiness", _lw3_valu("text"))),),
                        ("Surface", "Material", "Standard (1)")),
        # an opacity of -0.5, which Diff3D's materials refuse
        "l3_opacity" => l3((standard(_lw3_entr("Transparency", _lw3_num(1.5))),), ("Surface", "Material", "Standard (1)")),
    )
end

const _LW_SIDES = Dict(0 => :front, 1 => :back, 2 => :double)
const _LW_COMBINE = Dict(0 => :multiply, 1 => :mix, 2 => :add)
const _LW_WRAPS = Dict(1000 => :repeat, 1001 => :clamp, 1002 => :mirror)
_lw_near(a, b) = abs(a - b) <= 1e-6 * max(1, abs(b))
_lw_near(a::AbstractVector, b::AbstractVector) = length(a) == length(b) && all(_lw_near.(a, b))

function _lw_test_material(m, j)
    j == "undefined" && return @test m === nothing
    @test string(nameof(typeof(m))) == j["type"]
    hasproperty(m, :side) && @test m.side == _LW_SIDES[j["side"]]
    for (k, f) in (("color", :color), ("emissive", :emissive), ("specular", :specular))
        haskey(j, k) && hasproperty(m, f) && @test _lw_near([getfield(m, f).r, getfield(m, f).g, getfield(m, f).b], Float64.(j[k]))
    end
    for (k, f) in (("emissiveIntensity", :emissive_intensity), ("shininess", :shininess), ("opacity", :opacity),
                   ("roughness", :roughness), ("metalness", :metalness), ("clearcoat", :clearcoat),
                   ("clearcoatRoughness", :clearcoat_roughness), ("ior", :ior), ("bumpScale", :bump_scale), ("size", :size))
        haskey(j, k) && hasproperty(m, f) && @test _lw_near(getfield(m, f), j[k])
    end
    if m isa Diff3D.MeshPhongMaterial
        @test _lw_near(m.reflectivity, j["reflectivity"])
        @test _lw_near(m.refraction_ratio, j["refractionRatio"])
        @test m.combine == _LW_COMBINE[j["combine"]]
    end
    hasproperty(m, :transparent) && @test m.transparent == j["transparent"]
    if haskey(j, "normalScale") && hasproperty(m, :normal_scale)
        ns = m.normal_scale
        @test _lw_near(ns isa Real ? [ns, ns] : [ns.x, ns.y], Float64.(j["normalScale"]))
    end
    for (k, f) in (("map", :map), ("normalMap", :normal_map), ("roughnessMap", :roughness_map),
                   ("metalnessMap", :metalness_map), ("specularMap", :specular_map), ("emissiveMap", :emissive_map),
                   ("alphaMap", :alpha_map), ("bumpMap", :bump_map), ("aoMap", :ao_map))
        hasproperty(m, f) || continue
        t = getfield(m, f)
        haskey(j, k) || (@test t === nothing; continue)
        @test (t.wrap_s, t.wrap_t) == (_LW_WRAPS[j[k]["wrapS"]], _LW_WRAPS[j[k]["wrapT"]])
        @test t.colorspace == (j[k]["colorSpace"] == "srgb" ? :srgb : :linear)
        @test size(t.data) == (2, 2, 3)
    end
end

# A three.js object against a Diff3D one: one material, or a Group holding
# one object per material slot (what three.js draws with that slot's groups)
# before the child layers.
function _lw_test_object(o, j, pivots)
    @test o.name == j["name"]
    mats = j["material"]
    type = j["type"] == "Points" ? "PointsObject" : j["type"]
    elem = type == "LineSegments" ? 2 : type == "PointsObject" ? 1 : 3
    defined = mats isa Vector ? findall(!=("undefined"), mats) : [1]
    idx = Int.(j["index"])
    # (three.js also computes normals for lines and points, NaN where their
    # index does not form triangles; Diff3D gives them none)
    # (a UV for a point past the last extends three.js's uv array, with NaN
    # in the gap, past the vertices it draws; Diff3D drops it)
    P = Float64.(j["position"])
    U = Float64.(j["uv"][1:2 * (length(P) ÷ 3)])
    N = type == "Mesh" ? Float64.(j["normal"]) : Float64[]
    whole = !(mats isa Vector) || length(defined) == 1
    parts = Any[]
    if whole
        push!(parts, (o, idx, mats isa Vector ? mats[defined[1]] : mats))
    else
        @test o isa Diff3D.Group
        k = 0
        for slot in defined
            entries = Int[]
            for g in j["groups"]
                (s, c, mi) = Int.(g)
                mi == slot - 1 || continue
                a, b = max(s, 0), min(length(idx), s + c)
                n = b - a - (b - a) % elem
                n > 0 && append!(entries, idx[a+1:a+n])
            end
            isempty(entries) && continue
            k += 1
            push!(parts, (o.children[k], entries, mats[slot]))
        end
    end
    for (g, entries, jm) in parts
        @test string(nameof(typeof(g))) == type
        _lw_test_material(g.material, jm)
        g isa Diff3D.Mesh && @test g.flat_shading == jm["flatShading"]
        geo = g.geometry
        if type == "Mesh" && whole
            used, ids = collect(0:length(P) ÷ 3 - 1), entries .+ 1
        elseif type == "Mesh"
            used, ids, seen = Int[], Int[], Dict{Int,Int}()
            for v in entries
                haskey(seen, v) || (push!(used, v); seen[v] = length(used))
                push!(ids, seen[v])
            end
        else
            used, ids = type == "LineSegments" && isodd(length(entries)) ? entries[1:end-1] : entries, Int[]
        end
        pick(A, w) = reduce(vcat, [A[w*v+1:w*v+w] for v in used]; init=Float64[])
        @test _lw_near(geo.positions, pick(P, 3))
        type == "Mesh" ? (@test _lw_near(geo.normals, pick(N, 3))) : (@test isempty(geo.normals))
        @test _lw_near(geo.uvs, pick(U, 2))
        @test geo.indices == ids
        @test length(j["morph"]) == (isempty(j["morph"]) ? 0 : length(g.morph_target_names))
        for (k, m) in enumerate(j["morph"])
            @test g.morph_target_names[k] == m["name"]
            @test _lw_near(geo.attributes[Symbol("morphPosition", k - 1)].data .+ geo.positions, pick(Float64.(m["array"]), 3))
        end
    end
    p = get(pivots, o, nothing)
    j["pivot"] === nothing ? (@test p === nothing) : (@test _lw_near([p.x, p.y, p.z], Float64.(j["pivot"])))
    kids = whole ? o.children : o.children[length(parts)+1:end]
    @test length(kids) == length(j["children"])
    for (c, jc) in zip(kids, j["children"])
        _lw_test_object(c, jc, pivots)
    end
end

function _lw_with_textures(f)
    mktempdir() do dir
        mkpath(joinpath(dir, "tex"))
        for t in _LW_TEXTURES
            Diff3D.save_png(joinpath(dir, t), fill(0.5, 2, 2, 3))
        end
        f(dir)
    end
end

# three.js results for the files three.js builds: per file its materials and,
# per top-level mesh (with its children), the type, name, pivot, material(s),
# position, normal, uv, index, groups and morph attributes.
const _LW_ORACLE = Diff3D._json_parse(raw"""{"lwo2":{"materials":[{"type":"MeshPhongMaterial","name":"Red","side":2,"flatShading":false,"color":[0.7199999916553494,0.17999999791383736,0.08999999895691868],"emissive":[0,0,0],"specular":[0.5,0.5,0.5],"emissiveIntensity":1,"shininess":118.43047762637609,"opacity":1,"transparent":false,"reflectivity":1,"combine":0,"refractionRatio":0.98,"bumpScale":1,"normalScale":[1,1]},{"type":"MeshPhongMaterial","name":"Blue","side":0,"flatShading":true,"color":[0.10000000149011612,0.20000000298023224,0.8999999761581421],"emissive":[0.10000000149011612,0.20000000298023224,0.8999999761581421],"specular":[0.005605391621829108,0.005605391621829108,0.005605391621829108],"emissiveIntensity":0.30000001192092896,"shininess":30,"opacity":1,"transparent":false,"reflectivity":0.25,"combine":2,"refractionRatio":0.98,"bumpScale":1,"normalScale":[1,1]}],"meshes":[{"type":"Mesh","name":"model_layer_0","pivot":[-1,2,3],"material":[{"type":"MeshPhongMaterial","name":"Red","side":2,"flatShading":false,"color":[0.7199999916553494,0.17999999791383736,0.08999999895691868],"emissive":[0,0,0],"specular":[0.5,0.5,0.5],"emissiveIntensity":1,"shininess":118.43047762637609,"opacity":1,"transparent":false,"reflectivity":1,"combine":0,"refractionRatio":0.98,"bumpScale":1,"normalScale":[1,1]},{"type":"MeshPhongMaterial","name":"Blue","side":0,"flatShading":true,"color":[0.10000000149011612,0.20000000298023224,0.8999999761581421],"emissive":[0.10000000149011612,0.20000000298023224,0.8999999761581421],"specular":[0.005605391621829108,0.005605391621829108,0.005605391621829108],"emissiveIntensity":0.30000001192092896,"shininess":30,"opacity":1,"transparent":false,"reflectivity":0.25,"combine":2,"refractionRatio":0.98,"bumpScale":1,"normalScale":[1,1]},{"type":"MeshPhongMaterial","name":"Red","side":2,"flatShading":false,"color":[0.7199999916553494,0.17999999791383736,0.08999999895691868],"emissive":[0,0,0],"specular":[0.5,0.5,0.5],"emissiveIntensity":1,"shininess":118.43047762637609,"opacity":1,"transparent":false,"reflectivity":1,"combine":0,"refractionRatio":0.98,"bumpScale":1,"normalScale":[1,1]},"undefined"],"children":[{"type":"LineSegments","name":"child","pivot":null,"material":[{"type":"LineBasicMaterial","name":"","side":0,"color":[0.7199999916553494,0.17999999791383736,0.08999999895691868],"opacity":1,"transparent":false},{"type":"LineBasicMaterial","name":"","side":0,"color":[0.10000000149011612,0.20000000298023224,0.8999999761581421],"opacity":1,"transparent":false}],"children":[{"type":"Points","name":"model_layer_2","pivot":[-0.5,0,0],"material":{"type":"PointsMaterial","name":"","side":0,"color":[0.10000000149011612,0.20000000298023224,0.8999999761581421],"opacity":1,"transparent":false,"size":0.1},"children":[],"position":[0,0,0,-1,0,0,0,1,0],"normal":[0,0,-1,0,0,-1,0,0,-1],"uv":[0,0,0,0,0,0],"index":[0,1,2],"groups":[],"morph":[]}],"position":[0,0,0,-1,1,1,-2,0,1,-3,1,0],"normal":[0,0,0,0,0,0,0,0,0,0,0,0],"uv":[0,0,0,0,0,0,0,0],"index":[0,1,1,2,2,3],"groups":[[0,4,0],[4,2,1]],"morph":[]}],"position":[0,0,0,-1,0,0,-1,1,0,0,1,0,-2,0,0.5,-2,1,1,-1.5,2,0.25],"normal":[-0.32624974846839905,0.07249994575977325,-0.9424992799758911,-0.2182178944349289,0.4364357888698578,-0.8728715777397156,0,-0.24253562092781067,-0.9701424837112427,0.423999160528183,0.31799936294555664,0.847998321056366,-0.26726123690605164,0.5345224738121033,-0.8017837405204773,-0.41758498549461365,0.3579300045967102,-0.8351699709892273,-0.8017837405204773,-0.26726123690605164,0.5345224738121033],"uv":[0,0,1,0,1,1,0,1,0.25,0.5,0,0,0.5,0.75],"index":[0,1,2,0,2,3,1,4,5,0,1,4,0,4,5,0,5,6,2,3,6,3,6,5],"groups":[[0,6,0],[6,3,1],[9,9,2],[18,3,3],[21,3,1]],"morph":[{"name":"bend","array":[0,0,0,-1,0.5,0,-1,1,0,0,1,0,-1.75,0,-0.5,-2,1,1,-1.5,2,0.25]},{"name":"abs","array":[0,0,0,-1,0,0,3,3,-3,0,1,0,-2,0,0.5,-2,1,1,-1.5,2,0.25]}]}]},"lwo3":{"materials":[{"type":"MeshStandardMaterial","name":"Mat","side":2,"flatShading":false,"color":[1,1,1],"emissive":[1,0.5,0],"emissiveIntensity":0.5,"opacity":1,"transparent":false,"roughness":0.4,"metalness":0.2,"bumpScale":1,"normalScale":[0.75,0.75],"map":{"url":"tex/a.png","wrapS":1000,"wrapT":1002,"colorSpace":"srgb","mapping":300},"normalMap":{"url":"tex/n.png","wrapS":1001,"wrapT":1001,"colorSpace":"","mapping":300}},{"type":"MeshPhysicalMaterial","name":"Glass","side":1,"flatShading":true,"color":[0.9,0.9,1],"emissive":[0,0,0],"emissiveIntensity":1,"opacity":1,"transparent":true,"roughness":0.1,"metalness":0,"clearcoat":0.5,"clearcoatRoughness":0.09999999999999998,"ior":1.5,"reflectivity":0.5,"bumpScale":1,"normalScale":[1,1],"envMap":{"url":"tex/env.png","wrapS":1001,"wrapT":1001,"colorSpace":"","mapping":304}},{"type":"MeshPhongMaterial","name":"Plastic","side":1,"flatShading":true,"color":[0.8,0.8,0.8],"emissive":[0.21586050010324417,0.21586050010324417,0.21586050010324417],"specular":[0.54,0.54,0.54],"emissiveIntensity":0.2,"shininess":263,"opacity":1,"transparent":false,"reflectivity":0.1,"combine":2,"refractionRatio":0.6533333333333333,"bumpScale":0.2,"normalScale":[1,1],"map":{"url":"tex/p.png","wrapS":1000,"wrapT":1002,"colorSpace":"srgb","mapping":300}}],"meshes":[{"type":"Mesh","name":"body","pivot":null,"material":[{"type":"MeshStandardMaterial","name":"Mat","side":2,"flatShading":false,"color":[1,1,1],"emissive":[1,0.5,0],"emissiveIntensity":0.5,"opacity":1,"transparent":false,"roughness":0.4,"metalness":0.2,"bumpScale":1,"normalScale":[0.75,0.75],"map":{"url":"tex/a.png","wrapS":1000,"wrapT":1002,"colorSpace":"srgb","mapping":300},"normalMap":{"url":"tex/n.png","wrapS":1001,"wrapT":1001,"colorSpace":"","mapping":300}},{"type":"MeshPhysicalMaterial","name":"Glass","side":1,"flatShading":true,"color":[0.9,0.9,1],"emissive":[0,0,0],"emissiveIntensity":1,"opacity":1,"transparent":true,"roughness":0.1,"metalness":0,"clearcoat":0.5,"clearcoatRoughness":0.09999999999999998,"ior":1.5,"reflectivity":0.5,"bumpScale":1,"normalScale":[1,1],"envMap":{"url":"tex/env.png","wrapS":1001,"wrapT":1001,"colorSpace":"","mapping":304}},{"type":"MeshPhongMaterial","name":"Plastic","side":1,"flatShading":true,"color":[0.8,0.8,0.8],"emissive":[0.21586050010324417,0.21586050010324417,0.21586050010324417],"specular":[0.54,0.54,0.54],"emissiveIntensity":0.2,"shininess":263,"opacity":1,"transparent":false,"reflectivity":0.1,"combine":2,"refractionRatio":0.6533333333333333,"bumpScale":0.2,"normalScale":[1,1],"map":{"url":"tex/p.png","wrapS":1000,"wrapT":1002,"colorSpace":"srgb","mapping":300}}],"children":[{"type":"Mesh","name":"model_layer_1","pivot":[0,1,0],"material":{"type":"MeshStandardMaterial","name":"Mat","side":2,"flatShading":false,"color":[1,1,1],"emissive":[1,0.5,0],"emissiveIntensity":0.5,"opacity":1,"transparent":false,"roughness":0.4,"metalness":0.2,"bumpScale":1,"normalScale":[0.75,0.75],"map":{"url":"tex/a.png","wrapS":1000,"wrapT":1002,"colorSpace":"srgb","mapping":300},"normalMap":{"url":"tex/n.png","wrapS":1001,"wrapT":1001,"colorSpace":"","mapping":300}},"children":[],"position":[0,2,0,-1,2,0,0,3,0],"normal":[0,0,-1,0,0,-1,0,0,-1],"uv":[0,0,0,0,0,0],"index":[0,1,2],"groups":[],"morph":[]}],"position":[0,0,0,-1,0,0,-1,1,0,0,1,0,0,0,1,-1,0,1,-1,1,1,0,1,1],"normal":[-0.3333333432674408,0.6666666865348816,0.6666666865348816,0.8164966106414795,0.40824830532073975,0.40824830532073975,0.3333333432674408,-0.6666666865348816,0.6666666865348816,-0.8164966106414795,-0.40824830532073975,0.40824830532073975,-0.6666666865348816,0.3333333432674408,-0.6666666865348816,0.40824830532073975,0.8164966106414795,-0.40824830532073975,0.6666666865348816,-0.3333333432674408,-0.6666666865348816,-0.40824830532073975,-0.8164966106414795,-0.40824830532073975],"uv":[0,0,1,0,1,1,0,1,0,0,0,0,0,0,0,0],"index":[0,3,2,0,2,1,4,5,6,4,6,7,0,1,5,0,5,4,2,3,7,2,7,6,1,2,6,1,6,5,3,0,4,3,4,7],"groups":[[0,12,0],[12,12,1],[24,12,2]],"morph":[]}]},"order":{"materials":[{"type":"MeshPhongMaterial","name":"1","side":1,"flatShading":true,"color":[1,0,0],"emissive":[0,0,0],"specular":[0.005605391621829108,0.005605391621829108,0.005605391621829108],"emissiveIntensity":1,"shininess":30,"opacity":1,"transparent":false,"reflectivity":1,"combine":0,"refractionRatio":0.98,"bumpScale":1,"normalScale":[1,1]},{"type":"MeshPhongMaterial","name":"2","side":1,"flatShading":true,"color":[0,1,0],"emissive":[0,0,0],"specular":[0.005605391621829108,0.005605391621829108,0.005605391621829108],"emissiveIntensity":1,"shininess":30,"opacity":1,"transparent":false,"reflectivity":1,"combine":0,"refractionRatio":0.98,"bumpScale":1,"normalScale":[1,1]},{"type":"MeshPhongMaterial","name":"B","side":1,"flatShading":true,"color":[0,0,1],"emissive":[0,0,0],"specular":[0.005605391621829108,0.005605391621829108,0.005605391621829108],"emissiveIntensity":1,"shininess":30,"opacity":1,"transparent":false,"reflectivity":1,"combine":0,"refractionRatio":0.98,"bumpScale":1,"normalScale":[1,1]}],"meshes":[{"type":"Mesh","name":"L","pivot":null,"material":[{"type":"MeshPhongMaterial","name":"B","side":1,"flatShading":true,"color":[0,0,1],"emissive":[0,0,0],"specular":[0.005605391621829108,0.005605391621829108,0.005605391621829108],"emissiveIntensity":1,"shininess":30,"opacity":1,"transparent":false,"reflectivity":1,"combine":0,"refractionRatio":0.98,"bumpScale":1,"normalScale":[1,1]},{"type":"MeshPhongMaterial","name":"2","side":1,"flatShading":true,"color":[0,1,0],"emissive":[0,0,0],"specular":[0.005605391621829108,0.005605391621829108,0.005605391621829108],"emissiveIntensity":1,"shininess":30,"opacity":1,"transparent":false,"reflectivity":1,"combine":0,"refractionRatio":0.98,"bumpScale":1,"normalScale":[1,1]},{"type":"MeshPhongMaterial","name":"1","side":1,"flatShading":true,"color":[1,0,0],"emissive":[0,0,0],"specular":[0.005605391621829108,0.005605391621829108,0.005605391621829108],"emissiveIntensity":1,"shininess":30,"opacity":1,"transparent":false,"reflectivity":1,"combine":0,"refractionRatio":0.98,"bumpScale":1,"normalScale":[1,1]}],"children":[],"position":[0,0,0,-1,0,0,0,1,0,-1,1,0],"normal":[0,0,0,0,0,-1,0,0,-1,0,0,-1],"uv":[0,0,0,0,0,0,0,0],"index":[0,1,2,1,3,2,0,2,1],"groups":[[0,3,0],[3,3,1],[6,3,2]],"morph":[]}]},"dupsurf":{"materials":[{"type":"MeshPhongMaterial","name":"A","side":1,"flatShading":true,"color":[0,1,0],"emissive":[0,0,0],"specular":[0.005605391621829108,0.005605391621829108,0.005605391621829108],"emissiveIntensity":1,"shininess":30,"opacity":1,"transparent":false,"reflectivity":1,"combine":0,"refractionRatio":0.98,"bumpScale":1,"normalScale":[1,1]},{"type":"MeshPhongMaterial","name":"Z","side":1,"flatShading":true,"color":[0,0,1],"emissive":[0,0,0],"specular":[0.005605391621829108,0.005605391621829108,0.005605391621829108],"emissiveIntensity":1,"shininess":30,"opacity":1,"transparent":false,"reflectivity":1,"combine":0,"refractionRatio":0.98,"bumpScale":1,"normalScale":[1,1]}],"meshes":[]},"proto_tag":{"materials":[{"type":"MeshPhongMaterial","name":"A","side":1,"flatShading":true,"color":[1,0,0],"emissive":[0,0,0],"specular":[0.005605391621829108,0.005605391621829108,0.005605391621829108],"emissiveIntensity":1,"shininess":30,"opacity":1,"transparent":false,"reflectivity":1,"combine":0,"refractionRatio":0.98,"bumpScale":1,"normalScale":[1,1]}],"meshes":[{"type":"Mesh","name":"L","pivot":null,"material":["undefined"],"children":[],"position":[0,0,0,-1,0,0,0,1,0],"normal":[0,0,-1,0,0,-1,0,0,-1],"uv":[0,0,0,0,0,0],"index":[0,1,2],"groups":[],"morph":[]}]},"proto_tag2":{"materials":[{"type":"MeshPhongMaterial","name":"A","side":1,"flatShading":true,"color":[1,0,0],"emissive":[0,0,0],"specular":[0.005605391621829108,0.005605391621829108,0.005605391621829108],"emissiveIntensity":1,"shininess":30,"opacity":1,"transparent":false,"reflectivity":1,"combine":0,"refractionRatio":0.98,"bumpScale":1,"normalScale":[1,1]}],"meshes":[{"type":"Mesh","name":"L","pivot":null,"material":{"type":"MeshPhongMaterial","name":"A","side":1,"flatShading":true,"color":[1,0,0],"emissive":[0,0,0],"specular":[0.005605391621829108,0.005605391621829108,0.005605391621829108],"emissiveIntensity":1,"shininess":30,"opacity":1,"transparent":false,"reflectivity":1,"combine":0,"refractionRatio":0.98,"bumpScale":1,"normalScale":[1,1]},"children":[],"position":[0,0,0,-1,0,0,0,1,0],"normal":[0,0,0,0,0,0,0,0,0],"uv":[0,0,0,0,0,0],"index":[0,1,2,0,2,1],"groups":[[0,3,0],[3,3,null]],"morph":[]}]},"lines_odd":{"materials":[{"type":"MeshPhongMaterial","name":"A","side":1,"flatShading":true,"color":[1,0,0],"emissive":[0,0,0],"specular":[0.005605391621829108,0.005605391621829108,0.005605391621829108],"emissiveIntensity":1,"shininess":30,"opacity":1,"transparent":false,"reflectivity":1,"combine":0,"refractionRatio":0.98,"bumpScale":1,"normalScale":[1,1]}],"meshes":[{"type":"LineSegments","name":"L","pivot":null,"material":{"type":"LineBasicMaterial","name":"","side":0,"color":[1,0,0],"opacity":1,"transparent":false},"children":[],"position":[0,0,0,-1,0,0,0,1,0],"normal":[0,0,-1,0,0,-1,0,0,-1],"uv":[0,0,0,0,0,0],"index":[0,1,2],"groups":[],"morph":[]}]},"points_odd":{"materials":[{"type":"MeshPhongMaterial","name":"A","side":1,"flatShading":true,"color":[1,0,0],"emissive":[0,0,0],"specular":[0.005605391621829108,0.005605391621829108,0.005605391621829108],"emissiveIntensity":1,"shininess":30,"opacity":1,"transparent":false,"reflectivity":1,"combine":0,"refractionRatio":0.98,"bumpScale":1,"normalScale":[1,1]}],"meshes":[{"type":"Points","name":"L","pivot":null,"material":{"type":"PointsMaterial","name":"","side":0,"color":[1,0,0],"opacity":1,"transparent":false,"size":0.1},"children":[],"position":[0,0,0,-1,0,0,0,1,0],"normal":["NaN","NaN","NaN","NaN","NaN","NaN",0,0,-1],"uv":[0,0,0,0,0,0],"index":[0,1,2,0,1],"groups":[],"morph":[]}]},"uvout":{"materials":[{"type":"MeshPhongMaterial","name":"A","side":1,"flatShading":true,"color":[1,0,0],"emissive":[0,0,0],"specular":[0.005605391621829108,0.005605391621829108,0.005605391621829108],"emissiveIntensity":1,"shininess":30,"opacity":1,"transparent":false,"reflectivity":1,"combine":0,"refractionRatio":0.98,"bumpScale":1,"normalScale":[1,1]}],"meshes":[{"type":"Mesh","name":"L","pivot":null,"material":{"type":"MeshPhongMaterial","name":"A","side":1,"flatShading":true,"color":[1,0,0],"emissive":[0,0,0],"specular":[0.005605391621829108,0.005605391621829108,0.005605391621829108],"emissiveIntensity":1,"shininess":30,"opacity":1,"transparent":false,"reflectivity":1,"combine":0,"refractionRatio":0.98,"bumpScale":1,"normalScale":[1,1]},"children":[],"position":[0,0,0,-1,0,0,0,1,0],"normal":[0,0,-1,0,0,-1,0,0,-1],"uv":[0,0,0.5,0.5,0,0,"NaN","NaN","NaN","NaN","NaN","NaN","NaN","NaN",1,1],"index":[0,1,2],"groups":[],"morph":[]}]},"morphout":{"materials":[{"type":"MeshPhongMaterial","name":"A","side":1,"flatShading":true,"color":[1,0,0],"emissive":[0,0,0],"specular":[0.005605391621829108,0.005605391621829108,0.005605391621829108],"emissiveIntensity":1,"shininess":30,"opacity":1,"transparent":false,"reflectivity":1,"combine":0,"refractionRatio":0.98,"bumpScale":1,"normalScale":[1,1]}],"meshes":[{"type":"Mesh","name":"L","pivot":null,"material":{"type":"MeshPhongMaterial","name":"A","side":1,"flatShading":true,"color":[1,0,0],"emissive":[0,0,0],"specular":[0.005605391621829108,0.005605391621829108,0.005605391621829108],"emissiveIntensity":1,"shininess":30,"opacity":1,"transparent":false,"reflectivity":1,"combine":0,"refractionRatio":0.98,"bumpScale":1,"normalScale":[1,1]},"children":[],"position":[0,0,0,-1,0,0,0,1,0],"normal":[0,0,-1,0,0,-1,0,0,-1],"uv":[0,0,0,0,0,0],"index":[0,1,2],"groups":[],"morph":[{"name":"m","array":[0,0,0,-0.5,0.5,-0.5,0,1,0]}]}]},"layer_utf":{"materials":[{"type":"MeshPhongMaterial","name":"A","side":1,"flatShading":true,"color":[1,1,1],"emissive":[0,0,0],"specular":[0.005605391621829108,0.005605391621829108,0.005605391621829108],"emissiveIntensity":1,"shininess":30,"opacity":1,"transparent":false,"reflectivity":1,"combine":0,"refractionRatio":0.98,"bumpScale":1,"normalScale":[1,1]}],"meshes":[{"type":"Mesh","name":"\u00e9\ufffd","pivot":null,"material":{"type":"MeshPhongMaterial","name":"A","side":1,"flatShading":true,"color":[1,1,1],"emissive":[0,0,0],"specular":[0.005605391621829108,0.005605391621829108,0.005605391621829108],"emissiveIntensity":1,"shininess":30,"opacity":1,"transparent":false,"reflectivity":1,"combine":0,"refractionRatio":0.98,"bumpScale":1,"normalScale":[1,1]},"children":[],"position":[0,0,0,-1,0,0,0,1,0],"normal":[0,0,-1,0,0,-1,0,0,-1],"uv":[0,0,0,0,0,0],"index":[0,1,2],"groups":[],"morph":[]}]},"side9":{"materials":[{"type":"MeshPhongMaterial","name":"A","side":0,"flatShading":true,"color":[1,1,1],"emissive":[0,0,0],"specular":[0.005605391621829108,0.005605391621829108,0.005605391621829108],"emissiveIntensity":1,"shininess":30,"opacity":1,"transparent":false,"reflectivity":1,"combine":0,"refractionRatio":0.98,"bumpScale":1,"normalScale":[1,1]}],"meshes":[]},"smooth_neg":{"materials":[{"type":"MeshPhongMaterial","name":"A","side":1,"flatShading":true,"color":[1,1,1],"emissive":[0,0,0],"specular":[0.005605391621829108,0.005605391621829108,0.005605391621829108],"emissiveIntensity":1,"shininess":30,"opacity":1,"transparent":false,"reflectivity":1,"combine":0,"refractionRatio":0.98,"bumpScale":1,"normalScale":[1,1]}],"meshes":[]},"selfparent":{"materials":[],"meshes":[{"type":"Mesh","name":"L","pivot":null,"material":["undefined"],"children":[],"position":[0,0,0,-1,0,0,0,1,0],"normal":[0,0,-1,0,0,-1,0,0,-1],"uv":[0,0,0,0,0,0],"index":[0,1,2],"groups":[],"morph":[]}]},"pnts16":{"materials":[],"meshes":[{"type":"Mesh","name":"L","pivot":null,"material":["undefined"],"children":[],"position":[-1,2,3,-4,5,6],"normal":[0,0,0,0,0,0],"uv":[0,0,0,0],"index":[0,1,0],"groups":[],"morph":[]}]},"mesh_nosurf":{"materials":[],"meshes":[{"type":"Mesh","name":"L","pivot":null,"material":["undefined"],"children":[],"position":[0,0,0,-1,0,0,0,1,0],"normal":[0,0,-1,0,0,-1,0,0,-1],"uv":[0,0,0,0,0,0],"index":[0,1,2],"groups":[],"morph":[]}]},"transp":{"materials":[{"type":"MeshPhongMaterial","name":"A","side":1,"flatShading":true,"color":[1,1,1],"emissive":[0,0,0],"specular":[0.005605391621829108,0.005605391621829108,0.005605391621829108],"emissiveIntensity":1,"shininess":30,"opacity":1,"transparent":false,"reflectivity":1,"combine":0,"refractionRatio":0.98,"bumpScale":1,"normalScale":[1,1]}],"meshes":[]}}""")

@testset "LWO files load as LWOLoader loads them" begin
    _lw_with_textures() do dir
        fixtures = merge(Dict("lwo2" => _lw_lwo2(), "lwo3" => _lw_lwo3()), _lw_cases())
        for (name, j) in _LW_ORACLE
            asset = Diff3D.parse_lwo(fixtures[name]; base_path=dir * "/", model_name="model")
            @test asset isa Diff3D.LWOAsset
            @test length(asset.materials) == length(j["materials"])
            @test asset.material_names == [m["name"] for m in j["materials"]]
            for (m, jm) in zip(asset.materials, j["materials"])
                _lw_test_material(m, jm)
            end
            @test length(asset.meshes) == length(j["meshes"])
            for (o, jo) in zip(asset.meshes, j["meshes"])
                _lw_test_object(o, jo, asset.pivots)
            end
        end
        # 65284 points: point indices from 0xFF00 take four bytes
        big = _lw_form("LWO2", _lw_tags(["A"]), _lw_layr(0, "L"), _lw_pnts([(k, 0, k % 3) for k in 0:65283]),
                       _lw_pols([[0, 65282, 65283]]), _lw_ptag([0]), _lw2_surf("A"))
        mesh = only(Diff3D.parse_lwo(big).meshes)
        @test mesh.geometry.indices == [1, 65283, 65284]       # three.js: [0, 65282, 65283]
        @test mesh.geometry.positions[3*65282+1:end] == [-65282.0, 0.0, 2.0, -65283.0, 0.0, 0.0]
        # load_lwo and LWOLoader: the texture path and model name from the URL
        mkpath(joinpath(dir, "Objects"))
        file = joinpath(dir, "Objects", "m.lwo")
        write(file, _lw_lwo3())
        for asset in (Diff3D.load_lwo(file), Diff3D.LWOLoader(file))
            @test asset.meshes[1].children[end].name == "Objects/m_layer_1"
            @test size(asset.materials[1].map.data) == (2, 2, 3)
        end
        mkpath(joinpath(dir, "sub"))
        cp(file, joinpath(dir, "sub", "m.lwo"))
        @test_throws "was not found" Diff3D.load_lwo(joinpath(dir, "sub", "m.lwo"))   # textures resolve against sub/
    end
    # LWOLoader.load: the path before "Objects" (or "./") and the model name.
    for (url, (path, model)) in ("models/lwo/Objects/LWO3/Demo.lwo" => ("models/lwo/", "Objects/LWO3/Demo"),
                                 "a/b.c.lwo" => ("./", "a/b"), "x./y./z.lwo" => ("./", "z"), "Objects/a.lwo" => ("", "o"),
                                 "ObjectsObjects/q.lwo" => ("", "o"), "m/Objects/n/Objects/k.v.lwo" => ("m/", "Objects/n/Objects/k"),
                                 "aaa" => ("./", "aaa"), "dir/model" => ("./", "dir/model"), "" => ("./", ""), "a/./b.lwo" => ("./", "b"))
        @test Diff3D._lwo_url_parts(url) == (path, model)
    end
end

@testset "LWO input three.js throws on raises ArgumentError" begin
    cases = _lw_cases()
    messages = [
        "notform" => "does not start with a FORM", "lwob" => "not LWO2 or LWO3", "trunc" => "runs past the end",
        "trunc_mid" => "runs past the end", "emptytags" => "TAGS chunk is empty", "noptag" => "no PTAG SURF",
        "ptag_first" => "sets \"materialIndices\" on undefined", "nopols" => "reads \"points\" of undefined",
        "badparent" => "parent layer 5", "layer_emoji" => "refers to point 0 of 0", "noterm" => "no terminating zero",
        "proto_surf" => "Object.prototype key", "unknownform" => "does not fit in the file",
        "lines_nosurf" => "surface that is not defined", "l3_noncon" => "no node inputs",
        "l3_nofile" => "without a file name", "l3_nomatnode" => "reads \"attributes\" of undefined",
        "l3_nomaterial" => "reads \"Color\" of undefined", "l3_undefattr" => "reads \"maps\" of undefined",
        "badindex" => "refers to point 9 of 3", "nan" => "not a finite number", "mixed" => "not a multiple of three",
        "l3_wrap7" => "wrapping mode 7", "l3_text" => "Glossiness is undefined", "l3_opacity" => "opacity",
    ]
    for (name, message) in messages
        @test_throws message Diff3D.parse_lwo(cases[name])
        @test_throws ArgumentError Diff3D.parse_lwo(cases[name])
    end
    # A missing texture (three.js warns and leaves the texture empty).
    @test_throws "tex/a.png\" was not found" Diff3D.parse_lwo(_lw_lwo3(); base_path=mktempdir() * "/")
    # Counts larger than the data are refused before anything is allocated.
    huge = _lw_form("LWO3", _lw_cat("PNTS", _lw_u32(0xfffffff0), _lw_f(1, 2, 3)))
    @test_throws "runs past the end" Diff3D.parse_lwo(huge)
    @test @allocated(try Diff3D.parse_lwo(huge) catch end) < 1 << 20
    # Many one-point morph maps, each a copy of the layer's points: the built
    # geometry is bounded before it is allocated.
    morphs = _lw_form("LWO2", _lw_tags(["A"]), _lw_layr(0, "L"), _lw_pnts([(k, 0, 0) for k in 0:99_999]),
                      _lw_pols([[0, 1, 2]]), _lw_ptag([0]), (_lw_vmap("MORF", 3, "m$k", [(0, (1, 1, 1))]) for k in 1:500))
    @test_throws "would hold more than" Diff3D.parse_lwo(morphs)
    @test @allocated(try Diff3D.parse_lwo(morphs) catch end) < 64 << 20
    # Mutation fuzzes: edits, truncations, insertions and deletions, and
    # overwrites that keep the chunk layout.
    _lw_with_textures() do dir
        parse(b) = Diff3D.parse_lwo(b; base_path=dir * "/")
        seeds = [_lw_lwo2(), _lw_lwo3()]
        @test _lm_fuzz(parse, seeds, 1500, 20261133; alphabet=UInt8[0x00, 0x01, 0x02, 0x03, 0x04, 0xff, 0x41])
        rng = _LMRng(UInt64(20261134))
        ok = true
        for _ in 1:1500
            b = copy(seeds[_lm_rand(rng, 1:2)])
            for _ in 1:_lm_rand(rng, 1:3)
                b[_lm_rand(rng, 1:length(b))] = _lm_rand(rng, [0x00, 0x01, 0x02, 0x03, 0x04, 0xff, 0x41, _lm_rand(rng, UInt8)])
            end
            ok &= _lm_returns_or_argument_error(parse, b)
        end
        @test ok
    end
end

@testset "LWO reading is linear in the file" begin
    function grid(n)
        pts = [(i, j, 0.25 * ((i + j) % 4)) for j in 0:n-1 for i in 0:n-1]
        quads = [[j * n + i, j * n + i + 1, (j + 1) * n + i + 1, (j + 1) * n + i] for j in 0:n-2 for i in 0:n-2]
        tags = [isodd(j) ? 1 : 0 for j in 0:n-2 for i in 0:n-2]
        return _lw_form("LWO2", _lw_tags(["A", "B"]), _lw_layr(0, "grid"), _lw_pnts(pts), _lw_pols(quads), _lw_ptag(tags),
                        _lw_vmap("TXUV", 2, "uv", [(k, (k / n^2, 0.5)) for k in 0:n^2-1]),
                        _lw_vmap("MORF", 3, "m", [(k, (0, 0, 0.1)) for k in 0:n^2-1]),
                        _lw2_surf("A", _lw_sub("COLR", _lw_f(1, 0, 0), _lw_u16(0))),
                        _lw2_surf("B", _lw_sub("COLR", _lw_f(0, 0, 1), _lw_u16(0))))
    end
    small, large = grid(30), grid(240)
    group = only(Diff3D.parse_lwo(large).meshes)
    # rows alternate A, B: slots A, B and (a return to slot 0 is a new slot) A
    @test [length(c.geometry.indices) for c in group.children] == [239 * 6, 119 * 239 * 6, 119 * 239 * 6]
    # 64 times the points: buffers grow, the number of allocations does not.
    @test _lm_allocations(Diff3D.parse_lwo, large) < 2 * _lm_allocations(Diff3D.parse_lwo, small)
    @test @allocated(Diff3D.parse_lwo(large)) < 80 * @allocated(Diff3D.parse_lwo(small))
end

# ---- review regressions ----

@testset "Collada setJointValue keeps the object's Euler order" begin
    # Oracle: three.js r186 ColladaLoader in headless Chromium on this document,
    # with every object's rotation reordered to ZYX (rotation.reorder) before
    # kinematics.setJointValue('h', 37.5); H1.matrix.compose(position,
    # quaternion, scale) afterwards.
    dae = """<?xml version="1.0"?>
<COLLADA xmlns="http://www.collada.org/2005/11/COLLADASchema" version="1.5.0"><asset><unit meter="1"/><up_axis>Y_UP</up_axis></asset><library_kinematics_models><kinematics_model id="km"><technique_common><joint sid="h"><revolute sid="h_ax"><axis>0.6 0 0.8</axis><limits><min>-170</min><max>170</max></limits></revolute></joint></technique_common></kinematics_model></library_kinematics_models><library_visual_scenes><visual_scene id="vs" name="vs"><node id="h1" name="H1"><translate>1 0 0</translate><rotate>0 1 0 70</rotate><rotate sid="h_r">0.6 0 0.8 0</rotate><scale>2 2 2</scale></node></visual_scene></library_visual_scenes><scene><instance_visual_scene url="#vs"/><instance_kinematics_scene url="#ks"><bind_joint_axis target="h1/h_r"><axis><param>k_inst_h_axis0</param></axis></bind_joint_axis></instance_kinematics_scene></scene></COLLADA>"""
    asset = Diff3D.parse_collada(dae)
    h1 = only(_lm_named(asset.scene, "H1"))
    r = Diff3D.get_rotation(h1)
    h1.rotation = Diff3D.euler_from_quaternion(Diff3D.quat_from_euler(r.x, r.y, r.z; order=r.order), :ZYX)
    Diff3D.collada_set_joint_value!(asset, "h", 37.5)
    # Object3D's quaternion onChange sets the rotation in its own order.
    @test Diff3D.get_rotation(h1).order == :ZYX
    three = [0.7799902844208411, 0.9740182864139532, -1.5629790574221787, 0, 0.3533244732691728, 1.5867066805824703,
             1.165128201694569, 0, 1.807422743244689, -0.7305137148104648, 0.44673564853910874, 0, 1, 0, 0, 1]
    @test maximum(abs.(collect(Diff3D.compute_local_matrix(h1).e) .- three)) < 1e-12
end

@testset "ColladaAsset(scene, animations) converts as the two-field constructor did" begin
    s = Scene(; name="s")
    clip = AnimationClip("c", 1.0, Diff3D.KeyframeTrack[])
    a = ColladaAsset(s, Any[clip])
    @test a.scene === s && a.animations == [clip] && a.animations isa Vector{AnimationClip}
    @test a.kinematics === nothing
    @test ColladaAsset(s, AnimationClip[], nothing).kinematics === nothing
end

@testset "3MF beam lengths use the float32 vertices as ThreeMFLoader does" begin
    # Oracle: three.js r186 ThreeMFLoader in headless Chromium. meshData.vertices
    # is a Float32Array (3MFLoader.js:554), so the beam 0-1 is
    # Float32(0.7) = 0.699999988 long, under minlength 0.7, and skipped; beam
    # 0-2 (0.3) is skipped too, and only beam 0-3 is built: 144 vertices.
    verts = _lm_vertices([(0.0, 0.0, 0.0), (0.7, 0.0, 0.0), (0.0, 0.3, 0.0), (0.0, 0.0, 1.1)])
    model = _lm_3mf_model("<object id=\"1\" type=\"model\"><mesh>$verts<triangles/>" *
                          _lm_lat("radius=\"0.05\" minlength=\"0.7\"", _lm_beams([(0, 1), (0, 2), (0, 3)])) *
                          "</mesh></object>", "<item objectid=\"1\"/>")
    meshes = _lm_meshes(Diff3D.parse_3mf(_lm_3mf(model)))
    @test sum(m -> m.geometry.n_vertices, meshes) == 144
end

@testset "LWO reading allocates a small multiple of its result" begin
    # The chunk arrays are sized by a counting pass instead of grown, and the
    # layer's single object takes over its arrays: about 2.9 times the result
    # buffers on Julia 1.10 and 1.13 (5.2 times before).
    n = 240
    pts = [(i, j, 0.25 * ((i + j) % 4)) for j in 0:n-1 for i in 0:n-1]
    quads = [[j * n + i, j * n + i + 1, (j + 1) * n + i + 1, (j + 1) * n + i] for j in 0:n-2 for i in 0:n-2]
    file(tags, names) = _lw_form("LWO2", _lw_tags(names), _lw_layr(0, "grid"), _lw_pnts(pts), _lw_pols(quads), _lw_ptag(tags),
                                 _lw_vmap("TXUV", 2, "uv", [(k, (k / n^2, 0.5)) for k in 0:n^2-1]),
                                 _lw_vmap("MORF", 3, "m", [(k, (0, 0, 0.1)) for k in 0:n^2-1]),
                                 (_lw2_surf(s, _lw_sub("COLR", _lw_f(1, 0, 0), _lw_u16(0))) for s in names)...)
    function result_bytes(asset)
        total = 0
        Diff3D.traverse(only(asset.meshes), o -> begin
            o isa Diff3D.Mesh || return
            g = o.geometry
            total += sizeof(g.positions) + sizeof(g.normals) + sizeof(g.uvs) + sizeof(g.indices)
            total += sum(a -> sizeof(a.data), values(g.attributes); init=0)
        end)
        return total
    end
    for data in (file([isodd(j) ? 1 : 0 for j in 0:n-2 for i in 0:n-2], ["A", "B"]), file(zeros(Int, (n - 1)^2), ["A"]))
        asset = Diff3D.parse_lwo(data)
        @test @allocated(Diff3D.parse_lwo(data)) < 3.75 * result_bytes(asset)
    end
end
