using Test, Diff3D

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

# A 64-bit linear congruential generator (Knuth's MMIX constants): `next(n)` is
# uniform enough in 1:n for choosing mutations, and unlike a Random stream it is
# the same on every Julia version without a test dependency.
mutable struct _MFStream
    state::UInt64
end
function _mf_next(r::_MFStream, n::Int)
    r.state = r.state * 0x5851f42d4c957f2d + 0x14057b7ef767814f
    return Int((r.state >> 33) % UInt64(n)) + 1
end

# Fixed-seed byte mutations of `data`: replacements, insertions, deletions and
# truncations, each passed to `parse`.
function _mf_fuzz(parse, data::Vector{UInt8}; seed=20261129, rounds=40)
    rng = _MFStream(UInt64(seed))
    ok = true
    alphabet = UInt8[codeunits(" \t\r\n{}0123456789.-+eE")..., 0x00, 0xff, 0x80]
    for _ in 1:rounds
        bytes = copy(data)
        for _ in 1:_mf_next(rng, 4)
            isempty(bytes) && break
            k = _mf_next(rng, length(bytes))
            op = _mf_next(rng, 4)
            if op == 1
                bytes[k] = _mf_next(rng, 2) == 1 ? alphabet[_mf_next(rng, length(alphabet))] :
                    UInt8(_mf_next(rng, 256) - 1)
            elseif op == 2
                insert!(bytes, k, alphabet[_mf_next(rng, length(alphabet))])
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

# Prefix lengths for truncation checks of an n-byte file: every 13th, plus the
# first and last 32 (the whole file included).
_mf_cuts(n::Int) = union(0:13:n, 0:min(31, n), max(0, n - 32):n)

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
    # JavaScript parseFloat and parseInt read the longest numeric prefix:
    # three.js gives the root offset (0, 1.5, 1) for "1.0x" and 3 frames for
    # "Frames: 3.5" or "Frames: 0x3" (BVHLoader.js:145, :306).
    prefix = parse(replace(_BVH_T1, "-2.25" => "1.0x"))
    @test prefix.skeleton.bones[1].position == Vec3(0.0, 1.5, 1.0)
    for frames in ("3.5", "0x3")
        @test Float32.(parse(replace(_BVH_T1, "Frames: 3" => "Frames: $frames")).clip.tracks[1].times) ==
              _BVH_T1_TIMES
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
    # Prefixes of a valid file return or raise ArgumentError, as do
    # fixed-seed mutations of it.
    @test all(k -> _mf_returns_or_argerror(() -> parse(_BVH_T1[1:k])),
              filter(k -> isvalid(_BVH_T1, k), _mf_cuts(ncodeunits(_BVH_T1))))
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

# ---------------------------------------------------------------- 3DS ----

_le16(x) = collect(reinterpret(UInt8, [htol(UInt16(x))]))
_le32(x) = collect(reinterpret(UInt8, [htol(UInt32(x))]))
_lei16(x) = collect(reinterpret(UInt8, [htol(Int16(x))]))
_lef32(x...) = reduce(vcat, [collect(reinterpret(UInt8, [htol(Float32(v))])) for v in x];
                      init=UInt8[])
_cstr(s) = UInt8[codeunits(s)..., 0x00]
_chunk(id, parts...) = (body = reduce(vcat, [collect(UInt8, p) for p in parts]; init=UInt8[]);
                        UInt8[_le16(id); _le32(6 + length(body)); body])

# Two materials, a master scale, and three objects: "box" with texture
# coordinates, two material groups and a local coordinate matrix, "plain"
# without groups, "one" with a single group. `interleaved` lists the box's
# group faces as [0, 2] and [1, 3] instead of [0, 1] and [2, 3].
function _tds_fixture(; interleaved=false)
    red = _chunk(0xAFFF,
        _chunk(0xA000, _cstr("red")),
        _chunk(0xA010, _chunk(0x0011, UInt8[10, 20, 30])),
        _chunk(0xA020, _chunk(0x0011, UInt8[255, 0, 0]), _chunk(0x0012, UInt8[1, 2, 3])),
        _chunk(0xA030, _chunk(0x0010, _lef32(0.5, 0.25, 0.125))),
        _chunk(0xA040, _chunk(0x0030, _lei16(45))),
        _chunk(0xA050, _chunk(0x0031, _lef32(0.25))),
        _chunk(0xA081),
        _chunk(0xA200, _chunk(0x0030, _lei16(100)), _chunk(0xA300, _cstr("red.png")),
               _chunk(0xA354, _lef32(2)), _chunk(0xA356, _lef32(3)),
               _chunk(0xA358, _lef32(0.5)), _chunk(0xA35A, _lef32(-0.25))),
        _chunk(0xA100, _le16(3)))
    wire = _chunk(0xAFFF,
        _chunk(0xA000, _cstr("wire")),
        _chunk(0xA085), _chunk(0xA087, UInt8[3]), _chunk(0xA083),
        _chunk(0xA020, _chunk(0x0013, _lef32(0.1, 0.2, 0.3))),
        _chunk(0xA040, _chunk(0x0031, _lef32(0.75))),
        _chunk(0xA230, _chunk(0xA300, _cstr("bump.png"))),
        _chunk(0xA210, _chunk(0xA300, _cstr("op.png"))),
        _chunk(0xA204, _chunk(0xA300, _cstr("spec.png"))))
    pts = [0 0 0; 1 0 0; 1 1 0; 0 1 0; 0 0 1; 1 0 1.5]
    faces = [0 1 2; 0 2 3; 0 1 4; 1 5 4]
    groups = interleaved ? (("red", [0, 2]), ("wire", [1, 3])) :
                           (("red", [0, 1]), ("wire", [2, 3]))
    box = _chunk(0x4000, _cstr("box"), _chunk(0x4100,
        _chunk(0x4110, _le16(6), _lef32(vec(permutedims(pts))...)),
        _chunk(0x4140, _le16(6), _lef32(0, 0, 1, 0, 1, 1, 0, 1, 0.5, 0.5, 0.25, 0.75)),
        _chunk(0x4120, _le16(4),
               reduce(vcat, [[_le16(faces[i, 1]); _le16(faces[i, 2]); _le16(faces[i, 3]);
                              _le16(7)] for i in 1:4]),
               [_chunk(0x4130, _cstr(n), _le16(length(f)), reduce(vcat, _le16.(f)))
                for (n, f) in groups]...),
        _chunk(0x4160, _lef32(0, 2, 0, -2, 0, 0, 0, 0, 2, 1, 2, 3))))
    plain = _chunk(0x4000, _cstr("plain"), _chunk(0x4100,
        _chunk(0x4110, _le16(3), _lef32(0, 0, 0, 2, 0, 0, 0, 3, 0)),
        _chunk(0x4120, _le16(1), _le16(0), _le16(1), _le16(2), _le16(0))))
    one = _chunk(0x4000, _cstr("one"), _chunk(0x4100,
        _chunk(0x4110, _le16(4), _lef32(0, 0, 0, 1, 0, 0, 1, 1, 0, 0, 1, 0)),
        _chunk(0x4120, _le16(2), _le16(0), _le16(1), _le16(2), _le16(0),
               _le16(0), _le16(2), _le16(3), _le16(0),
               _chunk(0x4130, _cstr("red"), _le16(2), _le16(0), _le16(1)))))
    return _chunk(0x4D4D, _chunk(0x0002, _le32(3)),
                  _chunk(0x3D3D, _chunk(0x3D3E, _le32(3)), _chunk(0x0100, _lef32(2.5)),
                         red, wire, box, plain, one))
end

function _tds_textures(dir)
    for f in ("red.png", "bump.png", "op.png", "spec.png")
        save_png(joinpath(dir, f), fill(0.5, 2, 2, 3))
    end
    return dir
end

_rgb(c) = [c.r, c.g, c.b]

# three.js TDSLoader.parse(_tds_fixture(), "base/"), TextureLoader.load
# recording its URL.
const _TDS_BOX_NORMALS = [0.8944271802902222, -0.4472135901451111, 0, 0.3713906705379486,
    -0.9284766912460327, 0, 1, 0, 0, 1, 0, 0, 0, -1, 0, 0, -1, 0]
const _TDS_BOX_POSITIONS = [-1, -1.5, 0.5, -1, -1.5, 0, -1, -1, 0, -1, -1, 0.5, -0.5, -1.5,
    0.5, -0.25, -1.5, 0]

function _tds_check_red(m)
    @test _rgb(m.color) == [1, 0, 0]                 # diffuse after ambient
    @test _rgb(m.specular) == [0.5, 0.25, 0.125]
    @test m.shininess == 45 && m.opacity == 0.75 && m.transparent
    @test m.side === :double && !m.wireframe && m.blending.mode === :normal
    @test m.map isa Texture && m.map.colorspace === :linear
    @test (m.map.offset, m.map.repeat) == (Vec2(0.5, -0.25), Vec2(2.0, 3.0))
    @test m.bump_map === nothing && m.alpha_map === nothing && m.specular_map === nothing
end

@testset "3DS meshes and materials match three.js TDSLoader" begin
    mktempdir() do dir
        _tds_textures(dir)
        r = Diff3D.parse_3ds(_tds_fixture(), dir)
        g = r.group
        @test g isa Group && g.name == "" && g.scale == Vec3(2.5, 2.5, 2.5)
        @test sort(collect(keys(r.materials))) == ["red", "wire"]
        @test [m.name for m in g.children] == ["box", "plain", "one"]
        @test all(m -> m.parent === g, g.children)
        box, plain, one = g.children
        # box: local matrix decomposed (three.js position (1, 3, 2), quaternion
        # (0, -0.7071067811865475, 0, 0.7071067811865476), scale 2) and the
        # vertices taken through its inverse.
        @test box.position == Vec3(1.0, 3.0, 2.0) && box.scale == Vec3(2.0, 2.0, 2.0)
        q = quat_from_euler(box.rotation.x, box.rotation.y, box.rotation.z; order=box.rotation.order)
        @test [q.x, q.y, q.z, q.w] ≈ [0, -0.7071067811865475, 0, 0.7071067811865476] atol = 1e-15
        geo = box.geometry
        @test geo.positions == _TDS_BOX_POSITIONS
        @test geo.uvs == [0, 0, 1, 0, 1, 1, 0, 1, 0.5, 0.5, 0.25, 0.75]
        @test geo.indices .- 1 == [0, 1, 2, 0, 2, 3, 0, 1, 4, 1, 5, 4]
        @test _mf_f32(geo.normals) == _mf_f32(_TDS_BOX_NORMALS)
        # three.js groups {start 0, count 6, materialIndex 0}, {6, 6, 1}
        # (index entries) are faces 1-2 and 3-4.
        @test get_groups(geo) == [(1, 2, 0), (3, 2, 1)]
        # World positions are the file's vertices, as M * inverse(M) * v.
        world = compute_world_matrix(box)
        file_pts = [0 0 0; 1 0 0; 1 1 0; 0 1 0; 0 0 1; 1 0 1.5]
        for i in 1:6
            p = mat4_transform_point(world, get_vertex(geo, i))
            @test _mf_vec(p) ≈ 2.5 .* file_pts[i, :] atol = 1e-12
        end
        @test box.material isa AbstractVector && length(box.material) == 2
        _tds_check_red(box.material[1])
        wire = box.material[2]
        @test _rgb(wire.color) == Float64.(Float32[0.1, 0.2, 0.3])
        @test wire.specular == MeshPhongMaterial().specular     # 0x111111
        @test wire.shininess == 75 && wire.opacity == 1 && !wire.transparent
        @test wire.wireframe && wire.side === :front && wire.blending.mode === :additive
        @test wire.map === nothing
        @test all(t -> t isa Texture && t.offset == Vec2(0.0, 0.0) && t.repeat == Vec2(1.0, 1.0),
                  (wire.bump_map, wire.alpha_map, wire.specular_map))
        # plain: no groups, the default MeshPhongMaterial; one: a single group
        # keeps its group and gets the material itself.
        @test plain.geometry.positions == [0, 0, 0, 2, 0, 0, 0, 3, 0]
        @test plain.geometry.normals == [0, 0, 1, 0, 0, 1, 0, 0, 1]
        @test isempty(plain.geometry.uvs) && isempty(get_groups(plain.geometry))
        @test plain.material isa MeshPhongMaterial && plain.material.color == Color3(1.0, 1.0, 1.0)
        @test plain.material.shininess == 30
        @test one.geometry.indices .- 1 == [0, 1, 2, 0, 2, 3]
        @test get_groups(one.geometry) == [(1, 2, 0)]
        @test one.material isa MeshPhongMaterial
        _tds_check_red(one.material)
        # resource_path and load_3ds/TDSLoader resolve the images.
        @test Diff3D.parse_3ds(_tds_fixture(); resource_path=dir).group.children[1].geometry.positions ==
              _TDS_BOX_POSITIONS
        path = joinpath(dir, "model.3ds")
        write(path, _tds_fixture())
        @test [m.name for m in Diff3D.load_3ds(path).group.children] == ["box", "plain", "one"]
        @test length(Diff3D.TDSLoader(path).materials) == 2
        @test_throws ArgumentError Diff3D.parse_3ds(_tds_fixture(), joinpath(dir, "missing"))
    end
end

@testset "3DS material groups cover the faces they list" begin
    mktempdir() do dir
        _tds_textures(dir)
        box = Diff3D.parse_3ds(_tds_fixture(; interleaved=true), dir).group.children[1]
        # Groups list faces [0, 2] (red) and [1, 3] (wire). three.js keeps the
        # index [0,1,2, 0,2,3, 0,1,4, 1,5,4] with groups {0, 6} and {6, 6}
        # (TDSLoader.js:518), so faces 1 and 2 get each other's material; the
        # faces are reordered so each group holds the faces it lists.
        @test box.geometry.indices .- 1 == [0, 1, 2, 0, 1, 4, 0, 2, 3, 1, 5, 4]
        @test get_groups(box.geometry) == [(1, 2, 0), (3, 2, 1)]
        @test _mf_f32(box.geometry.normals) == _mf_f32(_TDS_BOX_NORMALS)
    end
