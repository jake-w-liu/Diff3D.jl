using Test, Diff3D

# Animation completeness against three.js r186 (0.186.0): Bezier keyframes, Boolean and
# String tracks, the public interpolants, PropertyBinding, AnimationObjectGroup,
# zero-length clips and the remaining AnimationMixer/Action/Clip/Utils members. Oracle
# numbers were printed by three.js r186 under node, with Float64Array key buffers
# (KeyframeTrack.prototype.TimeBufferType/ValueBufferType patched) so that they hold the
# interpolant arithmetic only; file:line references are to src/ of that tree.

# The viewer page with the optional animation groups on, and its top-level functions.
_ac_viewer_html(; features...) =
    Diff3D._webgl_html("{\"cases\":[]}", "animation-complete";
                       viewer_features=merge(Diff3D._WEB_NO_VIEWER_FEATURES, (; features...)))

function _ac_viewer_function(html::AbstractString, name::AbstractString)
    lines = split(html, '\n')
    first = findfirst(line -> startswith(line, "  function $name("), lines)
    first === nothing && error("viewer function $name not found")
    endswith(rstrip(lines[first]), "}") && return String(lines[first])
    last = findnext(==("  }"), lines, first + 1)
    last === nothing && error("viewer function $name is not closed")
    return join(lines[first:last], "\n")
end

function _ac_viewer_const(html::AbstractString, name::AbstractString)
    for line in split(html, '\n')
        startswith(line, "  const $name=") && return String(line)
    end
    error("viewer const $name not found")
end

# Runs `body` (JavaScript printing JSON) under node after the named viewer functions and
# consts; nothing when node is not installed.
function _ac_node_json(html::AbstractString, names, body::AbstractString)
    node = Sys.which("node")
    node === nothing && return nothing
    consts = ("mix", "mix3", "sub3", "scale3", "add3", "scaleN", "addN", "mixN", "norm4")
    prelude = join((_ac_viewer_const(html, n) for n in consts if occursin("  const $n=", html)), "\n")
    path = tempname() * ".js"
    try
        write(path, prelude * "\n" *
                    join((_ac_viewer_function(html, n) for n in names
                          if occursin("  function $n(", html)), "\n") * "\n" * body)
        return Diff3D._json_parse(read(`$node $path`, String))
    finally
        rm(path; force=true)
    end
end

_ac_flat(x::Vec3) = [x.x, x.y, x.z]
_ac_flat(x::Quaternion) = [x.x, x.y, x.z, x.w]
_ac_flat(x::Real) = [Float64(x)]
_ac_flat(x::AbstractVector) = Float64.(x)

function _ac_frames!(mixer, n)
    for _ in 1:n
        mixer_update!(mixer, 1 / 60)
    end
    return mixer
end

# ---------------------------------------------------------------------------------------
# 1. Bezier interpolation
# ---------------------------------------------------------------------------------------

# Seven random keys with random control points (some reaching past the neighbouring key,
# so the Newton step's clamp to [0, 1] acts), sampled at 37 times in and around the keys.
const _BZ_TIMES = [0.529, 0.874, 1.084, 1.621, 1.743, 2.678, 2.756]
const _BZ_VALS = [1.933921, -0.997124, -1.747467, 0.954291, 0.081828, -0.835446, 1.067116]
const _BZ_INS = [0.436222, 3.153168, 0.770658, -1.18367, 1.057311, -2.488184, 1.374297, 0.278226, 1.74138, 0.691588, 2.507435, -0.404403, 2.741163, 0.885118]
const _BZ_OUTS = [0.714995, 2.957767, 0.931007, -0.573892, 1.284046, -1.209834, 1.65101, 0.08123, 2.093429, 0.043598, 2.723839, -1.323713, 2.863582, 0.699021]
const _BZ_VV = [-0.242336, 0.956154, 0.526171, -0.085462, 0.846245, -0.390128, 0.072307, 0.949126, -0.500818, 0.40921, 0.211854, 0.423613, 0.493838, -0.041079, 0.683574, 0.108097, 0.755639, -0.245401, 0.816154, -0.428035, 0.936143]
const _BZ_VIN = [-0.064883, -0.8095, 0.056406, 1.659744, 0.068964, -0.173301, 0.683153, -0.941074, 0.494588, 1.379356, 0.496853, 0.054273, 0.87513, -0.91452, 1.020096, 1.928496, 1.004921, 0.26439, 1.09041, 0.192401, 1.098133, 0.188316, 1.278078, 1.090466, 1.685912, 0.735941, 1.629974, 0.936983, 1.663467, 1.382622, 1.734505, 0.835662, 2.619368, 0.658344, 1.815168, -0.974051, 2.665773, 1.700699, 2.717914, 0.477255, 2.684664, 0.590519]
const _BZ_VOUT = [0.607268, -1.112356, 0.59531, 0.006715, 0.73017, 0.611049, 1.035414, -0.519013, 1.051561, 1.043406, 0.877836, -0.016937, 1.708244, 0.807447, 1.117918, 1.765857, 1.138865, -0.419486, 1.629726, -0.266269, 1.681959, -0.577427, 1.752235, 0.368394, 2.15521, 0.560403, 1.889679, -0.420433, 2.527964, 0.050126, 2.743788, -0.792042, 2.757716, 1.324129, 2.696655, -0.890847, 2.865059, 1.270831, 2.963916, -0.502478, 2.912068, 0.19123]
const _BZ_QT = [0.529, 0.5698, 0.6443, 0.7277, 0.7707, 0.7905, 0.874, 0.9131, 0.998, 1.0702, 1.084, 1.228, 1.4908, 1.621, 1.743, 1.7492, 1.781, 1.791, 1.9034, 2.0257, 2.0731, 2.1352, 2.2278, 2.3859, 2.4242, 2.4795, 2.5473, 2.57, 2.5815, 2.5895, 2.6256, 2.67, 2.678, 2.756, 2.875, 2.8773, 2.9531]
const _BZ_THREE_NUM = [1.933921, 2.083011188414072, 1.899812754963415, 0.8661091937655245, 0.07677764161302042, -0.2773596435225363, -0.997124, -0.9757541071671839, -1.5516025911797835, -1.9087021626865446, -1.747467, -1.134581634132357, 0.47092509753921696, 0.954291, 0.081828, 0.08110974828310624, 0.0761408769171851, 0.07414665097208083, 0.038634097389969174, -0.024741206997319604, -0.055695268318190314, -0.1014849756004263, -0.18083110429088112, -0.3491014382212625, -0.3969707489528725, -0.47200297506344135, -0.5755637129731861, -0.6137895979286172, -0.6339786777564854, -0.6483825471566792, -0.7176323850487909, -0.8156478242701897, -0.835446, 1.067116, 1.067116, 1.067116, 1.067116]
const _BZ_THREE_VEC = [-0.242336, 0.956154, 0.526171, -0.6008464985645646, 0.6607467097660303, 0.5345763087249616, -0.8168167560146234, 0.9250386751861779, 0.17454155176002817, -0.6685560350094129, 0.9728695220524717, -0.15338703421501368, -0.520093545710688, 0.9553499393231637, -0.2411006337575639, -0.4431031039679325, 0.9408636486455199, -0.27496743189028433, -0.085462, 0.846245, -0.390128, -0.21160063915550026, 0.9061493367263515, -0.08131890208373087, -0.3616445675701902, 1.2037749485158844, -0.0544710435721609, 0.006559567950106829, 1.1515883109115204, -0.38121903216409964, 0.072307, 0.949126, -0.500818, 0.2443046120643709, 0.6571388214112412, 0.17980063971711438, 0.3662671014414251, 0.24246119365664695, 0.5845914764798884, 0.40921, 0.211854, 0.423613, 0.493838, -0.041079, 0.683574, 0.4948654081654226, -0.05553359478961041, 0.6785372300934832, 0.5010296147774393, -0.0993410612284148, 0.6515984628859625, 0.5033125141854476, -0.10689280308973519, 0.6427206181578826, 0.5464081387039588, -0.10881653582151506, 0.5261164223220214, 0.5944075533718265, -0.03423017019551435, 0.3426870076343936, 0.5694049916266761, 0.0054188444151872725, 0.23973973736022355, 0.5267919836293218, 0.06364982152161916, 0.0347719062166476, 0.45725249200842366, 0.16096723101457258, -0.470768971616321, 0.33469273359566837, 0.3491459110454794, -0.4621070853053916, 0.30487302216746026, 0.3981720252977024, -0.43946920235464315, 0.2618462176893738, 0.4710793101692772, -0.4022318086440054, 0.20918918476595666, 0.5638144238096545, -0.35172172916026845, 0.19158951071581284, 0.5957072541783919, -0.3339557829190538, 0.18267978075972724, 0.612035809136326, -0.32482310439485207, 0.176484319724414, 0.6234658596116514, -0.31842151207379077, 0.1485547295367444, 0.675841152555323, -0.28908710109442803, 0.11426728216328351, 0.7428123797999983, -0.2521446412378639, 0.108097, 0.755639, -0.245401, 0.816154, -0.428035, 0.936143, 0.816154, -0.428035, 0.936143, 0.816154, -0.428035, 0.936143, 0.816154, -0.428035, 0.936143]
const _BZ_THREE_SINGLE = [[-0.242336, 0.956154, 0.526171, 1.933921, -0.242336, 0.956154], [-0.242336, 0.956154, 0.526171, 1.933921, -0.242336, 0.956154], [-0.6915233432020567, 0.9736335360988292, -0.1348794519623122, 0.9963351464839814, -0.6915233432020567, 0.9736335360988292], [0.2345955161229198, 0.682719367754093, 0.1475577723048654, -1.1801747479410698, 0.2345955161229198, 0.682719367754093], [0.5964064306792526, -0.038671563139426504, 0.3533973707819268, -0.021254178391491244, 0.5964064306792526, -0.038671563139426504], [-0.242336, 0.956154, 0.526171, 1.933921, -0.242336, 0.956154], [-0.242336, 0.956154, 0.526171, 1.933921, -0.242336, 0.956154], [-0.2755591652610365, 1.2950331241608255, -0.09457486363795914, -1.6742921129852644, -0.2755591652610365, 1.2950331241608255], [0.5528983992339501, -0.10447316023493107, 0.5131410656821953, 0.03411729989422436, 0.5528983992339501, -0.10447316023493107], [-0.15676392747882947, 0.8679795171658364, -0.37075787220908374, -0.9918652268445447, -0.15676392747882947, 0.8679795171658364]]
const _BZ_THREE_MULTI = [[0.12459840000000003, 0.33369239999999983, 0.4757026, 1.5603525999999999, -0.10540159999999998, 0.6536924], [0.01359840000000005, 0.5556923999999999, 0.5127026, 1.5603525999999999, -0.10540159999999998, 0.6536924], [-0.3309140059212339, 0.7161801216592973, 0.1410723288226127, 0.9978010878903888, -0.37491400592123403, 0.6641801216592975], [0.07475730967375184, 0.8416316206524558, 0.36053466338291923, -0.30810484876464184, 0.18075730967375186, 0.4896316206524558], [0.5018438584075515, -0.01120293788365589, 0.414038422469156, 0.3872474929651053, 0.39784385840755154, 0.05679706211634411], [0.11859839999999999, 0.3456923999999999, 0.4777026, 1.5603525999999999, -0.10540159999999998, 0.6536924], [0.1035984, 0.37569239999999987, 0.4827025999999999, 1.5603525999999999, -0.10540159999999998, 0.6536924], [-0.09633549915662187, 0.9390198744964952, 0.1702550818172245, -0.6045752677911586, -0.1253354991566219, 0.8570198744964952], [0.5807390395403701, -0.26068389614095866, 0.4748846394093171, 0.42047037993653463, 0.37173903954037, 0.01731610385904138], [0.09494164351270237, 0.4427877102995017, -0.03545472332545024, -0.19511913610672682, -0.054058356487297676, 0.6007877102995018]]
const _BZ_THREE_CLIP_JSON = "{\"name\":\"bz\",\"duration\":2,\"tracks\":[{\"name\":\"obj.position\",\"times\":[0,0.5,1.25,2],\"values\":[0.25,-0.5,1,1.5,0.75,-0.25,-1,0.5,0.125,0.5,0,2],\"interpolation\":2303,\"settings\":{\"inTangents\":[-0.125,0.75,-0.125,0,-0.125,1.5,0.375,2,0.375,1.25,0.375,0.25,1.125,-0.5,1.125,1,1.125,0.625,1.875,1,1.875,0.5,1.875,2.5],\"outTangents\":[0.25,-0.125,0.25,-0.875,0.25,0.625,0.75,1.125,0.75,0.375,0.75,-0.625,1.5,-1.375,1.5,0.125,1.5,-0.25,2.25,0.125,2.25,-0.375,2.25,1.625]},\"type\":\"vector\"},{\"name\":\"light.intensity\",\"times\":[0,0.5,1.25,2],\"values\":[1,3,0.5,2],\"interpolation\":2303,\"settings\":{\"inTangents\":[-0.0625,2,0.4375,4,1.1875,1.5,1.9375,3],\"outTangents\":[0.1875,0.25,0.6875,2.25,1.4375,-0.25,2.1875,1.25]},\"type\":\"number\"},{\"name\":\"mesh.morphTargetInfluences\",\"times\":[0,0.5,1.25,2],\"values\":[0,1,1,0.5,0.25,0,0.5,0.75],\"interpolation\":2303,\"settings\":{\"inTangents\":[-0.125,0.25,-0.125,1.25,0.375,1.25,0.375,0.75,1.125,0.5,1.125,0.25,1.875,0.75,1.875,1],\"outTangents\":[0.125,-0.25,0.125,0.75,0.625,0.75,0.625,0.25,1.375,0,1.375,-0.25,2.125,0.25,2.125,0.5]},\"type\":\"number\"},{\"name\":\"mesh.map.offset\",\"times\":[0,0.5,1.25,2],\"values\":[0,0,0.5,0.25,0.75,-0.5,1,1],\"interpolation\":2303,\"settings\":{\"inTangents\":[-0.125,0.125,-0.125,0.125,0.375,0.625,0.375,0.375,1.125,0.875,1.125,-0.375,1.875,1.125,1.875,1.125],\"outTangents\":[0.125,-0.125,0.125,-0.125,0.625,0.375,0.625,0.125,1.375,0.625,1.375,-0.625,2.125,0.875,2.125,0.875]},\"type\":\"vector\"}],\"uuid\":\"u\",\"blendMode\":2500,\"userData\":\"{}\"}"

