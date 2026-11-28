using Test, Diff3D
using Random: MersenneTwister

# Oracle: three.js r186 examples/jsm/loaders run under Node v26 on the same
# bytes these helpers generate. Numbers marked "three.js" below are what those
# loaders reported. three.js stores keyframes and attributes as Float32Array,
# so those numbers are compared after rounding Diff3D's Float64 values to
# Float32.

# Every hostile input must end in a result or an ArgumentError.
function _mf_returns_or_argerror(f)
    try
        f()
        return true
    catch err
        err isa ArgumentError && return true
        @info "unexpected exception" exception = (err, catch_backtrace())
        return false
    end
end

# Fixed-seed byte mutations of `data`: replacements, insertions, deletions and
# truncations, each passed to `parse`.
function _mf_fuzz(parse, data::Vector{UInt8}; seed=20261129, rounds=400)
    rng = MersenneTwister(seed)
    ok = true
    alphabet = UInt8[codeunits(" \t\r\n{}0123456789.-+eE")..., 0x00, 0xff, 0x80]
    for _ in 1:rounds
        bytes = copy(data)
        for _ in 1:rand(rng, 1:4)
            isempty(bytes) && break
            k = rand(rng, 1:length(bytes))
            op = rand(rng, 1:4)
            if op == 1
                bytes[k] = rand(rng, Bool) ? rand(rng, alphabet) : rand(rng, UInt8)
            elseif op == 2
                insert!(bytes, k, rand(rng, alphabet))
            elseif op == 3
                deleteat!(bytes, k)
            else
                resize!(bytes, k - 1)
            end
        end
        ok &= _mf_returns_or_argerror(() -> parse(bytes))
    end
    return ok
end

_mf_f32(v) = Float32.(v)
_mf_vec(v) = [v.x, v.y, v.z]
_mf_flat(values::Vector{<:Vec3}) = reduce(vcat, [[v.x, v.y, v.z] for v in values])
_mf_flat(values::Vector{<:Quaternion}) = reduce(vcat, [[q.x, q.y, q.z, q.w] for q in values])

# ---------------------------------------------------------------- BVH ----

const _BVH_T1 = """
HIERARCHY
ROOT Hips
{
\tOFFSET 0.00 1.50 -2.25
\tCHANNELS 6 Xposition Yposition Zposition Zrotation Xrotation Yrotation
\tJOINT Chest
\t{
\t\tOFFSET 0.0 5.21 0.1
\t\tCHANNELS 3 Zrotation Xrotation Yrotation
\t\tEnd Site
\t\t{
\t\t\tOFFSET 0.0 3.0 0.0
\t\t}
\t}
\tJOINT Leg
\t{
\t\tOFFSET 1.0 -2.0 0.0
\t\tCHANNELS 3 Yrotation Xrotation Zrotation
\t\tEnd Site
\t\t{
\t\t\tOFFSET 0.0 -4.0 0.5
\t\t}
\t}
}
MOTION
Frames: 3
Frame Time: 0.0333333
1.0 2.0 3.0 10.0 20.0 30.0 5.5 -7.25 12.0 -45.0 90.0 1.5
-1.0 0.5 0.25 -170.0 33.3 0.001 0 0 0 180 -180 360
0.125 0 0 0 0 0 1 2 3 4 5 6
"""

# three.js BVHLoader.parse(_BVH_T1): track name => (times, values).
const _BVH_T1_TRACKS = [
    "Hips.position" => [1, 3.5, 0.75, -1, 2, -2, 0.125, 1.5, -2.25],
    "Hips.quaternion" => [0.14487811923027039, 0.2685358226299286, 0.12767943739891052,
        0.9437143802642822, 0.024980589747428894, -0.28543350100517273,
        -0.9544269442558289, 0.08350404351949692, 0, 0, 0, 1],
    "Chest.position" => [0, 5.210000038146973, 0.10000000149011612, 0, 5.210000038146973,
        0.10000000149011612, 0, 5.210000038146973, 0.10000000149011612],
    "Chest.quaternion" => [-0.06781225651502609, 0.10118234157562256, 0.0410185270011425,
        0.991706132888794, 0, 0, 0, 1, 0.0172173622995615, 0.026324212551116943,
        0.009179050102829933, 0.9994630217552185],
    "Leg.position" => [1, -2, 0, 1, -2, 0, 1, -2, 0],
    "Leg.quaternion" => [0.6496834754943848, -0.27912604808807373, 0.27912604808807373,
        0.6496834754943848, 6.123234262925839e-17, -6.123234262925839e-17, -1,
        -1.2246468525851679e-16, 0.0453578345477581, 0.03253702446818352,
        0.050734084099531174, 0.9971509575843811],
]
const _BVH_T1_TIMES = [0, 0.03333330154418945, 0.0666666030883789]   # three.js