end

@testset "3DS malformed input raises ArgumentError" begin
    parse = bytes -> Diff3D.parse_3ds(bytes, "/nonexistent")
    good = _tds_fixture()
    wrap(parts...) = _chunk(0x4D4D, _chunk(0x3D3D, parts...))
    obj(parts...) = wrap(_chunk(0x4000, _cstr("o"), _chunk(0x4100, parts...)))
    tri = [_chunk(0x4110, _le16(3), _lef32(0, 0, 0, 1, 0, 0, 0, 1, 0))]
    face(a, b, c) = _chunk(0x4120, _le16(1), _le16(a), _le16(b), _le16(c), _le16(0))
    @test length(parse(obj(tri..., face(0, 1, 2))).group.children) == 1
    @test isempty(parse(wrap()).group.children)
    bad = [
        UInt8[],
        UInt8[0x4d, 0x4d, 0x06],                                 # truncated header
        _chunk(0x1234),                                          # not a 3DS file
        good[1:end - 1],                                         # top chunk truncated
        [_le16(0x4D4D); _le32(0)],                               # size 0 (three.js loops)
        [_le16(0x4D4D); _le32(12); _le16(0x3D3D); _le32(0)],     # child size 0
        [_le16(0x4D4D); _le32(12); _le16(0x3D3D); _le32(5)],     # child size below 6
        [_le16(0x4D4D); _le32(12); _le16(0x3D3D); _le32(7)],     # child beyond parent
        [_le16(0x4D4D); _le32(9); UInt8[0, 0, 0]],             # a partial child header
        obj(_chunk(0x4110, _le16(3), _lef32(0, 0, 0, 1, 0, 0))), # vertex count beyond data
        obj(_chunk(0x4110, _le16(1), _lef32(NaN, 0, 0))),
        obj(_chunk(0x4110, _le16(1), _lef32(Inf, 0, 0))),
        obj(tri..., face(0, 1, 3)),                              # face on a missing vertex
        obj(face(0, 1, 2)),                                      # faces without vertices
        obj(tri..., _chunk(0x4120, _le16(2), _le16(0), _le16(1), _le16(2), _le16(0))),
        obj(tri..., face(0, 1, 2), face(0, 1, 2)),               # two face lists
        obj(tri..., _chunk(0x4140, _le16(2), _lef32(0, 0, 1, 1))),   # uv count != vertices
        obj(tri..., _chunk(0x4140, _le16(3), _lef32(0, 0, 1, 1))),   # uv data short
        obj(tri..., _chunk(0x4160, _lef32(zeros(12)...))),           # singular matrix
        obj(tri..., _chunk(0x4160, _lef32(1, 0, 0))),                # matrix truncated
        obj(tri..., _chunk(0x4120, _le16(1), _le16(0), _le16(1), _le16(2), _le16(0),
                           _chunk(0x4130, _cstr("nomat"), _le16(1), _le16(0)))),   # undefined material
        wrap(_chunk(0xAFFF, _chunk(0xA000, _cstr("m"))),
             _chunk(0x4000, _cstr("o"), _chunk(0x4100, tri...,
                 _chunk(0x4120, _le16(1), _le16(0), _le16(1), _le16(2), _le16(0),
                        _chunk(0x4130, _cstr("m"), _le16(1), _le16(1)))))),   # group face 1 of 1
        wrap(_chunk(0xAFFF, _chunk(0xA000, UInt8[0x61, 0x62]))),      # unterminated name
        wrap(_chunk(0xAFFF, _chunk(0xA020))),                         # colour without value
        wrap(_chunk(0xAFFF, _chunk(0xA020, _chunk(0x0011, UInt8[1, 2])))),
        wrap(_chunk(0xAFFF, _chunk(0xA040))),                         # percentage without value
        wrap(_chunk(0xAFFF, _chunk(0xA040, _chunk(0x0030, _lei16(32767))))),   # shininess 32767
        wrap(_chunk(0xAFFF, _chunk(0xA050, _chunk(0x0031, _lef32(-1))))),      # opacity 2
        wrap(_chunk(0xAFFF, _chunk(0xA020, _chunk(0x0010, _lef32(NaN, 0, 0))))),
        wrap(_chunk(0xAFFF, _chunk(0xA200, _chunk(0xA354, _lef32(2)),
                                   _chunk(0xA300, _cstr("red.png"))))),  # scale before name
        wrap(_chunk(0xAFFF, _chunk(0xA200))),                         # map without name
        wrap(_chunk(0xAFFF, _chunk(0xA200, _chunk(0xA300, _cstr("missing.png"))))),
        wrap(_chunk(0x0100, _lef32(NaN))),                            # master scale
    ]
    for bytes in bad
        @test_throws ArgumentError parse(bytes)
    end
    # Textures that exist but do not decode.
    mktempdir() do dir
        write(joinpath(dir, "junk.png"), "not an image")
        @test_throws ArgumentError Diff3D.parse_3ds(
            wrap(_chunk(0xAFFF, _chunk(0xA200, _chunk(0xA300, _cstr("junk.png"))))), dir)
    end
    # Chunks nested 100 000 deep are skipped by size, not descended into.
    depth = 100_000
    nested = UInt8[]
    for k in 1:depth
        append!(nested, [_le16(0x7777); _le32(6 * (depth - k + 1))])
    end
    @test isempty(parse(wrap(nested)).group.children)
    # Prefixes and fixed-seed mutations return or raise ArgumentError.
    mktempdir() do dir
        _tds_textures(dir)
        p = bytes -> Diff3D.parse_3ds(bytes, dir)
        @test all(k -> _mf_returns_or_argerror(() -> p(good[1:k])), _mf_cuts(length(good)))
        @test _mf_fuzz(p, good)
        @test _mf_fuzz(p, _tds_fixture(; interleaved=true); seed=7)
    end
end

# n objects of `nv` vertices on a strip of nv - 2 triangles.
function _tds_large(nobjects, nv)
    pts = Float32[]
    for i in 0:(nv - 1)
        append!(pts, (i ÷ 2, i % 2, 0.25 * i))
    end
    vertices = _chunk(0x4110, _le16(nv), _lef32(pts...))
    faces = UInt8[]
    for i in 0:(nv - 3)
        append!(faces, [_le16(i); _le16(i + 1); _le16(i + 2); _le16(0)])
    end
    tri = _chunk(0x4100, vertices, _chunk(0x4120, _le16(nv - 2), faces))
    objects = [_chunk(0x4000, _cstr("o$k"), tri) for k in 1:nobjects]
    return _chunk(0x4D4D, _chunk(0x3D3D, objects...))
end

_tds_allocations(bytes) = @allocations Diff3D.parse_3ds(bytes)

@testset "3DS parsing does not allocate per vertex" begin
    small, large = _tds_large(2, 2000), _tds_large(2, 4000)
    _tds_allocations(small); _tds_allocations(large)
    @test _tds_allocations(large) - _tds_allocations(small) <= 2
    @test Diff3D.parse_3ds(large).group.children[2].geometry.n_faces == 3998
end

# ---------------------------------------------------------------- MD2 ----

_lei32(x) = collect(reinterpret(UInt8, [htol(Int32(x))]))
_be32(x) = collect(reinterpret(UInt8, [hton(UInt32(x))]))
_bef32(x...) = reduce(vcat, [collect(reinterpret(UInt8, [hton(reinterpret(UInt32, Float32(v)))]))
                             for v in x]; init=UInt8[])

# MD2 bytes from (s, t) pairs, (v1, v2, v3, t1, t2, t3) triangles and frames
# (name, scale, translate, [(x, y, z, normal index), ...]); `header` edits
# header fields by position after they are computed.
function _md2_bytes(; skin=(64, 32), st, tris, frames, header=Dict{Int,Int}())
    nv = length(frames[1][4])
    framesize = 40 + 4nv
    st_bytes = reduce(vcat, [[_lei16(s); _lei16(t)] for (s, t) in st]; init=UInt8[])
    tri_bytes = reduce(vcat, [reduce(vcat, _le16.(t)) for t in tris]; init=UInt8[])
    frame_bytes = UInt8[]
    for (name, scale, translate, verts) in frames
        append!(frame_bytes, _lef32(scale...), _lef32(translate...))
        nb = zeros(UInt8, 16)
        nb[1:ncodeunits(name)] .= codeunits(name)
        append!(frame_bytes, nb)
        for v in verts
            append!(frame_bytes, UInt8.(v))
        end
    end
    off_st = 68
    off_tris = off_st + length(st_bytes)
    off_frames = off_tris + length(tri_bytes)
    off_end = off_frames + length(frame_bytes)
    fields = [844121161, 8, skin[1], skin[2], framesize, 0, nv, length(st), length(tris), 0,
              length(frames), 68, off_st, off_tris, off_frames, off_end, off_end]
    for (k, v) in header
        fields[k] = v
    end
    return UInt8[reduce(vcat, _lei32.(fields)); st_bytes; tri_bytes; frame_bytes]
end

const _MD2_FRAME_NAMES = ["stand01", "stand02", "stand03", "stand04", "jump1", "jump2", "jump3", "pose"]

function _md2_fixture(; header=Dict{Int,Int}())
    st = [(0, 0), (64, 0), (64, 32), (16, 8), (-8, 40)]
    tris = [(0, 1, 2, 0, 1, 2), (0, 2, 3, 0, 2, 3), (1, 3, 2, 4, 3, 2)]
    base = [(0, 0, 0, 5), (255, 0, 10, 50), (128, 255, 7, 100), (3, 100, 200, 161)]
    frames = Any[]
    for (k, name) in enumerate(_MD2_FRAME_NAMES)
        verts = [(mod(x + 9k, 256), mod(y + 3k, 256), mod(z + k, 256), mod(n + k, 162))
                 for (x, y, z, n) in base]
        push!(frames, (name, (0.5, 0.25 * k, 1.5), (-1.0, 2.0, 0.125 * k), verts))
    end
    return _md2_bytes(; st=st, tris=tris, frames=frames, header=header)
end

# three.js MD2Loader.parse(_md2_fixture()) and the influences an
# AnimationMixer gives the mesh for each clip after update(0), (0.05), (0.1)
# and (0.13).
const _MD2_POSITION = [
    3.5, 1.625, 2.75, 3, 16.625, 2.75, 67.5, 12.125, 2.5, 3.5, 1.625, 2.75, 67.5, 12.125,
    2.5, 5, 301.625, 27.75, 3, 16.625, 2.75, 5, 301.625, 27.75, 67.5, 12.125, 2.5]
const _MD2_NORMAL = [
    0, 0.5257310271263123, 0.8506510257720947, 0.9554229974746704, 0, 0.2952420115470886,
    0.6881909966468811, -0.4253250062465668, -0.587785005569458, 0, 0.5257310271263123,
    0.8506510257720947, 0.6881909966468811, -0.4253250062465668, -0.587785005569458,
    -0.5257310271263123, 0.8506510257720947, 0, 0.9554229974746704, 0, 0.2952420115470886,
    -0.5257310271263123, 0.8506510257720947, 0, 0.6881909966468811, -0.4253250062465668,
    -0.587785005569458]
const _MD2_UV = [
    0, 1, 1, 1, 1, 0, 0, 1, 1, 0, 0.25, 0.75, -0.125, -0.25, 0.25, 0.75, 1, 0]
const _MD2_MORPH_POSITION = [ [
    3.5, 1.625, 2.75, 3, 16.625, 2.75, 67.5, 12.125, 2.5, 3.5, 1.625, 2.75, 67.5, 12.125,
    2.5, 5, 301.625, 27.75, 3, 16.625, 2.75, 5, 301.625, 27.75, 67.5, 12.125, 2.5],
[
    8, 3.25, 5, 7.5, 18.25, 5, 72, 13.75, 4.5, 8, 3.25, 5, 72, 13.75, 4.5, 9.5, 303.25, 55,
    7.5, 18.25, 5, 9.5, 303.25, 55, 72, 13.75, 4.5],
[
    12.5, 4.875, 8.75, 12, 19.875, 8.75, 76.5, 15.375, 8, 12.5, 4.875, 8.75, 76.5, 15.375,
    8, 14, 304.875, 83.75, 12, 19.875, 8.75, 14, 304.875, 83.75, 76.5, 15.375, 8],
[
    17, 6.5, 14, 16.5, 21.5, 14, 81, 17, 13, 17, 6.5, 14, 81, 17, 13, 18.5, 306.5, 114,
    16.5, 21.5, 14, 18.5, 306.5, 114, 81, 17, 13],
[
    21.5, 8.125, 20.75, 21, 23.125, 20.75, 85.5, 18.625, 19.5, 21.5, 8.125, 20.75, 85.5,
    18.625, 19.5, 23, 308.125, 145.75, 21, 23.125, 20.75, 23, 308.125, 145.75, 85.5,
    18.625, 19.5],
[
    26, 9.75, 29, 25.5, 24.75, 29, 90, 20.25, 27.5, 26, 9.75, 29, 90, 20.25, 27.5, 27.5,
    309.75, 179, 25.5, 24.75, 29, 27.5, 309.75, 179, 90, 20.25, 27.5],
[
    30.5, 11.375, 38.75, 30, 26.375, 38.75, 94.5, 21.875, 37, 30.5, 11.375, 38.75, 94.5,
    21.875, 37, 32, 311.375, 213.75, 30, 26.375, 38.75, 32, 311.375, 213.75, 94.5, 21.875,
    37],
[
    35, 13, 50, 34.5, 28, 50, 99, 23.5, 48, 35, 13, 50, 99, 23.5, 48, 36.5, 313, 250, 34.5,
    28, 50, 36.5, 313, 250, 99, 23.5, 48] ]