_bz_n() = length(_BZ_TIMES)
_bz_vecs() = [Vec3(_BZ_VV[3i - 2], _BZ_VV[3i - 1], _BZ_VV[3i]) for i in 1:_bz_n()]
# Stride-2 tangents: the first two components of each key's three.
_bz_pairs2(t) = [t[6(i - 1) + j] for i in 1:_bz_n() for j in 1:4]

function _bz_scene()
    obj = Group()
    light = PointLight()
    light.intensity = 1.0
    mesh = Mesh(BoxGeometry(), MeshBasicMaterial(); morph_target_influences=[0.1, 0.2],
                morph_target_names=["a", "b"])
    n = _bz_n()
    clip = AnimationClip("bz", AbstractKeyframeTrack[
        KeyframeTrack(obj, :position, copy(_BZ_TIMES), _bz_vecs(); interpolation=:bezier,
                      in_tangents=_BZ_VIN, out_tangents=_BZ_VOUT),
        NumberKeyframeTrack(light, :intensity, copy(_BZ_TIMES), _BZ_VALS; interpolation=:bezier,
                            in_tangents=_BZ_INS, out_tangents=_BZ_OUTS),
        MorphWeightsKeyframeTrack(mesh, :morph_target_influences, copy(_BZ_TIMES),
                                  [[_BZ_VV[3i - 2], _BZ_VV[3i - 1]] for i in 1:n];
                                  interpolation=:bezier, in_tangents=_bz_pairs2(_BZ_VIN),
                                  out_tangents=_bz_pairs2(_BZ_VOUT)),
    ])
    lin = AnimationClip("lin", AbstractKeyframeTrack[
        KeyframeTrack(obj, :position, [0.0, 1.5], [Vec3(1.0, -1.0, 0.5), Vec3(-0.5, 2.0, 1.0)])])
    return obj, light, mesh, clip, lin
end

const _BZ_DTS = [0.1, 0.37, 0.25, 0.5, 0.8, 1.1, 0.05, 0.6, 0.9, 1.7]
_bz_state(obj, light, mesh) = [obj.position.x, obj.position.y, obj.position.z, light.intensity,
                               mesh.morph_target_influences...]

@testset "Bezier tracks sample bit for bit like three.js BezierInterpolant" begin
    obj, light, mesh, clip, _ = _bz_scene()
    vector, number, weights = clip.tracks
    # BezierInterpolant.interpolate_ (BezierInterpolant.js:22-80) through Interpolant.evaluate,
    # into a Float64Array result: three.js values, compared with === (Object.is).
    @test [sample_track(number, t) for t in _BZ_QT] == _BZ_THREE_NUM
    @test [c for t in _BZ_QT for c in _ac_flat(sample_track(vector, t))] == _BZ_THREE_VEC
    # Morph weights read the same control points as the vector track's x and y.
    @test [sample_track(weights, t) for t in _BZ_QT] ==
          [_ac_flat(sample_track(vector, t))[1:2] for t in _BZ_QT]
    # Outside the keys the end values hold; on a key the curve passes through it.
    @test sample_track(number, _BZ_TIMES[1] - 1) == _BZ_VALS[1]
    @test sample_track(number, _BZ_TIMES[end] + 1) == _BZ_VALS[end]
    @test all(sample_track(number, _BZ_TIMES[i]) == _BZ_VALS[i] for i in 1:_bz_n())
end

@testset "Bezier tracks in both mixers match three.js AnimationMixer" begin
    # One action (AnimationMixer) and two weighted actions (AnimationActionMixer, the Bezier
    # clip at 0.6 and a linear clip at 0.3 on the same position), repeating across the clip
    # end; three.js state after each update.
    obj, light, mesh, clip, lin = _bz_scene()
    m = AnimationMixer(clip)
    for (dt, want) in zip(_BZ_DTS, _BZ_THREE_SINGLE)
        mixer_update!(m, dt)
        @test _bz_state(obj, light, mesh) == want
    end
    obj, light, mesh, clip, lin = _bz_scene()
    mm = Diff3D.AnimationActionMixer()
    a = Diff3D.mixer_clip_action(mm, clip)
    b = Diff3D.mixer_clip_action(mm, lin)
    Diff3D.action_play!(a); Diff3D.action_play!(b)
    Diff3D.action_set_effective_weight!(a, 0.6)
    Diff3D.action_set_effective_weight!(b, 0.3)
    for (dt, want) in zip(_BZ_DTS, _BZ_THREE_MULTI)
        mixer_update!(mm, dt)
        # Exact but for one ulp of the linear clip's lerp (Diff3D's a + (b - a) * t).
        @test _bz_state(obj, light, mesh) ≈ want atol=1e-15
    end
    if Base.JLOptions().opt_level > 0
        _ac_frames!(mm, 5)
        @test (@allocated _ac_frames!(mm, 50)) == 0
        _ac_frames!(m, 5)
        @test (@allocated _ac_frames!(m, 50)) == 0
    end
end

@testset "Bezier tracks need their tangents and reject what three.js cannot mean" begin
    o = Group()
    t = [0.0, 1.0]
    v = [Vec3(0.0, 0.0, 0.0), Vec3(1.0, 1.0, 1.0)]
    # three.js falls back to linear without settings (BezierInterpolant.js:36-48); Diff3D
    # requires them, two numbers per component and key.
    @test_throws ArgumentError KeyframeTrack(o, :position, t, v; interpolation=:bezier)
    @test_throws ArgumentError KeyframeTrack(o, :position, t, v; interpolation=:bezier,
                                             in_tangents=zeros(6), out_tangents=zeros(12))
    @test_throws ArgumentError NumberKeyframeTrack(o, :visible, t, [0.0, 1.0]; interpolation=:bezier,
                                                   in_tangents=[0.0, NaN, 1.0, 1.0],
                                                   out_tangents=zeros(4))
    # Tangents are read only by InterpolateBezier.
    @test_throws ArgumentError NumberKeyframeTrack(o, :visible, t, [0.0, 1.0];
                                                   in_tangents=zeros(4), out_tangents=zeros(4))
    # A quaternion Bezier would be an unnormalized component-wise quaternion.
    @test_throws ArgumentError QuaternionKeyframeTrack(o, :quaternion, t,
                                                       [Quaternion(0.0, 0.0, 0.0, 1.0),
                                                        Quaternion(0.0, 0.0, 0.0, 1.0)],
                                                       :bezier)
    tr = NumberKeyframeTrack(o, "position[y]", t, [0.0, 2.0]; interpolation=:bezier,
                             in_tangents=[-0.5, 0.0, 0.75, 2.0], out_tangents=[0.25, 0.0, 1.5, 2.0])
    @test tr.component == 2 && tr.interpolation === :bezier
    @test track_validate(tr)
    tr.in_tangents[2] = Inf
    @test !track_validate(tr)
end

