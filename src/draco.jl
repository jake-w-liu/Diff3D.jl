# ===== Draco geometry decompression =====
# A pure-Julia decoder for Google Draco meshes, written from the reference decoder
# (github.com/google/draco, src/draco/compression, Apache-2.0): sequential and edgebreaker
# connectivity (standard, predictive and valence traversals), the rANS symbol and bit coders,
# and every attribute prediction scheme, for bitstreams 1.0 to 2.2.
#
# Corners, faces, vertices, points and attribute entries are 0-based here, as in the
# bitstream, and -1 is "invalid"; arrays are read at `index + 1`. A malformed stream can name
# any index, so connectivity keeps its bounds checks and `_draco_decode` reports a failed one
# as an ArgumentError.

@noinline _draco_error(msg::AbstractString) = throw(ArgumentError("Draco: $msg"))

const _DRACO_V1_1 = 0x0101
const _DRACO_V1_2 = 0x0102
const _DRACO_V1_3 = 0x0103
const _DRACO_V2_0 = 0x0200
const _DRACO_V2_1 = 0x0201
const _DRACO_V2_2 = 0x0202

# Faces or points a file may declare: entropy coding has no lower bound on bytes per face, so
# a small file is allowed 2^20 and a larger one 4096 for each of its bytes.
_draco_count_limit(nbytes::Int) = max(1 << 20, 4096 * nbytes)

# ---- Byte and bit readers ----

mutable struct _DracoBuffer
    const data::Vector{UInt8}
    pos::Int                    # bytes consumed
    const version::UInt16       # bitstream version, major << 8 | minor
end

_draco_fork(b::_DracoBuffer, pos::Int=b.pos) = _DracoBuffer(b.data, pos, b.version)
_draco_remaining(b::_DracoBuffer) = length(b.data) - b.pos

@inline function _draco_need(b::_DracoBuffer, n::Int)
    0 <= n <= length(b.data) - b.pos || _draco_error("data is truncated")
    return nothing
end

function _draco_u8(b::_DracoBuffer)
    _draco_need(b, 1)
    b.pos += 1
    return @inbounds b.data[b.pos]
end
_draco_i8(b::_DracoBuffer) = reinterpret(Int8, _draco_u8(b))

function _draco_uint(b::_DracoBuffer, n::Int)
    _draco_need(b, n)
    v = UInt64(0)
    @inbounds for i in 1:n
        v |= UInt64(b.data[b.pos + i]) << (8 * (i - 1))
    end
    b.pos += n
    return v
end
_draco_u32(b::_DracoBuffer) = _draco_uint(b, 4) % UInt32
_draco_i32(b::_DracoBuffer) = reinterpret(Int32, _draco_u32(b))
_draco_f32(b::_DracoBuffer) = reinterpret(Float32, _draco_u32(b))

# Little-endian base-128 (varint_decoding.h), of at most `maxbytes` bytes.
function _draco_varint(b::_DracoBuffer, maxbytes::Int=5)
    v = UInt64(0)
    for i in 0:(maxbytes - 1)
        byte = _draco_u8(b)
        v |= UInt64(byte & 0x7f) << (7 * i)
        byte & 0x80 == 0 && return v
    end
    _draco_error("variable-length integer is too long")
end
# A u32 is a fixed word before `since` and a varint from then on.
_draco_count(b::_DracoBuffer, since::Integer=_DRACO_V2_0) =
    b.version < since ? Int(_draco_u32(b)) : Int(_draco_varint(b) & 0xffffffff)

function _draco_size(b::_DracoBuffer, since::Integer, fixed::Int)
    n = b.version < since ? _draco_uint(b, fixed) : _draco_varint(b, fixed == 8 ? 10 : 5)
    n <= _draco_remaining(b) || _draco_error("block size exceeds the data")
    return Int(n)
end

# Bits are read from the low end of each byte; past the end they are 0 and not counted.
mutable struct _DracoBits
    const data::Vector{UInt8}
    const start::Int
    offset::Int
end
_DracoBits(b::_DracoBuffer) = _DracoBits(b.data, b.pos, 0)
_draco_bits_bytes(r::_DracoBits) = (r.offset + 7) >> 3

function _draco_bits!(r::_DracoBits, n::Int)
    n == 0 && return UInt32(0)
    avail = 8 * (length(r.data) - r.start) - r.offset
    n = min(n, avail)
    n <= 0 && return UInt32(0)
    byte = r.start + (r.offset >> 3)
    shift = r.offset & 7
    v = UInt64(0)
    @inbounds for i in 0:((shift + n + 7) >> 3 - 1)
        v |= UInt64(r.data[byte + i + 1]) << (8i)
    end
    r.offset += n
    return ((v >> shift) & ((UInt64(1) << n) - UInt64(1))) % UInt32
end

# ---- rANS coders (compression/entropy/ans.h), read from the end of their block ----

# The state stored in the last 1-4 bytes of a block, and the bytes before it.
function _draco_ans_init(data::Vector{UInt8}, start::Int, size::Int, base::UInt32, max_bytes::Int)
    size >= 1 || _draco_error("entropy-coded block is empty")
    nbytes = Int(data[start + size] >> 6) + 1
    (nbytes <= max_bytes && nbytes <= size) || _draco_error("entropy-coded block is invalid")
    x = UInt32(0)
    for i in 1:nbytes
        x |= UInt32(data[start + size - nbytes + i]) << (8 * (i - 1))
    end
    x &= (UInt32(1) << (8 * nbytes - 2)) - UInt32(1)
    state = x + base
    UInt64(state) < UInt64(base) * 256 || _draco_error("entropy-coded block is invalid")
    return state, size - nbytes
end

mutable struct _DracoBitAns
    const data::Vector{UInt8}
    const start::Int
    offset::Int
    state::UInt32
    const prob::UInt8           # probability of a set bit, 256 - prob_zero
end

function _DracoBitAns(b::_DracoBuffer)
    prob_zero = _draco_u8(b)
    size = _draco_size(b, _DRACO_V2_2, 4)
    state, offset = _draco_ans_init(b.data, b.pos, size, UInt32(4096), 3)
    r = _DracoBitAns(b.data, b.pos, offset, state, 0x00 - prob_zero)
    b.pos += size
    return r
end

@inline function _draco_bit!(r::_DracoBitAns)
    x = r.state
    if x < 0x00001000 && r.offset > 0
        x = x * 0x00000100 + @inbounds(r.data[r.start + r.offset])
        r.offset -= 1
    end
    p = UInt32(r.prob)
    rem = x & 0x000000ff
    xn = (x >> 8) * p
    bit = rem < p
    r.state = bit ? xn + rem : x - xn - p
    return bit
end

# A decoded symbol table: the symbol of each rANS slot, and each symbol's range.
struct _DracoSymbolTable
    bits::Int
    lut::Vector{UInt32}
    prob::Vector{UInt32}
    cum::Vector{UInt32}
end

function _draco_symbol_table(b::_DracoBuffer, bit_length::Int)
    bits = clamp(3 * bit_length ÷ 2, 12, 20)
    n = _draco_count(b)
    n ÷ 64 <= _draco_remaining(b) || _draco_error("symbol table is truncated")
    prob = zeros(UInt32, n)
    i = 1
    while i <= n
        byte = _draco_u8(b)
        token = Int(byte & 0x03)
        if token == 3
            run = Int(byte >> 2)
            i + run <= n || _draco_error("symbol table is invalid")
            i += run + 1
        else
            p = UInt32(byte >> 2)
            for k in 1:token
                p |= UInt32(_draco_u8(b)) << (8k - 2)
            end
            prob[i] = p
            i += 1
        end
    end
    n == 0 && return _DracoSymbolTable(bits, UInt32[], prob, UInt32[])
    precision = 1 << bits
    lut = Vector{UInt32}(undef, precision)
    cum = Vector{UInt32}(undef, n)
    total = 0
    for s in 1:n
        cum[s] = total % UInt32
        stop = total + Int(prob[s])
        stop <= precision || _draco_error("symbol probabilities are invalid")
        @inbounds for j in (total + 1):stop
            lut[j] = (s - 1) % UInt32
        end
        total = stop
    end
    total == precision || _draco_error("symbol probabilities are invalid")
    return _DracoSymbolTable(bits, lut, prob, cum)
end

mutable struct _DracoSymbolAns
    const data::Vector{UInt8}
    const start::Int
    offset::Int
    state::UInt32
    const table::_DracoSymbolTable
end

function _DracoSymbolAns(b::_DracoBuffer, table::_DracoSymbolTable)
    isempty(table.prob) && _draco_error("symbol table is empty")
    size = _draco_size(b, _DRACO_V2_0, 8)
    state, offset = _draco_ans_init(b.data, b.pos, size, UInt32(4) << table.bits, 4)
    r = _DracoSymbolAns(b.data, b.pos, offset, state, table)
    b.pos += size
    return r
end

@inline function _draco_symbol!(r::_DracoSymbolAns)
    t = r.table
    base = UInt32(4) << t.bits
    x = r.state
    @inbounds begin
        while x < base && r.offset > 0
            x = x * 0x00000100 + r.data[r.start + r.offset]
            r.offset -= 1
        end
        rem = x & ((UInt32(1) << t.bits) - UInt32(1))
        symbol = t.lut[rem + 1]
        r.state = (x >> t.bits) * t.prob[symbol + 1] + rem - t.cum[symbol + 1]
    end
    return symbol
end

# symbol_decoding.cc DecodeSymbols: `n` values in groups of `ncomp`.
function _draco_symbols(b::_DracoBuffer, n::Int, ncomp::Int)
    out = Vector{UInt32}(undef, n)
    n == 0 && return out
    scheme = _draco_u8(b)
    if scheme == 0x00           # tagged: a bit length per group, then raw bits
        r = _DracoSymbolAns(b, _draco_symbol_table(b, 5))
        bits = _DracoBits(b)
        i = 0
        while i < n
            len = Int(_draco_symbol!(r))
            len <= 32 || _draco_error("symbol bit length is invalid")
            for c in 1:ncomp
                @inbounds out[i + c] = _draco_bits!(bits, len)
            end
            i += ncomp
        end
        b.pos += _draco_bits_bytes(bits)
    elseif scheme == 0x01       # raw: every value is a symbol
        bit_length = Int(_draco_u8(b))
        1 <= bit_length <= 18 || _draco_error("symbol bit length is invalid")
        r = _DracoSymbolAns(b, _draco_symbol_table(b, bit_length))
        @inbounds for i in 1:n
            out[i] = _draco_symbol!(r)
        end
    else
        _draco_error("unknown symbol coding scheme $scheme")
    end
    return out
end

# ---- Corner tables (mesh/corner_table.h, mesh/mesh_attribute_corner_table.h) ----

# `opposite` of an attribute's table is -1 across its seams, so one type serves both the
# position connectivity and the connectivity of an attribute.
struct _DracoCorners
    vertex::Vector{Int32}       # vertex of each corner
    opposite::Vector{Int32}     # corner across the edge facing each corner
    leftmost::Vector{Int32}     # first corner of each vertex, -1 when isolated