const _MD2_MORPH_NORMAL = [ [
    0, 0.5257310271263123, 0.8506510257720947, 0.9554229974746704, 0, 0.2952420115470886,
    0.6881909966468811, -0.4253250062465668, -0.587785005569458, 0, 0.5257310271263123,
    0.8506510257720947, 0.6881909966468811, -0.4253250062465668, -0.587785005569458,
    -0.5257310271263123, 0.8506510257720947, 0, 0.9554229974746704, 0, 0.2952420115470886,
    -0.5257310271263123, 0.8506510257720947, 0, 0.6881909966468811, -0.4253250062465668,
    -0.587785005569458],
[
    -0.1476210057735443, 0.6817179918289185, 0.7165669798851013, 1, 0, 0,
    0.587785005569458, -0.6881909966468811, -0.4253250062465668, -0.1476210057735443,
    0.6817179918289185, 0.7165669798851013, 0.587785005569458, -0.6881909966468811,
    -0.4253250062465668, -0.44286298751831055, 0.864188015460968, 0.2388560026884079, 1, 0,
    0, -0.44286298751831055, 0.864188015460968, 0.2388560026884079, 0.587785005569458,
    -0.6881909966468811, -0.4253250062465668],
[
    0.1476210057735443, 0.6817179918289185, 0.7165669798851013, 0.9510560035705566,
    0.26286599040031433, 0.16245999932289124, 0, -0.2952420115470886, -0.9554229974746704,
    0.1476210057735443, 0.6817179918289185, 0.7165669798851013, 0, -0.2952420115470886,
    -0.9554229974746704, -0.2952420115470886, 0.9554229974746704, 0, 0.9510560035705566,
    0.26286599040031433, 0.16245999932289124, -0.2952420115470886, 0.9554229974746704, 0,
    0, -0.2952420115470886, -0.9554229974746704],
[
    0, 0.8506510257720947, 0.5257310271263123, 0.8506510257720947, 0, -0.5257310271263123,
    0, 0, -1, 0, 0.8506510257720947, 0.5257310271263123, 0, 0, -1, -0.30901700258255005,
    0.80901700258255, 0.5, 0.8506510257720947, 0, -0.5257310271263123,
    -0.30901700258255005, 0.80901700258255, 0.5, 0, 0, -1],
[
    0.30901700258255005, 0.80901700258255, 0.5, 0.9554229974746704, 0, -0.2952420115470886,
    0.26286599040031433, -0.16245999932289124, -0.9510560035705566, 0.30901700258255005,
    0.80901700258255, 0.5, 0.26286599040031433, -0.16245999932289124, -0.9510560035705566,
    -0.16245999932289124, 0.9510560035705566, 0.26286599040031433, 0.9554229974746704, 0,
    -0.2952420115470886, -0.16245999932289124, 0.9510560035705566, 0.26286599040031433,
    0.26286599040031433, -0.16245999932289124, -0.9510560035705566],
[
    0.5257310271263123, 0.8506510257720947, 0, 0.864188015460968, 0.2388560026884079,
    -0.44286298751831055, 0, 0.5257310271263123, -0.8506510257720947, 0.5257310271263123,
    0.8506510257720947, 0, 0, 0.5257310271263123, -0.8506510257720947, 0, 1, 0,
    0.864188015460968, 0.2388560026884079, -0.44286298751831055, 0, 1, 0, 0,
    0.5257310271263123, -0.8506510257720947],
[
    0.2952420115470886, 0.9554229974746704, 0, 0.9510560035705566, 0.26286599040031433,
    -0.16245999932289124, 0, 0.2952420115470886, -0.9554229974746704, 0.2952420115470886,
    0.9554229974746704, 0, 0, 0.2952420115470886, -0.9554229974746704, 0,
    0.5257310271263123, 0.8506510257720947, 0.9510560035705566, 0.26286599040031433,
    -0.16245999932289124, 0, 0.5257310271263123, 0.8506510257720947, 0, 0.2952420115470886,
    -0.9554229974746704],
[
    0.44286298751831055, 0.864188015460968, 0.2388560026884079, 0.80901700258255, 0.5,
    -0.30901700258255005, 0.2388560026884079, 0.44286298751831055, -0.864188015460968,
    0.44286298751831055, 0.864188015460968, 0.2388560026884079, 0.2388560026884079,
    0.44286298751831055, -0.864188015460968, -0.1476210057735443, 0.6817179918289185,
    0.7165669798851013, 0.80901700258255, 0.5, -0.30901700258255005, -0.1476210057735443,
    0.6817179918289185, 0.7165669798851013, 0.2388560026884079, 0.44286298751831055,
    -0.864188015460968] ]
const _MD2_SAMPLES = [[[1, 0, 0, 0, 0, 0, 0, 0], [0.5000000074505805, 0.4999999925494195, 0, 0, 0, 0, 0, 0], [0, 0.5000000223517412, 0.49999997764825876, 0, 0, 0, 0, 0], [0, 0, 0.20000010132788681, 0.7999998986721132, 0, 0, 0, 0]], [[0, 0, 0, 0, 1, 0, 0, 0], [0, 0, 0, 0, 0.5000000074505805, 0.4999999925494195, 0, 0], [0, 0, 0, 0, 0, 0.5000000223517412, 0.49999997764825876, 0], [0, 0, 0, 0, 0.7999998986721132, 0, 0.20000010132788681, 0]]]

function _md2_check(r)
    geo = r.geometry
    @test geo.n_vertices == 9 && geo.n_faces == 3 && geo.indices == 1:9
    @test _mf_f32(geo.positions) == _mf_f32(_MD2_POSITION)
    @test _mf_f32(geo.normals) == _mf_f32(_MD2_NORMAL)
    @test _mf_f32(geo.uvs) == _mf_f32(_MD2_UV)
    mesh = r.mesh
    @test mesh.geometry === geo && mesh.material isa MeshBasicMaterial
    @test mesh.morph_target_names == _MD2_FRAME_NAMES        # three.js attribute names
    @test mesh.morph_target_influences == zeros(8)
    # Relative targets: base + delta is three.js's absolute target.
    for k in 1:8
        dp = get_attribute(geo, Symbol("morphPosition", k - 1)).data
        dn = get_attribute(geo, Symbol("morphNormal", k - 1)).data
        @test isapprox(geo.positions .+ dp, _MD2_MORPH_POSITION[k]; rtol=1e-7)
        @test isapprox(geo.normals .+ dn, _MD2_MORPH_NORMAL[k]; atol=1e-7)
    end
    # Clips "stand" (4 frames) and "jump" (3); "pose" has no frame number.
    @test [c.name for c in r.animations] == ["stand", "jump"]
    @test Float32.([c.duration for c in r.animations]) == Float32[0.4, 0.3]   # three.js
    stand = r.animations[1]
    @test [t.morph_name for t in stand.tracks] == ["stand01", "stand02", "stand03", "stand04"]
    @test all(t -> t.target === mesh, stand.tracks)
    # three.js stand01 times [0, 0.1, 0.3, 0.4] values [1, 0, 0, 1]; stand03
    # [0.1, 0.2, 0.3] / [0, 1, 0]
    @test Float32.(stand.tracks[1].times) == Float32[0, 0.1, 0.3, 0.4]
    @test stand.tracks[1].values == [1, 0, 0, 1]
    @test Float32.(stand.tracks[3].times) == Float32[0.1, 0.2, 0.3]
    @test stand.tracks[3].values == [0, 1, 0]
    for (c, expected) in zip(r.animations, _MD2_SAMPLES)
        mesh.morph_target_influences .= 0
        mixer = AnimationMixer(c)
        for (dt, w) in zip((0.0, 0.05, 0.1, 0.13), expected)
            mixer_update!(mixer, dt)
            @test isapprox(mesh.morph_target_influences, w; atol=1e-6)
        end
    end
end

@testset "MD2 geometry, morph targets and clips match three.js MD2Loader" begin
    _md2_check(Diff3D.parse_md2(_md2_fixture()))
    mktempdir() do dir
        path = joinpath(dir, "m.md2")
        write(path, _md2_fixture())
        r = Diff3D.load_md2(path; material=MeshLambertMaterial())
        @test r.mesh.material isa MeshLambertMaterial
        _md2_check(Diff3D.MD2Loader(path))
    end
    # Morphing reaches each frame: influence 1 on target k poses frame k.
    r = Diff3D.parse_md2(_md2_fixture())
    w = zeros(8); w[6] = 1.0
    @test isapprox(_mf_flat(apply_morph_targets(r.geometry, w)), _MD2_MORPH_POSITION[6]; rtol=1e-7)
end

@testset "MD2 malformed input raises ArgumentError" begin
    parse = Diff3D.parse_md2
    good = _md2_fixture()
    nv, off_st, off_tris, off_frames = 4, 68, 88, 124
    @test reinterpret(Int32, good[53:56])[1] == off_tris
    patch(bytes, i, v) = (b = copy(bytes); b[i] = v; b)
    bad = [
        UInt8[], good[1:67], good[1:end - 1],                    # truncated
        [good; 0x00],                                            # offset_end != size
        _md2_fixture(; header=Dict(1 => 0x12345678)),            # ident
        _md2_fixture(; header=Dict(2 => 7)),                     # version
        _md2_fixture(; header=Dict(5 => 41)),                    # frame size
        _md2_fixture(; header=Dict(7 => -1)),                    # negative vertex count
        _md2_fixture(; header=Dict(9 => typemax(Int32))),        # triangles beyond the file
        _md2_fixture(; header=Dict(8 => 1_000_000)),             # uvs beyond the file
        _md2_fixture(; header=Dict(11 => 0)),                    # no frames
        _md2_fixture(; header=Dict(11 => 1000)),                 # frames beyond the file
        _md2_fixture(; header=Dict(14 => -100)),                 # negative offset
        _md2_fixture(; header=Dict(15 => 2^30)),                 # frames offset beyond file
        _md2_fixture(; header=Dict(3 => 0)),                     # zero skin width
        _md2_fixture(; header=Dict(4 => -32)),                   # negative skin height
        patch(good, off_tris + 1, 0x04),                         # vertex index 4 of 4
        patch(good, off_tris + 7, 0x05),                         # uv index 5 of 5
        patch(good, off_frames + 44, 0xa2),                      # normal index 162
        [good[1:off_frames]; _lef32(NaN); good[off_frames + 5:end]],   # scale NaN
        [good[1:off_frames + 12]; _lef32(Inf); good[off_frames + 17:end]],
    ]
    for bytes in bad
        @test_throws ArgumentError parse(bytes)
    end
    # Frames x triangles may not outgrow the file: 20 000 one-vertex frames
    # over 10 000 triangles are 1 MB of file and 29 GB of morph targets.
    many = _md2_bytes(; st=[(0, 0)], tris=fill((0, 0, 0, 0, 0, 0), 10_000),
                      frames=[("f$k", (1, 1, 1), (0, 0, 0), [(1, 2, 3, 0)]) for k in 1:20_000])
    @test_throws ArgumentError parse(many)
    @test all(k -> _mf_returns_or_argerror(() -> parse(good[1:k])), _mf_cuts(length(good)))
    @test _mf_fuzz(parse, good)
end

# `nf` frames of `nv` vertices on a strip of nv - 2 triangles.
function _md2_large(nf, nv)
    tris = [(i, i + 1, i + 2, 0, 0, 0) for i in 0:(nv - 3)]
    frames = [("run$k", (0.5, 0.5, 0.5), (0, 0, 0),
               [(i % 256, (i ÷ 256) % 256, k % 256, i % 162) for i in 0:(nv - 1)]) for k in 1:nf]
    return _md2_bytes(; st=[(0, 0)], tris=tris, frames=frames)
end

_md2_allocations(bytes) = @allocations Diff3D.parse_md2(bytes)

@testset "MD2 parsing allocates per frame, not per vertex" begin
    small, large = _md2_large(4, 2000), _md2_large(4, 4000)
    _md2_allocations(small); _md2_allocations(large)
    @test _md2_allocations(large) - _md2_allocations(small) <= 2
    @test Diff3D.parse_md2(large).geometry.n_faces == 3998
end

# ---------------------------------------------------------------- MDD ----

function _mdd_fixture(; frames=4, points=3, times=[0.0, 0.04, 0.1, 0.25, 0.5, 0.75][1:frames])
    out = UInt8[_be32(frames); _be32(points); _bef32(times...)]
    for f in 1:frames, p in 1:points
        append!(out, _bef32(p + 0.5f, -p * f / 3, 0.125 * (f + p)))
    end
    return out
end

# three.js MDDLoader.parse(_mdd_fixture()): morph_0..morph_3 and the clip.
const _MDD_TARGETS = [
    [1.5, -0.3333333432674408, 0.25, 2.5, -0.6666666865348816, 0.375, 3.5, -1, 0.5],
    [2, -0.6666666865348816, 0.375, 3, -1.3333333730697632, 0.5, 4, -2, 0.625],
    [2.5, -1, 0.5, 3.5, -2, 0.625, 4.5, -3, 0.75],
    [3, -1.3333333730697632, 0.625, 4, -2.6666667461395264, 0.75, 5, -4, 0.875]]
const _MDD_TIMES = [0, 0.03999999910593033, 0.10000000149011612, 0.25]

