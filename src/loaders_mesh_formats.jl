# --------------------------------------------------------------------------
# Mesh and motion loaders ported from three.js r186 examples/jsm/loaders:
# BVHLoader.js (motion capture).
# --------------------------------------------------------------------------

# ========================== Shared text scanning ==========================

# Whitespace inside a line (JavaScript `\s` restricted to ASCII); `\r` and `\n`
# end lines.
@inline _mf_is_space(c::UInt8) = c == 0x20 || c == 0x09 || c == 0x0b || c == 0x0c
@inline _mf_is_eol(c::UInt8) = c == 0x0a || c == 0x0d

# Byte range of the first whitespace-separated token in bytes[p:last], or
# (0, -1) when there is none.
@inline function _mf_token(bytes::AbstractVector{UInt8}, p::Int, last::Int)
    @inbounds while p <= last && (_mf_is_space(bytes[p]) || _mf_is_eol(bytes[p]))
        p += 1
    end
    p > last && return 0, -1
    q = p
    @inbounds while q < last && !(_mf_is_space(bytes[q + 1]) || _mf_is_eol(bytes[q + 1]))
        q += 1
    end
    return p, q
end

# Whether bytes[first:last] equals `word`, optionally ignoring ASCII case.
@inline function _mf_token_is(bytes::AbstractVector{UInt8}, first::Int, last::Int,
                              word::String; fold::Bool=false)
    last - first + 1 == ncodeunits(word) || return false
    @inbounds for k in 0:(last - first)
        c = bytes[first + k]
        fold && UInt8('a') <= c <= UInt8('z') && (c -= 0x20)
        c == codeunit(word, k + 1) || return false
    end
    return true
end

# A non-negative decimal integer token (digits only), or -1.
function _mf_parse_count(bytes::AbstractVector{UInt8}, first::Int, last::Int)
    first <= last || return -1
    value = 0
    @inbounds for p in first:last
        c = bytes[p]
        UInt8('0') <= c <= UInt8('9') || return -1
        value > (typemax(Int) - 9) ÷ 10 && return -1
        value = 10 * value + Int(c - UInt8('0'))
    end
    return value
end

_mf_token_string(bytes::AbstractVector{UInt8}, first::Int, last::Int) =
    first <= last ? String(bytes[first:last]) : ""

# ========================== BVH (Biovision hierarchy) ==========================
# three.js BVHLoader (examples/jsm/loaders/BVHLoader.js): one ROOT joint whose
# JOINT and End Site children carry OFFSETs, a MOTION block of frames whose
# values fill the CHANNELS of the joints in file order.

@noinline _bvh_error(msg::AbstractString) = throw(ArgumentError("BVH: " * msg))

# BVHLoader.js reads joints recursively; nesting deeper than this is not a
# skeleton but a stack-exhaustion attempt (motion capture rigs stay well under
# a hundred levels), and Diff3D walks bone chains recursively.
const _BVH_MAX_DEPTH = 1024

# Channel codes, in the order of the switch in BVHLoader.js:215-235.
const _BVH_CHANNEL_NAMES = ("Xposition", "Yposition", "Zposition",
                            "Xrotation", "Yrotation", "Zrotation")

mutable struct _BVHReader
    bytes::Base.CodeUnits{UInt8,String}
    pos::Int
    line::Int    # number of the line last returned, for messages
end

# Next non-empty line with surrounding whitespace removed (BVHLoader.js:454
# nextLine: lines are split at runs of \r and \n and trimmed).
function _bvh_next_line!(r::_BVHReader, what::String)
    b = r.bytes
    n = length(b)
    p = r.pos
    @inbounds while p <= n
        q = p
        while q <= n && !_mf_is_eol(b[q])
            q += 1
        end
        first, last = p, q - 1
        if q <= n
            q += (b[q] == 0x0d && q < n && b[q + 1] == 0x0a) ? 2 : 1
        end
        r.line += 1
        p = q
        while first <= last && _mf_is_space(b[first])
            first += 1
        end
        while last >= first && _mf_is_space(b[last])
            last -= 1
        end
        if first <= last
            r.pos = p
            return first, last
        end
    end
    r.pos = p
    _bvh_error("the file ends before $what")