end

_DracoCorners(nfaces::Int) =
    _DracoCorners(fill(Int32(-1), 3nfaces), fill(Int32(-1), 3nfaces), Int32[])

@inline _draco_next(c::Integer) = c < 0 ? -1 : (c % 3 == 2 ? Int(c) - 2 : Int(c) + 1)
@inline _draco_prev(c::Integer) = c < 0 ? -1 : (c % 3 == 0 ? Int(c) + 2 : Int(c) - 1)
Base.@propagate_inbounds _draco_vertex(t::_DracoCorners, c::Integer) =
    c < 0 ? -1 : Int(t.vertex[c + 1])
Base.@propagate_inbounds _draco_opposite(t::_DracoCorners, c::Integer) =
    c < 0 ? -1 : Int(t.opposite[c + 1])
Base.@propagate_inbounds _draco_swing_right(t::_DracoCorners, c::Integer) =
    _draco_prev(_draco_opposite(t, _draco_prev(c)))
Base.@propagate_inbounds _draco_swing_left(t::_DracoCorners, c::Integer) =
    _draco_next(_draco_opposite(t, _draco_next(c)))
_draco_nfaces(t::_DracoCorners) = length(t.vertex) ÷ 3

function _draco_link!(t::_DracoCorners, a::Int, b::Int)
    t.opposite[a + 1] = b
    t.opposite[b + 1] = a
    return nothing
end

# Connectivity of one non-position attribute, and the traversal order of its values
# (MeshAttributeIndicesEncodingData).
mutable struct _DracoSeams
    corners::_DracoCorners
    const seam_corners::Vector{Int32}
    vertex_on_seam::BitVector
    used::Bool                  # whether the attribute has its own connectivity
    claimed::Bool
end
_DracoSeams() = _DracoSeams(_DracoCorners(0), Int32[], falses(0), true, false)

# MeshAttributeCornerTable::AddSeamEdge and RecomputeVertices.
function _draco_build_seams!(s::_DracoSeams, base::_DracoCorners)
    opposite = copy(base.opposite)
    on_seam = falses(length(base.leftmost))
    edge_seam = falses(length(opposite))
    for c0 in s.seam_corners
        c = Int(c0)
        for side in (c, _draco_opposite(base, c))
            side < 0 && continue
            edge_seam[side + 1] = true
            opposite[side + 1] = -1
            on_seam[_draco_vertex(base, _draco_next(side)) + 1] = true
            on_seam[_draco_vertex(base, _draco_prev(side)) + 1] = true
        end
    end
    t = _DracoCorners(fill(Int32(-1), length(opposite)), opposite, Int32[])
    for v in eachindex(base.leftmost)
        c = Int(base.leftmost[v])
        c < 0 && continue
        first_c = c
        if on_seam[v]
            act = _draco_swing_left(t, first_c)
            while act >= 0
                first_c = act
                act = _draco_swing_left(t, act)
                act == c && _draco_error("attribute seams are invalid")
            end
        end
        push!(t.leftmost, first_c)
        t.vertex[first_c + 1] = length(t.leftmost) - 1
        act = _draco_swing_right(base, first_c)
        while act >= 0 && act != first_c
            edge_seam[_draco_next(act) + 1] && push!(t.leftmost, act)
            t.vertex[act + 1] = length(t.leftmost) - 1
            act = _draco_swing_right(base, act)
        end
    end
    s.corners = t
    s.vertex_on_seam = on_seam
    return nothing
end

# ---- Edgebreaker traversal symbols (mesh_edgebreaker_traversal_*_decoder.h) ----

const _DRACO_C = 0
const _DRACO_S = 1
const _DRACO_L = 3
const _DRACO_R = 5
const _DRACO_E = 7
const _DRACO_SYMBOL_TOPOLOGY = (_DRACO_C, _DRACO_S, _DRACO_L, _DRACO_R, _DRACO_E)

mutable struct _DracoTraversal
    const kind::Int             # 0 standard, 1 predictive, 2 valence
    const version::UInt16
    symbols::Union{Nothing,_DracoBits}
    start_bits::Union{Nothing,_DracoBits}
    start_ans::Union{Nothing,_DracoBitAns}
    seams::Vector{_DracoBitAns}
    prediction::Union{Nothing,_DracoBitAns}
    valences::Vector{Int}
    contexts::Vector{Vector{UInt32}}
    counters::Vector{Int}
    last_symbol::Int
    predicted::Int
    context::Int
end

# Reads the traversal header at `b` and leaves `b` after it.
function _draco_traversal(b::_DracoBuffer, kind::Int, nvertices::Int, nfaces::Int, nattributes::Int)
    t = _DracoTraversal(kind, b.version, nothing, nothing, nothing, _DracoBitAns[], nothing,
                        Int[], Vector{UInt32}[], Int[], -1, -1, -1)
    if kind != 2 || b.version < _DRACO_V2_2
        size = _draco_size(b, _DRACO_V2_2, 8)
        t.symbols = _DracoBits(b)
        b.pos += size
    end
    if b.version < _DRACO_V2_2
        size = _draco_size(b, _DRACO_V2_2, 8)
        t.start_bits = _DracoBits(b)
        b.pos += size
    else
        t.start_ans = _DracoBitAns(b)
    end
    for _ in 1:nattributes
        push!(t.seams, _DracoBitAns(b))
    end
    if kind == 1
        nsplit = _draco_i32(b)
        0 <= nsplit < nvertices || _draco_error("split symbol count is invalid")
        t.valences = zeros(Int, nvertices)
        t.prediction = _DracoBitAns(b)
    elseif kind == 2
        if b.version < _DRACO_V2_2
            _draco_count(b) < nvertices || _draco_error("split symbol count is invalid")
            _draco_i8(b) == 0 || _draco_error("unknown valence coding mode")
        end
        t.valences = zeros(Int, nvertices)
        for _ in 2:7
            n = Int(_draco_varint(b))
            n <= nfaces || _draco_error("valence context is invalid")
            push!(t.contexts, n == 0 ? UInt32[] : _draco_symbols(b, n, 1))
            push!(t.counters, n)
        end
    end
    return t
end

function _draco_raw_topology!(t::_DracoTraversal)
    bits = t.symbols::_DracoBits
    _draco_bits!(bits, 1) == 0 && return _DRACO_C
    return 1 | (Int(_draco_bits!(bits, 2)) << 1)
end

function _draco_topology!(t::_DracoTraversal)
    if t.kind == 0
        return _draco_raw_topology!(t)
    elseif t.kind == 1
        if t.predicted != -1 && _draco_bit!(t.prediction::_DracoBitAns)
            return t.last_symbol = t.predicted
        end
        return t.last_symbol = _draco_raw_topology!(t)
    end
    if t.context != -1
        n = t.counters[t.context + 1] -= 1
        n >= 0 || _draco_error("valence context is exhausted")
        id = Int(t.contexts[t.context + 1][n + 1])
        id <= 4 || _draco_error("topology symbol is invalid")
        return t.last_symbol = _DRACO_SYMBOL_TOPOLOGY[id + 1]
    end
    return t.last_symbol = t.version < _DRACO_V2_2 ? _draco_raw_topology!(t) : _DRACO_E
end

function _draco_active_corner!(t::_DracoTraversal, table::_DracoCorners, corner::Int)
    t.kind == 0 && return nothing
    val = t.valences
    v = _draco_vertex(table, corner) + 1
    n = _draco_vertex(table, _draco_next(corner)) + 1
    p = _draco_vertex(table, _draco_prev(corner)) + 1
    s = t.last_symbol
    if s == _DRACO_C || s == _DRACO_S
        val[n] += 1; val[p] += 1
    elseif s == _DRACO_R
        val[v] += 1; val[n] += 1; val[p] += 2
    elseif s == _DRACO_L
        val[v] += 1; val[n] += 2; val[p] += 1
    elseif s == _DRACO_E
        val[v] += 2; val[n] += 2; val[p] += 2
    end
    if t.kind == 1
        t.predicted = s == _DRACO_C || s == _DRACO_R ? (val[n] < 6 ? _DRACO_R : _DRACO_C) : -1
    else
        t.context = clamp(val[n], 2, 7) - 2
    end
    return nothing
end

# ---- Edgebreaker connectivity (mesh_edgebreaker_decoder_impl.cc) ----

struct _DracoSplit
    split::Int
    source::Int
    right::Bool
end

# DecodeHoleAndTopologySplitEvents. Hole events carry nothing the decoder uses.
function _draco_split_events(b::_DracoBuffer, nfaces::Int)
    splits = _DracoSplit[]
    n = _draco_count(b)
    n <= nfaces || _draco_error("topology split count is invalid")
    if n > 0 && b.version < _DRACO_V1_2
        for _ in 1:n
            split = Int(_draco_u32(b))
            source = Int(_draco_u32(b))
            push!(splits, _DracoSplit(split, source, _draco_u8(b) & 0x01 == 0x01))
        end
    elseif n > 0
        source = 0
        for _ in 1:n
            source += Int(_draco_varint(b))
            delta = Int(_draco_varint(b))
            delta <= source || _draco_error("topology split is invalid")
            push!(splits, _DracoSplit(source - delta, source, false))
        end
        bits = _DracoBits(b)
        width = b.version < _DRACO_V2_2 ? 2 : 1
        for i in 1:n
            e = splits[i]
            splits[i] = _DracoSplit(e.split, e.source, _draco_bits!(bits, width) & 1 == 1)
        end
        b.pos += _draco_bits_bytes(bits)
    end
    if b.version < _DRACO_V2_1
        nholes = _draco_count(b)
        for _ in 1:nholes
            b.version < _DRACO_V1_2 ? _draco_u32(b) : _draco_varint(b)
        end
    end
    return splits
end

