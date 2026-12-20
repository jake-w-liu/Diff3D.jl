# --------------------------------------------------------------------------
# Zstandard decoder (RFC 8878), pure Julia. Used by `load_ktx2` for
# supercompression scheme 2 and exposed as `zstd_decompress`.
#
# Frames are decoded into one contiguous output buffer, so the window size
# never sizes an allocation; it only bounds match offsets. Every length read
# from the input is checked against the input, the block limit and the
# caller's output bound before it is used, and every malformed input raises
# an `ArgumentError`.
# --------------------------------------------------------------------------

const _ZSTD_FRAME_MAGIC = 0xFD2FB528
const _ZSTD_SKIPPABLE_MAGIC = 0x184D2A50          # low 4 bits are free
const _ZSTD_BLOCK_SIZE_MAX = 128 * 1024           # RFC 8878 §3.1.1.2.3
# Largest accepted window: 2^31 bytes, libzstd's ZSTD_WINDOWLOG_MAX_64 (the
# largest window its 64-bit decoder accepts at all). RFC 8878 §3.1.1.1.2
# lets a decoder refuse windows it cannot honour.
const _ZSTD_WINDOW_LOG_MAX = 31
const _ZSTD_MIN_SIZEHINT = 1024

@noinline _zstd_error(msg::AbstractString) = throw(ArgumentError("Zstandard: " * msg))
@noinline _zstd_truncated(what::AbstractString) =
    _zstd_error("data is truncated (" * what * ")")

# ------------------------------- XXH64 -----------------------------------
# XXH64 with seed 0 (the frame content checksum, RFC 8878 §3.1.1).
const _XXH_P1 = 0x9E3779B185EBCA87
const _XXH_P2 = 0xC2B2AE3D27D4EB4F
const _XXH_P3 = 0x165667B19E3779F9
const _XXH_P4 = 0x85EBCA77C2B2AE63
const _XXH_P5 = 0x27D4EB2F165667C5

@inline _xxh_rotl(x::UInt64, r::Int) = (x << r) | (x >> (64 - r))
@inline _xxh_round(acc::UInt64, v::UInt64) = _xxh_rotl(acc + v * _XXH_P2, 31) * _XXH_P1
@inline _xxh_merge(acc::UInt64, v::UInt64) = (acc ⊻ _xxh_round(UInt64(0), v)) * _XXH_P1 + _XXH_P4

@inline function _xxh_le64(d::AbstractVector{UInt8}, i::Int)
    v = UInt64(0)
    @inbounds for k in 0:7
        v |= UInt64(d[i + k]) << (8k)
    end
    return v
end

@inline function _xxh_le32(d::AbstractVector{UInt8}, i::Int)
    @inbounds UInt64(d[i]) | (UInt64(d[i + 1]) << 8) | (UInt64(d[i + 2]) << 16) |
              (UInt64(d[i + 3]) << 24)
end

# XXH64 of `d[first:last]`.
function _xxh64(d::AbstractVector{UInt8}, first::Int, last::Int)
    len = last - first + 1
    p = first
    if len >= 32
        v1 = _XXH_P1 + _XXH_P2
        v2 = _XXH_P2
        v3 = UInt64(0)
        v4 = UInt64(0) - _XXH_P1
        while p + 31 <= last
            v1 = _xxh_round(v1, _xxh_le64(d, p))
            v2 = _xxh_round(v2, _xxh_le64(d, p + 8))
            v3 = _xxh_round(v3, _xxh_le64(d, p + 16))
            v4 = _xxh_round(v4, _xxh_le64(d, p + 24))
            p += 32
        end
        h = _xxh_rotl(v1, 1) + _xxh_rotl(v2, 7) + _xxh_rotl(v3, 12) + _xxh_rotl(v4, 18)
        h = _xxh_merge(h, v1)
        h = _xxh_merge(h, v2)
        h = _xxh_merge(h, v3)
        h = _xxh_merge(h, v4)
    else
        h = _XXH_P5
    end
    h += UInt64(len)
    while p + 7 <= last
        h ⊻= _xxh_round(UInt64(0), _xxh_le64(d, p))
        h = _xxh_rotl(h, 27) * _XXH_P1 + _XXH_P4
        p += 8
    end
    if p + 3 <= last
        h ⊻= _xxh_le32(d, p) * _XXH_P1
        h = _xxh_rotl(h, 23) * _XXH_P2 + _XXH_P3
        p += 4
    end
    @inbounds while p <= last
        h ⊻= UInt64(d[p]) * _XXH_P5
        h = _xxh_rotl(h, 11) * _XXH_P1
        p += 1
    end
    h ⊻= h >> 33
    h *= _XXH_P2
    h ⊻= h >> 29
    h *= _XXH_P3
    h ⊻= h >> 32
    return h
end

# --------------------------- backward bitstream ---------------------------
# Huffman and FSE streams are read from their last byte towards their first
# (RFC 8878 §4.1). The highest set bit of the last byte marks the start; the
# `nbits` unread bits held in `bits` are its low bits, the next bit to read
# being the highest of them. Bytes at and below `pos` (down to `start`) have
# not been loaded yet.
mutable struct _ZstdBits
    start::Int
    pos::Int
    bits::UInt64
    nbits::Int
    overflow::Bool         # a padded read went past the start of the stream
end
_ZstdBits() = _ZstdBits(1, 0, UInt64(0), 0, false)

