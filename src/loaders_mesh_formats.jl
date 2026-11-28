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

# ========================== Shared mesh helpers ==========================

# three.js BufferGeometry.computeVertexNormals (src/core/BufferGeometry.js):
# every triangle adds (C - B) x (A - B) to its three vertices, then each sum is
# normalized; a zero sum stays zero (Vector3.normalize divides by length || 1).
function _mf_threejs_vertex_normals(positions::Vector{Float64}, indices::Vector{Int},
                                    nv::Int)
    normals = zeros(3nv)
    @inbounds for t in 1:(length(indices) ÷ 3)
        a, b, c = indices[3t - 2], indices[3t - 1], indices[3t]
        ax, ay, az = positions[3a - 2], positions[3a - 1], positions[3a]
        bx, by, bz = positions[3b - 2], positions[3b - 1], positions[3b]
        cx, cy, cz = positions[3c - 2], positions[3c - 1], positions[3c]
        ux, uy, uz = cx - bx, cy - by, cz - bz
        vx, vy, vz = ax - bx, ay - by, az - bz
        nx = uy * vz - uz * vy
        ny = uz * vx - ux * vz
        nz = ux * vy - uy * vx
        for v in (a, b, c)
            normals[3v - 2] += nx; normals[3v - 1] += ny; normals[3v] += nz
        end
    end
    @inbounds for i in 1:nv
        x, y, z = normals[3i - 2], normals[3i - 1], normals[3i]
        len = sqrt(x * x + y * y + z * z)
        len == 0.0 && continue
        normals[3i - 2] = x / len; normals[3i - 1] = y / len; normals[3i] = z / len
    end
    return normals
end

# Load an image a model file references, relative to `base`, as three.js
# TextureLoader does for the loaders that resolve maps (a missing or
# undecodable image is an ArgumentError).
function _mf_load_texture(base::AbstractString, name::AbstractString, label::String;
                          kwargs...)
    file = isempty(base) ? String(name) : joinpath(base, name)
    isfile(file) || throw(ArgumentError("$label: texture file $(repr(file)) does not exist"))
    try
        return TextureLoader(file; kwargs...)
    catch err
        err isa ErrorException || rethrow()
        throw(ArgumentError("$label: texture file $(repr(file)): $(err.msg)"))
    end
end

# ========================== 3DS (Autodesk 3D Studio) ==========================
# three.js TDSLoader (examples/jsm/loaders/TDSLoader.js): a tree of chunks,
# each a little-endian u16 id and a u32 size that counts its 6-byte header.
# TDSLoader descends only into the chunk kinds it reads, so the nesting depth
# is fixed by the format; other chunks are skipped by their size.

@noinline _tds_error(msg::AbstractString) = throw(ArgumentError("3DS: " * msg))

# Chunk ids (TDSLoader.js:925-1071).
const _TDS_M3DMAGIC = 0x4D4D
const _TDS_MLIBMAGIC = 0x3DAA
const _TDS_CMAGIC = 0xC23D
const _TDS_COLOR_F = 0x0010
const _TDS_COLOR_24 = 0x0011
const _TDS_LIN_COLOR_24 = 0x0012
const _TDS_LIN_COLOR_F = 0x0013
const _TDS_INT_PERCENTAGE = 0x0030
const _TDS_FLOAT_PERCENTAGE = 0x0031
const _TDS_MDATA = 0x3D3D
const _TDS_MASTER_SCALE = 0x0100
const _TDS_MAT_ENTRY = 0xAFFF
const _TDS_MAT_NAME = 0xA000
const _TDS_MAT_AMBIENT = 0xA010
const _TDS_MAT_DIFFUSE = 0xA020
const _TDS_MAT_SPECULAR = 0xA030
const _TDS_MAT_SHININESS = 0xA040
const _TDS_MAT_TRANSPARENCY = 0xA050
const _TDS_MAT_TWO_SIDE = 0xA081
const _TDS_MAT_ADDITIVE = 0xA083
const _TDS_MAT_WIRE = 0xA085
const _TDS_MAT_TEXMAP = 0xA200
const _TDS_MAT_SPECMAP = 0xA204
const _TDS_MAT_OPACMAP = 0xA210
const _TDS_MAT_BUMPMAP = 0xA230
const _TDS_MAT_MAPNAME = 0xA300
const _TDS_MAT_MAP_USCALE = 0xA354
const _TDS_MAT_MAP_VSCALE = 0xA356
const _TDS_MAT_MAP_UOFFSET = 0xA358
const _TDS_MAT_MAP_VOFFSET = 0xA35A
const _TDS_NAMED_OBJECT = 0x4000
const _TDS_N_TRI_OBJECT = 0x4100
const _TDS_POINT_ARRAY = 0x4110
const _TDS_FACE_ARRAY = 0x4120
const _TDS_MSH_MAT_GROUP = 0x4130
const _TDS_TEX_VERTS = 0x4140
const _TDS_MESH_MATRIX = 0x4160

# A chunk's payload bytes[first:last] and the read position inside it.
mutable struct _TDSChunk
    id::UInt16
    first::Int
    last::Int
    pos::Int
end

_tds_hex(id) = "0x" * string(id; base=16, pad=4)

# The chunk whose header starts at `p` inside a parent ending at `stop`.
# Sizes count the header, so every chunk moves the reader forward; a size
# past the parent is a truncated or corrupt file (three.js logs "Bad chunk
# size" and reads on).
function _tds_chunk_at(bytes::Vector{UInt8}, p::Int, stop::Int)
    p + 5 <= stop || _tds_error("chunk header at byte $(p - 1) is truncated")
    id = _rd_le16(bytes, p)
    size = _rd_le32(bytes, p + 2)
    size >= 6 || _tds_error("chunk $(_tds_hex(id)) at byte $(p - 1) has invalid size $size")
    size <= stop - p + 1 ||
        _tds_error("chunk $(_tds_hex(id)) at byte $(p - 1) is truncated: its size $size exceeds its parent")
    return _TDSChunk(id, p + 6, p + size - 1, p + 6)
end