@testset "MDD morph targets and clip match three.js MDDLoader" begin
    r = Diff3D.parse_mdd(_mdd_fixture())
    @test r.morph_targets == _MDD_TARGETS          # Float32 data read exactly
    @test r.times == _MDD_TIMES
    mesh = Mesh(BufferGeometry(zeros(9), Float64[], Float64[], [1, 2, 3], 3, 1),
                MeshBasicMaterial())
    s = Diff3D.parse_mdd(_mdd_fixture(), mesh)
    @test s.morph_targets == _MDD_TARGETS
    clip = s.clip
    # three.js clip "default", duration times[end], one '.morphTargetInfluences'
    # track with identity-matrix values
    @test clip.name == "default" && clip.duration == 0.25
    track = only(clip.tracks)
    @test track isa MorphWeightsKeyframeTrack && track.target === mesh
    @test track.times == _MDD_TIMES
    @test track.values == [[1, 0, 0, 0], [0, 1, 0, 0], [0, 0, 1, 0], [0, 0, 0, 1]]
    @test mesh.morph_target_names == ["morph_0", "morph_1", "morph_2", "morph_3"]
    @test mesh.morph_target_influences == zeros(4)
    mixer = AnimationMixer(clip)
    mixer_update!(mixer, 0.07)
    @test mesh.morph_target_influences ≈ [0, 0.5, 0.5, 0] atol = 1e-6
    @test isapprox(_mf_flat(apply_morph_targets(mesh)), (_MDD_TARGETS[2] .+ _MDD_TARGETS[3]) ./ 2; atol=1e-6)
    mktempdir() do dir
        path = joinpath(dir, "a.mdd")
        write(path, _mdd_fixture())
        @test Diff3D.load_mdd(path).times == _MDD_TIMES
        @test Diff3D.MDDLoader(path).morph_targets == _MDD_TARGETS
        m2 = Mesh(BufferGeometry(ones(9), Float64[], Float64[], [1, 2, 3], 3, 1), MeshBasicMaterial())
        @test Diff3D.MDDLoader(path, m2).clip.duration == 0.25
        @test isapprox(_mf_flat(apply_morph_targets(m2.geometry, [0, 0, 0, 1.0])), _MDD_TARGETS[4]; atol=1e-12)
    end
end

@testset "MDD malformed input raises ArgumentError" begin
    good = _mdd_fixture()
    mesh() = Mesh(BufferGeometry(zeros(9), Float64[], Float64[], [1, 2, 3], 3, 1),
                  MeshBasicMaterial())
    bad = [UInt8[], good[1:7], good[1:end - 1],
           [_be32(0); _be32(0)],                                 # no frames
           [_be32(0xffffffff); _be32(0xffffffff)],               # counts beyond data
           [_be32(100_000); _be32(0); zeros(UInt8, 400_000)],    # 10^10 weights
           _mdd_fixture(; times=[0.0, 0.1, 0.1, 0.2]),           # not increasing
           _mdd_fixture(; times=[0.0, 0.1, NaN, 0.2]),
           [good[1:end - 4]; _bef32(Inf)]]
    for bytes in bad
        @test_throws ArgumentError Diff3D.parse_mdd(bytes)
        @test_throws ArgumentError Diff3D.parse_mdd(bytes, mesh())
    end
    # vertex count mismatch, existing morph targets
    @test_throws ArgumentError Diff3D.parse_mdd(good,
        Mesh(BufferGeometry(zeros(6), Float64[], Float64[], Int[], 2, 0), MeshBasicMaterial()))
    m = mesh()
    Diff3D.parse_mdd(good, m)
    @test_throws ArgumentError Diff3D.parse_mdd(good, m)
    @test all(k -> _mf_returns_or_argerror(() -> Diff3D.parse_mdd(good[1:k], mesh())), _mf_cuts(length(good)))
    @test _mf_fuzz(b -> Diff3D.parse_mdd(b, mesh()), good)
end

# ---------------------------------------------------------------- PDB ----

# Fixed-column records: a CRLF line, a two-letter element, a lowercase one,
# an atom without element columns (symbol from columns 13-14), a serial used
# twice, duplicate and reversed CONECT pairs, a self bond and a zero field.
const _PDB_FIXTURE = join([
    "HEADER    TEST FIXTURE",
    "ATOM      1  N   ALA A   1      11.100   6.130  -6.500  1.00  0.00           N",
    "ATOM      2  CA  ALA A   1      11.640   6.360  -5.180  1.00  0.00           C",
    "ATOM      3  C   ALA A   1     -12.700   5.410  -4.670  1.00  0.00           C",
    "ATOM      4  O   ALA A   1       0.000  -0.500 100.250  1.00  0.00           O\r",
    "HETATM    5 FE   HEM A   1       3.250  -7.750   2.500  1.00  0.00          FE",
    "HETATM    6 CL   CL  A   1       1.500   2.500   3.500  1.00  0.00          Cl",
    "ATOM      7  CB  ALA A   1      -1.000  -2.000  -3.000  1.00  0.00",
    "ATOM      8 H1   ALA A   1       4.000   5.000   6.000  1.00  0.00           H  ",
    "ATOM      2 ZN   ZN  A   1       7.500   8.500   9.500  1.00  0.00          ZN",
    "HETATM    9  S   SUL A   1       9.875  -9.875   0.125  1.00  0.00           S",
    "TER",
    "CONECT    1    2    3",
    "CONECT    2    1    5    6    0",
    "CONECT    3    1",
    "CONECT    9    9",
    "CONECT    5    2    7    8    1",
    "CONECT    4",
    "END", ""], "\n")

# three.js PDBLoader.parse(_PDB_FIXTURE): atom positions and colours, and the
# json atoms' CPK bytes and labels. The last atom is (9.87, -9.87, 0.12) in
# three.js, which reads 7 of the 8 coordinate columns; Diff3D reads all 8.
const _PDB_POSITIONS = Float32[11.1, 6.13, -6.5, 11.64, 6.36, -5.18, -12.7, 5.41, -4.67,
    0, -0.5, 100.25, 3.25, -7.75, 2.5, 1.5, 2.5, 3.5, -1, -2, -3, 4, 5, 6, 7.5, 8.5, 9.5,
    9.875, -9.875, 0.125]
const _PDB_COLORS = Float32[0.02955683507025242, 0.0802198201417923, 0.9386857151985168,
    0.2788942754268646, 0.2788942754268646, 0.2788942754268646, 0.2788942754268646,
    0.2788942754268646, 0.2788942754268646, 1, 0.004024717025458813, 0.004024717025458813,
    0.7454041838645935, 0.13286831974983215, 0.03310476616024971, 0.013702083379030228,
    0.8713670969009399, 0.013702083379030228, 0.2788942754268646, 0.2788942754268646,
    0.2788942754268646, 1, 1, 1, 0.20507873594760895, 0.2158605009317398,
    0.43415364623069763, 1, 1, 0.02955683507025242]
const _PDB_JSON = [((48, 80, 248), "N"), ((144, 144, 144), "C"), ((144, 144, 144), "C"),
    ((255, 13, 13), "O"), ((224, 102, 51), "Fe"), ((31, 240, 31), "Cl"),
    ((144, 144, 144), "C"), ((255, 255, 255), "H"), ((125, 128, 176), "Zn"),
    ((255, 255, 48), "S")]
# three.js bond end points, as atom numbers: serial 2 is the last record with
# it (Zn, atom 9); pairs listed again in either order add nothing.
const _PDB_BONDS = [(1, 9), (1, 3), (9, 5), (9, 6), (10, 10), (5, 7), (5, 8), (5, 1)]

function _pdb_check(r)
    atoms, bonds = r.geometry_atoms, r.geometry_bonds
    @test atoms.n_vertices == 10 && atoms.n_faces == 0 && isempty(atoms.indices)
    @test Float32.(atoms.positions) == _PDB_POSITIONS
    @test Float32.(get_attribute(atoms, :color).data) == _PDB_COLORS
    @test [(a.color, a.label) for a in r.json.atoms] == _PDB_JSON
    @test [a.position for a in r.json.atoms] ==
          [Vec3(atoms.positions[3i - 2], atoms.positions[3i - 1], atoms.positions[3i]) for i in 1:10]
    @test r.json.atoms[10].position == Vec3(9.875, -9.875, 0.125)
    @test bonds.n_vertices == 16 && bonds.n_faces == 0
    expected = reduce(vcat, [[atoms.positions[3a - 2:3a]; atoms.positions[3b - 2:3b]]
                             for (a, b) in _PDB_BONDS])
    @test bonds.positions == expected
end

@testset "PDB atoms, colours and bonds match three.js PDBLoader" begin
    _pdb_check(Diff3D.parse_pdb(_PDB_FIXTURE))
    _pdb_check(Diff3D.parse_pdb(SubString(" " * _PDB_FIXTURE, 2)))
    mktempdir() do dir
        path = joinpath(dir, "m.pdb")
        write(path, _PDB_FIXTURE)
        _pdb_check(Diff3D.load_pdb(path))
        _pdb_check(Diff3D.PDBLoader(path))
    end
    # JavaScript parseInt / parseFloat field semantics; three.js gives atoms
    # (1.5, -20, 0.25) C, (1, 2, 3) Fe, (4, 5, 6) N and bonds 1-3 and 7-1.
    quirks = join([
        "ATOM    0x1  C   ALA A   1     1.5abc  -2e1     +.25e+1               ",
        "HETATM   +3 FE   HEM A   1       1.000   2.000   3.000  1.00  0.00          fE",
        "ATOMS     7  N   ALA A   1       4.000   5.000   6.000  1.00  0.00           n",
        "CONECT  0x1   +3   00  abc",
        "CONECT   07    1",
        "CONECT  xyz    0",
        "conect    1    3",
        "  ATOM    9  C   ALA A   1       9.000   9.000   9.000  1.00  0.00           C"], "\r\n")
    q = Diff3D.parse_pdb(quirks)
    @test q.geometry_atoms.positions == [1.5, -20, 0.25, 1, 2, 3, 4, 5, 6]
    @test [a.label for a in q.json.atoms] == ["C", "Fe", "N"]
    @test q.geometry_bonds.positions == [1.5, -20, 0.25, 1, 2, 3, 4, 5, 6, 1.5, -20, 0.25]
    # No records: empty geometries.
    e = Diff3D.parse_pdb("")
    @test e.geometry_atoms.n_vertices == 0 && isempty(e.json.atoms)
    @test e.geometry_bonds.n_vertices == 0 && isempty(get_attribute(e.geometry_atoms, :color).data)
end

@testset "PDB malformed input raises ArgumentError" begin
    # x in columns 31-38, element in 77-78
    atom(x, el) = "ATOM      1  C   ALA A   1    " * x * "   2.000   3.000  1.00  0.00          " * el
    @test Diff3D.parse_pdb(atom("   1.000", " C")).geometry_atoms.positions == [1, 2, 3]
    bad = [
        atom("   1.000", "XX"),                         # unknown element
        atom("   1.000", "UU"),                         # three.js has only "uut" ... "uuo"
        atom("   1.000", "\xc3\xa9"),                   # not ASCII
        atom("        ", " C"),                         # blank coordinate
        atom("     abc", " C"),
        atom("Infinity", " C"),                         # parseFloat gives Infinity
        atom("   1e999", " C"),                         # overflows
        "ATOM",                                         # short line: no coordinates
        "ATOM      1      ALA A   1       1.000   2.000   3.000",   # no element anywhere
        atom("   1.000", " C") * "\nCONECT    1    2",               # no atom 2
        "CONECT    5    6",
        atom("   1.000", " C") * "\nCONECT         1",               # no serial
    ]
    for text in bad
        @test_throws ArgumentError Diff3D.parse_pdb(text)
    end
    # Columns 13-14 give the element when 77-78 are blank.
    @test Diff3D.parse_pdb("ATOM      1  C   ALA A   1       1.000   2.000   3.000").json.atoms[1].label == "C"
    good = Vector{UInt8}(codeunits(_PDB_FIXTURE))
    @test all(k -> _mf_returns_or_argerror(() -> Diff3D.parse_pdb(String(good[1:k]))), _mf_cuts(length(good)))
    @test _mf_fuzz(b -> Diff3D.parse_pdb(String(b)), good)
end

# `n` atoms with element symbols cycling through C, N, O, Fe and a CONECT
# record per atom that bonds it to the next three.
function _pdb_large(n=99_999)
    io = IOBuffer()
    els = (" C", " N", " O", "FE")
    for i in 1:n
        x, y, z = (i % 1000) / 8, (i % 777) / 4 - 90, -(i % 555) / 2
        print(io, "ATOM  ", lpad(i, 5), "  C   ALA A", lpad(i % 10000, 4), "    ",
              lpad(string(x), 8), lpad(string(y), 8), lpad(string(z), 8),
              "  1.00  0.00          ", els[i % 4 + 1], "\n")
    end
    for i in 1:(n - 3)
        print(io, "CONECT", lpad(i, 5), lpad(i + 1, 5), lpad(i + 2, 5), lpad(i + 3, 5), "\n")
    end
    return String(take!(io))
end

_pdb_allocations(text) = @allocations Diff3D.parse_pdb(text)

@testset "PDB parsing allocates per growth step, not per atom" begin
    small, large = _pdb_large(20_000), _pdb_large(40_000)
    _pdb_allocations(small); _pdb_allocations(large)
    # The output vectors, the serial table and the bond set grow
    # geometrically: 20 000 more atoms add a few allocations, not thousands.
    @test _pdb_allocations(large) - _pdb_allocations(small) <= 24
    r = Diff3D.parse_pdb(large)
    @test r.geometry_atoms.n_vertices == 40_000 && r.geometry_bonds.n_vertices == 2 * 3 * 39_997
end

# ---------------------------------------------------------------- VOX ----

_vox_chunk(id, content=UInt8[]; children=UInt8[]) =
    UInt8[codeunits(id)...; _le32(length(content)); _le32(length(children)); content; children]
_vox_str(s) = UInt8[_le32(ncodeunits(s)); codeunits(s)...]
_vox_dict(pairs...) = reduce(vcat, [[_vox_str(k); _vox_str(v)] for (k, v) in pairs];
                             init=_le32(length(pairs)))
_vox_model(size, voxels) =
    [_vox_chunk("SIZE", reduce(vcat, _le32.(size)));
     _vox_chunk("XYZI", UInt8[_le32(length(voxels)); UInt8[b for v in voxels for b in v]])]
_vox_trn(id, child; name=nothing, frame=()) =
    _vox_chunk("nTRN", [_le32(id); name === nothing ? _vox_dict() : _vox_dict("_name" => name);
                        _le32(child); _le32(0xffffffff); _le32(0); _le32(1); _vox_dict(frame...)])