function _zstd_bits_init!(r::_ZstdBits, d::AbstractVector{UInt8}, first::Int, last::Int,
                          what::AbstractString)
    last >= first || _zstd_error(what * " bitstream is empty")
    b = @inbounds d[last]
    b == 0x00 && _zstd_error(what * " bitstream has no end marker")
    r.nbits = 7 - leading_zeros(b)
    r.bits = UInt64(b) & ((UInt64(1) << r.nbits) - UInt64(1))
    r.start = first
    r.pos = last - 1
    r.overflow = false
    _zstd_refill!(r, d)
    return r
end

@inline function _zstd_refill!(r::_ZstdBits, d::AbstractVector{UInt8})
    bits = r.bits
    nbits = r.nbits
    pos = r.pos
    start = r.start
    @inbounds while nbits <= 56 && pos >= start
        bits = (bits << 8) | UInt64(d[pos])
        pos -= 1
        nbits += 8
    end
    r.bits = bits
    r.nbits = nbits
    r.pos = pos
    return r
end

@inline _zstd_mask(n::Int) = (UInt64(1) << n) - UInt64(1)

# The next `n` (<= 56) bits, past the start of the stream padded with zeros.
@inline function _zstd_peek(r::_ZstdBits, d::AbstractVector{UInt8}, n::Int)
    r.nbits < n && _zstd_refill!(r, d)
    nb = r.nbits
    nb >= n && return Int((r.bits >> (nb - n)) & _zstd_mask(n))
    return Int((r.bits << (n - nb)) & _zstd_mask(n))
end

@noinline _zstd_overrun(what::AbstractString) =
    _zstd_error(what * " bitstream is shorter than its contents (corrupt data)")

# Drop `n` bits that a preceding `_zstd_peek` made available.
@inline function _zstd_skip!(r::_ZstdBits, n::Int, what::AbstractString)
    n > r.nbits && _zstd_overrun(what)
    r.nbits -= n
    return r
end

# Read `n` (<= 56) bits; reading past the start of the stream is an error.
@inline function _zstd_read!(r::_ZstdBits, d::AbstractVector{UInt8}, n::Int,
                             what::AbstractString)
    v = _zstd_peek(r, d, n)
    _zstd_skip!(r, n, what)
    return v
end

# Read `n` bits, padding with zeros past the start of the stream and
# recording that it was overrun (FSE-coded Huffman weights end this way).
@inline function _zstd_read_padded!(r::_ZstdBits, d::AbstractVector{UInt8}, n::Int)
    v = _zstd_peek(r, d, n)
    if n > r.nbits
        r.overflow = true
        r.nbits = 0
    else
        r.nbits -= n
    end
    return v
end

@inline _zstd_bits_done(r::_ZstdBits) = r.nbits == 0 && r.pos < r.start

# ------------------------------- FSE tables --------------------------------
# Decoding table of a finite-state-entropy code (RFC 8878 §4.1.1): for state
# `s`, `symbol[s+1]` is emitted and the next state is
# `base[s+1] + (next nbits[s+1] bits)`.
mutable struct _ZstdFSE
    symbol::Vector{UInt8}
    nbits::Vector{UInt8}
    base::Vector{UInt16}
    accuracy_log::Int
end
_ZstdFSE() = _ZstdFSE(zeros(UInt8, 512), zeros(UInt8, 512), zeros(UInt16, 512), 0)

# Build `t` from normalized probabilities `probs[1:nsym]` (−1 = "less than
# one") summing to 2^accuracy_log, following RFC 8878 §4.1.1.
function _zstd_fse_build!(t::_ZstdFSE, probs::AbstractVector{Int16}, nsym::Int,
                          accuracy_log::Int, next::Vector{Int})
    size = 1 << accuracy_log
    high = size - 1
    symbol = t.symbol
    @inbounds for s in 0:(nsym - 1)
        p = Int(probs[s + 1])
        if p == -1
            symbol[high + 1] = UInt8(s)
            high -= 1
            next[s + 1] = 1
        else
            next[s + 1] = p
        end
    end
    mask = size - 1
    step = (size >> 1) + (size >> 3) + 3          # odd, so it visits every cell
    position = 0
    @inbounds for s in 0:(nsym - 1)
        p = Int(probs[s + 1])
        for _ in 1:p
            symbol[position + 1] = UInt8(s)
            position = (position + step) & mask
            while position > high
                position = (position + step) & mask
            end
        end
    end
    position == 0 || _zstd_error("corrupt FSE table (symbols do not fill the table)")
    nbits = t.nbits
    base = t.base
    @inbounds for u in 0:(size - 1)
        s = Int(symbol[u + 1])
        ns = next[s + 1]
        next[s + 1] = ns + 1
        nb = accuracy_log - (63 - leading_zeros(UInt64(ns)))
        nbits[u + 1] = UInt8(nb)
        base[u + 1] = UInt16((ns << nb) - size)
    end
    t.accuracy_log = accuracy_log
    return t
end

function _zstd_fse_rle!(t::_ZstdFSE, sym::Int)
    @inbounds t.symbol[1] = UInt8(sym)
    @inbounds t.nbits[1] = 0x00
    @inbounds t.base[1] = 0x0000
    t.accuracy_log = 0
    return t
end

# `n` (<= 25) bits of the forward (LSB-first) bitstream `d[first:last]` at
# bit offset `bitpos`, zero past `last`.
@inline function _zstd_fwd_peek(d::AbstractVector{UInt8}, first::Int, last::Int,
                                bitpos::Int, n::Int)
    i = first + (bitpos >> 3)
    v = UInt64(0)
    @inbounds for k in 0:3
        i + k <= last && (v |= UInt64(d[i + k]) << (8k))
    end
    return Int((v >> (bitpos & 7)) & _zstd_mask(n))