@testset "Bezier tracks through the track and clip utilities" begin
    obj, light, mesh, clip, _ = _bz_scene()
    vector, number, weights = clip.tracks
    samples(tr, ts) = [_ac_flat(sample_track(tr, t)) for t in ts]
    inner = [0.9, 1.0, 1.3, 1.6, 1.7]
    # clone copies the tangents (KeyframeTrack.clone, KeyframeTrack.js:620-640).
    c = clone(number)
    @test c.in_tangents == number.in_tangents && c.in_tangents !== number.in_tangents
    # track_scale! scales the control-point times with the keys (scaleTangentTimes,
    # KeyframeTrack.js:646-656): the scaled curve is the original at t / 2.
    s = clone(number)
    track_scale!(s, 2.0)
    @test s.in_tangents[1:2:end] == 2 .* number.in_tangents[1:2:end]
    @test s.in_tangents[2:2:end] == number.in_tangents[2:2:end]
    @test samples(s, 2 .* inner) == samples(number, inner)
    # track_shift! moves them too, so the shifted curve is the original one later.
    h = clone(number)
    track_shift!(h, 0.25)
    @test h.out_tangents[1:2:end] == number.out_tangents[1:2:end] .+ 0.25
    @test samples(h, inner .+ 0.25) ≈ samples(number, inner) atol=1e-12
    # trim keeps each kept key's tangents with it, so the kept segments are unchanged.
    tt = track_trim(number, 0.8, 1.7)
    @test tt.times == _BZ_TIMES[2:4]
    @test tt.in_tangents == number.in_tangents[3:8]
    @test samples(tt, [0.9, 1.0, 1.3, 1.6]) == samples(number, [0.9, 1.0, 1.3, 1.6])
    # optimize keeps every Bezier key (their tangents shape the neighbouring segments).
    flat = NumberKeyframeTrack(obj, :visible, [0.0, 1.0, 2.0], [1.0, 1.0, 1.0]; interpolation=:bezier,
                               in_tangents=[-0.5, 1.0, 0.5, 3.0, 1.5, 1.0],
                               out_tangents=[0.5, 1.0, 1.5, -1.0, 2.5, 1.0])
    @test track_optimize(flat) === flat
    # subclip (AnimationUtils.subclip) keeps the tangents of the kept keys and shifts
    # them with the keys to start at 0.
    sub = clip_subclip(clip, "sub", 24, 52, 30)          # frames [24, 52) -> keys 2..4
    st = sub.tracks[2]
    @test st.times ≈ _BZ_TIMES[2:4] .- _BZ_TIMES[2] atol=1e-15
    @test samples(st, [0.1, 0.3, 0.6]) ≈ samples(number, [0.1, 0.3, 0.6] .+ _BZ_TIMES[2]) atol=1e-12
    # makeClipAdditive subtracts the reference from the keys and the control-point values,
    # so the additive curve is the original minus the reference.
    add = clip_make_additive(clip, 0, clip, 30)
    @test add.blend_mode === :additive
    ref = _BZ_VALS[1]
    @test [sample_track(add.tracks[2], t) for t in inner] ≈
          [sample_track(number, t) - ref for t in inner] atol=1e-12
    @test add.tracks[1].in_tangents[1:2:end] == vector.in_tangents[1:2:end]
    @test samples(add.tracks[3], inner) ≈
          [w .- weights.values[1] for w in samples(weights, inner)] atol=1e-12
end

@testset "Bezier tracks round-trip through three.js clip JSON" begin
    function scene()
        root = Group(); root.name = "root"
        obj = Group(); obj.name = "obj"; add!(root, obj)
        light = PointLight(); light.name = "light"; add!(root, light)
        mesh = Mesh(BoxGeometry(), MeshBasicMaterial(; map=Texture(fill(0.5, 2, 2, 4)));
                    morph_target_influences=[0.0, 0.0], morph_target_names=["a", "b"])
        mesh.name = "mesh"; add!(root, mesh)
        return root, obj, light, mesh
    end
    root, obj, light, mesh = scene()
    times = [0.0, 0.5, 1.25, 2.0]
    tan(ts, vs, dx, dy) = Float64[x for (t, v) in zip(ts, vs) for x in (t + dx, v + dy)]
    vecs = [Vec3(0.25, -0.5, 1.0), Vec3(1.5, 0.75, -0.25), Vec3(-1.0, 0.5, 0.125), Vec3(0.5, 0.0, 2.0)]
    flatv = [c for v in vecs for c in (v.x, v.y, v.z)]
    tv = repeat(times; inner=3)
    offs = [0, 0, 0, 0.5, 0.25, 0, 0.75, -0.5, 0, 1, 1, 0]
    clip = AnimationClip("bz", AbstractKeyframeTrack[
        KeyframeTrack(obj, :position, copy(times), vecs; interpolation=:bezier,
                      in_tangents=tan(tv, flatv, -0.125, 0.5), out_tangents=tan(tv, flatv, 0.25, -0.375)),
        NumberKeyframeTrack(light, :intensity, copy(times), [1.0, 3.0, 0.5, 2.0]; interpolation=:bezier,
                            in_tangents=tan(times, [1.0, 3.0, 0.5, 2.0], -0.0625, 1.0),
                            out_tangents=tan(times, [1.0, 3.0, 0.5, 2.0], 0.1875, -0.75)),
        MorphWeightsKeyframeTrack(mesh, :morph_target_influences, copy(times),
                                  [[0.0, 1.0], [1.0, 0.5], [0.25, 0.0], [0.5, 0.75]]; interpolation=:bezier,
                                  in_tangents=tan(repeat(times; inner=2), [0, 1, 1, .5, .25, 0, .5, .75], -0.125, 0.25),
                                  out_tangents=tan(repeat(times; inner=2), [0, 1, 1, .5, .25, 0, .5, .75], 0.125, -0.25)),
        KeyframeTrack(mesh, "map.offset", copy(times), [Vec3(offs[3i - 2], offs[3i - 1], 0.0) for i in 1:4];
                      interpolation=:bezier, in_tangents=tan(tv, offs, -0.125, 0.125),
                      out_tangents=tan(tv, offs, 0.125, -0.125)),
    ])
    json = clip_to_json(clip; root=root, uuid="u")
    # KeyframeTrack.toJSON (KeyframeTrack.js:63-100) writes InterpolateBezier and settings;
    # a two-component property keeps two tangent pairs per key.
    @test all(t["interpolation"] == 2303 for t in json["tracks"])
    @test json["tracks"][2]["settings"]["inTangents"] == Any[x for x in clip.tracks[2].in_tangents]
    @test length(json["tracks"][4]["settings"]["outTangents"]) == 2 * 2 * 4
    # Read back by Diff3D, the clip samples as written.
    qt = [-0.1, 0.0, 0.1, 0.37, 0.5, 0.8, 1.25, 1.6, 1.99, 2.0, 2.5]
    samples(c) = [[_ac_flat(sample_track(tr, t)) for tr in c.tracks] for t in qt]
    r2, _, _, _ = scene()
    # (The map offset is a Vec2: its third Diff3D component is not written.)
    two(s) = [[g[1:3]..., g[4][1:2]] for g in s]
    @test two(samples(clip_from_json(json, r2))) == two(samples(clip))
    # three.js r186 AnimationClip.parse of that JSON, evaluated into Float64Array results,
    # equals these samples to the last bit (checked under node), and its toJSON
    # (_BZ_THREE_CLIP_JSON) reads back to the same curves; the map offset's dropped third
    # component is zero after the round trip.
    r3, _, _, _ = scene()
    back = clip_from_json(Diff3D._json_parse(_BZ_THREE_CLIP_JSON), r3)
    @test all(tr.interpolation === :bezier for tr in back.tracks)
    got = samples(back); want = samples(clip)
    @test [g[1:3] for g in got] == [w[1:3] for w in want]
    @test [g[4][1:2] for g in got] == [w[4][1:2] for w in want]
    # fps scales the control-point times with the keys (AnimationClip.parse, scale).
    j2 = Diff3D._json_parse(_BZ_THREE_CLIP_JSON)
    j2["fps"] = 2
    r4, _, _, _ = scene()
    half = clip_from_json(j2, r4)
    @test half.tracks[2].in_tangents[1:2:end] == back.tracks[2].in_tangents[1:2:end] ./ 2
    @test sample_track(half.tracks[2], 0.4) == sample_track(back.tracks[2], 0.8)
    # Settings on a track that is not InterpolateBezier, and InterpolateBezier without
    # them or on a quaternion track, raise.
    bad = Diff3D._json_parse(_BZ_THREE_CLIP_JSON)["tracks"][2]
    delete!(bad, "interpolation")
    @test_throws ArgumentError track_from_json(bad, r4)
    bad = Diff3D._json_parse(_BZ_THREE_CLIP_JSON)["tracks"][2]
    delete!(bad, "settings")
    @test_throws ArgumentError track_from_json(bad, r4)
    q = Dict{String,Any}("name" => "obj.quaternion", "type" => "quaternion", "times" => Any[0, 1],
                         "values" => Any[0, 0, 0, 1, 0, 0, 0, 1], "interpolation" => 2303,
                         "settings" => Dict{String,Any}("inTangents" => Any[zeros(16)...],
                                                        "outTangents" => Any[zeros(16)...]))
    @test_throws ArgumentError track_from_json(q, r4)
end

@testset "the web player samples Bezier tracks as Julia does, and only pages that use them change" begin
    obj, light, mesh, clip, _ = _bz_scene()
    plain = _ac_viewer_html()
    full = _ac_viewer_html(; bezier_tracks=true)
    for (needle, replacement) in Diff3D._WEB_BEZIER_TRACK_REWRITES
        @test count(needle, plain) == 1
        @test !occursin(replacement, plain)
        @test occursin(replacement, full)
    end
    @test !occursin("bezierSample", plain)
    # Feature detection from the scene and from the exported data agree.
    scene = Scene(); add!(scene, obj); add!(scene, light); add!(scene, mesh)
    cam = PerspectiveCamera()
    feats(clips) = Diff3D._web_cases_viewer_features([WebGLExportCase("c", "C", "", scene; camera=cam,
                                                                      animations=clips)])
    @test feats([clip]).bezier_tracks
    lin = AnimationClip("l", AbstractKeyframeTrack[NumberKeyframeTrack(light, :intensity, [0.0, 1.0], [1.0, 2.0])])
    @test feats([lin]) == Diff3D._WEB_NO_VIEWER_FEATURES
    data = Diff3D._web_case_json(WebGLExportCase("c", "C", "", scene; camera=cam, animations=[clip]))
    @test Diff3D._web_data_viewer_features("{\"cases\":[" * data * "]}").bezier_tracks
    # Frame for frame: the viewer's clipTime and sampleTrack on the exported clip JSON
    # against _animation_loop_time and sample_track, over three loops.
    ts = collect(range(-0.3, 3 * clip.duration + 0.2; length=61))
    expected = [[_ac_flat(sample_track(tr, Diff3D._animation_loop_time(t, clip.duration, clip.loop,
                                                                          clip.repetitions,
                                                                          clip.clamp_when_finished)))
                 for tr in clip.tracks] for t in ts]
    body = """
    const clip=$(Diff3D._web_clip_json(clip)), ts=[$(join(repr.(ts), ","))];
    console.log(JSON.stringify(ts.map(t=>{ const ct=clipTime(clip,t); return clip.tracks.map(tr=>sampleTrack(tr,ct,cubicEndings(clip,t))); })));
    """
    r = _ac_node_json(full, ["hermite3", "catmull3", "hermiteN", "catmullN", "cubicInterpolant",
                             "slerp", "cubicBezier", "cubicBezierSlope", "solveBezierParameter",
                             "bezierSample", "sampleTrack", "clipTime", "cubicEndings"], body)
    if r !== nothing
        @test [[Float64.(v) for v in frame] for frame in r] == expected
    end
end

# ---------------------------------------------------------------------------------------
# 2. BooleanKeyframeTrack and StringKeyframeTrack
# ---------------------------------------------------------------------------------------

function _ds_scene()
    root = Group(); root.name = "root"
    box = Mesh(BoxGeometry(), MeshBasicMaterial()); box.name = "box"; add!(root, box)
    return root, box
end

_ds_state(box) = Any[box.visible, box.material.transparent, box.name]

_ds_clips(box) = (
    AnimationClip("a", 1.5, AbstractKeyframeTrack[
        Diff3D.BooleanKeyframeTrack(box, :visible, [0, 0.5, 1.2], [true, false, true]),
        Diff3D.BooleanKeyframeTrack(box, "material.transparent", [0, 0.3], [false, true]),
        Diff3D.StringKeyframeTrack(box, :name, [0, 0.7], ["box", "renamed"])]),
    AnimationClip("b", 1.0, AbstractKeyframeTrack[
        Diff3D.BooleanKeyframeTrack(box, :visible, [0, 0.4], [false, true]),
        Diff3D.StringKeyframeTrack(box, :name, [0, 0.6], ["other", "box"])]))