# The next sub-chunk after the read position of `c`, or nothing at its end
# (Chunk.readChunk).
function _tds_next(bytes::Vector{UInt8}, c::_TDSChunk)
    c.pos > c.last && return nothing
    sub = _tds_chunk_at(bytes, c.pos, c.last)
    c.pos = sub.last + 1
    return sub
end

@inline function _tds_need(c::_TDSChunk, n::Int, what::String)
    c.last - c.pos + 1 >= n || _tds_error("chunk $(_tds_hex(c.id)) ends inside its $what")
    return nothing
end

function _tds_u8!(bytes::Vector{UInt8}, c::_TDSChunk, what::String)
    _tds_need(c, 1, what)
    v = bytes[c.pos]
    c.pos += 1
    return v
end

function _tds_u16!(bytes::Vector{UInt8}, c::_TDSChunk, what::String)
    _tds_need(c, 2, what)
    v = Int(_rd_le16(bytes, c.pos))
    c.pos += 2
    return v
end

function _tds_i16!(bytes::Vector{UInt8}, c::_TDSChunk, what::String)
    _tds_need(c, 2, what)
    v = Int(reinterpret(Int16, _rd_le16(bytes, c.pos)))
    c.pos += 2
    return v
end

function _tds_f32!(bytes::Vector{UInt8}, c::_TDSChunk, what::String)
    _tds_need(c, 4, what)
    v = Float64(_rd_f32(bytes, c.pos))
    c.pos += 4
    isfinite(v) || _tds_error("chunk $(_tds_hex(c.id)) has a non-finite $what")
    return v
end

# Chunk.readString: the bytes up to a NUL, each byte one character
# (String.fromCharCode, so Latin-1).
function _tds_string!(bytes::Vector{UInt8}, c::_TDSChunk, what::String)
    p = c.pos
    while p <= c.last && bytes[p] != 0x00
        p += 1
    end
    p <= c.last || _tds_error("chunk $(_tds_hex(c.id)) ends inside its $what")
    s = String(map(Char, @view bytes[c.pos:(p - 1)]))
    c.pos = p + 1
    return s
end

# readColor (TDSLoader.js:640): the first sub-chunk; 24-bit colours are
# divided by 255 and, like float colours, stored without conversion
# (Color.setRGB in the working colour space).
function _tds_color(bytes::Vector{UInt8}, c::_TDSChunk)
    sub = _tds_next(bytes, c)
    sub === nothing && _tds_error("colour chunk $(_tds_hex(c.id)) holds no colour")
    if sub.id == _TDS_COLOR_24 || sub.id == _TDS_LIN_COLOR_24
        r = _tds_u8!(bytes, sub, "colour")
        g = _tds_u8!(bytes, sub, "colour")
        b = _tds_u8!(bytes, sub, "colour")
        return Color3(r / 255, g / 255, b / 255)
    elseif sub.id == _TDS_COLOR_F || sub.id == _TDS_LIN_COLOR_F
        r = _tds_f32!(bytes, sub, "colour")
        g = _tds_f32!(bytes, sub, "colour")
        b = _tds_f32!(bytes, sub, "colour")
        return Color3(r, g, b)
    end
    return Color3(1.0, 1.0, 1.0)              # new Color() for another chunk
end

# readPercentage (TDSLoader.js:675): an integer percent or a float fraction;
# another chunk reads as 0.
function _tds_percentage(bytes::Vector{UInt8}, c::_TDSChunk)
    sub = _tds_next(bytes, c)
    sub === nothing && _tds_error("percentage chunk $(_tds_hex(c.id)) holds no value")
    sub.id == _TDS_INT_PERCENTAGE && return _tds_i16!(bytes, sub, "percentage") / 100
    sub.id == _TDS_FLOAT_PERCENTAGE && return _tds_f32!(bytes, sub, "percentage")
    return 0.0
end

# readMap (TDSLoader.js:549): MAT_MAPNAME loads the image into a new texture;
# the offset and scale chunks after it set that texture's UV offset and repeat.
function _tds_map(bytes::Vector{UInt8}, c::_TDSChunk, base::String)
    name = nothing
    ou, ov, ru, rv = 0.0, 0.0, 1.0, 1.0
    while (sub = _tds_next(bytes, c)) !== nothing
        id = sub.id
        if id == _TDS_MAT_MAPNAME
            name = _tds_string!(bytes, sub, "map file name")
            ou, ov, ru, rv = 0.0, 0.0, 1.0, 1.0
        elseif id == _TDS_MAT_MAP_UOFFSET || id == _TDS_MAT_MAP_VOFFSET ||
               id == _TDS_MAT_MAP_USCALE || id == _TDS_MAT_MAP_VSCALE
            # three.js sets these on the texture MAT_MAPNAME made and fails
            # with a TypeError when no file name came first.
            name === nothing &&
                _tds_error("a texture map sets its offset or scale before its file name")
            v = _tds_f32!(bytes, sub, "map offset or scale")
            id == _TDS_MAT_MAP_UOFFSET ? (ou = v) : id == _TDS_MAT_MAP_VOFFSET ? (ov = v) :
            id == _TDS_MAT_MAP_USCALE ? (ru = v) : (rv = v)
        end
    end
    name === nothing && _tds_error("a texture map has no file name")
    # TextureLoader leaves colorSpace at NoColorSpace: texels are used as stored.
    return _mf_load_texture(base, name, "3DS"; colorspace=:linear,
                            offset=Vec2(ou, ov), repeat=Vec2(ru, rv))
end