end

# Parse an FSE table description (RFC 8878 §4.1.1) from `d[first:last]` into
# `probs`; returns `(nsym, accuracy_log, bytes_used)`.
function _zstd_fse_read_description!(probs::Vector{Int16}, d::AbstractVector{UInt8},
                                     first::Int, last::Int, max_symbol::Int,
                                     max_log::Int, what::AbstractString)
    first <= last || _zstd_truncated(what * " FSE table description")
    accuracy_log = _zstd_fwd_peek(d, first, last, 0, 4) + 5
    accuracy_log <= max_log ||
        _zstd_error("$what FSE accuracy log $accuracy_log exceeds the maximum $max_log")
    bitpos = 4
    remaining = (1 << accuracy_log) + 1
    threshold = 1 << accuracy_log
    nb = accuracy_log + 1
    sym = 0
    while remaining > 1
        sym <= max_symbol ||
            _zstd_error("corrupt $what FSE table (more than $(max_symbol + 1) symbols)")
        v = _zstd_fwd_peek(d, first, last, bitpos, nb)
        maxv = 2 * threshold - 1 - remaining
        low = v & (threshold - 1)
        if low < maxv
            count = low
            bitpos += nb - 1
        else
            count = v & (2 * threshold - 1)
            count >= threshold && (count -= maxv)
            bitpos += nb
        end
        count -= 1
        remaining -= abs(count)
        remaining >= 1 || _zstd_error("corrupt $what FSE table (probabilities exceed the table)")
        @inbounds probs[sym + 1] = Int16(count)
        sym += 1
        if count == 0
            while true
                rep = _zstd_fwd_peek(d, first, last, bitpos, 2)
                bitpos += 2
                for _ in 1:rep
                    sym <= max_symbol ||
                        _zstd_error("corrupt $what FSE table (zero run past the last symbol)")
                    @inbounds probs[sym + 1] = Int16(0)
                    sym += 1
                end
                rep == 3 || break
            end
        end
        while remaining < threshold
            nb -= 1
            threshold >>= 1
        end
    end
    used = (bitpos + 7) >> 3
    first + used - 1 <= last || _zstd_truncated(what * " FSE table description")
    return sym, accuracy_log, used
end

# Predefined distributions (RFC 8878 §3.1.1.3.2.2).
const _ZSTD_LL_DEFAULT = Int16[4, 3, 2, 2, 2, 2, 2, 2, 2, 2, 2, 2, 2, 1, 1, 1, 2, 2, 2, 2,
                               2, 2, 2, 2, 2, 3, 2, 1, 1, 1, 1, 1, -1, -1, -1, -1]
const _ZSTD_ML_DEFAULT = Int16[1, 4, 3, 2, 2, 2, 2, 2, 2, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1,
                               1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1,
                               1, 1, 1, 1, 1, 1, -1, -1, -1, -1, -1, -1, -1]
const _ZSTD_OF_DEFAULT = Int16[1, 1, 1, 1, 1, 1, 2, 2, 2, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1,
                               1, 1, 1, 1, -1, -1, -1, -1, -1]

const _ZSTD_LL_PREDEFINED = _zstd_fse_build!(_ZstdFSE(), _ZSTD_LL_DEFAULT, 36, 6, zeros(Int, 256))
const _ZSTD_ML_PREDEFINED = _zstd_fse_build!(_ZstdFSE(), _ZSTD_ML_DEFAULT, 53, 6, zeros(Int, 256))
const _ZSTD_OF_PREDEFINED = _zstd_fse_build!(_ZstdFSE(), _ZSTD_OF_DEFAULT, 29, 5, zeros(Int, 256))

# Literal and match length codes (RFC 8878 §3.1.1.3.2.1.1).
const _ZSTD_LL_BASE = (0, 1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12, 13, 14, 15, 16, 18, 20, 22,
                       24, 28, 32, 40, 48, 64, 128, 256, 512, 1024, 2048, 4096, 8192,
                       16384, 32768, 65536)
const _ZSTD_LL_BITS = (0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 1, 1, 1, 1,
                       2, 2, 3, 3, 4, 6, 7, 8, 9, 10, 11, 12, 13, 14, 15, 16)
const _ZSTD_ML_BASE = (3, 4, 5, 6, 7, 8, 9, 10, 11, 12, 13, 14, 15, 16, 17, 18, 19, 20, 21,
                       22, 23, 24, 25, 26, 27, 28, 29, 30, 31, 32, 33, 34, 35, 37, 39, 41,
                       43, 47, 51, 59, 67, 83, 99, 131, 259, 515, 1027, 2051, 4099, 8195,
                       16387, 32771, 65539)
const _ZSTD_ML_BITS = (0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0,
                       0, 0, 0, 0, 0, 0, 0, 0, 0, 1, 1, 1, 1, 2, 2, 3, 3, 4, 4, 5, 7, 8, 9,
                       10, 11, 12, 13, 14, 15, 16)
const _ZSTD_LL_MAX_SYMBOL = 35
const _ZSTD_ML_MAX_SYMBOL = 52
const _ZSTD_OF_MAX_SYMBOL = 31
const _ZSTD_LL_MAX_LOG = 9
const _ZSTD_ML_MAX_LOG = 9
const _ZSTD_OF_MAX_LOG = 8

# ------------------------------ Huffman ------------------------------------
const _ZSTD_HUF_MAX_BITS = 11                     # RFC 8878 §4.2.1

