# --------------------------------------------------------------------------
# Mesh and motion loaders ported from three.js r186 examples/jsm/loaders:
# BVHLoader.js (motion capture), TDSLoader.js (3D Studio), MD2Loader.js and
# MDDLoader.js (morph animation), PDBLoader.js (molecules), VOXLoader.js
# (MagicaVoxel), AMFLoader.js (additive manufacturing) and GCodeLoader.js.
# --------------------------------------------------------------------------

# ========================== Shared text scanning ==========================
# The text loaders split and trim as JavaScript does (`split(/\s+/)`,
# `trim()`), with the whitespace classes, `parseFloat`, `parseInt` and
# `Number` scanners of loaders_formats.jl (`_js_space_len`, `_js_trim_range`,
# `_js_next_token`, `_js_parse_float`, `_js_parse_int`, `_js_number`).

# `\r` and `\n` end lines (BVHLoader.js:465 splits at /[\r\n]+/).
@inline _mf_is_eol(c::UInt8) = c == 0x0a || c == 0x0d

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
    text::String
    bytes::Base.CodeUnits{UInt8,String}
    pos::Int
    line::Int    # number of the line last returned, for messages
end

# Next non-empty line with surrounding whitespace removed (BVHLoader.js:454
# nextLine: lines are split at runs of \r and \n and trimmed as
# String.prototype.trim does).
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
        first, last = _js_trim_range(b, first, last)
        if first <= last
            r.pos = p
            return first, last
        end
    end
    r.pos = p
    _bvh_error("the file ends before $what")
end

# parseFloat of a token (BVHLoader.js:305, :240): its longest numeric prefix,
# so "1.5abc" is 1.5; NaN and the infinities would corrupt the skeleton or
# the clip.
function _bvh_float(r::_BVHReader, first::Int, last::Int, what::String)
    value = _js_parse_float(r.text, first, last)
    isfinite(value) && return value
    _bvh_error("line $(r.line): $what $(repr(_mf_token_string(r.bytes, first, last))) " *
               (isnan(value) ? "is not a number" : "is not finite"))
end

# parseInt of a token without a radix (BVHLoader.js:145, :331): a sign and the
# leading decimal digits (hexadecimal after 0x), NaN without digits.
_bvh_int(r::_BVHReader, first::Int, last::Int) =
    _js_parse_int(r.text, first, last; auto_hex=true)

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
        t1f, t1l = _js_next_token(b, f, l)
        t2f, t2l = _js_next_token(b, t1l + 1, l)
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
        tf, tl = _js_next_token(b, f, l)
        _mf_token_is(b, tf, tl, "OFFSET") ||
            _bvh_error("line $(r.line): expected OFFSET, got $(repr(_mf_token_string(b, tf, tl)))")
        xyz = zeros(3)
        for k in 1:3
            tf, tl = _js_next_token(b, tl + 1, l)
            tf != 0 || _bvh_error("line $(r.line): OFFSET needs three values")
            xyz[k] = _bvh_float(r, tf, tl, "OFFSET value")
        end
        _js_next_token(b, tl + 1, l)[1] == 0 ||
            _bvh_error("line $(r.line): OFFSET needs three values")
        push!(h.offsets, Vec3(xyz[1], xyz[2], xyz[3]))
        push!(h.channel_first, length(h.channels) + 1)
        if is_end
            push!(h.channel_count, 0)
        else
            f, l = _bvh_next_line!(r, "CHANNELS")
            tf, tl = _js_next_token(b, f, l)
            _mf_token_is(b, tf, tl, "CHANNELS") ||
                _bvh_error("line $(r.line): expected CHANNELS, got $(repr(_mf_token_string(b, tf, tl)))")
            tf, tl = _js_next_token(b, tl + 1, l)
            value = tf == 0 ? NaN : _bvh_int(r, tf, tl)
            isnan(value) && _bvh_error("line $(r.line): CHANNELS needs a channel count")
            # tokens.splice(2, n) takes at most n names; a list of another
            # length is corrupt (three.js drops or misreads values).
            count = value <= 0 ? 0 : value > length(b) ? length(b) + 1 : Int(value)
            listed = 0
            while true
                tf, tl = _js_next_token(b, tl + 1, l)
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
    # "Frames: n" (BVHLoader.js:144 reads parseInt of the second token and
    # ignores the rest of the line). The labels are checked, ignoring case, so
    # that a missing line cannot shift every frame by one.
    f, l = _bvh_next_line!(r, "the frame count")
    t1f, t1l = _js_next_token(b, f, l)
    t2f, t2l = _js_next_token(b, t1l + 1, l)
    (_mf_token_is(b, t1f, t1l, "FRAMES:"; fold=true) && t2f != 0) ||
        _bvh_error("line $(r.line): expected \"Frames: <count>\"")
    value = _bvh_int(r, t2f, t2l)
    isnan(value) && _bvh_error("line $(r.line): failed to read the number of frames")
    # A negative count reads no frames (the frame loop does not run); a count
    # beyond the file size is rejected below.
    nframes = value <= 0 ? 0 : value > length(b) ? length(b) + 1 : Int(value)
    # "Frame Time: t" (BVHLoader.js:155 reads parseFloat of the third token).
    f, l = _bvh_next_line!(r, "the frame time")
    t1f, t1l = _js_next_token(b, f, l)
    t2f, t2l = _js_next_token(b, t1l + 1, l)
    t3f, t3l = t2f == 0 ? (0, -1) : _js_next_token(b, t2l + 1, l)
    (_mf_token_is(b, t1f, t1l, "FRAME"; fold=true) && t2f != 0 &&
     _mf_token_is(b, t2f, t2l, "TIME:"; fold=true) && t3f != 0) ||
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
                tf, tl = _js_next_token(b, p, l)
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
        (isempty(channels) || _js_next_token(b, p, l)[1] == 0) ||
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
joint it was read for also when joint names repeat. Numbers are read as
three.js reads them: tokens split at JavaScript whitespace (Unicode spaces
included), values with `parseFloat` (the longest numeric prefix, so `1.5abc`
is 1.5) and counts with `parseInt` (`3.5` is 3, `0x3` is 3). Malformed text —
missing keywords or braces, a `Frames:` or `Frame Time:` line without its
label (compared ignoring case; three.js does not look at the labels), an
OFFSET without three numbers, unknown channel names, a channel count that
disagrees with the list, frame lines with too few or too many values, more
than one root, joints nested over 1024 levels deep, a frame count larger than
the data, a frame time that is not positive for two or more frames (three.js
gives every key time 0, which `KeyframeTrack` rejects) and non-finite numbers —
raises `ArgumentError` where three.js logs a message and reads on.
"""
function parse_bvh(text::AbstractString; animate_bone_positions::Bool=true,
                   animate_bone_rotations::Bool=true)
    s = String(text)
    r = _BVHReader(s, codeunits(s), 1, 0)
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

# readColor (TDSLoader.js:637): the first sub-chunk; 24-bit colours are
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

# readPercentage (TDSLoader.js:679): an integer percent or a float fraction;
# another chunk reads as 0.
function _tds_percentage(bytes::Vector{UInt8}, c::_TDSChunk)
    sub = _tds_next(bytes, c)
    sub === nothing && _tds_error("percentage chunk $(_tds_hex(c.id)) holds no value")
    sub.id == _TDS_INT_PERCENTAGE && return _tds_i16!(bytes, sub, "percentage") / 100
    sub.id == _TDS_FLOAT_PERCENTAGE && return _tds_f32!(bytes, sub, "percentage")
    return 0.0
end

# readMap (TDSLoader.js:553): MAT_MAPNAME loads the image into a new texture;
# the offset and scale chunks after it set that texture's UV offset and repeat.
function _tds_map(bytes::Vector{UInt8}, c::_TDSChunk, base::String,
                  missing::Union{Nothing,_MissingTextures}, slot::Symbol)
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
    # missing_textures=:skip: TextureLoader fails and the texture stays empty.
    file = isempty(base) ? String(name) : joinpath(base, name)
    if missing !== nothing && !isfile(file)
        _record_missing_texture!(missing, slot, name, file)
        return nothing
    end
    # TextureLoader leaves colorSpace at NoColorSpace: texels are used as stored.
    return _mf_load_texture(base, name, "3DS"; colorspace=:linear,
                            offset=Vec2(ou, ov), repeat=Vec2(ru, rv))
end

# readMaterialEntry (TDSLoader.js:258): a MeshPhongMaterial per MAT_ENTRY.
function _tds_material(bytes::Vector{UInt8}, c::_TDSChunk, base::String,
                       missing::Union{Nothing,_MissingTextures})
    name = ""
    kw = Dict{Symbol,Any}()
    # The later map chunk of a slot wins, an empty (skipped) one included.
    function set_map!(slot, sub)
        tex = _tds_map(bytes, sub, base, missing, slot)
        tex === nothing ? delete!(kw, slot) : (kw[slot] = tex)
    end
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
            # Both set `color` (TDSLoader.js:291-304); the later chunk wins.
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
            set_map!(:map, sub)
        elseif id == _TDS_MAT_BUMPMAP
            set_map!(:bump_map, sub)
        elseif id == _TDS_MAT_OPACMAP
            set_map!(:alpha_map, sub)
        elseif id == _TDS_MAT_SPECMAP
            set_map!(:specular_map, sub)
        end
    end
    kw[:name] = name                          # material.name (TDSLoader.js:267)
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

# MESH_MATRIX (TDSLoader.js:416-460): the twelve floats placed in the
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

# readMesh (TDSLoader.js:360) and readFaceArray (TDSLoader.js:484).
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
    # faces after the previous group's (TDSLoader.js:518); here the faces are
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

function _tds_parse(bytes::Vector{UInt8}, base::String,
                    missing::Union{Nothing,_MissingTextures}=nothing)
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
                name, material = _tds_material(bytes, m, base, missing)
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
    parse_3ds(bytes, path=""; resource_path=nothing, missing_textures=:error,
              missing_texture_report=nothing) -> (group = Group, materials = Dict)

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
where the previous one ended, TDSLoader.js:518, and colours the wrong faces
when the lists interleave); group materials are looked up among all materials
of the file; a mesh without a face list has no triangles; `MAT_WIRE_SIZE` is
not read (WebGL, like Diff3D, draws one-pixel wireframes). Truncated files,
chunk sizes below 6 bytes or beyond their parent, reads past the end of a
chunk, non-finite numbers, face and group indices out of range, a texture
coordinate count that differs from the vertex count, more than one face list
in an object, a singular local matrix, an undefined group material, a missing
or undecodable image and data that is not 3DS raise `ArgumentError` (three.js
logs most of these and returns what it read).

With `missing_textures=:skip` a map whose image file does not exist leaves
that material slot empty, as three.js ends up with a texture whose image
failed to load, and is recorded as a [`MissingTexture`](@ref) appended to
`missing_texture_report` (a `Vector{MissingTexture}`, when given; the result
keeps its two fields). The default `:error` raises the `ArgumentError`
above; any other value raises one too.
"""
function parse_3ds(bytes::AbstractVector{UInt8}, path::AbstractString="";
                   resource_path::Union{Nothing,AbstractString}=nothing, missing_textures=:error,
                   missing_texture_report::Union{Nothing,Vector{MissingTexture}}=nothing)
    missing = _missing_textures_context(missing_textures, missing_texture_report)
    base = resource_path === nothing || isempty(resource_path) ? String(path) :
           String(resource_path)
    return _tds_parse(bytes isa Vector{UInt8} ? bytes : Vector{UInt8}(bytes), base, missing)