# readMaterialEntry (TDSLoader.js:262): a MeshPhongMaterial per MAT_ENTRY.
function _tds_material(bytes::Vector{UInt8}, c::_TDSChunk, base::String)
    name = ""
    kw = Dict{Symbol,Any}()
    while (sub = _tds_next(bytes, c)) !== nothing
        id = sub.id
        if id == _TDS_MAT_NAME
            name = _tds_string!(bytes, sub, "material name")
        elseif id == _TDS_MAT_WIRE
            kw[:wireframe] = true
        elseif id == _TDS_MAT_TWO_SIDE
            kw[:side] = :double
        elseif id == _TDS_MAT_ADDITIVE
            kw[:blending] = :additive
        elseif id == _TDS_MAT_DIFFUSE || id == _TDS_MAT_AMBIENT
            # Both set `color` (TDSLoader.js:297-313); the later chunk wins.
            kw[:color] = _tds_color(bytes, sub)
        elseif id == _TDS_MAT_SPECULAR
            kw[:specular] = _tds_color(bytes, sub)
        elseif id == _TDS_MAT_SHININESS
            kw[:shininess] = _tds_percentage(bytes, sub) * 100
        elseif id == _TDS_MAT_TRANSPARENCY
            opacity = 1 - _tds_percentage(bytes, sub)
            kw[:opacity] = opacity
            kw[:transparent] = opacity < 1
        elseif id == _TDS_MAT_TEXMAP
            kw[:map] = _tds_map(bytes, sub, base)
        elseif id == _TDS_MAT_BUMPMAP
            kw[:bump_map] = _tds_map(bytes, sub, base)
        elseif id == _TDS_MAT_OPACMAP
            kw[:alpha_map] = _tds_map(bytes, sub, base)
        elseif id == _TDS_MAT_SPECMAP
            kw[:specular_map] = _tds_map(bytes, sub, base)
        end
    end
    material = try
        MeshPhongMaterial(; kw...)
    catch err
        err isa ArgumentError || rethrow()
        _tds_error("material $(repr(name)): $(err.msg)")
    end
    return name, material
end

struct _TDSMeshRecord
    mesh::Mesh
    group_names::Vector{String}
end

# MESH_MATRIX (TDSLoader.js:470-505): the twelve floats placed in the
# elements three.js assigns them to, then transposed.
_tds_mesh_matrix(v::Vector{Float64}) =
    Mat4((v[1], v[3], v[2], 0.0,
          v[7], v[9], v[8], 0.0,
          v[4], v[6], v[5], 0.0,
          v[10], v[12], v[11], 1.0))

function _tds_read_floats!(out::Vector{Float64}, bytes::Vector{UInt8}, c::_TDSChunk,
                           what::String)
    _tds_need(c, 4 * length(out), what)
    @inbounds for i in eachindex(out)
        v = Float64(_rd_f32(bytes, c.pos))
        isfinite(v) || _tds_error("chunk $(_tds_hex(c.id)) has a non-finite $what")
        out[i] = v
        c.pos += 4
    end
    return out
end

# readMesh (TDSLoader.js:384) and readFaceArray (TDSLoader.js:525).
function _tds_mesh(bytes::Vector{UInt8}, c::_TDSChunk, name::String)
    positions = Float64[]
    uvs = Float64[]
    face_vertices = Int[]                  # 0-based, three per face
    group_names = String[]
    group_faces = Vector{Int}[]            # 0-based face numbers per group
    have_faces = false
    matrix = nothing
    while (sub = _tds_next(bytes, c)) !== nothing
        if sub.id == _TDS_POINT_ARRAY
            n = _tds_u16!(bytes, sub, "vertex count")
            positions = _tds_read_floats!(Vector{Float64}(undef, 3n), bytes, sub, "vertex list")
        elseif sub.id == _TDS_TEX_VERTS
            n = _tds_u16!(bytes, sub, "texture vertex count")
            uvs = _tds_read_floats!(Vector{Float64}(undef, 2n), bytes, sub, "texture vertex list")
        elseif sub.id == _TDS_FACE_ARRAY
            # A second face list would replace the index but add its groups
            # and materials to those of the first in three.js.
            have_faces && _tds_error("object $(repr(name)) has more than one face list")
            have_faces = true
            n = _tds_u16!(bytes, sub, "face count")
            _tds_need(sub, 8n, "face list")
            face_vertices = Vector{Int}(undef, 3n)
            @inbounds for f in 1:n
                p = sub.pos + 8 * (f - 1)
                face_vertices[3f - 2] = _rd_le16(bytes, p)
                face_vertices[3f - 1] = _rd_le16(bytes, p + 2)
                face_vertices[3f] = _rd_le16(bytes, p + 4)
                # the u16 at p + 6 holds edge visibility flags
            end
            sub.pos += 8n
            while (g = _tds_next(bytes, sub)) !== nothing
                g.id == _TDS_MSH_MAT_GROUP || continue
                push!(group_names, _tds_string!(bytes, g, "material group name"))
                k = _tds_u16!(bytes, g, "material group face count")
                _tds_need(g, 2k, "material group face list")
                faces = Vector{Int}(undef, k)
                for i in 1:k
                    faces[i] = _rd_le16(bytes, g.pos + 2 * (i - 1))
                    faces[i] < n || _tds_error(
                        "object $(repr(name)) has a material group with face $(faces[i]) of $n")
                end
                push!(group_faces, faces)
            end
        elseif sub.id == _TDS_MESH_MATRIX
            m = _tds_mesh_matrix(_tds_read_floats!(Vector{Float64}(undef, 12), bytes, sub,
                                                   "local coordinate matrix"))
            # three.js inverts a singular matrix to zeros and collapses the mesh.
            mat4_determinant(m) != 0.0 ||
                _tds_error("object $(repr(name)) has a singular local coordinate matrix")
            # geometry.applyMatrix4(inverse) on the vertices read so far.
            inverse = mat4_inverse(m)
            @inbounds for i in 1:(length(positions) ÷ 3)
                p = mat4_transform_point(inverse, Vec3(positions[3i - 2], positions[3i - 1],
                                                       positions[3i]))
                positions[3i - 2] = p.x; positions[3i - 1] = p.y; positions[3i] = p.z
            end
            matrix = m
        end
    end
    nv = length(positions) ÷ 3
    for v in face_vertices
        v < nv || _tds_error("object $(repr(name)) has a face on vertex $v of $nv")
    end
    isempty(uvs) || length(uvs) == 2nv ||
        _tds_error("object $(repr(name)) has $(length(uvs) ÷ 2) texture vertices for $nv vertices")
    nfaces = length(face_vertices) ÷ 3
    # Material groups list their faces. three.js assumes each group holds the
    # faces after the previous group's (TDSLoader.js:578); here the faces are
    # reordered so that each group is contiguous, and faces in no group follow.
    order = Int[]
    if isempty(group_faces)
        order = collect(0:(nfaces - 1))
    else
        listed = falses(nfaces)
        for faces in group_faces, f in faces
            push!(order, f)
            listed[f + 1] = true
        end
        for f in 0:(nfaces - 1)
            listed[f + 1] || push!(order, f)
        end
    end
    indices = Vector{Int}(undef, 3 * length(order))
    @inbounds for (k, f) in enumerate(order)
        indices[3k - 2] = face_vertices[3f + 1] + 1
        indices[3k - 1] = face_vertices[3f + 2] + 1
        indices[3k] = face_vertices[3f + 3] + 1
    end
    normals = _mf_threejs_vertex_normals(positions, indices, nv)
    geo = BufferGeometry(positions, normals, uvs, indices, nv, length(order))
    start = 1
    for (k, faces) in enumerate(group_faces)
        add_group!(geo, start, length(faces), k - 1)
        start += length(faces)
    end
    mesh = Mesh(geo, MeshPhongMaterial(); name=name)
    if matrix !== nothing
        position, quaternion, scale = mat4_decompose(matrix)
        mesh.position = position
        mesh.rotation = euler_from_quaternion(quaternion)
        mesh.scale = scale
    end
    return _TDSMeshRecord(mesh, group_names)