# Rebuilds the faces from the symbol sequence; returns the number of vertices.
function _draco_rebuild!(t::_DracoCorners, hole::BitVector, trav::_DracoTraversal,
                         splits::Vector{_DracoSplit}, nsymbols::Int, compact::Bool)
    max_vertices = length(hole)
    nfaces = _draco_nfaces(t)
    V, leftmost = t.vertex, t.leftmost
    stack = Int[]
    split_corners = Dict{Int,Int}()
    removed = Int[]
    face = 0
    top() = isempty(stack) ? _draco_error("connectivity is invalid") : stack[end]
    for id in 0:(nsymbols - 1)
        corner = 3face
        face += 1
        symbol = _draco_topology!(trav)
        check_split = false
        if symbol == _DRACO_C
            a = top()
            x = _draco_vertex(t, _draco_next(a))
            b = _draco_next(leftmost[x + 1])
            (a != b && _draco_opposite(t, a) < 0 && b >= 0 && _draco_opposite(t, b) < 0) ||
                _draco_error("connectivity is invalid")
            _draco_link!(t, a, corner + 1)
            _draco_link!(t, b, corner + 2)
            a_prev = _draco_vertex(t, _draco_prev(a))
            b_next = _draco_vertex(t, _draco_next(b))
            (x != a_prev && x != b_next) || _draco_error("connectivity is invalid")
            V[corner + 1] = x
            V[corner + 2] = b_next
            V[corner + 3] = a_prev
            leftmost[a_prev + 1] = corner + 2
            hole[x + 1] = false
            stack[end] = corner
        elseif symbol == _DRACO_R || symbol == _DRACO_L
            a = top()
            _draco_opposite(t, a) < 0 || _draco_error("connectivity is invalid")
            opp, left, right = symbol == _DRACO_R ? (corner + 2, corner + 1, corner) :
                                                    (corner + 1, corner, corner + 2)
            _draco_link!(t, opp, a)
            length(leftmost) < max_vertices || _draco_error("vertex count is invalid")
            push!(leftmost, opp)
            V[opp + 1] = length(leftmost) - 1
            r = _draco_vertex(t, _draco_prev(a))
            V[right + 1] = r
            leftmost[r + 1] = right
            V[left + 1] = _draco_vertex(t, _draco_next(a))
            stack[end] = corner
            check_split = true
        elseif symbol == _DRACO_S
            b = top()
            pop!(stack)
            haskey(split_corners, id) && push!(stack, split_corners[id])
            a = top()
            (a != b && _draco_opposite(t, a) < 0 && _draco_opposite(t, b) < 0) ||
                _draco_error("connectivity is invalid")
            _draco_link!(t, a, corner + 2)
            _draco_link!(t, b, corner + 1)
            p = _draco_vertex(t, _draco_prev(a))
            V[corner + 1] = p
            V[corner + 2] = _draco_vertex(t, _draco_next(a))
            b_prev = _draco_vertex(t, _draco_prev(b))
            V[corner + 3] = b_prev
            leftmost[b_prev + 1] = corner + 2
            cn = _draco_next(b)
            n = _draco_vertex(t, cn)
            trav.kind == 0 || (trav.valences[p + 1] += trav.valences[n + 1])
            leftmost[p + 1] = leftmost[n + 1]
            first_cn = cn
            while cn >= 0
                V[cn + 1] = p
                cn = _draco_swing_left(t, cn)
                cn == first_cn && _draco_error("connectivity is invalid")
            end
            leftmost[n + 1] = -1
            compact && push!(removed, n)
            stack[end] = corner
        elseif symbol == _DRACO_E
            length(leftmost) + 3 <= max_vertices || _draco_error("vertex count is invalid")
            for k in 0:2
                push!(leftmost, corner + k)
                V[corner + k + 1] = length(leftmost) - 1
            end
            push!(stack, corner)
            check_split = true
        else
            _draco_error("topology symbol is invalid")
        end
        _draco_active_corner!(trav, t, corner)
        check_split || continue
        encoder_id = nsymbols - id - 1
        while !isempty(splits) && splits[end].source >= encoder_id
            e = pop!(splits)
            e.source == encoder_id || _draco_error("topology split is invalid")
            split_corners[nsymbols - e.split - 1] =
                e.right ? _draco_next(stack[end]) : _draco_prev(stack[end])
        end
    end
    while !isempty(stack)
        corner = pop!(stack)
        interior = trav.start_ans === nothing ?
            _draco_bits!(trav.start_bits::_DracoBits, 1) == 1 :
            _draco_bit!(trav.start_ans::_DracoBitAns)
        interior || continue
        face < nfaces || _draco_error("face count is invalid")
        n = _draco_vertex(t, _draco_next(corner))
        b = _draco_next(leftmost[n + 1])
        x = _draco_vertex(t, _draco_next(b))
        c = _draco_next(leftmost[x + 1])
        (corner != b && corner != c && b != c && b >= 0 && c >= 0 &&
         _draco_opposite(t, corner) < 0 && _draco_opposite(t, b) < 0 &&
         _draco_opposite(t, c) < 0) || _draco_error("connectivity is invalid")
        p = _draco_vertex(t, _draco_next(c))
        new = 3face
        face += 1
        _draco_link!(t, new, corner)
        _draco_link!(t, new + 1, b)
        _draco_link!(t, new + 2, c)
        V[new + 1] = x
        V[new + 2] = p
        V[new + 3] = n
        hole[x + 1] = hole[p + 1] = hole[n + 1] = false
    end
    face == nfaces || _draco_error("face count is invalid")
    nvertices = length(leftmost)
    # Without attribute connectivity the vertices merged away by S symbols are filled from the
    # end, so that vertex ids are the point ids.
    for v in removed
        src = nvertices - 1
        while leftmost[src + 1] < 0
            nvertices -= 1
            src = nvertices - 1
        end
        src < v && continue
        start = Int(leftmost[src + 1])
        c = start
        left = true
        while c >= 0
            V[c + 1] == src || _draco_error("connectivity is invalid")
            V[c + 1] = v
            c, left = _draco_around(t, start, c, left)
        end
        leftmost[v + 1] = leftmost[src + 1]
        leftmost[src + 1] = -1
        hole[v + 1] = hole[src + 1]
        hole[src + 1] = false
        nvertices -= 1
    end
    return nvertices
end

# VertexCornersIterator: the corners around a vertex, swinging left from `start` and, when
# that meets a boundary, right from it. -1 ends the walk.
Base.@propagate_inbounds function _draco_around(t::_DracoCorners, start::Int, c::Int, left::Bool)
    left || return _draco_swing_right(t, c), false
    n = _draco_swing_left(t, c)
    n < 0 && return _draco_swing_right(t, start), false
    return n == start ? -1 : n, true
end

# Whether any attribute has different values at two corners of one vertex.
function _draco_values_differ(seams::Vector{_DracoSeams}, a::Int, b::Int)
    for s in seams
        vertex = s.corners.vertex
        vertex[a + 1] == vertex[b + 1] || return true
    end
    return false
end

# AssignPointsToCorners: vertices split into one point per distinct set of attribute values.
function _draco_assign_points(t::_DracoCorners, hole::BitVector, seams::Vector{_DracoSeams},
                              nvertices::Int)
    isempty(seams) && return copy(t.vertex), nvertices
    faces = zeros(Int32, length(t.vertex))
    npoints = 0
    for v in eachindex(t.leftmost)
        c = Int(t.leftmost[v])
        c < 0 && continue
        first_c = c
        if !hole[v]
            for s in seams
                s.vertex_on_seam[v] || continue
                vert = s.corners.vertex[c + 1]
                act = _draco_swing_right(t, c)
                found = false
                while act != c
                    act >= 0 || _draco_error("attribute seams are invalid")
                    if s.corners.vertex[act + 1] != vert
                        first_c = act
                        found = true
                        break
                    end
                    act = _draco_swing_right(t, act)
                end
                found && break
            end
        end
        c = first_c
        faces[c + 1] = npoints
        npoints += 1
        prev = c
        c = _draco_swing_right(t, c)
        while c >= 0 && c != first_c
            if _draco_values_differ(seams, c, prev)
                faces[c + 1] = npoints
                npoints += 1
            else
                faces[c + 1] = faces[prev + 1]
            end
            prev = c
            c = _draco_swing_right(t, c)
        end
    end
    return faces, npoints
end

# ---- Attribute values ----

# The order in which an attribute's values are stored (MeshAttributeIndicesEncodingData and
# the point of each value), with the connectivity its predictions walk.
struct _DracoOrder
    corners::Union{Nothing,_DracoCorners}
    corner_of::Vector{Int32}    # corner of each value
    value_of::Vector{Int32}     # value of each vertex
    points::Vector{Int32}       # point of each value
end

mutable struct _DracoAttribute
    const type::Int             # 0 position, 1 normal, 2 color, 3 texture coordinate, 4 generic
    const data_type::Int
    const ncomp::Int
    const normalized::Bool
    const unique_id::Int
    coder::Int                  # 0 raw, 1 integer, 2 quantized, 3 octahedral normals
    point_map::Vector{Int32}    # value of each point; empty for the identity
    portable::Vector{Int32}     # integer values, before dequantization
    values::Any                 # Vector of the stored type, ncomp per value
    min::Vector{Float32}
    range::Float32
    bits::Int
end

const _DRACO_TYPES = (Int8, UInt8, Int16, UInt16, Int32, UInt32, Int64, UInt64, Float32,
                      Float64, Bool)

mutable struct _DracoTraverser
    const t::_DracoCorners
    const faces::Vector{Int32}
    const order::_DracoOrder
    const face_seen::BitVector
    const vertex_seen::BitVector
end

function _draco_visit!(w::_DracoTraverser, vertex::Int, corner::Int)
    w.vertex_seen[vertex + 1] && return false
    w.vertex_seen[vertex + 1] = true
    o = w.order
    push!(o.points, w.faces[corner + 1])
    push!(o.corner_of, corner)
    o.value_of[vertex + 1] = length(o.corner_of) - 1
    return true
end

_draco_seen(w::_DracoTraverser, corner::Int) = corner < 0 || w.face_seen[corner ÷ 3 + 1]

# DepthFirstTraverser and MaxPredictionDegreeTraverser over every face.
function _draco_order(t::_DracoCorners, faces::Vector{Int32}, by_degree::Bool)
    nv = length(t.leftmost)
    order = _DracoOrder(t, sizehint!(Int32[], nv), zeros(Int32, nv), sizehint!(Int32[], nv))
    w = _DracoTraverser(t, faces, order, falses(_draco_nfaces(t)), falses(nv))
    if by_degree
        degree = zeros(Int, nv)
        stacks = (Int[], Int[], Int[])
        for f in 0:(_draco_nfaces(t) - 1)
            _draco_walk_by_degree!(w, degree, stacks, 3f)
        end
    else
        stack = Int[]
        for f in 0:(_draco_nfaces(t) - 1)
            _draco_walk_depth_first!(w, stack, 3f)
        end
    end
    return order
end

function _draco_walk_depth_first!(w::_DracoTraverser, stack::Vector{Int}, corner::Int)
    _draco_seen(w, corner) && return nothing
    t = w.t
    empty!(stack)
    push!(stack, corner)
    n, p = _draco_next(corner), _draco_prev(corner)
    _draco_visit!(w, _draco_vertex(t, n), n)
    _draco_visit!(w, _draco_vertex(t, p), p)
    while !isempty(stack)
        c = stack[end]
        if _draco_seen(w, c)
            pop!(stack)
            continue
        end
        while true
            w.face_seen[c ÷ 3 + 1] = true
            v = _draco_vertex(t, c)
            if _draco_visit!(w, v, c)
                boundary = _draco_swing_left(t, t.leftmost[v + 1]) < 0
                if !boundary
                    c = _draco_opposite(t, _draco_next(c))
                    c >= 0 || _draco_error("connectivity is invalid")
                    continue
                end
            end
            right = _draco_opposite(t, _draco_next(c))
            left = _draco_opposite(t, _draco_prev(c))
            if _draco_seen(w, right)
                if _draco_seen(w, left)
                    pop!(stack)
                    break
                end
                c = left
            elseif _draco_seen(w, left)
                c = right
            else
                stack[end] = left
                push!(stack, right)
                break
            end
        end
    end
    return nothing
end