_bvh_track_name(t) = t.target.name * "." * String(t.property)

function _bvh_check_t1(r; positions=true, rotations=true)
    bones = r.skeleton.bones
    # three.js: bones in file order, end sites named "ENDSITE".
    @test [b.name for b in bones] == ["Hips", "Chest", "ENDSITE", "Leg", "ENDSITE"]
    @test [_mf_vec(b.position) for b in bones] ==
          [[0, 1.5, -2.25], [0, 5.21, 0.1], [0, 3, 0], [1, -2, 0], [0, -4, 0.5]]
    @test [b.parent === nothing ? 0 : findfirst(x -> x === b.parent, bones) for b in bones] ==
          [0, 1, 2, 1, 4]
    @test all(b -> all(iszero, (b.rotation.x, b.rotation.y, b.rotation.z)), bones)
    expected = [p for p in _BVH_T1_TRACKS if
                (positions && endswith(p.first, "position")) ||
                (rotations && endswith(p.first, "quaternion"))]
    @test r.clip.name == "animation"
    @test [_bvh_track_name(t) for t in r.clip.tracks] == first.(expected)
    for (t, (name, values)) in zip(r.clip.tracks, expected)
        @test t isa (endswith(name, "quaternion") ? QuaternionKeyframeTrack : KeyframeTrack)
        @test t.interpolation === (t isa QuaternionKeyframeTrack ? :slerp : :linear)
        @test _mf_f32(t.times) == _mf_f32(_BVH_T1_TIMES)
        @test _mf_f32(_mf_flat(t.values)) == _mf_f32(values)
        # the bone a track drives is the bone it was read for
        @test any(b -> b === t.target, bones)
    end
    @test Float32(r.clip.duration) == Float32(0.0666666030883789)   # three.js
    @test r.clip.duration == 2 * 0.0333333
end

@testset "BVH skeleton and clip match three.js BVHLoader" begin
    _bvh_check_t1(Diff3D.parse_bvh(_BVH_T1))
    _bvh_check_t1(Diff3D.parse_bvh(_BVH_T1; animate_bone_positions=false); positions=false)
    _bvh_check_t1(Diff3D.parse_bvh(_BVH_T1; animate_bone_rotations=false); rotations=false)
    none = Diff3D.parse_bvh(_BVH_T1; animate_bone_positions=false,
                            animate_bone_rotations=false)
    @test isempty(none.clip.tracks) && none.clip.duration == 0.0
    # The tracks read the exact keyframes three.js builds before its Float32
    # storage: q = qZ(10) * qX(20) * qY(30) for Hips' Zrotation Xrotation Yrotation (BVHLoader.js:225-233).
    r = Diff3D.parse_bvh(_BVH_T1)
    deg = x -> x * Float64(π) / 180
    q = quat_multiply(quat_multiply(quat_from_axis_angle(Vec3(0.0, 0, 1), deg(10.0)),
                                    quat_from_axis_angle(Vec3(1.0, 0, 0), deg(20.0))),
                      quat_from_axis_angle(Vec3(0.0, 1, 0), deg(30.0)))
    q1 = r.clip.tracks[2].values[1]
    @test isapprox([q1.x, q1.y, q1.z, q1.w], [q.x, q.y, q.z, q.w]; atol=1e-15)
    # Skeleton bind inverses invert the offset hierarchy.
    for (b, inv) in zip(r.skeleton.bones, r.skeleton.bind_inverses)
        @test inv == mat4_inverse(compute_world_matrix(b))
    end
    @test isapprox(_mf_vec(mat4_get_position(r.skeleton.bind_inverses[3])), [0, -9.71, 2.15];
                   atol=1e-14)
    # Line endings, a byte-order mark, blank lines and spacing do not matter.
    crlf = "﻿" * replace(_BVH_T1, "\n" => "\r\n\r\n", "\t" => "  ")
    _bvh_check_t1(Diff3D.parse_bvh(crlf))
    cr = replace(_BVH_T1, "\n" => "\r")
    _bvh_check_t1(Diff3D.parse_bvh(cr))
    # lower-case node keywords are accepted, as BVHLoader.js:271-279 upper-cases them
    _bvh_check_t1(Diff3D.parse_bvh(replace(_BVH_T1, "JOINT" => "joint", "End Site" => "end site")))
    mktempdir() do dir
        path = joinpath(dir, "t1.bvh")
        write(path, _BVH_T1)
        _bvh_check_t1(Diff3D.load_bvh(path))
        _bvh_check_t1(Diff3D.BVHLoader(path; animate_bone_rotations=false); rotations=false)
    end