const _DS_DTS = [0, 0.2, 0.25, 0.3, 0.4, 0.35, 0.5, 0.45]

@testset "Boolean and String tracks are discrete tracks of Bool and string properties" begin
    _, box = _ds_scene()
    vis = Diff3D.BooleanKeyframeTrack(box, :visible, [0.0, 0.5, 1.0], [true, false, true])
    name = Diff3D.StringKeyframeTrack(box, :name, [0.0, 0.5], ["a", "b"])
    # DefaultInterpolation InterpolateDiscrete (BooleanKeyframeTrack.js:51,
    # StringKeyframeTrack.js:51): DiscreteInterpolant holds a key until the next.
    @test vis.interpolation === :step && name.interpolation === :step
    @test [sample_track(vis, t) for t in (-1.0, 0.0, 0.49, 0.5, 0.99, 1.0, 2.0)] ==
          [true, true, true, false, false, true, true]
    @test [sample_track(name, t) for t in (-1.0, 0.0, 0.5, 2.0)] == ["a", "a", "b", "b"]
    @test Diff3D.BooleanKeyframeTrack(box, "material.transparent", [0.0], [true]).property === :transparent
    @test track_value_size(vis) == 1 && track_value_size(name) == 1
    # InterpolantFactoryMethodLinear/Smooth are undefined (BooleanKeyframeTrack.js:52-53,
    # StringKeyframeTrack.js:52-53), so no other interpolation exists.
    for mode in (:linear, :cubic, :bezier)
        @test_throws ArgumentError Diff3D.BooleanKeyframeTrack(box, :visible, [0.0], [true];
                                                               interpolation=mode)
        @test_throws ArgumentError Diff3D.StringKeyframeTrack(box, :name, [0.0], ["x"];
                                                              interpolation=mode)
    end
    # The value type must match the property (PropertyBinding writes the value as is).
    @test_throws ArgumentError Diff3D.BooleanKeyframeTrack(box, :position, [0.0], [true])
    @test_throws ArgumentError Diff3D.StringKeyframeTrack(box, :visible, [0.0], ["x"])
    @test_throws ArgumentError Diff3D.BooleanKeyframeTrack(box, :visible, [0.0, 0.0], [true, false])
    # Utilities: clone, trim, optimize (equal neighbours go), shift and validate.
    c = clone(vis)
    @test c.values == vis.values && c.values !== vis.values
    @test track_trim(vis, 0.25, 0.75).times == [0.5]
    flat = Diff3D.BooleanKeyframeTrack(box, :visible, [0.0, 1.0, 2.0, 3.0], [true, true, true, false])
    @test track_optimize(flat).times == [0.0, 2.0, 3.0]
    # (KeyframeTrack.optimize keeps a key that differs from either neighbour.)
    s = Diff3D.StringKeyframeTrack(box, :name, [0.0, 1.0, 2.0, 3.0], ["a", "a", "a", "b"])
    @test track_optimize(s).times == [0.0, 2.0, 3.0]
    track_shift!(s, 1.0)
    @test s.times == [1.0, 2.0, 3.0, 4.0] && track_validate(s)
    # makeClipAdditive skips bool and string tracks (AnimationUtils.js:277).
    clip = AnimationClip("c", AbstractKeyframeTrack[vis, name,
                         NumberKeyframeTrack(box, "position[x]", [0.0, 1.0], [1.0, 3.0])])
    add = clip_make_additive(clip)
    @test add.tracks[1] === vis && add.tracks[2] === name
    @test add.tracks[3].values == [0.0, 2.0]
    @test clip_subclip(clip, "s", 15, 30, 30).tracks[1].values == [false]
end

@testset "Boolean and String tracks mix like three.js PropertyMixer _select" begin
    # three.js r186: AnimationMixer.update after each dt of _DS_DTS, state
    # [visible, material.transparent, name]; PropertyMixer selects 'bool' and 'string'
    # (PropertyMixer.js:62-68, _select :324).
    single = Any[Any[true, false, "box"], Any[true, false, "box"], Any[true, true, "box"],
                 Any[false, true, "renamed"], Any[false, true, "renamed"], Any[true, false, "box"],
                 Any[false, true, "box"], Any[false, true, "renamed"]]
    _, box = _ds_scene()
    a, _ = _ds_clips(box)
    m = AnimationMixer(a)
    @test [(mixer_update!(m, dt); _ds_state(box)) for dt in _DS_DTS] == single
    # Two actions at weights 0.4 and 0.7 (the heavier one wins; alone, the 0.4 action
    # loses to the original), then each stopped: stopping the last restores the original
    # values (_deactivateAction -> restoreOriginalState).
    multi = Any[Any[false, false, "other"], Any[false, false, "other"], Any[true, false, "other"],
                Any[true, false, "box"], Any[false, false, "other"], Any[true, false, "other"],
                Any[true, false, "box"], Any[true, false, "other"], Any[true, false, "box"],
                Any[true, false, "box"]]
    _, box = _ds_scene()
    a, b = _ds_clips(box)
    mm = Diff3D.AnimationActionMixer()
    aa = Diff3D.mixer_clip_action(mm, a); bb = Diff3D.mixer_clip_action(mm, b)
    Diff3D.action_set_effective_weight!(aa, 0.4); Diff3D.action_set_effective_weight!(bb, 0.7)
    Diff3D.action_play!(aa); Diff3D.action_play!(bb)
    got = [(mixer_update!(mm, dt); _ds_state(box)) for dt in _DS_DTS]
    Diff3D.action_stop!(bb); mixer_update!(mm, 0.1); push!(got, _ds_state(box))
    Diff3D.action_stop!(aa); mixer_update!(mm, 0.1); push!(got, _ds_state(box))
    @test got == multi
    if Base.JLOptions().opt_level > 0
        # Object properties (a material property replaces the material when its value
        # changes, as the existing number tracks on it do).
        _, box = _ds_scene()
        a, b = _ds_clips(box)
        c = AnimationClip("c", 1.5, AbstractKeyframeTrack[a.tracks[1], a.tracks[3]])
        m1 = AnimationMixer(c)
        _ac_frames!(m1, 100)
        @test (@allocated _ac_frames!(m1, 100)) == 0
        m2 = Diff3D.AnimationActionMixer()
        Diff3D.action_play!(Diff3D.mixer_clip_action(m2, c))
        Diff3D.action_play!(Diff3D.mixer_clip_action(m2, b))
        _ac_frames!(m2, 100)
        @test (@allocated _ac_frames!(m2, 100)) == 0
    end
end

@testset "Boolean and String tracks in three.js clip JSON, glTF export and the web player" begin
    root, box = _ds_scene()
    a, _ = _ds_clips(box)
    # three.js r186 AnimationClip.toJSON of the same clip: type 'bool'/'string'
    # (BooleanKeyframeTrack.js:35, StringKeyframeTrack.js:35), no interpolation (it is
    # the DefaultInterpolation, KeyframeTrack.js:92), values as JSON booleans and strings.
    three = Diff3D._json_parse("""{"tracks":[
        {"name":"box.visible","times":[0,0.5,1.2],"values":[true,false,true],"type":"bool"},
        {"name":"box.material.transparent","times":[0,0.3],"values":[false,true],"type":"bool"},
        {"name":"box.name","times":[0,0.7],"values":["box","renamed"],"type":"string"}]}""")
    json = clip_to_json(a; root=root, uuid="u")
    @test json["tracks"] == three["tracks"]
    # AnimationClip.parse (AnimationClip.js:439-445) of that JSON gives the same tracks,
    # and the constructors drop an interpolation code (BooleanKeyframeTrack.js:21).
    r2, box2 = _ds_scene()
    back = clip_from_json(Dict{String,Any}("name" => "a", "duration" => 1.5, "tracks" => three["tracks"]), r2)
    @test [typeof(t) for t in back.tracks] ==
          [Diff3D.BooleanKeyframeTrack, Diff3D.BooleanKeyframeTrack, Diff3D.StringKeyframeTrack]
    @test all(t.target === box2 for t in back.tracks)
    @test [t.values for t in back.tracks] == [t.values for t in a.tracks]
    odd = Dict{String,Any}("name" => "box.visible", "type" => "boolean", "times" => Any[0, 1],
                           "values" => Any[true, false], "interpolation" => 2301)
    @test track_from_json(odd, r2).interpolation === :step
    for bad in (Dict{String,Any}("name" => "box.visible", "type" => "bool", "times" => Any[0], "values" => Any[1]),
                Dict{String,Any}("name" => "box.name", "type" => "string", "times" => Any[0, 1], "values" => Any["a"]),
                Dict{String,Any}("name" => "box.visible", "type" => "bool", "times" => Any[0], "values" => Any[true],
                                 "settings" => Dict{String,Any}("inTangents" => Any[0, 0], "outTangents" => Any[0, 0])))
        @test_throws ArgumentError track_from_json(bad, r2)
    end
    # glTF animates translation, rotation, scale and weights only; three.js
    # GLTFExporter skips other tracks with a warning (GLTFExporter.js:2320-2338),
    # Diff3D raises as for number tracks on other properties.
    scene = Scene(); add!(scene, root)
    for tr in a.tracks
        @test_throws ArgumentError save_gltf(tempname() * ".gltf", scene;
                                             animations=[AnimationClip("x", AbstractKeyframeTrack[tr])])
    end
    # The web player plays a Bool track as the step number track of its 0/1 values (the
    # page is the same as for that number track, and in headless Chromium the box of such
    # a page was hidden at every sampled animTime mod 2 in [0, 1) and drawn in [1, 2)).
    # A string track changes nothing the player draws and raises.
    vis = a.tracks[1]
    num = NumberKeyframeTrack(box, :visible, [0.0, 0.5, 1.2], [1.0, 0.0, 1.0]; interpolation=:step)
    @test Diff3D._web_clip_json(AnimationClip("v", 1.5, AbstractKeyframeTrack[vis])) ==
          Diff3D._web_clip_json(AnimationClip("v", 1.5, AbstractKeyframeTrack[num]))
    @test_throws ArgumentError Diff3D._web_clip_json(AnimationClip("n", 1.5, AbstractKeyframeTrack[a.tracks[3]]))
    cam = PerspectiveCamera()
    @test_throws ArgumentError save_webgl_html(tempname() * ".html",
        [WebGLExportCase("c", "C", "", scene; camera=cam, animations=[a])]; chrome=false)
    html = _ac_viewer_html()
    clip = AnimationClip("v", 1.5, AbstractKeyframeTrack[vis])
    ts = collect(range(0.0, 3.0; length=31))
    expected = [sample_track(vis, Diff3D._animation_loop_time(t, clip.duration, clip.loop, clip.repetitions,
                                                               clip.clamp_when_finished)) ? 1.0 : 0.0 for t in ts]
    body = """
    const clip=$(Diff3D._web_clip_json(clip)), ts=[$(join(repr.(ts), ","))];
    console.log(JSON.stringify(ts.map(t=>sampleTrack(clip.tracks[0],clipTime(clip,t),cubicEndings(clip,t))[0])));
    """
    r = _ac_node_json(html, ["hermite3", "catmull3", "hermiteN", "catmullN", "cubicInterpolant", "slerp",
                             "sampleTrack", "clipTime", "cubicEndings"], body)
    r === nothing || @test Float64.(r) == expected