function _draco_walk_by_degree!(w::_DracoTraverser, degree::Vector{Int},
                                stacks::NTuple{3,Vector{Int}}, corner::Int)
    t = w.t
    isempty(degree) && return nothing
    push!(stacks[1], corner)
    best = 1
    for c in (_draco_next(corner), _draco_prev(corner), corner)
        _draco_visit!(w, _draco_vertex(t, c), c)
    end
    function priority(c)
        v = _draco_vertex(t, c) + 1
        w.vertex_seen[v] && return 1
        degree[v] += 1
        return degree[v] > 1 ? 2 : 3
    end
    while true
        level = findnext(!isempty, stacks, best)
        level === nothing && return nothing
        best = level
        c = pop!(stacks[best])
        _draco_seen(w, c) && continue
        while true
            w.face_seen[c ÷ 3 + 1] = true
            _draco_visit!(w, _draco_vertex(t, c), c)
            right = _draco_opposite(t, _draco_next(c))
            left = _draco_opposite(t, _draco_prev(c))
            right_seen = _draco_seen(w, right)
            if !_draco_seen(w, left)
                k = priority(left)
                if right_seen && k <= best
                    c = left
                    continue
                end
                push!(stacks[k], left)
                best = min(best, k)
            end
            if !right_seen
                k = priority(right)
                if k <= best
                    c = right
                    continue
                end
                push!(stacks[k], right)
                best = min(best, k)
            end
            break
        end
    end
end

# ---- Prediction transforms ----

# PredictionSchemeWrapDecodingTransform: values stay in [lo, hi] and wrap around it.
struct _DracoWrap
    lo::Int64
    hi::Int64
    span::Int64
end

function _DracoWrap(b::_DracoBuffer)
    lo = Int64(_draco_i32(b))
    hi = Int64(_draco_i32(b))
    (lo <= hi && hi - lo < typemax(Int32)) || _draco_error("value bounds are invalid")
    return _DracoWrap(lo, hi, hi - lo + 1)
end

@inline function _draco_wrap(w::_DracoWrap, predicted::Integer, correction::Int32)
    v = clamp(Int64(predicted), w.lo, w.hi) + Int64(correction)
    v > w.hi ? (v -= w.span) : v < w.lo && (v += w.span)
    return v % Int32
end

Base.@propagate_inbounds function _draco_restore!(w::_DracoWrap, out::Vector{Int32}, at::Int,
                                                  from::AbstractVector{Int32}, src::Int, n::Int)
    for c in 1:n
        out[at + c] = _draco_wrap(w, from[src + c], out[at + c])
    end
    return nothing
end

# OctahedronToolBox with the two octahedral decoding transforms.
struct _DracoOctahedron
    quantized::Int32            # max_quantized_value
    center::Int32
    canonical::Bool
end

function _DracoOctahedron(bits::Int, canonical::Bool=false)
    2 <= bits <= 30 || _draco_error("normal quantization is invalid")
    q = (Int32(1) << bits) - Int32(1)
    return _DracoOctahedron(q, (q - Int32(1)) ÷ Int32(2), canonical)
end

function _DracoOctahedron(b::_DracoBuffer, canonical::Bool)
    q = _draco_i32(b)
    (canonical || b.version < _DRACO_V2_2) && _draco_i32(b)    # center, unused
    (q > 0 && isodd(q)) || _draco_error("normal quantization is invalid")
    return _DracoOctahedron(32 - leading_zeros(q), canonical)
end

@inline _draco_in_diamond(o::_DracoOctahedron, s::Int32, t::Int32) =
    Int64(abs(s)) + Int64(abs(t)) <= o.center

@inline function _draco_invert_diamond(o::_DracoOctahedron, s::Int32, t::Int32)
    ss, st = s >= 0 && t >= 0 ? (Int32(1), Int32(1)) :
             s <= 0 && t <= 0 ? (Int32(-1), Int32(-1)) :
             (s > 0 ? Int32(1) : Int32(-1), t > 0 ? Int32(1) : Int32(-1))
    cs, ct = ss * o.center, st * o.center
    us, ut = s + s - cs, t + t - ct
    us, ut = ss * st >= 0 ? (-ut, -us) : (ut, us)
    return (us + cs) ÷ Int32(2), (ut + ct) ÷ Int32(2)
end

@inline _draco_mod_max(o::_DracoOctahedron, x::Int32) =
    x > o.center ? x - o.quantized : x < -o.center ? x + o.quantized : x

@inline _draco_rotate(s::Int32, t::Int32, n::Int) =
    n == 1 ? (t, -s) : n == 2 ? (-s, -t) : n == 3 ? (-t, s) : (s, t)

@inline function _draco_restore_normal(o::_DracoOctahedron, ps::Int32, pt::Int32, cs::Int32,
                                       ct::Int32)
    s, t = ps - o.center, pt - o.center
    inside = _draco_in_diamond(o, s, t)
    inside || ((s, t) = _draco_invert_diamond(o, s, t))
    turns = 0
    if o.canonical && !((s == 0 && t == 0) || (s < 0 && t <= 0))
        turns = s == 0 ? (t > 0 ? 3 : 1) : s > 0 ? (t >= 0 ? 2 : 1) : 3
        s, t = _draco_rotate(s, t, turns)
    end
    s = _draco_mod_max(o, s + cs)
    t = _draco_mod_max(o, t + ct)
    turns == 0 || ((s, t) = _draco_rotate(s, t, 4 - turns))
    inside || ((s, t) = _draco_invert_diamond(o, s, t))
    return s + o.center, t + o.center
end

# CanonicalizeIntegerVector, then IntegerVectorToQuantizedOctahedralCoords.
@inline function _draco_normal_scaled(o::_DracoOctahedron, x::Int64, y::Int64, z::Int64)
    total = abs(x) + abs(y) + abs(z)
    c = Int64(o.center)
    total == 0 && return c, Int64(0), Int64(0)
    x = x * c ÷ total
    y = y * c ÷ total
    r = c - abs(x) - abs(y)
    return x, y, z >= 0 ? r : -r
end

@inline function _draco_normal_coords(o::_DracoOctahedron, x::Int64, y::Int64, z::Int64)
    c = Int64(o.center)
    m = 2c
    if x >= 0
        s, t = y + c, z + c
    else
        s = y < 0 ? abs(z) : m - abs(z)
        t = z < 0 ? abs(y) : m - abs(y)
    end
    if (s == 0 && t == 0) || (s == 0 && t == m) || (s == m && t == 0)
        s = t = m
    elseif s == 0 && t > c
        t = 2c - t
    elseif s == m && t < c
        t = 2c - t
    elseif t == m && s < c
        s = 2c - s
    elseif t == 0 && s > c
        s = 2c - s
    end
    return s % Int32, t % Int32
end

# ---- Prediction schemes ----

@inline function _draco_parallelogram!(pred::AbstractVector{Int32}, base::Int, o::_DracoOrder,
                                       t::_DracoCorners, out::Vector{Int32}, value::Int,
                                       corner::Int, n::Int)
    opp = _draco_opposite(t, corner)
    opp < 0 && return false
    a = Int(o.value_of[_draco_vertex(t, opp) + 1])
    b = Int(o.value_of[_draco_vertex(t, _draco_next(opp)) + 1])
    c = Int(o.value_of[_draco_vertex(t, _draco_prev(opp)) + 1])
    (a < value && b < value && c < value) || return false
    for k in 1:n
        pred[base + k] = (Int64(out[b * n + k]) + Int64(out[c * n + k]) -
                          Int64(out[a * n + k])) % Int32
    end
    return true
end

function _draco_predict_delta!(out::Vector{Int32}, w::_DracoWrap, n::Int)
    isempty(out) && return nothing
    _draco_restore!(w, out, 0, zeros(Int32, n), 0, n)
    for at in n:n:(length(out) - n)
        _draco_restore!(w, out, at, out, at - n, n)
    end
    return nothing
end

function _draco_predict_delta!(out::Vector{Int32}, o::_DracoOctahedron)
    s = t = Int32(0)
    for at in 1:2:(length(out) - 1)
        s, t = _draco_restore_normal(o, s, t, out[at], out[at + 1])
        out[at] = s
        out[at + 1] = t
    end
    return nothing
end

function _draco_predict_parallelogram!(out::Vector{Int32}, w::_DracoWrap, o::_DracoOrder,
                                       t::_DracoCorners, n::Int)
    pred = zeros(Int32, n)
    _draco_restore!(w, out, 0, pred, 0, n)
    for p in 1:(length(o.corner_of) - 1)
        if _draco_parallelogram!(pred, 0, o, t, out, p, Int(o.corner_of[p + 1]), n)
            _draco_restore!(w, out, p * n, pred, 0, n)
        else
            _draco_restore!(w, out, p * n, out, (p - 1) * n, n)
        end
    end
    return nothing
end

# The mean of every available parallelogram around the corner (bitstreams before 2.2).
function _draco_predict_multi!(out::Vector{Int32}, w::_DracoWrap, o::_DracoOrder,
                               t::_DracoCorners, n::Int)
    sum, pred = zeros(Int32, n), zeros(Int32, n)
    _draco_restore!(w, out, 0, sum, 0, n)
    for p in 1:(length(o.corner_of) - 1)
        start = Int(o.corner_of[p + 1])
        corner = start
        count = 0
        fill!(sum, 0)
        while corner >= 0
            if _draco_parallelogram!(pred, 0, o, t, out, p, corner, n)
                sum .+= pred
                count += 1
            end
            corner = _draco_swing_right(t, corner)
            corner == start && break
        end
        if count == 0
            _draco_restore!(w, out, p * n, out, (p - 1) * n, n)
        else
            sum .= div.(sum, Int32(count))
            _draco_restore!(w, out, p * n, sum, 0, n)
        end
    end
    return nothing
end

# The mean of up to four parallelograms, those not flagged as crossing a crease.
function _draco_predict_constrained!(out::Vector{Int32}, w::_DracoWrap, o::_DracoOrder,
                                     t::_DracoCorners, n::Int, crease::Vector{BitVector})
    preds, sum = zeros(Int32, 4n), zeros(Int32, n)
    used = zeros(Int, 4)
    _draco_restore!(w, out, 0, sum, 0, n)
    for p in 1:(length(o.corner_of) - 1)
        start = Int(o.corner_of[p + 1])
        corner = start
        count = 0
        left = true
        while corner >= 0
            if _draco_parallelogram!(preds, count * n, o, t, out, p, corner, n)
                count += 1
                count == 4 && break
            end
            corner = left ? _draco_swing_left(t, corner) : _draco_swing_right(t, corner)
            corner == start && break
            if corner < 0 && left
                left = false
                corner = _draco_swing_right(t, start)
            end
        end
        kept = 0
        fill!(sum, 0)
        for i in 0:(count - 1)
            used[count] += 1
            used[count] <= length(crease[count]) || _draco_error("crease flags are truncated")
            crease[count][used[count]] && continue
            kept += 1
            for k in 1:n
                sum[k] += preds[i * n + k]
            end
        end
        if kept == 0
            _draco_restore!(w, out, p * n, out, (p - 1) * n, n)
        else
            sum .= div.(sum, Int32(kept))
            _draco_restore!(w, out, p * n, sum, 0, n)
        end
    end
    return nothing