_vox_grp(id, children) =
    _vox_chunk("nGRP", [_le32(id); _vox_dict(); _le32(length(children)); reduce(vcat, _le32.(children); init=UInt8[])])
_vox_shp(id, models) =
    _vox_chunk("nSHP", [_le32(id); _vox_dict(); _le32(length(models));
                        reduce(vcat, [[_le32(m); _vox_dict()] for m in models]; init=UInt8[])])
_vox_file(chunks::Vector{Vector{UInt8}}; version=150) =
    UInt8[codeunits("VOX ")...; _le32(version); _vox_chunk("MAIN"; children=reduce(vcat, chunks))]
_vox_file(chunks::Vector{UInt8}...; version=150) = _vox_file(collect(chunks); version=version)

# Palette: index k is (8k, 255 - k, 3k mod 256) with full alpha, except index 5,
# which is black.
_vox_palette() = _vox_chunk("RGBA", reduce(vcat, [k == 5 ? _le32(0xff000000) :
    _le32(0xff000000 | UInt32(mod(3k, 256)) << 16 | UInt32(mod(255 - k, 256)) << 8 | UInt32(mod(8k, 256)))
    for k in 1:256]))

# Three models, a 300-voxel-wide one among them, and a scene graph that uses
# every kind of node: transforms with rotation and translation, without, and
# named pass-throughs; a group; shapes of one, two and no models.
function _vox_fixture()
    m0 = _vox_model((3, 2, 2), [(0, 0, 0, 1), (1, 0, 0, 1), (2, 0, 0, 2), (0, 1, 0, 1),
                                (0, 0, 1, 3), (1, 1, 1, 1), (2, 1, 1, 9), (2, 1, 1, 0),
                                (2, 0, 1, 2)])
    m1 = _vox_model((2, 1, 1), [(0, 0, 0, 5), (1, 0, 0, 5)])
    m2 = _vox_model((300, 1, 2), [(255, 0, 1, 7), (0, 0, 0, 7), (1, 0, 0, 7), (254, 0, 1, 7)])
    return _vox_file(m0, m1, m2,
        _vox_trn(0, 1; name="root"),
        _vox_grp(1, [2, 4, 6, 8]),
        _vox_trn(2, 3; name="a", frame=("_r" => "84", "_t" => "1 -2 3")),
        _vox_shp(3, [0]),
        _vox_trn(4, 5; frame=("_t" => "10 20 30",)),
        _vox_shp(5, [1, 2]),
        _vox_trn(6, 7; name="plain"),
        _vox_grp(7, [10]),
        _vox_trn(10, 11; frame=("_r" => "1",)),                     # a reflection
        _vox_shp(11, [0]),
        _vox_trn(8, 9; name="deep"),
        _vox_trn(9, 12),
        _vox_shp(12, Int[]),
        _vox_trn(13, 14; frame=("_r" => "40", "_t" => "-1 0 7")),   # unreachable
        _vox_shp(14, [1]),
        _vox_palette())
end

# three.js buildMesh and buildData3DTexture of each chunk of _vox_fixture()
# (A) and of the second fixture below (B): positions times 2, one normal and
# (Float32) colour per quad (each quad is 4 vertices, triangles 0 1 2, 0 2 3),
# and the 1-based cells the texture sets to 255.
const _VOX_ORACLE_A = [
    (pos2=[-3, -2, 2, -3, 0, 2, -3, 0, -2, -3, -2, -2, -3, 0, 2, -3, 2, 2, -3, 2, 0, -3,
         0, 0, -1, -2, 0, -1, -2, -2, -1, 0, -2, -1, 0, 0, -1, 0, 2, -1, 0, 0, -1, 2, 0, -1,
         2, 2, -1, 0, 0, -1, 2, 0, -1, 2, -2, -1, 0, -2, 1, 0, 2, 1, 2, 2, 1, 2, 0, 1, 0, 0,
         1, 0, 0, 1, 0, -2, 1, 2, -2, 1, 2, 0, 3, -2, 2, 3, -2, 0, 3, 2, 0, 3, 2, 2, -3, -2,
         2, 1, -2, 2, 1, 0, 2, -3, 0, 2, -3, 0, 2, -1, 0, 2, -1, 2, 2, -3, 2, 2, 1, -2, 2,
         3, -2, 2, 3, 2, 2, 1, 2, 2, -3, 0, 0, -3, 2, 0, -1, 2, 0, -1, 0, 0, -1, -2, 0, -1,
         0, 0, 1, 0, 0, 1, -2, 0, -1, 0, 0, 1, 0, 0, 1, 2, 0, -1, 2, 0, 1, -2, 0, 1, 2, 0,
         3, 2, 0, 3, -2, 0, -3, -2, -2, -3, 0, -2, -1, 0, -2, -1, -2, -2, -1, 0, -2, -1, 2,
         -2, 1, 2, -2, 1, 0, -2, -3, -2, 2, -3, -2, 0, 1, -2, 0, 1, -2, 2, 1, -2, 2, 1, -2,
         0, 3, -2, 0, 3, -2, 2, -3, -2, 0, -3, -2, -2, -1, -2, -2, -1, -2, 0, -1, 0, 2, 1,
         0, 2, 1, 0, 0, -1, 0, 0, -3, 0, 0, -1, 0, 0, -1, 0, -2, -3, 0, -2, -1, 0, 0, -1, 0,
         -2, 1, 0, -2, 1, 0, 0, -3, 2, 2, -1, 2, 2, -1, 2, 0, -3, 2, 0, 1, 2, 2, 3, 2, 2, 3,
         2, 0, 1, 2, 0, -1, 2, 0, 1, 2, 0, 1, 2, -2, -1, 2, -2],
     normals=[-1, 0, 0, -1, 0, 0, 1, 0, 0, 1, 0, 0, -1, 0, 0, -1, 0, 0, 1, 0, 0, 1, 0, 0,
         0, 0, 1, 0, 0, 1, 0, 0, 1, 0, 0, -1, 0, 0, -1, 0, 0, 1, 0, 0, -1, 0, 0, -1, 0, 0,
         -1, 0, -1, 0, 0, -1, 0, 0, -1, 0, 0, 1, 0, 0, 1, 0, 0, -1, 0, 0, 1, 0, 0, 1, 0, 0,
         1, 0],
     colors=Float32[0.002428216, 0.9911021, 0.000910581, 0.009134059, 0.9734453,
         0.0027317428, 0.002428216, 0.9911021, 0.000910581, 0.009134059, 0.9734453,
         0.0027317428, 0.002428216, 0.9911021, 0.000910581, 0.0051815165, 0.9822506,
         0.001821162, 0.002428216, 0.9911021, 0.000910581, 0.0051815165, 0.9822506,
         0.001821162, 0.002428216, 0.9911021, 0.000910581, 0.009134059, 0.9734453,
         0.0027317428, 0.0051815165, 0.9822506, 0.001821162, 0.009134059, 0.9734453,
         0.0027317428, 0.002428216, 0.9911021, 0.000910581, 0.002428216, 0.9911021,
         0.000910581, 0.0051815165, 0.9822506, 0.001821162, 0.002428216, 0.9911021,
         0.000910581, 0.002428216, 0.9911021, 0.000910581, 0.002428216, 0.9911021,
         0.000910581, 0.0051815165, 0.9822506, 0.001821162, 0.002428216, 0.9911021,
         0.000910581, 0.002428216, 0.9911021, 0.000910581, 0.002428216, 0.9911021,
         0.000910581, 0.002428216, 0.9911021, 0.000910581, 0.009134059, 0.9734453,
         0.0027317428, 0.0051815165, 0.9822506, 0.001821162, 0.002428216, 0.9911021,
         0.000910581],
     texture=[1, 2, 3, 4, 7, 9, 11, 12]),
    (pos2=[-2, -1, 1, -2, 1, 1, -2, 1, -1, -2, -1, -1, 2, -1, 1, 2, -1, -1, 2, 1, -1, 2,
         1, 1, -2, -1, 1, 2, -1, 1, 2, 1, 1, -2, 1, 1, -2, -1, -1, -2, 1, -1, 2, 1, -1, 2,
         -1, -1, -2, -1, 1, -2, -1, -1, 2, -1, -1, 2, -1, 1, -2, 1, 1, 2, 1, 1, 2, 1, -1,
         -2, 1, -1],
     normals=[-1, 0, 0, 1, 0, 0, 0, 0, 1, 0, 0, -1, 0, -1, 0, 0, 1, 0],
     colors=nothing,
     texture=[1, 2]),
    (pos2=[-300, -2, 1, -300, 0, 1, -300, 0, -1, -300, -2, -1, -296, -2, 1, -296, -2, -1,
         -296, 0, -1, -296, 0, 1, 208, 0, 1, 208, 2, 1, 208, 2, -1, 208, 0, -1, 212, 0, 1,
         212, 0, -1, 212, 2, -1, 212, 2, 1, -300, -2, 1, -296, -2, 1, -296, 0, 1, -300, 0,
         1, 208, 0, 1, 212, 0, 1, 212, 2, 1, 208, 2, 1, -300, -2, -1, -300, 0, -1, -296, 0,
         -1, -296, -2, -1, 208, 0, -1, 208, 2, -1, 212, 2, -1, 212, 0, -1, -300, -2, 1,
         -300, -2, -1, -296, -2, -1, -296, -2, 1, -300, 0, 1, -296, 0, 1, -296, 0, -1, -300,
         0, -1, 208, 0, 1, 208, 0, -1, 212, 0, -1, 212, 0, 1, 208, 2, 1, 212, 2, 1, 212, 2,
         -1, 208, 2, -1],
     normals=[-1, 0, 0, 1, 0, 0, -1, 0, 0, 1, 0, 0, 0, 0, 1, 0, 0, 1, 0, 0, -1, 0, 0, -1,
         0, -1, 0, 0, 1, 0, 0, -1, 0, 0, 1, 0],
     colors=Float32[0.039546236, 0.9386857, 0.007499032, 0.039546236, 0.9386857,
         0.007499032, 0.039546236, 0.9386857, 0.007499032, 0.039546236, 0.9386857,
         0.007499032, 0.039546236, 0.9386857, 0.007499032, 0.039546236, 0.9386857,
         0.007499032, 0.039546236, 0.9386857, 0.007499032, 0.039546236, 0.9386857,
         0.007499032, 0.039546236, 0.9386857, 0.007499032, 0.039546236, 0.9386857,
         0.007499032, 0.039546236, 0.9386857, 0.007499032, 0.039546236, 0.9386857,
         0.007499032],
     texture=[1, 2, 555, 556])]
const _VOX_ORACLE_B = [
    (pos2=[-2, -2, 2, -2, 0, 2, -2, 0, 0, -2, -2, 0, 0, 0, 0, 0, 2, 0, 0, 2, -2, 0, 0, -2,
         2, -2, 2, 2, -2, 0, 2, 0, 0, 2, 0, 2, 2, 0, 0, 2, 0, -2, 2, 2, -2, 2, 2, 0, -2, -2,
         2, 2, -2, 2, 2, 0, 2, -2, 0, 2, -2, -2, 0, -2, 0, 0, 2, 0, 0, 2, -2, 0, 0, 0, 0, 2,
         0, 0, 2, 2, 0, 0, 2, 0, 0, 0, -2, 0, 2, -2, 2, 2, -2, 2, 0, -2, -2, -2, 2, -2, -2,
         0, 2, -2, 0, 2, -2, 2, -2, 0, 2, 2, 0, 2, 2, 0, 0, -2, 0, 0, 0, 0, 0, 0, 0, -2, 2,
         0, -2, 2, 0, 0, 0, 2, 0, 2, 2, 0, 2, 2, -2, 0, 2, -2],
     normals=[-1, 0, 0, -1, 0, 0, 1, 0, 0, 1, 0, 0, 0, 0, 1, 0, 0, -1, 0, 0, 1, 0, 0, -1,
         0, -1, 0, 0, 1, 0, 0, -1, 0, 0, 1, 0],
     colors=Float32[1.0, 1.0, 1.0, 0.0, 0.13286832, 0.60382736, 1.0, 1.0, 1.0, 0.0,
         0.13286832, 0.60382736, 1.0, 1.0, 1.0, 1.0, 1.0, 1.0, 0.0, 0.13286832, 0.60382736,
         0.0, 0.13286832, 0.60382736, 1.0, 1.0, 1.0, 1.0, 1.0, 1.0, 0.0, 0.13286832,
         0.60382736, 0.0, 0.13286832, 0.60382736],
     texture=[1, 2, 8])]
_vox_fixture_b() = _vox_file(_vox_model((2, 2, 2), [(0, 0, 0, 1), (1, 1, 1, 200), (1, 0, 0, 1)]);
                             version=200)

function _vox_check_geometry(geo, oracle)
    nq = length(oracle.normals) ÷ 3
    @test geo.n_vertices == 4nq && geo.n_faces == 2nq
    @test geo.positions == oracle.pos2 ./ 2
    @test geo.indices == reduce(vcat, [[4q + 1, 4q + 2, 4q + 3, 4q + 1, 4q + 3, 4q + 4]
                                       for q in 0:(nq - 1)]; init=Int[])
    @test geo.normals == reduce(vcat, [repeat(oracle.normals[3q + 1:3q + 3], 4) for q in 0:(nq - 1)];
                                init=Float64[])
    if oracle.colors === nothing
        @test !has_attribute(geo, :color)
    else
        @test Float32.(get_attribute(geo, :color).data) ==
              reduce(vcat, [repeat(oracle.colors[3q + 1:3q + 3], 4) for q in 0:(nq - 1)])
    end
end