end

# ---------------------------------------------------------------------------------------
# 3. Public interpolants
# ---------------------------------------------------------------------------------------

# Seven keys of two values, 33 evaluation times (forward steps, jumps both ways past the
# two-key scan, outside the keys, on keys, NaN), and three.js r186's result values and
# _cachedIndex after each Interpolant.evaluate (Interpolant.js:60-232), Float64Array
# buffers; cubic with settings {endingStart, endingEnd}.
const _IP_PP = [0.25, 0.5, 1.125, 1.5, 2.375, 3.0, 3.25]
const _IP_VALS = [0.5, -1.25, 1.75, 0.375, -0.625, 2.5, 0.125, 1.0, 2.25, -0.75, -1.5, 0.25, 0.875, 1.625]
const _IP_QS = [0.0, 0.25, 0.3, 0.45, 0.5, 0.8, 1.2, 1.4, 1.6, 2.0, 2.4, 2.9, 3.1, 3.25, 3.5, 3.2, 2.9, 2.5, 1.3, 0.3, 0.1, -1.0, 0.6, 3.0, 0.26, 1.125, 2.375, 0.4, NaN, 1.0, 4.0, 2.0, 0.2]
const _IP_TIN = [0.125, 0.0, 0.0, -0.75, 0.25, 1.25, 0.125, 0.875, 0.75, -1.125, 1.0, 3.0, 1.375, -0.375, 1.25, 1.5, 2.125, 1.75, 2.0, -0.25, 2.625, -2.0, 2.875, 0.75, 3.125, 0.375, 3.0, 2.125]
const _IP_TOUT = [0.34375, 0.875, 0.4375, -0.875, 0.6875, 1.375, 0.78125, 0.0, 1.40625, -0.25, 1.21875, 2.875, 1.59375, -0.25, 1.6875, 0.625, 2.5625, 2.625, 2.65625, -0.375, 3.28125, -1.875, 3.09375, -0.125, 3.34375, 1.25, 3.4375, 2.0]
const _IP_QV = [0.10259783520851543, 0.20519567041703085, 0.30779350562554625, 0.9233805168766388, -0.4142242984627982, 0.10355607461569954, 0.2071121492313991, -0.880226634233446, -0.4193509448906089, 0.11250879009260241, 0.19433336470540416, -0.8796141770876188, 0.7035264706814485, -0.10050378152592122, 0.0, 0.7035264706814485, 0.0, 0.0, 0.0, 1.0, 0.0, 0.0, 0.0, 1.0, 0.34874291623145787, 0.6974858324629157, -0.2324952774876386, 0.5812381937190965]
const _IP_THREE = Dict(
    "discrete" => ([0.5, -1.25, 0.5, -1.25, 0.5, -1.25, 0.5, -1.25, 1.75, 0.375, 1.75, 0.375, -0.625, 2.5, -0.625, 2.5, 0.125, 1.0, 0.125, 1.0, 2.25, -0.75, 2.25, -0.75, -1.5, 0.25, 0.875, 1.625, 0.875, 1.625, -1.5, 0.25, 2.25, -0.75, 2.25, -0.75, -0.625, 2.5, 0.5, -1.25, 0.5, -1.25, 0.5, -1.25, 1.75, 0.375, -1.5, 0.25, 0.5, -1.25, -0.625, 2.5, 2.25, -0.75, 0.5, -1.25, 0.875, 1.625, 1.75, 0.375, 0.875, 1.625, 0.125, 1.0, 0.5, -1.25],
        [0, 1, 1, 1, 2, 2, 3, 3, 4, 4, 5, 5, 6, 7, 7, 6, 5, 5, 3, 1, 0, 0, 2, 6, 1, 3, 5, 1, 7, 2, 7, 4, 0]),
    "linear" => ([0.5, -1.25, 0.5, -1.25, 0.75, -0.925, 1.5, 0.0500000000000001, 1.75, 0.375, 0.6099999999999998, 1.395, -0.47500000000000014, 2.2, -0.07500000000000022, 1.4000000000000004, 0.3678571428571431, 0.7999999999999998, 1.3392857142857142, 5.551115123125783e-17, 2.100000000000001, -0.7100000000000002, -0.8999999999999995, 0.08999999999999986, -0.5499999999999992, 0.8000000000000005, 0.875, 1.625, 0.875, 1.625, 0.4000000000000017, 1.350000000000001, -0.8999999999999995, 0.08999999999999986, 1.5, -0.55, -0.2749999999999999, 1.7999999999999998, 0.75, -0.925, 0.5, -1.25, 0.5, -1.25, 1.37, 0.715, -1.5, 0.25, 0.55, -1.185, -0.625, 2.5, 2.25, -0.75, 1.2500000000000002, -0.27499999999999986, 0.875, 1.625, -0.15000000000000008, 2.075, 0.875, 1.625, 1.3392857142857142, 5.551115123125783e-17, 0.5, -1.25],
        [0, 1, 1, 1, 2, 2, 3, 3, 4, 4, 5, 5, 6, 7, 7, 6, 5, 5, 3, 1, 0, 0, 2, 6, 1, 3, 5, 1, 7, 2, 7, 4, 0]),
    "cubic_zc_zc" => ([0.5, -1.25, 0.5, -1.25, 0.7851999999999999, -0.9126, 1.6407999999999998, 0.0996000000000001, 1.75, 0.375, 0.7497759999999998, 1.7977920000000003, -0.6167714285714286, 2.3656, -0.1432349206349211, 1.4185777777777786, 0.39370553935860086, 0.7033306122448978, 1.8356413994169094, -0.31224489795918375, 2.189657142857143, -0.753344, -1.3902000000000003, -0.07178400000000007, -0.8289999999999991, 0.7298000000000007, 0.875, 1.625, 0.875, 1.625, 0.33800000000000185, 1.3344000000000011, -1.3902000000000003, -0.07178400000000007, 1.682142857142857, -0.733, -0.4286888888888888, 1.940622222222222, 0.7851999999999999, -0.9126, 0.5, -1.25, 0.5, -1.25, 1.6414879999999998, 0.8740959999999999, -1.5, 0.25, 0.5516896, -1.1844048, -0.625, 2.5, 2.25, -0.75, 1.4084, -0.21919999999999978, 0.875, 1.625, -0.294, 2.402, 0.875, 1.625, 1.8356413994169094, -0.31224489795918375, 0.5, -1.25],
        [0, 1, 1, 1, 2, 2, 3, 3, 4, 4, 5, 5, 6, 7, 7, 6, 5, 5, 3, 1, 0, 0, 2, 6, 1, 3, 5, 1, 7, 2, 7, 4, 0]),
    "cubic_zs_zs" => ([0.5, -1.25, 0.5, -1.25, 0.6252, -1.1206000000000003, 1.6008, 0.047600000000000114, 1.75, 0.375, 0.7497759999999998, 1.7977920000000003, -0.6167714285714286, 2.3656, -0.1432349206349211, 1.4185777777777786, 0.39370553935860086, 0.7033306122448978, 1.8356413994169094, -0.31224489795918375, 2.189657142857143, -0.753344, -1.3902000000000003, -0.07178400000000007, -0.714999999999999, 0.7958000000000007, 0.875, 1.625, 0.875, 1.625, 0.4900000000000015, 1.4224000000000008, -1.3902000000000003, -0.07178400000000007, 1.682142857142857, -0.733, -0.4286888888888888, 1.940622222222222, 0.6252, -1.1206000000000003, 0.5, -1.25, 0.5, -1.25, 1.6414879999999998, 0.8740959999999999, -1.5, 0.25, 0.5056096, -1.2443088000000002, -0.625, 2.5, 2.25, -0.75, 1.2884, -0.3751999999999999, 0.875, 1.625, -0.294, 2.402, 0.875, 1.625, 1.8356413994169094, -0.31224489795918375, 0.5, -1.25],
        [0, 1, 1, 1, 2, 2, 3, 3, 4, 4, 5, 5, 6, 7, 7, 6, 5, 5, 3, 1, 0, 0, 2, 6, 1, 3, 5, 1, 7, 2, 7, 4, 0]),
    "cubic_wa_wa" => ([0.5, -1.25, 0.5, -1.25, 0.8331999999999999, -1.1126000000000003, 1.6527999999999998, 0.04960000000000009, 1.75, 0.375, 0.7497759999999998, 1.7977920000000003, -0.6167714285714286, 2.3656, -0.1432349206349211, 1.4185777777777786, 0.39370553935860086, 0.7033306122448978, 1.8356413994169094, -0.31224489795918375, 2.189657142857143, -0.753344, -1.3902000000000003, -0.07178400000000007, -0.756999999999999, 0.8558000000000008, 0.875, 1.625, 0.875, 1.625, 0.43400000000000155, 1.5024000000000006, -1.3902000000000003, -0.07178400000000007, 1.682142857142857, -0.733, -0.4286888888888888, 1.940622222222222, 0.8331999999999999, -1.1126000000000003, 0.5, -1.25, 0.5, -1.25, 1.6414879999999998, 0.8740959999999999, -1.5, 0.25, 0.5655136000000001, -1.2420048000000001, -0.625, 2.5, 2.25, -0.75, 1.4444000000000001, -0.3691999999999999, 0.875, 1.625, -0.294, 2.402, 0.875, 1.625, 1.8356413994169094, -0.31224489795918375, 0.5, -1.25],
        [0, 1, 1, 1, 2, 2, 3, 3, 4, 4, 5, 5, 6, 7, 7, 6, 5, 5, 3, 1, 0, 0, 2, 6, 1, 3, 5, 1, 7, 2, 7, 4, 0]),
    "cubic_zs_wa" => ([0.5, -1.25, 0.5, -1.25, 0.6252, -1.1206000000000003, 1.6008, 0.047600000000000114, 1.75, 0.375, 0.7497759999999998, 1.7977920000000003, -0.6167714285714286, 2.3656, -0.1432349206349211, 1.4185777777777786, 0.39370553935860086, 0.7033306122448978, 1.8356413994169094, -0.31224489795918375, 2.189657142857143, -0.753344, -1.3902000000000003, -0.07178400000000007, -0.756999999999999, 0.8558000000000008, 0.875, 1.625, 0.875, 1.625, 0.43400000000000155, 1.5024000000000006, -1.3902000000000003, -0.07178400000000007, 1.682142857142857, -0.733, -0.4286888888888888, 1.940622222222222, 0.6252, -1.1206000000000003, 0.5, -1.25, 0.5, -1.25, 1.6414879999999998, 0.8740959999999999, -1.5, 0.25, 0.5056096, -1.2443088000000002, -0.625, 2.5, 2.25, -0.75, 1.2884, -0.3751999999999999, 0.875, 1.625, -0.294, 2.402, 0.875, 1.625, 1.8356413994169094, -0.31224489795918375, 0.5, -1.25],
        [0, 1, 1, 1, 2, 2, 3, 3, 4, 4, 5, 5, 6, 7, 7, 6, 5, 5, 3, 1, 0, 0, 2, 6, 1, 3, 5, 1, 7, 2, 7, 4, 0]),
    "cubic_wa_zc" => ([0.5, -1.25, 0.5, -1.25, 0.8331999999999999, -1.1126000000000003, 1.6527999999999998, 0.04960000000000009, 1.75, 0.375, 0.7497759999999998, 1.7977920000000003, -0.6167714285714286, 2.3656, -0.1432349206349211, 1.4185777777777786, 0.39370553935860086, 0.7033306122448978, 1.8356413994169094, -0.31224489795918375, 2.189657142857143, -0.753344, -1.3902000000000003, -0.07178400000000007, -0.8289999999999991, 0.7298000000000007, 0.875, 1.625, 0.875, 1.625, 0.33800000000000185, 1.3344000000000011, -1.3902000000000003, -0.07178400000000007, 1.682142857142857, -0.733, -0.4286888888888888, 1.940622222222222, 0.8331999999999999, -1.1126000000000003, 0.5, -1.25, 0.5, -1.25, 1.6414879999999998, 0.8740959999999999, -1.5, 0.25, 0.5655136000000001, -1.2420048000000001, -0.625, 2.5, 2.25, -0.75, 1.4444000000000001, -0.3691999999999999, 0.875, 1.625, -0.294, 2.402, 0.875, 1.625, 1.8356413994169094, -0.31224489795918375, 0.5, -1.25],
        [0, 1, 1, 1, 2, 2, 3, 3, 4, 4, 5, 5, 6, 7, 7, 6, 5, 5, 3, 1, 0, 0, 2, 6, 1, 3, 5, 1, 7, 2, 7, 4, 0]),
    "bezier" => ([0.5, -1.25, 0.5, -1.25, 0.8667453161124428, -1.0452926043768986, 1.6411654745667812, 0.4324290076951424, 1.75, 0.375, -0.1294803180394069, 1.0754265550753614, -0.5269755937890335, 2.436378937979652, -0.2346234112313489, 1.2800769102243623, 0.14880733788694248, 0.783695162977773, 1.2200120072113623, -0.1106968747981145, 2.2710393652962044, -0.7145042681206669, -1.5109512756486307, 0.36654976506342674, -1.5052926651334444, 1.4511553534061246, 0.875, 1.625, 0.875, 1.625, 0.316845731746353, 1.692959697468599, -1.5109512756486307, 0.36654976506342674, 1.7423520346896906, -0.5328551437813719, -0.4003899656539923, 1.769585027916122, 0.8667453161124428, -1.0452926043768986, 0.5, -1.25, 0.5, -1.25, 1.3175618995276994, 0.37584930805563677, -1.5, 0.25, 0.5432040765632189, -1.2275487089155346, -0.625, 2.5, 2.25, -0.75, 1.5061755292820944, 0.4630716375292393, 0.875, 1.625, -0.6828789401253231, 2.2548734859429835, 0.875, 1.625, 1.2200120072113623, -0.1106968747981145, 0.5, -1.25],
        [0, 1, 1, 1, 2, 2, 3, 3, 4, 4, 5, 5, 6, 7, 7, 6, 5, 5, 3, 1, 0, 0, 2, 6, 1, 3, 5, 1, 7, 2, 7, 4, 0]),
    "quat" => ([0.10259783520851543, 0.20519567041703085, 0.30779350562554625, 0.9233805168766388, 0.10259783520851543, 0.20519567041703085, 0.30779350562554625, 0.9233805168766388, 0.1740822714134843, 0.14667904366818946, 0.20882492666012975, 0.9510903064028667, 0.36347084188622725, -0.040962439061085786, -0.10410499874904759, 0.9248638683180054, -0.4142242984627983, 0.10355607461569957, 0.20711214923139915, -0.8802266342334463, -0.4166991355943059, 0.10785701388340337, 0.20098510782749915, -0.8799623181606596, -0.4827495664255751, 0.11143313156808461, 0.15689902045748122, -0.8543525096143465, -0.6365238586140507, 0.10529394865322933, 0.053059496033681645, -0.7621910860622441, 0.6378275843003077, -0.09111822632861541, 0.0, 0.7647701887079289, 0.3289813609745137, -0.046997337282073386, 0.0, 0.9431662178109179, 0.0, 0.0, 0.0, 1.0, 0.0, 0.0, 0.0, 1.0, 0.1590529685259842, 0.3181059370519684, -0.10603531235065614, 0.9285834795806245, 0.34874291623145787, 0.6974858324629157, -0.2324952774876386, 0.5812381937190965, 0.34874291623145787, 0.6974858324629157, -0.2324952774876386, 0.5812381937190965, 0.2953879179029719, 0.5907758358059438, -0.1969252786019813, 0.7245345571001206, 0.0, 0.0, 0.0, 1.0, 0.0, 0.0, 0.0, 1.0, -0.5626664301271896, 0.10895019019655408, 0.10554758677014137, -0.8126475566880508, 0.1740822714134843, 0.14667904366818946, 0.20882492666012975, 0.9510903064028667, 0.10259783520851543, 0.20519567041703085, 0.30779350562554625, 0.9233805168766388, 0.10259783520851543, 0.20519567041703085, 0.30779350562554625, 0.9233805168766388, -0.4150520956228977, 0.10499041480364665, 0.2050712660156044, -0.8801446168517743, 0.0, 0.0, 0.0, 1.0, 0.1170958567518718, 0.1937710186876873, 0.2884109338750834, 0.9303550321622297, -0.4193509448906089, 0.11250879009260241, 0.19433336470540416, -0.8796141770876188, 0.0, 0.0, 0.0, 1.0, 0.3057762436021662, 0.022413449322205833, 0.0008902274343016991, 0.9518391322241089, 0.34874291623145787, 0.6974858324629157, -0.2324952774876386, 0.5812381937190965, -0.4183346552806114, 0.11072063952828999, 0.19689337622403147, -0.8797556789090936, 0.34874291623145787, 0.6974858324629157, -0.2324952774876386, 0.5812381937190965, 0.3289813609745137, -0.046997337282073386, 0.0, 0.9431662178109179, 0.10259783520851543, 0.20519567041703085, 0.30779350562554625, 0.9233805168766388],
        [0, 1, 1, 1, 2, 2, 3, 3, 4, 4, 5, 5, 6, 7, 7, 6, 5, 5, 3, 1, 0, 0, 2, 6, 1, 3, 5, 1, 7, 2, 7, 4, 0]),
)
const _IP_THREE_CUBIC_SETTINGS = [0.7851999999999999, -0.9126, 1.4084, -0.21919999999999978, 0.7497759999999998, 1.7977920000000003, 0.6252, -1.1206000000000003]