end

"""
    load_3ds(path; resource_path=nothing, missing_textures=:error,
             missing_texture_report=nothing) -> (group = Group, materials = Dict)

Read a `.3ds` file and parse it with [`parse_3ds`](@ref); texture maps are
resolved against `resource_path`, or else the file's directory. The missing
texture keywords are those of `parse_3ds`.
"""
load_3ds(path::AbstractString; resource_path::Union{Nothing,AbstractString}=nothing,
         missing_textures=:error, missing_texture_report::Union{Nothing,Vector{MissingTexture}}=nothing) =
    parse_3ds(read(path), dirname(path); resource_path=resource_path, missing_textures=missing_textures,
              missing_texture_report=missing_texture_report)

"""
    TDSLoader(path; resource_path=nothing, kwargs...) -> (group = Group, materials = Dict)

Alias for [`load_3ds`](@ref) (taking its keywords), matching three.js `TDSLoader` naming;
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
    # MD2Loader.js:194-204 (three.js logs and returns undefined).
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

# The clip's weights hold the frame count squared (MDDLoader.js:100). Frames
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

# ========================== JavaScript number parsing ==========================

# JavaScript Number(s[first:last]) (ECMA-262 StringToNumber), as a typed
# array or Color applies it to AMFLoader's textContent strings: surrounding
# whitespace is ignored, an empty string is 0, and 0x / 0o / 0b integer
# literals are read; anything else that is not a decimal literal is NaN.
function _mf_js_to_number(s::String, first::Int, last::Int)
    b = codeunits(s)
    f, l = _js_trim_range(b, first, last)
    f > l && return 0.0
    if l - f >= 2 && b[f] == UInt8('0')
        x = b[f + 1] | 0x20
        base = x == UInt8('x') ? 16 : x == UInt8('o') ? 8 : x == UInt8('b') ? 2 : 0
        if base != 0
            value = 0.0
            @inbounds for p in (f + 2):l
                c = b[p]
                d = UInt8('0') <= c <= UInt8('9') ? Int(c - UInt8('0')) :
                    UInt8('a') <= (c | 0x20) <= UInt8('f') ? Int((c | 0x20) - UInt8('a')) + 10 : 99
                d < base || return NaN
                value = value * base + d
            end
            return value
        end
    end
    return _js_number(s, f, l)
end

# ========================== PDB (Protein Data Bank) ==========================
# three.js PDBLoader (examples/jsm/loaders/PDBLoader.js): the fixed-column
# ATOM, HETATM and CONECT records of a text split at "\n".

@noinline _pdb_error(msg::AbstractString) = throw(ArgumentError("PDB: " * msg))

# CPK colours of PDBLoader.js:217 for the symbols a two-column element field
# can hold (its three-letter entries "uut" ... "uuo" can never match).
const _PDB_CPK = (
    ("h", 255, 255, 255), ("he", 217, 255, 255), ("li", 204, 128, 255),
    ("be", 194, 255, 0), ("b", 255, 181, 181), ("c", 144, 144, 144), ("n", 48, 80, 248),
    ("o", 255, 13, 13), ("f", 144, 224, 80), ("ne", 179, 227, 245), ("na", 171, 92, 242),
    ("mg", 138, 255, 0), ("al", 191, 166, 166), ("si", 240, 200, 160), ("p", 255, 128, 0),
    ("s", 255, 255, 48), ("cl", 31, 240, 31), ("ar", 128, 209, 227), ("k", 143, 64, 212),
    ("ca", 61, 255, 0), ("sc", 230, 230, 230), ("ti", 191, 194, 199), ("v", 166, 166, 171),
    ("cr", 138, 153, 199), ("mn", 156, 122, 199), ("fe", 224, 102, 51),
    ("co", 240, 144, 160), ("ni", 80, 208, 80), ("cu", 200, 128, 51),
    ("zn", 125, 128, 176), ("ga", 194, 143, 143), ("ge", 102, 143, 143),
    ("as", 189, 128, 227), ("se", 255, 161, 0), ("br", 166, 41, 41), ("kr", 92, 184, 209),
    ("rb", 112, 46, 176), ("sr", 0, 255, 0), ("y", 148, 255, 255), ("zr", 148, 224, 224),
    ("nb", 115, 194, 201), ("mo", 84, 181, 181), ("tc", 59, 158, 158),
    ("ru", 36, 143, 143), ("rh", 10, 125, 140), ("pd", 0, 105, 133), ("ag", 192, 192, 192),
    ("cd", 255, 217, 143), ("in", 166, 117, 115), ("sn", 102, 128, 128),
    ("sb", 158, 99, 181), ("te", 212, 122, 0), ("i", 148, 0, 148), ("xe", 66, 158, 176),
    ("cs", 87, 23, 143), ("ba", 0, 201, 0), ("la", 112, 212, 255), ("ce", 255, 255, 199),
    ("pr", 217, 255, 199), ("nd", 199, 255, 199), ("pm", 163, 255, 199),
    ("sm", 143, 255, 199), ("eu", 97, 255, 199), ("gd", 69, 255, 199),
    ("tb", 48, 255, 199), ("dy", 31, 255, 199), ("ho", 0, 255, 156), ("er", 0, 230, 117),
    ("tm", 0, 212, 82), ("yb", 0, 191, 56), ("lu", 0, 171, 36), ("hf", 77, 194, 255),
    ("ta", 77, 166, 255), ("w", 33, 148, 214), ("re", 38, 125, 171), ("os", 38, 102, 150),
    ("ir", 23, 84, 135), ("pt", 208, 208, 224), ("au", 255, 209, 35),
    ("hg", 184, 184, 208), ("tl", 166, 84, 77), ("pb", 87, 89, 97), ("bi", 158, 79, 181),
    ("po", 171, 92, 0), ("at", 117, 79, 69), ("rn", 66, 130, 150), ("fr", 66, 0, 102),
    ("ra", 0, 125, 0), ("ac", 112, 171, 250), ("th", 0, 186, 255), ("pa", 0, 161, 255),
    ("u", 0, 143, 255), ("np", 0, 128, 255), ("pu", 0, 107, 255), ("am", 84, 92, 242),
    ("cm", 120, 92, 227), ("bk", 138, 79, 227), ("cf", 161, 54, 212), ("es", 179, 31, 212),
    ("fm", 179, 31, 186), ("md", 179, 13, 166), ("no", 189, 13, 135), ("lr", 199, 0, 102),
    ("rf", 204, 0, 89), ("db", 209, 0, 79), ("sg", 217, 0, 69), ("bh", 224, 0, 56),
    ("hs", 230, 0, 46), ("mt", 235, 0, 38), ("ds", 235, 0, 38), ("rg", 235, 0, 38),
    ("cn", 235, 0, 38))

@inline _pdb_key(a::UInt8) = Int(a)
@inline _pdb_key(a::UInt8, b::UInt8) = (Int(a) << 8) | Int(b) | (1 << 16)

# Lowercase symbol bytes -> (CPK colour, label capitalized as PDBLoader.js:101).
const _PDB_ELEMENTS = Dict{Int,Tuple{NTuple{3,Int},String}}(
    _pdb_key(codeunits(e)...) => ((r, g, b), uppercasefirst(e)) for (e, r, g, b) in _PDB_CPK)

# Byte range of JavaScript line.slice(a, b) for the line bytes[first:last].
# Byte range of JavaScript line.slice(a, b) for the line text[first:last]:
# a and b count UTF-16 code units, which are bytes on an ASCII line.
function _pdb_slice(text::String, first::Int, last::Int, ascii::Bool, a::Int, b::Int)
    ascii && return first + a, min(first + b - 1, last)
    p, units = first, 0
    f = last + 1
    while p <= last
        units >= a && f > last && (f = p)
        units >= b && return f, p - 1
        c = text[p]          # valid UTF-8: TextDecoder replaced malformed bytes
        units += UInt32(c) >= 0x10000 ? 2 : 1
        p = nextind(text, p)
    end
    return (units >= a && f > last ? p : f), last
end

# Trimmed, lowercased element symbol of columns [a + 1, a + 2] as a key; -1
# when the columns are blank.
function _pdb_element_key(text::String, first::Int, last::Int, ascii::Bool, a::Int)
    bytes = codeunits(text)
    f, l = _js_trim_range(bytes, _pdb_slice(text, first, last, ascii, a, a + 2)...)
    f > l && return -1
    lower(c) = UInt8('A') <= c <= UInt8('Z') ? c | 0x20 : c
    return f == l ? _pdb_key(lower(bytes[f])) : _pdb_key(lower(bytes[f]), lower(bytes[l]))
end

@inline function _pdb_starts_with(bytes::AbstractVector{UInt8}, first::Int, last::Int,
                                  word::String)
    last - first + 1 >= ncodeunits(word) || return false
    @inbounds for k in 1:ncodeunits(word)
        bytes[first + k - 1] == codeunit(word, k) || return false
    end
    return true
end

const _PDBAtom = NamedTuple{(:position, :color, :label),Tuple{Vec3{Float64},NTuple{3,Int},String}}

@inline function _pdb_ascii(bytes::AbstractVector{UInt8}, first::Int, last::Int)
    @inbounds for p in first:last
        bytes[p] < 0x80 || return false
    end
    return true
end

function _pdb_parse(text::String)
    # FileLoader decodes the file with TextDecoder, which replaces malformed UTF-8.
    isvalid(text) || (text = _utf8_replace_invalid(text))
    bytes = codeunits(text)
    atoms = _PDBAtom[]
    # _atomMap: parseInt(serial) - 1 -> its last ATOM/HETATM record. Keys are
    # JavaScript numbers, NaN included (a record without a serial).
    serial_atom = Dict{Float64,Int}()
    bonds = Tuple{Float64,Float64}[]        # bonded serials - 1, in first-listed order
    listed = Set{Tuple{Float64,Float64}}()
    n = length(bytes)
    first = 1
    line = 0
    while true
        nl = first <= n ? findnext(==(0x0a), bytes, first) : nothing
        last = nl === nothing ? n : nl - 1
        line += 1
        if _pdb_starts_with(bytes, first, last, "ATOM") ||
           _pdb_starts_with(bytes, first, last, "HETATM")
            # Coordinates are the 8-column fields 31-38, 39-46 and 47-54, read
            # with parseFloat (its longest numeric prefix).
            ascii = _pdb_ascii(bytes, first, last)
            x = _js_parse_float(text, _pdb_slice(text, first, last, ascii, 30, 38)...)
            y = _js_parse_float(text, _pdb_slice(text, first, last, ascii, 38, 46)...)
            z = _js_parse_float(text, _pdb_slice(text, first, last, ascii, 46, 54)...)
            isfinite(x) && isfinite(y) && isfinite(z) ||
                _pdb_error("line $line: the coordinates in columns 31-54 are not finite numbers")
            key = _pdb_element_key(text, first, last, ascii, 76)
            key == -1 && (key = _pdb_element_key(text, first, last, ascii, 12))
            element = get(_PDB_ELEMENTS, key, nothing)
            element === nothing &&
                _pdb_error("line $line: no known element symbol in columns 77-78 or 13-14")
            push!(atoms, (position=Vec3(x, y, z), color=element[1], label=element[2]))
            serial = _js_parse_int(text, _pdb_slice(text, first, last, ascii, 6, 11)...; auto_hex=true)
            serial_atom[serial - 1] = length(atoms)
        elseif _pdb_starts_with(bytes, first, last, "CONECT")
            ascii = _pdb_ascii(bytes, first, last)
            s = _js_parse_int(text, _pdb_slice(text, first, last, ascii, 6, 11)...; auto_hex=true)
            for a in (11, 16, 21, 26)
                e = _js_parse_int(text, _pdb_slice(text, first, last, ascii, a, a + 5)...; auto_hex=true)
                (isnan(e) || e == 0) && continue    # if ( eatom ): blank or zero lists no bond
                # hash(s, e) = 's' + Math.min(s, e) + 'e' + Math.max(s, e)
                key = isnan(s) ? (NaN, NaN) : (min(s, e), max(s, e))
                key in listed && continue
                push!(listed, key)
                push!(bonds, (s - 1, e - 1))
            end
        end
        nl === nothing && break
        first = nl + 1
    end
    natoms = length(atoms)
    positions = Vector{Float64}(undef, 3natoms)
    colors = Vector{Float64}(undef, 3natoms)
    @inbounds for (i, atom) in enumerate(atoms)
        p = atom.position
        positions[3i - 2], positions[3i - 1], positions[3i] = p.x, p.y, p.z
        r, g, b = atom.color
        # Color.setRGB(r, g, b, SRGBColorSpace) stores linear values.
        colors[3i - 2] = _srgb_texel_to_linear(r / 255)
        colors[3i - 1] = _srgb_texel_to_linear(g / 255)
        colors[3i] = _srgb_texel_to_linear(b / 255)
    end
    geometry_atoms = BufferGeometry(positions, Float64[], Float64[], Int[], natoms, 0)
    set_attribute!(geometry_atoms, :color, colors, 3)
    ends = Vector{Float64}(undef, 6 * length(bonds))
    @inbounds for (k, (s, e)) in enumerate(bonds)
        for (j, index) in ((0, s), (3, e))
            i = get(serial_atom, index, 0)
            i == 0 && _pdb_error("CONECT bond $(_fmt_number(s + 1))-$(_fmt_number(e + 1)) names atom serial " *
                                 "$(_fmt_number(index + 1)), which no ATOM or HETATM record has")
            p = atoms[i].position
            ends[6k - 5 + j], ends[6k - 4 + j], ends[6k - 3 + j] = p.x, p.y, p.z
        end
    end
    geometry_bonds = BufferGeometry(ends, Float64[], Float64[], Int[], 2 * length(bonds), 0)
    return (geometry_atoms=geometry_atoms, geometry_bonds=geometry_bonds, json=(atoms=atoms,))
end

"""
    parse_pdb(text) -> (; geometry_atoms, geometry_bonds, json)