# three.js VOXLoader.parse(_vox_fixture()).scene: (type, name, position,
# quaternion, scale, model of a mesh, children).
const _VOX_SCENE = (Group, "root", (0, 0, 0), (0, 0, 0, 1), (1, 1, 1), nothing, [
    (Mesh, "a", (1, 3, 2), (0, 0, 1, 0), (1, 1, 1), 0, []),
    (Group, "", (10, 30, -20), (0, 0, 0, 1), (1, 1, 1), nothing, [
        (Group, "", (0, 0, 0), (0, 0, 0, 1), (1, 1, 1), nothing, [
            (Mesh, "", (0, 0, 0), (0, 0, 0, 1), (1, 1, 1), 1, []),
            (Mesh, "", (0, 0, 0), (0, 0, 0, 1), (1, 1, 1), 2, [])])]),
    (Group, "plain", (0, 0, 0), (0, 0, 0, 1), (1, 1, 1), nothing, [
        (Mesh, "", (0, 0, 0), (0, -sqrt(0.5), 0, sqrt(0.5)), (-1, 1, 1), 0, [])]),
    (Group, "deep", (0, 0, 0), (0, 0, 0, 1), (1, 1, 1), nothing, [])])

function _vox_check_object(o, spec, geometries)
    type, name, position, quaternion, scale, model, children = spec
    @test o isa type && o.name == name
    @test (o.position.x, o.position.y, o.position.z) == position
    e = o.rotation
    q = Diff3D.quat_from_euler(e.x, e.y, e.z; order=e.order)
    # (q and -q are the same rotation; the Euler angles may give either)
    @test isapprox([q.x, q.y, q.z, q.w], collect(quaternion); atol=1e-12) ||
          isapprox([q.x, q.y, q.z, q.w], -collect(quaternion); atol=1e-12)
    @test (o.scale.x, o.scale.y, o.scale.z) == scale
    if model !== nothing
        @test o.geometry === geometries[model + 1]
        @test o.material isa MeshStandardMaterial
        @test o.material.vertex_colors == has_attribute(o.geometry, :color)
    end
    @test length(o.children) == length(children)
    foreach((c, s) -> _vox_check_object(c, s, geometries), o.children, children)
end

@testset "VOX chunks, meshes, volumes and scene match three.js VOXLoader" begin
    r = Diff3D.parse_vox(_vox_fixture())
    @test length(r.chunks) == 3
    @test [c.size for c in r.chunks] == [(3, 2, 2), (2, 1, 1), (300, 1, 2)]
    @test r.chunks[2].data == UInt8[0, 0, 0, 5, 1, 0, 0, 5]
    # three.js palette[i] for the RGBA chunk is its entry i - 1 (index 0 unused).
    pal = r.chunks[1].palette
    @test all(c -> c.palette === pal, r.chunks)
    @test length(pal) == 256 && pal[1] == 0 && pal[6] == 0xff000000
    @test pal[2] == 0xff03fe08 && pal[256] == 0xfffd00f8
    for (chunk, oracle) in zip(r.chunks, _VOX_ORACLE_A)
        mesh = Diff3D.VOXMesh(chunk)
        _vox_check_geometry(mesh.geometry, oracle)
        @test mesh.material isa MeshStandardMaterial
        @test mesh.material.vertex_colors == (oracle.colors !== nothing)
        t = Diff3D.vox_volume(chunk)
        @test t isa Array{UInt8,3} && size(t) == chunk.size
        @test findall(!=(0), vec(t)) == oracle.texture && all(t[oracle.texture] .== 255)
    end
    # The scene shares one geometry per model.
    geometries = BufferGeometry[]
    collect_geometry(o) = (o isa Mesh && push!(geometries, o.geometry); foreach(collect_geometry, o.children))
    collect_geometry(r.scene)
    @test length(geometries) == 4 && geometries[1] === geometries[4]
    _vox_check_geometry(geometries[1], _VOX_ORACLE_A[1])
    _vox_check_geometry(geometries[2], _VOX_ORACLE_A[2])
    _vox_check_geometry(geometries[3], _VOX_ORACLE_A[3])
    _vox_check_object(r.scene, _VOX_SCENE, geometries[[1, 2, 3]])
    # Version 200, no RGBA chunk (MagicaVoxel's default palette), no scene.
    b = Diff3D.parse_vox(_vox_fixture_b())
    @test b.scene === nothing
    @test b.chunks[1].palette[2] == 0xffffffff && b.chunks[1].palette[256] == 0xff111111
    _vox_check_geometry(Diff3D.VOXMesh(b.chunks[1]).geometry, _VOX_ORACLE_B[1])
    @test findall(!=(0), vec(Diff3D.vox_volume(b.chunks[1]))) == _VOX_ORACLE_B[1].texture
    mktempdir() do dir
        path = joinpath(dir, "m.vox")
        write(path, _vox_fixture())
        @test Diff3D.load_vox(path).chunks[3].size == (300, 1, 2)
        @test Diff3D.VOXLoader(path).scene.name == "root"
    end
end

@testset "VOX malformed input raises ArgumentError" begin
    m = _vox_model((2, 2, 2), [(0, 0, 0, 1)])
    shp = _vox_shp(1, [0])
    trn(frame...) = _vox_file(m, _vox_trn(0, 1; frame=frame), shp)
    bad = [
        UInt8[], UInt8[codeunits("VOX ")..., 0x96, 0x00, 0x00],          # header
        UInt8[codeunits("VOX!")...; _le32(150)],
        UInt8[codeunits("VOX ")...; _le32(151)],
        [_vox_file(m); UInt8[0, 1, 2]],                                  # trailing bytes
        _vox_file(m)[1:end - 1],                                          # truncated
        UInt8[codeunits("VOX ")...; _le32(150); _vox_chunk("SIZE", _le32(2))],   # short SIZE
        _vox_file(_vox_chunk("XYZI", _le32(0))),                         # XYZI first
        _vox_file(m, _vox_chunk("XYZI", _le32(0))),                      # second XYZI
        _vox_file(_vox_chunk("SIZE", reduce(vcat, _le32.((1, 1, 1))))),     # SIZE alone
        _vox_file(_vox_chunk("SIZE", reduce(vcat, _le32.((1, 1, 1)))),
                  _vox_chunk("XYZI", [_le32(0xffffffff); zeros(UInt8, 8)])),     # count
        _vox_file(_vox_model((2, 2, 2), [(0, 2, 0, 1)])),                  # outside the size
        _vox_file(_vox_model((0, 0, 0), [(0, 0, 0, 1)])),
        _vox_file(m, _vox_chunk("RGBA", zeros(UInt8, 1020))),               # short palette
        _vox_file(m, _vox_chunk("nTRN", [_le32(0); _le32(0xffffffff)])),     # dict count
        _vox_file(m, _vox_chunk("nTRN", [_le32(0); _le32(1); _le32(0x7fffffff)])),   # string
        _vox_file(m, _vox_chunk("nGRP", [_le32(0); _le32(0); _le32(1 << 30)])),      # children
        _vox_file(m, _vox_chunk("nSHP", [_le32(0); _le32(0); _le32(1 << 30)])),      # models
        trn("_r" => "3"), trn("_r" => "5"), trn("_r" => "abc"), trn("_r" => "256"),
        trn("_r" => "-1"), trn("_r" => "99999999999999999999"),
        trn("_t" => "1 2"), trn("_t" => "a b c"), trn("_t" => "1 2 inf"),
        _vox_file(m, _vox_trn(1, 2), shp),                                  # no node 0
        _vox_file(m, _vox_trn(0, 5), shp),                                  # missing child
        _vox_file(m, _vox_trn(0, 1), _vox_shp(1, [1])),                     # missing model
        _vox_file(m, _vox_grp(0, [1, 2]), _vox_shp(1, [7]), _vox_shp(2, [0])),
        _vox_file(m, _vox_grp(0, [0])),                                     # self cycle
        _vox_file(m, _vox_trn(0, 1; frame=("_t" => "0 0 0",)), _vox_grp(1, [0])),   # cycle
        _vox_file(m, _vox_grp(0, [1, 1]), shp),                             # shared node
    ]
    for bytes in bad
        @test_throws ArgumentError Diff3D.parse_vox(bytes)
    end
    # JavaScript parseInt reads "33abc" as 33; extra translation parts are ignored.
    ok = Diff3D.parse_vox(trn("_r" => " 33abc", "_t" => "1 2 3 junk")).scene
    @test ok isa Mesh && (ok.position.x, ok.position.y, ok.position.z) == (1, 3, -2)
    # _t.split(' ').map(Number) (VOXLoader.js:436): a doubled space is an
    # empty part, Number("") is 0, so "1  2 3" is (1, 0, 2) in MagicaVoxel's
    # z-up frame, as in three.js.
    gap = Diff3D.parse_vox(trn("_t" => "1  2 3")).scene
    @test (gap.position.x, gap.position.y, gap.position.z) == (1, 2, 0)
    # Deep pass-through chains are walked without recursion; deep nesting of
    # objects stops at 1024 levels.
    chain = _vox_file([[m]; [_vox_trn(k, k + 1) for k in 0:99_999]; [_vox_shp(100_000, [0])]])
    @test Diff3D.parse_vox(chain).scene isa Mesh
    nest(n) = _vox_file([[m]; [_vox_grp(k, [k + 1]) for k in 0:(n - 2)]; [_vox_shp(n - 1, [0])]])
    @test Diff3D.parse_vox(nest(1024)).scene isa Group
    @test_throws ArgumentError Diff3D.parse_vox(nest(1025))
    @test_throws ArgumentError Diff3D.parse_vox(nest(200_000))
    # Chunks built by hand are checked before meshing.
    c = Diff3D.parse_vox(_vox_fixture()).chunks[1]
    for chunk in [(size=c.size, data=c.data[1:end - 1], palette=c.palette),
                  (size=(1, 2, 2), data=c.data, palette=c.palette),
                  (size=(-1, 2, 2), data=UInt8[], palette=c.palette),
                  (size=c.size, data=c.data, palette=c.palette[1:255])]
        @test_throws ArgumentError Diff3D.VOXMesh(chunk)
        @test_throws ArgumentError Diff3D.vox_volume(chunk)
    end
    @test_throws ArgumentError Diff3D.vox_volume((size=(4096, 4096, 4096), data=UInt8[],
                                                  palette=c.palette))
    @test Diff3D.VOXMesh((size=(4096, 4096, 4096), data=UInt8[0, 0, 0, 1], palette=c.palette)).geometry.n_faces == 12
    good = _vox_fixture()
    @test all(k -> _mf_returns_or_argerror(() -> Diff3D.parse_vox(good[1:k])), _mf_cuts(length(good)))
    @test _mf_fuzz(Diff3D.parse_vox, good)
end

# A model of n voxels: a solid of cubes in a 64 x 64 x k box, each colour
# index varying with position, used once by the scene.
function _vox_large(n=200_000)
    side = 64
    voxels = [((i % side), (i ÷ side) % side, i ÷ (side * side), 1 + (i * 7) % 255) for i in 0:(n - 1)]
    return _vox_file(_vox_model((side, side, cld(n, side * side)), voxels),
                     _vox_trn(0, 1), _vox_shp(1, [0]))
end

_vox_allocations(bytes) = @allocations Diff3D.parse_vox(bytes)

@testset "VOX meshing work follows the voxels" begin
    small, large = _vox_large(20_000), _vox_large(40_000)
    _vox_allocations(small); _vox_allocations(large)
    # The output vectors grow geometrically: a few allocations per doubling.
    @test _vox_allocations(large) - _vox_allocations(small) <= 24
    # 4000 full-size 256^3 models of one voxel each, every model used five
    # times: a 2 MB file that three.js would sweep 4000 x 3 x 16.8 million
    # mask cells for; here each model is meshed once.
    models = [_vox_model((256, 256, 256), [(k % 256, 255 - k % 256, 7, 1)]) for k in 0:3999]
    shapes = [_vox_shp(k + 1, [k % 4000]) for k in 0:19_999]
    bomb = _vox_file([models; [_vox_grp(0, 1:20_000)]; shapes])
    r = Diff3D.parse_vox(bomb)
    @test length(r.scene.children) == 20_000
    @test all(m -> m.geometry.n_faces == 12, r.scene.children)
end

# ---------------------------------------------------------------- AMF ----

_amf_vertex(x, y, z) = "<vertex><coordinates><x>$x</x><y>$y</y><z>$z</z></coordinates></vertex>"
_amf_vertex(x, y, z, nx, ny, nz) =
    "<vertex><coordinates><x>$x</x><y>$y</y><z>$z</z></coordinates>" *
    "<normal><nx>$nx</nx><ny>$ny</ny><nz>$nz</nz></normal></vertex>"
_amf_tri(a, b, c) = "<triangle><v1>$a</v1><v2>$b</v2><v3>$c</v3></triangle>"