_ip_same(a, b) = length(a) == length(b) && all(x -> isequal(x[1], x[2]), zip(a, b))

function _ip_run(it)
    res = Float64[]
    idx = Int[]
    for t in _IP_QS
        append!(res, Diff3D.interpolant_evaluate(it, t))
        push!(idx, it.cached_index)
    end
    return res, idx
end

function _ip_sweep(it, n)
    s = 0.0
    for k in 1:n
        s += Diff3D.interpolant_evaluate(it, 0.25 + 3.0 * k / n)[1]
    end
    return s
end

@testset "public interpolants match three.js Interpolant.evaluate value for value" begin
    endings = Dict("zc" => :zero_curvature, "zs" => :zero_slope, "wa" => :wrap_around)
    cases = Any[("discrete", Diff3D.DiscreteInterpolant(_IP_PP, _IP_VALS, 2)),
                ("linear", Diff3D.LinearInterpolant(_IP_PP, _IP_VALS, 2)),
                ("bezier", Diff3D.BezierInterpolant(_IP_PP, _IP_VALS, 2; in_tangents=_IP_TIN,
                                                    out_tangents=_IP_TOUT)),
                ("quat", Diff3D.QuaternionLinearInterpolant(_IP_PP, _IP_QV))]
    for (a, b) in (("zc", "zc"), ("zs", "zs"), ("wa", "wa"), ("zs", "wa"), ("wa", "zc"))
        push!(cases, ("cubic_$(a)_$(b)", Diff3D.CubicInterpolant(_IP_PP, _IP_VALS, 2;
                                                                  ending_start=endings[a],
                                                                  ending_end=endings[b])))
    end
    for (name, it) in cases
        res, idx = _ip_run(it)
        want_res, want_idx = _IP_THREE[name]
        # DiscreteInterpolant.js, LinearInterpolant.js, CubicInterpolant.js (with
        # intervalChanged_), QuaternionLinearInterpolant.js (Quaternion.slerpFlat) and
        # BezierInterpolant.js, compared with === (NaN with NaN).
        @test _ip_same(res, want_res)
        @test idx == want_idx
        @test it.result_buffer === Diff3D.interpolant_evaluate(it, 1.0)
    end
    # CubicInterpolant reads its endings only when an evaluation enters another interval
    # (intervalChanged_): 0.3 with zero curvature, 0.4 in the same interval after the
    # switch to zero slope, then 0.8 and 0.3 again.
    it = Diff3D.CubicInterpolant(_IP_PP, _IP_VALS, 2)
    r = Float64[]
    append!(r, Diff3D.interpolant_evaluate(it, 0.3))
    it.ending_start = :zero_slope
    it.ending_end = :zero_slope
    for t in (0.4, 0.8, 0.3)
        append!(r, Diff3D.interpolant_evaluate(it, t))
    end
    @test r == _IP_THREE_CUBIC_SETTINGS
    # A Bool or String DiscreteInterpolant holds any value type.
    d = Diff3D.DiscreteInterpolant([0.0, 1.0], ["a", "b"], 1)
    @test Diff3D.interpolant_evaluate(d, 0.5) == ["a"] && Diff3D.interpolant_evaluate(d, 1.0) == ["b"]
    # Bad shapes, endings and tangents.
    @test_throws ArgumentError Diff3D.LinearInterpolant(Float64[], Float64[], 1)
    @test_throws ArgumentError Diff3D.LinearInterpolant([0.0, 1.0], [1.0, 2.0, 3.0], 2)
    @test_throws ArgumentError Diff3D.LinearInterpolant([0.0, 1.0], [1.0, 2.0], 0)
    @test_throws ArgumentError Diff3D.LinearInterpolant([0.0, 1.0], [1.0, 2.0, 3.0, 4.0], 2, zeros(1))
    @test_throws ArgumentError Diff3D.CubicInterpolant([0.0, 1.0], [1.0, 2.0], 1; ending_start=:loop)
    @test_throws ArgumentError Diff3D.QuaternionLinearInterpolant([0.0], zeros(8), 8)
    @test_throws ArgumentError Diff3D.BezierInterpolant([0.0, 1.0], [1.0, 2.0], 1;
                                                        in_tangents=zeros(4), out_tangents=zeros(2))
    @test_throws ArgumentError Diff3D.BezierInterpolant([0.0, 1.0], [1.0, 2.0], 1;
                                                        in_tangents=[0.0, NaN, 1.0, 1.0],
                                                        out_tangents=zeros(4))
    # Sequential evaluation steps the cached interval and allocates nothing.
    lin = Diff3D.LinearInterpolant(_IP_PP, _IP_VALS, 2)
    if Base.JLOptions().opt_level > 0
        _ip_sweep(lin, 1000)
        @test (@allocated _ip_sweep(lin, 1000)) == 0
    end
end