end

@testset "BVH clip poses the skeleton as a three.js AnimationMixer does" begin
    r = Diff3D.parse_bvh(_BVH_T1)
    mixer = AnimationMixer(r.clip)
    mixer_update!(mixer, 0.05)
    # three.js: AnimationMixer(bones[0]).clipAction(clip).play(); update(0.05)
    expected = [([-0.4374983906730562, 1.7499992847435806, -2.1250003576282097],
                 [0.01696959261533773, -0.1938981537185649, -0.6483528447037586, 0.7360394974324141]),
                ([0, 5.210000038146973, 0.10000000149011612],
                 [0.008609861681929672, 0.01316391123143214, 0.004590154425621911, 0.9998657456586038]),
                ([0, 3, 0], [0, 0, 0, 1]),
                ([1, -2, 0], [-0.03128901547454881, -0.022444886803598293,
                              -0.7248205780828719, -0.6878606982321431]),
                ([0, -4, 0.5], [0, 0, 0, 1])]
    for (b, (p, qe)) in zip(r.skeleton.bones, expected)
        @test isapprox(_mf_vec(b.position), p; atol=2e-6)
        q = quat_from_euler(b.rotation.x, b.rotation.y, b.rotation.z; order=b.rotation.order)
        # three.js interpolates Float32 keys; q and -q are the same rotation
        @test abs(quat_dot(q, Quaternion(qe...))) ≈ 1 atol = 1e-6
    end
end

_bvh_file(body, motion) = "HIERARCHY\nROOT r\n{\nOFFSET 0 0 0\nCHANNELS 1 Xrotation\n" *
                          body * "}\nMOTION\n" * motion