end

function _tds_parse(bytes::Vector{UInt8}, base::String)
    top = _tds_chunk_at(bytes, 1, length(bytes))
    top.id in (_TDS_M3DMAGIC, _TDS_MLIBMAGIC, _TDS_CMAGIC) ||
        _tds_error("not a 3DS file (first chunk $(_tds_hex(top.id)))")
    group = Group(; name="")
    materials = Dict{String,MeshPhongMaterial}()
    records = _TDSMeshRecord[]
    while (c = _tds_next(bytes, top)) !== nothing
        c.id == _TDS_MDATA || continue
        while (m = _tds_next(bytes, c)) !== nothing
            if m.id == _TDS_MASTER_SCALE
                s = _tds_f32!(bytes, m, "master scale")
                group.scale = Vec3(s, s, s)
            elseif m.id == _TDS_NAMED_OBJECT
                name = _tds_string!(bytes, m, "object name")
                while (o = _tds_next(bytes, m)) !== nothing
                    o.id == _TDS_N_TRI_OBJECT && push!(records, _tds_mesh(bytes, o, name))
                end
            elseif m.id == _TDS_MAT_ENTRY
                name, material = _tds_material(bytes, m, base)
                materials[name] = material
            end
        end
    end
    # Group materials are looked up by name once every material is known
    # (three.js looks them up while reading the faces and skips names not
    # defined yet, which hands the later groups the wrong materials).
    for r in records
        if !isempty(r.group_names)
            list = MeshPhongMaterial[]
            for g in r.group_names
                haskey(materials, g) ||
                    _tds_error("object $(repr(r.mesh.name)) uses the undefined material $(repr(g))")
                push!(list, materials[g])
            end
            r.mesh.material = length(list) == 1 ? list[1] : list
        end
        # A fresh tree: link directly rather than through `add!`.
        push!(group.children, r.mesh)
        r.mesh.parent = group
    end
    return (group=group, materials=materials)
end

"""
    parse_3ds(bytes, path=""; resource_path=nothing) -> (group = Group, materials = Dict)

Parse Autodesk 3D Studio (`.3ds`) data as three.js `TDSLoader.parse(data, path)`
does. `group` (a [`Group`](@ref) named `""`, scaled by the file's master
scale) holds a [`Mesh`](@ref) per triangle object, named after the object, in
file order; `materials` maps the file's material names to their
[`MeshPhongMaterial`](@ref)s (three.js `TDSLoader.materials`).

A mesh's geometry has the object's vertices and texture coordinates, a 1-based
face index and vertex normals computed as `computeVertexNormals` does. A local
coordinate matrix (`MESH_MATRIX`) becomes the mesh's position, rotation and
scale, and its inverse is applied to the vertices read before it, as in
`TDSLoader`. Each material group becomes a draw group (counted in faces, see
[`add_group!`](@ref)) for the next 0-based material slot; a mesh with one group
gets that material, with several the vector of their materials, and with none
a default `MeshPhongMaterial()`.

Materials take their colour from the diffuse or ambient chunk (the later one,
as in `TDSLoader`), the specular colour, shininess (100 times the
percentage), transparency (`opacity = 1 - transparency`, `transparent` below
1), two-sidedness (`side = :double`), wireframe and additive blending. Colours
are stored as read, as `Color.setRGB` does. Colour, bump, opacity and specular
maps load the named image from `resource_path`, or else `path`, with
[`TextureLoader`](@ref), with the map's UV offset and scale and
`colorspace = :linear` (three.js leaves them at `NoColorSpace`).

Differences from three.js: a material group covers the faces it lists, which
are reordered to be contiguous (three.js assumes that each group continues
where the previous one ended, TDSLoader.js:578, and colours the wrong faces
when the lists interleave); group materials are looked up among all materials
of the file; a mesh without a face list has no triangles; `MAT_WIRE_SIZE` is
not read (WebGL, like Diff3D, draws one-pixel wireframes). Truncated files,
chunk sizes below 6 bytes or beyond their parent, reads past the end of a
chunk, non-finite numbers, face and group indices out of range, a texture
coordinate count that differs from the vertex count, more than one face list
in an object, a singular local matrix, an undefined group material, a missing
or undecodable image and data that is not 3DS raise `ArgumentError` (three.js
logs most of these and returns what it read).
"""
function parse_3ds(bytes::AbstractVector{UInt8}, path::AbstractString="";
                   resource_path::Union{Nothing,AbstractString}=nothing)
    base = resource_path === nothing || isempty(resource_path) ? String(path) :
           String(resource_path)
    return _tds_parse(bytes isa Vector{UInt8} ? bytes : Vector{UInt8}(bytes), base)
end