end

function _bvh_float(r::_BVHReader, first::Int, last::Int, what::String)
    value, status = _try_parse_ascii_float(r.bytes, first, last)
    status == 0x00 && return value
    _bvh_error("line $(r.line): $what $(repr(_mf_token_string(r.bytes, first, last))) " *
               (status == 0x02 ? "is not finite" : "is not a number"))
end

# Quaternion product a * b with the operation order of three.js
# Quaternion.multiplyQuaternions, so keyframes match it bit for bit.
@inline function _bvh_quat_mul(a::Quaternion{Float64}, b::Quaternion{Float64})
    return Quaternion(a.x * b.w + a.w * b.x + a.y * b.z - a.z * b.y,
                      a.y * b.w + a.w * b.y + a.z * b.x - a.x * b.z,
                      a.z * b.w + a.w * b.z + a.x * b.y - a.y * b.x,
                      a.w * b.w - a.x * b.x - a.y * b.y - a.z * b.z)
end

# Quaternion.setFromAxisAngle for a coordinate axis (1, 2, 3 = x, y, z) and
# an angle in degrees converted as `value * Math.PI / 180`.
@inline function _bvh_axis_quat(axis::Int, degrees::Float64)
    half = degrees * Float64(π) / 180 / 2
    s = sin(half)
    return Quaternion(axis == 1 ? s : 0.0 * s, axis == 2 ? s : 0.0 * s,
                      axis == 3 ? s : 0.0 * s, cos(half))
end

struct _BVHHierarchy
    names::Vector{String}
    offsets::Vector{Vec3{Float64}}
    parents::Vector{Int}          # 0 for the root
    end_site::Vector{Bool}
    channel_first::Vector{Int}    # first index into `channels`
    channel_count::Vector{Int}
    channels::Vector{Int}         # codes into _BVH_CHANNEL_NAMES
end