Parse Protein Data Bank text as three.js `PDBLoader.parse` does. Every `ATOM`
and `HETATM` record becomes a vertex of `geometry_atoms`, whose `:color`
attribute holds the CPK colour of its element (decoded from sRGB to linear, as
`Color.setRGB(..., SRGBColorSpace)` stores it). The element symbol comes from
columns 77-78, or columns 13-14 when those are blank. `CONECT` records list
bonds: each distinct pair of atom serials adds its two end points, in the
order first listed, to `geometry_bonds` (two vertices per bond, to draw as
line segments). `json.atoms` holds, per atom, its `position`, its CPK
`color` as bytes and its element `label` ("C", "Fe", ...). A bond names the
last record of a serial, as three.js does. Neither geometry has faces.

Differences from `PDBLoader`: coordinates are read from their full 8-column
fields (31-38, 39-46, 47-54); three.js reads only the first seven columns of
each (PDBLoader.js:233-235) and so drops the third decimal. Values keep full
precision (three.js stores 32-bit floats). Columns count UTF-16 code units, as
JavaScript's `slice` does. Fields are read as JavaScript reads them:
`parseFloat` takes the longest numeric prefix and `parseInt` (no radix) also
reads `0x` hexadecimal serials. Instead of
NaN coordinates or a later TypeError, an `ArgumentError` is raised for a
coordinate that is not a finite number, an element symbol PDBLoader has no
colour for (PDBLoader.js:170), a bond to a serial no record has
(PDBLoader.js:189) and a `CONECT` record that lists bonds but has no atom
serial.
"""
parse_pdb(text::AbstractString) = _pdb_parse(String(text))

"""
    load_pdb(path) -> (; geometry_atoms, geometry_bonds, json)

Read and parse a `.pdb` file; see [`parse_pdb`](@ref).
"""
load_pdb(path::AbstractString) = parse_pdb(read(path, String))

"""
    PDBLoader(path) -> (; geometry_atoms, geometry_bonds, json)