mutable struct _ZstdHuff
    symbol::Vector{UInt8}
    nbits::Vector{UInt8}
    max_bits::Int                                 # 0 = no table yet
end
_ZstdHuff() = _ZstdHuff(zeros(UInt8, 1 << _ZSTD_HUF_MAX_BITS),
                        zeros(UInt8, 1 << _ZSTD_HUF_MAX_BITS), 0)

# Per-call decoder state. Tables and repeat offsets live for one frame.
mutable struct _ZstdDecoder
    bits::_ZstdBits
    literals::Vector{UInt8}
    huff::_ZstdHuff
    weights::Vector{UInt8}
    probs::Vector{Int16}
    next::Vector{Int}
    weight_fse::_ZstdFSE
    ll_own::_ZstdFSE
    of_own::_ZstdFSE
    ml_own::_ZstdFSE
    ll::Union{Nothing,_ZstdFSE}
    of::Union{Nothing,_ZstdFSE}
    ml::Union{Nothing,_ZstdFSE}
    rep1::Int
    rep2::Int
    rep3::Int
end

_ZstdDecoder() = _ZstdDecoder(_ZstdBits(), UInt8[], _ZstdHuff(), zeros(UInt8, 256),
                              zeros(Int16, 256), zeros(Int, 256), _ZstdFSE(), _ZstdFSE(),
                              _ZstdFSE(), _ZstdFSE(), nothing, nothing, nothing, 1, 4, 8)

function _zstd_reset_frame!(dec::_ZstdDecoder)
    dec.huff.max_bits = 0
    dec.ll = nothing
    dec.of = nothing
    dec.ml = nothing
    dec.rep1, dec.rep2, dec.rep3 = 1, 4, 8
    return dec
end

# Huffman weights coded with FSE (RFC 8878 §4.2.1.2): two interleaved states
# over one backward stream; decoding ends when a state update overruns the
# stream, after which the other state contributes its last symbol. At most
# 255 weights (libzstd's HUF_readStats output bound).
function _zstd_fse_weights!(dec::_ZstdDecoder, d::AbstractVector{UInt8}, first::Int,
                            last::Int)
    nsym, al, used = _zstd_fse_read_description!(dec.probs, d, first, last, 255, 6,
                                                 "Huffman weight")
    t = _zstd_fse_build!(dec.weight_fse, dec.probs, nsym, al, dec.next)
    r = dec.bits
    _zstd_bits_init!(r, d, first + used, last, "Huffman weight")
    s1 = _zstd_read_padded!(r, d, al)
    s2 = _zstd_read_padded!(r, d, al)
    w = dec.weights
    n = 0
    @inbounds while true
        n > 253 && _zstd_error("corrupt Huffman weights (more than 255 weights)")
        w[n += 1] = t.symbol[s1 + 1]
        s1 = Int(t.base[s1 + 1]) + _zstd_read_padded!(r, d, Int(t.nbits[s1 + 1]))
        if r.overflow
            w[n += 1] = t.symbol[s2 + 1]
            break
        end
        n > 253 && _zstd_error("corrupt Huffman weights (more than 255 weights)")
        w[n += 1] = t.symbol[s2 + 1]
        s2 = Int(t.base[s2 + 1]) + _zstd_read_padded!(r, d, Int(t.nbits[s2 + 1]))
        if r.overflow
            w[n += 1] = t.symbol[s1 + 1]
            break
        end
    end
    return n
end

# Read a Huffman tree description at `d[p]`, bounded by `last`; returns the
# position after it.
function _zstd_read_huffman!(dec::_ZstdDecoder, d::AbstractVector{UInt8}, p::Int, last::Int)
    p <= last || _zstd_truncated("Huffman tree description")
    header = Int(@inbounds d[p])
    p += 1
    w = dec.weights
    if header < 128
        header == 0 && _zstd_error("corrupt Huffman tree description (empty weight stream)")
        p + header - 1 <= last || _zstd_truncated("Huffman weights")
        n = _zstd_fse_weights!(dec, d, p, p + header - 1)
        p += header
    else
        n = header - 127
        nbytes = (n + 1) >> 1
        p + nbytes - 1 <= last || _zstd_truncated("Huffman weights")
        @inbounds for i in 0:(n - 1)
            b = d[p + (i >> 1)]
            w[i + 1] = iseven(i) ? b >> 4 : b & 0x0f
        end
        p += nbytes
    end
    total = 0
    rank1 = 0
    @inbounds for i in 1:n
        wi = Int(w[i])
        wi <= _ZSTD_HUF_MAX_BITS ||
            _zstd_error("corrupt Huffman tree description (weight $wi)")
        wi > 0 && (total += 1 << (wi - 1))
        wi == 1 && (rank1 += 1)
    end
    total == 0 && _zstd_error("corrupt Huffman tree description (all weights zero)")
    max_bits = 64 - leading_zeros(UInt64(total))
    max_bits <= _ZSTD_HUF_MAX_BITS ||
        _zstd_error("corrupt Huffman tree description ($max_bits-bit codes exceed $_ZSTD_HUF_MAX_BITS)")
    rest = (1 << max_bits) - total
    ispow2(rest) || _zstd_error("corrupt Huffman tree description (incomplete code)")
    lastw = trailing_zeros(rest) + 1
    lastw == 1 && (rank1 += 1)
    # libzstd (HUF_readStats) requires an even number, at least two, of
    # weight-1 symbols; a complete code built by its encoder always has them.
    (rank1 >= 2 && iseven(rank1)) ||
        _zstd_error("corrupt Huffman tree description (unpaired longest codes)")
    nsym = n + 1
    @inbounds w[nsym] = UInt8(lastw)
    h = dec.huff
    position = 0
    @inbounds for weight in 1:max_bits
        len = 1 << (weight - 1)
        nb = UInt8(max_bits + 1 - weight)
        for s in 0:(nsym - 1)
            if w[s + 1] == weight
                for k in 1:len
                    h.symbol[position + k] = UInt8(s)
                    h.nbits[position + k] = nb
                end
                position += len
            end
        end
    end
    h.max_bits = max_bits
    return p