"""
    load_3ds(path; resource_path=nothing) -> (group = Group, materials = Dict)

Read a `.3ds` file and parse it with [`parse_3ds`](@ref); texture maps are
resolved against `resource_path`, or else the file's directory.
"""
load_3ds(path::AbstractString; resource_path::Union{Nothing,AbstractString}=nothing) =
    parse_3ds(read(path), dirname(path); resource_path=resource_path)

"""
    TDSLoader(path; resource_path=nothing) -> (group = Group, materials = Dict)

Alias for [`load_3ds`](@ref), matching three.js `TDSLoader` naming;
`resource_path` is `TDSLoader.resourcePath`.
"""
TDSLoader(path::AbstractString; kwargs...) = load_3ds(path; kwargs...)

# ========================== MD2 (Quake II models) ==========================
# three.js MD2Loader (examples/jsm/loaders/MD2Loader.js): a little-endian
# header of 17 int32s, texture coordinates, triangles and key frames of
# byte-quantized vertices with an index into the Quake II normal table.

@noinline _md2_error(msg::AbstractString) = throw(ArgumentError("MD2: " * msg))

# The anorms table of MD2Loader.js:10-91, in file order.
const _MD2_NORMALS = (
    (-0.525731, 0.000000, 0.850651), (-0.442863, 0.238856, 0.864188), (-0.295242, 0.000000, 0.955423),
    (-0.309017, 0.500000, 0.809017), (-0.162460, 0.262866, 0.951056), (0.000000, 0.000000, 1.000000),
    (0.000000, 0.850651, 0.525731), (-0.147621, 0.716567, 0.681718), (0.147621, 0.716567, 0.681718),
    (0.000000, 0.525731, 0.850651), (0.309017, 0.500000, 0.809017), (0.525731, 0.000000, 0.850651),
    (0.295242, 0.000000, 0.955423), (0.442863, 0.238856, 0.864188), (0.162460, 0.262866, 0.951056),
    (-0.681718, 0.147621, 0.716567), (-0.809017, 0.309017, 0.500000), (-0.587785, 0.425325, 0.688191),
    (-0.850651, 0.525731, 0.000000), (-0.864188, 0.442863, 0.238856), (-0.716567, 0.681718, 0.147621),
    (-0.688191, 0.587785, 0.425325), (-0.500000, 0.809017, 0.309017), (-0.238856, 0.864188, 0.442863),
    (-0.425325, 0.688191, 0.587785), (-0.716567, 0.681718, -0.147621), (-0.500000, 0.809017, -0.309017),
    (-0.525731, 0.850651, 0.000000), (0.000000, 0.850651, -0.525731), (-0.238856, 0.864188, -0.442863),
    (0.000000, 0.955423, -0.295242), (-0.262866, 0.951056, -0.162460), (0.000000, 1.000000, 0.000000),
    (0.000000, 0.955423, 0.295242), (-0.262866, 0.951056, 0.162460), (0.238856, 0.864188, 0.442863),
    (0.262866, 0.951056, 0.162460), (0.500000, 0.809017, 0.309017), (0.238856, 0.864188, -0.442863),
    (0.262866, 0.951056, -0.162460), (0.500000, 0.809017, -0.309017), (0.850651, 0.525731, 0.000000),
    (0.716567, 0.681718, 0.147621), (0.716567, 0.681718, -0.147621), (0.525731, 0.850651, 0.000000),
    (0.425325, 0.688191, 0.587785), (0.864188, 0.442863, 0.238856), (0.688191, 0.587785, 0.425325),
    (0.809017, 0.309017, 0.500000), (0.681718, 0.147621, 0.716567), (0.587785, 0.425325, 0.688191),
    (0.955423, 0.295242, 0.000000), (1.000000, 0.000000, 0.000000), (0.951056, 0.162460, 0.262866),
    (0.850651, -0.525731, 0.000000), (0.955423, -0.295242, 0.000000), (0.864188, -0.442863, 0.238856),
    (0.951056, -0.162460, 0.262866), (0.809017, -0.309017, 0.500000), (0.681718, -0.147621, 0.716567),
    (0.850651, 0.000000, 0.525731), (0.864188, 0.442863, -0.238856), (0.809017, 0.309017, -0.500000),
    (0.951056, 0.162460, -0.262866), (0.525731, 0.000000, -0.850651), (0.681718, 0.147621, -0.716567),
    (0.681718, -0.147621, -0.716567), (0.850651, 0.000000, -0.525731), (0.809017, -0.309017, -0.500000),
    (0.864188, -0.442863, -0.238856), (0.951056, -0.162460, -0.262866), (0.147621, 0.716567, -0.681718),
    (0.309017, 0.500000, -0.809017), (0.425325, 0.688191, -0.587785), (0.442863, 0.238856, -0.864188),
    (0.587785, 0.425325, -0.688191), (0.688191, 0.587785, -0.425325), (-0.147621, 0.716567, -0.681718),
    (-0.309017, 0.500000, -0.809017), (0.000000, 0.525731, -0.850651), (-0.525731, 0.000000, -0.850651),
    (-0.442863, 0.238856, -0.864188), (-0.295242, 0.000000, -0.955423), (-0.162460, 0.262866, -0.951056),
    (0.000000, 0.000000, -1.000000), (0.295242, 0.000000, -0.955423), (0.162460, 0.262866, -0.951056),
    (-0.442863, -0.238856, -0.864188), (-0.309017, -0.500000, -0.809017), (-0.162460, -0.262866, -0.951056),
    (0.000000, -0.850651, -0.525731), (-0.147621, -0.716567, -0.681718), (0.147621, -0.716567, -0.681718),
    (0.000000, -0.525731, -0.850651), (0.309017, -0.500000, -0.809017), (0.442863, -0.238856, -0.864188),
    (0.162460, -0.262866, -0.951056), (0.238856, -0.864188, -0.442863), (0.500000, -0.809017, -0.309017),
    (0.425325, -0.688191, -0.587785), (0.716567, -0.681718, -0.147621), (0.688191, -0.587785, -0.425325),
    (0.587785, -0.425325, -0.688191), (0.000000, -0.955423, -0.295242), (0.000000, -1.000000, 0.000000),
    (0.262866, -0.951056, -0.162460), (0.000000, -0.850651, 0.525731), (0.000000, -0.955423, 0.295242),
    (0.238856, -0.864188, 0.442863), (0.262866, -0.951056, 0.162460), (0.500000, -0.809017, 0.309017),
    (0.716567, -0.681718, 0.147621), (0.525731, -0.850651, 0.000000), (-0.238856, -0.864188, -0.442863),
    (-0.500000, -0.809017, -0.309017), (-0.262866, -0.951056, -0.162460), (-0.850651, -0.525731, 0.000000),
    (-0.716567, -0.681718, -0.147621), (-0.716567, -0.681718, 0.147621), (-0.525731, -0.850651, 0.000000),
    (-0.500000, -0.809017, 0.309017), (-0.238856, -0.864188, 0.442863), (-0.262866, -0.951056, 0.162460),
    (-0.864188, -0.442863, 0.238856), (-0.809017, -0.309017, 0.500000), (-0.688191, -0.587785, 0.425325),
    (-0.681718, -0.147621, 0.716567), (-0.442863, -0.238856, 0.864188), (-0.587785, -0.425325, 0.688191),
    (-0.309017, -0.500000, 0.809017), (-0.147621, -0.716567, 0.681718), (-0.425325, -0.688191, 0.587785),
    (-0.162460, -0.262866, 0.951056), (0.442863, -0.238856, 0.864188), (0.162460, -0.262866, 0.951056),
    (0.309017, -0.500000, 0.809017), (0.147621, -0.716567, 0.681718), (0.000000, -0.525731, 0.850651),
    (0.425325, -0.688191, 0.587785), (0.587785, -0.425325, 0.688191), (0.688191, -0.587785, 0.425325),
    (-0.955423, 0.295242, 0.000000), (-0.951056, 0.162460, 0.262866), (-1.000000, 0.000000, 0.000000),
    (-0.850651, 0.000000, 0.525731), (-0.955423, -0.295242, 0.000000), (-0.951056, -0.162460, 0.262866),
    (-0.864188, 0.442863, -0.238856), (-0.951056, 0.162460, -0.262866), (-0.809017, 0.309017, -0.500000),
    (-0.864188, -0.442863, -0.238856), (-0.951056, -0.162460, -0.262866), (-0.809017, -0.309017, -0.500000),
    (-0.681718, 0.147621, -0.716567), (-0.681718, -0.147621, -0.716567), (-0.850651, 0.000000, -0.525731),
    (-0.688191, 0.587785, -0.425325), (-0.587785, 0.425325, -0.688191), (-0.425325, 0.688191, -0.587785),
    (-0.425325, -0.688191, -0.587785), (-0.587785, -0.425325, -0.688191), (-0.688191, -0.587785, -0.425325),
)
@inline _md2_i32(b, i) = Int(reinterpret(Int32, UInt32(_rd_le32(b, i))))