function _bvh_read_hierarchy(r::_BVHReader)
    b = r.bytes
    f, l = _bvh_next_line!(r, "HIERARCHY")
    _mf_token_is(b, f, l, "HIERARCHY") ||
        _bvh_error("line $(r.line): HIERARCHY expected")
    h = _BVHHierarchy(String[], Vec3{Float64}[], Int[], Bool[], Int[], Int[], Int[])
    stack = Int[]                 # open joints, innermost last
    f, l = _bvh_next_line!(r, "the ROOT joint")
    while true
        # A node header: "ROOT name", "JOINT name" or "End Site".
        t1f, t1l = _mf_token(b, f, l)
        t2f, t2l = _mf_token(b, t1l + 1, l)
        is_end = t2f != 0 && _mf_token_is(b, t1f, t1l, "END"; fold=true) &&
                 _mf_token_is(b, t2f, t2l, "SITE"; fold=true)
        if !is_end
            (_mf_token_is(b, t1f, t1l, "ROOT"; fold=true) ||
             _mf_token_is(b, t1f, t1l, "JOINT"; fold=true)) ||
                _bvh_error("line $(r.line): expected ROOT, JOINT or End Site, got " *
                           repr(_mf_token_string(b, f, l)))
            t2f != 0 || _bvh_error("line $(r.line): joint has no name")
        end
        if isempty(stack)
            is_end && _bvh_error("line $(r.line): the root cannot be an End Site")
        else
            h.end_site[stack[end]] &&
                _bvh_error("line $(r.line): an End Site cannot have children")
        end
        length(stack) < _BVH_MAX_DEPTH ||
            _bvh_error("joints are nested more than $_BVH_MAX_DEPTH levels deep")
        # BVHLoader.js:278 names a joint by its second token.
        push!(h.names, is_end ? "ENDSITE" : _mf_token_string(b, t2f, t2l))
        push!(h.parents, isempty(stack) ? 0 : stack[end])
        push!(h.end_site, is_end)
        node = length(h.names)
        f, l = _bvh_next_line!(r, "the opening { of a joint")
        _mf_token_is(b, f, l, "{") ||
            _bvh_error("line $(r.line): expected { after the joint header")
        f, l = _bvh_next_line!(r, "OFFSET")
        tf, tl = _mf_token(b, f, l)
        _mf_token_is(b, tf, tl, "OFFSET") ||
            _bvh_error("line $(r.line): expected OFFSET, got $(repr(_mf_token_string(b, tf, tl)))")
        xyz = zeros(3)
        for k in 1:3
            tf, tl = _mf_token(b, tl + 1, l)
            tf != 0 || _bvh_error("line $(r.line): OFFSET needs three values")
            xyz[k] = _bvh_float(r, tf, tl, "OFFSET value")
        end
        _mf_token(b, tl + 1, l)[1] == 0 ||
            _bvh_error("line $(r.line): OFFSET needs three values")
        push!(h.offsets, Vec3(xyz[1], xyz[2], xyz[3]))
        push!(h.channel_first, length(h.channels) + 1)
        if is_end
            push!(h.channel_count, 0)
        else
            f, l = _bvh_next_line!(r, "CHANNELS")
            tf, tl = _mf_token(b, f, l)
            _mf_token_is(b, tf, tl, "CHANNELS") ||
                _bvh_error("line $(r.line): expected CHANNELS, got $(repr(_mf_token_string(b, tf, tl)))")
            tf, tl = _mf_token(b, tl + 1, l)
            count = tf == 0 ? -1 : _mf_parse_count(b, tf, tl)
            count >= 0 || _bvh_error("line $(r.line): CHANNELS needs a channel count")
            listed = 0
            while true
                tf, tl = _mf_token(b, tl + 1, l)
                tf == 0 && break
                code = findfirst(name -> _mf_token_is(b, tf, tl, name), _BVH_CHANNEL_NAMES)
                code === nothing &&
                    _bvh_error("line $(r.line): invalid channel type $(repr(_mf_token_string(b, tf, tl)))")
                listed += 1
                listed <= count && push!(h.channels, code)
            end
            listed == count ||
                _bvh_error("line $(r.line): CHANNELS declares $count channels but lists $listed")
            push!(h.channel_count, count)
        end
        push!(stack, node)
        # Children follow until the closing brace of this node, and of every
        # enclosing node that closes right after it.
        while true
            f, l = _bvh_next_line!(r, "the closing } of a joint")
            _mf_token_is(b, f, l, "}") || break
            pop!(stack)
            isempty(stack) && return h
        end
    end
end