end

function _zstd_huffman_stream!(dec::_ZstdDecoder, out::Vector{UInt8}, o::Int, count::Int,
                               d::AbstractVector{UInt8}, first::Int, last::Int)
    r = _zstd_bits_init!(dec.bits, d, first, last, "Huffman literal")
    h = dec.huff
    mb = h.max_bits
    sym = h.symbol
    nbs = h.nbits
    @inbounds for i in 1:count
        v = _zstd_peek(r, d, mb)
        out[o + i] = sym[v + 1]
        _zstd_skip!(r, Int(nbs[v + 1]), "Huffman literal")
    end
    _zstd_bits_done(r) ||
        _zstd_error("Huffman literal stream has unused bits (corrupt data)")
    return nothing
end

# Literals section (RFC 8878 §3.1.1.3.1) at `d[p]`, within the block ending
# at `last`. Leaves the literals in `dec.literals`; returns
# `(literal_count, position after the section)`.
function _zstd_literals!(dec::_ZstdDecoder, d::AbstractVector{UInt8}, p::Int, last::Int)
    p <= last || _zstd_truncated("literals section header")
    b0 = Int(@inbounds d[p])
    ltype = b0 & 3
    sf = (b0 >> 2) & 3
    lits = dec.literals
    if ltype <= 1
        if sf == 0 || sf == 2
            size = b0 >> 3
            p += 1
        elseif sf == 1
            p + 1 <= last || _zstd_truncated("literals section header")
            size = (b0 >> 4) | (Int(@inbounds d[p + 1]) << 4)
            p += 2
        else
            p + 2 <= last || _zstd_truncated("literals section header")
            size = (b0 >> 4) | (Int(@inbounds d[p + 1]) << 4) | (Int(@inbounds d[p + 2]) << 12)
            p += 3
        end
        size <= _ZSTD_BLOCK_SIZE_MAX ||
            _zstd_error("literals section of $size bytes exceeds the block limit")
        resize!(lits, size)
        if ltype == 0
            p + size - 1 <= last || _zstd_truncated("raw literals")
            size > 0 && copyto!(lits, 1, d, p, size)
            return size, p + size
        else
            p <= last || _zstd_truncated("RLE literal")
            fill!(lits, @inbounds d[p])
            return size, p + 1
        end
    end
    # Compressed (2) or treeless (3) literals.
    if sf <= 1
        p + 2 <= last || _zstd_truncated("literals section header")
        v = b0 | (Int(@inbounds d[p + 1]) << 8) | (Int(@inbounds d[p + 2]) << 16)
        size = (v >> 4) & 0x3ff
        csize = (v >> 14) & 0x3ff
        p += 3
    elseif sf == 2
        p + 3 <= last || _zstd_truncated("literals section header")
        v = b0 | (Int(@inbounds d[p + 1]) << 8) | (Int(@inbounds d[p + 2]) << 16) |
            (Int(@inbounds d[p + 3]) << 24)
        size = (v >> 4) & 0x3fff
        csize = (v >> 18) & 0x3fff
        p += 4
    else
        p + 4 <= last || _zstd_truncated("literals section header")
        v = b0 | (Int(@inbounds d[p + 1]) << 8) | (Int(@inbounds d[p + 2]) << 16) |
            (Int(@inbounds d[p + 3]) << 24) | (Int(@inbounds d[p + 4]) << 32)
        size = (v >> 4) & 0x3ffff
        csize = (v >> 22) & 0x3ffff
        p += 5
    end
    single = sf == 0
    size <= _ZSTD_BLOCK_SIZE_MAX ||
        _zstd_error("literals section of $size bytes exceeds the block limit")
    # libzstd's MIN_LITERALS_FOR_4_STREAMS: four streams need six literals.
    single || size >= 6 ||
        _zstd_error("corrupt literals section ($size literals in four streams)")
    p + csize - 1 <= last || _zstd_truncated("compressed literals")
    cend = p + csize - 1
    if ltype == 2
        p = _zstd_read_huffman!(dec, d, p, cend)
    else
        dec.huff.max_bits == 0 &&
            _zstd_error("treeless literals block without a previous Huffman table")
    end
    resize!(lits, size)
    if single
        _zstd_huffman_stream!(dec, lits, 0, size, d, p, cend)
    else
        p + 5 <= cend || _zstd_truncated("Huffman jump table")
        s1 = Int(d[p]) | (Int(d[p + 1]) << 8)
        s2 = Int(d[p + 2]) | (Int(d[p + 3]) << 8)
        s3 = Int(d[p + 4]) | (Int(d[p + 5]) << 8)
        p += 6
        s4 = cend - p + 1 - s1 - s2 - s3
        s4 >= 1 || _zstd_error("corrupt Huffman jump table (stream sizes exceed the literals)")
        seg = (size + 3) >> 2
        _zstd_huffman_stream!(dec, lits, 0, seg, d, p, p + s1 - 1)
        _zstd_huffman_stream!(dec, lits, seg, seg, d, p + s1, p + s1 + s2 - 1)
        _zstd_huffman_stream!(dec, lits, 2seg, seg, d, p + s1 + s2, p + s1 + s2 + s3 - 1)
        _zstd_huffman_stream!(dec, lits, 3seg, size - 3seg, d, p + s1 + s2 + s3, cend)
    end
    return size, cend + 1