three.js-style name for [`load_pdb`](@ref).
"""
PDBLoader(path::AbstractString) = load_pdb(path)

# ========================== VOX (MagicaVoxel) ==========================
# three.js VOXLoader (examples/jsm/loaders/VOXLoader.js): after the "VOX "
# magic and version, a flat run of chunks (4-byte id, u32 content size, u32
# children size); MAIN's children follow it directly. SIZE + XYZI pairs are
# the models, RGBA the palette, nTRN/nGRP/nSHP the scene graph.

@noinline _vox_error(msg::AbstractString) = throw(ArgumentError("VOX: " * msg))

# VOXLoader.js:316: ABGR colours; entry i + 1 is voxel colour index i.
const _VOX_DEFAULT_PALETTE = UInt32[
    0x00000000, 0xffffffff, 0xffccffff, 0xff99ffff, 0xff66ffff, 0xff33ffff, 0xff00ffff, 0xffffccff,
    0xffccccff, 0xff99ccff, 0xff66ccff, 0xff33ccff, 0xff00ccff, 0xffff99ff, 0xffcc99ff, 0xff9999ff,
    0xff6699ff, 0xff3399ff, 0xff0099ff, 0xffff66ff, 0xffcc66ff, 0xff9966ff, 0xff6666ff, 0xff3366ff,
    0xff0066ff, 0xffff33ff, 0xffcc33ff, 0xff9933ff, 0xff6633ff, 0xff3333ff, 0xff0033ff, 0xffff00ff,
    0xffcc00ff, 0xff9900ff, 0xff6600ff, 0xff3300ff, 0xff0000ff, 0xffffffcc, 0xffccffcc, 0xff99ffcc,
    0xff66ffcc, 0xff33ffcc, 0xff00ffcc, 0xffffcccc, 0xffcccccc, 0xff99cccc, 0xff66cccc, 0xff33cccc,
    0xff00cccc, 0xffff99cc, 0xffcc99cc, 0xff9999cc, 0xff6699cc, 0xff3399cc, 0xff0099cc, 0xffff66cc,
    0xffcc66cc, 0xff9966cc, 0xff6666cc, 0xff3366cc, 0xff0066cc, 0xffff33cc, 0xffcc33cc, 0xff9933cc,
    0xff6633cc, 0xff3333cc, 0xff0033cc, 0xffff00cc, 0xffcc00cc, 0xff9900cc, 0xff6600cc, 0xff3300cc,
    0xff0000cc, 0xffffff99, 0xffccff99, 0xff99ff99, 0xff66ff99, 0xff33ff99, 0xff00ff99, 0xffffcc99,
    0xffcccc99, 0xff99cc99, 0xff66cc99, 0xff33cc99, 0xff00cc99, 0xffff9999, 0xffcc9999, 0xff999999,
    0xff669999, 0xff339999, 0xff009999, 0xffff6699, 0xffcc6699, 0xff996699, 0xff666699, 0xff336699,
    0xff006699, 0xffff3399, 0xffcc3399, 0xff993399, 0xff663399, 0xff333399, 0xff003399, 0xffff0099,
    0xffcc0099, 0xff990099, 0xff660099, 0xff330099, 0xff000099, 0xffffff66, 0xffccff66, 0xff99ff66,
    0xff66ff66, 0xff33ff66, 0xff00ff66, 0xffffcc66, 0xffcccc66, 0xff99cc66, 0xff66cc66, 0xff33cc66,
    0xff00cc66, 0xffff9966, 0xffcc9966, 0xff999966, 0xff669966, 0xff339966, 0xff009966, 0xffff6666,
    0xffcc6666, 0xff996666, 0xff666666, 0xff336666, 0xff006666, 0xffff3366, 0xffcc3366, 0xff993366,
    0xff663366, 0xff333366, 0xff003366, 0xffff0066, 0xffcc0066, 0xff990066, 0xff660066, 0xff330066,
    0xff000066, 0xffffff33, 0xffccff33, 0xff99ff33, 0xff66ff33, 0xff33ff33, 0xff00ff33, 0xffffcc33,
    0xffcccc33, 0xff99cc33, 0xff66cc33, 0xff33cc33, 0xff00cc33, 0xffff9933, 0xffcc9933, 0xff999933,
    0xff669933, 0xff339933, 0xff009933, 0xffff6633, 0xffcc6633, 0xff996633, 0xff666633, 0xff336633,
    0xff006633, 0xffff3333, 0xffcc3333, 0xff993333, 0xff663333, 0xff333333, 0xff003333, 0xffff0033,
    0xffcc0033, 0xff990033, 0xff660033, 0xff330033, 0xff000033, 0xffffff00, 0xffccff00, 0xff99ff00,
    0xff66ff00, 0xff33ff00, 0xff00ff00, 0xffffcc00, 0xffcccc00, 0xff99cc00, 0xff66cc00, 0xff33cc00,
    0xff00cc00, 0xffff9900, 0xffcc9900, 0xff999900, 0xff669900, 0xff339900, 0xff009900, 0xffff6600,
    0xffcc6600, 0xff996600, 0xff666600, 0xff336600, 0xff006600, 0xffff3300, 0xffcc3300, 0xff993300,
    0xff663300, 0xff333300, 0xff003300, 0xffff0000, 0xffcc0000, 0xff990000, 0xff660000, 0xff330000,
    0xff0000ee, 0xff0000dd, 0xff0000bb, 0xff0000aa, 0xff000088, 0xff000077, 0xff000055, 0xff000044,
    0xff000022, 0xff000011, 0xff00ee00, 0xff00dd00, 0xff00bb00, 0xff00aa00, 0xff008800, 0xff007700,
    0xff005500, 0xff004400, 0xff002200, 0xff001100, 0xffee0000, 0xffdd0000, 0xffbb0000, 0xffaa0000,
    0xff880000, 0xff770000, 0xff550000, 0xff440000, 0xff220000, 0xff110000, 0xffeeeeee, 0xffdddddd,
    0xffbbbbbb, 0xffaaaaaa, 0xff888888, 0xff777777, 0xff555555, 0xff444444, 0xff222222, 0xff111111]

const _VOXChunk = NamedTuple{(:size, :data, :palette),
                            Tuple{NTuple{3,Int},Vector{UInt8},Vector{UInt32}}}

# Read cursor over the content bytes[pos:stop] of one chunk.
mutable struct _VOXCursor
    pos::Int
    stop::Int
    id::String
end

@inline function _vox_need(c::_VOXCursor, k::Int, what::String)
    k <= c.stop - c.pos + 1 ||
        _vox_error("$(c.id) chunk: the $what runs past the end of the chunk")
    return nothing
end

function _vox_u32!(bytes::Vector{UInt8}, c::_VOXCursor, what::String)
    _vox_need(c, 4, what)
    v = _rd_le32(bytes, c.pos)
    c.pos += 4
    return v
end

# readString (VOXLoader.js:19): a u32 length and Latin-1 bytes.
function _vox_string!(bytes::Vector{UInt8}, c::_VOXCursor)
    k = _vox_u32!(bytes, c, "string length")
    _vox_need(c, k, "string")
    s = String(map(Char, view(bytes, c.pos:(c.pos + k - 1))))
    c.pos += k
    return s
end

# readDict (VOXLoader.js:36): a u32 count of key/value string pairs.
function _vox_dict!(bytes::Vector{UInt8}, c::_VOXCursor)
    d = Dict{String,String}()
    count = _vox_u32!(bytes, c, "dictionary size")
    for _ in 1:count
        key = _vox_string!(bytes, c)
        d[key] = _vox_string!(bytes, c)
    end
    return d
end

# decodeRotation (VOXLoader.js:63): a signed permutation matrix in Z-up axes,
# conjugated to Y-up. Row r has its non-zero entry in column index_r.
function _vox_rotation(value::String, node::Int)
    # parseInt(value), then the bit operations of decodeRotation, which work
    # on the number's 32-bit integer (ToInt32).
    w = _js_parse_int(value; auto_hex=true)
    isfinite(w) || _vox_error("node $node: rotation $(repr(value)) is not an integer")
    v = Int(UInt32(mod(w, 4294967296.0)))
    i1, i2 = v & 0x3, (v >> 2) & 0x3
    i1 <= 2 && i2 <= 2 && i1 != i2 ||
        _vox_error("node $node: rotation $v does not encode a rotation matrix")
    i3 = 3 - i1 - i2
    r = zeros(3, 3)
    r[1, i1 + 1] = (v >> 4) & 0x1 == 1 ? -1.0 : 1.0
    r[2, i2 + 1] = (v >> 5) & 0x1 == 1 ? -1.0 : 1.0
    r[3, i3 + 1] = (v >> 6) & 0x1 == 1 ? -1.0 : 1.0
    # Matrix4.set(r00, r02, -r01, 0, r20, r22, -r21, 0, -r10, -r12, r11, 0, ...)
    # as column-major elements.
    return Mat4((r[1, 1], r[3, 1], -r[2, 1], 0.0,
                 r[1, 3], r[3, 3], -r[2, 3], 0.0,
                 -r[1, 2], -r[3, 2], r[2, 2], 0.0,
                 0.0, 0.0, 0.0, 1.0))
end

# frame._t (VOXLoader.js:436): split(' ').map(Number), of which the first
# three parts are x, y and z (an empty part is 0; a missing one, NaN or an
# infinity would corrupt the transform).
function _vox_translation(value::String, node::Int)
    b = codeunits(value)
    out = zeros(3)
    p = 1
    for k in 1:3
        p <= length(b) + 1 ||
            _vox_error("node $node: translation $(repr(value)) is not three numbers")
        q = something(findnext(==(0x20), b, p), length(b) + 1)
        v = _mf_js_to_number(value, p, q - 1)
        isfinite(v) || _vox_error("node $node: translation $(repr(value)) is not three numbers")
        out[k] = v
        p = q + 1
    end
    return Vec3(out[1], out[2], out[3])
end

struct _VOXNode
    kind::Symbol                  # :transform, :group or :shape
    name::String                  # attribute _name
    child::Int                    # transform: child node id
    has_frame::Bool
    rotation::Union{Nothing,Mat4{Float64}}       # frame 0
    translation::Union{Nothing,Vec3{Float64}}    # frame 0
    ids::Vector{Int}              # group: child node ids; shape: model ids
end

function _vox_transform!(bytes::Vector{UInt8}, c::_VOXCursor)
    id = _vox_u32!(bytes, c, "node id")
    name = get(_vox_dict!(bytes, c), "_name", "")
    child = _vox_u32!(bytes, c, "child node id")
    _vox_u32!(bytes, c, "reserved id")
    _vox_u32!(bytes, c, "layer id")
    nframes = _vox_u32!(bytes, c, "frame count")
    rotation, translation = nothing, nothing
    for f in 1:nframes
        frame = _vox_dict!(bytes, c)
        f == 1 || continue        # only frame 0 is used (VOXLoader.js:128)
        haskey(frame, "_r") && (rotation = _vox_rotation(frame["_r"], id))
        haskey(frame, "_t") && (translation = _vox_translation(frame["_t"], id))
    end
    return id, _VOXNode(:transform, name, child, nframes > 0, rotation, translation, Int[])
end

function _vox_group!(bytes::Vector{UInt8}, c::_VOXCursor)
    id = _vox_u32!(bytes, c, "node id")
    name = get(_vox_dict!(bytes, c), "_name", "")
    n = _vox_u32!(bytes, c, "child count")
    _vox_need(c, 4n, "child list")
    ids = [_vox_u32!(bytes, c, "child node id") for _ in 1:n]
    return id, _VOXNode(:group, name, -1, false, nothing, nothing, ids)
end

function _vox_shape!(bytes::Vector{UInt8}, c::_VOXCursor)
    id = _vox_u32!(bytes, c, "node id")
    name = get(_vox_dict!(bytes, c), "_name", "")
    n = _vox_u32!(bytes, c, "model count")
    _vox_need(c, 8n, "model list")
    ids = Int[]
    for _ in 1:n
        push!(ids, _vox_u32!(bytes, c, "model id"))
        _vox_dict!(bytes, c)
    end
    return id, _VOXNode(:shape, name, -1, false, nothing, nothing, ids)
end

@inline _vox_id(bytes::Vector{UInt8}, p::Int) = String(bytes[p:(p + 3)])

function _vox_check_voxels(size::NTuple{3,Int}, data::AbstractVector{UInt8})
    @inbounds for j in 1:4:length(data)
        x, y, z = Int(data[j]), Int(data[j + 1]), Int(data[j + 2])
        x < size[1] && y < size[2] && z < size[3] ||
            _vox_error("voxel $((j + 3) ÷ 4) at ($x, $y, $z) lies outside the model size $size")
    end
    return nothing
end

function _vox_parse(bytes::Vector{UInt8})
    n = length(bytes)
    n >= 8 || _vox_error("file is truncated: the header needs 8 bytes, got $n")
    _rd_le32(bytes, 1) == 542658390 || _vox_error("not a VOX file (bad magic)")
    version = _rd_le32(bytes, 5)
    version in (150, 200) || _vox_error("unsupported version $version")
    sizes = NTuple{3,Int}[]
    datas = Union{Nothing,Vector{UInt8}}[]
    palette = _VOX_DEFAULT_PALETTE
    nodes = Dict{Int,_VOXNode}()
    p = 9
    while p <= n
        p + 11 <= n || _vox_error("chunk header at byte $(p - 1) is truncated")
        id = _vox_id(bytes, p)
        stop = p + 11 + _rd_le32(bytes, p + 4)
        stop <= n || _vox_error("$id chunk at byte $(p - 1) runs past the end of the file")
        c = _VOXCursor(p + 12, stop, id)
        if id == "SIZE"
            x = _vox_u32!(bytes, c, "size")
            y = _vox_u32!(bytes, c, "size")
            z = _vox_u32!(bytes, c, "size")
            push!(sizes, (x, y, z))
            push!(datas, nothing)
        elseif id == "XYZI"
            !isempty(datas) && datas[end] === nothing ||
                _vox_error("XYZI chunk at byte $(p - 1) does not follow a SIZE chunk")
            count = _vox_u32!(bytes, c, "voxel count")
            _vox_need(c, 4count, "voxel list")
            data = bytes[c.pos:(c.pos + 4count - 1)]
            _vox_check_voxels(sizes[end], data)
            datas[end] = data
        elseif id == "RGBA"
            _vox_need(c, 1024, "palette")
            palette = Vector{UInt32}(undef, 256)
            palette[1] = 0x00000000
            for k in 1:255
                palette[k + 1] = UInt32(_rd_le32(bytes, c.pos + 4(k - 1)))
            end
        elseif id == "nTRN"
            k, node = _vox_transform!(bytes, c)
            nodes[k] = node
        elseif id == "nGRP"
            k, node = _vox_group!(bytes, c)
            nodes[k] = node
        elseif id == "nSHP"
            k, node = _vox_shape!(bytes, c)
            nodes[k] = node
        end
        p = stop + 1
    end
    for (k, d) in enumerate(datas)
        d === nothing && _vox_error("model $(k - 1) has a SIZE chunk but no XYZI chunk")
    end
    chunks = _VOXChunk[(size=s, data=d, palette=palette) for (s, d) in zip(sizes, datas)]
    scene = isempty(nodes) ? nothing : _vox_scene(nodes, chunks)
    return (chunks=chunks, scene=scene)
end

# ------------------------------------------------------------- meshing ----
# buildMesh (VOXLoader.js:604): per axis d, sweep the slices between voxel
# layers, mark the faces where exactly one side is solid (positive colour for
# a face toward +d, negative toward -d), then merge equal mask cells greedily
# into quads, scanning rows v and columns u.
#
# The result is that of the full sweep, but the work follows the voxels:
# voxel coordinates are bytes, so every face lies within 256 cells of the
# origin on each axis and larger sizes only add empty space; and a mask row is
# built and scanned only when a voxel lies in it on either side of the slice
# (other rows hold no faces, and merging clears every cell it visits, so the
# mask is all zero again after each slice).

struct _VOXWork
    volume::Vector{UInt8}             # colour index per cell of the clipped box
    rows::NTuple{3,Vector{Bool}}      # per axis d: layer x v-row holds a voxel
    mask::Vector{Int16}
end

@inline _vox_clip(size::NTuple{3,Int}) = (min(size[1], 256), min(size[2], 256), min(size[3], 256))

function _vox_work(chunks)
    volume, rows, mask = 0, 0, 0
    for chunk in chunks
        c = _vox_clip(chunk.size)
        volume = max(volume, c[1] * c[2] * c[3])
        for d in 0:2
            rows = max(rows, c[d + 1] * c[(d + 2) % 3 + 1])
            mask = max(mask, c[(d + 1) % 3 + 1] * c[(d + 2) % 3 + 1])
        end
    end
    return _VOXWork(zeros(UInt8, volume), (zeros(Bool, rows), zeros(Bool, rows), zeros(Bool, rows)),
                    zeros(Int16, mask))
end

function _vox_check_chunk(chunk)
    s = chunk.size
    all(>=(0), s) || throw(ArgumentError("VOX chunk: negative size $s"))
    length(chunk.data) % 4 == 0 ||
        throw(ArgumentError("VOX chunk: data length $(length(chunk.data)) is not a multiple of 4"))
    length(chunk.palette) == 256 ||
        throw(ArgumentError("VOX chunk: palette has $(length(chunk.palette)) colours, not 256"))
    _vox_check_voxels(s, chunk.data)
    return nothing
end

# Whether row vv of the slice between layers slice - 1 and slice has a voxel.
@inline _vox_active(rows::Vector{Bool}, slice::Int, vv::Int, cD::Int, cV::Int) =
    @inbounds (slice > 0 && rows[(slice - 1) * cV + vv + 1]) || (slice < cD && rows[slice * cV + vv + 1])

function _vox_geometry(chunk, work::_VOXWork)
    data, palette = chunk.data, chunk.palette
    sx, sy, sz = chunk.size
    dims = chunk.size
    cdims = _vox_clip(dims)
    cx, cy = cdims[1], cdims[2]
    vol = work.volume
    @inbounds for j in 1:4:length(data)
        x, y, z = Int(data[j]), Int(data[j + 1]), Int(data[j + 2])
        vol[x + y * cx + z * cx * cy + 1] = data[j + 3]
        xyz = (x, y, z)
        for d in 0:2
            v = (d + 2) % 3
            work.rows[d + 1][xyz[d + 1] * cdims[v + 1] + xyz[v + 1] + 1] = true
        end
    end
    positions = Float64[]
    indices = Int[]
    colors = Float64[]
    has_colors = false
    mask = work.mask
    hx, hy, hz = sx / 2, sy / 2, sz / 2
    @inbounds for d in 0:2
        u, v = (d + 1) % 3, (d + 2) % 3
        cD, cU, cV = cdims[d + 1], cdims[u + 1], cdims[v + 1]
        rows = work.rows[d + 1]
        sd = d == 0 ? 1 : d == 1 ? cx : cx * cy          # volume stride along d
        su = u == 0 ? 1 : u == 1 ? cx : cx * cy
        sv = v == 0 ? 1 : v == 1 ? cx : cx * cy
        for slice in 0:cD
            for vv in 0:(cV - 1)
                _vox_active(rows, slice, vv, cD, cV) || continue
                base = vv * sv
                for uu in 0:(cU - 1)
                    cell = base + uu * su
                    behind = slice > 0 ? vol[cell + (slice - 1) * sd + 1] : 0x00
                    infront = slice < cD ? vol[cell + slice * sd + 1] : 0x00
                    mask[vv * cU + uu + 1] = behind > 0 && infront == 0 ? Int16(behind) :
                                             infront > 0 && behind == 0 ? -Int16(infront) :
                                             Int16(0)
                end
            end
            for vv in 0:(cV - 1)
                _vox_active(rows, slice, vv, cD, cV) || continue
                n = vv * cU
                uu = 0
                while uu < cU
                    c = mask[n + 1]
                    if c == 0
                        uu += 1; n += 1
                        continue
                    end
                    w = 1
                    while uu + w < cU && mask[n + w + 1] == c
                        w += 1
                    end
                    h = 1
                    done = false
                    while vv + h < cV && !done
                        for k in 0:(w - 1)
                            if mask[n + k + h * cU + 1] != c
                                done = true
                                break
                            end
                        end
                        done || (h += 1)
                    end
                    hex = palette[abs(c) + 1]
                    r, g, b = (hex & 0xff) / 255, ((hex >> 8) & 0xff) / 255, ((hex >> 16) & 0xff) / 255
                    (r > 0 || g > 0 || b > 0) && (has_colors = true)
                    lr, lg, lb = _srgb_texel_to_linear(r), _srgb_texel_to_linear(g), _srgb_texel_to_linear(b)
                    idx = length(positions) ÷ 3
                    # Corners pos, pos + du, pos + du + dv, pos + dv; Z-up to Y-up.
                    for (a, bb) in (c > 0 ? ((0, 0), (w, 0), (w, h), (0, h)) :
                                            ((0, 0), (0, h), (w, h), (w, 0)))
                        q0 = d == 0 ? slice : u == 0 ? uu + a : vv + bb
                        q1 = d == 1 ? slice : u == 1 ? uu + a : vv + bb
                        q2 = d == 2 ? slice : u == 2 ? uu + a : vv + bb
                        push!(positions, q0 - hx, q2 - hz, -q1 + hy)
                        push!(colors, lr, lg, lb)
                    end
                    push!(indices, idx + 1, idx + 2, idx + 3, idx + 1, idx + 3, idx + 4)
                    for hh in 0:(h - 1), ww in 0:(w - 1)
                        mask[n + ww + hh * cU + 1] = 0
                    end
                    uu += w
                    n += w
                end
            end
        end
    end
    # Leave the work arrays zero for the next model.
    @inbounds for j in 1:4:length(data)
        x, y, z = Int(data[j]), Int(data[j + 1]), Int(data[j + 2])
        vol[x + y * cx + z * cx * cy + 1] = 0x00
        xyz = (x, y, z)
        for d in 0:2
            v = (d + 2) % 3
            work.rows[d + 1][xyz[d + 1] * cdims[v + 1] + xyz[v + 1] + 1] = false
        end
    end
    nv = length(positions) ÷ 3
    normals = _mf_threejs_vertex_normals(positions, indices, nv)
    geo = BufferGeometry(positions, normals, Float64[], indices, nv, length(indices) ÷ 3)
    has_colors && set_attribute!(geo, :color, colors, 3)
    return geo, has_colors
end

_vox_mesh(geo::BufferGeometry, has_colors::Bool) =
    Mesh(geo, MeshStandardMaterial(; vertex_colors=has_colors); name="")

# applyTransform (VOXLoader.js:118): the _name attribute, then frame 0's
# rotation (applyMatrix4 on an untransformed object) and translation.
function _vox_apply_transform!(object, node::_VOXNode)
    isempty(node.name) || (object.name = node.name)
    if node.rotation !== nothing
        _, quaternion, scale = mat4_decompose(node.rotation)
        object.rotation = euler_from_quaternion(quaternion)
        object.scale = scale
    end
    t = node.translation
    t === nothing || (object.position = Vec3(t.x, t.z, -t.y))
    return object
end

# Deepest object nesting a scene graph may build. MagicaVoxel scenes nest a
# few groups; deeper chains are a stack-exhaustion attempt, and Diff3D walks
# object trees recursively.
const _VOX_MAX_DEPTH = 1024

# buildObject (VOXLoader.js:152) from node 0, iteratively. Each node may be
# reached once: MagicaVoxel writes a tree, and a node reached again is a cycle
# (endless recursion in three.js) or a shared subtree that would be built once
# per path.
function _vox_scene(nodes::Dict{Int,_VOXNode}, chunks::Vector{_VOXChunk})
    work = _vox_work(chunks)
    geometries = Dict{Int,Tuple{BufferGeometry,Bool}}()
    function model_mesh(model::Int)
        model < length(chunks) ||
            _vox_error("a shape node names model $model, but the file has $(length(chunks))")
        geo, colored = get!(() -> _vox_geometry(chunks[model + 1], work), geometries, model)
        return _vox_mesh(geo, colored)
    end
    visited = Set{Int}()
    function visit(id::Int)
        node = get(nodes, id, nothing)
        node === nothing && _vox_error("the scene graph names node $id, which the file lacks")
        id in visited && _vox_error("scene graph node $id is reached twice")
        push!(visited, id)
        return node
    end
    root = Ref{Any}(nothing)
    function attach(object, parent, rename::String)
        isempty(rename) || (object.name = rename)
        parent === nothing ? (root[] = object) : add!(parent, object)
        return object
    end
    # (node id, parent object, name from pass-through transforms, depth)
    stack = Tuple{Int,Union{Nothing,Group},String,Int}[(0, nothing, "", 1)]
    while !isempty(stack)
        id, parent, rename, depth = pop!(stack)
        depth <= _VOX_MAX_DEPTH ||
            _vox_error("the scene graph nests objects deeper than $_VOX_MAX_DEPTH levels")
        node = visit(id)
        if node.kind === :transform
            child = get(nodes, node.child, nothing)
            child === nothing &&
                _vox_error("transform node $id names child node $(node.child), which the file lacks")
            if child.kind === :shape && length(child.ids) == 1
                visit(node.child)
                attach(_vox_apply_transform!(model_mesh(child.ids[1]), node), parent, rename)
            elseif node.rotation === nothing && node.translation === nothing
                # No transform: the child stands in for this node, named by
                # the outermost such node that has a name.
                push!(stack, (node.child, parent, isempty(rename) ? node.name : rename, depth))
            else
                group = attach(_vox_apply_transform!(Group(; name=""), node), parent, rename)
                push!(stack, (node.child, group, "", depth + 1))
            end
        elseif node.kind === :group
            group = attach(Group(; name=""), parent, rename)
            for k in reverse(node.ids)
                push!(stack, (k, group, "", depth + 1))
            end
        elseif length(node.ids) == 1
            attach(model_mesh(node.ids[1]), parent, rename)
        else
            group = Group(; name="")
            for m in node.ids
                add!(group, model_mesh(m))
            end
            attach(group, parent, rename)
        end
    end
    return root[]
end

"""
    parse_vox(bytes) -> (; chunks, scene)