@testset "BVH malformed input raises ArgumentError" begin
    parse = Diff3D.parse_bvh
    good_motion = "Frames: 1\nFrame Time: 0.1\n5\n"
    @test parse(_bvh_file("", good_motion)).clip.tracks[2].values[1].x > 0
    bad = [
        "",                                                       # empty
        "MOTION\n",                                               # no HIERARCHY
        replace(_BVH_T1, "\tOFFSET 0.00 1.50 -2.25" => "\tOFFSET 0.00 1.50"),
        replace(_BVH_T1, "-2.25" => "-2.25 7"),                   # four OFFSET values
        replace(_BVH_T1, "-2.25" => "nan"),
        replace(_BVH_T1, "-2.25" => "Infinity"),
        replace(_BVH_T1, "-2.25" => "1.0x"),                      # parseFloat would read 1.0
        replace(_BVH_T1, "CHANNELS 6" => "CHANNELS 5"),           # count disagrees
        replace(_BVH_T1, "CHANNELS 6" => "CHANNELS -6"),
        replace(_BVH_T1, "CHANNELS 6" => "CHANNELS 99999999999999999999999"),
        replace(_BVH_T1, "Zrotation Xrotation Yrotation\n\t\tEnd" => "Zrotation Wrotation Yrotation\n\t\tEnd"),
        replace(_BVH_T1, "ROOT Hips\n{" => "ROOT Hips\n"),         # missing {
        replace(_BVH_T1, "ROOT Hips" => "ROOT"),                  # no name
        replace(_BVH_T1, "ROOT Hips" => "BONE Hips"),
        replace(_BVH_T1, "\t\t\tOFFSET 0.0 3.0 0.0\n" => "\t\t\tOFFSET 0.0 3.0 0.0\n\t\t\tJOINT x\n"),
        replace(_BVH_T1, "MOTION" => "ROOT b\n{\nOFFSET 0 0 0\nCHANNELS 0\n}\nMOTION"),
        replace(_BVH_T1, "Frames: 3" => "Frames: 4"),             # a frame line missing
        replace(_BVH_T1, "Frames: 3" => "Frames: -3"),
        replace(_BVH_T1, "Frames: 3" => "Frames: 3.5"),
        replace(_BVH_T1, "Frames: 3" => "Frames: 999999999999999999"),
        replace(_BVH_T1, "Frames: 3" => "Frames: 99999999999999999999999999"),
        replace(_BVH_T1, "Frames: 3" => "Frames:3"),
        replace(_BVH_T1, "Frame Time: 0.0333333" => "Frame Time: 0"),
        replace(_BVH_T1, "Frame Time: 0.0333333" => "Frame Time: -1"),
        replace(_BVH_T1, "Frame Time: 0.0333333" => "Frame Time: 1e308"),   # times overflow
        replace(_BVH_T1, "Frame Time: 0.0333333" => "Frame Time:"),
        replace(_BVH_T1, " 1.5\n" => "\n"),                       # a value short
        replace(_BVH_T1, " 1.5\n" => " 1.5 2.5\n"),               # a value too many
        replace(_BVH_T1, " 1.5\n" => " nan\n"),
        _BVH_T1[1:findfirst("MOTION", _BVH_T1)[1] - 3],           # truncated in the hierarchy
        "HIERARCHY\nEnd Site\n{\nOFFSET 0 0 0\n}\nMOTION\nFrames: 1\nFrame Time: 1\n0\n",
        _bvh_file("", "Frames: 0\nFrame Time: 0.1\n"),            # tracks without keys
    ]
    for (i, text) in enumerate(bad)
        @test_throws ArgumentError parse(text)
    end
    # three.js KeyframeTrack.js throws on a track without keys; with no tracks
    # a frameless file is a skeleton.
    @test length(parse(_bvh_file("", "Frames: 0\nFrame Time: 0.1\n");
                       animate_bone_positions=false, animate_bone_rotations=false).skeleton.bones) == 1
    # Recursion bomb: nesting beyond 1024 joints deep.
    deep(n) = _bvh_file(repeat("JOINT j\n{\nOFFSET 1 0 0\nCHANNELS 1 Xrotation\n", n) *
                        repeat("}\n", n),
                        "Frames: 1\nFrame Time: 0.1\n" * join(fill("0", n + 1), " ") * "\n")
    @test length(parse(deep(1000)).skeleton.bones) == 1001
    @test_throws ArgumentError parse(deep(1100))
    @test_throws ArgumentError parse(deep(200_000))
    # Joints without channels: joints x frames may not outgrow the file.
    wide(n, m) = "HIERARCHY\nROOT r\n{\nOFFSET 0 0 0\nCHANNELS 0\n" *
                 repeat("JOINT j\n{\nOFFSET 0 0 0\nCHANNELS 0\n}\n", n) *
                 "}\nMOTION\nFrames: $m\nFrame Time: 0.1\n" * repeat("x\n", m)
    @test length(parse(wide(10, 100)).clip.tracks) == 22
    @test_throws ArgumentError parse(wide(3000, 3000))
    # Every prefix of a valid file returns or raises ArgumentError, as does a
    # fixed-seed mutation of it.
    @test all(k -> _mf_returns_or_argerror(() -> parse(_BVH_T1[1:k])),
              filter(k -> isvalid(_BVH_T1, k), 0:ncodeunits(_BVH_T1)))
    @test _mf_fuzz(bytes -> parse(String(bytes)), Vector{UInt8}(codeunits(_BVH_T1)))
end

function _bvh_large(nframes; joints=60)
    io = IOBuffer()
    print(io, "HIERARCHY\nROOT root\n{\nOFFSET 0 0 0\nCHANNELS 6 Xposition Yposition Zposition Zrotation Xrotation Yrotation\n")
    for j in 1:joints
        print(io, "JOINT j$j\n{\nOFFSET 0.5 1.25 -0.75\nCHANNELS 3 Zrotation Xrotation Yrotation\n}\n")
    end
    print(io, "}\nMOTION\nFrames: $nframes\nFrame Time: 0.008333\n")
    for f in 1:nframes
        for c in 1:(6 + 3joints)
            print(io, round(sin(0.01f + c); digits=4), c == 6 + 3joints ? "\n" : " ")
        end
    end
    return String(take!(io))
end

_bvh_allocations(text) = @allocations Diff3D.parse_bvh(text)

@testset "BVH parsing does not allocate per frame" begin
    small, large = _bvh_large(1000), _bvh_large(2000)
    _bvh_allocations(small); _bvh_allocations(large)
    # Doubling the frames leaves the number of allocations unchanged: buffers
    # are sized once from the frame count.
    @test _bvh_allocations(large) - _bvh_allocations(small) <= 2
    r = Diff3D.parse_bvh(large)
    @test length(r.clip.tracks) == 122 && length(r.clip.tracks[1].times) == 2000
end
