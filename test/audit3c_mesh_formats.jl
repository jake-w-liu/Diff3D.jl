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
        # (TDSLoader.js:578), so faces 1 and 2 get each other's material; the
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
    # Every prefix and fixed-seed mutations return or raise ArgumentError.
    mktempdir() do dir
        _tds_textures(dir)
        p = bytes -> Diff3D.parse_3ds(bytes, dir)
        @test all(k -> _mf_returns_or_argerror(() -> p(good[1:k])), 0:length(good))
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
    @test all(k -> _mf_returns_or_argerror(() -> parse(good[1:k])), 0:length(good))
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
    @test all(k -> _mf_returns_or_argerror(() -> Diff3D.parse_mdd(good[1:k], mesh())), 0:length(good))
    @test _mf_fuzz(b -> Diff3D.parse_mdd(b, mesh()), good)
end