@testset "track_create_interpolant follows KeyframeTrack.createInterpolant" begin
    obj, light, mesh, clip, _ = _bz_scene()
    vector, number, weights = clip.tracks
    # InterpolantFactoryMethodBezier (KeyframeTrack.js:166-179) gives the interpolant the
    # settings' tangents: the item 1 three.js values again.
    iv = Diff3D.track_create_interpolant(vector)
    @test iv isa Diff3D.BezierInterpolant && iv.value_size == 3
    @test [c for t in _BZ_QT for c in copy(Diff3D.interpolant_evaluate(iv, t))] == _BZ_THREE_VEC
    @test [Diff3D.interpolant_evaluate(Diff3D.track_create_interpolant(number), t)[1] for t in _BZ_QT] ==
          _BZ_THREE_NUM
    @test Diff3D.track_create_interpolant(weights).value_size == 2
    o = Group()
    times = [0.0, 0.5, 1.25, 2.0]
    vals = [0.5, -1.0, 2.0, 0.25]
    ts = [-0.5, 0.0, 0.2, 0.5, 0.9, 1.3, 1.9, 2.0, 2.5]
    kinds = ((:linear, Diff3D.LinearInterpolant), (:step, Diff3D.DiscreteInterpolant),
             (:cubic, Diff3D.CubicInterpolant))
    for (mode, T) in kinds
        tr = NumberKeyframeTrack(o, "position[x]", times, vals; interpolation=mode)
        it = Diff3D.track_create_interpolant(tr)
        @test it isa T
        # sample_track agrees (to an ulp: its lerp is a + (b - a) * w).
        @test [Diff3D.interpolant_evaluate(it, t)[1] for t in ts] ≈ [sample_track(tr, t) for t in ts] atol=1e-15
    end
    q = QuaternionKeyframeTrack(o, :quaternion, [0.0, 1.0],
                                [Quaternion(0.0, 0.0, 0.0, 1.0), Quaternion(0.0, 0.6, 0.0, 0.8)])
    iq = Diff3D.track_create_interpolant(q)
    @test iq isa Diff3D.QuaternionLinearInterpolant
    s = sample_track(q, 0.3)
    @test Diff3D.interpolant_evaluate(iq, 0.3) ≈ [s.x, s.y, s.z, s.w] atol=1e-15
    b = Diff3D.BooleanKeyframeTrack(o, :visible, [0.0, 1.0], [true, false])
    ib = Diff3D.track_create_interpolant(b)
    @test ib isa Diff3D.DiscreteInterpolant && Diff3D.interpolant_evaluate(ib, 1.5) == [false]
    # The interpolant holds copies of the keys; a result buffer can be given.
    buf = zeros(3)
    il = Diff3D.track_create_interpolant(KeyframeTrack(o, :position, times, [Vec3(v, 2v, 3v) for v in vals]), buf)
    @test Diff3D.interpolant_evaluate(il, 0.25) === buf && buf == [-0.25, -0.5, -0.75]
    @test il.sample_values !== vals
    # glTF cubic-spline tracks have no core interpolant.
    cs = CubicSplineKeyframeTrack(o, :position, [0.0, 1.0], [Vec3(0.0, 0.0, 0.0), Vec3(1.0, 1.0, 1.0)],
                                  [Vec3(0.0, 0.0, 0.0), Vec3(0.0, 0.0, 0.0)],
                                  [Vec3(0.0, 0.0, 0.0), Vec3(0.0, 0.0, 0.0)])
    @test_throws ArgumentError Diff3D.track_create_interpolant(cs)
end

# ---------------------------------------------------------------------------------------
# 4. PropertyBinding's static helpers
# ---------------------------------------------------------------------------------------

@testset "parse_track_name, sanitize_node_name and find_node match three.js PropertyBinding" begin
    # three.js r186 PropertyBinding.parseTrackName (PropertyBinding.js:209-254):
    # [nodeName, objectName, objectIndex, propertyName, propertyIndex], undefined as
    # nothing, or "error" where it throws.
    cases = [
        "obj.position" => ("obj", nothing, nothing, "position", nothing),
        ".position" => (nothing, nothing, nothing, "position", nothing),
        "position" => "error",
        "a.b.c.position" => ("a.b.c", nothing, nothing, "position", nothing),
        "dir/sub:node.material[2].color[r]" => ("node", "material", "2", "color", "r"),
        "arm.bones[hand].quaternion" => ("arm", "bones", "hand", "quaternion", nothing),
        "mesh.map.offset" => ("mesh", "map", nothing, "offset", nothing),
        "node.with.dots.material.opacity" => ("node.with.dots", "material", nothing, "opacity", nothing),
        "x.morphTargetInfluences[smile]" => ("x", nothing, nothing, "morphTargetInfluences", "smile"),
        "x.prop[]" => "error",
        "a b.c" => ("a b", nothing, nothing, "c", nothing),
        "n.materials[1].opacity" => ("n", "materials", "1", "opacity", nothing),
        "été.scale[x]" => ("été", nothing, nothing, "scale", "x"),
        "a.material" => ("a", nothing, nothing, "material", nothing),
        "root.custom[3].value[0]" => ("root", "custom", "3", "value", "0"),
        "a..b" => ("a.", nothing, nothing, "b", nothing),
        "a.b[c].d[e[f]]" => ("a", "b", "c", "d", "e[f]"),
    ]
    for (name, want) in cases
        if want == "error"
            @test_throws ArgumentError Diff3D.parse_track_name(name)
        else
            @test Tuple(Diff3D.parse_track_name(name)) == want
        end
    end
    # PropertyBinding.sanitizeNodeName (PropertyBinding.js:185-189): JavaScript \s.
    @test Diff3D.sanitize_node_name.(["Arm L.001", "a b", "x[1]/y:z", " tab\tend", "plain",
                                      "line sep﻿"]) ==
          ["Arm_L001", "a_b", "x1yz", "_tab_end", "plain", "line_sep_"]
    # PropertyBinding.findNode (PropertyBinding.js:266-322) on root -> [A -> [dup1, X ->
    # [dup2]], dup3]: "dup" is dup1 (pre-order), the root for "", "." and its name.
    root = Group(); root.name = "root"
    A = Group(); A.name = "A"; add!(root, A)
    d1 = Group(); d1.name = "dup"; add!(A, d1)
    X = Group(); X.name = "X"; add!(A, X)
    d2 = Group(); d2.name = "dup"; add!(X, d2)
    d3 = Group(); d3.name = "dup"; add!(root, d3)
    found = [Diff3D.find_node(root, n) for n in ("dup", "root", "", ".", "X", "missing", "A")]
    @test found[1] === d1 && found[2] === root && found[3] === root && found[4] === root
    @test found[5] === X && found[6] === nothing && found[7] === A
    @test Diff3D.find_node(root, nothing) === root
end

# ---------------------------------------------------------------------------------------
# 6. Zero-length clips
# ---------------------------------------------------------------------------------------

# three.js r186, a 0 s clip with NumberKeyframeTrack ".position[x]" [0] -> [5] on an
# object at x = 1, after each mixer.update(dt): [x, enabled, paused, isRunning(), time,
# events]. With finite repetitions the wrap divides by the zero duration, the pending
# repetitions are -Infinity and the action finishes at time 0 (AnimationAction.js:800-829).
const _ZL_CASES = [
    ((:repeat, 3, false, 1.0), [0, 0.1, 0.1, 0.1],
     Any[Any[5.0, true, false, true, 0.0, Any[]], Any[1.0, false, false, false, 0.0, Any[Any["finished", 1]]],
         Any[1.0, false, false, false, 0.0, Any[]], Any[1.0, false, false, false, 0.0, Any[]]]),
    ((:pingpong, 2, true, 1.0), [0.1, 0.1, 0.1],
     Any[Any[5.0, true, true, false, 0.0, Any[Any["finished", 1]]], Any[5.0, true, true, false, 0.0, Any[]],
         Any[5.0, true, true, false, 0.0, Any[]]]),
    ((:repeat, 0, false, 1.0), [0.1, 0.1],
     Any[Any[1.0, false, false, false, 0.0, Any[Any["finished", 1]]], Any[1.0, false, false, false, 0.0, Any[]]]),
    ((:repeat, 3, true, -1.0), [0.1, 0.1],
     Any[Any[5.0, true, true, false, 0.0, Any[Any["finished", -1]]], Any[5.0, true, true, false, 0.0, Any[]]]),
    ((:once, 1, false, 1.0), [0.1, 0.1],
     Any[Any[1.0, false, false, false, 0.0, Any[Any["finished", 1]]], Any[1.0, false, false, false, 0.0, Any[]]]),
]

function _zl_clip(obj, loop, reps, clamp, ts)
    return AnimationClip("z", 0.0, AbstractKeyframeTrack[NumberKeyframeTrack(obj, "position[x]", [0.0], [5.0])];
                         loop=loop, repetitions=reps, clamp_when_finished=clamp, time_scale=ts)
end

@testset "zero-length clips with finite repetitions finish on the first update as in three.js" begin
    for ((loop, reps, clamp, ts), dts, want) in _ZL_CASES
        obj = Group(); obj.position = Vec3(1.0, 0.0, 0.0)
        m = Diff3D.AnimationActionMixer()
        events = Any[]
        Diff3D.mixer_add_event_listener!(m, :finished, e -> push!(events, Any["finished", e.direction]))
        Diff3D.mixer_add_event_listener!(m, :loop, e -> push!(events, Any["loop", e.loop_delta]))
        a = Diff3D.mixer_clip_action(m, _zl_clip(obj, :repeat, -1, false, 1.0))
        Diff3D.action_set_loop!(a, loop, reps)
        a.clamp_when_finished = clamp
        a.time_scale = ts
        Diff3D.action_play!(a)
        got = map(dts) do dt
            empty!(events)
            mixer_update!(m, dt)
            Any[obj.position.x, a.enabled, a.paused, Diff3D.action_is_running(a), a.time, copy(events)]
        end
        @test got == want
        # The single-clip mixer and the web player's closed form agree: the original
        # value once the action finishes unclamped (nothing), clip time 0 otherwise.
        obj2 = Group(); obj2.position = Vec3(1.0, 0.0, 0.0)
        s = AnimationMixer(_zl_clip(obj2, loop, reps, clamp, ts))
        @test [(mixer_update!(s, dt); obj2.position.x) for dt in dts] == [w[1] for w in want]
        closed = [Diff3D._animation_loop_time(ts * t, 0.0, loop, reps, clamp) for t in cumsum(dts)]
        @test [c === nothing ? 1.0 : 5.0 for c in closed] == [w[1] for w in want]
    end
    # Unlimited repetitions keep the clip at time 0 without events (three.js goes on
    # with NaN times; see mixer_add_event_listener!).
    obj = Group()
    m = Diff3D.AnimationActionMixer()
    n = Ref(0)
    Diff3D.mixer_add_event_listener!(m, :finished, e -> (n[] += 1))
    Diff3D.mixer_add_event_listener!(m, :loop, e -> (n[] += 1))
    a = Diff3D.action_play!(Diff3D.mixer_clip_action(m, _zl_clip(obj, :repeat, -1, false, 1.0)))
    for _ in 1:3
        mixer_update!(m, 0.1)
    end
    @test obj.position.x == 5.0 && Diff3D.action_is_running(a) && n[] == 0
    @test Diff3D._animation_loop_time(0.3, 0.0, :repeat, -1, false) == 0.0