end

# Positions a normal or texture-coordinate prediction reads: the integer values from
# bitstream 2.0 on, the dequantized ones before it.
struct _DracoPositions{T}
    values::Vector{T}
    map::Vector{Int32}
    points::Vector{Int32}
end

Base.@propagate_inbounds function _draco_position(p::_DracoPositions, value::Integer)
    point = p.points[value + 1]
    at = 3 * Int(isempty(p.map) ? point : p.map[point + 1])
    return p.values[at + 1], p.values[at + 2], p.values[at + 3]
end

_draco_int(v::Integer) = Int64(v)
_draco_int(v::AbstractFloat) = unsafe_trunc(Int64, v)
_draco_ints(p::NTuple{3,Any}) = (_draco_int(p[1]), _draco_int(p[2]), _draco_int(p[3]))

# math_utils.h IntSqrt, with its exact rounding.
function _draco_isqrt(x::UInt64)
    x == 0 && return x
    r = UInt64(1)
    y = x
    while y >= 2
        r *= 2
        y = y >> 2
    end
    while true
        r = (r + x ÷ r) ÷ 2
        r * r > x || return r
    end
end

# MeshPredictionSchemeTexCoordsPortablePredictor: the texture coordinate that maps the
# triangle conformally; `up` says on which side of the edge it lies.
function _draco_uv_portable(pos::_DracoPositions, out::Vector{Int32}, value::Int, next::Int,
                            prev::Int, orientations::BitVector)
    nu, nv = Int64(out[2next + 1]), Int64(out[2next + 2])
    pu, pv = Int64(out[2prev + 1]), Int64(out[2prev + 2])
    (nu == pu && nv == pv) && return Int32(pu), Int32(pv)
    tip = _draco_ints(_draco_position(pos, value))
    a = _draco_ints(_draco_position(pos, next))
    b = _draco_ints(_draco_position(pos, prev))
    pn = b .- a
    len2 = (pn[1] * pn[1] + pn[2] * pn[2] + pn[3] * pn[3]) % UInt64
    len2 == 0 && return nothing
    cn = tip .- a
    dot = pn[1] * cn[1] + pn[2] * cn[2] + pn[3] * cn[3]
    du, dv = pu - nu, pv - nv
    limit = UInt64(typemax(Int64))
    (max(abs(nu), abs(nv)) % UInt64 <= limit ÷ len2 &&
     abs(dot) <= typemax(Int64) ÷ max(abs(du), abs(dv)) &&
     abs(dot) <= typemax(Int64) ÷ max(abs(pn[1]), abs(pn[2]), abs(pn[3]))) ||
        _draco_error("texture coordinate prediction overflows")
    l = len2 % Int64
    xu, xv = nu * l + du * dot, nv * l + dv * dot
    x = a .+ div.(dot .* pn, l)
    cx = tip .- x
    cx2 = (cx[1] * cx[1] + cx[2] * cx[2] + cx[3] * cx[3]) % UInt64
    h = _draco_isqrt(cx2 * len2) % Int64
    cu, cv = dv * h, -du * h
    isempty(orientations) && _draco_error("texture coordinate orientations are truncated")
    u, v = pop!(orientations) ? (xu + cu, xv + cv) : (xu - cu, xv - cv)
    return div(u, l) % Int32, div(v, l) % Int32
end

_draco_floor_int(x::Float32) = (f = floor(Float64(x) + 0.5);
    isnan(f) || f > typemax(Int32) || f < typemin(Int32) ? typemin(Int32) : unsafe_trunc(Int32, f))

# MeshPredictionSchemeTexCoordsDecoder, its single-precision predecessor.
function _draco_uv_float(pos::_DracoPositions, out::Vector{Int32}, value::Int, next::Int,
                         prev::Int, orientations::BitVector, version::UInt16)
    nu, nv = Float32(out[2next + 1]), Float32(out[2next + 2])
    pu, pv = Float32(out[2prev + 1]), Float32(out[2prev + 2])
    if nu == pu && nv == pv
        cut(x) = x > typemax(Int32) ? typemin(Int32) : unsafe_trunc(Int32, x)
        return cut(Float64(pu)), cut(Float64(pv))
    end
    tip = Float32.(_draco_position(pos, value))
    a = Float32.(_draco_position(pos, next))
    pn = Float32.(_draco_position(pos, prev)) .- a
    cn = tip .- a
    len2 = pn[1] * pn[1] + pn[2] * pn[2] + pn[3] * pn[3]
    s = t = 0.0f0
    if version < _DRACO_V1_2 || len2 > 0
        s = (pn[1] * cn[1] + pn[2] * cn[2] + pn[3] * cn[3]) / len2
        d = cn .- pn .* s
        t = sqrt((d[1] * d[1] + d[2] * d[2] + d[3] * d[3]) / len2)
    end
    du, dv = pu - nu, pv - nv
    us, ut = du * s + nu, du * t
    vs, vt = dv * s + nv, dv * t
    isempty(orientations) && _draco_error("texture coordinate orientations are truncated")
    u, v = pop!(orientations) ? (us - vt, vs + ut) : (us + vt, vs - ut)
    return _draco_floor_int(u), _draco_floor_int(v)
end

function _draco_predict_uv!(out::Vector{Int32}, w::_DracoWrap, o::_DracoOrder, t::_DracoCorners,
                            pos::_DracoPositions, orientations::BitVector, portable::Bool,
                            version::UInt16)
    for p in 0:(length(o.corner_of) - 1)
        corner = Int(o.corner_of[p + 1])
        next = Int(o.value_of[_draco_vertex(t, _draco_next(corner)) + 1])
        prev = Int(o.value_of[_draco_vertex(t, _draco_prev(corner)) + 1])
        uv = nothing
        if next < p && prev < p
            uv = portable ? _draco_uv_portable(pos, out, p, next, prev, orientations) :
                 _draco_uv_float(pos, out, p, next, prev, orientations, version)
        end
        if uv === nothing
            src = next < p ? next : p - 1
            uv = src >= 0 ? (out[2src + 1], out[2src + 2]) : (Int32(0), Int32(0))
        end
        out[2p + 1] = _draco_wrap(w, uv[1], out[2p + 1])
        out[2p + 2] = _draco_wrap(w, uv[2], out[2p + 2])
    end
    return nothing
end

# MeshPredictionSchemeGeometricNormalDecoder: the area-weighted normal of the faces around
# the vertex, or of one face, flipped when the stream says so.
function _draco_predict_normals!(out::Vector{Int32}, oct::_DracoOctahedron, o::_DracoOrder,
                                 t::_DracoCorners, pos::_DracoPositions, one_triangle::Bool,
                                 flips::_DracoBitAns)
    at(c) = _draco_ints(_draco_position(pos, o.value_of[_draco_vertex(t, c) + 1]))
    for p in 0:(length(o.corner_of) - 1)
        start = Int(o.corner_of[p + 1])
        center = at(start)
        x = y = z = Int64(0)
        c = start
        left = true
        while c >= 0
            from = one_triangle ? start : c
            a = at(_draco_next(from)) .- center
            b = at(_draco_prev(from)) .- center
            x += a[2] * b[3] - a[3] * b[2]
            y += a[3] * b[1] - a[1] * b[3]
            z += a[1] * b[2] - a[2] * b[1]
            c, left = _draco_around(t, start, c, left)
        end
        total = Int128(abs(Int128(x))) + abs(Int128(y)) + abs(Int128(z))
        total = total > typemax(Int64) ? typemax(Int64) : Int64(total)
        one_triangle && (total = Int64(total % Int32))
        if total > 1 << 29
            q = total ÷ (1 << 29)
            x, y, z = div(x, q), div(y, q), div(z, q)
        end
        x, y, z = _draco_normal_scaled(oct, Int64(x % Int32), Int64(y % Int32), Int64(z % Int32))
        _draco_bit!(flips) && ((x, y, z) = (-x, -y, -z))
        s, u = _draco_normal_coords(oct, x, y, z)
        s, u = _draco_restore_normal(oct, s, u, out[2p + 1], out[2p + 2])
        out[2p + 1] = s
        out[2p + 2] = u
    end
    return nothing
end

# ---- Attribute decoding (sequential_*_attribute_decoder.cc) ----

function _draco_orientations(b::_DracoBuffer, n::Int)
    r = _DracoBitAns(b)
    flags = BitVector(undef, n)
    last = true
    for i in 1:n
        _draco_bit!(r) || (last = !last)
        flags[i] = last
    end
    return flags
end

function _draco_positions(attributes::Vector{_DracoAttribute}, o::_DracoOrder, version::UInt16)
    k = findfirst(a -> a.type == 0, attributes)
    k === nothing && _draco_error("a prediction needs positions, which the data lacks")
    a = attributes[k]
    a.ncomp == 3 || _draco_error("positions need three components")
    if version < _DRACO_V2_0
        a.values === nothing && _draco_error("positions are stored after their use")
        return _DracoPositions(a.values, a.point_map, o.points)
    end
    isempty(a.portable) && _draco_error("positions are stored after their use")
    return _DracoPositions(a.portable, a.point_map, o.points)
end

function _draco_transform_header!(a::_DracoAttribute, b::_DracoBuffer)
    if a.coder == 2
        a.min = [_draco_f32(b) for _ in 1:a.ncomp]
        a.range = _draco_f32(b)
        a.bits = Int(_draco_u8(b))
        1 <= a.bits <= 30 || _draco_error("attribute quantization is invalid")
    elseif a.coder == 3
        a.bits = Int(_draco_u8(b))
        2 <= a.bits <= 30 || _draco_error("normal quantization is invalid")
    end
    return nothing
end

function _draco_decode_integers!(a::_DracoAttribute, b::_DracoBuffer, o::_DracoOrder,
                                 attributes::Vector{_DracoAttribute})
    method = Int(_draco_i8(b))
    -2 <= method < 7 && method != -1 || _draco_error("unknown prediction scheme $method")
    transform = method == -2 ? -1 : Int(_draco_i8(b))
    -1 <= transform < 4 || _draco_error("unknown prediction transform $transform")
    normals = a.coder == 3
    # A transform the value type has no use for means that the values are not predicted.
    predicted = method != -2 && (normals ? transform in (2, 3) : transform == 1)
    b.version < _DRACO_V2_0 && _draco_transform_header!(a, b)

    n = normals ? 2 : a.ncomp
    nvalues = _checked_mul_int(length(o.points), n, "Draco attribute")
    if _draco_u8(b) > 0
        out = reinterpret(Int32, _draco_symbols(b, nvalues, n))
        values = Vector{Int32}(out)
    else
        width = Int(_draco_u8(b))
        width <= 4 || _draco_error("integer width $width is invalid")
        _draco_need(b, _checked_mul_int(width, nvalues, "Draco attribute"))
        values = Int32[(_draco_uint(b, width) % UInt32) % Int32 for _ in 1:nvalues]
    end
    if !(predicted && normals)
        @inbounds for i in eachindex(values)
            values[i] = _draco_signed(values[i] % UInt32)
        end
    end
    predicted && _draco_predict!(values, a, b, o, attributes, method, transform, n)
    a.portable = values
    return nothing