end

# One of the three sequence tables: returns the table to use and the
# position after its description.
function _zstd_sequence_table(dec::_ZstdDecoder, mode::Int, own::_ZstdFSE,
                              predefined::_ZstdFSE, previous::Union{Nothing,_ZstdFSE},
                              d::AbstractVector{UInt8}, p::Int, last::Int,
                              max_symbol::Int, max_log::Int, what::AbstractString)
    if mode == 0
        return predefined, p
    elseif mode == 1
        p <= last || _zstd_truncated("$what RLE symbol")
        s = Int(@inbounds d[p])
        s <= max_symbol || _zstd_error("$what RLE symbol $s exceeds $max_symbol")
        return _zstd_fse_rle!(own, s), p + 1
    elseif mode == 2
        nsym, al, used = _zstd_fse_read_description!(dec.probs, d, p, last, max_symbol,
                                                     max_log, what)
        return _zstd_fse_build!(own, dec.probs, nsym, al, dec.next), p + used
    else
        previous === nothing &&
            _zstd_error("$what repeat mode without a previous table in the frame")
        return previous, p
    end
end

@noinline _zstd_output_limit() = _zstd_error("output exceeds the expected size")

# Grow `out` to hold at least `need` bytes, geometrically and never past a
# non-negative `limit`.
@noinline function _zstd_grow!(out::Vector{UInt8}, need::Int, limit::Int)
    limit >= 0 && need > limit && _zstd_output_limit()
    current = length(out)
    target = max(need, current > typemax(Int) ÷ 2 ? typemax(Int) : 2 * current,
                 _ZSTD_MIN_SIZEHINT)
    limit >= 0 && (target = min(target, limit))
    resize!(out, target)
    return out
end

# Sequences section and execution (RFC 8878 §3.1.1.3.2, §3.1.1.4). Appends the
# block's output to `out[olen+1:]`; returns the new output length.
function _zstd_sequences!(dec::_ZstdDecoder, out::Vector{UInt8}, olen::Int, limit::Int,
                          frame_start::Int, window::Int, block_max::Int, nlits::Int,
                          d::AbstractVector{UInt8}, p::Int, last::Int)
    lits = dec.literals
    p <= last || _zstd_truncated("sequences section header")
    b0 = Int(@inbounds d[p])
    if b0 == 0
        nseq = 0
        p += 1
    elseif b0 < 128
        nseq = b0
        p += 1
    elseif b0 < 255
        p + 1 <= last || _zstd_truncated("sequences section header")
        nseq = ((b0 - 128) << 8) + Int(@inbounds d[p + 1])
        p += 2
    else
        p + 2 <= last || _zstd_truncated("sequences section header")
        nseq = Int(@inbounds d[p + 1]) + (Int(@inbounds d[p + 2]) << 8) + 0x7f00
        p += 3
    end
    block_start = olen
    if nseq == 0
        p == last + 1 || _zstd_error("corrupt block (data after an empty sequences section)")
        nlits <= block_max || _zstd_error("block output exceeds the block size limit")
        olen + nlits > length(out) && _zstd_grow!(out, olen + nlits, limit)
        nlits > 0 && copyto!(out, olen + 1, lits, 1, nlits)
        return olen + nlits
    end
    p <= last || _zstd_truncated("symbol compression modes")
    modes = Int(@inbounds d[p])
    p += 1
    (modes & 3) == 0 || _zstd_error("corrupt sequences section (reserved mode bits set)")
    ll, p = _zstd_sequence_table(dec, modes >> 6, dec.ll_own, _ZSTD_LL_PREDEFINED, dec.ll,
                                 d, p, last, _ZSTD_LL_MAX_SYMBOL, _ZSTD_LL_MAX_LOG,
                                 "literal length")
    of, p = _zstd_sequence_table(dec, (modes >> 4) & 3, dec.of_own, _ZSTD_OF_PREDEFINED,
                                 dec.of, d, p, last, _ZSTD_OF_MAX_SYMBOL, _ZSTD_OF_MAX_LOG,
                                 "offset")
    ml, p = _zstd_sequence_table(dec, (modes >> 2) & 3, dec.ml_own, _ZSTD_ML_PREDEFINED,
                                 dec.ml, d, p, last, _ZSTD_ML_MAX_SYMBOL, _ZSTD_ML_MAX_LOG,
                                 "match length")
    dec.ll, dec.of, dec.ml = ll, of, ml
    what = "sequence"
    r = _zstd_bits_init!(dec.bits, d, p, last, what)
    lls = _zstd_read!(r, d, ll.accuracy_log, what)
    ofs = _zstd_read!(r, d, of.accuracy_log, what)
    mls = _zstd_read!(r, d, ml.accuracy_log, what)
    rep1, rep2, rep3 = dec.rep1, dec.rep2, dec.rep3
    litpos = 0
    @inbounds for k in 1:nseq
        ofcode = Int(of.symbol[ofs + 1])
        mlcode = Int(ml.symbol[mls + 1])
        llcode = Int(ll.symbol[lls + 1])
        ofv = (1 << ofcode) + _zstd_read!(r, d, ofcode, what)
        mlen = _ZSTD_ML_BASE[mlcode + 1] + _zstd_read!(r, d, _ZSTD_ML_BITS[mlcode + 1], what)
        llen = _ZSTD_LL_BASE[llcode + 1] + _zstd_read!(r, d, _ZSTD_LL_BITS[llcode + 1], what)
        # Repeat offsets (RFC 8878 §3.1.2.5).
        if ofv > 3
            offset = ofv - 3
            rep3 = rep2
            rep2 = rep1
            rep1 = offset
        else
            idx = ofv - 1 + (llen == 0 ? 1 : 0)
            if idx == 0
                offset = rep1
            else
                offset = idx == 1 ? rep2 : idx == 2 ? rep3 : rep1 - 1
                offset == 0 && _zstd_error("corrupt sequence (repeat offset of zero)")
                idx != 1 && (rep3 = rep2)
                rep2 = rep1
                rep1 = offset
            end
        end
        if k < nseq
            lls = Int(ll.base[lls + 1]) + _zstd_read!(r, d, Int(ll.nbits[lls + 1]), what)
            mls = Int(ml.base[mls + 1]) + _zstd_read!(r, d, Int(ml.nbits[mls + 1]), what)
            ofs = Int(of.base[ofs + 1]) + _zstd_read!(r, d, Int(of.nbits[ofs + 1]), what)
        end
        litpos + llen <= nlits ||
            _zstd_error("corrupt sequence (literal length exceeds the literals)")
        (olen - block_start) + llen + mlen <= block_max ||
            _zstd_error("block output exceeds the block size limit")
        need = olen + llen + mlen
        need > length(out) && _zstd_grow!(out, need, limit)
        if llen > 0
            copyto!(out, olen + 1, lits, litpos + 1, llen)
            olen += llen
            litpos += llen
        end
        (offset <= olen - frame_start && offset <= window) ||
            _zstd_error("corrupt sequence (offset $offset reaches before the window)")
        src = olen - offset
        for i in 1:mlen                     # byte order handles overlapping copies
            out[olen + i] = out[src + i]
        end
        olen += mlen
    end
    _zstd_bits_done(r) || _zstd_error("sequence bitstream has unused bits (corrupt data)")
    dec.rep1, dec.rep2, dec.rep3 = rep1, rep2, rep3
    rest = nlits - litpos
    (olen - block_start) + rest <= block_max ||
        _zstd_error("block output exceeds the block size limit")
    olen + rest > length(out) && _zstd_grow!(out, olen + rest, limit)
    rest > 0 && copyto!(out, olen + 1, lits, litpos + 1, rest)
    return olen + rest