end

@testset "the web player finishes zero-length clips like the mixers, and only pages that have one change" begin
    obj = Group()
    plain = _ac_viewer_html()
    full = _ac_viewer_html(; zero_length_clips=true)
    for (needle, replacement) in Diff3D._WEB_ZERO_LENGTH_CLIP_REWRITES
        @test count(needle, plain) == 1
        @test !occursin(replacement, plain) && occursin(replacement, full)
    end
    scene = Scene(); add!(scene, obj)
    cam = PerspectiveCamera()
    feats(clip) = Diff3D._web_cases_viewer_features([WebGLExportCase("c", "C", "", scene; camera=cam,
                                                                      animations=[clip])])
    @test feats(_zl_clip(obj, :repeat, 3, false, 1.0)).zero_length_clips
    @test !feats(_zl_clip(obj, :repeat, -1, false, 1.0)).zero_length_clips
    @test !feats(_zl_clip(obj, :once, 1, false, 1.0)).zero_length_clips
    data = Diff3D._web_case_json(WebGLExportCase("c", "C", "", scene; camera=cam,
                                                 animations=[_zl_clip(obj, :pingpong, 2, true, 1.0)]))
    @test Diff3D._web_data_viewer_features("{\"cases\":[" * data * "]}").zero_length_clips
    # clipTime against _animation_loop_time (null where it gives nothing).
    ts = [-0.5, 0.0, 0.1, 1.0, 7.5]
    for (loop, reps, clamp) in ((:repeat, 3, false), (:pingpong, 2, true), (:repeat, 0, false),
                                (:repeat, -1, false), (:once, 1, true))
        clip = _zl_clip(obj, loop, reps, clamp, 1.0)
        want = [Diff3D._animation_loop_time(t, 0.0, loop, reps, clamp) for t in ts]
        body = """
        const clip=$(Diff3D._web_clip_json(clip)), ts=[$(join(repr.(ts), ","))];
        console.log(JSON.stringify(ts.map(t=>clipTime(clip,t))));
        """
        r = _ac_node_json(full, ["clipTime"], body)
        r === nothing || @test [x === nothing ? nothing : Float64(x) for x in r] == want
    end
end

# ---------------------------------------------------------------------------------------
# 7. Review fixes
# ---------------------------------------------------------------------------------------

@testset "interpolants check their vectors on every evaluation instead of reading out of bounds" begin
    # three.js reads past a typed array as undefined (NaN results); Julia must not read
    # out of bounds, so a vector resized after construction raises before any read.
    it = Diff3D.LinearInterpolant([0.0, 1.0], [0.0, 1.0], 1)
    it.value_size = 5
    @test_throws ArgumentError Diff3D.interpolant_evaluate(it, 0.5)
    v = [0.0, 1.0, 2.0]
    it = Diff3D.LinearInterpolant([0.0, 1.0, 2.0], v, 1)
    resize!(v, 1)
    @test_throws ArgumentError Diff3D.interpolant_evaluate(it, 1.5)
    r = zeros(2)
    it = Diff3D.LinearInterpolant([0.0, 1.0], [0.0, 1.0, 2.0, 3.0], 2, r)
    resize!(r, 1)
    @test_throws ArgumentError Diff3D.interpolant_evaluate(it, 0.5)
    tin = [-0.5, 0.0, 0.5, 1.0]
    it = Diff3D.BezierInterpolant([0.0, 1.0], [0.0, 1.0], 1; in_tangents=tin, out_tangents=copy(tin))
    resize!(tin, 1)
    @test_throws ArgumentError Diff3D.interpolant_evaluate(it, 0.5)
    it = Diff3D.QuaternionLinearInterpolant([0.0, 1.0], [0.0, 0, 0, 1, 0, 0, 1, 0])
    it.value_size = 1
    @test_throws ArgumentError Diff3D.interpolant_evaluate(it, 0.5)
    # A stale cubic offset cannot reach memory either (a BoundsError, not a crash).
    it = Diff3D.CubicInterpolant([0.0, 1.0, 2.0], [0.0, 1.0, 2.0], 1)
    Diff3D.interpolant_evaluate(it, 0.5)
    it.offset_prev = 10^6
    @test_throws BoundsError Diff3D.interpolant_evaluate(it, 0.6)
    # A track whose tangents were shrunk after construction.
    tr = NumberKeyframeTrack(Object3D(), :position, [0.0, 1.0], [0.0, 1.0]; component=1,
                             interpolation=:bezier, in_tangents=[-0.5, 0.0, 0.5, 1.0],
                             out_tangents=[0.5, 0.0, 1.5, 1.0])
    resize!(tr.in_tangents, 1)
    @test_throws BoundsError sample_track(tr, 0.5)
end

@testset "interpolants take integer values and missing or mixed Bezier tangents" begin
    # three.js result buffers are float typed arrays of the values' kind
    # (Interpolant.js:16, new sampleValues.constructor(sampleSize)): integer values
    # interpolate to floats, and an integer result buffer is refused.
    it = Diff3D.LinearInterpolant([0.0, 1.0], [0, 1], 1)
    @test Diff3D.interpolant_evaluate(it, 0.5) == [0.5]
    @test eltype(Diff3D.interpolant_evaluate(it, 0.5)) == Float64
    @test Diff3D.interpolant_evaluate(Diff3D.CubicInterpolant([0.0, 1.0, 2.0], [0, 2, 0], 1), 1.0) == [2.0]
    @test_throws ArgumentError Diff3D.LinearInterpolant([0.0], [1.0], 1, [0])
    @test Diff3D.interpolant_evaluate(Diff3D.DiscreteInterpolant([0.0], [1], 1), 0.0) == [1]
    # BezierInterpolant needs settings.inTangents/outTangents (BezierInterpolant.js:35).
    @test_throws ArgumentError Diff3D.BezierInterpolant([0.0, 1.0], [1.0, 2.0], 1)
    @test_throws ArgumentError Diff3D.BezierInterpolant([0.0, 1.0], [1.0, 2.0], 1; in_tangents=[0.0, 1, 1, 2])
    a = Diff3D.BezierInterpolant([0.0, 1.0], [1.0, 2.0], 1; in_tangents=[0, 1, 1, 2], out_tangents=[0.0, 1, 1, 2])
    b = Diff3D.BezierInterpolant([0.0, 1.0], [1.0, 2.0], 1; in_tangents=[0.0, 1, 1, 2], out_tangents=[0.0, 1, 1, 2])
    @test Diff3D.interpolant_evaluate(a, 0.3) == Diff3D.interpolant_evaluate(b, 0.3)
end

@testset "track names reject JavaScript line terminators inside accessors as three.js does" begin
    # PropertyBinding.js:95-108: the accessors are `(.+)` and JavaScript's `.` excludes
    # \n, \r, U+2028 and U+2029; the pattern ends with `$`, which without the m flag
    # matches only at the end. three.js r186 parseTrackName throws for each of these.
    for name in ("a.position[x]\n", "a.position[\r]", "a.position[ ]", "a.p[x y]",
                 "a.b[\n].p", "a.position[x]\r\n")
        @test_throws ArgumentError Diff3D.parse_track_name(name)
    end
    # ...and parses these (nodeName, objectName, objectIndex, propertyName, propertyIndex).
    r = Diff3D.parse_track_name("a.b[x].c\n")
    @test (r.node_name, r.object_name, r.object_index, r.property_name, r.property_index) ==
          ("a", "b", "x", "c\n", nothing)
    r = Diff3D.parse_track_name("a.p[x‧y]")
    @test (r.node_name, r.property_name, r.property_index) == ("a", "p", "x‧y")
    r = Diff3D.parse_track_name("a.position\n")
    @test (r.node_name, r.property_name) == ("a", "position\n")
    r = Diff3D.parse_track_name("a.materials[2].color")
    @test (r.object_name, r.object_index, r.property_name) == ("materials", "2", "color")
end

@testset "save_gltf raises for Bezier tracks instead of writing them as LINEAR" begin
    # three.js r186 GLTFExporter.processAnimation (GLTFExporter.js:2352-2374) writes a
    # Bezier track as LINEAR with its key values, dropping the curve.
    geo = BoxGeometry()
    set_attribute!(geo, :morphPosition0, zeros(3 * geo.n_vertices), 3)
    mesh = Mesh(geo, MeshStandardMaterial(); name="m", morph_target_influences=[0.0],
                morph_target_names=["lift"])
    scene = Scene(); add!(scene, mesh)
    tan = [-0.25, 0.0, 0.25, 1.0]
    out = tempname() * ".gltf"
    for tr in (KeyframeTrack(mesh, :position, [0.0, 1.0], [Vec3(), Vec3(1.0, 0, 0)]; interpolation=:bezier,
                             in_tangents=[-0.25, 0, -0.25, 0, -0.25, 0, 0.75, 1, 0.75, 0, 0.75, 0],
                             out_tangents=[0.25, 0, 0.25, 0, 0.25, 0, 1.25, 1, 1.25, 0, 1.25, 0]),
               MorphWeightsKeyframeTrack(mesh, :morph_target_influences, [0.0, 1.0], [[0.0], [1.0]];
                                         interpolation=:bezier, in_tangents=tan, out_tangents=tan .+ 0.5),
               NumberKeyframeTrack(mesh, :morph_target_influences, [0.0, 1.0], [0.0, 1.0]; component=1,
                                   interpolation=:bezier, in_tangents=tan, out_tangents=tan .+ 0.5))
        @test_throws "save_gltf: Bezier (:bezier) tracks cannot be exported" save_gltf(
            out, scene; animations=[AnimationClip("b", AbstractKeyframeTrack[tr])])
    end
    @test !isfile(out)
    save_gltf(out, scene; animations=[AnimationClip("l", AbstractKeyframeTrack[
        KeyframeTrack(mesh, :position, [0.0, 1.0], [Vec3(), Vec3(1.0, 0, 0)])])])
    @test isfile(out)
    rm(out; force=true)
end

@testset "the web player refuses Bool tracks on properties it does not apply" begin
    # The player applies a Bool (0/1 step) track to visible, the renderable flags
    # setRenderableAnim writes and texture matrix_auto_update; other properties were
    # dropped from the page without a word.
    box = Mesh(BoxGeometry(), MeshStandardMaterial(; map=DataTexture(ones(2, 2, 4))); name="box")
    ok = AbstractKeyframeTrack[Diff3D.BooleanKeyframeTrack(box, :visible, [0.0, 1.0], [true, false]),
                               Diff3D.BooleanKeyframeTrack(box, "material.transparent", [0.0], [true]),
                               Diff3D.BooleanKeyframeTrack(box, "material.depth_test", [0.0], [false]),
                               Diff3D.BooleanKeyframeTrack(box, "material.map_matrix_auto_update", [0.0], [false])]
    for tr in ok
        @test Diff3D._web_clip_json(AnimationClip("v", 1.0, AbstractKeyframeTrack[tr])) isa AbstractString
    end
    for tr in (Diff3D.BooleanKeyframeTrack(box, :cast_shadow, [0.0], [true]),
               Diff3D.BooleanKeyframeTrack(box, "material.wireframe", [0.0], [true]))
        @test_throws "the web player cannot play a BooleanKeyframeTrack" Diff3D._web_clip_json(
            AnimationClip("v", 1.0, AbstractKeyframeTrack[tr]))
    end
end