end

function _draco_predict!(values::Vector{Int32}, a::_DracoAttribute, b::_DracoBuffer,
                         o::_DracoOrder, attributes::Vector{_DracoAttribute}, method::Int,
                         transform::Int, n::Int)
    t = o.corners
    if a.coder == 3
        if method == 6 && t !== nothing
            pos = _draco_positions(attributes, o, b.version)
            oct = _DracoOctahedron(b, transform == 3)
            one_triangle = false
            if b.version < _DRACO_V2_2
                mode = _draco_u8(b)
                mode <= 1 || _draco_error("unknown normal prediction mode $mode")
                one_triangle = mode == 0
            end
            _draco_predict_normals!(values, oct, o, t, pos, one_triangle, _DracoBitAns(b))
        else
            _draco_predict_delta!(values, _DracoOctahedron(b, transform == 3))
        end
        return nothing
    end
    if t === nothing || method == 0
        _draco_predict_delta!(values, _DracoWrap(b), n)
    elseif method == 1
        _draco_predict_parallelogram!(values, _DracoWrap(b), o, t, n)
    elseif method == 2
        _draco_predict_multi!(values, _DracoWrap(b), o, t, n)
    elseif method == 4
        b.version < _DRACO_V2_2 && _draco_u8(b) != 0 &&
            _draco_error("unknown parallelogram selection mode")
        crease = BitVector[]
        for _ in 1:4
            nflags = Int(_draco_varint(b))
            nflags <= length(t.vertex) || _draco_error("crease flags are invalid")
            if nflags == 0
                push!(crease, falses(0))
            else
                r = _DracoBitAns(b)
                push!(crease, BitVector(_draco_bit!(r) for _ in 1:nflags))
            end
        end
        _draco_predict_constrained!(values, _DracoWrap(b), o, t, n, crease)
    elseif method == 3 || method == 5
        n == 2 || _draco_error("texture coordinates need two components")
        pos = _draco_positions(attributes, o, b.version)
        count = method == 5 ? Int(_draco_i32(b)) : _draco_count(b, _DRACO_V2_2)
        0 <= count <= (method == 5 ? length(values) : length(t.vertex)) ||
            _draco_error("texture coordinate orientations are invalid")
        orientations = _draco_orientations(b, count)
        _draco_predict_uv!(values, _DracoWrap(b), o, t, pos, orientations, method == 5,
                           b.version)
    else
        _draco_error("prediction scheme $method does not apply to this attribute")
    end
    return nothing
end

# TransformAttributeToOriginalFormat.
function _draco_store_values!(a::_DracoAttribute)
    if a.coder == 1
        1 <= a.data_type <= 6 || _draco_error("integer attribute has a non-integer type")
        a.values = _draco_convert(_DRACO_TYPES[a.data_type], a.portable)
    elseif a.coder == 2
        delta = a.range / Float32((Int32(1) << a.bits) - Int32(1))
        out = Vector{Float32}(undef, length(a.portable))
        lo, n = a.min, a.ncomp
        @inbounds for i in 0:(length(out) ÷ n - 1), c in 1:n
            out[i * n + c] = Float32(a.portable[i * n + c]) * delta + lo[c]
        end
        a.values = out
    elseif a.coder == 3
        a.values = _draco_unit_normals(a.portable, a.bits)
    end
    return nothing
end

_draco_convert(::Type{T}, v::Vector{Int32}) where {T} = T[x % T for x in v]

# OctahedronToolBox::QuantizedOctahedralCoordsToUnitVector.
function _draco_unit_normals(coords::Vector{Int32}, bits::Int)
    scale = 2.0f0 / Float32((Int32(1) << bits) - Int32(2))
    n = length(coords) ÷ 2
    out = Vector{Float32}(undef, 3n)
    @inbounds for i in 0:(n - 1)
        y = Float32(coords[2i + 1]) * scale - 1.0f0
        z = Float32(coords[2i + 2]) * scale - 1.0f0
        x = 1.0f0 - abs(y) - abs(z)
        fold = max(-x, 0.0f0)
        y += y < 0 ? fold : -fold
        z += z < 0 ? fold : -fold
        len2 = x * x + y * y + z * z
        d = len2 < 1.0e-6 ? 0.0f0 : 1.0f0 / sqrt(len2)
        out[3i + 1] = x * d
        out[3i + 2] = y * d
        out[3i + 3] = z * d
    end
    return out
end

function _draco_read_attribute(b::_DracoBuffer)
    type, data_type, ncomp, normalized = (Int(_draco_u8(b)) for _ in 1:4)
    type <= 8 || _draco_error("unknown attribute type $type")
    1 <= data_type <= length(_DRACO_TYPES) || _draco_error("unknown data type $data_type")
    ncomp > 0 || _draco_error("attribute has no components")
    id = b.version < _DRACO_V1_3 ? Int(_draco_uint(b, 2)) : Int(_draco_varint(b))
    return _DracoAttribute(type, data_type, ncomp, normalized > 0, id, 0, Int32[], Int32[],
                           nothing, Float32[], 0.0f0, 0)
end

# AttributesDecoder::DecodeAttributesDecoderData, then (SequentialAttributeDecodersController)
# the coder of each attribute in the group.
function _draco_attribute_headers(b::_DracoBuffer)
    n = _draco_count(b)
    0 < n <= 5 * _draco_remaining(b) || _draco_error("attribute count is invalid")
    return [_draco_read_attribute(b) for _ in 1:n]
end

function _draco_attribute_group(b::_DracoBuffer)
    group = _draco_attribute_headers(b)
    for a in group
        a.coder = Int(_draco_u8(b))
        a.coder <= 3 || _draco_error("unknown attribute coder $(a.coder)")
        a.coder < 2 || _DRACO_TYPES[a.data_type] === Float32 ||
            _draco_error("quantized attributes must be 32-bit floats")
        a.coder != 3 || a.ncomp == 3 || _draco_error("normals need three components")
    end
    return group
end

function _draco_decode_group!(group::Vector{_DracoAttribute}, b::_DracoBuffer, o::_DracoOrder,
                              point_map::Vector{Int32}, attributes::Vector{_DracoAttribute})
    legacy = b.version < _DRACO_V2_0
    for a in group
        a.point_map = point_map
    end
    for a in group
        if a.coder == 0
            T = _DRACO_TYPES[a.data_type]
            a.values = _draco_raw_values(T, b, _checked_mul_int(length(o.points), a.ncomp,
                                                                "Draco attribute"))
            # A raw integer position can still be the parent of a prediction.
            a.type == 0 && T <: Integer && T !== Bool && sizeof(T) <= 4 &&
                (a.portable = Int32[x % Int32 for x in a.values])
        else
            _draco_decode_integers!(a, b, o, attributes)
            legacy && _draco_store_values!(a)
        end
    end
    legacy && return nothing
    for a in group
        _draco_transform_header!(a, b)
    end
    foreach(_draco_store_values!, group)
    return nothing
end

function _draco_raw_values(::Type{T}, b::_DracoBuffer, n::Int) where {T}
    size = sizeof(T)
    _draco_need(b, _checked_mul_int(n, size, "Draco attribute"))
    T === Bool && return Bool[_draco_u8(b) != 0 for _ in 1:n]
    out = Vector{T}(undef, n)
    copyto!(reinterpret(UInt8, out), 1, b.data, b.pos + 1, n * size)
    b.pos += n * size
    return ENDIAN_BOM == 0x04030201 ? out : map!(ltoh, out, out)
end

# ---- Geometry ----

"""Decoded Draco geometry: 0-based point indices of the triangles and the attributes."""
struct _DracoGeometry
    npoints::Int
    faces::Vector{Int32}
    attributes::Vector{_DracoAttribute}
end

# MetadataDecoder::DecodeGeometryMetadata; its entries are skipped.
function _draco_skip_metadata!(b::_DracoBuffer)
    for _ in 1:Int(_draco_varint(b))
        _draco_varint(b)
        _draco_skip_metadata_tree!(b)
    end
    _draco_skip_metadata_tree!(b)
    return nothing
end

function _draco_skip_bytes!(b::_DracoBuffer, n::Int)
    _draco_need(b, n)
    b.pos += n
    return nothing
end

function _draco_skip_metadata_tree!(b::_DracoBuffer)
    pending = 1
    named = false
    while pending > 0
        pending -= 1
        named && _draco_skip_bytes!(b, Int(_draco_u8(b)))
        named = true
        for _ in 1:Int(_draco_varint(b))
            _draco_skip_bytes!(b, Int(_draco_u8(b)))
            _draco_skip_bytes!(b, Int(_draco_varint(b)))
        end
        children = Int(_draco_varint(b))
        children <= _draco_remaining(b) || _draco_error("metadata is truncated")
        pending += children
    end
    return nothing
end

_draco_decode(bytes::AbstractVector{UInt8}) = _draco_decode(Vector{UInt8}(bytes))

function _draco_decode(bytes::Vector{UInt8})
    try
        return _draco_decode_geometry(bytes)
    catch err
        # Indices read from a corrupt stream fail their bounds or conversion checks.
        err isa Union{BoundsError,InexactError,OverflowError} || rethrow()
        _draco_error("data is corrupt")
    end
end

function _draco_decode_geometry(bytes::Vector{UInt8})
    (length(bytes) >= 11 && view(bytes, 1:5) == b"DRACO") ||
        _draco_error("data does not start with a Draco header")
    major, minor, geometry, method = bytes[6], bytes[7], bytes[8], bytes[9]
    flags = UInt16(bytes[10]) | (UInt16(bytes[11]) << 8)
    version = (UInt16(major) << 8) | UInt16(minor)
    geometry <= 1 || _draco_error("unknown geometry type $geometry")
    newest = geometry == 1 ? _DRACO_V2_2 : 0x0203
    0x0100 <= version <= newest || _draco_error("bitstream version $major.$minor is not supported")
    b = _DracoBuffer(bytes, 11, version)
    version >= _DRACO_V1_3 && flags & 0x8000 != 0 && _draco_skip_metadata!(b)
    geometry == 1 || return _draco_decode_points(b, method)
    method == 0 && return _draco_decode_sequential(b)
    method == 1 && return _draco_decode_edgebreaker(b)
    _draco_error("unknown mesh encoding $method")
end