Parse a MagicaVoxel `.vox` file (version 150 or 200) as three.js
`VOXLoader.parse` does. `chunks` holds one entry per model: its `size`
`(x, y, z)`, its `data` (four bytes `x, y, z, colour index` per voxel, as in
the file) and the file's `palette`, 256 ABGR colours where entry `i + 1` is
the colour of index `i` (the RGBA chunk, or MagicaVoxel's default palette).
Build a mesh of a chunk with [`VOXMesh`](@ref) and its occupancy volume with
[`vox_volume`](@ref). When the file has a scene graph (nTRN, nGRP and
nSHP chunks), `scene` is the object built from node 0 as three.js
`buildObject` builds it: transform nodes give their name, rotation and
translation (converted from Z-up to Y-up) to the mesh of a single-model shape
below them, or to a `Group`; group nodes become `Group`s; each model becomes a
`VOXMesh`. Without a scene graph `scene` is `nothing`.

Differences from `VOXLoader`: meshes of one model in the scene share their
geometry (three.js builds it again for every instance). Chunk contents are
located by their declared sizes, as the format specifies (three.js advances by
the fields it read, VOXLoader.js:393, and so loses its place when the two
differ). Instead of a `console.error` and an `undefined` result, a TypeError, a
RangeError, endless recursion or misplaced voxels, an `ArgumentError` is raised
for a bad magic or version, a truncated chunk, an XYZI chunk that does not
follow a SIZE chunk or a SIZE chunk without one, a voxel outside its model's
size, a rotation that is not a signed permutation, a `_t` translation whose first
three space-separated parts are not finite numbers (JavaScript `Number`, so an
empty part between two spaces is 0, VOXLoader.js:436), a scene graph that names a missing
node or model, a node reached twice (a cycle, VOXLoader.js:152, or a shared
subtree) and objects nested more than 1024 deep. Frames after the first are read but not decoded, as only
frame 0 is used.
"""
parse_vox(bytes::AbstractVector{UInt8}) =
    _vox_parse(bytes isa Vector{UInt8} ? bytes : Vector{UInt8}(bytes))

"""
    load_vox(path) -> (; chunks, scene)

Read and parse a `.vox` file; see [`parse_vox`](@ref).
"""
load_vox(path::AbstractString) = parse_vox(read(path))

"""
    VOXLoader(path) -> (; chunks, scene)

three.js-style name for [`load_vox`](@ref).
"""
VOXLoader(path::AbstractString) = load_vox(path)

"""
    VOXMesh(chunk) -> Mesh

The mesh three.js `buildMesh` (r186; `VOXMesh` is its deprecated wrapper)
makes of one chunk of [`parse_vox`](@ref): greedy-merged quads over the
voxel faces, centred on the model (Z-up converted to Y-up), two triangles per
quad, normals as `computeVertexNormals` gives them, and when any face colour is
not black a `:color` attribute (sRGB palette colours decoded to linear) with
`vertex_colors=true` on its `MeshStandardMaterial`. Work and memory follow the
voxels, not the declared size. A chunk whose data is not four bytes per voxel,
whose voxels lie outside its size or whose palette is not 256 colours raises
an `ArgumentError`.
"""
function VOXMesh(chunk)
    _vox_check_chunk(chunk)
    return _vox_mesh(_vox_geometry(chunk, _vox_work((chunk,)))...)
end

# Largest occupancy volume vox_volume allocates: 128 MiB, eight times a full
# 256^3 MagicaVoxel model.
const _VOX_MAX_TEXTURE_CELLS = 1 << 27

"""
    vox_volume(chunk) -> Array{UInt8,3}

The occupancy volume of one chunk of [`parse_vox`](@ref): an array of the
chunk's size, 255 at every listed voxel and 0 elsewhere. These are the bytes,
x fastest, that three.js `buildData3DTexture` (r186; the deprecated
`VOXData3DTexture` wraps it) uploads as a single-channel `Data3DTexture`;
Diff3D has no 3D texture type, so the volume is returned as a plain array (the
palette is `chunk.palette`). A volume of more than 2^27 cells, or a chunk
[`VOXMesh`](@ref) rejects, raises an `ArgumentError`.
"""
function vox_volume(chunk)
    _vox_check_chunk(chunk)
    sx, sy, sz = chunk.size
    cells = widemul(widemul(sx, sy), sz)
    cells <= _VOX_MAX_TEXTURE_CELLS ||
        throw(ArgumentError("VOX chunk: a $sx x $sy x $sz volume exceeds $(_VOX_MAX_TEXTURE_CELLS) cells"))
    data = zeros(UInt8, sx, sy, sz)
    d = chunk.data
    @inbounds for j in 1:4:length(d)
        data[d[j] + 1, d[j + 1] + 1, d[j + 2] + 1] = 0xff
    end
    return data
end

# ========================== AMF (Additive Manufacturing File) ==========================
# three.js AMFLoader (examples/jsm/loaders/AMFLoader.js): an <amf> document,
# plain or as the .amf entry of a zip archive, of materials and objects; each
# object's meshes share vertices among their volumes of triangles. The zip
# archive is read by the fflate unzipSync port and the document by the
# DOMParser port of loaders_formats.jl, which the 3MF and Collada loaders use.

@noinline _amf_error(msg::AbstractString) = throw(ArgumentError("AMF: " * msg))

# The shared zip reader labels its errors "3MF: "; an AMF archive reports
# them as its own.
_amf_relabel(f) = _zip_relabel(f, "AMF")

# Keys an empty JavaScript object already has through Object.prototype: as an
# AMF id or unit they make AMFLoader read a function or the prototype instead
# of undefined (AMFLoader.js:169, :518), and an id "__proto__" replaces the
# prototype of the object it is stored in (:442, :448).
const _JS_OBJECT_PROTOTYPE_KEYS = ("__proto__", "constructor", "hasOwnProperty", "isPrototypeOf",
    "propertyIsEnumerable", "toLocaleString", "toString", "valueOf", "__defineGetter__",
    "__defineSetter__", "__lookupGetter__", "__lookupSetter__")

# String.toLowerCase for the comparisons AMFLoader makes: no character outside
# ASCII lowercases to the letters of "amf", ".amf" or the unit names, so
# other bytes are kept as they are.
_mf_ascii_lowercase(s::String) =
    String(map(b -> UInt8('A') <= b <= UInt8('Z') ? b | 0x20 : b, codeunits(s)))

# AMFLoader.js:150-161: unit scales to millimetres (the unit is lowercased).
const _AMF_UNITS = Dict("millimeter" => 1.0, "inch" => 25.4, "feet" => 304.8,
                        "meter" => 1000.0, "micron" => 0.001)

# The number in the text content of element `e`; `what` and `name` describe
# it in the error raised for NaN or an infinity.
function _amf_number(doc::_XMLDoc, e::Int, what::String, name::String)
    s, f, l = _xml_text_span(doc, e, "AMF")
    v = _mf_js_to_number(s, f, l)
    isfinite(v) ||
        _amf_error("$what <$name> $(repr(_xml_text(doc, e, "AMF"))) is not a finite number")
    return v
end

# getElementsByTagName(name)[0] of element e, or 0: the first descendant in
# document order with that qualified name. Iterative and allocation-free.
function _amf_first_descendant(doc::_XMLDoc, e::Int, id::Int)
    id == 0 && return 0
    c = doc.first_child[e]
    while c != 0
        if doc.kind[c] == _XML_ELEMENT
            doc.name[c] == id && return c
            if doc.first_child[c] != 0
                c = doc.first_child[c]
                continue
            end
        end
        while c != 0 && doc.next_sibling[c] == 0
            c = doc.parent[c]
            c == e && return 0
        end
        c == 0 && return 0
        c = doc.next_sibling[c]
    end
    return 0
end

# The element's interned qualified name is `id` (0 when the document never
# uses the name).
@inline _amf_is(doc::_XMLDoc, node::Int, id::Int) =
    id != 0 && doc.kind[node] == _XML_ELEMENT && doc.name[node] == id

function _amf_child_number(doc::_XMLDoc, e::Int, name::String, what::String)
    d = _amf_first_descendant(doc, e, _xml_id(doc, name))
    d == 0 && _amf_error("<$(_xml_node_name(doc, e))> has no <$name>")
    return _amf_number(doc, d, what, name)
end

# metadata elements: attributes.type.value (AMFLoader.js:191).
_amf_metadata_is(doc::_XMLDoc, e::Int, type::String) = _xml_attr(doc, e, "type") == type

# loadColor (AMFLoader.js:225): the r, g, b and a child elements, 1 when absent.
# three.js keeps the text; Color and the opacity uniform read it as Number does.
function _amf_color(doc::_XMLDoc, e::Int)
    rgba = (1.0, 1.0, 1.0, 1.0)
    ids = (_xml_id(doc, "r"), _xml_id(doc, "g"), _xml_id(doc, "b"), _xml_id(doc, "a"))
    for c in _xml_children(doc, e)
        for k in 1:4
            if _amf_is(doc, c, ids[k])
                rgba = Base.setindex(rgba, _amf_number(doc, c, "colour component", "rgba"[k:k]), k)
            end
        end
    end
    return rgba
end

# A MeshPhongMaterial of an AMF colour; alpha below 1 makes it transparent.
function _amf_phong(rgba::NTuple{4,Float64})
    try
        return MeshPhongMaterial(; color=Color3(rgba[1], rgba[2], rgba[3]),
                                 transparent=rgba[4] != 1.0, opacity=rgba[4])
    catch err
        err isa ArgumentError || rethrow()
        _amf_error("colour $rgba: " * err.msg)
    end
end

struct _AMFVolume
    material_id::Union{Nothing,String}
    triangles::Vector{Int}          # 0-based vertex numbers
end

mutable struct _AMFMesh
    positions::Vector{Float64}
    normals::Vector{Float64}
    volumes::Vector{_AMFVolume}
    color::Union{Nothing,NTuple{4,Float64}}
end

# Interned ids of the element names AMFLoader compares (0 when unused).
struct _AMFNames
    metadata::Int
    material::Int
    object::Int
    color::Int
    mesh::Int
    vertices::Int
    vertex::Int
    coordinates::Int
    normal::Int
    volume::Int
    triangle::Int
    xyz::NTuple{3,Int}
    nxyz::NTuple{3,Int}
    v123::NTuple{3,Int}
end

_AMFNames(doc::_XMLDoc) = _AMFNames(
    _xml_id(doc, "metadata"), _xml_id(doc, "material"), _xml_id(doc, "object"),
    _xml_id(doc, "color"), _xml_id(doc, "mesh"), _xml_id(doc, "vertices"), _xml_id(doc, "vertex"),
    _xml_id(doc, "coordinates"), _xml_id(doc, "normal"), _xml_id(doc, "volume"),
    _xml_id(doc, "triangle"), (_xml_id(doc, "x"), _xml_id(doc, "y"), _xml_id(doc, "z")),
    (_xml_id(doc, "nx"), _xml_id(doc, "ny"), _xml_id(doc, "nz")),
    (_xml_id(doc, "v1"), _xml_id(doc, "v2"), _xml_id(doc, "v3")))

function _amf_xyz!(out::Vector{Float64}, doc::_XMLDoc, e::Int, ids::NTuple{3,Int},
                   names::NTuple{3,String}, what::String)
    for k in 1:3
        d = _amf_first_descendant(doc, e, ids[k])
        d == 0 && _amf_error("<$(_xml_node_name(doc, e))> has no <$(names[k])>")
        push!(out, _amf_number(doc, d, what, names[k]))
    end
    return out
end

# loadMeshVertices (AMFLoader.js:301): each <vertex> has one <coordinates>
# and at most one <normal> (three.js pushes whatever it finds, so another
# count shifts every later vertex).
function _amf_vertices!(mesh::_AMFMesh, doc::_XMLDoc, e::Int, n::_AMFNames)
    for v in _xml_children(doc, e)
        _amf_is(doc, v, n.vertex) || continue
        ncoord = nnormal = 0
        for c in _xml_children(doc, v)
            if _amf_is(doc, c, n.coordinates)
                ncoord += 1
                _amf_xyz!(mesh.positions, doc, c, n.xyz, ("x", "y", "z"), "coordinate")
            elseif _amf_is(doc, c, n.normal)
                nnormal += 1
                _amf_xyz!(mesh.normals, doc, c, n.nxyz, ("nx", "ny", "nz"), "normal")
            end
        end
        ncoord == 1 && nnormal <= 1 ||
            _amf_error("a <vertex> needs one <coordinates> and at most one <normal>")
    end
    return mesh
end

# loadMeshVolume (AMFLoader.js:257). setIndex converts the index texts with
# Number and then to integers; one that is not a whole number below 2^32 is
# corrupt (three.js truncates or wraps it).
function _amf_volume(doc::_XMLDoc, e::Int, n::_AMFNames)
    triangles = Int[]
    for t in _xml_children(doc, e)
        _amf_is(doc, t, n.triangle) || continue
        for k in 1:3
            d = _amf_first_descendant(doc, t, n.v123[k])
            d == 0 && _amf_error("a <triangle> has no <v$k>")
            v = _amf_number(doc, d, "vertex index", ("v1", "v2", "v3")[k])
            isinteger(v) && 0 <= v < 2.0^32 ||
                _amf_error("vertex index <v$k> $v is not a non-negative integer")
            push!(triangles, Int(v))
        end
    end
    return _AMFVolume(_xml_attr(doc, e, "materialid"), triangles)
end

# loadDocument (AMFLoader.js:96): a zip archive (magic "PK") holds the
# document as its first entry, in JavaScript key order of unzipSync's result,
# whose lowercased name ends in ".amf", or else its last entry. TextDecoder
# reads the bytes as UTF-8 and DOMParser parses them.
function _amf_document(bytes::Vector{UInt8})
    if length(bytes) >= 2 && bytes[1] == UInt8('P') && bytes[2] == UInt8('K')
        text = _amf_relabel() do
            zip = _zip_archive(bytes)
            keys = _js_key_order(zip.names)
            isempty(keys) && _amf_error("the zip archive has no entries")
            k = findfirst(name -> endswith(_mf_ascii_lowercase(name), ".amf"), keys)
            name = keys[k === nothing ? length(keys) : k]
            String(_zip_read(zip, name, Ref(_TMF_MAX_INFLATED)))
        end
    else
        text = String(copy(bytes))
    end
    doc = _xml_parse(text, "AMF")
    _mf_ascii_lowercase(_xml_node_name(doc, doc.root)) == "amf" ||
        _amf_error("the root element is <$(_xml_node_name(doc, doc.root))>, not <amf>")
    return doc
end

_amf_check_key(id::String, what::String) =
    id in _JS_OBJECT_PROTOTYPE_KEYS &&
        _amf_error("$what id $(repr(id)) is a JavaScript Object.prototype key, which AMFLoader cannot store")

function _amf_parse(bytes::Vector{UInt8})
    doc = _amf_document(bytes)
    n = _AMFNames(doc)
    root = doc.root
    unit_attr = _xml_attr(doc, root, "unit")
    unit = unit_attr === nothing ? "millimeter" : _mf_ascii_lowercase(unit_attr)
    unit in _JS_OBJECT_PROTOTYPE_KEYS &&
        _amf_error("unit $(repr(unit_attr)) is a JavaScript Object.prototype key, which AMFLoader reads as a scale")
    scale = get(_AMF_UNITS, unit, 1.0)
    name, author = "", ""
    materials = Dict{String,@NamedTuple{name::String, material::MeshPhongMaterial}}()
    objects = Dict{String,Tuple{String,Vector{_AMFMesh}}}()
    order = String[]
    for child in _xml_children(doc, root)
        if _amf_is(doc, child, n.metadata)
            _amf_metadata_is(doc, child, "name") && (name = _xml_text(doc, child, "AMF"))
            _amf_metadata_is(doc, child, "author") && (author = _xml_text(doc, child, "AMF"))
        elseif _amf_is(doc, child, n.material)
            # loadMaterials (AMFLoader.js:180)
            id = _xml_attr(doc, child, "id")
            id === nothing && _amf_error("a <material> has no id")
            _amf_check_key(id, "material")
            mname = "AMF Material"
            color = (1.0, 1.0, 1.0, 1.0)
            for c in _xml_children(doc, child)
                if _amf_is(doc, c, n.metadata)
                    _amf_metadata_is(doc, c, "name") && (mname = _xml_text(doc, c, "AMF"))
                elseif _amf_is(doc, c, n.color)
                    color = _amf_color(doc, c)
                end
            end
            materials[id] = (name=mname, material=_amf_phong(color))
        elseif _amf_is(doc, child, n.object)
            # loadObject (AMFLoader.js:347)
            id = _xml_attr(doc, child, "id")
            id === nothing && _amf_error("an <object> has no id")
            _amf_check_key(id, "object")
            oname = "amfobject"
            meshes = _AMFMesh[]
            color = nothing
            for c in _xml_children(doc, child)
                if _amf_is(doc, c, n.metadata)
                    _amf_metadata_is(doc, c, "name") && (oname = _xml_text(doc, c, "AMF"))
                elseif _amf_is(doc, c, n.color)
                    color = _amf_color(doc, c)
                elseif _amf_is(doc, c, n.mesh)
                    mesh = _AMFMesh(Float64[], Float64[], _AMFVolume[], color)
                    for m in _xml_children(doc, c)
                        if _amf_is(doc, m, n.vertices)
                            _amf_vertices!(mesh, doc, m, n)
                        elseif _amf_is(doc, m, n.volume)
                            push!(mesh.volumes, _amf_volume(doc, m, n))
                        end
                    end
                    push!(meshes, mesh)
                end
            end
            haskey(objects, id) || push!(order, id)
            objects[id] = (oname, meshes)
        end
    end
    # The default material, 0xaaaaff (sRGB) in the linear working space.
    default_rgba = (_srgb_texel_to_linear(0xaa / 255), _srgb_texel_to_linear(0xaa / 255), 1.0, 1.0)
    scene = Group(; name=name)
    for id in _js_key_order(order)          # for ( const id in amfObjects )
        oname, meshes = objects[id]
        group = Group(; name=oname)
        for mesh in meshes
            nv = length(mesh.positions) ÷ 3
            isempty(mesh.normals) || length(mesh.normals) == length(mesh.positions) ||
                _amf_error("object $(repr(id)): some vertices have normals and some do not")
            positions = mesh.positions .* scale
            normals = mesh.normals
            # BufferGeometry.scale applies a normal matrix, which normalizes.
            @inbounds for i in 1:(length(normals) ÷ 3)
                x, y, z = normals[3i - 2], normals[3i - 1], normals[3i]
                len = sqrt(x * x + y * y + z * z)
                len > 0 && (normals[3i - 2] = x / len; normals[3i - 1] = y / len; normals[3i] = z / len)
            end
            fallback = _amf_phong(mesh.color === nothing ? default_rgba : mesh.color)
            for volume in mesh.volumes
                tri = volume.triangles
                indices = Vector{Int}(undef, length(tri))
                @inbounds for k in eachindex(tri)
                    tri[k] < nv || _amf_error("object $(repr(id)): vertex index $(tri[k]) of $nv vertices")
                    indices[k] = tri[k] + 1
                end
                geo = BufferGeometry(copy(positions), copy(normals), Float64[], indices, nv, length(tri) ÷ 3)
                mid = volume.material_id
                mid === nothing || !(mid in _JS_OBJECT_PROTOTYPE_KEYS) ||
                    _amf_error("object $(repr(id)): materialid $(repr(mid)) is a JavaScript Object.prototype key")
                entry = mid === nothing ? nothing : get(materials, mid, nothing)
                material = entry === nothing ? fallback : entry.material
                add!(group, Mesh(geo, material; name="", flat_shading=true))
            end
        end
        add!(scene, group)
    end
    return (group=scene, author=author, materials=materials)
end

"""
    parse_amf(bytes) -> (; group, author, materials)
    parse_amf(text) -> (; group, author, materials)

Parse an Additive Manufacturing File as three.js `AMFLoader.parse` does: a
plain `<amf>` XML document, or a zip archive (stored or DEFLATE entries) whose
first `.amf` entry (or, without one, its last entry) is that document. The
bytes are decoded as UTF-8 with malformed sequences replaced, as `TextDecoder`
does, and the document is parsed as `DOMParser` parses XML. `group` is named
by the document's `name` metadata and holds one `Group` per `<object>` (named
by its `name` metadata, else "amfobject"; objects with array-index ids come
first in ascending order, then the others in document order, as a JavaScript
object enumerates them), and in it one `Mesh` per `<volume>` with
`flat_shading=true`: the mesh's vertices scaled from the document `unit`
(millimeter, inch, feet, meter or micron; any other unit is millimetres) to
millimetres, its normals (normalized), and the volume's triangles. A volume
takes the material its `materialid` names, else the object's colour (the last
`<color>` before the mesh) on a `MeshPhongMaterial`, else three.js's default
0xaaaaff. Numbers are read as JavaScript `Number` reads the element text
(surrounding whitespace ignored, empty text is 0, `0x` literals allowed). A
colour with alpha other than 1 is transparent with that opacity. `author` is
the `author` metadata (three.js `userData.author`) and `materials` maps each
material id to its `name` metadata ("AMF Material" without one) and material.
Each volume's geometry has its own copy of the mesh's positions and normals
(three.js clones them, AMFLoader.js:510).