function _bvh_read_motion(r::_BVHReader, h::_BVHHierarchy, positions::Bool,
                          rotations::Bool)
    b = r.bytes
    f, l = _bvh_next_line!(r, "MOTION")
    _mf_token_is(b, f, l, "MOTION") || _bvh_error("line $(r.line): MOTION expected")
    # "Frames: n" (BVHLoader.js:144 reads the second token).
    f, l = _bvh_next_line!(r, "the frame count")
    t1f, t1l = _mf_token(b, f, l)
    t2f, t2l = _mf_token(b, t1l + 1, l)
    (_mf_token_is(b, t1f, t1l, "Frames:") && t2f != 0 &&
     _mf_token(b, t2l + 1, l)[1] == 0) ||
        _bvh_error("line $(r.line): expected \"Frames: <count>\"")
    nframes = _mf_parse_count(b, t2f, t2l)
    nframes >= 0 || _bvh_error("line $(r.line): failed to read the number of frames")
    # "Frame Time: t" (BVHLoader.js:155 reads the third token).
    f, l = _bvh_next_line!(r, "the frame time")
    t1f, t1l = _mf_token(b, f, l)
    t2f, t2l = _mf_token(b, t1l + 1, l)
    t3f, t3l = t2f == 0 ? (0, -1) : _mf_token(b, t2l + 1, l)
    (_mf_token_is(b, t1f, t1l, "Frame") && t2f != 0 && _mf_token_is(b, t2f, t2l, "Time:") &&
     t3f != 0 && _mf_token(b, t3l + 1, l)[1] == 0) ||
        _bvh_error("line $(r.line): expected \"Frame Time: <seconds>\"")
    frame_time = _bvh_float(r, t3f, t3l, "frame time")
    nframes >= 2 && !(frame_time > 0.0) &&
        _bvh_error("line $(r.line): the frame time must be positive")
    nframes >= 2 && !isfinite((nframes - 1) * frame_time) &&
        _bvh_error("line $(r.line): $nframes frames of $frame_time seconds overflow the time range")
    joints = findall(!, h.end_site)
    ntracks = length(joints) * (Int(positions) + Int(rotations))
    if ntracks > 0
        # BVHLoader.js:435 makes a track per joint even without frames, which
        # KeyframeTrack rejects ("no keyframes in track").
        nframes > 0 || _bvh_error("the file has no frames for its joint tracks")
        # Every frame is a separate non-empty line, so a count beyond the
        # remaining bytes cannot be satisfied.
        nframes <= length(b) - r.pos + 1 ||
            _bvh_error("Frames: $nframes exceeds the motion data in the file")
        # Joints without channels still get a track of every frame, so the
        # clip can outgrow the file without bound (n joints x m frames from
        # n + m lines). A file whose joints carry channels spends at least two
        # bytes per joint and frame; the bound leaves room for a few joints
        # without channels and rejects only that amplification.
        widemul(length(joints), nframes) <= 4 * length(b) + 4096 ||
            _bvh_error("$(length(joints)) joints x $nframes frames exceed the size the file can hold")
    end
    times = Vector{Float64}(undef, nframes)
    pos_values = [Vector{Vec3{Float64}}(undef, positions ? nframes : 0) for _ in joints]
    rot_values = [Vector{Quaternion{Float64}}(undef, rotations ? nframes : 0) for _ in joints]
    channels = h.channels
    for i in 1:nframes
        times[i] = (i - 1) * frame_time          # BVHLoader.js:169
        f, l = _bvh_next_line!(r, "the last frame")
        p = f
        for (k, node) in enumerate(joints)
            px = 0.0; py = 0.0; pz = 0.0
            q = Quaternion(0.0, 0.0, 0.0, 1.0)
            first = h.channel_first[node]
            @inbounds for c in first:(first + h.channel_count[node] - 1)
                tf, tl = _mf_token(b, p, l)
                tf != 0 || _bvh_error("line $(r.line): frame $i has fewer values than the joints have channels")
                p = tl + 1
                v = _bvh_float(r, tf, tl, "frame value")
                code = channels[c]
                if code == 1
                    px = v
                elseif code == 2
                    py = v
                elseif code == 3
                    pz = v
                else
                    q = _bvh_quat_mul(q, _bvh_axis_quat(code - 3, v))
                end
            end
            o = h.offsets[node]
            # BVHLoader.js:422 adds the joint offset to the channel position.
            positions && (@inbounds pos_values[k][i] = Vec3(px + o.x, py + o.y, pz + o.z))
            rotations && (@inbounds rot_values[k][i] = q)
        end
        # With no channels at all a frame line carries no values, and three.js
        # skips whatever it holds.
        (isempty(channels) || _mf_token(b, p, l)[1] == 0) ||
            _bvh_error("line $(r.line): frame $i has more values than the joints have channels")
    end
    return joints, times, pos_values, rot_values
end