# MeshSequentialDecoder.
function _draco_decode_sequential(b::_DracoBuffer)
    nfaces = _draco_count(b, _DRACO_V2_2)
    npoints = _draco_count(b, _DRACO_V2_2)
    (nfaces <= _draco_remaining(b) ÷ 3 && npoints <= _draco_count_limit(length(b.data))) ||
        _draco_error("face or point count is invalid")
    n = 3nfaces
    faces = Vector{Int32}(undef, n)
    if _draco_u8(b) == 0
        symbols = _draco_symbols(b, n, 1)
        last = Int64(0)
        for i in 1:n
            s = symbols[i]
            last += isodd(s) ? -Int64(s >> 1) : Int64(s >> 1)
            0 <= last < npoints || _draco_error("point index is invalid")
            faces[i] = last
        end
    else
        wide = npoints < 256 ? 1 : npoints < 65536 ? 2 :
               npoints < 1 << 21 && b.version >= _DRACO_V2_2 ? 0 : 4
        for i in 1:n
            p = wide == 0 ? _draco_varint(b) : _draco_uint(b, wide)
            p < npoints || _draco_error("point index is invalid")
            faces[i] = p
        end
    end
    return _DracoGeometry(npoints, faces, _draco_linear_attributes(b, npoints))
end

# Attributes stored in point order.
function _draco_linear_attributes(b::_DracoBuffer, npoints::Int)
    groups = [_draco_attribute_group(b) for _ in 1:Int(_draco_u8(b))]
    attributes = reduce(vcat, groups; init=_DracoAttribute[])
    order = _DracoOrder(nothing, Int32[], Int32[], Int32.(0:(npoints - 1)))
    for group in groups
        _draco_decode_group!(group, b, order, Int32[], attributes)
    end
    return attributes
end

# PointCloudSequentialDecoder and PointCloudKdTreeDecoder.
function _draco_decode_points(b::_DracoBuffer, method::UInt8)
    method <= 1 || _draco_error("unknown point cloud encoding $method")
    npoints = Int(_draco_i32(b))
    0 <= npoints <= _draco_count_limit(length(b.data)) || _draco_error("point count is invalid")
    attributes = method == 0 ? _draco_linear_attributes(b, npoints) :
                 _draco_tree_attributes(b, npoints)
    return _DracoGeometry(npoints, Int32[], attributes)
end

# ---- k-d tree point clouds (dynamic_integer_points_kd_tree_decoder.h) ----

# DirectBitDecoder: 32-bit little-endian words read from their high bits.
mutable struct _DracoDirectBits
    const data::Vector{UInt8}
    const start::Int
    const nbits::Int
    offset::Int
end

function _DracoDirectBits(b::_DracoBuffer)
    size = Int(_draco_u32(b))
    (size > 0 && size % 4 == 0) || _draco_error("bit block size is invalid")
    _draco_need(b, size)
    r = _DracoDirectBits(b.data, b.pos, 8size, 0)
    b.pos += size
    return r
end

function _draco_bits!(r::_DracoDirectBits, n::Int)
    n <= r.nbits - r.offset || _draco_error("bit block is truncated")
    v = UInt32(0)
    while n > 0
        word = r.start + 4 * (r.offset >> 5)
        used = r.offset & 31
        take = min(n, 32 - used)
        w = UInt32(0)
        @inbounds for i in 1:4
            w |= UInt32(r.data[word + i]) << (8 * (i - 1))
        end
        v = (v << take) | ((w << used) >> (32 - take))
        r.offset += take
        n -= take
    end
    return v
end

# The split sizes: direct bits below compression level 2, one adaptive coder below level 4,
# and one for each bit position (FoldedBit32Decoder) from there on.
struct _DracoNumbers
    direct::Union{Nothing,_DracoDirectBits}
    coders::Vector{_DracoBitAns}
end

function _DracoNumbers(b::_DracoBuffer, level::Int)
    level < 2 && return _DracoNumbers(_DracoDirectBits(b), _DracoBitAns[])
    level < 4 && return _DracoNumbers(nothing, [_DracoBitAns(b)])
    coders = [_DracoBitAns(b) for _ in 1:32]
    _DracoBitAns(b)                                  # single bits, unused by the tree
    return _DracoNumbers(nothing, coders)
end

function _draco_bits!(r::_DracoNumbers, n::Int)
    r.direct === nothing || return _draco_bits!(r.direct::_DracoDirectBits, n)
    v = UInt32(0)
    folded = length(r.coders) > 1
    for i in 1:n
        v = (v << 1) | UInt32(_draco_bit!(r.coders[folded ? i : 1]))
    end
    return v
end

# DynamicIntegerPointsKdTreeDecoder::DecodePoints: `dims` unsigned coordinates per point.
function _draco_tree_points(b::_DracoBuffer, level::Int, dims::Int, npoints::Int)
    out = zeros(UInt32, dims, npoints)
    width = Int(_draco_u32(b))
    width <= 32 || _draco_error("coordinate width is invalid")
    Int(_draco_u32(b)) == npoints || _draco_error("point count is invalid")
    npoints == 0 && return out
    numbers = _DracoNumbers(b, level)
    remaining = _DracoDirectBits(b)
    axes = _DracoDirectBits(b)
    halves = _DracoDirectBits(b)
    base, levels = zeros(UInt32, dims), zeros(Int, dims)
    undo = NTuple{4,Int}[]                           # depth, axis, old level, old base
    stack = [(npoints, 1, 0)]                        # points, last axis, depth
    depth = 0
    done = 0
    while !isempty(stack)
        count, last_axis, at = pop!(stack)
        if at != depth
            at < depth || _draco_error("point tree is invalid")
            while !isempty(undo)
                d, axis, old_level, old_base = undo[end]
                d < at && break
                base[axis] = old_base % UInt32
                d == at && break
                levels[axis] = old_level
                pop!(undo)
            end
            depth = at
        end
        axis = level < 6 ? mod1(last_axis + 1, dims) :
               count < 64 ? argmin(levels) : Int(_draco_bits!(axes, 4)) + 1
        axis <= dims || _draco_error("point tree axis is invalid")
        bits_left = width - levels[axis]
        if bits_left == 0 || count <= 2
            count <= npoints - done || _draco_error("point tree is invalid")
            for _ in 1:count
                done += 1
                for k in 0:(dims - 1)
                    d = mod1(axis + k, dims)
                    n = bits_left == 0 ? 0 : width - levels[d]
                    out[d, done] = n == 0 ? base[d] : base[d] | _draco_bits!(remaining, n)
                end
            end
            continue
        end
        number = Int(_draco_bits!(numbers, 8 * sizeof(Int) - 1 - leading_zeros(count)))
        first_half = count ÷ 2 - number
        first_half >= 0 || _draco_error("point tree is invalid")
        second_half = count - first_half
        first_half != second_half && _draco_bits!(halves, 1) == 0 &&
            ((first_half, second_half) = (second_half, first_half))
        push!(undo, (depth, axis, levels[axis], Int(base[axis])))
        levels[axis] += 1
        base[axis] += UInt32(1) << (bits_left - 1)
        first_half > 0 && push!(stack, (first_half, axis, depth))
        second_half > 0 && push!(stack, (second_half, axis, depth + 1))
        depth += 1
    end
    done == npoints || _draco_error("point count is invalid")
    return out
end

# KdTreeAttributesDecoder, for bitstream 2.3.
function _draco_tree_attributes(b::_DracoBuffer, npoints::Int)
    b.version >= 0x0203 ||
        _draco_error("k-d tree point clouds before bitstream 2.3 are not supported")
    groups = [_draco_attribute_headers(b) for _ in 1:Int(_draco_u8(b))]
    for group in groups
        level = Int(_draco_u8(b))
        level <= 6 || _draco_error("unknown point tree compression level $level")
        all(a -> a.data_type <= 6 || a.data_type == 9, group) ||
            _draco_error("a point tree stores integers up to 32 bits and 32-bit floats")
        dims = sum(a -> a.ncomp, group)
        _checked_mul_int(dims, npoints, "Draco point cloud") <=
            64 * _draco_count_limit(length(b.data)) || _draco_error("point count is invalid")
        points = _draco_tree_points(b, level, dims, npoints)
        for a in group
            a.data_type == 9 || continue
            a.coder = 2
            _draco_transform_header!(a, b)
        end
        signed = [a.data_type in (1, 3, 5) ?
                  Int32[_draco_signed(_draco_varint(b) % UInt32) for _ in 1:a.ncomp] : Int32[]
                  for a in group]
        row = 0
        for (a, low) in zip(group, signed)
            part = vec(points[(row + 1):(row + a.ncomp), :])
            row += a.ncomp
            if a.data_type == 9
                a.portable = Int32[x % Int32 for x in part]
                _draco_store_values!(a)
            else
                a.values = _draco_tree_integers(_DRACO_TYPES[a.data_type], part, low)
            end
        end
    end
    return reduce(vcat, groups; init=_DracoAttribute[])
end

_draco_signed(u::UInt32) = ((u >> 1) ⊻ (0x00000000 - (u & 0x00000001))) % Int32

# Signed values are stored as their distance above a minimum for each component.
function _draco_tree_integers(::Type{T}, part::Vector{UInt32}, low::Vector{Int32}) where {T}
    isempty(low) && return T[x % T for x in part]
    n = length(low)
    return T[((part[i] % unsigned(T)) % Int32 + low[mod1(i, n)]) % T for i in eachindex(part)]
end

# MeshEdgebreakerDecoder.
function _draco_decode_edgebreaker(b::_DracoBuffer)
    kind = Int(_draco_u8(b))
    (kind == 0 || kind == 2 || (kind == 1 && b.version < _DRACO_V2_2)) ||
        _draco_error("unknown edgebreaker traversal $kind")
    b.version < _DRACO_V2_2 && _draco_count(b)        # vertices added by the encoder, unused
    nencoded = _draco_count(b)
    nfaces = _draco_count(b)
    nfaces <= _draco_count_limit(length(b.data)) || _draco_error("face count is invalid")
    (nencoded <= 3nfaces && nencoded * (nencoded - 1) ÷ 2 >= 3nfaces ÷ 2) ||
        _draco_error("vertex count is invalid")
    nattributes = Int(_draco_u8(b))
    nattributes * nfaces <= 8 * _draco_count_limit(length(b.data)) ||
        _draco_error("attribute connectivity count is invalid")
    nsymbols = _draco_count(b)
    nsymbols <= nfaces <= nsymbols + nsymbols ÷ 3 || _draco_error("symbol count is invalid")
    nsplits = _draco_count(b)
    nsplits <= nsymbols || _draco_error("split symbol count is invalid")
    nvertices = nencoded + nsplits

    split_bytes = 0
    if b.version < _DRACO_V2_2
        size = _draco_count(b)
        0 < size <= _draco_remaining(b) || _draco_error("connectivity size is invalid")
        events = _draco_fork(b, b.pos + size)
        splits = _draco_split_events(events, nfaces)
        split_bytes = events.pos - (b.pos + size)
    else
        splits = _draco_split_events(b, nfaces)
    end
    traversal = _draco_traversal(b, kind, nvertices, nfaces, nattributes)
    table = _DracoCorners(nfaces)
    sizehint!(table.leftmost, nvertices)
    hole = trues(nvertices)
    nconnected = _draco_rebuild!(table, hole, traversal, splits, nsymbols, nattributes == 0)
    b.pos += split_bytes

    seams = [_DracoSeams() for _ in 1:nattributes]
    _draco_read_seams!(seams, table, traversal.seams, b.version < _DRACO_V2_1)
    for s in seams
        _draco_build_seams!(s, table)
    end
    faces, npoints = _draco_assign_points(table, hole, seams, nconnected)
    return _DracoGeometry(npoints, faces,
                          _draco_mesh_attributes(b, table, seams, faces, npoints))