# Materials with and without alpha, objects whose ids enumerate out of
# document order ("1" before "5", then "abc" and "03" as written), an object
# colour that applies only to the meshes after it, normals that are not unit
# length, vertices split over two <vertices> blocks, a volume per material
# case (own material, missing material, none) and an empty volume, CDATA, a
# comment, references and CR LF line ends.
const _AMF_FIXTURE = replace("""<?xml version="1.0" encoding="UTF-8"?>
<!-- generated -->
<amf unit="Inch" version="1.1">
  <metadata type="name">Fixture &amp; <![CDATA[<parts>]]></metadata>
  <metadata type="author">A. Author</metadata>
  <material id="2"><metadata type="name">Red</metadata>
    <color><r>0.9</r><g> 0.125 </g><b>1e-1</b></color></material>
  <material id="glass"><color><r>0.25</r><g>0.5</g><b>0.75</b><a>0.5</a></color></material>
  <material id="op"><metadata type="name">Opaque</metadata><color><r>0</r><a>1</a></color></material>
  <object id="5">
    <mesh><vertices>$(_amf_vertex(0, 0, 0))$(_amf_vertex(1, 0, 0))$(_amf_vertex(0, 1, 0))$(_amf_vertex(0, 0, 1))</vertices>
      <volume materialid="glass">$(_amf_tri(0, 1, 2))$(_amf_tri(0, 2, 3))</volume>
      <volume materialid="op">$(_amf_tri(1, 2, 3))</volume></mesh>
  </object>
  <object id="abc"><mesh><vertices>$(_amf_vertex(-1, -2, -3))$(_amf_vertex(4, 5, 6))$(_amf_vertex(0.5, 0.25, 0.125))</vertices>
    <volume>$(_amf_tri(2, 1, 0))</volume></mesh></object>
  <object id="1">
    <metadata type="name">First &#x41;&#66;</metadata>
    <mesh><vertices>$(_amf_vertex(0, 0, 0, 0, 0, 2))$(_amf_vertex(2, 0, 0, 0, 3, 4))</vertices>
      <volume materialid="2"><metadata type="name">ignored</metadata>$(_amf_tri(0, 1, 2))</volume>
      <vertices>$(_amf_vertex(0, 2, 0, -1, 0, 0))</vertices>
      <volume>$(_amf_tri(2, 1, 0))</volume>
      <volume materialid="missing">$(_amf_tri(0, 2, 1))</volume>
      <volume/></mesh>
    <color><r>0.5</r><g>0.25</g><b>0</b><a>0.75</a></color>
    <mesh><vertices>$(_amf_vertex(0, 0, 0))$(_amf_vertex(1, 1, 1))$(_amf_vertex(1, 0, 1))</vertices>
      <volume>$(_amf_tri(0, 1, 2))</volume></mesh>
  </object>
  <object id="03"><metadata type="name"></metadata><mesh><vertices>$(_amf_vertex(1, 2, 3))</vertices>
    <volume>$(_amf_tri(0, 0, 0))</volume></mesh></object>
</amf>
""", "\n" => "\r\n")

# A raw DEFLATE stream with fixed Huffman codes: literals, and runs of one
# byte as length-258 distance-1 matches.
function _deflate_fixed(data::Vector{UInt8})
    out, acc, nbits = UInt8[], UInt64(0), 0
    function put(v, k)
        acc |= UInt64(v) << nbits
        nbits += k
        while nbits >= 8
            push!(out, UInt8(acc & 0xff)); acc >>= 8; nbits -= 8
        end
    end
    huff(code, len) = put(bitreverse(UInt32(code)) >> (32 - len), len)
    put(1, 1); put(1, 2)                      # BFINAL, BTYPE = fixed
    i = 1
    while i <= length(data)
        b = data[i]
        b < 144 ? huff(0x30 + b, 8) : huff(0x190 + (b - 144), 9)
        while i + 258 <= length(data) && all(==(b), view(data, (i + 1):(i + 258)))
            huff(0xc5, 8)                     # length 258 (code 285)
            huff(0, 5)                        # distance 1
            i += 258
        end
        i += 1
    end
    huff(0, 7)                                # end of block
    nbits > 0 && push!(out, UInt8(acc & 0xff))
    return out
end

function _crc32_ref(data)
    c = 0xffffffff
    for b in data
        c ⊻= b
        for _ in 1:8
            c = (c & 1) == 1 ? (c >> 1) ⊻ 0xedb88320 : c >> 1
        end
    end
    return c ⊻ 0xffffffff
end

# A zip archive of (name, data, method) entries, method 0 (stored) or 8.
function _zip_bytes(entries)
    out, central = UInt8[], UInt8[]
    for (name, data, method) in entries
        payload = method == 8 ? _deflate_fixed(Vector{UInt8}(data)) : Vector{UInt8}(data)
        crc = _crc32_ref(data)
        common = [_le16(20); _le16(0); _le16(method); _le16(0); _le16(0); _le32(crc);
                  _le32(length(payload)); _le32(length(data)); _le16(ncodeunits(name)); _le16(0)]
        offset = length(out)
        append!(out, [_le32(0x04034b50); common; codeunits(name)...; payload])
        entry = [_le32(0x02014b50); _le16(20); common; _le16(0); _le16(0); _le16(0); _le32(0);
                 _le32(offset); codeunits(name)...]
        append!(central, entry)
    end
    cd_offset = length(out)
    append!(out, central)
    append!(out, [_le32(0x06054b50); _le16(0); _le16(0); _le16(length(entries)); _le16(length(entries));
                  _le32(length(central)); _le32(cd_offset); _le16(0)])
    return out
end

# three.js AMFLoader.parse of _AMF_FIXTURE (plain, stored and DEFLATE zips
# give the same result): per object group, per volume mesh its position,
# normal and index arrays and material colour, opacity and transparency.
# (three.js keeps colour components as the strings of the file; these are
# their values. The "Opaque" material, alpha "1", is transparent in three.js;
# Diff3D makes it opaque, see parse_amf.)
const _AMF_ORACLE = [
    ("First AB", [
        (position=Float32[0, 0, 0, 50.79999923706055, 0, 0, 0, 50.79999923706055, 0],
         normal=Float32[0, 0, 1, 0, 0.6000000238418579, 0.800000011920929, -1, 0, 0], index=Int[0, 1, 2],
         color=(0.9, 0.125, 0.1), opacity=1, transparent=false),
        (position=Float32[0, 0, 0, 50.79999923706055, 0, 0, 0, 50.79999923706055, 0],
         normal=Float32[0, 0, 1, 0, 0.6000000238418579, 0.800000011920929, -1, 0, 0], index=Int[2, 1, 0],
         color=(0.4019777798219466, 0.4019777798219466, 1), opacity=1, transparent=false),
        (position=Float32[0, 0, 0, 50.79999923706055, 0, 0, 0, 50.79999923706055, 0],
         normal=Float32[0, 0, 1, 0, 0.6000000238418579, 0.800000011920929, -1, 0, 0], index=Int[0, 2, 1],
         color=(0.4019777798219466, 0.4019777798219466, 1), opacity=1, transparent=false),
        (position=Float32[0, 0, 0, 50.79999923706055, 0, 0, 0, 50.79999923706055, 0],
         normal=Float32[0, 0, 1, 0, 0.6000000238418579, 0.800000011920929, -1, 0, 0], index=Int[],
         color=(0.4019777798219466, 0.4019777798219466, 1), opacity=1, transparent=false),
        (position=Float32[0, 0, 0, 25.399999618530273, 25.399999618530273, 25.399999618530273, 25.399999618530273, 0, 25.399999618530273],
         normal=Float32[], index=Int[0, 1, 2],
         color=(0.5, 0.25, 0), opacity=0.75, transparent=true)]),
    ("amfobject", [
        (position=Float32[0, 0, 0, 25.399999618530273, 0, 0, 0, 25.399999618530273, 0, 0, 0, 25.399999618530273],
         normal=Float32[], index=Int[0, 1, 2, 0, 2, 3],
         color=(0.25, 0.5, 0.75), opacity=0.5, transparent=true),
        (position=Float32[0, 0, 0, 25.399999618530273, 0, 0, 0, 25.399999618530273, 0, 0, 0, 25.399999618530273],
         normal=Float32[], index=Int[1, 2, 3],
         color=(0, 1, 1), opacity=1, transparent=true)]),
    ("amfobject", [
        (position=Float32[-25.399999618530273, -50.79999923706055, -76.19999694824219, 101.5999984741211, 127, 152.39999389648438, 12.699999809265137, 6.349999904632568, 3.174999952316284],
         normal=Float32[], index=Int[2, 1, 0],
         color=(0.4019777798219466, 0.4019777798219466, 1), opacity=1, transparent=false)]),
    ("", [
        (position=Float32[25.399999618530273, 50.79999923706055, 76.19999694824219],
         normal=Float32[], index=Int[0, 0, 0],
         color=(0.4019777798219466, 0.4019777798219466, 1), opacity=1, transparent=false)])]

function _amf_check(r)
    g = r.group
    @test g isa Group && g.name == "Fixture & <parts>" && r.author == "A. Author"
    @test [c.name for c in g.children] == [name for (name, _) in _AMF_ORACLE]
    for (object, (_, meshes)) in zip(g.children, _AMF_ORACLE)
        @test object isa Group && length(object.children) == length(meshes)
        for (mesh, o) in zip(object.children, meshes)
            geo = mesh.geometry
            @test mesh isa Mesh && mesh.name == "" && mesh.flat_shading === true
            @test Float32.(geo.positions) == o.position
            @test isapprox(geo.normals, o.normal; atol=1e-7)
            @test geo.indices .- 1 == o.index && geo.n_faces == length(o.index) ÷ 3
            m = mesh.material
            @test m isa MeshPhongMaterial
            @test isapprox([m.color.r, m.color.g, m.color.b], collect(o.color); atol=1e-9)
            @test m.opacity == o.opacity
            @test m.transparent == (o.transparent && o.opacity != 1)
        end
    end
    # Each volume has its own copy of the mesh's arrays (AMFLoader.js:510).
    first_mesh = g.children[1].children
    @test first_mesh[1].geometry.positions == first_mesh[4].geometry.positions
    @test first_mesh[1].geometry.positions !== first_mesh[4].geometry.positions
    @test first_mesh[1].geometry.normals !== first_mesh[4].geometry.normals
    @test sort(collect(keys(r.materials))) == ["2", "glass", "op"]
    @test r.materials["2"].name == "Red" && r.materials["glass"].name == "AMF Material"
    @test r.materials["op"].name == "Opaque" && !r.materials["op"].material.transparent
    @test g.children[1].children[1].material === r.materials["2"].material
end

_amf_zip_fixture(method) =
    _zip_bytes([("readme.txt", Vector{UInt8}(codeunits("hello")), 0),
                ("dir/Model.AMF", Vector{UInt8}(codeunits(_AMF_FIXTURE)), method)])

@testset "AMF objects, volumes and materials match three.js AMFLoader" begin
    _amf_check(Diff3D.parse_amf(_AMF_FIXTURE))
    _amf_check(Diff3D.parse_amf(Vector{UInt8}(codeunits("﻿" * _AMF_FIXTURE))))
    _amf_check(Diff3D.parse_amf(_amf_zip_fixture(0)))
    _amf_check(Diff3D.parse_amf(_amf_zip_fixture(8)))
    mktempdir() do dir
        path = joinpath(dir, "m.amf")
        write(path, _amf_zip_fixture(8))
        _amf_check(Diff3D.load_amf(path))
        _amf_check(Diff3D.AMFLoader(path))
    end
    # Units (AMFLoader.js:157-171); an unknown unit keeps millimetres.
    unit_positions(unit) = Diff3D.parse_amf("<amf$unit><object id=\"0\"><mesh><vertices>$(_amf_vertex(1, 2, 3))" *
                                 "</vertices><volume/></mesh></object></amf>").group.children[1].children[1].geometry.positions
    @test unit_positions("") == [1, 2, 3] && unit_positions(" unit=\"furlong\"") == [1, 2, 3]
    @test unit_positions(" unit=\"meter\"") == [1000, 2000, 3000]
    @test unit_positions(" unit=\"micron\"") ≈ [0.001, 0.002, 0.003]
    @test unit_positions(" unit=\"feet\"") ≈ [304.8, 609.6, 914.4]
    # An x nested deeper in <coordinates> is still found
    # (getElementsByTagName). The shared XML reader stops at 512 levels of
    # elements; Chromium's DOMParser fails between 4000 and 5000, where
    # AMFLoader throws a TypeError.
    deep(n) = "<amf><object id=\"0\"><mesh><vertices><vertex><coordinates>" * "<q>"^n * "<x>7</x>" *
              "</q>"^n * "<y>1</y><z>2</z></coordinates></vertex></vertices><volume/></mesh></object></amf>"
    @test Diff3D.parse_amf(deep(400)).group.children[1].children[1].geometry.positions == [7, 1, 2]
    @test_throws ArgumentError Diff3D.parse_amf(deep(100_000))
    # Coordinates are read with Number (Float32Array of the texts): "" is 0
    # and "0x10" is 16, as three.js gives them.
    @test unit_positions("") == [1, 2, 3]
    number_positions(x) = Diff3D.parse_amf("<amf><object id=\"0\"><mesh><vertices>$(_amf_vertex(x, " 2 ", "\n3"))" *
                              "</vertices><volume/></mesh></object></amf>").group.children[1].children[1].geometry.positions
    @test number_positions("") == [0, 2, 3] && number_positions("0x10") == [16, 2, 3]
    # The root element name is compared case-insensitively (AMFLoader.js:139).
    @test Diff3D.parse_amf("<AMF/>").group.name == ""
    @test Diff3D.parse_amf("<amf " * join(["a$i=\"1\"" for i in 1:20], " ") * "/>").group.name == ""
end

# The central directory of a one-entry archive, to corrupt fields of.
function _zip_patch(zip, at, bytes)
    z = copy(zip)
    cd = Int(reinterpret(UInt32, z[end - 5:end - 2])[1]) + 1
    z[(cd + at):(cd + at + length(bytes) - 1)] = bytes
    return z
end