# Frames expand to every triangle corner (positions and normals of each
# frame), so their size grows with frames x triangles. Real models use each
# vertex in a few triangles and stay within a small multiple of the file;
# a frame list of a few bytes over a long triangle list would not.
const _MD2_EXPANSION_LIMIT = 64

function _md2_parse(bytes::Vector{UInt8}, material)
    n = length(bytes)
    n >= 68 || _md2_error("file is truncated: the header needs 68 bytes, got $n")
    h = ntuple(i -> _md2_i32(bytes, 4i - 3), 17)
    ident, version, skinwidth, skinheight, framesize, _, num_vertices, num_st,
        num_tris, _, num_frames, _, offset_st, offset_tris, offset_frames, _, offset_end = h
    # MD2Loader.js:198-210 (three.js logs and returns undefined).
    (ident == 844121161 && version == 8) || _md2_error("not an MD2 file (bad ident or version)")
    offset_end == n || _md2_error("corrupted file: offset_end $offset_end is not the file size $n")
    for (label, v) in (("vertex count", num_vertices), ("texture coordinate count", num_st),
                       ("triangle count", num_tris), ("frame count", num_frames))
        v >= 0 || _md2_error("negative $label $v")
    end
    num_frames > 0 || _md2_error("the model has no frames")
    num_st > 0 && !(skinwidth > 0 && skinheight > 0) &&
        _md2_error("skin size $(skinwidth)x$skinheight must be positive")
    framesize == 40 + 4num_vertices ||
        _md2_error("frame size $framesize does not match $num_vertices vertices")
    in_file(offset, count, stride) =
        offset >= 68 && Int128(offset) + Int128(count) * stride <= n
    in_file(offset_st, num_st, 4) || _md2_error("texture coordinates lie outside the file")
    in_file(offset_tris, num_tris, 12) || _md2_error("triangles lie outside the file")
    in_file(offset_frames, num_frames, framesize) || _md2_error("frames lie outside the file")
    widemul(9num_tris, num_frames) <= _MD2_EXPANSION_LIMIT * Int128(n) + 4096 ||
        _md2_error("$num_frames frames of $num_tris triangles exceed the size the file can hold")
    # uvs (MD2Loader.js:220)
    st = Vector{Float64}(undef, 2num_st)
    @inbounds for i in 1:num_st
        p = offset_st + 4(i - 1) + 1
        s = Int(reinterpret(Int16, _rd_le16(bytes, p)))
        t = Int(reinterpret(Int16, _rd_le16(bytes, p + 2)))
        st[2i - 1] = s / skinwidth
        st[2i] = 1 - (t / skinheight)
    end
    # triangles (MD2Loader.js:238)
    corners = 3num_tris
    vertex_index = Vector{Int}(undef, corners)
    uv_index = Vector{Int}(undef, corners)
    @inbounds for i in 1:num_tris, k in 1:3
        p = offset_tris + 12(i - 1) + 2(k - 1) + 1
        v = Int(_rd_le16(bytes, p))
        u = Int(_rd_le16(bytes, p + 6))
        v < num_vertices || _md2_error("triangle $i uses vertex $v of $num_vertices")
        u < num_st || _md2_error("triangle $i uses texture coordinate $u of $num_st")
        vertex_index[3(i - 1) + k] = v
        uv_index[3(i - 1) + k] = u
    end
    # frames (MD2Loader.js:264): scale, translation, a 16-byte name, then x,
    # y, z bytes and a normal index per vertex, converted to Y-up.
    names = Vector{String}(undef, num_frames)
    frame_positions = Vector{Vector{Float64}}(undef, num_frames)
    frame_normals = Vector{Vector{Float64}}(undef, num_frames)
    vertex = Vector{Float64}(undef, 3num_vertices)
    normal = Vector{Float64}(undef, 3num_vertices)
    for f in 1:num_frames
        p = offset_frames + framesize * (f - 1) + 1
        sx = Float64(_rd_f32(bytes, p)); sy = Float64(_rd_f32(bytes, p + 4))
        sz = Float64(_rd_f32(bytes, p + 8))
        tx = Float64(_rd_f32(bytes, p + 12)); ty = Float64(_rd_f32(bytes, p + 16))
        tz = Float64(_rd_f32(bytes, p + 20))
        (isfinite(sx) && isfinite(sy) && isfinite(sz) && isfinite(tx) && isfinite(ty) &&
         isfinite(tz)) || _md2_error("frame $f has a non-finite scale or translation")
        len = 0
        while len < 16 && bytes[p + 24 + len] != 0x00
            len += 1
        end
        names[f] = String(map(Char, @view bytes[(p + 24):(p + 23 + len)]))
        q = p + 40
        @inbounds for j in 1:num_vertices
            x = bytes[q] * sx + tx
            y = bytes[q + 1] * sy + ty
            z = bytes[q + 2] * sz + tz
            ni = Int(bytes[q + 3])
            ni < length(_MD2_NORMALS) ||
                _md2_error("frame $f vertex $j has normal index $ni of $(length(_MD2_NORMALS))")
            nrm = _MD2_NORMALS[ni + 1]
            vertex[3j - 2] = x; vertex[3j - 1] = z; vertex[3j] = y
            normal[3j - 2] = nrm[1]; normal[3j - 1] = nrm[3]; normal[3j] = nrm[2]
            q += 4
        end
        all(isfinite, vertex) || _md2_error("frame $f has non-finite vertices")
        pos = Vector{Float64}(undef, 3corners)
        nor = Vector{Float64}(undef, 3corners)
        @inbounds for c in 1:corners
            v = vertex_index[c]
            for k in 1:3
                pos[3c - 3 + k] = vertex[3v + k]
                nor[3c - 3 + k] = normal[3v + k]
            end
        end
        frame_positions[f] = pos
        frame_normals[f] = nor
    end
    uvs = Vector{Float64}(undef, 2corners)
    @inbounds for c in 1:corners
        u = uv_index[c]
        uvs[2c - 1] = st[2u + 1]
        uvs[2c] = st[2u + 2]
    end
    # Frame 0 is the static pose; each frame is a morph target, stored as its
    # difference from frame 0 because Diff3D morph targets are relative
    # (three.js keeps absolute targets with morphTargetsRelative = false,
    # which gives the same pose for every set of influences).
    base_positions = copy(frame_positions[1])
    base_normals = copy(frame_normals[1])
    geo = BufferGeometry(base_positions, base_normals, uvs, collect(1:corners),
                         corners, num_tris)
    for f in 1:num_frames
        dp = frame_positions[f]
        dn = frame_normals[f]
        @inbounds for i in eachindex(dp)
            dp[i] -= base_positions[i]
            dn[i] -= base_normals[i]
        end
        set_attribute!(geo, Symbol("morphPosition", f - 1), dp, 3)
        set_attribute!(geo, Symbol("morphNormal", f - 1), dn, 3)
    end
    mesh = Mesh(geo, material; name="", morph_target_influences=zeros(num_frames),
                morph_target_names=names)
    # AnimationClip.CreateClipsFromMorphTargetSequences(frames, 10, false)
    animations = clips_from_morph_target_sequences(mesh, 10)
    return (geometry=geo, mesh=mesh, animations=animations)