end

@inline function _zstd_le(d::AbstractVector{UInt8}, p::Int, n::Int)
    v = UInt64(0)
    @inbounds for k in 0:(n - 1)
        v |= UInt64(d[p + k]) << (8k)
    end
    return v
end

# Estimate only the first frame's output. Without a declared size, walk its
# block headers so that trailing skippable metadata cannot size the buffer.
# Raw blocks give their output size exactly. For the others, use twice the
# encoded length as a hint and grow on demand as in the decoder.
function _zstd_output_hint(d, p, last, content_size, block_max, limit)
    n = last - p + 1
    hint = n > typemax(Int) ÷ 2 ? typemax(Int) : max(_ZSTD_MIN_SIZEHINT, 2n)
    limit >= 0 && (hint = min(hint, limit))
    content_size >= 0 && return min(hint, content_size)
    hint <= _ZSTD_MIN_SIZEHINT && return hint
    estimate = 0
    while p + 2 <= last
        bh = Int(_zstd_le(d, p, 3))
        kind, size = (bh >> 1) & 3, bh >> 3
        (kind == 3 || size > block_max) && return 0
        span = 3 + (kind == 1 ? 1 : size)
        span <= last - p + 1 || return 0
        extra = kind == 0 ? size : 2span
        extra >= hint - estimate && return hint
        estimate += extra
        bh & 1 == 1 && return max(_ZSTD_MIN_SIZEHINT, estimate)
        p += span
    end
    return 0
end