@testset "AMF malformed input raises ArgumentError" begin
    doc(body) = "<amf>$body</amf>"
    obj(vertices, volume="") = doc("<object id=\"1\"><mesh><vertices>$vertices</vertices><volume>$volume</volume></mesh></object>")
    v3 = _amf_vertex(0, 0, 0) * _amf_vertex(1, 0, 0) * _amf_vertex(0, 1, 0)
    bad_xml = ["", "   ", "<amf>", "<amf></AMF>", "<amf><a></b></amf>", "<amf/><amf/>", "<amf/>text",
               "text<amf/>", doc("&foo;"), doc("&#0;"), doc("&#x110000;"), doc("&amp"), doc("\x01"),
               "<!DOCTYPE amf [<!ENTITY a \"aaaaaaaaaa\"><!ENTITY b \"&a;&a;&a;&a;&a;&a;&a;&a;\">]><amf>&b;</amf>",
               "<amf a=\"1\" a=\"2\"/>", "<amf " * join(["a$i=\"1\"" for i in 1:20], " ") * " a3=\"x\"/>",
               "<amf a=1/>", "<amf a=\"<\"/>", "<amf a=\"1\"b=\"2\"/>",
               "<amf><!-- open</amf>", "<amf><![CDATA[ open</amf>", "<amf><? open</amf>", "<amf><!x></amf>",
               "<notamf/>", "<1amf/>", "<amf></amf  x>"]
    bad_amf = [doc("<material/>"), doc("<object/>"),
               obj("<vertex/>"),
               obj("<vertex><coordinates><x>0</x><y>0</y><z>0</z></coordinates>" *
                   "<coordinates><x>0</x><y>0</y><z>0</z></coordinates></vertex>"),
               obj("<vertex><coordinates><x>0</x><y>0</y></coordinates></vertex>"),
               obj(_amf_vertex("abc", 0, 0)), obj(_amf_vertex("inf", 0, 0)),
               obj(_amf_vertex("1e999", 0, 0)), obj(_amf_vertex("1.5abc", 0, 0)),
               obj(_amf_vertex(0, 0, 0, 0, 0, 1) * _amf_vertex(1, 0, 0)),
               obj("<vertex><coordinates><x>0</x><y>0</y><z>0</z></coordinates>" *
                   "<normal><nx>0</nx><ny>0</ny><nz>1</nz></normal><normal><nx>0</nx><ny>0</ny><nz>1</nz></normal></vertex>"),
               obj(_amf_vertex(0, 0, 0, "x", 0, 1)),
               obj(v3, "<triangle><v1>0</v1><v2>1</v2></triangle>"),
               obj(v3, _amf_tri(0, 1, -1)), obj(v3, _amf_tri(0, 1, 1.5)), obj(v3, _amf_tri(0, 1, 3)),
               obj(v3, _amf_tri(0, 1, "two")), obj("", _amf_tri(0, 0, 0)),
               doc("<material id=\"m\"><color><r>abc</r></color></material>"),
               doc("<material id=\"m\"><color><a>2</a></color></material>"),
               doc("<object id=\"1\"><color><a>-0.5</a></color><mesh/></object>")]
    for text in [bad_xml; bad_amf]
        @test_throws ArgumentError Diff3D.parse_amf(text)
    end
    good = _amf_zip_fixture(8)
    single = _zip_bytes([("a.amf", Vector{UInt8}(codeunits(doc(""))), 8)])
    bad_zip = [UInt8[0x50, 0x4b], [UInt8[0x50, 0x4b]; zeros(UInt8, 100)], good[1:end - 1], good[1:end - 30],
               _zip_bytes([("a.txt", UInt8[1, 2, 3], 0)]),                  # no .amf entry
               _zip_patch(single, 8, UInt8[1, 0]),                          # encrypted
               _zip_patch(single, 10, UInt8[12, 0]),                        # bzip2
               _zip_patch(single, 24, UInt8[1, 0, 0, 0]),                   # declared size
               _zip_patch(single, 24, UInt8[0xff, 0xff, 0xff, 0x7f]),       # 2 GB from a few bytes
               _zip_patch(single, 20, UInt8[0xff, 0xff, 0xff, 0xff]),       # zip64 marker
               _zip_patch(single, 42, UInt8[0xff, 0xff, 0, 0])]             # local header offset
    for bytes in bad_zip
        @test_throws ArgumentError Diff3D.parse_amf(bytes)
    end
    # fflate unzipSync, which AMFLoader uses, checks neither the CRC nor the
    # central directory signature and reads an entry count of 0xffff as it
    # stands; the shared zip reader does the same.
    for bytes in (_zip_patch(single, 16, UInt8[0, 0, 0, 0]), _zip_patch(single, 0, UInt8[0, 0, 0, 0]),
                  [single[1:end - 12]; UInt8[0xff, 0xff]; single[end - 9:end]])
        @test isempty(Diff3D.parse_amf(bytes).group.children)
    end
    # An inflate bomb: 16 MB of spaces declared as 4 kB stops at 4 kB.
    bomb = _zip_bytes([("a.amf", Vector{UInt8}(codeunits(doc(" "^(1 << 24)))), 8)])
    @test length(bomb) < 120_000
    @test_throws ArgumentError Diff3D.parse_amf(_zip_patch(bomb, 24, reinterpret(UInt8, [htol(UInt32(4096))])))
    @test Diff3D.parse_amf(bomb).group isa Group            # the honest declaration inflates
    for data in (Vector{UInt8}(codeunits(_AMF_FIXTURE)), good)
        @test all(k -> _mf_returns_or_argerror(() -> Diff3D.parse_amf(data[1:k])), _mf_cuts(length(data)))
        @test _mf_fuzz(Diff3D.parse_amf, data)
    end
    @test _mf_fuzz(Diff3D.parse_amf, single; seed=11, rounds=100)
end

# A grid of n x n vertices (2 (n - 1)^2 triangles), one volume.
function _amf_large(n=400)
    io = IOBuffer()
    print(io, "<?xml version=\"1.0\"?>\n<amf unit=\"millimeter\"><object id=\"0\"><mesh><vertices>\n")
    for j in 0:(n - 1), i in 0:(n - 1)
        print(io, _amf_vertex(i * 0.5, j * 0.25, sin(i * 0.1) * cos(j * 0.1)), "\n")
    end
    print(io, "</vertices><volume>\n")
    for j in 0:(n - 2), i in 0:(n - 2)
        a = j * n + i
        print(io, _amf_tri(a, a + 1, a + n), _amf_tri(a + 1, a + n + 1, a + n), "\n")
    end
    print(io, "</volume></mesh></object></amf>\n")
    return take!(io)
end

_amf_allocations(bytes) = @allocations Diff3D.parse_amf(bytes)

@testset "AMF parsing allocates per growth step, not per vertex" begin
    small, large = _amf_large(100), _amf_large(141)        # 10 000 and 19 881 vertices
    _amf_allocations(small); _amf_allocations(large)
    # The element arrays, text buffer and outputs grow geometrically.
    @test _amf_allocations(large) - _amf_allocations(small) <= 40
    @test Diff3D.parse_amf(large).group.children[1].children[1].geometry.n_faces == 2 * 140^2
end

# -------------------------------------------------------------- G-code ----


# Absolute and relative extrusion, a retraction in each mode, lowercase
# commands, comments (including a bare ';'), an argument letter that is not
# used, a set position, ignored commands (G01, arcs, M104) and a move that
# extrudes at the current layer's height.
const _GCODE_FIXTURE = """
; header comment
G21 ; millimetres
M104 S200
G90
M82
G92 E0
G1 Z0.2 F3000
G1 X10 Y10 E1.5 F1200
G1 X20 Y10 E3
G0 X20 Y20
g1 x25 y20 e4.5
G1 X25 Y25 E4.0
G1 Z0.4
M83
G1 X30 Y25 E1.0
G1 X30 Y30 E-0.5
G1 X35 Y30 E0.5 Kq ;
G91
G1 X1 Y1 E0.5
G90
G92 X0 Y0
G1 X5 Y5 E1.25
G01 X100
G2 X1 Y1 I1 J1
G1 Z0.4 X6 E2.5 ;same height
G1 Z0.6 X7 Y7.5 E2.6e0
G1 X8 E0.5
"""

# three.js GCodeLoader.parse(_GCODE_FIXTURE) with splitLayer: per layer the
# extruded and travel segment end points (x, y, z pairs).
const _GCODE_LAYERS = [
    (Float64[], [0, 0, 0, 0, 0, 0.2]),
    ([0, 0, 0.2, 10, 10, 0.2, 10, 10, 0.2, 20, 10, 0.2, 20, 20, 0.2, 25, 20, 0.2],
     [20, 10, 0.2, 20, 20, 0.2, 25, 20, 0.2, 25, 25, 0.2, 25, 25, 0.2, 25, 25, 0.4]),
    ([25, 25, 0.4, 30, 25, 0.4, 30, 30, 0.4, 35, 30, 0.4, 35, 30, 0.4, 36, 31, 0.4, 5, 5, 0.4, 6, 5, 0.4],
     [30, 25, 0.4, 30, 30, 0.4, 0, 0, 0.4, 5, 5, 0.4]),
    ([6, 5, 0.4, 7, 7.5, 0.6], [7, 7.5, 0.6, 8, 7.5, 0.6])]

function _gcode_check_object(g)
    @test g isa Group && g.name == "gcode"
    @test (g.rotation.x, g.rotation.y, g.rotation.z) == (-π / 2, 0, 0)
    for (k, c) in enumerate(g.children)
        @test c isa LineSegments && c.material isa LineBasicMaterial
        @test c.geometry.n_vertices == length(c.geometry.positions) ÷ 3 && isempty(c.geometry.indices)
        color = isodd(k) ? (0.0, 1.0, 0.0) : (1.0, 0.0, 0.0)          # 0x00ff00 / 0xff0000
        @test (c.material.color.r, c.material.color.g, c.material.color.b) == color
    end
end

@testset "G-code layers and segments match three.js GCodeLoader" begin
    s = Diff3D.parse_gcode(_GCODE_FIXTURE; split_layer=true)
    _gcode_check_object(s)
    @test [c.name for c in s.children] == ["layer$(k ÷ 2)" for k in 0:7]
    for (k, (extruded, travel)) in enumerate(_GCODE_LAYERS)
        @test Float32.(s.children[2k - 1].geometry.positions) == Float32.(extruded)
        @test Float32.(s.children[2k].geometry.positions) == Float32.(travel)
    end
    g = Diff3D.parse_gcode(_GCODE_FIXTURE)
    _gcode_check_object(g)
    @test [c.name for c in g.children] == ["layer4", "layer4"]
    @test Float32.(g.children[1].geometry.positions) == Float32.(reduce(vcat, first.(_GCODE_LAYERS)))
    @test Float32.(g.children[2].geometry.positions) == Float32.(reduce(vcat, last.(_GCODE_LAYERS)))
    mktempdir() do dir
        path = joinpath(dir, "a.gcode")
        write(path, _GCODE_FIXTURE)
        @test length(Diff3D.load_gcode(path; split_layer=true).children) == 8
        @test Diff3D.GCodeLoader(path).children[1].geometry.positions == g.children[1].geometry.positions
    end
    # No moves: two empty objects named "layer0".
    e = Diff3D.parse_gcode("")
    @test [c.name for c in e.children] == ["layer0", "layer0"] && all(c -> c.geometry.n_vertices == 0, e.children)
    # Deviations (parse_gcode): under G91 a move without new filament is
    # travel; three.js draws all three moves as extruded.
    d = Diff3D.parse_gcode("G91\nG1 X1 E1\nG1 X1\nG1 X1 E-0.5\n")
    @test d.children[1].geometry.positions == [0, 0, 0, 1, 0, 0]
    @test d.children[2].geometry.positions == [1, 0, 0, 2, 0, 0, 2, 0, 0, 3, 0, 0]
    # CR LF: three.js misses "G91\r" and draws (0,0,0)-(1,0,0) extruded and
    # (1,0,0)-(1,0,0) travel.
    c = Diff3D.parse_gcode("G1 X1 E1\r\nG91\r\nG1 X1 E1\r\n")
    @test c.children[1].geometry.positions == [0, 0, 0, 1, 0, 0, 1, 0, 0, 2, 0, 0]
end

@testset "G-code malformed input raises ArgumentError" begin
    for text in ["G1 X", "G1 Xabc", "G1 Y-", "G1 X1e999", "G0 Z.", "G92 Enan", "G1 E1 E", "G1 XInfinity",
                 "G91\nG1 X1e308\nG1 X1e308"]
        @test_throws ArgumentError Diff3D.parse_gcode(text)
    end
    # Letters that are not positions, and later values of a letter, decide nothing.
    @test Diff3D.parse_gcode("G1 X1 Fabc Kq\nG1 Xabc X2 E1").children[1].geometry.positions == [1, 0, 0, 2, 0, 0]
    good = Vector{UInt8}(codeunits(_GCODE_FIXTURE))
    @test all(k -> _mf_returns_or_argerror(() -> Diff3D.parse_gcode(String(good[1:k]))), _mf_cuts(length(good)))
    @test _mf_fuzz(b -> Diff3D.parse_gcode(String(b)), good)
end

# n moves over layers of `layer` moves, alternating extrusion and travel.
function _gcode_large(n=1_000_000; layer=1000)
    io = IOBuffer()
    print(io, "G90\nM82\nG92 E0\n")
    e = 0.0
    for k in 1:n
        if k % layer == 0
            print(io, "G1 Z", (k ÷ layer) * 0.2, " F600\n")
        elseif iseven(k)
            e += 0.05
            print(io, "G1 X", (k % 97) * 0.5, " Y", (k % 89) * 0.5, " E", round(e; digits=4), " ; extrude\n")
        else
            print(io, "G0 X", (k % 83) * 0.5, " Y", (k % 79) * 0.5, "\n")
        end
    end
    return String(take!(io))
end

_gcode_allocations(text) = @allocations Diff3D.parse_gcode(text)
_gcode_bytes(text) = @allocated Diff3D.parse_gcode(text)

@testset "G-code parsing allocates per layer, not per move" begin
    small, large = _gcode_large(20_000; layer=10^9), _gcode_large(40_000; layer=10^9)
    _gcode_allocations(small); _gcode_allocations(large)
    # One layer whose two vectors grow geometrically.
    @test _gcode_allocations(large) - _gcode_allocations(small) <= 12
    layered = Diff3D.parse_gcode(_gcode_large(40_000); split_layer=true)
    @test length(layered.children) == 2 * 40     # a Z move every 1000 moves
    # Without split_layer the layers are joined in one pass: twice the layers
    # cost about twice the bytes (joining by repeated vcat costs four times).
    many, more = _gcode_large(40_000; layer=20), _gcode_large(80_000; layer=20)
    _gcode_bytes(many); _gcode_bytes(more)
    @test _gcode_bytes(more) < 2.5 * _gcode_bytes(many)
end