"""
    parse_bvh(text; animate_bone_positions=true, animate_bone_rotations=true)
        -> (skeleton = Skeleton, clip = AnimationClip)

Parse Biovision Hierarchy motion capture text as three.js `BVHLoader.parse`
does. Every joint, and every `End Site` (named `"ENDSITE"`), becomes a
[`Bone`](@ref) positioned at its `OFFSET` under its parent; the skeleton lists
them in file order, root first. The clip, named `"animation"`, has for every
joint (not end site) a position [`KeyframeTrack`](@ref) (`:position`, the
channel translation plus the joint offset) when `animate_bone_positions`, and
a [`QuaternionKeyframeTrack`](@ref) (`:quaternion`) when
`animate_bone_rotations`; key `i` is at time `(i - 1) * frame time`. A joint's
rotation is the product, in the order its `CHANNELS` line lists them, of the
rotations about the x, y and z axes by the channel angles in degrees, so each
joint keeps its own rotation order. Each track targets its own bone.

Differences from three.js: keyframe times and values keep full precision
(three.js stores 32-bit floats); the skeleton's bind inverses are those of the
bones' offset hierarchy (three.js computes them before any world matrix is
updated, so they are identities until `SkinnedMesh.bind`); a track drives the
joint it was read for also when joint names repeat. Malformed text — missing
keywords or braces, an OFFSET without three numbers, unknown channel names, a
channel count that disagrees with the list, frame lines with too few or too
many values, more than one root, joints nested over 1024 levels deep, a frame
count larger than the data, and non-finite numbers — raises `ArgumentError`
where three.js logs a message and reads on.
"""
function parse_bvh(text::AbstractString; animate_bone_positions::Bool=true,
                   animate_bone_rotations::Bool=true)
    s = String(text)
    r = _BVHReader(codeunits(s), 1, 0)
    # JavaScript String.prototype.trim removes a byte-order mark.
    if length(r.bytes) >= 3 && r.bytes[1] == 0xef && r.bytes[2] == 0xbb && r.bytes[3] == 0xbf
        r.pos = 4
    end
    h = _bvh_read_hierarchy(r)
    joints, times, pos_values, rot_values =
        _bvh_read_motion(r, h, animate_bone_positions, animate_bone_rotations)
    # toTHREEBone (BVHLoader.js:365): bones in file order under their parents.
    n = length(h.names)
    bones = Vector{Bone}(undef, n)
    inverses = Vector{Mat4{Float64}}(undef, n)
    worlds = Vector{Mat4{Float64}}(undef, n)
    for i in 1:n
        bone = Bone(; name=h.names[i])
        bone.position = h.offsets[i]
        parent = h.parents[i]
        local_matrix = compute_local_matrix(bone)
        if parent == 0
            worlds[i] = local_matrix
        else
            # The tree is fresh and acyclic, so link it directly instead of
            # walking the ancestor chain in `add!` for every joint.
            push!(bones[parent].children, bone)
            bone.parent = bones[parent]
            worlds[i] = worlds[parent] * local_matrix
        end
        inverses[i] = mat4_inverse(worlds[i])
        bones[i] = bone
    end
    tracks = AbstractKeyframeTrack[]
    for (k, node) in enumerate(joints)
        animate_bone_positions &&
            push!(tracks, KeyframeTrack(bones[node], :position, copy(times),
                                        pos_values[k], :linear))
        animate_bone_rotations &&
            push!(tracks, QuaternionKeyframeTrack(bones[node], :quaternion, copy(times),
                                                  rot_values[k], :slerp))
    end
    return (skeleton=Skeleton(bones, inverses), clip=AnimationClip("animation", tracks))
end

"""
    load_bvh(path; animate_bone_positions=true, animate_bone_rotations=true)
        -> (skeleton = Skeleton, clip = AnimationClip)

Read a `.bvh` file and parse it with [`parse_bvh`](@ref).
"""
load_bvh(path::AbstractString; kwargs...) = parse_bvh(read(path, String); kwargs...)

"""
    BVHLoader(path; animate_bone_positions=true, animate_bone_rotations=true)
        -> (skeleton = Skeleton, clip = AnimationClip)

Alias for [`load_bvh`](@ref), matching three.js `BVHLoader` naming; the
keywords are `BVHLoader.animateBonePositions` and `animateBoneRotations`.
"""
BVHLoader(path::AbstractString; kwargs...) = load_bvh(path; kwargs...)