end

"""
    parse_md2(bytes; material=MeshBasicMaterial())
        -> (geometry = BufferGeometry, mesh = Mesh, animations = Vector{AnimationClip})

Parse a Quake II model (`.md2`) as three.js `MD2Loader.parse` does. The
geometry has a vertex for every triangle corner (index `1:3n`) with the
positions, normals (from the Quake II normal table) and texture coordinates
(`s / skinwidth`, `1 - t / skinheight`) of the first frame, converted to Y-up.
Every frame is a morph target (`morphPosition<k>` and `morphNormal<k>`) named
by the frame name, stored as its difference from the first frame because
Diff3D morph targets are relative (three.js stores absolute targets with
`morphTargetsRelative = false`; both give the same pose). `mesh` is a
[`Mesh`](@ref) of the geometry with `material`, the frame names as
`morph_target_names` and zero influences; `animations` are the clips of
`clips_from_morph_target_sequences(mesh, 10)` (three.js `geometry.animations`,
made by `AnimationClip.CreateClipsFromMorphTargetSequences` at 10 frames per
second), whose tracks drive `mesh`.

Differences from three.js: values keep full precision (three.js stores 32-bit
floats). A header that does not identify MD2 version 8, an `offset_end` other
than the file size, negative counts, a frame size other than `40 + 4n` for `n`
vertices, sections outside the file, a model without frames, a non-positive
skin size, vertex, texture coordinate or normal indices out of range,
non-finite frame data, and frames too small for the expanded morph targets
they describe raise `ArgumentError` (three.js logs some of these and returns
`undefined`, and reads past its arrays on the others).
"""
parse_md2(bytes::AbstractVector{UInt8}; material=MeshBasicMaterial()) =
    _md2_parse(bytes isa Vector{UInt8} ? bytes : Vector{UInt8}(bytes), material)

"""
    load_md2(path; material=MeshBasicMaterial())
        -> (geometry = BufferGeometry, mesh = Mesh, animations = Vector{AnimationClip})

Read an `.md2` file and parse it with [`parse_md2`](@ref).
"""
load_md2(path::AbstractString; kwargs...) = parse_md2(read(path); kwargs...)