Differences from `AMFLoader`: an alpha written as 1 is opaque (three.js
compares the text "1" with the number 1, AMFLoader.js:214 and :492, and so
makes every material with an `<a>` transparent; the AMF format, ISO/ASTM 52915,
defines alpha 1 as opaque); a volume without `materialid` takes the object's
material (three.js looks up the id "null", AMFLoader.js:518). Values keep full
precision (three.js stores 32-bit floats). Instead of a null document, NaN
values or a TypeError, an `ArgumentError` is raised for XML that `DOMParser`
rejects (and a DOCTYPE, or nesting deeper than 512 elements), a root other
than `<amf>`, a material or object without an id, an id, `materialid` or unit
that is an `Object.prototype` key such as "constructor", a vertex without
exactly one `<coordinates>` or with several normals, normals on only some
vertices, a coordinate, normal or colour that is not a finite number, a
triangle without `v1`, `v2` and `v3`, an index that is not a non-negative
integer below the vertex count, an opacity outside [0, 1], an empty zip
archive, zip entries that are encrypted, use another compression method, are
truncated or do not inflate to their declared size, and more than 2^30 bytes
inflated.
"""
parse_amf(bytes::AbstractVector{UInt8}) =
    _amf_parse(bytes isa Vector{UInt8} ? bytes : Vector{UInt8}(bytes))
parse_amf(text::AbstractString) = parse_amf(Vector{UInt8}(codeunits(String(text))))

"""
    load_amf(path) -> (; group, author, materials)