end

# DecodeAttributeConnectivitiesOnFace: boundary edges are seams of every attribute, interior
# edges carry one bit per attribute, read once (twice before bitstream 2.1).
function _draco_read_seams!(seams::Vector{_DracoSeams}, t::_DracoCorners,
                            bits::Vector{_DracoBitAns}, legacy::Bool)
    isempty(seams) && return nothing
    for f in 0:(_draco_nfaces(t) - 1), corner in (3f, 3f + 1, 3f + 2)
        opp = _draco_opposite(t, corner)
        if opp < 0
            for s in seams
                push!(s.seam_corners, corner)
            end
        elseif legacy || opp ÷ 3 >= f
            for i in eachindex(seams)
                _draco_bit!(bits[i]) && push!(seams[i].seam_corners, corner)
            end
        end
    end
    return nothing
end

function _draco_mesh_attributes(b::_DracoBuffer, table::_DracoCorners,
                                seams::Vector{_DracoSeams}, faces::Vector{Int32}, npoints::Int)
    ngroups = Int(_draco_u8(b))
    sources = Tuple{_DracoCorners,Bool}[]
    position_claimed = false
    for _ in 1:ngroups
        id = Int(_draco_i8(b))
        per_corner = _draco_u8(b) != 0
        by_degree = false
        if b.version >= _DRACO_V1_2
            m = _draco_u8(b)
            m <= 1 || _draco_error("unknown traversal method $m")
            by_degree = m == 1
        end
        if id >= 0
            id < length(seams) || _draco_error("attribute connectivity is missing")
            seams[id + 1].claimed && _draco_error("attribute connectivity is used twice")
            seams[id + 1].claimed = true
        else
            position_claimed && _draco_error("position connectivity is used twice")
            position_claimed = true
        end
        if per_corner
            (id >= 0 && !by_degree) || _draco_error("attribute traversal is invalid")
            push!(sources, (seams[id + 1].corners, false))
        else
            push!(sources, (table, by_degree))
        end
    end
    groups = [_draco_attribute_group(b) for _ in 1:ngroups]
    attributes = reduce(vcat, groups; init=_DracoAttribute[])
    for (group, (corners, by_degree)) in zip(groups, sources)
        order = _draco_order(corners, faces, by_degree)
        point_map = zeros(Int32, npoints)
        for c in eachindex(faces)
            value = order.value_of[corners.vertex[c] + 1]
            value < npoints || _draco_error("attribute connectivity is invalid")
            point_map[faces[c] + 1] = value
        end
        _draco_decode_group!(group, b, order, point_map, attributes)
    end
    return attributes
end

# The values of an attribute in point order, ncomp per point, in their stored type.
_draco_point_values(a::_DracoAttribute, npoints::Int) =
    _draco_expand(a.values, a.point_map, a.ncomp, npoints)

function _draco_expand(values::Vector{T}, map::Vector{Int32}, n::Int, npoints::Int) where {T}
    isempty(map) && return values
    out = Vector{T}(undef, n * npoints)
    @inbounds for p in 0:(npoints - 1)
        src = n * Int(map[p + 1])
        for c in 1:n
            out[n * p + c] = values[src + c]
        end
    end
    return out
end

# ---- glTF KHR_draco_mesh_compression ----

const _GLTF_DRACO_EXTENSION = "KHR_draco_mesh_compression"
const _GLTF_DRACO_COMPONENT_TYPES = Dict(5120 => Int8, 5121 => UInt8, 5122 => Int16,
                                         5123 => UInt16, 5125 => UInt32, 5126 => Float32)

_gltf_decompress_buffers(gltf, buffers::AbstractVector) =
    _gltf_draco_buffers(gltf, _gltf_meshopt_buffers(gltf, buffers))

# Decode every Draco-compressed primitive and point it at new, uncompressed accessors, so that
# the rest of the loader reads it like any other. As in GLTFDracoMeshCompressionExtension
# (GLTFLoader.js), the compressed data wins over fallback accessors, attributes are matched by
# their unique id, and each takes its accessor's component type and `normalized`.
function _gltf_draco_buffers(gltf, buffers::AbstractVector)
    meshes = get(gltf, "meshes", nothing)
    meshes isa AbstractVector || return buffers
    out = nothing
    nviews = naccessors = 0
    cache = Dict{Int,_DracoGeometry}()
    for (i, mesh) in enumerate(meshes)
        mesh isa AbstractDict || continue
        primitives = get(mesh, "primitives", nothing)
        primitives isa AbstractVector || continue
        for (j, primitive) in enumerate(primitives)
            primitive isa AbstractDict || continue
            extensions = get(primitive, "extensions", nothing)
            extensions isa AbstractDict && haskey(extensions, _GLTF_DRACO_EXTENSION) || continue
            what = "meshes[$(i - 1)].primitives[$(j - 1)].extensions"
            definition = _gltf_object(extensions[_GLTF_DRACO_EXTENSION], what, _GLTF_DRACO_EXTENSION)
            what = "$what.$_GLTF_DRACO_EXTENSION"
            if out === nothing
                out = AbstractVector{UInt8}[b for b in buffers]
                # A source index must never resolve to a view or accessor appended by decoding.
                nviews = length(_gltf_list(gltf, "bufferViews"))
                naccessors = length(_gltf_list(gltf, "accessors"))
            end
            primitives[j] = _gltf_draco_primitive!(gltf, out, cache, primitive, definition,
                                                   what, nviews, naccessors)
        end
    end
    return out === nothing ? buffers : out
end

function _gltf_draco_primitive!(gltf, buffers::Vector{AbstractVector{UInt8}},
                                cache::Dict{Int,_DracoGeometry}, primitive, definition, what,
                                nviews::Int, naccessors::Int)
    view_index = _gltf_checked_index(_gltf_required(definition, "bufferView", what),
                                     nviews, "Draco bufferView")
    geometry = get!(cache, view_index) do
        _draco_decode(_gltf_buffer_view_bytes(gltf, buffers, view_index, "glTF Draco bufferView"))
    end
    ids = _gltf_object(_gltf_required(definition, "attributes", what), what, "attributes")
    accessors = _gltf_list(gltf, "accessors")
    mode = _gltf_checked_integer(get(primitive, "mode", 4), "primitive mode")
    (isempty(geometry.faces) ? mode == 0 : mode in (4, 5)) ||
        error("glTF primitive mode $mode does not match the Draco geometry")
    if haskey(primitive, "indices")
        index = _gltf_checked_index(primitive["indices"], naccessors, "primitive indices accessor")
        source = _gltf_entry(accessors, index, "accessors")
        _, count = _gltf_indices_header(source, "accessors[$index]")
        # A strip's index count may differ from the expanded triangle list.
        mode == 4 && count != length(geometry.faces) &&
            error("glTF indices accessor count $count does not match the $(length(geometry.faces)) Draco indices")
    end
    attributes = Dict{String,Any}(_gltf_object(_gltf_required(primitive, "attributes", what),
                                               what, "attributes"))
    for (name, raw_id) in ids
        haskey(attributes, name) || error("glTF $what has no accessor for Draco attribute $name")
        id = _gltf_checked_nonnegative_integer(raw_id, "Draco attribute id")
        k = findfirst(a -> a.unique_id == id, geometry.attributes)
        k === nothing && error("glTF $what has no Draco attribute $id for $name")
        a = geometry.attributes[k]
        index = _gltf_checked_index(attributes[name], naccessors, "$name accessor")
        source = _gltf_entry(accessors, index, "accessors")
        label = "accessors[$index]"
        type = _gltf_string(_gltf_required(source, "type", label), label, "type")
        get(_GLTF_COMP_SIZE, type, 0) == a.ncomp ||
            error("glTF $label type $type does not match the $(a.ncomp) components of its Draco attribute")
        count = _gltf_checked_nonnegative_integer(_gltf_required(source, "count", label),
                                                  "Draco $name accessor count")
        count == geometry.npoints ||
            error("glTF $label count $count does not match the $(geometry.npoints) Draco points")
        ctype = _gltf_checked_component_type(_gltf_required(source, "componentType", label),
                                              "Draco $name accessor")
        T = get(_GLTF_DRACO_COMPONENT_TYPES, ctype, nothing)
        T === nothing && error("glTF $label componentType $ctype is not supported for Draco")
        values = _gltf_draco_convert(T, _draco_point_values(a, geometry.npoints), a.normalized, name)
        attributes[name] = _gltf_draco_accessor!(gltf, buffers, source, values, geometry.npoints)
    end
    result = Dict{String,Any}(primitive)
    result["attributes"] = attributes
    if isempty(geometry.faces)
        delete!(result, "indices")                   # a compressed point cloud
    else
        # The decoder returns separate triangles, also for a strip.
        source = Dict{String,Any}("type" => "SCALAR", "componentType" => 5125)
        result["indices"] = _gltf_draco_accessor!(gltf, buffers, source,
                                                  UInt32[f for f in geometry.faces],
                                                  length(geometry.faces))
        result["mode"] = 4
    end
    rest = Dict{String,Any}(primitive["extensions"])
    delete!(rest, _GLTF_DRACO_EXTENSION)
    result["extensions"] = rest
    return result
end

# Appends a buffer, its view and an accessor like `source` over it; returns the accessor index.
function _gltf_draco_accessor!(gltf, buffers::Vector{AbstractVector{UInt8}}, source,
                               values::Vector, count::Int)
    ENDIAN_BOM == 0x04030201 || (values = htol.(values))
    push!(buffers, collect(reinterpret(UInt8, values)))
    views, accessors = _gltf_list(gltf, "bufferViews"), _gltf_list(gltf, "accessors")
    push!(views, Dict{String,Any}("buffer" => length(buffers) - 1, "byteOffset" => 0,
                                  "byteLength" => length(buffers[end])))
    accessor = Dict{String,Any}(source)
    delete!(accessor, "sparse")
    accessor["bufferView"] = length(views) - 1
    accessor["byteOffset"] = 0
    accessor["count"] = count
    push!(accessors, accessor)
    return length(accessors) - 1
end

# PointAttribute::ConvertValue to the accessor's type: normalized integers become fractions
# when the accessor holds floats.
_gltf_draco_convert(::Type{T}, v::Vector{T}, ::Bool, name) where {T} = v
_gltf_draco_convert(::Type{Float32}, v::Vector{S}, normalized::Bool, name) where {S<:Integer} =
    normalized ? Float32[x / Float32(typemax(S)) for x in v] : Vector{Float32}(v)
_gltf_draco_convert(::Type{Float32}, v::Vector{Float64}, ::Bool, name) = Vector{Float32}(v)
function _gltf_draco_convert(::Type{T}, v::Vector, ::Bool, name) where {T<:Integer}
    all(x -> isinteger(x) && typemin(T) <= x <= typemax(T), v) ||
        error("glTF $name Draco values do not fit the accessor's component type")
    return Vector{T}(v)
end