"""
    MD2Loader(path; material=MeshBasicMaterial())
        -> (geometry = BufferGeometry, mesh = Mesh, animations = Vector{AnimationClip})

Alias for [`load_md2`](@ref), matching three.js `MD2Loader` naming.
"""
MD2Loader(path::AbstractString; kwargs...) = load_md2(path; kwargs...)

# ========================== MDD (point cache) ==========================
# three.js MDDLoader (examples/jsm/loaders/MDDLoader.js): big-endian frame and
# point counts, one time per frame, then the absolute point positions of every
# frame.

@noinline _mdd_error(msg::AbstractString) = throw(ArgumentError("MDD: " * msg))

@inline _mdd_f32(b, i) = Float64(reinterpret(Float32, UInt32(_rd_be32(b, i))))

# The clip's weights hold the frame count squared (MDDLoader.js:51). Frames
# that carry points spend 12 bytes per point, so the weights stay within a
# multiple of the file; the floor admits thousands of frames of a few points.
const _MDD_WEIGHTS_PER_BYTE = 16
const _MDD_WEIGHT_FLOOR = 1 << 24

function _mdd_read(bytes::AbstractVector{UInt8})
    n = length(bytes)
    n >= 8 || _mdd_error("file is truncated: the header needs 8 bytes, got $n")
    frames = _rd_be32(bytes, 1)
    points = _rd_be32(bytes, 5)
    Int128(8) + 4Int128(frames) + 12Int128(frames) * points <= n ||
        _mdd_error("$frames frames of $points points need more data than the file holds")
    frames > 0 || _mdd_error("the file has no frames")
    widemul(frames, frames) <= max(_MDD_WEIGHT_FLOOR, _MDD_WEIGHTS_PER_BYTE * Int128(n)) ||
        _mdd_error("$frames frames need more morph weights than the file can hold")
    times = Vector{Float64}(undef, frames)
    @inbounds for i in 1:frames
        times[i] = _mdd_f32(bytes, 4i + 5)
        isfinite(times[i]) && (i == 1 || times[i] > times[i - 1]) ||
            _mdd_error("frame times must be finite and strictly increasing (frame $i)")
    end
    targets = Vector{Vector{Float64}}(undef, frames)
    p = 9 + 4frames
    for f in 1:frames
        t = Vector{Float64}(undef, 3points)
        @inbounds for k in 1:3points
            t[k] = _mdd_f32(bytes, p)
            p += 4
        end
        all(isfinite, t) || _mdd_error("frame $f has non-finite positions")
        targets[f] = t
    end
    return targets, times
end

"""
    parse_mdd(bytes) -> (morph_targets = Vector{Vector{Float64}}, times = Vector{Float64})
    parse_mdd(bytes, mesh) -> (morph_targets = Vector{Vector{Float64}}, clip = AnimationClip)

Parse an MDD point cache as three.js `MDDLoader.parse` does: `morph_targets[f]`
holds the absolute `x, y, z` positions of every point in frame `f` (three.js
attribute `morph_<f-1>`) and `times[f]` its time.

Given a `mesh` whose geometry has one vertex per point and no morph targets,
the frames become its morph targets `morph_0`, `morph_1`, ... with zero
influences (stored relative to the geometry's positions, which for influences
summing to one gives the absolute frame positions, as three.js's absolute
targets do), and `clip` is three.js's clip `"default"` of duration
`times[end]`: one [`MorphWeightsKeyframeTrack`](@ref) on `mesh` whose key `f`
weighs frame `f` with 1 and the others with 0.

Differences from three.js: values keep full precision (three.js stores 32-bit
floats). Data shorter than its counts, a file without frames, non-finite
positions, frame times that are not finite and strictly increasing (as Diff3D
keyframe times must be; three.js does not check them), a vertex count other
than the point count, a mesh
that already has morph targets, and frame counts whose frames x frames
weights would outgrow the file raise `ArgumentError`.
"""
function parse_mdd(bytes::AbstractVector{UInt8})
    targets, times = _mdd_read(bytes)
    return (morph_targets=targets, times=times)
end

function parse_mdd(bytes::AbstractVector{UInt8}, mesh::Mesh)
    targets, times = _mdd_read(bytes)
    geo = mesh.geometry
    geo isa BufferGeometry || _mdd_error("the mesh geometry must be a BufferGeometry")
    points = length(targets[1]) ÷ 3
    geo.n_vertices == points ||
        _mdd_error("the mesh has $(geo.n_vertices) vertices for $points points")
    length(geo.positions) >= 3points || _mdd_error("the mesh positions do not cover its vertices")
    any(name -> startswith(String(name), "morphPosition"), keys(geo.attributes)) &&
        _mdd_error("the mesh geometry already has morph targets")
    frames = length(times)
    weights = Vector{Vector{Float64}}(undef, frames)
    for f in 1:frames
        w = zeros(frames)
        w[f] = 1.0
        weights[f] = w
    end
    track = MorphWeightsKeyframeTrack(mesh, "morphTargetInfluences", times, weights)
    base = @view geo.positions[1:3points]
    for f in 1:frames
        set_attribute!(geo, Symbol("morphPosition", f - 1), targets[f] .- base, 3)
    end
    mesh.morph_target_names = ["morph_$(f - 1)" for f in 1:frames]
    mesh.morph_target_influences = zeros(frames)
    return (morph_targets=targets, clip=AnimationClip("default", times[end], [track]))
end

"""
    load_mdd(path) -> (morph_targets, times)
    load_mdd(path, mesh) -> (morph_targets, clip)

Read an `.mdd` file and parse it with [`parse_mdd`](@ref).
"""
load_mdd(path::AbstractString) = parse_mdd(read(path))
load_mdd(path::AbstractString, mesh::Mesh) = parse_mdd(read(path), mesh)

"""
    MDDLoader(path) -> (morph_targets, times)
    MDDLoader(path, mesh) -> (morph_targets, clip)

Alias for [`load_mdd`](@ref), matching three.js `MDDLoader` naming.
"""
MDDLoader(path::AbstractString) = load_mdd(path)
MDDLoader(path::AbstractString, mesh::Mesh) = load_mdd(path, mesh)