Read and parse an `.amf` file; see [`parse_amf`](@ref).
"""
load_amf(path::AbstractString) = parse_amf(read(path))

"""
    AMFLoader(path) -> (; group, author, materials)

three.js-style name for [`load_amf`](@ref).
"""
AMFLoader(path::AbstractString) = load_amf(path)

# ========================== G-code ==========================
# three.js GCodeLoader (examples/jsm/loaders/GCodeLoader.js): G0/G1 moves
# become line segments, extruding when the move adds filament, grouped into
# layers that start at each new height an extruding move reaches.

@noinline _gcode_error(msg::AbstractString) = throw(ArgumentError("G-code: " * msg))

mutable struct _GCodeState
    x::Float64
    y::Float64
    z::Float64
    e::Float64
    relative::Bool
    extrusion_override::Bool
    extrusion_relative::Bool
end

struct _GCodeLayer
    z::Float64
    vertex::Vector{Float64}          # extruding segments
    path_vertex::Vector{Float64}     # travel segments
end

@inline function _gcode_cmd_is(b::AbstractVector{UInt8}, f::Int, l::Int, word::String)
    l - f + 1 == ncodeunits(word) || return false
    @inbounds for k in 1:ncodeunits(word)
        c = b[f + k - 1]
        UInt8('a') <= c <= UInt8('z') && (c -= 0x20)
        c == codeunit(word, k) || return false
    end
    return true
end

# The first space in line[p:l], or l + 1.
@inline function _gcode_space(line::AbstractVector{UInt8}, p::Int, l::Int)
    @inbounds while p <= l && line[p] != 0x20
        p += 1
    end
    return p
end

# One line, text[f:l], with its comments already removed.
function _gcode_line!(state::_GCodeState, layers::Vector{_GCodeLayer}, text::String,
                      f::Int, l::Int, lineno::Int)
    line = codeunits(text)
    # A CR LF line end leaves a CR, which would hide a bare command.
    l >= f && line[l] == 0x0d && (l -= 1)
    # Tokens split at single spaces; the first is the command.
    q = _gcode_space(line, f, l)
    cf, cl = f, q - 1
    value = (0.0, 0.0, 0.0, 0.0)
    present = (false, false, false, false)
    while q <= l
        tf = q + 1
        q = _gcode_space(line, tf, l)
        tl = q - 1
        tf <= tl || continue
        key = line[tf] | 0x20
        k = key == UInt8('x') ? 1 : key == UInt8('y') ? 2 : key == UInt8('z') ? 3 :
            key == UInt8('e') ? 4 : 0
        k == 0 && continue
        # args[key] = parseFloat(token.substring(1)); a repeated key keeps the last.
        value = Base.setindex(value, _js_parse_float(text, tf + 1, tl), k)
        present = Base.setindex(present, true, k)
    end
    moving = _gcode_cmd_is(line, cf, cl, "G0") || _gcode_cmd_is(line, cf, cl, "G1")
    if moving || _gcode_cmd_is(line, cf, cl, "G92")
        for k in 1:4
            present[k] && !isfinite(value[k]) &&
                _gcode_error("line $lineno: argument $("XYZE"[k]) is not a finite number")
        end
    end
    if moving
        relative = state.relative
        x = present[1] ? (relative ? state.x + value[1] : value[1]) : state.x
        y = present[2] ? (relative ? state.y + value[2] : value[2]) : state.y
        z = present[3] ? (relative ? state.z + value[3] : value[3]) : state.z
        e = state.e
        if present[4]
            erel = state.extrusion_override ? state.extrusion_relative : relative
            e = erel ? state.e + value[4] : value[4]
        end
        isfinite(x) && isfinite(y) && isfinite(z) && isfinite(e) ||
            _gcode_error("line $lineno: the position leaves the finite range")
        # The move extrudes when it adds filament.
        extruding = e - state.e > 0
        if extruding && (isempty(layers) || z != layers[end].z)
            push!(layers, _GCodeLayer(z, Float64[], Float64[]))
        end
        isempty(layers) && push!(layers, _GCodeLayer(state.z, Float64[], Float64[]))
        out = extruding ? layers[end].vertex : layers[end].path_vertex
        push!(out, state.x, state.y, state.z, x, y, z)
        state.x, state.y, state.z, state.e = x, y, z, e
    elseif _gcode_cmd_is(line, cf, cl, "G90")
        state.relative = false
        state.extrusion_override = false
    elseif _gcode_cmd_is(line, cf, cl, "G91")
        state.relative = true
        state.extrusion_override = false
    elseif _gcode_cmd_is(line, cf, cl, "M82")
        state.extrusion_override = true
        state.extrusion_relative = false
    elseif _gcode_cmd_is(line, cf, cl, "M83")
        state.extrusion_override = true
        state.extrusion_relative = true
    elseif _gcode_cmd_is(line, cf, cl, "G92")
        present[1] && (state.x = value[1])
        present[2] && (state.y = value[2])
        present[3] && (state.z = value[3])
        present[4] && (state.e = value[4])
    end
    return nothing
end

# Byte length of the line terminator other than LF that starts at b[p]: CR,
# U+2028 or U+2029 (what the regular expression `.` does not match), or 0.
@inline function _gcode_terminator(b::AbstractVector{UInt8}, p::Int, last::Int)
    @inbounds c = b[p]
    c == 0x0d && return 1
    c == 0xe2 && p + 2 <= last && @inbounds(b[p + 1]) == 0x80 &&
        (@inbounds(b[p + 2]) == 0xa8 || @inbounds(b[p + 2]) == 0xa9) && return 3
    return 0
end

function _gcode_parse(text::String, split_layer::Bool)
    bytes = codeunits(text)
    n = length(bytes)
    state = _GCodeState(0.0, 0.0, 0.0, 0.0, false, false, false)
    layers = _GCodeLayer[]
    first = 1
    lineno = 0
    while first <= n + 1
        nl = first <= n ? something(findnext(==(0x0a), bytes, first), n + 1) : n + 1
        last = nl - 1
        lineno += 1
        # data.replace(/;.+/g, ''): a ';' followed by at least one character
        # that is not a line terminator is removed with the characters after
        # it up to the next terminator. Usually the comment ends the line and
        # the line is cut there; text after a terminator inside the line
        # survives, and then the line is rebuilt.
        cut = 0
        @inbounds for p in first:(last - 1)
            if bytes[p] == UInt8(';') && _gcode_terminator(bytes, p + 1, last) == 0
                cut = p
                break
            end
        end
        inner = false
        if cut != 0
            @inbounds for p in (cut + 1):last
                _gcode_terminator(bytes, p, last) != 0 && (inner = true; break)
            end
        end
        if cut == 0
            _gcode_line!(state, layers, text, first, last, lineno)
        elseif !inner
            _gcode_line!(state, layers, text, first, cut - 1, lineno)
        else
            kept = IOBuffer()
            p = first
            while p <= last
                c = bytes[p]
                if c == UInt8(';') && p < last && _gcode_terminator(bytes, p + 1, last) == 0
                    p += 1
                    while p <= last && _gcode_terminator(bytes, p, last) == 0
                        p += 1
                    end
                    continue
                end
                write(kept, c)
                p += 1
            end
            rebuilt = String(take!(kept))
            _gcode_line!(state, layers, rebuilt, 1, ncodeunits(rebuilt), lineno)
        end
        first = nl + 1
    end
    extruded = LineBasicMaterial(; color=Color3(0.0, 1.0, 0.0))
    path = LineBasicMaterial(; color=Color3(1.0, 0.0, 0.0))
    object = Group(; name="gcode")
    segments(vertex, material, name) =
        add!(object, LineSegments(BufferGeometry(vertex, Float64[], Float64[], Int[], length(vertex) ÷ 3, 0),
                                  material; name=name))
    if split_layer
        for (i, layer) in enumerate(layers)
            segments(layer.vertex, extruded, "layer$(i - 1)")
            segments(layer.path_vertex, path, "layer$(i - 1)")
        end
    else
        name = "layer$(length(layers))"
        # One pass into a sized vector (a vcat per layer would be quadratic).
        function joined(field)
            out = Vector{Float64}(undef, sum(l -> length(getfield(l, field)), layers; init=0))
            k = 0
            for l in layers
                v = getfield(l, field)
                copyto!(out, k + 1, v, 1, length(v))
                k += length(v)
            end
            return out
        end
        segments(joined(:vertex), extruded, name)
        segments(joined(:path_vertex), path, name)
    end
    object.rotation = Euler(-π / 2, 0.0, 0.0)
    return object
end

"""
    parse_gcode(text; split_layer=false) -> Group