# Decode the frame whose header starts at `d[p]` (after the magic number);
# returns `(output length, position after the frame)`.
function _zstd_frame!(dec::_ZstdDecoder, out::Vector{UInt8}, olen::Int, limit::Int,
                      d::AbstractVector{UInt8}, p::Int, last::Int)
    _zstd_reset_frame!(dec)
    p <= last || _zstd_truncated("frame header")
    fhd = Int(@inbounds d[p])
    p += 1
    fcs_flag = fhd >> 6
    single = (fhd >> 5) & 1 == 1
    (fhd >> 3) & 1 == 0 || _zstd_error("frame header reserved bit is set")
    checksum = (fhd >> 2) & 1 == 1
    did_size = (0, 1, 2, 4)[(fhd & 3) + 1]
    fcs_size = fcs_flag == 0 ? (single ? 1 : 0) : (2, 4, 8)[fcs_flag]
    p + (single ? 0 : 1) + did_size + fcs_size - 1 <= last || _zstd_truncated("frame header")
    window = 0
    if !single
        wd = Int(@inbounds d[p])
        p += 1
        wlog = 10 + (wd >> 3)
        wlog <= _ZSTD_WINDOW_LOG_MAX ||
            _zstd_error("window of 2^$wlog bytes exceeds the supported 2^$_ZSTD_WINDOW_LOG_MAX")
        wbase = 1 << wlog
        window = wbase + (wbase >> 3) * (wd & 7)
        window <= 1 << _ZSTD_WINDOW_LOG_MAX ||
            _zstd_error("window of $window bytes exceeds the supported 2^$_ZSTD_WINDOW_LOG_MAX")
    end
    if did_size > 0
        did = _zstd_le(d, p, did_size)
        p += did_size
        did == 0 || throw(ArgumentError(
            "Zstandard: frame requires dictionary $did; dictionaries are not supported"))
    end
    content_size = -1
    if fcs_size > 0
        fcs = _zstd_le(d, p, fcs_size)
        p += fcs_size
        fcs_size == 2 && (fcs += 256)
        fcs <= typemax(Int) || _zstd_error("frame content size $fcs is not representable")
        content_size = Int(fcs)
        if single
            content_size <= 1 << _ZSTD_WINDOW_LOG_MAX ||
                _zstd_error("window of $content_size bytes exceeds the supported 2^$_ZSTD_WINDOW_LOG_MAX")
            window = content_size
        end
        limit >= 0 && content_size > limit - olen && _zstd_output_limit()
    end
    block_max = min(window, _ZSTD_BLOCK_SIZE_MAX)
    isempty(out) && resize!(out, _zstd_output_hint(d, p, last, content_size, block_max, limit))
    frame_start = olen
    while true
        p + 2 <= last || _zstd_truncated("block header")
        bh = Int(_zstd_le(d, p, 3))
        p += 3
        is_last = bh & 1 == 1
        btype = (bh >> 1) & 3
        bsize = bh >> 3
        btype == 3 && _zstd_error("reserved block type")
        bsize <= block_max ||
            _zstd_error("block of $bsize bytes exceeds the block size limit $block_max")
        if btype == 0
            p + bsize - 1 <= last || _zstd_truncated("raw block")
            olen + bsize > length(out) && _zstd_grow!(out, olen + bsize, limit)
            bsize > 0 && copyto!(out, olen + 1, d, p, bsize)
            olen += bsize
            p += bsize
        elseif btype == 1
            p <= last || _zstd_truncated("RLE block")
            olen + bsize > length(out) && _zstd_grow!(out, olen + bsize, limit)
            b = @inbounds d[p]
            @inbounds for i in 1:bsize
                out[olen + i] = b
            end
            olen += bsize
            p += 1
        else
            bsize >= 1 || _zstd_error("empty compressed block")
            p + bsize - 1 <= last || _zstd_truncated("compressed block")
            bend = p + bsize - 1
            nlits, q = _zstd_literals!(dec, d, p, bend)
            olen = _zstd_sequences!(dec, out, olen, limit, frame_start, window, block_max,
                                    nlits, d, q, bend)
            p = bend + 1
        end
        content_size >= 0 && olen - frame_start > content_size &&
            _zstd_error("frame output exceeds its declared content size $content_size")
        is_last && break
    end
    content_size >= 0 && olen - frame_start != content_size &&
        _zstd_error("frame decodes to $(olen - frame_start) bytes but declares content size $content_size")
    if checksum
        p + 3 <= last || _zstd_truncated("content checksum")
        stored = UInt32(_zstd_le(d, p, 4))
        computed = _xxh64(out, frame_start + 1, olen) % UInt32
        computed == stored || _zstd_error("content checksum mismatch")
        p += 4
    end
    return olen, p
end

function _zstd_decompress(d::AbstractVector{UInt8}, max_output::Union{Nothing,Int})
    max_output === nothing || max_output >= 0 ||
        throw(ArgumentError("max_output must be non-negative"))
    limit = max_output === nothing ? -1 : max_output
    first = firstindex(d)
    last = lastindex(d)
    last >= first || _zstd_error("data is empty")
    out = UInt8[]
    olen = 0
    dec = _ZstdDecoder()
    p = first
    while p <= last
        p + 3 <= last || _zstd_truncated("frame magic number")
        magic = UInt32(_zstd_le(d, p, 4))
        p += 4
        if magic == _ZSTD_FRAME_MAGIC
            olen, p = _zstd_frame!(dec, out, olen, limit, d, p, last)
        elseif magic & 0xFFFFFFF0 == _ZSTD_SKIPPABLE_MAGIC
            p + 3 <= last || _zstd_truncated("skippable frame size")
            skip = Int(_zstd_le(d, p, 4))
            p += 4
            skip <= last - p + 1 || _zstd_truncated("skippable frame")
            p += skip
        else
            _zstd_error("unknown frame magic number 0x$(string(magic; base=16, pad=8))")
        end
    end
    return resize!(out, olen)
end

"""
    zstd_decompress(data; max_output=nothing) -> Vector{UInt8}

Decompress Zstandard data (RFC 8878): one or more concatenated frames, with
skippable frames ignored. Supports raw, RLE and compressed blocks, every
literals and sequence coding mode, and frames with or without a declared
content size; a frame's XXH64 content checksum is verified when present.
Windows up to 2^31 bytes are accepted (the largest libzstd's 64-bit decoder
accepts). Frames that need a dictionary are rejected, as is any malformed
input, trailing bytes after the last frame, and a frame whose output differs
from its declared content size. A non-negative `max_output` bounds the total
decompressed size: data that would produce more bytes is rejected before that
memory is allocated. All of these raise an `ArgumentError`.
"""
zstd_decompress(data::AbstractVector{UInt8}; max_output::Union{Nothing,Int}=nothing) =
    _zstd_decompress(data, max_output)
