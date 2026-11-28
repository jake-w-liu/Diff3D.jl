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
        # Infinity in three.js: a beam of length 1 whose midpoint is past
        # floatmax; NaN in three.js: a length whose square overflows
        "too large to represent" => _lm_3mf_model(
            "<object id=\"1\" type=\"model\"><mesh>" * _lm_vertices([("1e308", 0, 0), ("1e308", 1, 0)]) *
            _lm_lat("radius=\"1\"", _lm_beams([(0, 1)])) * "</mesh></object>", "<item objectid=\"1\"/>"),
        "beam 0 has length Inf" => _lm_3mf_model(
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