Parse G-code as three.js `GCodeLoader.parse` does. `G0`/`G1` moves (absolute
after `G90`, relative after `G91`; `M82`/`M83` make only the extruder absolute
or relative; `G92` sets the position) become line segments from the previous
position. A move that adds filament extrudes; its segment goes to the current
layer's extruded lines, and when it reaches a new height it starts a new
layer. Other moves are travel lines. Comments after `;` and other commands
(including arcs `G2`/`G3`, which three.js skips) are ignored. The `Group`
named "gcode" is rotated -π/2 about x (G-code is Z-up) and holds
`LineSegments`: one extruded (green `LineBasicMaterial`) and one travel (red)
object per layer named "layer<i>" with `split_layer=true`, else one of each
named "layer<number of layers>" holding every layer.

Differences from `GCodeLoader`: a move extrudes when its extruder position
grows also under `G91`; three.js then tests the new absolute position instead
of the change (GCodeLoader.js:140 and :192), so a retraction counts as extruding once
any filament was fed. A command on a line ending in CR LF is recognized
(three.js keeps the CR in the command, GCodeLoader.js:163). The feed rate is
not tracked, as it changes nothing drawn. Positions keep full precision
(three.js stores 32-bit floats). An `ArgumentError` replaces the NaN
positions three.js produces for an `X`, `Y`, `Z` or `E` argument of a move or
`G92` that is not a finite number, and for positions that overflow.
"""
parse_gcode(text::AbstractString; split_layer::Bool=false) =
    _gcode_parse(String(text), split_layer)

"""
    load_gcode(path; split_layer=false) -> Group

Read and parse a G-code file; see [`parse_gcode`](@ref).
"""
load_gcode(path::AbstractString; split_layer::Bool=false) =
    parse_gcode(read(path, String); split_layer=split_layer)

"""
    GCodeLoader(path; split_layer=false) -> Group

three.js-style name for [`load_gcode`](@ref) (`split_layer` is three.js
`GCodeLoader.splitLayer`).
"""
GCodeLoader(path::AbstractString; split_layer::Bool=false) = load_gcode(path; split_layer=split_layer)
