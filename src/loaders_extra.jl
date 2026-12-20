# --------------------------------------------------------------------------
# Extended loaders: PNG decode (pure-Julia INFLATE), TextureLoader, OBJ .mtl
# materials, and a minimal glTF 2.0 loader (embedded base64 buffers). All pure
# Julia, no external dependencies.
# --------------------------------------------------------------------------

# ========================== DEFLATE / INFLATE ==========================

# LSB-first DEFLATE bit reader (RFC 1951 §3.1.1). `bitbuf` holds `bitcnt`
# unconsumed bits that were read, whole bytes at a time, from `data[..pos-1]`.
mutable struct _BitReader{D<:AbstractVector{UInt8}}
    data::D
    pos::Int
    bitbuf::UInt64
    bitcnt::Int
end
_BitReader(d::AbstractVector{UInt8}) =
    _BitReader{typeof(d)}(d, firstindex(d), UInt64(0), 0)

# Top up the bit buffer to at least 56 bits, or with all remaining input.
# Bits at and above `bitcnt` are either zero or the low bits of the next
# unread bytes, so OR-ing those bytes in again is harmless.
@inline function _inflate_refill_bytes(data::AbstractVector{UInt8}, pos::Int, stop::Int,
                                       bitbuf::UInt64, bitcnt::Int)
    while bitcnt <= 56 && pos <= stop
        @inbounds bitbuf |= UInt64(data[pos]) << bitcnt
        pos += 1
        bitcnt += 8
    end
    return pos, bitbuf, bitcnt
end

const _InflateDenseBytes =
    Union{Vector{UInt8},Base.FastContiguousSubArray{UInt8,1,Vector{UInt8}}}

# Contiguous input: one unaligned 8-byte load (inside the input, as
# pos + 7 <= stop is tested first) claims the whole bytes that fit.
@inline function _inflate_refill(data::_InflateDenseBytes, pos::Int, stop::Int,
                                 bitbuf::UInt64, bitcnt::Int)
    if pos + 7 <= stop && bitcnt <= 56
        word = GC.@preserve data ltoh(unsafe_load(Ptr{UInt64}(pointer(data, pos))))
        bitbuf |= word << bitcnt
        pos += (63 - bitcnt) >> 3
        bitcnt |= 56
        return pos, bitbuf, bitcnt
    end
    return _inflate_refill_bytes(data, pos, stop, bitbuf, bitcnt)
end

@inline _inflate_refill(data::AbstractVector{UInt8}, pos::Int, stop::Int,
                        bitbuf::UInt64, bitcnt::Int) =
    _inflate_refill_bytes(data, pos, stop, bitbuf, bitcnt)

@noinline _inflate_truncated() = error("DEFLATE stream is truncated")

@inline function _getbits(br::_BitReader, n::Int)
    if br.bitcnt < n
        br.pos, br.bitbuf, br.bitcnt =
            _inflate_refill(br.data, br.pos, lastindex(br.data), br.bitbuf, br.bitcnt)
        br.bitcnt < n && _inflate_truncated()
    end
    v = Int(br.bitbuf & ((UInt64(1) << n) - UInt64(1)))
    br.bitbuf >>= n
    br.bitcnt -= n
    return v
end

# Return the reader to the next byte boundary: drop the partial byte and hand
# buffered whole bytes back to the input (stored blocks and the zlib trailer
# are byte-aligned).
@inline function _bitreader_align!(br::_BitReader)
    br.pos -= br.bitcnt >> 3
    br.bitbuf = UInt64(0)
    br.bitcnt = 0
    return br
end

# Canonical Huffman decoder (RFC 1951 §3.2.2). Codes of up to `_HUFF_FAST_BITS`
# bits resolve with one lookup of the next input bits in `fast`, whose entries
# are `length << 9 | symbol` (0 = longer code or unused prefix). Longer codes
# use the canonical bounds: for code length `len`, `maxcode[len]` is one past
# that length's last code left-aligned to 16 bits, and a code's position in the
# (length, symbol)-sorted `size`/`value` tables is
# `code - firstcode[len] + firstsymbol[len]`.
const _HUFF_FAST_BITS = 10
const _HUFF_FAST_MASK = (UInt64(1) << _HUFF_FAST_BITS) - UInt64(1)

struct _Huff
    fast::Vector{UInt16}
    maxcode::Vector{Int}
    firstcode::Vector{Int}
    firstsymbol::Vector{Int}
    size::Vector{UInt8}
    value::Vector{UInt16}
    count::Vector{Int}
    next_code::Vector{Int}
end

_Huff() = _Huff(zeros(UInt16, 1 << _HUFF_FAST_BITS), zeros(Int, 16), zeros(Int, 16),
                zeros(Int, 16), UInt8[], UInt16[], zeros(Int, 16), zeros(Int, 16))

# Unused code space of a code with `count[len]` codes per length, in units of
# 15-bit codes; negative when the lengths are over-subscribed.
function _huff_code_space_left(count::Vector{Int})
    left = 1
    @inbounds for len in 1:15
        left = (left << 1) - count[len]
        left < 0 && return left
    end
    return left
end

function _huff_check_complete(count::Vector{Int}, left::Int, allow_single::Bool)
    left == 0 && return nothing
    maxlen = something(findlast(!iszero, count), 0)
    (maxlen == 0 || (allow_single && maxlen == 1)) && return nothing
    error("corrupt DEFLATE Huffman code (incomplete code lengths)")
end

# Build `h` from per-symbol code lengths (0 = unused). Rejects code sets that
# are not prefix codes (over-subscribed) and incomplete sets, except a set with
# no codes or a single one-bit code, which RFC 1951 §3.2.7 permits for
# distances; zlib applies the same rule to every table (inflate_table).
function _build_huff!(h::_Huff, lengths::AbstractVector{<:Integer},
                      allow_single::Bool=true; check_complete::Bool=true)
    count = h.count
    fill!(count, 0)
    nsym = 0
    @inbounds for l in lengths
        0 <= l <= 15 || error("invalid DEFLATE Huffman code length $l")
        if l > 0
            count[l] += 1
            nsym += 1
        end
    end
    left = _huff_code_space_left(count)
    left < 0 && error("corrupt DEFLATE Huffman code (over-subscribed code lengths)")
    check_complete && _huff_check_complete(count, left, allow_single)
    fast = h.fast
    fill!(fast, 0x0000)
    maxcode = h.maxcode
    firstcode = h.firstcode
    firstsymbol = h.firstsymbol
    next_code = h.next_code
    code = 0
    k = 0
    @inbounds for len in 1:15
        next_code[len] = code
        firstcode[len] = code
        firstsymbol[len] = k
        code += count[len]
        maxcode[len] = code << (16 - len)
        code <<= 1
        k += count[len]
    end
    @inbounds maxcode[16] = 1 << 16                  # sentinel: ends the slow scan
    size = resize!(h.size, nsym)
    value = resize!(h.value, nsym)
    sym = 0
    @inbounds for l in lengths
        if l > 0
            c = next_code[l]
            position = c - firstcode[l] + firstsymbol[l] + 1
            size[position] = UInt8(l)
            value[position] = UInt16(sym)
            if l <= _HUFF_FAST_BITS
                entry = UInt16((l << 9) | sym)
                j = Int(bitreverse(UInt16(c)) >> (16 - l))
                while j < (1 << _HUFF_FAST_BITS)
                    fast[j + 1] = entry
                    j += 1 << l
                end
            end
            next_code[l] = c + 1
        end
        sym += 1
    end
    return h
end

_build_huff(lengths::AbstractVector{<:Integer}, allow_single::Bool=true) =
    _build_huff!(_Huff(), lengths, allow_single)

# Decode the symbol at the front of `bitbuf`. Returns `(symbol, code_length)`;
# a code length of 0 marks an invalid code. The caller checks that the code
# length does not exceed the bits actually buffered.
@inline function _huff_decode(h::_Huff, bitbuf::UInt64)
    @inbounds entry = h.fast[Int(bitbuf & _HUFF_FAST_MASK) + 1]
    entry != 0x0000 && return Int(entry & 0x01ff), Int(entry >> 9)
    return _huff_decode_slow(h, bitbuf)
end

@noinline function _huff_decode_slow(h::_Huff, bitbuf::UInt64)
    k = Int(bitreverse(UInt16(bitbuf & 0xffff)))
    s = _HUFF_FAST_BITS + 1
    @inbounds while k >= h.maxcode[s]
        s += 1
    end
    s >= 16 && return 0, 0
    @inbounds position = (k >> (16 - s)) - h.firstcode[s] + h.firstsymbol[s] + 1
    (1 <= position <= length(h.size) && @inbounds(h.size[position]) == s) ||
        return 0, 0
    return Int(@inbounds h.value[position]), s
end

function _decode_sym(br::_BitReader, huff::_Huff)
    if br.bitcnt < 15
        br.pos, br.bitbuf, br.bitcnt =
            _inflate_refill(br.data, br.pos, lastindex(br.data), br.bitbuf, br.bitcnt)
    end
    sym, len = _huff_decode(huff, br.bitbuf)
    len == 0 && error("invalid Huffman code")
    len > br.bitcnt && _inflate_truncated()
    br.bitbuf >>= len
    br.bitcnt -= len
    return sym
end

const _LEN_BASE   = (3,4,5,6,7,8,9,10,11,13,15,17,19,23,27,31,35,43,51,59,67,83,99,115,131,163,195,227,258)
const _LEN_EXTRA  = (0,0,0,0,0,0,0,0,1,1,1,1,2,2,2,2,3,3,3,3,4,4,4,4,5,5,5,5,0)
const _DIST_BASE  = (1,2,3,4,5,7,9,13,17,25,33,49,65,97,129,193,257,385,513,769,1025,1537,2049,3073,4097,6145,8193,12289,16385,24577)
const _DIST_EXTRA = (0,0,0,0,1,1,2,2,3,3,4,4,5,5,6,6,7,7,8,8,9,9,10,10,11,11,12,12,13,13)

# Fixed Huffman codes (RFC 1951 §3.2.6). The distance code has all 32 five-bit
# codes; symbols 30 and 31 are rejected when decoded.
const _FIXED_LITLEN_HUFF = _build_huff(
    [i <= 144 ? 8 : i <= 256 ? 9 : i <= 280 ? 7 : 8 for i in 1:288])
const _FIXED_DIST_HUFF = _build_huff(fill(5, 32))
const _DEFLATE_CODELEN_ORDER = (16,17,18,0,8,7,9,6,10,5,11,4,12,3,13,2,14,1,15)
const _INFLATE_MIN_SIZEHINT = 1024

# Per-stream tables for dynamic blocks, rebuilt in place for every block.
struct _InflateTables
    codelen::_Huff
    lit::_Huff
    dist::_Huff
    lengths::Vector{Int}
    codelen_lengths::Vector{Int}
end

_InflateTables() = _InflateTables(_Huff(), _Huff(), _Huff(), zeros(Int, 320), zeros(Int, 19))

@noinline _inflate_repeat_error() =
    error("corrupt DEFLATE dynamic Huffman (repeat length exceeds table)")

function _read_dynamic!(tables::_InflateTables, br::_BitReader)
    hlit = _getbits(br, 5) + 257
    hdist = _getbits(br, 5) + 1
    hclen = _getbits(br, 4) + 4
    # RFC 1951 §3.2.7: HLIT is 257-286. HDIST may name 32 codes; symbols 30
    # and 31 are rejected if they are ever decoded.
    hlit <= 286 ||
        error("corrupt DEFLATE dynamic Huffman (HLIT $hlit exceeds 286 literal/length codes)")
    cl_lengths = tables.codelen_lengths
    fill!(cl_lengths, 0)
    for i in 1:hclen
        cl_lengths[_DEFLATE_CODELEN_ORDER[i] + 1] = _getbits(br, 3)
    end
    # Completeness of the code-length code is checked after the lengths are
    # read, so a repeat that overruns the table reports that defect first.
    cl_huff = _build_huff!(tables.codelen, cl_lengths, false; check_complete=false)
    target = hlit + hdist
    all_lengths = tables.lengths
    pos = 1
    while pos <= target
        sym = _decode_sym(br, cl_huff)
        if sym < 16
            all_lengths[pos] = sym
            pos += 1
        elseif sym == 16
            pos == 1 && error("corrupt DEFLATE dynamic Huffman (repeat code with no previous length)")
            rep = _getbits(br, 2) + 3
            pos + rep - 1 <= target || _inflate_repeat_error()
            prev = all_lengths[pos - 1]
            @inbounds for _ in 1:rep
                all_lengths[pos] = prev
                pos += 1
            end
        else
            rep = sym == 17 ? _getbits(br, 3) + 3 : _getbits(br, 7) + 11
            pos + rep - 1 <= target || _inflate_repeat_error()
            @inbounds for _ in 1:rep
                all_lengths[pos] = 0
                pos += 1
            end
        end
    end
    _huff_check_complete(cl_huff.count, _huff_code_space_left(cl_huff.count), false)
    all_lengths[257] != 0 ||
        error("corrupt DEFLATE dynamic Huffman (missing end-of-block code)")
    lit = _build_huff!(tables.lit, view(all_lengths, 1:hlit))
    dist = _build_huff!(tables.dist, view(all_lengths, (hlit + 1):target))
    return lit, dist
end

@noinline _inflate_output_limit() = error("DEFLATE output exceeds expected size")

# Grow `out` so that it holds at least `need` bytes, geometrically and never
# beyond a non-negative `limit`.
@noinline function _inflate_grow!(out::Vector{UInt8}, need::Int, limit::Int)
    limit >= 0 && need > limit && _inflate_output_limit()
    current = length(out)
    target = max(need, current > typemax(Int) ÷ 2 ? typemax(Int) : 2 * current,
                 _INFLATE_MIN_SIZEHINT)
    limit >= 0 && (target = min(target, limit))
    resize!(out, target)
    return out
end

@noinline _inflate_bad_code() = error("invalid Huffman code")
@noinline _inflate_bad_litlen(sym::Int) =
    error("invalid DEFLATE literal/length symbol $sym")
@noinline _inflate_bad_distance(sym::Int) =
    error("invalid DEFLATE distance symbol $sym")
@noinline _inflate_far_distance() =
    error("DEFLATE back-reference distance exceeds output (corrupt stream)")

# Decode one Huffman-coded block into `out[olen+1:end]`; returns the new
# output length. Bit-reader state lives in locals for the duration of the block.
function _inflate_codes!(out::Vector{UInt8}, olen::Int, br::_BitReader,
                         lit::_Huff, dist::_Huff, limit::Int, window::Int=32768)
    data = br.data
    stop = lastindex(data)
    pos = br.pos
    bitbuf = br.bitbuf
    bitcnt = br.bitcnt
    @inbounds while true
        # 48 bits cover the longest length/distance pair (15+5+15+13).
        bitcnt < 48 && ((pos, bitbuf, bitcnt) = _inflate_refill(data, pos, stop, bitbuf, bitcnt))
        sym, len = _huff_decode(lit, bitbuf)
        len == 0 && _inflate_bad_code()
        len > bitcnt && _inflate_truncated()
        bitbuf >>= len
        bitcnt -= len
        if sym < 256
            olen == length(out) && _inflate_grow!(out, olen + 1, limit)
            olen += 1
            out[olen] = sym % UInt8
        elseif sym == 256
            break
        else
            sym <= 285 || _inflate_bad_litlen(sym)
            li = sym - 256
            eb = _LEN_EXTRA[li]
            eb > bitcnt && _inflate_truncated()
            n = _LEN_BASE[li] + Int(bitbuf & ((UInt64(1) << eb) - UInt64(1)))
            bitbuf >>= eb
            bitcnt -= eb
            dsym, dlen = _huff_decode(dist, bitbuf)
            dlen == 0 && _inflate_bad_code()
            dlen > bitcnt && _inflate_truncated()
            bitbuf >>= dlen
            bitcnt -= dlen
            dsym <= 29 || _inflate_bad_distance(dsym)
            de = _DIST_EXTRA[dsym + 1]
            de > bitcnt && _inflate_truncated()
            d = _DIST_BASE[dsym + 1] + Int(bitbuf & ((UInt64(1) << de) - UInt64(1)))
            bitbuf >>= de
            bitcnt -= de
            d <= olen || _inflate_far_distance()
            d <= window || error("DEFLATE back-reference distance exceeds the zlib window size")
            olen + n > length(out) && _inflate_grow!(out, olen + n, limit)
            src = olen - d
            if d == 1
                b = out[olen]
                for k in 1:n
                    out[olen + k] = b
                end
            else
                for k in 1:n                      # byte order handles overlap
                    out[olen + k] = out[src + k]
                end
            end
            olen += n
        end
    end
    br.pos = pos
    br.bitbuf = bitbuf
    br.bitcnt = bitcnt
    return olen
end

function _inflate_stored!(out::Vector{UInt8}, olen::Int, br::_BitReader, limit::Int)
    _bitreader_align!(br)
    data = br.data
    p = br.pos
    p + 3 <= lastindex(data) || error("DEFLATE stored block is truncated")
    len = Int(data[p]) | (Int(data[p + 1]) << 8)
    nlen = Int(data[p + 2]) | (Int(data[p + 3]) << 8)
    nlen == (len ⊻ 0xffff) || error("DEFLATE stored block length check failed")
    p += 4
    p + len - 1 <= lastindex(data) || error("DEFLATE stored block is truncated")
    olen + len > length(out) && _inflate_grow!(out, olen + len, limit)
    copyto!(out, olen + 1, data, p, len)
    br.pos = p + len
    return olen + len
end

# Preallocation for a bounded stream. `max_output` can be attacker-controlled
# through image dimensions, so do not reserve far more than the compressed
# size before the stream has proven it can produce that much output.
@inline function _inflate_sizehint(input_len::Int, limit::Int)
    limit < 0 && return 0
    doubled = input_len > typemax(Int) ÷ 2 ? typemax(Int) : 2 * input_len
    return min(limit, max(_INFLATE_MIN_SIZEHINT, doubled))
end

# Decode the DEFLATE stream at the reader's position through its final block.
# Dynamic blocks rebuild their tables in `tables`; a caller decoding many
# streams (EXR blocks) passes one to reuse, otherwise it is made on demand.
function _inflate_stream!(br::_BitReader, max_output::Union{Nothing,Int},
                          tables::Union{Nothing,_InflateTables}=nothing,
                          window::Int=32768)
    max_output === nothing || max_output >= 0 ||
        throw(ArgumentError("max_output must be non-negative"))
    limit = max_output === nothing ? -1 : max_output
    out = Vector{UInt8}(undef, _inflate_sizehint(length(br.data), limit))
    olen = 0
    while true
        bfinal = _getbits(br, 1)
        btype = _getbits(br, 2)
        if btype == 0
            olen = _inflate_stored!(out, olen, br, limit)
        elseif btype == 1
            olen = _inflate_codes!(out, olen, br, _FIXED_LITLEN_HUFF,
                                   _FIXED_DIST_HUFF, limit, window)
        elseif btype == 2
            tables === nothing && (tables = _InflateTables())
            lit, dist = _read_dynamic!(tables, br)
            olen = _inflate_codes!(out, olen, br, lit, dist, limit, window)
        else
            error("invalid DEFLATE block type 3")
        end
        bfinal == 1 && break
    end
    return resize!(out, olen)
end

"""
    inflate(data; max_output=nothing) -> Vector{UInt8}

Decompress a raw DEFLATE stream (RFC 1951, no zlib header). Decoding stops
after the final block; bytes after it are ignored. Malformed streams, including
Huffman code sets that are over-subscribed or incomplete, raise an error. A
non-negative `max_output` bounds the decompressed size: a stream that would
produce more bytes raises an error.
"""
inflate(data::AbstractVector{UInt8}; max_output::Union{Nothing,Int}=nothing) =
    _inflate_stream!(_BitReader(data), max_output)

_zlib_adler32(data::AbstractVector{UInt8}) = _adler32(data)

"""
    zlib_inflate(data; max_output=nothing) -> Vector{UInt8}

Decompress a zlib stream (RFC 1950): validate the two-byte header, inflate the
DEFLATE payload, and verify the Adler-32 checksum that immediately follows it.
Preset dictionaries, a bad header, a checksum mismatch, and bytes after the
checksum raise an error. `max_output` behaves as for [`inflate`](@ref).
"""
zlib_inflate(data::AbstractVector{UInt8}; max_output::Union{Nothing,Int}=nothing) =
    _zlib_inflate(data, max_output, nothing)

function _zlib_inflate(data::AbstractVector{UInt8}, max_output::Union{Nothing,Int},
                       tables::Union{Nothing,_InflateTables})
    length(data) >= 6 || error("zlib stream is truncated")
    first = firstindex(data)
    cmf = data[first]
    flg = data[first + 1]
    (cmf & 0x0f) == 0x08 || error("zlib stream uses unsupported compression method")
    (cmf >> 4) <= 0x07 || error("zlib stream uses an invalid window size")
    ((UInt16(cmf) << 8) | UInt16(flg)) % 31 == 0 ||
        error("zlib stream has an invalid header check")
    (flg & 0x20) == 0x00 || error("zlib streams with preset dictionaries are not supported")

    br = _BitReader(data)
    br.pos = first + 2
    # RFC 1950 CINFO is the base-2 logarithm of the window size minus 8.
    window = 1 << (8 + (cmf >> 4))
    out = _inflate_stream!(br, max_output, tables, window)
    _bitreader_align!(br)
    p = br.pos
    p + 3 <= lastindex(data) || error("zlib Adler-32 checksum is truncated")
    expected = (UInt32(data[p]) << 24) | (UInt32(data[p + 1]) << 16) |
               (UInt32(data[p + 2]) << 8) | UInt32(data[p + 3])
    _zlib_adler32(out) == expected || error("zlib Adler-32 checksum mismatch")
    p + 3 == lastindex(data) || error("zlib stream has trailing data after its checksum")
    return out
end

# ========================== PNG decode ==========================

@inline _rd_be32(b, i) = (Int(b[i]) << 24) | (Int(b[i+1]) << 16) | (Int(b[i+2]) << 8) | Int(b[i+3])

const _PNG_SIGNATURE = UInt8[137,80,78,71,13,10,26,10]
function _is_png_bytes(bytes::AbstractVector{UInt8})
    length(bytes) >= length(_PNG_SIGNATURE) || return false
    @inbounds for i in 1:length(_PNG_SIGNATURE)
        bytes[i] == _PNG_SIGNATURE[i] || return false
    end
    return true
end

@inline function _bytes4_eq(bytes::AbstractVector{UInt8}, start::Int,
                            b1::UInt8, b2::UInt8, b3::UInt8, b4::UInt8)
    @inbounds return bytes[start] == b1 && bytes[start + 1] == b2 &&
                      bytes[start + 2] == b3 && bytes[start + 3] == b4
end

@inline _png_chunk_type_eq(bytes::AbstractVector{UInt8}, start::Int,
                           b1::UInt8, b2::UInt8, b3::UInt8, b4::UInt8) =
    _bytes4_eq(bytes, start, b1, b2, b3, b4)

_png_chunk_type_string(bytes::AbstractVector{UInt8}, start::Int) =
    String(@view bytes[start:start + 3])

@inline _png_chunk_type_letter(byte::UInt8) =
    UInt8('A') <= byte <= UInt8('Z') || UInt8('a') <= byte <= UInt8('z')

function _png_validate_chunk_type(bytes::AbstractVector{UInt8}, start::Int)
    @inbounds for index in start:(start + 3)
        _png_chunk_type_letter(bytes[index]) ||
            error("PNG chunk type contains a non-letter byte")
    end
    @inbounds (bytes[start + 2] & 0x20) == 0 ||
        error("PNG chunk type '$(_png_chunk_type_string(bytes, start))' has a lowercase reserved letter")
    return nothing
end

@inline _png_chunk_is_critical(bytes::AbstractVector{UInt8}, start::Int) =
    @inbounds (bytes[start] & 0x20) == 0

function _png_crc_matches(bytes::AbstractVector{UInt8}, ctype_start::Int,
                          data_start::Int, data_stop::Int, expected::UInt32)
    c = _crc32_update_range(UInt32(0xffffffff), bytes, ctype_start, ctype_start + 3)
    c = _crc32_update_range(c, bytes, data_start, data_stop)
    return _crc32_finish(c) == expected
end

const _PNG_ADAM7_PASSES = (
    (0, 0, 8, 8),
    (4, 0, 8, 8),
    (0, 4, 4, 8),
    (2, 0, 4, 4),
    (0, 2, 2, 4),
    (1, 0, 2, 2),
    (0, 1, 1, 2),
)

@inline _png_pass_size(n::Int, start::Int, step::Int) =
    n <= start ? 0 : ((n - start + step - 1) ÷ step)

# Undo the filter of one `stride`-byte scanline in place (PNG §9.2). The row's
# bytes start at `raw[p]`; `q` is the start of the previous row of the same
# pass, or 0 for a pass's first row, whose previous row is all zeros.
function _png_unfilter_row!(raw::Vector{UInt8}, p::Int, q::Int, stride::Int,
                            bpp::Int, ftype::UInt8)
    last = p + stride - 1
    @inbounds if ftype == 0x00
        return raw
    elseif ftype == 0x01 || (ftype == 0x04 && q == 0)
        # Sub; Paeth with a zero previous row predicts the left byte.
        for i in (p + bpp):last
            raw[i] += raw[i - bpp]
        end
    elseif ftype == 0x02
        q == 0 && return raw
        for i in 0:(stride - 1)
            raw[p + i] += raw[q + i]
        end
    elseif ftype == 0x03
        if q == 0
            for i in (p + bpp):last
                raw[i] += raw[i - bpp] >> 1
            end
        else
            for i in 0:(min(bpp, stride) - 1)
                raw[p + i] += raw[q + i] >> 1
            end
            for i in bpp:(stride - 1)
                raw[p + i] += ((UInt16(raw[p + i - bpp]) + UInt16(raw[q + i])) >> 1) % UInt8
            end
        end
    elseif ftype == 0x04
        # Paeth with a zero left byte predicts the byte above.
        for i in 0:(min(bpp, stride) - 1)
            raw[p + i] += raw[q + i]
        end
        for i in bpp:(stride - 1)
            raw[p + i] += _paeth(raw[p + i - bpp], raw[q + i], raw[q + i - bpp])
        end
    else
        error("bad PNG filter $ftype")
    end
    return raw
end

# Paeth predictor (PNG §9.4) with p = a + b - c, so |p - a| = |b - c|,
# |p - b| = |a - c| and |p - c| = |a + b - 2c|; selects avoid branches.
@inline function _paeth(a::UInt8, b::UInt8, c::UInt8)
    ia = Int(a); ib = Int(b); ic = Int(c)
    pa = abs(ib - ic); pb = abs(ia - ic); pc = abs(ia + ib - 2ic)
    return ifelse((pa <= pb) & (pa <= pc), a, ifelse(pb <= pc, b, c))
end

# Unfilter `rows` scanlines of `stride` bytes stored from `raw[start]` (each
# preceded by its filter-type byte); returns the index after the last one.
function _png_unfilter_pass!(raw::Vector{UInt8}, start::Int, rows::Int,
                             stride::Int, bpp::Int)
    start + rows * (stride + 1) - 1 <= length(raw) ||
        error("PNG image data is truncated")
    p = start
    q = 0
    for _ in 1:rows
        ftype = @inbounds raw[p]
        _png_unfilter_row!(raw, p + 1, q, stride, bpp, ftype)
        q = p + 1
        p += stride + 1
    end
    return p
end

# Scanlines are unfiltered in place and then stored a band of rows at a time,
# column by column, because the H×W×C output is column-major.
const _PNG_BAND_ROWS = 16

@inline _png_sample_integer(raw::Vector{UInt8}, i::Int, bps::Int) =
    @inbounds bps == 2 ? (Int(raw[i]) << 8) | Int(raw[i + 1]) : Int(raw[i])

# Store an unfiltered 8/16-bit pass whose rows start at `raw[start]` into
# rows y0+1, y0+1+ystep, ... and columns x0+1, x0+1+xstep, ... of `img`.
function _png_store_pass!(img::Array{Float64,3}, raw::Vector{UInt8}, start::Int,
                          rows::Int, cols::Int, stride::Int, x0::Int, y0::Int,
                          xstep::Int, ystep::Int, channels::Int, bps::Int, bpp::Int,
                          norm::Float64, transparent_samples)
    start + rows * (stride + 1) - 1 <= length(raw) ||
        error("PNG image data is truncated")
    (cols - 1) * bpp + bpp <= stride || error("PNG scanline is shorter than its pixels")
    for r0 in 1:_PNG_BAND_ROWS:rows
        r1 = min(rows, r0 + _PNG_BAND_ROWS - 1)
        @inbounds for pc in 1:cols
            col = x0 + (pc - 1) * xstep + 1
            for pr in r0:r1
                row = y0 + (pr - 1) * ystep + 1
                base = start + (pr - 1) * (stride + 1) + 1 + (pc - 1) * bpp
                _png_store_pixel!(img, row, col, raw, base, channels, bps, norm,
                                  transparent_samples)
            end
        end
    end
    return img
end

@inline function _png_store_pixel!(img::Array{Float64,3}, row::Int, col::Int,
                                   raw::Vector{UInt8}, base::Int, channels::Int,
                                   bps::Int, norm::Float64, ::Nothing)
    @inbounds for channel in 1:channels
        img[row, col, channel] =
            _png_sample_integer(raw, base + (channel - 1) * bps, bps) / norm
    end
    return nothing
end

@inline function _png_store_pixel!(img::Array{Float64,3}, row::Int, col::Int,
                                   raw::Vector{UInt8}, base::Int, channels::Int,
                                   bps::Int, norm::Float64, transparent_samples::Tuple)
    transparent = true
    @inbounds for channel in 1:channels
        sample = _png_sample_integer(raw, base + (channel - 1) * bps, bps)
        img[row, col, channel] = sample / norm
        transparent &= sample == transparent_samples[channel]
    end
    @inbounds img[row, col, channels + 1] = transparent ? 0.0 : 1.0
    return nothing
end

# Sample `pcol` (0-based) of a packed 1/2/4/8-bit row whose bytes start at `p`.
@inline function _png_packed_index(raw::Vector{UInt8}, p::Int, pcol::Int, bitdepth::Int)
    @inbounds if bitdepth == 8
        return Int(raw[p + pcol])
    elseif bitdepth == 4
        byte = raw[p + (pcol >> 1)]
        return iseven(pcol) ? Int(byte >> 4) : Int(byte & 0x0f)
    elseif bitdepth == 2
        byte = raw[p + (pcol >> 2)]
        return Int((byte >> (6 - 2 * (pcol & 3))) & 0x03)
    else # bitdepth == 1
        byte = raw[p + (pcol >> 3)]
        return Int((byte >> (7 - (pcol & 7))) & 0x01)
    end
end

# Packed-sample conversion: a palette with optional tRNS alphas, or a 1/2/4-bit
# grayscale level with an optional tRNS gray level.
struct _PngPaletteLUT
    rgba::Matrix{Float64}         # 4 x entries: palette RGB / 255 and alpha / 255
    entries::Int
    alpha::Bool
end

function _PngPaletteLUT(palette::Vector{UInt8}, trns::Vector{UInt8})
    entries = length(palette) ÷ 3
    rgba = Matrix{Float64}(undef, 4, entries)
    for i in 1:entries
        rgba[1, i] = palette[3i - 2] / 255
        rgba[2, i] = palette[3i - 1] / 255
        rgba[3, i] = palette[3i] / 255
        rgba[4, i] = (i <= length(trns) ? trns[i] : UInt8(255)) / 255
    end
    return _PngPaletteLUT(rgba, entries, !isempty(trns))
end

@noinline _png_palette_range_error(idx::Int) =
    error("PNG palette index $idx is out of range")

@inline function _png_store_packed_pixel!(img, row, col, sample::Int,
                                          lut::_PngPaletteLUT, ::Float64)
    sample < lut.entries || _png_palette_range_error(sample)
    @inbounds begin
        img[row, col, 1] = lut.rgba[1, sample + 1]
        img[row, col, 2] = lut.rgba[2, sample + 1]
        img[row, col, 3] = lut.rgba[3, sample + 1]
        lut.alpha && (img[row, col, 4] = lut.rgba[4, sample + 1])
    end
    return nothing
end

@inline function _png_store_packed_pixel!(img, row, col, sample::Int,
                                          transparency::Union{Nothing,Tuple},
                                          maximum_sample::Float64)
    @inbounds img[row, col, 1] = sample / maximum_sample
    if transparency !== nothing
        @inbounds img[row, col, 2] = sample == transparency[1] ? 0.0 : 1.0
    end
    return nothing
end

# Store an unfiltered packed (1/2/4/8-bit palette or 1/2/4-bit gray) pass.
function _png_store_packed_pass!(img::Array{Float64,3}, raw::Vector{UInt8}, start::Int,
                                 rows::Int, cols::Int, stride::Int, x0::Int, y0::Int,
                                 xstep::Int, ystep::Int, bitdepth::Int, conversion)
    start + rows * (stride + 1) - 1 <= length(raw) ||
        error("PNG image data is truncated")
    cld(cols * bitdepth, 8) <= stride || error("PNG scanline is shorter than its pixels")
    maximum_sample = Float64((1 << bitdepth) - 1)
    for r0 in 1:_PNG_BAND_ROWS:rows
        r1 = min(rows, r0 + _PNG_BAND_ROWS - 1)
        for pc in 1:cols
            col = x0 + (pc - 1) * xstep + 1
            for pr in r0:r1
                row = y0 + (pr - 1) * ystep + 1
                p = start + (pr - 1) * (stride + 1) + 1
                sample = _png_packed_index(raw, p, pc - 1, bitdepth)
                _png_store_packed_pixel!(img, row, col, sample, conversion, maximum_sample)
            end
        end
    end
    return img
end

# Unfilter and store every pass: the whole image (interlace 0) or the seven
# Adam7 passes, skipping empty ones (PNG §8.2).
function _png_decode_passes!(img::Array{Float64,3}, raw::Vector{UInt8}, W::Int, H::Int,
                             interlace, bits_per_pixel::Int, store!)
    bpp = max(1, bits_per_pixel >> 3)
    p = 1
    passes = interlace == 0 ? ((0, 0, 1, 1),) : _PNG_ADAM7_PASSES
    for (x0, y0, xstep, ystep) in passes
        pass_w = _png_pass_size(W, x0, xstep)
        pass_h = _png_pass_size(H, y0, ystep)
        (pass_w == 0 || pass_h == 0) && continue
        stride = cld(pass_w * bits_per_pixel, 8)
        next = _png_unfilter_pass!(raw, p, pass_h, stride, bpp)
        store!(img, raw, p, pass_h, pass_w, stride, x0, y0, xstep, ystep)
        p = next
    end
    return img
end

@inline _checked_add_int(a::Int, b::Int, context::AbstractString) =
    try
        Base.checked_add(a, b)
    catch err
        err isa OverflowError || rethrow()
        error("$context is too large")
    end

@inline _checked_mul_int(a::Int, b::Int, context::AbstractString) =
    try
        Base.checked_mul(a, b)
    catch err
        err isa OverflowError || rethrow()
        error("$context is too large")
    end

@inline function _png_row_payload_bytes(width::Int, bits_per_pixel::Int)
    bits = _checked_mul_int(width, bits_per_pixel, "PNG image data")
    return cld(bits, 8)
end

function _png_expected_raw_size(W::Int, H::Int, bits_per_pixel::Int, interlace)
    total = 0
    if interlace == 0
        stride = _png_row_payload_bytes(W, bits_per_pixel)
        row = _checked_add_int(stride, 1, "PNG image data")
        return _checked_mul_int(row, H, "PNG image data")
    end
    @inbounds for (x0, y0, xstep, ystep) in _PNG_ADAM7_PASSES
        pass_w = _png_pass_size(W, x0, xstep)
        pass_h = _png_pass_size(H, y0, ystep)
        (pass_w == 0 || pass_h == 0) && continue
        stride = _png_row_payload_bytes(pass_w, bits_per_pixel)
        row = _checked_add_int(stride, 1, "PNG image data")
        total = _checked_add_int(total,
                                 _checked_mul_int(row, pass_h,
                                                  "PNG image data"),
                                 "PNG image data")
    end
    return total
end

@inline _inflate_limit_for_exact(expected::Int) =
    expected == typemax(Int) ? expected : expected + 1

function _png_inflate_exact_scanlines(idat::AbstractVector{UInt8}, expected::Int)
    raw = zlib_inflate(idat; max_output=_inflate_limit_for_exact(expected))
    length(raw) < expected && error("PNG image data is truncated")
    length(raw) > expected && error("PNG image data has trailing bytes")
    return raw
end

@inline function _png_idat_payload(bytes::AbstractVector{UInt8}, idat::Vector{UInt8},
                                   idat_start::Int, idat_len::Int)
    return idat_start == 0 ? idat : @view bytes[idat_start:idat_start + idat_len - 1]
end

@inline _png_trns_sample(trns::Vector{UInt8}, start::Int, mask::UInt16) =
    ((UInt16(trns[start]) << 8) | UInt16(trns[start + 1])) & mask

function _png_transparent_samples(trns::Vector{UInt8}, seen_trns::Bool,
                                  colortype::Integer, bitdepth::Int)
    seen_trns || return nothing
    mask = bitdepth == 16 ? typemax(UInt16) :
           UInt16((UInt32(1) << bitdepth) - 1)
    if colortype == 0
        length(trns) == 2 ||
            error("PNG grayscale tRNS chunk length must be 2")
        return (_png_trns_sample(trns, 1, mask),)
    elseif colortype == 2
        length(trns) == 6 ||
            error("PNG truecolor tRNS chunk length must be 6")
        return ntuple(index -> _png_trns_sample(
            trns, 2index - 1, mask), 3)
    elseif colortype == 4 || colortype == 6
        error("PNG tRNS chunk is not permitted for color type $colortype")
    end
    return nothing
end

function _decode_png(bytes::AbstractVector{UInt8})
    _is_png_bytes(bytes) || error("not a PNG file")
    pos = 9; W = 0; H = 0; bitdepth = 8; colortype = 2; interlace = 0
    idat = UInt8[]
    idat_start = 0
    idat_len = 0
    palette = UInt8[]
    trns = UInt8[]
    seen_ihdr = false
    seen_idat = false
    seen_iend = false
    seen_plte = false
    seen_trns = false
    idat_closed = false
    while pos <= length(bytes)
        pos + 7 <= length(bytes) || error("PNG chunk header is truncated")
        len = _rd_be32(bytes, pos); pos += 4
        ctype_start = pos
        _png_validate_chunk_type(bytes, ctype_start)
        is_ihdr = _png_chunk_type_eq(bytes, ctype_start, 0x49, 0x48, 0x44, 0x52)
        is_idat = _png_chunk_type_eq(bytes, ctype_start, 0x49, 0x44, 0x41, 0x54)
        is_plte = _png_chunk_type_eq(bytes, ctype_start, 0x50, 0x4c, 0x54, 0x45)
        is_trns = _png_chunk_type_eq(bytes, ctype_start, 0x74, 0x52, 0x4e, 0x53)
        is_iend = _png_chunk_type_eq(bytes, ctype_start, 0x49, 0x45, 0x4e, 0x44)
        pos += 4
        data_stop = pos + len - 1
        crc_pos = data_stop + 1
        data_stop <= length(bytes) ||
            error("PNG chunk '$(_png_chunk_type_string(bytes, ctype_start))' length $len exceeds the file size")
        crc_pos + 3 <= length(bytes) ||
            error("PNG chunk '$(_png_chunk_type_string(bytes, ctype_start))' CRC is truncated")
        expected_crc = UInt32(_rd_be32(bytes, crc_pos))
        _png_crc_matches(bytes, ctype_start, pos, data_stop, expected_crc) ||
            error("PNG chunk '$(_png_chunk_type_string(bytes, ctype_start))' CRC mismatch")
        seen_ihdr || is_ihdr || error("PNG first chunk must be IHDR")
        known_chunk = is_ihdr || is_idat || is_plte || is_trns || is_iend
        !known_chunk && _png_chunk_is_critical(bytes, ctype_start) &&
            error("unsupported PNG critical chunk '$(_png_chunk_type_string(bytes, ctype_start))'")
        if is_ihdr
            !seen_ihdr || error("PNG contains multiple IHDR chunks")
            len == 13 || error("PNG IHDR chunk length must be 13")
            W = _rd_be32(bytes, pos); H = _rd_be32(bytes, pos+4)
            bitdepth = bytes[pos+8]; colortype = bytes[pos+9]
            bytes[pos+10] == 0 || error("unsupported PNG compression method $(bytes[pos+10])")
            bytes[pos+11] == 0 || error("unsupported PNG filter method $(bytes[pos+11])")
            interlace = bytes[pos+12]
            (W > 0 && H > 0) || error("PNG dimensions must be positive")
            seen_ihdr = true
        elseif is_idat
            !idat_closed || error("PNG IDAT chunks must be consecutive")
            seen_idat = true
            if len > 0
                if idat_start == 0 && isempty(idat)
                    idat_start = pos
                    idat_len = len
                else
                    if idat_start != 0
                        sizehint!(idat, idat_len + len)
                        append!(idat, @view bytes[idat_start:idat_start + idat_len - 1])
                        idat_start = 0
                        idat_len = 0
                    end
                    append!(idat, @view bytes[pos:pos+len-1])
                end
            end
        elseif is_plte
            !seen_plte || error("PNG contains multiple PLTE chunks")
            !seen_idat || error("PNG PLTE chunk must appear before IDAT")
            !seen_trns || error("PNG PLTE chunk must appear before tRNS")
            colortype in (2, 3, 6) ||
                error("PNG PLTE chunk is not permitted for color type $colortype")
            (len > 0 && len % 3 == 0 && len <= 768) ||
                error("PNG PLTE chunk is malformed")
            colortype != 3 || len ÷ 3 <= (1 << bitdepth) ||
                error("PNG PLTE has more entries than its bit depth permits")
            palette = collect(@view bytes[pos:pos+len-1])
            seen_plte = true
        elseif is_trns
            !seen_trns || error("PNG contains multiple tRNS chunks")
            !seen_idat || error("PNG tRNS chunk must appear before IDAT")
            colortype in (0, 2, 3) ||
                error("PNG tRNS chunk is not permitted for color type $colortype")
            colortype != 3 || seen_plte ||
                error("PNG palette tRNS chunk must appear after PLTE")
            trns = collect(@view bytes[pos:pos+len-1])
            seen_trns = true
        elseif is_iend
            len == 0 || error("PNG IEND chunk must be empty")
            seen_idat || error("PNG IEND chunk must appear after IDAT")
            crc_pos + 3 == length(bytes) ||
                error("PNG IEND chunk must be the final chunk")
            seen_iend = true
            break
        elseif seen_idat
            idat_closed = true
        end
        pos += len + 4                          # data + CRC
    end
    seen_ihdr || error("PNG IHDR chunk is missing")
    seen_idat || error("PNG IDAT chunk is missing")
    seen_iend || error("PNG IEND chunk is missing")
    (interlace == 0 || interlace == 1) || error("unsupported PNG interlace method $interlace")
    if colortype == 3 || (colortype == 0 && bitdepth in (1,2,4))
        if colortype == 3
            bitdepth in (1,2,4,8) || error("unsupported PNG palette bit depth $bitdepth")
            (!isempty(palette) && length(palette)%3 == 0 && length(palette)<=768) ||
                error("PNG palette is missing or malformed")
            length(trns)<=length(palette)÷3 ||
                error("PNG tRNS palette alpha data is longer than the palette")
            pixel_palette = palette
            transparency = trns
            channels = isempty(trns) ? 3 : 4
        else
            pixel_palette = nothing
            transparency = _png_transparent_samples(trns,seen_trns,colortype,Int(bitdepth))
            channels = transparency === nothing ? 1 : 2
        end
        packed_depth = Int(bitdepth)
        expected = _png_expected_raw_size(W,H,packed_depth,interlace)
        idat_payload = _png_idat_payload(bytes,idat,idat_start,idat_len)
        raw = _png_inflate_exact_scanlines(idat_payload,expected)
        img = Array{Float64}(undef,H,W,channels)
        conversion = pixel_palette === nothing ? transparency :
                     _PngPaletteLUT(pixel_palette, transparency)
        return _png_decode_passes!(img, raw, W, H, interlace, packed_depth,
            (img, raw, p, rows, cols, stride, x0, y0, xstep, ystep) ->
                _png_store_packed_pass!(img, raw, p, rows, cols, stride, x0, y0,
                                        xstep, ystep, packed_depth, conversion))
    end
    (bitdepth == 8 || bitdepth == 16) ||
        error("unsupported PNG bit depth $bitdepth for color type $colortype")
    channels = colortype == 0 ? 1 : colortype == 2 ? 3 : colortype == 4 ? 2 :
               colortype == 6 ? 4 :
               error("unsupported PNG color type $colortype")
    bps = Int(bitdepth) ÷ 8                     # bytes per sample
    bpp = channels * bps                        # bytes per pixel (filter window)
    transparent_samples = _png_transparent_samples(
        trns, seen_trns, colortype, Int(bitdepth))
    expected = _png_expected_raw_size(W, H, Int(bitdepth) * channels, interlace)
    idat_payload = _png_idat_payload(bytes, idat, idat_start, idat_len)
    raw = _png_inflate_exact_scanlines(idat_payload, expected)
    output_channels = channels + (transparent_samples === nothing ? 0 : 1)
    img = Array{Float64}(undef, H, W, output_channels)
    norm = bitdepth == 16 ? 65535.0 : 255.0
    return _png_decode_passes!(img, raw, W, H, interlace, Int(bitdepth) * channels,
        (img, raw, p, rows, cols, stride, x0, y0, xstep, ystep) ->
            _png_store_pass!(img, raw, p, rows, cols, stride, x0, y0, xstep, ystep,
                             channels, bps, bpp, norm, transparent_samples))
end

"""
    load_png(path) -> Array{Float64,3}

Decode PNG grayscale at 1/2/4/8/16 bits, indexed color at 1/2/4/8 bits, and
RGB or explicit alpha formats at 8/16 bits into an H×W×C array in [0,1].
Supports full INFLATE, all five filters, Adam7 interlacing, and tRNS transparency.
"""
function load_png(path::String)
    _decode_png(read(path))
end

@inline function _is_jpeg_bytes(bytes::AbstractVector{UInt8})
    length(bytes) >= 3 &&
        bytes[1] == 0xff && bytes[2] == 0xd8 && bytes[3] == 0xff
end

"""Decode a JPEG/JPG file into an H×W×3 RGB array in [0,1]."""
load_jpeg(path::String) = _decode_jpeg(read(path); label="JPEG image")

# ===== KTX2 (Khronos texture container) — uncompressed, Zstandard- and zlib-supercompressed decode =====
# Basis Universal payloads (vkFormat 0: ETC1S with BasisLZ, and UASTC) are
# decoded to the RGBA32 pixels of the reference transcoder (basis_universal.jl).
const _KTX2_IDENTIFIER = UInt8[0xAB, 0x4B, 0x54, 0x58, 0x20, 0x32, 0x30, 0xBB,
                               0x0D, 0x0A, 0x1A, 0x0A]

# Supported uncompressed Vulkan formats ->
# (channel count, component kind, color space).
# 8- and 16-bit UNORM/SRGB decode to [0,1]; 16/32-bit SFLOAT and the packed
# unsigned floats decode to linear unclamped HDR values (used by KTX2
# environment maps), reusing the EXR float helpers. three.js KTX2Loader uploads
# each of these (FORMAT_MAP, KTX2Loader.js:977-998), the 16-bit UNORM one as a
# normalized UnsignedShortType texture and the packed ones as
# UnsignedInt101111Type / UnsignedInt5999Type that the GPU decodes.
const _KTX2_VKFORMATS = Dict{Int,Tuple{Int,Symbol,Symbol}}(
    9 => (1, :unorm8, :linear), 15 => (1, :unorm8, :srgb),
    16 => (2, :unorm8, :linear), 22 => (2, :unorm8, :srgb),
    23 => (3, :unorm8, :linear), 29 => (3, :unorm8, :srgb),
    37 => (4, :unorm8, :linear), 43 => (4, :unorm8, :srgb),
    76 => (1, :sfloat16, :linear), 83 => (2, :sfloat16, :linear),
    90 => (3, :sfloat16, :linear), 91 => (4, :unorm16, :linear),
    97 => (4, :sfloat16, :linear),
    100 => (1, :sfloat32, :linear), 103 => (2, :sfloat32, :linear),
    106 => (3, :sfloat32, :linear), 109 => (4, :sfloat32, :linear),
    122 => (3, :ufloat_b10g11r11, :linear), 123 => (3, :ufloat_e5b9g9r9, :linear),
)

# typeSize of a format (KTX 2.0: the component size, 4 for a PACK32 format).
_ktx2_comp_bytes(kind::Symbol) = kind === :unorm8 ? 1 : (kind === :sfloat16 || kind === :unorm16) ? 2 : 4

# Little-endian u64 from two u32 reads (`_rd_le32` is defined later in-module).
@inline _rd_le64(b, i) = _rd_le32(b, i) | (_rd_le32(b, i + 4) << 32)

@inline function _is_ktx2_bytes(bytes::AbstractVector{UInt8})
    length(bytes) >= 12 && (@views bytes[1:12]) == _KTX2_IDENTIFIER
end

# Read a string value from the key/value data section.
# KVD entries are: keyAndValueByteLength (u32), NUL-terminated key, value bytes,
# then 0-3 bytes of padding to a 4-byte boundary.
function _ktx2_key_value(bytes::AbstractVector{UInt8}, kvd_off::Int,
                         kvd_len::Int, key::AbstractVector{UInt8})
    (kvd_len > 0 && kvd_off >= 0 && kvd_off + kvd_len <= length(bytes)) || return nothing
    pos = kvd_off + 1                              # 1-based start of KVD
    stop = kvd_off + kvd_len                       # 1-based last KVD byte
    while pos + 3 <= stop
        n = _rd_le32(bytes, pos)                   # keyAndValueByteLength
        pos += 4
        (n >= 1 && pos + n - 1 <= stop) || break
        kstart = pos; kstop = pos + n - 1
        knul = kstart
        while knul <= kstop && bytes[knul] != 0x00
            knul += 1
        end
        if knul <= kstop && (knul - kstart) == length(key) &&
           (@views bytes[kstart:(knul - 1)]) == key
            vstart = knul + 1
            vstop = vstart
            while vstop <= kstop && bytes[vstop] != 0x00
                vstop += 1
            end
            return String(@view bytes[vstart:(vstop - 1)])
        end
        pos = kstart + n
        pos += (4 - (n % 4)) % 4                    # 4-byte value padding
    end
    return nothing
end

_ktx2_orientation(bytes, kvd_off, kvd_len) =
    _ktx2_key_value(bytes, kvd_off, kvd_len, b"KTXorientation")
_ktx2_swizzle(bytes, kvd_off, kvd_len) =
    _ktx2_key_value(bytes, kvd_off, kvd_len, b"KTXswizzle")

# The base level of a KTX2 file (load_ktx2, TextureLoader, glTF image/ktx2).
_decode_ktx2(bytes::AbstractVector{UInt8}) = first(_ktx2_decode(bytes, false))

# Every level of a KTX2 file, base first: three.js KTX2Loader's
# `texture.mipmaps` (createRawTexture, KTX2Loader.js:1138-1210).
_decode_ktx2_levels(bytes::AbstractVector{UInt8}) = _ktx2_decode(bytes, true)

# Bytes per pixel of a supported vkFormat: channels times the component size,
# or the 32-bit word of a packed format.
_ktx2_pixel_bytes(channels::Int, kind::Symbol) =
    kind === :ufloat_b10g11r11 || kind === :ufloat_e5b9g9r9 ? 4 : channels * _ktx2_comp_bytes(kind)

# Decode the levels of a KTX2 file: all of them with `all_levels`, otherwise
# only the base level. The range of every level is checked either way, as
# ktx-parse reads each level's data (three.js fails on one out of the file).
function _ktx2_decode(bytes::AbstractVector{UInt8}, all_levels::Bool)
    length(bytes) >= 80 ||
        error("KTX2 image is truncated: a valid header needs at least 80 bytes, got $(length(bytes))")
    _is_ktx2_bytes(bytes) ||
        error("KTX2 identifier mismatch; data is not a KTX2 file")
    vkFormat    = _rd_le32(bytes, 13)
    typeSize    = _rd_le32(bytes, 17)
    pixelWidth  = _rd_le32(bytes, 21)
    pixelHeight = _rd_le32(bytes, 25)
    pixelDepth  = _rd_le32(bytes, 29)
    layerCount  = _rd_le32(bytes, 33)
    faceCount   = _rd_le32(bytes, 37)
    levelCount  = _rd_le32(bytes, 41)
    superScheme = _rd_le32(bytes, 45)
    kvdOffset   = _rd_le32(bytes, 57)
    kvdLength   = _rd_le32(bytes, 61)

    # KTX 2.0 supercompressionScheme values: 0 none, 1 BasisLZ, 2 Zstandard, 3 ZLIB.
    superScheme in (0, 1, 2, 3) ||
        error("KTX2 supercompression scheme $superScheme is not supported; only none (0), BasisLZ (1), Zstandard (2) and ZLIB (3) are implemented")
    if vkFormat == 0
        typeSize == 1 || error("KTX2 typeSize must be 1 for vkFormat 0")
        return _ktx2_decode_basis(convert(Vector{UInt8}, bytes), all_levels)
    end
    superScheme == 1 &&
        error("KTX2 BasisLZ supercompression needs vkFormat 0, got $vkFormat")
    haskey(_KTX2_VKFORMATS, vkFormat) ||
        error("KTX2 vkFormat $vkFormat is not supported; only uncompressed 8-bit UNORM/SRGB, 16-bit UNORM (RGBA), 16/32-bit SFLOAT R/RG/RGB/RGBA and packed B10G11R11/E5B9G9R9 UFLOAT formats are implemented")
    channels, kind, _ = _KTX2_VKFORMATS[vkFormat]
    cbytes = _ktx2_comp_bytes(kind)
    typeSize == cbytes ||
        error("KTX2 typeSize $typeSize does not match vkFormat $vkFormat component size $cbytes")
    (pixelWidth > 0 && pixelHeight > 0) ||
        error("KTX2 image has non-positive dimensions $(pixelWidth)x$(pixelHeight)")
    pixelDepth == 0 ||
        error("KTX2 3D textures (pixelDepth=$pixelDepth) are not supported")
    faceCount == 1 ||
        error("KTX2 cube maps (faceCount=$faceCount) are not supported")
    layerCount == 0 ||
        error("KTX2 texture arrays (layerCount=$layerCount) are not supported")
    # levelCount 0 asks for mipmaps generated at load time and stores one
    # level (ktx-parse reads max(1, levelCount) levels).
    nlevels = max(levelCount, 1)

    pixel_bytes = _ktx2_pixel_bytes(channels, kind)
    # 80-byte header and the level index, checked before the chain length so
    # that a crafted levelCount cannot loop past the file.
    nlevels <= (length(bytes) - 80) ÷ 24 ||
        error("KTX2 level index is truncated")
    # A full chain ends at 1x1 (KTX 2.0: levelCount <= log2(max(width, height)) + 1).
    max_levels = 8 * sizeof(Int) - leading_zeros(max(pixelWidth, pixelHeight))
    nlevels <= max_levels ||
        error("KTX2 levelCount $levelCount exceeds the $max_levels levels of a $(pixelWidth)x$(pixelHeight) mip chain")
    # Level data must fit in the file, uncompressed or after the largest
    # expansion of its supercompression (DEFLATE 1032:1, zlib's deflateBound;
    # Zstandard 32768:1, a 4-byte RLE block per 128 KiB). Bound the dimensions
    # (overflow-safe) before computing `expected`, so a crafted huge
    # width/height can neither overflow the Int64 product nor allocate more
    # than the file can describe.
    max_level_bytes = superScheme == 0 ? length(bytes) :
        _checked_mul_int(length(bytes), superScheme == 2 ? _KTX2_MAX_ZSTD_RATIO :
                                        _KTX2_MAX_DEFLATE_RATIO, "KTX2 file")
    maxpix = max_level_bytes ÷ max(1, pixel_bytes)
    (pixelWidth <= maxpix && pixelHeight <= maxpix && pixelWidth <= maxpix ÷ pixelHeight) ||
        error("KTX2 dimensions $(pixelWidth)x$(pixelHeight) exceed the $(length(bytes))-byte file")
    flips = _ktx2_flips(bytes, kvdOffset, kvdLength)
    images = Array{Float64,3}[]
    for level in 0:(nlevels - 1)
        name = "level $level"
        w = max(1, pixelWidth >> level)
        h = max(1, pixelHeight >> level)
        entry = 81 + 24 * level
        byteOffset = _rd_le64(bytes, entry)
        byteLength = _rd_le64(bytes, entry + 8)
        uncompressedByteLength = _rd_le64(bytes, entry + 16)
        expected = w * h * pixel_bytes
        if superScheme == 0
            uncompressedByteLength == byteLength ||
                error("KTX2 $name uncompressedByteLength $uncompressedByteLength does not match byteLength $byteLength without supercompression")
            byteLength == expected ||
                error("KTX2 $name byteLength $byteLength does not match $(w)x$(h) pixels x $pixel_bytes bytes = $expected uncompressed bytes")
        else
            uncompressedByteLength == expected ||
                error("KTX2 $name uncompressedByteLength $uncompressedByteLength does not match $(w)x$(h) pixels x $pixel_bytes bytes = $expected bytes")
        end
        # Overflow-safe: byteOffset/byteLength come from a u64 read (signed Int), so a
        # crafted huge offset must not make `byteOffset + byteLength` wrap past the guard.
        (0 <= byteOffset <= length(bytes) && byteLength >= 0 &&
         byteLength <= length(bytes) - byteOffset) ||
            error("KTX2 $name data range exceeds the file length $(length(bytes))")
        (all_levels || level == 0) || continue
        image = if superScheme == 2
            # Zstandard (RFC 8878) level data, decoded to exactly
            # `uncompressedByteLength` bytes as three.js KTX2Loader does through
            # zstddec (examples/jsm/loaders/KTX2Loader.js, `zstd.decode`).
            stream = @view bytes[(byteOffset + 1):(byteOffset + byteLength)]
            data = try
                _zstd_decompress(stream, expected)
            catch err
                err isa ArgumentError || rethrow()
                throw(ArgumentError("KTX2 Zstandard $name data is invalid: $(err.msg)"))
            end
            length(data) == expected ||
                throw(ArgumentError("KTX2 Zstandard $name decodes to $(length(data)) bytes, expected $expected"))
            _ktx2_level_image(data, 0, w, h, channels, kind, cbytes, flips...)
        elseif superScheme == 3
            # ZLIB (RFC 1950) level data: inflate exactly `expected` bytes, with the
            # stream's own header and Adler-32 checks.
            stream = @view bytes[(byteOffset + 1):(byteOffset + byteLength)]
            data = try
                _zlib_inflate(stream, expected, nothing)
            catch err
                err isa ErrorException || rethrow()
                error("KTX2 ZLIB $name data is invalid: $(err.msg)")
            end
            length(data) == expected ||
                error("KTX2 ZLIB $name inflates to $(length(data)) bytes, expected $expected")
            _ktx2_level_image(data, 0, w, h, channels, kind, cbytes, flips...)
        else
            _ktx2_level_image(bytes, byteOffset, w, h, channels, kind, cbytes, flips...)
        end
        push!(images, image)
    end
    return images
end

# The payload the data format descriptor of a vkFormat 0 file declares (Khronos Data Format,
# basic descriptor block): :etc1s or :uastc, whether it holds alpha, and its color space.
function _ktx2_basis_format(bytes::AbstractVector{UInt8})
    offset, len = _rd_le32(bytes, 49), _rd_le32(bytes, 53)
    (len >= 44 && 80 <= offset <= length(bytes) && len <= length(bytes) - offset) ||
        error("KTX2 data format descriptor is truncated")
    model = Int(bytes[offset + 13])
    blocksize = _rd_le16(bytes, offset + 11)
    (_rd_le32(bytes, offset + 1) == len && blocksize in (40, 56) && blocksize + 4 == len) ||
        error("KTX2 Basis data format descriptor size is invalid")
    channel = Int(bytes[offset + 32] & 0x0f)
    bytes[offset + 15] in (0x01, 0x02) || error("KTX2 Basis transfer function is invalid")
    colorspace = bytes[offset + 15] == 0x02 ? :srgb : :linear
    model == 163 && return :etc1s, blocksize == 56, colorspace
    # Both RGBA (3) and RRRG (5) store data in the transcoder's alpha channel.
    model == 166 && return :uastc, channel in (3, 5), colorspace
    error("KTX2 vkFormat 0 color model $model is not supported; only Basis Universal ETC1S (163) and UASTC LDR 4x4 (166) are implemented")
end

# The levels of a Basis Universal file, as `_ktx2_decode` returns them: RGB, or RGBA when the
# descriptor declares alpha.
function _ktx2_decode_basis(bytes::Vector{UInt8}, all_levels::Bool)
    kind, alpha, _ = _ktx2_basis_format(bytes)
    width, height, depth, layers, faces, level_count, scheme =
        ntuple(i -> _rd_le32(bytes, 21 + 4 * (i - 1)), 7)
    (width > 0 && height > 0) ||
        error("KTX2 image has non-positive dimensions $(width)x$(height)")
    depth == 0 || error("KTX2 3D textures (pixelDepth=$depth) are not supported")
    faces == 1 || error("KTX2 cube maps (faceCount=$faces) are not supported")
    layers == 0 || error("KTX2 texture arrays (layerCount=$layers) are not supported")
    (scheme == 1) == (kind === :etc1s) ||
        error("KTX2 supercompression scheme $scheme does not apply to Basis Universal $(uppercase(String(kind))) data")
    nlevels = max(level_count, 1)
    nlevels <= (length(bytes) - 80) ÷ 24 || error("KTX2 level index is truncated")
    nlevels <= 8 * sizeof(Int) - leading_zeros(max(width, height)) ||
        error("KTX2 levelCount $level_count exceeds the mip chain of a $(width)x$(height) image")
    # UASTC stores a byte per pixel; runs in ETC1S data have no fixed limit, so a file may
    # describe 2^17 pixels for each of its bytes.
    ratio = scheme == 0 ? 1 : scheme == 1 ? 1 << 17 : scheme == 2 ? _KTX2_MAX_ZSTD_RATIO :
            _KTX2_MAX_DEFLATE_RATIO
    limit = _checked_mul_int(length(bytes), ratio, "KTX2 file")
    (width <= limit && height <= limit && width <= limit ÷ height) ||
        error("KTX2 dimensions $(width)x$(height) exceed the $(length(bytes))-byte file")
    channels = alpha ? 4 : 3
    flips = _ktx2_flips(bytes, _rd_le32(bytes, 57), _rd_le32(bytes, 61))
    codebook = kind === :etc1s ?
        _basis_etc1s_global(bytes, _rd_le64(bytes, 65), _rd_le64(bytes, 73), nlevels, alpha) : nothing
    images = Array{Float64,3}[]
    for level in 0:(nlevels - 1)
        w, h = max(1, width >> level), max(1, height >> level)
        offset, len, full = ntuple(i -> _rd_le64(bytes, 81 + 24 * level + 8 * (i - 1)), 3)
        (80 + 24nlevels <= offset <= length(bytes) && 0 < len <= length(bytes) - offset) ||
            error("KTX2 level $level data range exceeds the file length $(length(bytes))")
        kind === :etc1s && full != 0 &&
            error("KTX2 BasisLZ level $level uncompressedByteLength must be 0")
        expected = 16 * cld(w, 4) * cld(h, 4)
        kind === :etc1s || (scheme == 0 ? len : full) == expected ||
            error("KTX2 level $level holds $(scheme == 0 ? len : full) bytes, expected $expected for $(w)x$(h) UASTC pixels")
        (all_levels || level == 0) || continue
        pixels = if codebook !== nothing
            models, slices = codebook
            _basis_etc1s_image(bytes, (offset, len), slices[level + 1], models, w, h, alpha)
        elseif scheme == 0
            _basis_uastc_image(bytes, offset, w, h, channels)
        else
            stream = @view bytes[(offset + 1):(offset + len)]
            data = scheme == 2 ? _zstd_decompress(stream, expected) :
                   _zlib_inflate(stream, expected, nothing)
            length(data) == expected ||
                error("KTX2 level $level decodes to $(length(data)) bytes, expected $expected")
            _basis_uastc_image(data, 0, w, h, channels)
        end
        push!(images, _ktx2_level_image(pixels, 0, w, h, channels, :unorm8, 1, flips...))
    end
    return images
end

# The color space a KTX2 file declares: its vkFormat's, or the descriptor's for Basis data.
_ktx2_colorspace(bytes::AbstractVector{UInt8}) =
    _rd_le32(bytes, 13) == 0 ? _ktx2_basis_format(bytes)[3] : _KTX2_VKFORMATS[_rd_le32(bytes, 13)][3]

# Unsigned 11- and 10-bit floats (Vulkan "Unsigned 11-Bit/10-Bit
# Floating-Point Numbers"): a 5-bit exponent with bias 15 and a 6- or 5-bit
# mantissa, no sign; exponent 0 is denormal (m / 2^bits * 2^-14), exponent 31
# infinity (m = 0) or NaN.
@inline function _ktx2_ufloat(x::UInt32, mantissa_bits::Int)
    e = Int(x >> mantissa_bits)
    m = Int(x & ((UInt32(1) << mantissa_bits) - UInt32(1)))
    e == 31 && return m == 0 ? Inf : NaN
    e == 0 && return ldexp(Float64(m), -14 - mantissa_bits)
    return ldexp(Float64(m + (1 << mantissa_bits)), e - 15 - mantissa_bits)
end

# VK_FORMAT_B10G11R11_UFLOAT_PACK32: R in bits 0-10, G in 11-21, B in 22-31.
@inline function _ktx2_b10g11r11(v::UInt32, channel::Int)
    channel == 1 && return _ktx2_ufloat(v & 0x000007ff, 6)
    channel == 2 && return _ktx2_ufloat((v >> 11) & 0x000007ff, 6)
    return _ktx2_ufloat(v >> 22, 5)
end

# VK_FORMAT_E5B9G9R9_UFLOAT_PACK32: 9-bit mantissas R (bits 0-8), G (9-17),
# B (18-26) and a shared 5-bit exponent (27-31), value = m * 2^(e - 15 - 9)
# (Vulkan "Shared Exponent Format"; no implied one, no special values).
@inline _ktx2_e5b9g9r9(v::UInt32, channel::Int) =
    ldexp(Float64((v >> (9 * (channel - 1))) & 0x000001ff), Int(v >> 27) - 24)

# (flip_x, flip_y) of the KTXorientation metadata.
function _ktx2_flips(bytes::AbstractVector{UInt8}, kvdOffset::Int, kvdLength::Int)

    # Convert KTX's S/T orientation to the top-left, right/down array layout
    # used by the PNG/JPEG decoders. Missing metadata defaults to "rd".
    orient = _ktx2_orientation(bytes, kvdOffset, kvdLength)
    if orient !== nothing
        valid_orientation = ncodeunits(orient) == 2 &&
            codeunit(orient, 1) in (UInt8('r'), UInt8('l')) &&
            codeunit(orient, 2) in (UInt8('d'), UInt8('u'))
        valid_orientation ||
            error("KTX2 KTXorientation must be one of rd, ru, ld, or lu")
    end
    flip_x = orient !== nothing && codeunit(orient, 1) == UInt8('l')
    flip_y = orient !== nothing && codeunit(orient, 2) == UInt8('u')
    return flip_x, flip_y
end

# The H×W×C image of row-major level data starting after `byteOffset` bytes.
function _ktx2_level_image(bytes::AbstractVector{UInt8}, byteOffset::Int, pixelWidth::Int,
                           pixelHeight::Int, channels::Int, kind::Symbol, cbytes::Int,
                           flip_x::Bool, flip_y::Bool)
    pixel_bytes = _ktx2_pixel_bytes(channels, kind)
    # The level data (in bounds, checked above) is row-major; the H×W×C image
    # is column-major, so rows are stored a band at a time, column by column.
    img = Array{Float64}(undef, pixelHeight, pixelWidth, channels)
    row_bytes = pixelWidth * pixel_bytes
    @inbounds for y0 in 1:_KTX2_BAND_ROWS:pixelHeight
        y1 = min(pixelHeight, y0 + _KTX2_BAND_ROWS - 1)
        for x in 1:pixelWidth
            scol = flip_x ? (pixelWidth - x + 1) : x
            for y in y0:y1
                srow = flip_y ? (pixelHeight - y + 1) : y
                px = byteOffset + (srow - 1) * row_bytes + (scol - 1) * pixel_bytes  # 0-based
                if kind === :ufloat_b10g11r11 || kind === :ufloat_e5b9g9r9
                    word = UInt32(_rd_le32(bytes, px + 1))
                    for c in 1:channels
                        img[y, x, c] = kind === :ufloat_b10g11r11 ? _ktx2_b10g11r11(word, c) :
                                       _ktx2_e5b9g9r9(word, c)
                    end
                    continue
                end
                for c in 1:channels
                    b1 = px + (c - 1) * cbytes + 1                     # 1-based component byte
                    img[y, x, c] = kind === :unorm8 ? bytes[b1] / 255.0 :
                                   kind === :sfloat16 ? _half_to_float(_rd_le16(bytes, b1)) :
                                   kind === :unorm16 ? _rd_le16(bytes, b1) / 65535.0 :
                                   Float64(_rd_f32(bytes, b1))
                end
            end
        end
    end
    return img
end

const _KTX2_BAND_ROWS = 16
const _KTX2_MAX_DEFLATE_RATIO = 1032
const _KTX2_MAX_ZSTD_RATIO = 32768

"""
    load_ktx2(path) -> Array{Float64,3}

Decode a KTX2 (Khronos texture) file into an `H×W×C` image, matching the
layout produced by [`load_png`](@ref). Supports 8-bit R/RG/RGB/RGBA
`UNORM`/`SRGB` formats and `R16G16B16A16_UNORM` (decoded to `[0, 1]`),
16/32-bit `SFLOAT` R/RG/RGB/RGBA formats and the packed
`B10G11R11_UFLOAT_PACK32` and `E5B9G9R9_UFLOAT_PACK32` formats (decoded to
linear unclamped HDR values, as the GPU decodes what three.js `KTX2Loader`
uploads), stored without supercompression, with Zstandard supercompression (scheme 2, decoded by
[`zstd_decompress`](@ref) as three.js `KTX2Loader` decodes it), or with ZLIB
supercompression (scheme 3, which three.js `KTX2Loader` does not read), and
honors the `KTXorientation` metadata. Basis Universal files (`vkFormat` 0), both
ETC1S with BasisLZ supercompression and UASTC LDR 4x4, decode to the 8-bit RGB
or RGBA pixels of the reference transcoder; video and UASTC HDR files raise an
error. Corrupt Zstandard level data raises an `ArgumentError`.

A file with a mip chain (`levelCount` above 1) is read: `load_ktx2`
returns its base level (the first of three.js's `texture.mipmaps`), and
[`TextureLoader`](@ref) attaches the other levels, decoded the same way, as
the texture's `mipmaps`. Every level's data range is checked.
"""
load_ktx2(path::String) = _decode_ktx2(read(path))

function _decode_image_bytes(bytes::AbstractVector{UInt8}, path::String)
    _is_png_bytes(bytes) && return _decode_png(bytes)
    _is_jpeg_bytes(bytes) && return _decode_jpeg(bytes; label="JPEG image")
    _is_ktx2_bytes(bytes) && return _decode_ktx2(bytes)
    error("unsupported image format for $path; TextureLoader supports PNG, JPEG/JPG, and KTX2")
end

"""
    load_image(path) -> Array{Float64,3}

Decode a PNG, JPEG/JPG, or KTX2 image by inspecting the file bytes.
Use [`load_rgbe`](@ref) / [`RGBELoader`](@ref) for Radiance HDR files.
"""
function load_image(path::String)
    return _decode_image_bytes(read(path), path)
end

function _ktx2_texture_data(image::Array{Float64,3},
                            swizzle::Union{Nothing,String}=nothing)
    height, width, channels = size(image)
    if swizzle === nothing
        channels >= 3 && return image
        expanded = zeros(Float64, height, width, 3)
        @views expanded[:, :, 1:channels] .= image
        return expanded
    end
    valid = ncodeunits(swizzle) == 4 && all(
        index -> codeunit(swizzle, index) in
                 (UInt8('r'), UInt8('g'), UInt8('b'), UInt8('a'),
                  UInt8('0'), UInt8('1')),
        1:4)
    valid || error("KTX2 KTXswizzle must contain exactly four rgba01 components")
    output_channels = codeunit(swizzle, 4) == UInt8('1') ? 3 : 4
    expanded = Array{Float64}(undef, height, width, output_channels)
    @inbounds for output_channel in 1:output_channels
        symbol = codeunit(swizzle, output_channel)
        source_channel = symbol == UInt8('r') ? 1 :
                         symbol == UInt8('g') ? 2 :
                         symbol == UInt8('b') ? 3 :
                         symbol == UInt8('a') ? 4 : 0
        fallback = symbol == UInt8('1') ||
                   (symbol == UInt8('a') && channels < 4) ? 1.0 : 0.0
        for x in 1:width, y in 1:height
            expanded[y, x, output_channel] =
                1 <= source_channel <= channels ?
                    image[y, x, source_channel] : fallback
        end
    end
    return expanded
end

"""Load a PNG, JPEG/JPG, or KTX2 image (see [`load_ktx2`]) into a [`Texture`].

PNG and JPEG textures default to sRGB. KTX2 textures infer linear or sRGB from
their Vulkan format or the Basis data format descriptor. Single-channel and
two-channel KTX2 images are expanded
to RGB using Vulkan's zero defaults for missing color components, and
`KTXswizzle` component mappings are honored. An explicit `colorspace` keyword
overrides the default.

A KTX2 texture samples the texels three.js `KTX2Loader` samples: its
`DataTexture` has `flipY = false` and the loader does not read
`KTXorientation`, so UV `(0, 0)` is the first stored texel. The stored rows
are reversed into Diff3D's row order (as for `KTXLoader` and `DDSLoader`), and
an `l` or `u` orientation is not applied here ([`load_ktx2`](@ref) applies
it). Diff3D 2.0 kept the top-first layout of `load_ktx2`, which drew a file
without `KTXorientation` upside down relative to three.js.

A KTX2 mip chain (`levelCount` above 1) becomes the texture's `mipmaps` (the
levels after the base, as three.js `KTX2Loader` gives them in
`texture.mipmaps`), unless a `mipmaps` keyword is given. Basis textures use
`min_filter=:linear_mipmap_linear` and `mag_filter=:linear`. Uncompressed textures
use `min_filter=:nearest_mipmap_nearest` and `mag_filter=:nearest` (`filter=:nearest`).
A `filter`, `min_filter` or `mag_filter` keyword sets the filters as for
[`Texture`](@ref). A single-level KTX2 texture keeps the `Texture` default
bilinear filter of Diff3D 2.0, where `KTX2Loader` uses `NearestFilter`.
The levels are read by [`sample_texture_lod`](@ref),
[`sample_texture_auto`](@ref) and [`sample_texture_aniso`](@ref). The CPU
renderers ([`render!`](@ref), `render_msaa!`, `render_pooled!` and
`render_tiled!`) do not read them: every 2D map, a displacement map included,
is sampled at its base level, so a minified texture there shows the base
level, where three.js shows the authored level for the footprint (only
environment cube maps use mip levels in those renderers).
[`save_webgl_html`](@ref) uploads the authored levels, as three.js uploads
`texture.mipmaps`, for a power-of-two texture with a mipmap `min_filter`,
so the viewer draws a minified texture as three.js does; the physical-material
maps the viewer packs into one texture are packed level by level. WebGL 1 needs the
chain down to 1x1: when the file stops above it, each missing level is the
2x2 average of the one above. three.js allocates only the file's levels
(`texStorage2D`, WebGLTextures.js) and samples the last one for coarser
footprints; WebGL 1 has no maximum-level setting to do that, so the two agree
there when the last level is uniform and otherwise differ. A texture whose `mipmaps` are what [`generate_mipmaps!`](@ref) builds,
or that has none, is sent without levels and WebGL generates them.
"""
function TextureLoader(path::String; kwargs...)
    bytes = read(path)
    if _is_ktx2_bytes(bytes)
        levels = _decode_ktx2_levels(bytes)
        swizzle = _ktx2_swizzle(
            bytes, _rd_le32(bytes, 57), _rd_le32(bytes, 61))
        # KTX2Loader returns a DataTexture (flipY = false, DataTexture.js:71) of
        # the stored rows and does not read KTXorientation, so UV (0, 0)
        # samples the first stored texel. `_decode_ktx2_levels` applied the
        # orientation for the top-first image layout; undo it and reverse the
        # rows into Diff3D's row order (row 1 at v = 1), as KTXLoader does.
        flip_x, flip_y = _ktx2_flips(bytes, _rd_le32(bytes, 57), _rd_le32(bytes, 61))
        levels = map(levels) do level
            data = _ktx2_texture_data(level, swizzle)
            data = flip_y ? data : reverse(data; dims=1)
            return flip_x ? reverse(data; dims=2) : data
        end
        mipmaps = levels[2:end]
        kw = haskey(kwargs, :mipmaps) ? kwargs : (; mipmaps=mipmaps, kwargs...)
        # A mip chain is sampled as KTX2Loader sets it up for an uncompressed
        # format (KTX2Loader.js:1222-1224): the nearest texel of the nearest
        # level. Any filter keyword replaces all three.
        # A Basis texture is filtered as a compressed one (KTX2Loader.js
        # createRawTexture): trilinear over its mip chain.
        if length(levels) > 1 && !any(k -> haskey(kwargs, k), (:filter, :min_filter, :mag_filter))
            kw = _rd_le32(bytes, 13) == 0 ? (; min_filter=:linear_mipmap_linear, kw...) :
                 (; filter=:nearest, min_filter=:nearest_mipmap_nearest, mag_filter=:nearest, kw...)
        end
        if !haskey(kwargs, :colorspace)
            return Texture(levels[1]; colorspace=_ktx2_colorspace(bytes), kw...)
        end
        return Texture(levels[1]; kw...)
    end
    image = _decode_image_bytes(bytes, path)
    return Texture(image; kwargs...)
end

# ========================== Audio decode ==========================

"""Decoded audio buffer data, with samples stored as frames × channels."""
struct AudioBufferData
    sample_rate::Int
    channels::Int
    samples::Matrix{Float64}

    function AudioBufferData(sample_rate::Int, channels::Int,
                             samples::Matrix{Float64})
        sample_rate > 0 ||
            throw(ArgumentError("audio sample_rate must be positive"))
        channels > 0 ||
            throw(ArgumentError("audio channels must be positive"))
        size(samples, 2) == channels ||
            throw(ArgumentError(
                "audio sample matrix has $(size(samples, 2)) channels, expected $channels"))
        return new(sample_rate, channels, samples)
    end
end

audio_duration(a::AudioBufferData) = size(a.samples, 1) / a.sample_rate

@inline function _le_u16(bytes::AbstractVector{UInt8}, pos::Int)
    pos + 1 <= length(bytes) || error("WAV chunk is truncated")
    return Int(bytes[pos]) | (Int(bytes[pos + 1]) << 8)
end

@inline function _le_u32(bytes::AbstractVector{UInt8}, pos::Int)
    pos + 3 <= length(bytes) || error("WAV chunk is truncated")
    return Int(bytes[pos]) | (Int(bytes[pos + 1]) << 8) |
           (Int(bytes[pos + 2]) << 16) | (Int(bytes[pos + 3]) << 24)
end

@inline function _le_i16(bytes::AbstractVector{UInt8}, pos::Int)
    u = _le_u16(bytes, pos)
    return u >= 0x8000 ? u - 0x10000 : u
end

@inline function _le_i24(bytes::AbstractVector{UInt8}, pos::Int)
    pos + 2 <= length(bytes) || error("WAV chunk is truncated")
    u = Int(bytes[pos]) | (Int(bytes[pos + 1]) << 8) | (Int(bytes[pos + 2]) << 16)
    return u >= 0x800000 ? u - 0x1000000 : u
end

@inline function _le_i32(bytes::AbstractVector{UInt8}, pos::Int)
    # Reinterpret the 32-bit pattern as signed. The old `u - 0x100000000` made the
    # subtrahend a UInt64 literal, promoting `u` to UInt64 and wrapping modularly,
    # so every negative 32-bit PCM sample decoded to a huge positive value.
    return Int(reinterpret(Int32, UInt32(_le_u32(bytes, pos))))
end

function _le_float32(bytes::AbstractVector{UInt8}, pos::Int)
    return reinterpret(Float32, UInt32(_le_u32(bytes, pos)))
end

function _le_float64(bytes::AbstractVector{UInt8}, pos::Int)
    pos + 7 <= length(bytes) || error("WAV chunk is truncated")
    lo = UInt64(_le_u32(bytes, pos))
    hi = UInt64(_le_u32(bytes, pos + 4))
    return reinterpret(Float64, lo | (hi << 32))
end

@inline _wav_chunk_type_string(bytes::AbstractVector{UInt8}, pos::Int) =
    String(@view bytes[pos:pos + 3])

function _wav_format_from_extensible(bytes::AbstractVector{UInt8}, fmt_start::Int,
                                     fmt_len::Int)
    fmt_len >= 40 || error("WAV extensible fmt chunk is truncated")
    cb_size = _le_u16(bytes, fmt_start + 16)
    cb_size >= 22 || error("WAV extensible fmt chunk is missing its subformat GUID")
    guid_start = fmt_start + 24
    _bytes4_eq(bytes, guid_start + 4, 0x00, 0x00, 0x10, 0x00) &&
        _bytes4_eq(bytes, guid_start + 8, 0x80, 0x00, 0x00, 0xaa) &&
        _bytes4_eq(bytes, guid_start + 12, 0x00, 0x38, 0x9b, 0x71) ||
        error("unsupported WAV extensible subformat GUID")
    return _le_u16(bytes, guid_start)
end

function _decode_wav(bytes::Vector{UInt8})
    length(bytes) >= 12 || error("WAV file is truncated")
    _bytes4_eq(bytes, 1, 0x52, 0x49, 0x46, 0x46) || error("not a RIFF WAV file")
    _bytes4_eq(bytes, 9, 0x57, 0x41, 0x56, 0x45) || error("RIFF file is not WAVE audio")
    riff_size = _le_u32(bytes, 5)
    riff_end = riff_size + 8
    riff_end <= length(bytes) || error("WAV RIFF size exceeds file length")
    fmt_start = 0
    fmt_len = 0
    data_start = 0
    data_len = 0
    pos = 13
    while pos + 7 <= riff_end
        chunk_id_start = pos
        chunk_len = _le_u32(bytes, pos + 4)
        chunk_start = pos + 8
        chunk_end = chunk_start + chunk_len - 1
        chunk_end <= riff_end ||
            error("WAV chunk $(_wav_chunk_type_string(bytes, chunk_id_start)) exceeds RIFF declared size")
        chunk_end <= length(bytes) ||
            error("WAV chunk $(_wav_chunk_type_string(bytes, chunk_id_start)) exceeds file length")
        if _bytes4_eq(bytes, chunk_id_start, 0x66, 0x6d, 0x74, 0x20) # "fmt "
            fmt_start = chunk_start
            fmt_len = chunk_len
        elseif _bytes4_eq(bytes, chunk_id_start, 0x64, 0x61, 0x74, 0x61) # "data"
            data_start = chunk_start
            data_len = chunk_len
        end
        pos = chunk_start + chunk_len + (isodd(chunk_len) ? 1 : 0)
    end
    fmt_start > 0 || error("WAV fmt chunk is missing")
    data_len > 0 || error("WAV data chunk is missing or empty")
    fmt_len >= 16 || error("WAV fmt chunk is truncated")
    format_tag = _le_u16(bytes, fmt_start)
    channels = _le_u16(bytes, fmt_start + 2)
    sample_rate = _le_u32(bytes, fmt_start + 4)
    block_align = _le_u16(bytes, fmt_start + 12)
    bits_per_sample = _le_u16(bytes, fmt_start + 14)
    format_tag == 0xfffe && (format_tag = _wav_format_from_extensible(bytes, fmt_start, fmt_len))
    channels > 0 || error("WAV channel count must be positive")
    sample_rate > 0 || error("WAV sample rate must be positive")
    bytes_per_sample = bits_per_sample ÷ 8
    bits_per_sample % 8 == 0 || error("WAV bits per sample must be byte-aligned")
    bytes_per_sample > 0 || error("WAV bits per sample must be positive")
    block_align == channels * bytes_per_sample ||
        error("WAV blockAlign does not match channels and bits per sample")
    data_len % block_align == 0 || error("WAV data chunk is not aligned to complete frames")
    frames = data_len ÷ block_align
    samples = Matrix{Float64}(undef, frames, channels)
    @inbounds for frame in 1:frames, ch in 1:channels
        p = data_start + (frame - 1) * block_align + (ch - 1) * bytes_per_sample
        samples[frame, ch] = if format_tag == 1
            if bits_per_sample == 8
                (Float64(bytes[p]) - 128.0) / 128.0
            elseif bits_per_sample == 16
                max(-1.0, Float64(_le_i16(bytes, p)) / 32767.0)
            elseif bits_per_sample == 24
                max(-1.0, Float64(_le_i24(bytes, p)) / 8388607.0)
            elseif bits_per_sample == 32
                max(-1.0, Float64(_le_i32(bytes, p)) / 2147483647.0)
            else
                error("unsupported PCM WAV bit depth $bits_per_sample")
            end
        elseif format_tag == 3
            if bits_per_sample == 32
                Float64(_le_float32(bytes, p))
            elseif bits_per_sample == 64
                _le_float64(bytes, p)
            else
                error("unsupported IEEE float WAV bit depth $bits_per_sample")
            end
        else
            error("unsupported WAV audio format tag $format_tag")
        end
    end
    return AudioBufferData(sample_rate, channels, samples)
end

"""Decode RIFF/WAVE PCM or IEEE-float audio into [`AudioBufferData`](@ref)."""
load_wav(path::String) = _decode_wav(read(path))

"""
    load_audio(path) -> AudioBufferData

Decode audio bytes supported by Diff3D.jl's loader surface. Currently supports
RIFF/WAVE PCM and IEEE-float WAV files; browser-specific compressed audio
decode remains outside this native loader.
"""
function load_audio(path::String)
    bytes = read(path)
    length(bytes) >= 12 && _bytes4_eq(bytes, 1, 0x52, 0x49, 0x46, 0x46) &&
        _bytes4_eq(bytes, 9, 0x57, 0x41, 0x56, 0x45) && return _decode_wav(bytes)
    error("unsupported audio format for $path; AudioLoader currently supports WAV")
end

"""Load a RIFF/WAVE audio buffer from disk."""
AudioLoader(path::String) = load_audio(path)

# ========================== Radiance RGBE / HDR decode ==========================

function _rgbe_read_line(bytes::Vector{UInt8}, pos::Int)
    pos <= length(bytes) || error("RGBE file ended before header completed")
    start = pos
    while pos <= length(bytes) && bytes[pos] != UInt8('\n')
        pos += 1
    end
    stop = pos - 1
    stop >= start && bytes[stop] == UInt8('\r') && (stop -= 1)
    pos <= length(bytes) && bytes[pos] == UInt8('\n') && (pos += 1)
    line = stop >= start ? String(@view bytes[start:stop]) : ""
    return line, pos
end

function _rgbe_parse_resolution(line::AbstractString)
    parts = split(strip(line))
    length(parts) == 4 || return nothing
    function axis_token(tok)
        length(tok) == 2 || return nothing
        sign = tok[1]
        axis = tok[2]
        (sign == '+' || sign == '-') || return nothing
        (axis == 'X' || axis == 'Y') || return nothing
        return (axis=axis, sign=sign)
    end
    a1 = axis_token(parts[1])
    a2 = axis_token(parts[3])
    (a1 === nothing || a2 === nothing) && return nothing
    n1 = tryparse(Int, parts[2])
    n2 = tryparse(Int, parts[4])
    (n1 === nothing || n2 === nothing || n1 <= 0 || n2 <= 0) && return nothing
    (a1.axis == 'Y' && a2.axis == 'X') ||
        error("RGBE loader supports Y-major resolution lines like -Y height +X width")
    return (height=n1, width=n2, y_sign=a1.sign, x_sign=a2.sign)
end

# RGBE -> linear (Greg Ward's rgbe.c `rgbe2float`): mantissa * 2^(e - 136),
# with e == 0 meaning black. Scales are powers of two, so multiplying by the
# tabulated scale is exact.
const _RGBE_SCALE = ntuple(i -> i == 1 ? 0.0 : ldexp(1.0, i - 1 - 136), 256)
const _RGBE_BAND_ROWS = 16

# Whether pixel data begins with a new-style RLE scanline header: two 2-bytes
# then a width whose top bit is clear (rgbe.c RGBE_ReadPixels_RLE). Otherwise
# the image is stored flat, as rgbe.c and three.js HDRLoader decide from the
# first scanline for the whole image.
@inline _rgbe_has_rle_header(bytes::Vector{UInt8}, pos::Int) =
    pos + 3 <= length(bytes) && bytes[pos] == 0x02 && bytes[pos + 1] == 0x02 &&
    (bytes[pos + 2] & 0x80) == 0x00

# Decode (when `buf !== nothing`) or only validate one RLE scanline starting at
# `pos`; returns the position after it. `buf` receives the 4 x width
# component planes.
function _rgbe_rle_scanline!(buf::Union{Nothing,AbstractMatrix{UInt8}}, bytes::Vector{UInt8},
                             pos::Int, width::Int)
    n = length(bytes)
    pos + 3 <= n || error("RGBE RLE scanline header is truncated")
    (bytes[pos] == 0x02 && bytes[pos + 1] == 0x02 && (bytes[pos + 2] & 0x80) == 0x00) ||
        error("RGBE RLE image has a scanline without an RLE header")
    encoded_width = (Int(bytes[pos + 2]) << 8) | Int(bytes[pos + 3])
    encoded_width == width ||
        error("RGBE RLE scanline width $encoded_width does not match header width $width")
    pos += 4
    @inbounds for c in 1:4
        x = 1
        while x <= width
            pos <= n || error("RGBE RLE scanline is truncated")
            count = Int(bytes[pos])
            pos += 1
            if count > 128
                run = count - 128
                x + run - 1 <= width || error("RGBE RLE run exceeds scanline width")
                pos <= n || error("RGBE RLE run value is truncated")
                if buf !== nothing
                    value = bytes[pos]
                    for i in x:(x + run - 1)
                        buf[c, i] = value
                    end
                end
                pos += 1
                x += run
            elseif count > 0
                x + count - 1 <= width || error("RGBE RLE literal exceeds scanline width")
                pos + count - 1 <= n || error("RGBE RLE literal is truncated")
                if buf !== nothing
                    for i in 0:(count - 1)
                        buf[c, x + i] = bytes[pos + i]
                    end
                end
                pos += count
                x += count
            else
                error("RGBE RLE packet length must be positive")
            end
        end
    end
    return pos
end

# rgbe.c / three.js HDRLoader (`/^#\?(\S+)/`): the magic token is "#?" plus a
# program name. HDRLoader reads header bytes as Latin-1 characters, so the
# byte after "#?" must not be one that JavaScript's \s matches (tab, line
# feed, vertical tab, form feed, carriage return, space, no-break space).
function _rgbe_magic_ok(line::String)
    ncodeunits(line) >= 3 && startswith(line, "#?") || return false
    b = codeunit(line, 3)
    return !(0x09 <= b <= 0x0d || b == 0x20 || b == 0xa0)
end

function _decode_rgbe(bytes::Vector{UInt8})
    line, pos = _rgbe_read_line(bytes, 1)
    _rgbe_magic_ok(line) || error("not a Radiance RGBE/HDR file")
    have_format = false
    resolution = nothing
    while pos <= length(bytes)
        line, pos = _rgbe_read_line(bytes, pos)
        s = strip(line)
        isempty(s) && continue
        parsed_resolution = _rgbe_parse_resolution(s)
        if parsed_resolution !== nothing
            resolution = parsed_resolution
            break
        elseif startswith(s, "FORMAT=")
            s == "FORMAT=32-bit_rle_rgbe" ||
                error("unsupported RGBE format $(repr(s)); expected FORMAT=32-bit_rle_rgbe")
            have_format = true
        end
    end
    have_format || error("RGBE FORMAT=32-bit_rle_rgbe header is required")
    resolution === nothing && error("RGBE resolution line is missing")

    height = resolution.height
    width = resolution.width
    use_rle = 8 <= width <= 0x7fff && _rgbe_has_rle_header(bytes, pos)
    # Validate every scanline before allocating the image, so a small file
    # cannot claim a huge resolution.
    if use_rle
        p = pos
        for _ in 1:height
            p = _rgbe_rle_scanline!(nothing, bytes, p, width)
        end
    else
        needed = _checked_mul_int(_checked_mul_int(4, width, "RGBE scanline data"),
                                  height, "RGBE scanline data")
        needed <= length(bytes) - pos + 1 || error("RGBE flat scanline is truncated")
    end
    img = Array{Float64}(undef, height, width, 3)
    # Decode a band of scanlines, then store it column by column: the image
    # is column-major, so writing whole rows would stride through memory.
    band = min(height, _RGBE_BAND_ROWS)
    buf = Array{UInt8}(undef, 4, width, band)
    flip_x = resolution.x_sign != '+'
    flip_y = resolution.y_sign != '-'
    for sy0 in 1:band:height
        rows = min(band, height - sy0 + 1)
        for k in 1:rows
            if use_rle
                pos = _rgbe_rle_scanline!(view(buf, :, :, k), bytes, pos, width)
            else
                copyto!(buf, 4 * width * (k - 1) + 1, bytes, pos, 4 * width)
                pos += 4 * width
            end
        end
        @inbounds for sx in 1:width
            col = flip_x ? width - sx + 1 : sx
            for k in 1:rows
                sy = sy0 + k - 1
                row = flip_y ? height - sy + 1 : sy
                scale = _RGBE_SCALE[Int(buf[4, sx, k]) + 1]
                img[row, col, 1] = Float64(buf[1, sx, k]) * scale
                img[row, col, 2] = Float64(buf[2, sx, k]) * scale
                img[row, col, 3] = Float64(buf[3, sx, k]) * scale
            end
        end
    end
    return img
end

"""
    load_rgbe(path) -> Array{Float64,3}

Decode a Radiance RGBE/HDR image with `FORMAT=32-bit_rle_rgbe` into a linear
H×W×3 floating-point array. Supports both flat scanlines and the standard
per-channel RLE scanline encoding used by `.hdr` environment maps.

Pixels are converted as Greg Ward's reference `rgbe.c` (`rgbe2float`) does:
`mantissa * 2^(e - 136)`, i.e. `mantissa / 256 * 2^(e - 128)`, with `e = 0`
decoding to black. three.js `HDRLoader` (formerly `RGBELoader`,
HDRLoader.js:358) uses `mantissa / 255 * 2^(e - 128)` instead, so its values
are 256/255 (about 0.39 %) larger than these, and an `e = 0` pixel there is
`mantissa / 255 * 2^-128` rather than exactly 0. Multiply by `256 / 255` to
reproduce three.js values.
"""
load_rgbe(path::String) = _decode_rgbe(read(path))

"""Alias for [`load_rgbe`](@ref), matching common `.hdr` file naming."""
load_hdr(path::String) = load_rgbe(path)

"""Load a Radiance RGBE/HDR image into a linear [`Texture`]."""
RGBELoader(path::String; colorspace::Symbol=:linear, kwargs...) =
    Texture(load_rgbe(path); colorspace=colorspace, kwargs...)

# ========================== TGA (Truevision Targa) ==========================
# The TGA, PCD and DDS decoders report malformed and unsupported files with
# an ArgumentError.
@noinline _decoder_error(msg::AbstractString) = throw(ArgumentError(msg))

# three.js TGALoader (examples/jsm/loaders/TGALoader.js): colour-mapped,
# true-colour and greyscale images, raw or run-length encoded, 8/16/24/32-bit
# pixels and all four origins, decoded to RGBA8.

const _TGA_TYPES = (1, 2, 3, 9, 10, 11)

function _decode_tga(bytes::AbstractVector{UInt8})
    n = length(bytes)
    # TGALoader.js:446 (header is 18 bytes; three.js asks for 19)
    n >= 19 || _decoder_error("TGA file is truncated: not enough data to contain the header")
    id_length = Int(bytes[1])
    colormap_type = Int(bytes[2])
    image_type = Int(bytes[3])
    colormap_first = Int(bytes[4]) | (Int(bytes[5]) << 8)
    colormap_length = Int(bytes[6]) | (Int(bytes[7]) << 8)
    colormap_size = Int(bytes[8])
    width = Int(bytes[13]) | (Int(bytes[14]) << 8)
    height = Int(bytes[15]) | (Int(bytes[16]) << 8)
    pixel_size = Int(bytes[17])
    flags = Int(bytes[18])
    # tgaCheckHeader (TGALoader.js:41-100)
    image_type == 0 && _decoder_error("TGA file has no image data (image type 0)")
    image_type in _TGA_TYPES || _decoder_error("TGA image type $image_type is not supported")
    use_pal = image_type in (1, 9)
    use_rle = image_type >= 9
    use_grey = image_type in (3, 11)
    if use_pal
        (colormap_length <= 256 && colormap_size == 24 && colormap_type == 1) ||
            _decoder_error("TGA colour-mapped image needs a colour map of at most 256 24-bit entries")
        pixel_size == 8 || _decoder_error("TGA colour-mapped image must have 8-bit indices, got $pixel_size")
    else
        colormap_type == 0 || _decoder_error("TGA true-colour and greyscale images cannot have a colour map")
    end
    (width > 0 && height > 0) || _decoder_error("TGA image size $(width)x$(height) is invalid")
    pixel_size in (8, 16, 24, 32) || _decoder_error("TGA pixel size $pixel_size is not supported")
    use_grey && !(pixel_size in (8, 16)) &&
        _decoder_error("TGA greyscale images must have 8 or 16-bit pixels, got $pixel_size")
    # An 8-bit pixel is a palette index or a grey level; TGALoader.js reads it
    # through the colour map, which true-colour images do not have.
    !use_grey && !use_pal && pixel_size == 8 &&
        _decoder_error("TGA true-colour images must have 16, 24 or 32-bit pixels, got 8")
    offset = 18 + id_length
    offset <= n || _decoder_error("TGA file is truncated in its image ID")
    palette = UInt8[]
    if use_pal
        stop = offset + 3 * colormap_length
        stop <= n || _decoder_error("TGA colour map is truncated")
        palette = bytes[(offset + 1):stop]
        offset = stop
    end
    psize = pixel_size >> 3
    total = width * height * psize            # at most 65535^2 * 4 bytes
    pixels = if use_rle
        # A run-length packet of 1 + psize bytes or more expands to at most
        # 128 pixels, which bounds the image a file of this size can hold.
        width * height <= 128 * (n - offset) ||
            _decoder_error("TGA run-length data is truncated: $(width)x$(height) pixels need more than $(n - offset) bytes")
        _tga_unrle(bytes, offset, total, psize)
    elseif offset + total <= n
        @view bytes[(offset + 1):(offset + total)]
    else
        # Raw data that an exporter wrote short before a complete TGA 2.0
        # footer (the three.js manual's windmill_2 textures): tgaParse takes
        # the short subarray, footer included, and every missing byte reads
        # as 0. A file cut off in transit has no footer and stays an error. A
        # zero index is a palette colour, not three.js's black, so colour-
        # mapped images stay an error too. At least half of the declared data
        # must be present (the bound load_tiff puts on uncompressed data), so
        # a small file cannot claim a huge image.
        (!use_pal && _tga_has_footer(bytes) && total <= 2 * (n - offset)) ||
            _decoder_error("TGA pixel data is truncated")
        short = zeros(UInt8, total)
        copyto!(short, 1, bytes, offset + 1, n - offset)
        short
    end
    return _tga_rgba(pixels, width, height, pixel_size, use_grey, use_pal, palette, colormap_first,
                     (flags & 0x30) >> 4)
end

# The 26-byte TGA 2.0 footer: extension and developer offsets, then the
# signature "TRUEVISION-XFILE." and a NUL.
function _tga_has_footer(bytes::AbstractVector{UInt8})
    n = length(bytes)
    n >= 18 + 26 || return false
    signature = codeunits("TRUEVISION-XFILE.\0")
    return @views bytes[(n - 17):n] == signature
end

# TGALoader.js tgaParse: packets with the high bit set repeat one pixel
# (count = low 7 bits + 1), others copy that many pixels. A packet that would
# run past the image or the file is an error (three.js has no check).
function _tga_unrle(bytes::AbstractVector{UInt8}, offset::Int, total::Int, psize::Int)
    n = length(bytes)
    out = Vector{UInt8}(undef, total)
    shift = 0
    p = offset + 1
    @inbounds while shift < total
        p <= n || _decoder_error("TGA run-length data is truncated")
        c = Int(bytes[p]); p += 1
        count = (c & 0x7f) + 1
        shift + count * psize <= total || _decoder_error("TGA run-length packet runs past the image")
        if c & 0x80 != 0
            p + psize - 1 <= n || _decoder_error("TGA run-length data is truncated")
            for k in 0:(count - 1), b in 1:psize
                out[shift + k * psize + b] = bytes[p + b - 1]
            end
            p += psize
        else
            len = count * psize
            p + len - 1 <= n || _decoder_error("TGA run-length data is truncated")
            copyto!(out, shift + 1, bytes, p, len)
            p += len
        end
        shift += count * psize
    end
    return out
end

# getTgaRGBA (TGALoader.js:328-427): pixels in file order are placed by the
# origin bits (0 bottom-left, 1 bottom-right, 2 top-left, 3 top-right); row 1
# of the result is the top of the image. Values are the RGBA bytes / 255.
function _tga_rgba(pixels::AbstractVector{UInt8}, width::Int, height::Int, pixel_size::Int,
                   use_grey::Bool, use_pal::Bool, palette::Vector{UInt8},
                   colormap_first::Int, origin::Int)
    img = Array{Float64}(undef, height, width, 4)
    top = origin >= 2
    right = origin == 1 || origin == 3
    psize = pixel_size >> 3
    i = 0
    @inbounds for fy in 0:(height - 1), fx in 0:(width - 1)
        y = top ? fy + 1 : height - fy
        x = right ? width - fx : fx + 1
        q = i * psize + 1
        i += 1
        if use_grey
            g = pixels[q]
            r = gr = b = g
            a = pixel_size == 16 ? pixels[q + 1] : 0xff
        elseif use_pal
            index = Int(pixels[q])
            k = 3 * (index - colormap_first)
            0 <= k <= length(palette) - 3 ||
                _decoder_error("TGA colour index $index is outside the colour map")
            # tgaGetImageData8bits: palette entries are stored B, G, R.
            r, gr, b, a = palette[k + 3], palette[k + 2], palette[k + 1], 0xff
        elseif pixel_size == 16
            # tgaGetImageData16bits: A1R5G5B5 with 5-bit channels shifted to
            # the top of the byte, and alpha 0 when bit 15 is set.
            c = UInt16(pixels[q]) | (UInt16(pixels[q + 1]) << 8)
            r = UInt8((c & 0x7c00) >> 7)
            gr = UInt8((c & 0x03e0) >> 2)
            b = UInt8((c & 0x001f) << 3)
            a = (c & 0x8000) != 0 ? 0x00 : 0xff
        else
            b, gr, r = pixels[q], pixels[q + 1], pixels[q + 2]
            a = pixel_size == 32 ? pixels[q + 3] : 0xff
        end
        img[y, x, 1] = r / 255
        img[y, x, 2] = gr / 255
        img[y, x, 3] = b / 255
        img[y, x, 4] = a / 255
    end
    return img
end

"""
    load_tga(path) -> Array{Float64,3}

Decode a Truevision Targa (`.tga`) image into an H×W×4 RGBA array with values
in [0, 1] and row 1 at the top of the image, as three.js `TGALoader` does:
colour-mapped (24-bit palettes of up to 256 entries), true-colour (16, 24 and
32-bit) and greyscale (8-bit, or 16-bit grey + alpha) images, raw or
run-length encoded, in any of the four origins. Palette lookup uses the
first-entry index in the file header. 16-bit colour pixels follow
`TGALoader`: each 5-bit channel `c` becomes `8c / 255`, and the pixel is
transparent when its top bit is set. Uncompressed true-colour and greyscale
pixel data that its exporter wrote short, before a TGA 2.0 footer, is read as
three.js reads it (the footer bytes continue the data and missing bytes are
0) when at least half of it is present. Other malformed files, including
files cut off before their end, raise an error.
"""
load_tga(path::AbstractString) = _decode_tga(read(path))

"""
    TGALoader(path; kwargs...) -> Texture

Load a `.tga` file with `load_tga` into a [`Texture`](@ref); keywords
are passed to `Texture`. three.js `TGALoader` returns its texture with
`flipY = true`, which is Diff3D's row order, so UVs sample the same texels.
"""
TGALoader(path::AbstractString; kwargs...) = Texture(load_tga(path); kwargs...)

# ========================== PCD (Point Cloud Library) ==========================
# three.js PCDLoader (examples/jsm/loaders/PCDLoader.js): ascii, binary and
# binary_compressed (LZF) data with x/y/z, rgb, normal_x/y/z, intensity and
# label fields, returned as a point cloud.

# LZF decompression (PCDLoader.js decompressLZF, liblzf lzf_d.c): a control
# byte below 32 copies ctrl + 1 literal bytes; otherwise it is a back
# reference of (ctrl >> 5) + 2 bytes (7 extends the length by the next byte)
# at distance ((ctrl & 0x1f) << 8) + next byte + 1. The output must be exactly
# `out_len` bytes.
function _lzf_decompress(data::AbstractVector{UInt8}, out_len::Int)
    out = Vector{UInt8}(undef, out_len)
    n = length(data)
    ip = 1
    op = 0
    @inbounds while ip <= n
        ctrl = Int(data[ip]); ip += 1
        if ctrl < 32
            len = ctrl + 1
            op + len <= out_len || _decoder_error("PCD LZF data decompresses past its declared size")
            ip + len - 1 <= n || _decoder_error("PCD LZF literal run is truncated")
            copyto!(out, op + 1, data, ip, len)
            ip += len
            op += len
        else
            len = ctrl >> 5
            ip <= n || _decoder_error("PCD LZF back reference is truncated")
            if len == 7
                len += Int(data[ip]); ip += 1
                ip <= n || _decoder_error("PCD LZF back reference is truncated")
            end
            ref = op - ((ctrl & 0x1f) << 8) - Int(data[ip]) - 1
            ip += 1
            op + len + 2 <= out_len || _decoder_error("PCD LZF data decompresses past its declared size")
            ref >= 0 || _decoder_error("PCD LZF back reference points before the start of the data")
            # Overlapping copies repeat bytes, so copy one byte at a time.
            for k in 1:(len + 2)
                out[op + k] = out[ref + k]
            end
            op += len + 2
        end
    end
    op == out_len || _decoder_error("PCD LZF data decompresses to $op bytes, expected $out_len")
    return out
end

const _PCD_FIELD_NAMES = ("x", "y", "z", "rgb", "normal_x", "normal_y", "normal_z",
                          "intensity", "label")

# Value of one field element at 0-based byte `off` of `buf` (little-endian,
# PCDLoader.js _getDataView with littleEndian = true).
@inline function _pcd_value(buf::AbstractVector{UInt8}, off::Int, type::Char, size::Int)
    if type == 'F'
        return size == 8 ? reinterpret(Float64, _rd_le64(buf, off + 1) % UInt64) :
                           Float64(_rd_f32(buf, off + 1))
    end
    u = size == 1 ? UInt32(buf[off + 1]) : size == 2 ? UInt32(_rd_le16(buf, off + 1)) :
        UInt32(_rd_le32(buf, off + 1))
    type == 'U' && return Float64(u)
    return Float64(size == 1 ? reinterpret(Int8, u % UInt8) :
                   size == 2 ? reinterpret(Int16, u % UInt16) : reinterpret(Int32, u))
end

function _pcd_header(bytes::AbstractVector{UInt8})
    n = length(bytes)
    fields = String[]; sizes = Int[]; types = Char[]; counts = Int[]
    width = height = points = nothing
    data_kind = nothing
    pos = 1
    while pos <= n && data_kind === nothing
        stop = something(findnext(==(UInt8('\n')), bytes, pos), n + 1)
        line = strip(String(bytes[pos:(stop - 1)]))
        pos = stop + 1
        isvalid(line) || _decoder_error("PCD header line $(repr(line)) is not valid UTF-8 text")
        (isempty(line) || startswith(line, "#")) && continue
        parts = split(line)
        key = uppercase(parts[1])
        values = parts[2:end]
        function int(s, what)
            v = tryparse(Int, s)
            v === nothing && _decoder_error("PCD $what $(repr(s)) is not an integer")
            return v
        end
        if key == "FIELDS"
            fields = String.(values)
        elseif key == "SIZE"
            sizes = [int(s, "SIZE") for s in values]
        elseif key == "TYPE"
            all(s -> s in ("F", "I", "U"), values) ||
                _decoder_error("PCD TYPE entries must be F, I or U, got $(join(values, ' '))")
            types = [only(s) for s in values]
        elseif key == "COUNT"
            counts = [int(s, "COUNT") for s in values]
        elseif key in ("WIDTH", "HEIGHT", "POINTS")
            length(values) == 1 || _decoder_error("PCD $key line must hold one integer")
            v = int(values[1], key)
            key == "WIDTH" ? (width = v) : key == "HEIGHT" ? (height = v) : (points = v)
        elseif key == "DATA"
            length(values) == 1 || _decoder_error("PCD DATA line must name one data kind")
            data_kind = lowercase(values[1])
        end
    end
    data_kind === nothing && _decoder_error("PCD header has no DATA line")
    data_kind in ("ascii", "binary", "binary_compressed") ||
        _decoder_error("PCD DATA $(repr(data_kind)) is not supported; expected ascii, binary or binary_compressed")
    nf = length(fields)
    nf > 0 || _decoder_error("PCD header has no FIELDS")
    isempty(counts) && (counts = ones(Int, nf))
    (length(types) == nf && length(counts) == nf && (data_kind == "ascii" ? length(sizes) in (0, nf) :
                                                     length(sizes) == nf)) ||
        _decoder_error("PCD FIELDS, SIZE, TYPE and COUNT must have one entry per field")
    isempty(sizes) && (sizes = fill(4, nf))
    for k in 1:nf
        valid = types[k] == 'F' ? sizes[k] in (4, 8) : sizes[k] in (1, 2, 4)
        valid || _decoder_error("PCD field $(fields[k]) has unsupported TYPE $(types[k]) SIZE $(sizes[k])")
        # Every element takes at least a byte, so a larger COUNT cannot fit.
        1 <= counts[k] <= n || _decoder_error("PCD field $(fields[k]) COUNT $(counts[k]) must be positive and fit in the file")
    end
    if points === nothing
        (width === nothing || height === nothing) &&
            _decoder_error("PCD header needs POINTS or WIDTH and HEIGHT")
        points = try
            Base.checked_mul(width, height)
        catch err
            err isa OverflowError || rethrow()
            _decoder_error("PCD WIDTH * HEIGHT overflows")
        end
    end
    points >= 0 || _decoder_error("PCD POINTS must be non-negative")
    for f in ("x", "y", "z")
        f in fields || _decoder_error("PCD file has no $f field")
    end
    return (; fields, sizes, types, counts, points, data_kind, data_start=pos)
end

function _decode_pcd(bytes::AbstractVector{UInt8})
    h = _pcd_header(bytes)
    nf = length(h.fields)
    fidx = Dict{String,Int}()
    for (k, f) in enumerate(h.fields)
        f in _PCD_FIELD_NAMES && !haskey(fidx, f) && (fidx[f] = k)
    end
    ascii = h.data_kind == "ascii"
    # A packed rgb value is 4 bytes (B, G, R, unused), which binary data reads directly.
    !ascii && haskey(fidx, "rgb") && h.sizes[fidx["rgb"]] != 4 &&
        _decoder_error("PCD rgb field must have SIZE 4, got $(h.sizes[fidx["rgb"]])")
    # Token index (ascii) or byte offset (binary) of each field's first element.
    offsets = zeros(Int, nf)
    for k in 2:nf
        offsets[k] = offsets[k - 1] + (ascii ? 1 : h.sizes[k - 1]) * h.counts[k - 1]
    end
    row = offsets[end] + (ascii ? 1 : h.sizes[end]) * h.counts[end]
    if ascii
        rows = Vector{Vector{SubString{String}}}()
        for line in eachsplit(String(bytes[h.data_start:end]), '\n')
            tokens = split(line)
            isempty(tokens) && continue
            length(tokens) >= row ||
                _decoder_error("PCD ascii point $(length(rows) + 1) has $(length(tokens)) values, expected $row")
            push!(rows, tokens)
        end
        function ascii_value(i, k)
            s = rows[i][offsets[k] + 1]
            v = tryparse(Float64, s)
            v === nothing && _decoder_error("PCD ascii value $(repr(s)) is not a number")
            return v
        end
        function ascii_rgb(i, k)
            v = ascii_value(i, k)
            # PCDLoader.js:410-421: a float rgb holds the packed integer's bits.
            if h.types[k] == 'F'
                packed = Int64(reinterpret(Int32, Float32(v)))
            else
                (isinteger(v) && abs(v) <= 2.0^32) || _decoder_error("PCD ascii rgb value $v is not a packed integer")
                packed = Int64(v)
            end
            return ((packed >> 16) & 0xff, (packed >> 8) & 0xff, packed & 0xff)
        end
        return _pcd_collect(length(rows), fidx, ascii_value, ascii_rgb)
    end
    N = h.points
    avail = length(bytes) - h.data_start + 1
    data = if h.data_kind == "binary"
        N <= avail ÷ row ||
            _decoder_error("PCD binary data is truncated: $N points of $row bytes need more than the $avail bytes present")
        @view bytes[h.data_start:(h.data_start + N * row - 1)]
    else
        avail >= 8 || _decoder_error("PCD binary_compressed sizes are truncated")
        csize = _rd_le32(bytes, h.data_start)
        dsize = _rd_le32(bytes, h.data_start + 4)
        first = h.data_start + 8
        csize <= avail - 8 || _decoder_error("PCD binary_compressed data is truncated")
        (N <= dsize ÷ row && dsize == N * row) ||
            _decoder_error("PCD binary_compressed size $dsize does not match $N points of $row bytes")
        # An LZF back reference expands 3 input bytes to at most 264 output bytes.
        dsize <= 88 * csize ||
            _decoder_error("PCD binary_compressed size $dsize exceeds what $csize LZF bytes can hold")
        _lzf_decompress(@view(bytes[first:(first + csize - 1)]), dsize)
    end
    # binary: array of structures; binary_compressed: one array per field
    # (PCDLoader.js:459-462).
    soa = h.data_kind == "binary_compressed"
    at(i, k) = soa ? N * offsets[k] + h.sizes[k] * h.counts[k] * (i - 1) :
                     (i - 1) * row + offsets[k]
    binary_value(i, k) = _pcd_value(data, at(i, k), h.types[k], h.sizes[k])
    # PCDLoader.js:551-553: the packed bytes are B, G, R.
    binary_rgb(i, k) = (Int(data[at(i, k) + 3]), Int(data[at(i, k) + 2]), Int(data[at(i, k) + 1]))
    return _pcd_collect(N, fidx, binary_value, binary_rgb)
end

function _pcd_collect(N::Int, fidx::Dict{String,Int}, value::F, rgb_bytes::G) where {F,G}
    has(f) = haskey(fidx, f)
    has_normal = has("normal_x") && has("normal_y") && has("normal_z")
    positions = Vector{Float64}(undef, 3N)
    normals = has_normal ? Vector{Float64}(undef, 3N) : Float64[]
    colors = has("rgb") ? Vector{Float64}(undef, 3N) : Float64[]
    intensity = has("intensity") ? Vector{Float64}(undef, N) : Float64[]
    label = has("label") ? Vector{Int}(undef, N) : Int[]
    kx, ky, kz = fidx["x"], fidx["y"], fidx["z"]
    for i in 1:N
        positions[3i - 2] = value(i, kx)
        positions[3i - 1] = value(i, ky)
        positions[3i] = value(i, kz)
        if has_normal
            normals[3i - 2] = value(i, fidx["normal_x"])
            normals[3i - 1] = value(i, fidx["normal_y"])
            normals[3i] = value(i, fidx["normal_z"])
        end
        if has("rgb")
            # Color.setRGB(r, g, b, SRGBColorSpace) stores linear values.
            r, g, b = rgb_bytes(i, fidx["rgb"])
            colors[3i - 2] = _srgb_texel_to_linear(r / 255)
            colors[3i - 1] = _srgb_texel_to_linear(g / 255)
            colors[3i] = _srgb_texel_to_linear(b / 255)
        end
        has("intensity") && (intensity[i] = value(i, fidx["intensity"]))
        if has("label")
            v = value(i, fidx["label"])
            (isinteger(v) && abs(v) <= 2.0^32) || _decoder_error("PCD label $v is not an integer")
            label[i] = Int(v)
        end
    end
    return (; positions, normals, colors, intensity, label)
end

"""
    load_pcd(path) -> PointsObject

Load a Point Cloud Library `.pcd` file as three.js `PCDLoader` does: `ascii`,
`binary` and `binary_compressed` (LZF) data, little-endian. The `x`, `y`, `z`
fields give the positions; `normal_x/y/z` the normals; a packed `rgb` field
the geometry attribute `:color` (decoded from sRGB to linear, as
`Color.setRGB(r, g, b, SRGBColorSpace)` does); `intensity` and `label` the
attributes `:intensity` and `:label`. Other fields are skipped. The material is
`PointsMaterial(size=0.005)` as in `PCDLoader`; Diff3D point materials do not
draw vertex colours, so `:color` is kept as data.

Differences from `PCDLoader`: values keep full precision (three.js stores
32-bit floats); ascii rows may be separated by any whitespace and honour
`COUNT` when locating fields (three.js assumes one value per field); a file
without `x`, `y` and `z` fields, short rows, truncated data, LZF data that
does not decompress to the declared size and invalid `TYPE`/`SIZE` pairs
raise an error.
"""
function load_pcd(path::AbstractString)
    d = _decode_pcd(read(path))
    n = length(d.positions) ÷ 3
    geo = BufferGeometry(d.positions, d.normals, Float64[], Int[], n, 0)
    isempty(d.colors) || set_attribute!(geo, :color, d.colors, 3)
    isempty(d.intensity) || set_attribute!(geo, :intensity, d.intensity, 1)
    isempty(d.label) || set_attribute!(geo, :label, d.label, 1)
    return PointsObject(geo, PointsMaterial(size=0.005); name="")
end

# ========================== DDS (DirectDraw Surface) ==========================
# three.js DDSLoader (examples/jsm/loaders/DDSLoader.js) for its uncompressed
# layouts: 32-bit B8G8R8A8 and 24-bit B8G8R8. Block-compressed payloads
# (DXT1/3/5, ETC1, BC6H) are GPU formats three.js uploads without decoding;
# Diff3D samples textures on the CPU and rejects them.

const _DDS_MAGIC = 0x20534444                       # "DDS "

function _dds_fourcc_string(v::Int)
    chars = [Char(UInt8((v >> (8k)) & 0xff)) for k in 0:3]
    return all(c -> isprint(c), chars) ? repr(String(chars)) : "0x" * string(v; base=16, pad=8)
end

function _decode_dds(bytes::AbstractVector{UInt8})
    n = length(bytes)
    n >= 128 || _decoder_error("DDS file is truncated: the header needs 128 bytes, got $n")
    _rd_le32(bytes, 1) == _DDS_MAGIC || _decoder_error("not a DDS file (bad magic number)")
    header_size = _rd_le32(bytes, 5)
    header_size == 124 || _decoder_error("DDS header size $header_size is not 124")
    height = _rd_le32(bytes, 13)
    width = _rd_le32(bytes, 17)
    pf_flags = _rd_le32(bytes, 81)
    fourcc = _rd_le32(bytes, 85)
    bit_count = _rd_le32(bytes, 89)
    rmask, gmask, bmask, amask = (_rd_le32(bytes, 93), _rd_le32(bytes, 97),
                                  _rd_le32(bytes, 101), _rd_le32(bytes, 105))
    caps2 = _rd_le32(bytes, 113)
    if (pf_flags & 0x4) != 0 && fourcc != 0          # DDPF_FOURCC
        name = _dds_fourcc_string(fourcc)
        fourcc == 0x30315844 &&
            _decoder_error("DDS DX10 extended headers are not supported; only uncompressed B8G8R8A8 and B8G8R8 DDS images are supported")
        # DXT1, DXT3, DXT5, ETC1 (DDSLoader.js:166-169)
        fourcc in (0x31545844, 0x33545844, 0x35545844, 0x31435445) &&
            _decoder_error("DDS $name data is block-compressed; only uncompressed B8G8R8A8 and B8G8R8 DDS images are supported")
        _decoder_error("DDS FourCC $name is not supported; only uncompressed B8G8R8A8 and B8G8R8 DDS images are supported")
    end
    (caps2 & 0x200) == 0 || _decoder_error("DDS cube maps are not supported")
    (caps2 & 0x200000) == 0 || _decoder_error("DDS volume textures are not supported")
    # DDSLoader.js:246-262 tests the masks with `&`; the byte order it then
    # reads (B, G, R[, A]) holds only for these exact masks.
    channels = if bit_count == 32 && (rmask, gmask, bmask, amask) ==
                  (0x00ff0000, 0x0000ff00, 0x000000ff, 0xff000000)
        4
    elseif bit_count == 24 && (rmask, gmask, bmask) == (0x00ff0000, 0x0000ff00, 0x000000ff)
        3
    else
        _decoder_error("DDS pixel format ($bit_count-bit, masks R=0x$(string(rmask; base=16)) G=0x$(string(gmask; base=16)) B=0x$(string(bmask; base=16)) A=0x$(string(amask; base=16))) is not supported; only B8G8R8A8 and B8G8R8 are")
    end
    (width > 0 && height > 0) || _decoder_error("DDS image size $(width)x$(height) is invalid")
    offset = 128                                      # header_size + magic
    avail = n - offset
    (width <= avail ÷ channels && height <= avail ÷ (width * channels)) ||
        _decoder_error("DDS pixel data is truncated: $(width)x$(height)x$channels bytes do not fit in the file")
    img = Array{Float64}(undef, height, width, 4)
    @inbounds for y in 1:height, x in 1:width
        p = offset + ((y - 1) * width + (x - 1)) * channels
        img[y, x, 1] = bytes[p + 3] / 255
        img[y, x, 2] = bytes[p + 2] / 255
        img[y, x, 3] = bytes[p + 1] / 255
        img[y, x, 4] = channels == 4 ? bytes[p + 4] / 255 : 1.0
    end
    return img
end

"""
    load_dds(path) -> Array{Float64,3}

Decode the base level of an uncompressed DirectDraw Surface (`.dds`) image —
32-bit B8G8R8A8 or 24-bit B8G8R8, the uncompressed layouts three.js
`DDSLoader` reads — into an H×W×4 RGBA array with values in [0, 1], row 1
being the first row of the file (the top of the image). Mipmap levels after
the first are ignored. Block-compressed (DXT/BC/ETC1) data, other pixel
layouts, cube maps and volume textures raise an error: three.js hands
compressed blocks to the GPU, while Diff3D samples textures on the CPU.
"""
load_dds(path::AbstractString) = _decode_dds(read(path))

"""
    DDSLoader(path; kwargs...) -> Texture

Load an uncompressed `.dds` file (see `load_dds`) as a
[`Texture`](@ref); keywords are passed to `Texture`. three.js uploads DDS
data as a compressed texture without `flipY`, so UV `v = 0` samples the first
row of the file; the rows are reversed here so Diff3D samples the same texels.
"""
DDSLoader(path::AbstractString; kwargs...) =
    Texture(reverse(load_dds(path); dims=1); kwargs...)

# ========================== OpenEXR ==========================
# Supports scanline and tiled (level 0 of ONE_LEVEL/MIPMAP) images with
# NONE/RLE/ZIP/ZIPS/PIZ/PXR24/B44/B44A/DWAA/DWAB compression and
# HALF/FLOAT/UINT pixels, luminance-chroma images, multi-part scanline parts
# and deep scanline images, as three.js EXRLoader does. RIPMAP, multi-part
# tiled, deep tiled and random-order scanline files fail clearly.

const _EXR_MAGIC = 20000630                      # 0x01312f76

@inline _rd_le16(b, i) = UInt16(b[i]) | (UInt16(b[i + 1]) << 8)

@inline function _rd_i32(b, i)                   # signed little-endian int32
    v = _rd_le32(b, i)                            # Int in [0, 2^32)
    # Decimal literals stay Int (not UInt64), so the subtraction yields a
    # negative Int instead of underflowing modularly.
    return v >= 2147483648 ? v - 4294967296 : v
end

@inline _rd_f32(b, i) = reinterpret(Float32, UInt32(_rd_le32(b, i)))

# IEEE-754 binary16 (half) -> Float64.
@inline function _half_to_float(h::UInt16)
    s = (h >> 15) & 0x0001
    e = (h >> 10) & 0x001f
    m = h & 0x03ff
    if 0x0000 < e < 0x001f
        # Normal: (1 + m/2^10) * 2^(e-15) is exact in binary64, so build its
        # bits directly (exponent bias 1023 - 15 = 1008, mantissa 52 - 10 bits).
        return reinterpret(Float64, (UInt64(s) << 63) | (UInt64(e + 0x03f0) << 52) |
                                    (UInt64(m) << 42))
    elseif e == 0x0000
        val = Float64(m) * 0x1p-24                              # subnormal: m * 2^-24, exact
    else
        val = m == 0x0000 ? Inf : NaN
    end
    return s == 0x0001 ? -val : val
end

# Read a NUL-terminated string at 1-based `pos`; return (string, next_pos).
function _exr_str(bytes, pos::Int, stop::Int)
    s = pos
    while pos <= stop && bytes[pos] != 0x00
        pos += 1
    end
    pos <= stop || error("EXR string is not NUL-terminated")
    return String(@view bytes[s:(pos - 1)]), pos + 1
end

# Reverse the ZIP/ZIPS post-process (verified against OpenEXR ImfZip.cpp):
# predictor delta reconstruction, then deinterleave of the two halves.
function _exr_unpredict!(buf::Vector{UInt8})
    @inbounds for i in 2:length(buf)
        buf[i] = UInt8((Int(buf[i - 1]) + Int(buf[i]) - 128) & 0xff)
    end
    return buf
end

function _exr_deinterleave(src::Vector{UInt8})
    n = length(src)
    out = Vector{UInt8}(undef, n)
    half = (n + 1) >> 1
    t1 = 1; t2 = half + 1; s = 1
    @inbounds while s <= n
        out[s] = src[t1]; t1 += 1; s += 1
        s <= n || break
        out[s] = src[t2]; t2 += 1; s += 1
    end
    return out
end

# EXR RLE (PackBits-style) decode, verified against OpenEXR internal_rle.c:
# a non-negative control byte c repeats the next byte c+1 times; a negative
# control byte (c >= 0x80 as signed) copies -c literal bytes.
function _exr_rle_decompress(data::AbstractVector{UInt8}, outsize::Int)
    out = Vector{UInt8}(undef, outsize)
    di = 1; p = 1; n = length(data)
    while di <= outsize
        p <= n || error("EXR RLE stream is truncated")
        c = data[p]; p += 1
        if c >= 0x80                                  # signed-negative -> literal run
            count = 256 - Int(c)
            (p + count - 1 <= n) || error("EXR RLE literal run is truncated")
            (di + count - 1 <= outsize) || error("EXR RLE literal run overflows output")
            @inbounds for k in 0:(count - 1)
                out[di + k] = data[p + k]
            end
            di += count; p += count
        else                                          # non-negative -> repeated run
            count = Int(c) + 1
            p <= n || error("EXR RLE repeat run is truncated")
            b = data[p]; p += 1
            (di + count - 1 <= outsize) || error("EXR RLE repeat run overflows output")
            @inbounds for k in 0:(count - 1)
                out[di + k] = b
            end
            di += count
        end
    end
    return out
end

# PXR24 reconstruction, matching three.js EXRLoader `uncompressPXR`: the
# zlib-inflated data holds, per scanline and channel, MSB-first byte planes
# carrying left-neighbour deltas. HALF keeps 2 bytes; FLOAT keeps the top 3
# bytes of the 32-bit value (the dropped low byte is PXR24's lossy precision).
# UINT is unsupported (three.js does not handle it either).
function _exr_pxr24_decode(raw::Vector{UInt8}, nlines::Int, channels, width::Int)
    outsize = 0
    for (_, pt) in channels
        pt == 1 || pt == 2 || error("EXR PXR24 does not support UINT channels")
        outsize += nlines * width * (pt == 1 ? 2 : 4)
    end
    out = Vector{UInt8}(undef, outsize)
    oi = 1
    n = length(raw)
    cur = 1                                       # 1-based plane base cursor
    for _ in 1:nlines
        for (_, pt) in channels
            pixel = UInt32(0)
            if pt == 1                            # HALF: 2 planes -> u16
                p0 = cur; p1 = cur + width; cur = p1 + width
                (cur - 1 <= n) || error("EXR PXR24 HALF plane is truncated")
                for j in 0:(width - 1)
                    diff = (UInt32(raw[p0 + j]) << 8) | UInt32(raw[p1 + j])
                    pixel = (pixel + diff) & 0xffff
                    out[oi] = UInt8(pixel & 0xff)
                    out[oi + 1] = UInt8((pixel >> 8) & 0xff)
                    oi += 2
                end
            elseif pt == 2                        # FLOAT: 3 planes -> u32 (low byte 0)
                p0 = cur; p1 = cur + width; p2 = cur + 2width; cur = p2 + width
                (cur - 1 <= n) || error("EXR PXR24 FLOAT plane is truncated")
                for j in 0:(width - 1)
                    diff = (UInt32(raw[p0 + j]) << 24) | (UInt32(raw[p1 + j]) << 16) |
                           (UInt32(raw[p2 + j]) << 8)
                    pixel = pixel + diff           # UInt32 wraps mod 2^32
                    out[oi] = UInt8(pixel & 0xff)
                    out[oi + 1] = UInt8((pixel >> 8) & 0xff)
                    out[oi + 2] = UInt8((pixel >> 16) & 0xff)
                    out[oi + 3] = UInt8((pixel >> 24) & 0xff)
                    oi += 4
                end
            else
                error("EXR PXR24 does not support UINT channels")
            end
        end
    end
    return out
end

# B44/B44A 4x4-block HALF decompression, transcribed from three.js EXRLoader
# `uncompressB44`. HALF channels use 14-byte blocks (or 3-byte flat blocks for
# B44A); other pixel types are stored raw. A subsampled channel (`sampling`
# entry `(xs, ys)`, e.g. the 2x2 RY/BY chroma of luminance-chroma files) is
# coded at its reduced size and each decoded sample is replicated over its
# xs x ys footprint, as three.js does; subsampled non-HALF channels are
# skipped. pLinear HALF channels (stored as exp(x/8)) are mapped back through
# 8 log(x) with three.js's table. Returns the standard full-resolution
# scanline block layout.
function _exr_b44_decode(src::AbstractVector{UInt8}, nlines::Int, channels, plinear,
                         width::Int, isB44A::Bool; sampling=nothing)
    row_bytes = sum(width * _exr_chan_size(pt) for (_, pt) in channels)
    out = zeros(UInt8, nlines * row_bytes)
    n = length(src)
    so = 1                                        # 1-based read cursor
    cbyte = 0                                     # channel byte offset in a scanline
    block = Vector{UInt16}(undef, 16)
    s = Vector{UInt32}(undef, 16)
    for (ci, (_, pt)) in enumerate(channels)
        psize = _exr_chan_size(pt)
        xs, ys = sampling === nothing ? (1, 1) : sampling[ci]
        chan_w = cld(width, xs)
        chan_h = cld(nlines, ys)
        full = xs == 1 && ys == 1
        if pt != 1                                # non-HALF: raw scanlines
            for y in 0:(chan_h - 1)
                cnt = chan_w * psize
                (so + cnt - 1 <= n) || error("EXR B44 raw channel is truncated")
                if full
                    base = y * row_bytes + cbyte * width
                    @inbounds for k in 0:(cnt - 1)
                        out[base + k + 1] = src[so + k]
                    end
                end
                so += cnt
            end
            cbyte += psize
            continue
        end
        log_table = plinear[ci] == 0 ? nothing : _EXR_B44_LOG_TABLE
        nbx = cld(chan_w, 4); nby = cld(chan_h, 4)
        for by in 0:(nby - 1), bx in 0:(nbx - 1)
            if isB44A && (so + 2 <= n) && src[so + 2] >= 0x34   # 3-byte flat block
                t = (UInt16(src[so]) << 8) | UInt16(src[so + 1])
                h = (t & 0x8000) != 0 ? (t & 0x7fff) : ((~t) & 0xffff)
                fill!(block, h); so += 3
            else
                (so + 13 <= n) || error("EXR B44 block is truncated")
                # shift is 0..63; JS/OpenEXR apply a 32-bit shift (count mod 32),
                # so mask to 5 bits to match the parity reference on (corrupt) data.
                shamt = (src[so + 2] >> 2) & 31
                bias = UInt32(0x20) << shamt
                d(a, q) = (a + (UInt32(q) & 0x3f) * (UInt32(1) << shamt) - bias) & 0xffff
                b = so - 1                         # so src[b+1] == three.js src[srcOffset+0]
                s[1]  = (UInt32(src[b+1]) << 8) | UInt32(src[b+2])
                s[5]  = d(s[1],  (UInt32(src[b+3]) << 4) | (UInt32(src[b+4]) >> 4))
                s[9]  = d(s[5],  (UInt32(src[b+4]) << 2) | (UInt32(src[b+5]) >> 6))
                s[13] = d(s[9],  src[b+5])
                s[2]  = d(s[1],  UInt32(src[b+6]) >> 2)
                s[6]  = d(s[5],  (UInt32(src[b+6]) << 4) | (UInt32(src[b+7]) >> 4))
                s[10] = d(s[9],  (UInt32(src[b+7]) << 2) | (UInt32(src[b+8]) >> 6))
                s[14] = d(s[13], src[b+8])
                s[3]  = d(s[2],  UInt32(src[b+9]) >> 2)
                s[7]  = d(s[6],  (UInt32(src[b+9]) << 4) | (UInt32(src[b+10]) >> 4))
                s[11] = d(s[10], (UInt32(src[b+10]) << 2) | (UInt32(src[b+11]) >> 6))
                s[15] = d(s[14], src[b+11])
                s[4]  = d(s[3],  UInt32(src[b+12]) >> 2)
                s[8]  = d(s[7],  (UInt32(src[b+12]) << 4) | (UInt32(src[b+13]) >> 4))
                s[12] = d(s[11], (UInt32(src[b+13]) << 2) | (UInt32(src[b+14]) >> 6))
                s[16] = d(s[15], src[b+14])
                @inbounds for i in 1:16
                    ti = s[i] & 0xffff
                    block[i] = (ti & 0x8000) != 0 ? UInt16(ti & 0x7fff) : UInt16((~ti) & 0xffff)
                end
                so += 14
            end
            if log_table !== nothing
                @inbounds for i in 1:16
                    block[i] = log_table[Int(block[i]) + 1]
                end
            end
            @inbounds for py in 0:3
                cy = by * 4 + py
                cy >= chan_h && continue
                for px in 0:3
                    cx = bx * 4 + px
                    cx >= chan_w && continue
                    val = block[py * 4 + px + 1]
                    # The footprint is clipped to the block first, so a huge
                    # (corrupt) sampling factor costs nothing.
                    for fy in (cy * ys):min(cy * ys + ys - 1, nlines - 1)
                        for fx in (cx * xs):min(cx * xs + xs - 1, width - 1)
                            oi = fy * row_bytes + cbyte * width + fx * 2
                            out[oi + 1] = UInt8(val & 0xff)
                            out[oi + 2] = UInt8((val >> 8) & 0xff)
                        end
                    end
                end
            end
        end
        cbyte += 2
    end
    return out
end

# three.js DataUtils.toHalfFloat: round to Float32, then truncate the
# mantissa through its base/shift tables (src/extras/DataUtils.js).
const _THREE_HALF_BASE, _THREE_HALF_SHIFT = let
    base = zeros(UInt32, 512)
    shift = zeros(UInt32, 512)
    for i in 0:255
        e = i - 127
        if e < -27
            base[i + 1] = 0x0000; base[(i | 0x100) + 1] = 0x8000
            shift[i + 1] = 24; shift[(i | 0x100) + 1] = 24
        elseif e < -14
            base[i + 1] = 0x0400 >> (-e - 14)
            base[(i | 0x100) + 1] = (0x0400 >> (-e - 14)) | 0x8000
            shift[i + 1] = -e - 1; shift[(i | 0x100) + 1] = -e - 1
        elseif e <= 15
            base[i + 1] = (e + 15) << 10; base[(i | 0x100) + 1] = ((e + 15) << 10) | 0x8000
            shift[i + 1] = 13; shift[(i | 0x100) + 1] = 13
        elseif e < 128
            base[i + 1] = 0x7c00; base[(i | 0x100) + 1] = 0xfc00
            shift[i + 1] = 24; shift[(i | 0x100) + 1] = 24
        else
            base[i + 1] = 0x7c00; base[(i | 0x100) + 1] = 0xfc00
            shift[i + 1] = 13; shift[(i | 0x100) + 1] = 13
        end
    end
    base, shift
end

function _three_to_half(val::Float64)
    val = clamp(val, -65504.0, 65504.0)
    f = reinterpret(UInt32, Float32(val))
    e = Int((f >> 23) & 0x1ff)
    return UInt16(_THREE_HALF_BASE[e + 1] + ((f & 0x007fffff) >> _THREE_HALF_SHIFT[e + 1]))
end

# three.js `b44LogTable` (EXRLoader.js uncompressB44): the inverse of the
# pLinear exp(x/8) encoding, with infinities, NaNs, negatives and zero -> 0.
const _EXR_B44_LOG_TABLE = let
    t = zeros(UInt16, 65536)
    for i in 0:65535
        if (i & 0x7c00) == 0x7c00 || i > 0x8000
            t[i + 1] = 0x0000
        else
            f = _half_to_float(UInt16(i))
            t[i + 1] = f <= 0 ? 0x0000 : _three_to_half(8 * log(f))
        end
    end
    t
end

_exr_chan_size(pt::Int) = pt == 1 ? 2 : 4        # HALF=2; UINT/FLOAT=4

# ===== PIZ (wavelet + Huffman) decompression =====
# Faithful port of three.js EXRLoader uncompressPIZ and its huf*/wav2Decode
# helpers (the parity reference). The bit reader mirrors JS 32-bit semantics: the
# accumulator `c` is a UInt32 (so `<<8` discards consumed bytes), and every use
# of `c` is masked, so JS's signed `>>` and the unsigned shift agree. Verified
# against openexr-images TestImages/AllHalfValues.exr, whose 256x256 RGB pixels
# enumerate every 16-bit half value.
const _PIZ_USHORT_RANGE = 1 << 16
const _PIZ_BITMAP_SIZE = _PIZ_USHORT_RANGE >> 3
const _PIZ_HUF_ENCBITS = 16
const _PIZ_HUF_DECBITS = 14
const _PIZ_HUF_ENCSIZE = (1 << _PIZ_HUF_ENCBITS) + 1
const _PIZ_HUF_DECSIZE = 1 << _PIZ_HUF_DECBITS
const _PIZ_HUF_DECMASK = _PIZ_HUF_DECSIZE - 1
const _PIZ_NBITS = 16
const _PIZ_A_OFFSET = 1 << (_PIZ_NBITS - 1)
const _PIZ_MOD_MASK = (1 << _PIZ_NBITS) - 1
const _PIZ_SHORT_ZEROCODE_RUN = 59
const _PIZ_LONG_ZEROCODE_RUN = 63
const _PIZ_SHORTEST_LONG_RUN = 2 + _PIZ_LONG_ZEROCODE_RUN - _PIZ_SHORT_ZEROCODE_RUN

struct _PizHDec
    len::Int32
    lit::Int32
    first::Int32
end

mutable struct _PizBR{D<:AbstractVector{UInt8}}
    data::D
    off::Int            # 0-based next-read position (JS inOffset.value)
    c::UInt128          # bit accumulator; wide enough for >32-bit Huffman codes
    lc::Int
end
_PizBR(data::AbstractVector{UInt8}, off::Int, c::UInt32, lc::Int) =
    _PizBR(data, off, UInt128(c), lc)

mutable struct _ExrPizWorkspace
    outbuf::Vector{Int32}
    bitmap::Vector{UInt8}
    lut::Vector{UInt16}
    freq::Vector{Int}
    hdec::Vector{_PizHDec}
    long_codes::Vector{Int32}
    prefix_counts::Vector{Int32}
    out::Vector{UInt8}
end

_ExrPizWorkspace() =
    _ExrPizWorkspace(Int32[], UInt8[], UInt16[], Int[], _PizHDec[], Int32[],
                     Int32[], UInt8[])

@inline function _piz_workspace_buffer!(buffer::Vector{T}, n::Int, value) where {T}
    resize!(buffer, n)
    fill!(buffer, value)
    return buffer
end

@inline function _piz_getchar!(r::_PizBR)
    b = (r.off + 1) <= length(r.data) ? r.data[r.off + 1] : 0x00
    r.c = (r.c << 8) | UInt128(b)
    r.off += 1
    r.lc += 8
    return nothing
end

@inline function _piz_getbits!(r::_PizBR, nbits::Int)
    while r.lc < nbits
        _piz_getchar!(r)
    end
    r.lc -= nbits
    return Int((r.c >> r.lc) & ((UInt128(1) << nbits) - UInt128(1)))
end

@inline function _piz_ru16le(r::_PizBR)
    r.off + 2 <= length(r.data) || error("EXR PIZ block is truncated")
    v = Int(r.data[r.off + 1]) | (Int(r.data[r.off + 2]) << 8); r.off += 2; v
end
@inline function _piz_ru32le(r::_PizBR)
    r.off + 4 <= length(r.data) || error("EXR PIZ block is truncated")
    v = Int(r.data[r.off + 1]) | (Int(r.data[r.off + 2]) << 8) |
        (Int(r.data[r.off + 3]) << 16) | (Int(r.data[r.off + 4]) << 24)
    r.off += 4; v
end

@inline _piz_u16(v::Int) = v & 0xffff
@inline _piz_i16(v::Int) = (rr = v & 0xffff; rr > 0x7fff ? rr - 0x10000 : rr)

@inline function _piz_wdec14(l::Integer, h::Integer)
    ls = _piz_i16(Int(l)); hs = _piz_i16(Int(h))
    ai = ls + (hs & 1) + (hs >> 1)
    return (ai, ai - hs)
end

@inline function _piz_wdec16(l::Integer, h::Integer)
    m = _piz_u16(Int(l)); d = _piz_u16(Int(h))
    bb = (m - (d >> 1)) & _PIZ_MOD_MASK
    aa = (d + bb - _PIZ_A_OFFSET) & _PIZ_MOD_MASK
    return (aa, bb)
end

function _piz_reverse_lut!(bitmap::Vector{UInt8}, lut::Vector{UInt16})
    k = 0
    @inbounds for i in 0:(_PIZ_USHORT_RANGE - 1)
        if i == 0 || (bitmap[(i >> 3) + 1] & (UInt8(1) << (i & 7))) != 0x00
            lut[k + 1] = UInt16(i); k += 1
        end
    end
    n = k - 1
    @inbounds while k < _PIZ_USHORT_RANGE
        lut[k + 1] = 0x0000; k += 1
    end
    return n
end

function _piz_canonical!(hcode::Vector{Int})
    buf = zeros(Int, 59)
    @inbounds for i in 1:_PIZ_HUF_ENCSIZE
        buf[hcode[i] + 1] += 1
    end
    c = 0
    @inbounds for i in 58:-1:1
        nc = (c + buf[i + 1]) >> 1
        buf[i + 1] = c
        c = nc
    end
    @inbounds for i in 1:_PIZ_HUF_ENCSIZE
        l = hcode[i]
        if l > 0
            hcode[i] = l | (buf[l + 1] << 6)
            buf[l + 1] += 1
        end
    end
end

@inline _piz_huflength(c::Int) = c & 63
@inline _piz_hufcode(c::Int) = c >> 6

function _piz_unpack_enc_table!(r::_PizBR, im0::Int, iM::Int, hcode::Vector{Int})
    r.c = UInt128(0); r.lc = 0
    im = im0
    @inbounds while im <= iM
        l = _piz_getbits!(r, 6)
        hcode[im + 1] = l
        if l == _PIZ_LONG_ZEROCODE_RUN
            zerun = _piz_getbits!(r, 8) + _PIZ_SHORTEST_LONG_RUN
            (im + zerun > iM + 1) && error("EXR PIZ hufUnpackEncTable overrun")
            while zerun > 0
                hcode[im + 1] = 0; im += 1; zerun -= 1
            end
            im -= 1
        elseif l >= _PIZ_SHORT_ZEROCODE_RUN
            zerun = l - _PIZ_SHORT_ZEROCODE_RUN + 2
            (im + zerun > iM + 1) && error("EXR PIZ hufUnpackEncTable overrun")
            while zerun > 0
                hcode[im + 1] = 0; im += 1; zerun -= 1
            end
            im -= 1
        end
        im += 1
    end
    _piz_canonical!(hcode)
end

function _piz_build_dec_table!(hcode::Vector{Int}, im0::Int, iM::Int,
                               hdec::Vector{_PizHDec}, long_codes::Vector{T},
                               prefix_counts::Vector{U}) where {T<:Integer,U<:Integer}
    fill!(hdec, _PizHDec(0, 0, 0))
    fill!(prefix_counts, 0)
    im = im0
    @inbounds while im <= iM
        c = _piz_hufcode(hcode[im + 1])
        l = _piz_huflength(hcode[im + 1])
        (c >> l != 0) && error("EXR PIZ invalid table entry")
        if l > _PIZ_HUF_DECBITS
            idx = (c >> (l - _PIZ_HUF_DECBITS)) + 1
            pl = hdec[idx]
            pl.len != 0 && error("EXR PIZ invalid table entry")
            prefix_counts[idx] += 1
        elseif l != 0
            ploff = 0
            for _ in 1:(1 << (_PIZ_HUF_DECBITS - l))
                idx = (c << (_PIZ_HUF_DECBITS - l)) + ploff + 1
                pl = hdec[idx]
                (pl.len != 0 || prefix_counts[idx] != 0) && error("EXR PIZ invalid table entry")
                hdec[idx] = _PizHDec(l, im, 0)
                ploff += 1
            end
        end
        im += 1
    end

    total = 0
    @inbounds for idx in eachindex(prefix_counts)
        count = Int(prefix_counts[idx])
        if count > 0
            hdec[idx] = _PizHDec(0, count, total + 1)
            total += count
            prefix_counts[idx] = hdec[idx].first
        end
    end
    resize!(long_codes, total)

    im = im0
    @inbounds while im <= iM
        c = _piz_hufcode(hcode[im + 1])
        l = _piz_huflength(hcode[im + 1])
        if l > _PIZ_HUF_DECBITS
            idx = (c >> (l - _PIZ_HUF_DECBITS)) + 1
            pos = Int(prefix_counts[idx])
            long_codes[pos] = im
            prefix_counts[idx] = pos + 1
        end
        im += 1
    end
end

function _piz_getcode!(po::Integer, rlc::Integer, r::_PizBR, out::Vector{T},
                       ooff::Base.RefValue{Int}, oend::Int) where {T<:Integer}
    if po == rlc
        if r.lc < 8
            _piz_getchar!(r)
        end
        r.lc -= 8
        cs = Int((r.c >> r.lc) & 0xff)
        (ooff[] + cs > oend) && _piz_overrun()
        # Prior value (0-based ooff-1 -> Julia ooff). When nothing is written yet
        # (a run as the first symbol, only on malformed data) three.js reads
        # undefined -> 0; mirror that instead of indexing out[0].
        s = ooff[] >= 1 ? out[ooff[]] : zero(T)
        while cs > 0
            out[ooff[] + 1] = s; ooff[] += 1; cs -= 1
        end
    elseif ooff[] < oend
        out[ooff[] + 1] = po; ooff[] += 1
    else
        _piz_overrun()
    end
    return true
end

@noinline _piz_overrun() =
    error("EXR PIZ Huffman data decodes past the end of the block")

function _piz_hufdecode!(enc::Vector{Int}, dec::Vector{_PizHDec},
                         long_codes::Vector{T}, r::_PizBR, ni::Int,
                         rlc::Int, no::Int, out::Vector{U},
                         ooff::Base.RefValue{Int}) where {T<:Integer,U<:Integer}
    r.c = UInt128(0); r.lc = 0
    oend = no
    in_end = r.off + (ni + 7) ÷ 8
    while r.off < in_end
        _piz_getchar!(r)
        while r.lc >= _PIZ_HUF_DECBITS
            index = Int((r.c >> (r.lc - _PIZ_HUF_DECBITS)) & UInt128(_PIZ_HUF_DECMASK))
            pl = dec[index + 1]
            len = Int(pl.len)
            if len != 0
                r.lc -= len
                _piz_getcode!(pl.lit, rlc, r, out, ooff, oend)
            else
                lit = Int(pl.lit)
                lit == 0 && error("EXR PIZ hufDecode")
                first = Int(pl.first)
                matched = false
                for jj in 0:(lit - 1)
                    po = Int(long_codes[first + jj])
                    l = _piz_huflength(enc[po + 1])
                    while r.lc < l && r.off < in_end
                        _piz_getchar!(r)
                    end
                    if r.lc >= l
                        if _piz_hufcode(enc[po + 1]) == Int((r.c >> (r.lc - l)) & ((UInt128(1) << l) - UInt128(1)))
                            r.lc -= l
                            _piz_getcode!(po, rlc, r, out, ooff, oend)
                            matched = true
                            break
                        end
                    end
                end
                !matched && error("EXR PIZ hufDecode")
            end
        end
    end
    i = (8 - ni) & 7
    r.c >>= i; r.lc -= i
    while r.lc > 0
        idx = Int((r.c << (_PIZ_HUF_DECBITS - r.lc)) & UInt128(_PIZ_HUF_DECMASK))
        pl = dec[idx + 1]
        len = Int(pl.len)
        len != 0 || error("EXR PIZ hufDecode")
        r.lc -= len
        _piz_getcode!(pl.lit, rlc, r, out, ooff, oend)
    end
end

function _piz_wav2decode!(buffer::Vector{T}, j::Int, nx::Int, ox::Int, ny::Int,
                          oy::Int, mx::Int) where {T<:Integer}
    w14 = mx < (1 << 14)
    n = nx > ny ? ny : nx
    p = 1
    while p <= n; p <<= 1; end
    p >>= 1
    p2 = p
    p >>= 1
    @inbounds while p >= 1
        py = 0
        ey = py + oy * (ny - p2)
        oy1 = oy * p; oy2 = oy * p2; ox1 = ox * p; ox2 = ox * p2
        while py <= ey
            px = py
            ex = py + ox * (nx - p2)
            while px <= ex
                p01 = px + ox1; p10 = px + oy1; p11 = p10 + ox1
                if w14
                    a, b = _piz_wdec14(buffer[px + j + 1], buffer[p10 + j + 1]); i00 = a; i10 = b
                    a, b = _piz_wdec14(buffer[p01 + j + 1], buffer[p11 + j + 1]); i01 = a; i11 = b
                    a, b = _piz_wdec14(i00, i01); buffer[px + j + 1] = a; buffer[p01 + j + 1] = b
                    a, b = _piz_wdec14(i10, i11); buffer[p10 + j + 1] = a; buffer[p11 + j + 1] = b
                else
                    a, b = _piz_wdec16(buffer[px + j + 1], buffer[p10 + j + 1]); i00 = a; i10 = b
                    a, b = _piz_wdec16(buffer[p01 + j + 1], buffer[p11 + j + 1]); i01 = a; i11 = b
                    a, b = _piz_wdec16(i00, i01); buffer[px + j + 1] = a; buffer[p01 + j + 1] = b
                    a, b = _piz_wdec16(i10, i11); buffer[p10 + j + 1] = a; buffer[p11 + j + 1] = b
                end
                px += ox2
            end
            if (nx & p) != 0
                p10 = px + oy1
                a, b = w14 ? _piz_wdec14(buffer[px + j + 1], buffer[p10 + j + 1]) :
                             _piz_wdec16(buffer[px + j + 1], buffer[p10 + j + 1])
                buffer[p10 + j + 1] = b
                buffer[px + j + 1] = a
            end
            py += oy2
        end
        if (ny & p) != 0
            px = py
            ex = py + ox * (nx - p2)
            while px <= ex
                p01 = px + ox1
                a, b = w14 ? _piz_wdec14(buffer[px + j + 1], buffer[p01 + j + 1]) :
                             _piz_wdec16(buffer[px + j + 1], buffer[p01 + j + 1])
                buffer[p01 + j + 1] = b
                buffer[px + j + 1] = a
                px += ox2
            end
        end
        p2 = p
        p >>= 1
    end
end

function _exr_piz_decode(blockdata::AbstractVector{UInt8}, nlines::Int, channels,
                         width::Int, workspace::_ExrPizWorkspace)
    types = [pt == 1 ? 1 : 2 for (_, pt) in channels]   # int16 count per sample
    starts = Int[]; s = 0
    for t in types
        push!(starts, s); s += width * nlines * t
    end
    outend = s
    outbuf = _piz_workspace_buffer!(workspace.outbuf, outend, 0)

    r = _PizBR(blockdata, 0, UInt128(0), 0)
    minNZ = _piz_ru16le(r); maxNZ = _piz_ru16le(r)
    maxNZ >= _PIZ_BITMAP_SIZE && error("EXR PIZ bitmap size")
    bitmap = _piz_workspace_buffer!(workspace.bitmap, _PIZ_BITMAP_SIZE, 0x00)
    if minNZ <= maxNZ
        r.off + (maxNZ - minNZ + 1) <= length(r.data) || error("EXR PIZ block is truncated")
        for i in 0:(maxNZ - minNZ)
            bitmap[minNZ + i + 1] = r.data[r.off + 1]; r.off += 1
        end
    end
    lut = _piz_workspace_buffer!(workspace.lut, _PIZ_USHORT_RANGE, 0x0000)
    maxValue = _piz_reverse_lut!(bitmap, lut)
    nComp = _piz_ru32le(r)                  # Huffman payload length field
    # OpenEXR PizCompressor::uncompress rejects a length beyond the block.
    nComp <= length(r.data) - r.off ||
        error("EXR PIZ Huffman data length $nComp exceeds the block")
    initial = r.off
    im = _piz_ru32le(r); iM = _piz_ru32le(r); r.off += 4
    nBits = _piz_ru32le(r); r.off += 4
    (0 <= im < _PIZ_HUF_ENCSIZE && 0 <= iM < _PIZ_HUF_ENCSIZE) || error("EXR PIZ HUF_ENCSIZE")
    freq = _piz_workspace_buffer!(workspace.freq, _PIZ_HUF_ENCSIZE, 0)
    hdec = _piz_workspace_buffer!(workspace.hdec, _PIZ_HUF_DECSIZE, _PizHDec(0, 0, 0))
    long_codes = workspace.long_codes
    empty!(long_codes)
    prefix_counts = _piz_workspace_buffer!(workspace.prefix_counts, _PIZ_HUF_DECSIZE, 0)
    _piz_unpack_enc_table!(r, im, iM, freq)
    # The code table and the nBits of coded data must lie inside the
    # Huffman payload (three.js hufUncompress, OpenEXR hufUncompress).
    consumed = r.off - initial
    consumed <= nComp || error("EXR PIZ Huffman code table exceeds its data")
    nBits <= 8 * (nComp - consumed) ||
        error("EXR PIZ Huffman bit count $nBits exceeds its data")
    _piz_build_dec_table!(freq, im, iM, hdec, long_codes, prefix_counts)
    ooff = Ref(0)
    _piz_hufdecode!(freq, hdec, long_codes, r, nBits, iM, outend, outbuf, ooff)
    # OpenEXR hufDecode: the coded data must produce exactly the block's values.
    ooff[] == outend ||
        error("EXR PIZ Huffman data decoded to $(ooff[]) values, expected $outend")

    for (ci, t) in enumerate(types)
        for jj in 0:(t - 1)
            _piz_wav2decode!(outbuf, starts[ci] + jj, width, t, nlines, width * t, maxValue)
        end
    end
    @inbounds for idx in 1:outend
        outbuf[idx] = Int(lut[(outbuf[idx] & 0xffff) + 1])
    end

    out = _piz_workspace_buffer!(
        workspace.out,
        nlines * sum(width * _exr_chan_size(pt) for (_, pt) in channels),
        0x00,
    )
    ends = starts
    tmpoff = 0
    for _y in 0:(nlines - 1)
        for ci in 1:length(channels)
            t = types[ci]; nn = width * t
            @inbounds for k in 0:(nn - 1)
                v = outbuf[ends[ci] + k + 1] & 0xffff
                out[tmpoff + 2 * k + 1] = UInt8(v & 0xff)
                out[tmpoff + 2 * k + 2] = UInt8((v >> 8) & 0xff)
            end
            tmpoff += nn * 2
            ends[ci] += nn
        end
    end
    return out
end

_exr_piz_decode(blockdata::AbstractVector{UInt8}, nlines::Int, channels, width::Int) =
    _exr_piz_decode(blockdata, nlines, channels, width, _ExrPizWorkspace())

# ----- DWAA / DWAB (lossy DCT), as three.js EXRLoader `uncompressDWA` -----
# Zig-zag order of three.js `unZigZag`: coefficient i comes from entry
# _EXR_DWA_UNZIGZAG[i + 1] of the half-float block.
const _EXR_DWA_UNZIGZAG = (0, 1, 5, 6, 14, 15, 27, 28, 2, 4, 7, 13, 16, 26, 29, 42,
                           3, 8, 12, 17, 25, 30, 41, 43, 9, 11, 18, 24, 31, 40, 44, 53,
                           10, 19, 23, 32, 39, 45, 52, 54, 20, 22, 33, 38, 46, 51, 55, 60,
                           21, 34, 37, 47, 50, 56, 59, 61, 35, 36, 48, 49, 57, 58, 62, 63)
# three.js `dctInverse` constants 0.5·cos(k·3.14159/16) (its 3.14159, not π)
# and `logBase` = 2.7182818^2.2, as the exact binary64 values Node computes
# (checked bit for bit against Math.cos/Math.pow in Node 26).
const _EXR_DWA_DCT = reinterpret.(Float64, (0x3fd6a09f6256d727, 0x3fdf6297e15647e0,
    0x3fdd906c13587117, 0x3fda9b66bd75e467, 0x3fd1c73cabd9a6c3, 0x3fc87de681d355b6,
    0x3fb8f8c1c99e98dd))
const _EXR_DWA_LOG_BASE = reinterpret(Float64, 0x40220cce8aca729b)

# In-place 8x8 inverse DCT of three.js `dctInverse`: Float64 arithmetic with
# each result stored back to Float32 (its Float32Array), rows then columns.
function _exr_dwa_idct!(d::Vector{Float32})
    a, b, c, dd, e, f, g = _EXR_DWA_DCT
    @inbounds for pass in 1:2
        for k in 0:7
            base, step = pass == 1 ? (8k, 1) : (k, 8)
            x0 = Float64(d[base + 1]); x1 = Float64(d[base + step + 1])
            x2 = Float64(d[base + 2step + 1]); x3 = Float64(d[base + 3step + 1])
            x4 = Float64(d[base + 4step + 1]); x5 = Float64(d[base + 5step + 1])
            x6 = Float64(d[base + 6step + 1]); x7 = Float64(d[base + 7step + 1])
            alpha0 = c * x2; alpha1 = f * x2; alpha2 = c * x6; alpha3 = f * x6
            beta0 = b * x1 + dd * x3 + e * x5 + g * x7
            beta1 = dd * x1 - g * x3 - b * x5 - e * x7
            beta2 = e * x1 - b * x3 + g * x5 + dd * x7
            beta3 = g * x1 - e * x3 + dd * x5 - b * x7
            theta0 = a * (x0 + x4); theta3 = a * (x0 - x4)
            theta1 = alpha0 + alpha3; theta2 = alpha1 - alpha2
            gamma0 = theta0 + theta1; gamma1 = theta3 + theta2
            gamma2 = theta3 - theta2; gamma3 = theta0 - theta1
            d[base + 1] = Float32(gamma0 + beta0); d[base + step + 1] = Float32(gamma1 + beta1)
            d[base + 2step + 1] = Float32(gamma2 + beta2); d[base + 3step + 1] = Float32(gamma3 + beta3)
            d[base + 4step + 1] = Float32(gamma3 - beta3); d[base + 5step + 1] = Float32(gamma2 - beta2)
            d[base + 6step + 1] = Float32(gamma1 - beta1); d[base + 7step + 1] = Float32(gamma0 - beta0)
        end
    end
    return d
end

# three.js `toLinear` followed by `DataUtils.toHalfFloat` (`convertToHalf`).
@inline function _exr_dwa_to_half(x::Float32)
    v = Float64(x)
    lin = v <= 1 ? sign(v) * abs(v)^2.2 : sign(v) * _EXR_DWA_LOG_BASE^(abs(v) - 1.0)
    return _three_to_half(lin)
end

@inline _exr_dwa_i64(b::AbstractVector{UInt8}, i::Int) =     # 1-based, little-endian
    reinterpret(Int64, UInt64(_rd_le32(b, i)) | (UInt64(_rd_le32(b, i + 4)) << 32))

# Decode the AC coefficients of one DWA block, stored with OpenEXR's static
# Huffman code (the PIZ `hufUncompress`, as three.js reads them).
function _exr_dwa_huffman(blockbytes::AbstractVector{UInt8}, off::Int, ncomp::Int,
                          nraw::Int, ws::_ExrPizWorkspace)
    r = _PizBR(blockbytes, off, UInt128(0), 0)
    stop = off + ncomp
    ncomp >= 20 || error("EXR DWA AC Huffman data is truncated")
    im = _piz_ru32le(r); iM = _piz_ru32le(r); r.off += 4
    nBits = _piz_ru32le(r); r.off += 4
    (0 <= im < _PIZ_HUF_ENCSIZE && 0 <= iM < _PIZ_HUF_ENCSIZE) || error("EXR DWA AC Huffman HUF_ENCSIZE")
    freq = _piz_workspace_buffer!(ws.freq, _PIZ_HUF_ENCSIZE, 0)
    hdec = _piz_workspace_buffer!(ws.hdec, _PIZ_HUF_DECSIZE, _PizHDec(0, 0, 0))
    empty!(ws.long_codes)
    prefix_counts = _piz_workspace_buffer!(ws.prefix_counts, _PIZ_HUF_DECSIZE, 0)
    _piz_unpack_enc_table!(r, im, iM, freq)
    r.off <= stop || error("EXR DWA AC Huffman code table exceeds its data")
    nBits <= 8 * (stop - r.off) || error("EXR DWA AC Huffman bit count $nBits exceeds its data")
    _piz_build_dec_table!(freq, im, iM, hdec, ws.long_codes, prefix_counts)
    out = Vector{UInt16}(undef, nraw)
    ooff = Ref(0)
    _piz_hufdecode!(freq, hdec, ws.long_codes, r, nBits, iM, nraw, out, ooff)
    ooff[] == nraw || error("EXR DWA AC data decoded to $(ooff[]) values, expected $nraw")
    return out
end

# Store one decoded half value of channel `ci` at (x, y) of a DWA block.
@inline function _exr_dwa_put!(out::Vector{UInt8}, o::Int, size::Int, h::UInt16)
    @inbounds if size == 2
        out[o + 1] = UInt8(h & 0xff); out[o + 2] = UInt8(h >> 8)
    else
        bits = reinterpret(UInt32, Float32(_half_to_float(h)))
        for k in 0:3
            out[o + k + 1] = UInt8((bits >> (8k)) & 0xff)
        end
    end
end

# Decode the lossy channels `cis` (three channels: a CSC set; one: a single
# channel) of a DWA block: per 8x8 block and component a DC value and its
# run-length coded AC values (three.js `unRleAC`), un-zig-zag, inverse DCT,
# `csc709Inverse` for a set, then `toLinear` to half. Returns the next AC
# and DC positions; the DC values of component k follow those of k - 1.
function _exr_dwa_lossy!(out::Vector{UInt8}, cis::NTuple{M,Int}, ac::Vector{UInt16}, ac_pos::Int,
                         dc::Vector{UInt16}, dc_pos::Int, geom, chan_off::Vector{Int},
                         sizes::Vector{Int}) where {M}
    width, nlines, nbx, nby, row_bytes = geom
    dcts = ntuple(_ -> zeros(Float32, 64), M)
    zig = zeros(UInt16, 64)
    dc_next = ntuple(k -> dc_pos + (k - 1) * nbx * nby, M)
    nac = length(ac)
    @inbounds for by in 0:(nby - 1), bx in 0:(nbx - 1)
        for k in 1:M
            fill!(zig, 0x0000)
            zig[1] = dc[dc_next[k]]
            dc_next = Base.setindex(dc_next, dc_next[k] + 1, k)
            i = 1
            while i < 64
                ac_pos <= nac || error("EXR DWA AC data is truncated")
                v = ac[ac_pos]; ac_pos += 1
                if v == 0xff00
                    i = 64
                elseif v >> 8 == 0xff
                    i += Int(v & 0xff)
                else
                    zig[i + 1] = v; i += 1
                end
            end
            d = dcts[k]
            for j in 1:64
                d[j] = Float32(_half_to_float(zig[_EXR_DWA_UNZIGZAG[j] + 1]))
            end
            _exr_dwa_idct!(d)
        end
        if M == 3                                     # three.js csc709Inverse
            y, cb, cr = dcts[1], dcts[2], dcts[3]
            for j in 1:64
                yy = Float64(y[j]); b = Float64(cb[j]); r = Float64(cr[j])
                y[j] = Float32(yy + 1.5747 * r)
                cb[j] = Float32(yy - 0.1873 * b - 0.4682 * r)
                cr[j] = Float32(yy + 1.8556 * b)
            end
        end
        maxy = min(8, nlines - 8by) - 1; maxx = min(8, width - 8bx) - 1
        for k in 1:M
            ci = cis[k]; s = sizes[ci]; d = dcts[k]
            for yy in 0:maxy, xx in 0:maxx
                o = (8by + yy) * row_bytes + chan_off[ci] + (8bx + xx) * s
                _exr_dwa_put!(out, o, s, _exr_dwa_to_half(d[8yy + xx + 1]))
            end
        end
    end
    return ac_pos, dc_pos + M * nbx * nby
end

# One DWAA/DWAB block of `nlines` x `width` pixels, returned in the
# uncompressed per-line, per-channel layout. Follows three.js `uncompressDWA`
# (version >= 2 channel rules matched by name suffix and pixel type; a CSC
# set R/G/B decoded with `csc709Inverse`; other lossy channels one by one;
# RLE channels from the byte-planar RLE section; `toLinear` on every lossy
# value, whatever its pLinear flag). Where three.js mis-indexes valid files
# Diff3D follows the OpenEXR layout it means to read: AC and DC values run on
# across lossy decoders, a second RLE channel starts after the first, DEFLATE
# AC data is acCompressedSize bytes long, and FLOAT lossy channels widen the
# decoded half (three.js's "convert channels back to float" step).
function _exr_dwa_decode(blockbytes::AbstractVector{UInt8}, nlines::Int, width::Int,
                         channels, ws::_ExrPizWorkspace,
                         tables::Union{Nothing,_InflateTables})
    n = length(blockbytes)
    first0 = firstindex(blockbytes) - 1
    n >= 90 || error("EXR DWA block is truncated")
    hdr = ntuple(k -> _exr_dwa_i64(blockbytes, first0 + 8k - 7), 11)
    version, unk_raw, unk_comp, ac_comp, dc_comp, rle_comp, rle_unc, rle_raw,
        total_ac, total_dc, ac_compression = hdr
    version >= 2 || error("EXR DWA version $version is not supported; three.js EXRLoader reads version 2")
    all(>=(0), hdr) || error("EXR DWA block header has a negative size")
    (unk_raw == 0 && unk_comp == 0) ||
        error("EXR DWA data for channels without a compression rule is not supported (three.js EXRLoader rejects such channels)")
    # Channel rules.
    pos = 89                                          # 1-based within the block
    rule_size = Int(_rd_le16(blockbytes, first0 + pos)) - 2; pos += 2
    rules = Tuple{String,Int,Int,Int}[]               # name, csc index, type, compression
    while rule_size > 0
        stop = pos
        while stop <= n && blockbytes[first0 + stop] != 0x00
            stop += 1
        end
        stop + 2 <= n || error("EXR DWA channel rules are truncated")
        name = String(blockbytes[(first0 + pos):(first0 + stop - 1)])
        value = Int(blockbytes[first0 + stop + 1])
        push!(rules, (name, (value >> 4) - 1, Int(blockbytes[first0 + stop + 2]), (value >> 2) & 3))
        rule_size -= (stop - pos) + 3
        pos = stop + 3
    end
    nch = length(channels)
    comp = zeros(Int, nch)                            # 0 unknown, 1 lossy DCT, 2 RLE
    csc = [0, 0, 0]
    for (ci, (cname, pt)) in enumerate(channels)
        dot = findlast('.', cname)
        suffix = dot === nothing ? cname : cname[nextind(cname, dot):end]
        for (rname, idx, rtype, rcomp) in rules
            if suffix == rname && pt == rtype
                comp[ci] = rcomp
                0 <= idx <= 2 && (csc[idx + 1] = ci)
            end
        end
    end
    for (ci, (cname, pt)) in enumerate(channels)
        comp[ci] in (1, 2) ||
            error("EXR DWA channel '$cname' has no supported compression rule; three.js EXRLoader rejects it")
        comp[ci] == 1 && pt == 0 && error("EXR DWA lossy compression of UINT channel '$cname' is not supported")
    end
    use_csc = all(>(0), csc) && all(ci -> comp[ci] == 1, csc)
    nbx = cld(width, 8); nby = cld(nlines, 8)
    nlossy = count(==(1), comp)
    nblocks = nlossy * nbx * nby
    total_dc == nblocks || error("EXR DWA block holds $total_dc DC values, expected $nblocks")
    total_ac <= 63 * nblocks || error("EXR DWA block declares $total_ac AC values, more than $(63 * nblocks)")
    rle_need = sum((comp[ci] == 2 ? _exr_chan_size(channels[ci][2]) : 0) for ci in 1:nch) * width * nlines
    rle_raw == rle_need || error("EXR DWA block holds $rle_raw RLE bytes, expected $rle_need")
    # RLE packs at most 128 bytes per 2 and spends at most 1 byte per 127.
    rle_unc <= rle_raw + cld(rle_raw, 127) || error("EXR DWA RLE section size $rle_unc is out of range")
    pos - 1 + ac_comp + dc_comp + rle_comp <= n || error("EXR DWA block data is truncated")
    # AC, DC and RLE sections, in that order.
    ac = UInt16[]
    if ac_comp > 0
        if ac_compression == 0                       # STATIC_HUFFMAN
            ac = _exr_dwa_huffman(blockbytes, first0 + pos - 1, Int(ac_comp), Int(total_ac), ws)
        elseif ac_compression == 1                   # DEFLATE
            raw = _zlib_inflate(@view(blockbytes[(first0 + pos):(first0 + pos + ac_comp - 1)]),
                                _inflate_limit_for_exact(2 * Int(total_ac)), tables)
            length(raw) == 2 * total_ac || error("EXR DWA AC data inflated to $(length(raw)) bytes, expected $(2 * total_ac)")
            ac = [UInt16(raw[2k - 1]) | (UInt16(raw[2k]) << 8) for k in 1:total_ac]
        else
            error("EXR DWA AC compression $ac_compression is not supported")
        end
    end
    pos += ac_comp
    dc = UInt16[]
    if dc_comp > 0
        raw = _zlib_inflate(@view(blockbytes[(first0 + pos):(first0 + pos + dc_comp - 1)]),
                            _inflate_limit_for_exact(2 * nblocks), tables)
        length(raw) == 2 * nblocks || error("EXR DWA DC data inflated to $(length(raw)) bytes, expected $(2 * nblocks)")
        raw = _exr_deinterleave(_exr_unpredict!(raw))
        dc = [UInt16(raw[2k - 1]) | (UInt16(raw[2k]) << 8) for k in 1:nblocks]
    end
    length(dc) == nblocks || error("EXR DWA block has no DC data for its lossy channels")
    pos += dc_comp
    rle = UInt8[]
    if rle_raw > 0
        packed = _zlib_inflate(@view(blockbytes[(first0 + pos):(first0 + pos + rle_comp - 1)]),
                               _inflate_limit_for_exact(Int(rle_unc)), tables)
        length(packed) == rle_unc || error("EXR DWA RLE data inflated to $(length(packed)) bytes, expected $rle_unc")
        rle = _exr_rle_decompress(packed, Int(rle_raw))
    end

    sizes = [_exr_chan_size(pt) for (_, pt) in channels]
    chan_off = cumsum(vcat(0, sizes[1:(end - 1)])) .* width
    row_bytes = sum(sizes) * width
    out = zeros(UInt8, nlines * row_bytes)
    geom = (width, nlines, nbx, nby, row_bytes)
    ac_pos = 1; dc_pos = 1
    if use_csc
        ac_pos, dc_pos = _exr_dwa_lossy!(out, (csc[1], csc[2], csc[3]), ac, ac_pos, dc, dc_pos,
                                         geom, chan_off, sizes)
    end
    rle_base = 0
    for ci in 1:nch
        if comp[ci] == 1 && !(use_csc && ci in csc)
            ac_pos, dc_pos = _exr_dwa_lossy!(out, (ci,), ac, ac_pos, dc, dc_pos, geom, chan_off, sizes)
        elseif comp[ci] == 2
            s = sizes[ci]
            @inbounds for y in 0:(nlines - 1), x in 0:(width - 1)
                o = y * row_bytes + chan_off[ci] + x * s
                for byte in 0:(s - 1)
                    out[o + byte + 1] = rle[rle_base + byte * width * nlines + y * width + x + 1]
                end
            end
            rle_base += s * width * nlines
        end
    end
    return out
end

function _exr_pxr24_inflated_size(nlines::Int, width::Int, channels)
    bytes_per_pixel = 0
    for (_, pt) in channels
        plane_bytes = pt == 1 ? 2 : pt == 2 ? 3 :
            error("EXR PXR24 does not support UINT channels")
        bytes_per_pixel = _checked_add_int(
            bytes_per_pixel, plane_bytes, "EXR PXR24 block")
    end
    row_bytes = _checked_mul_int(
        width, bytes_per_pixel, "EXR PXR24 block")
    return _checked_mul_int(nlines, row_bytes, "EXR PXR24 block")
end

# Bytes of an uncompressed block with subsampled channels: a channel sampled
# every (xs, ys) pixels stores cld(width, xs) samples on every ys-th line of
# the block (the line and column counts the B44 path decodes).
function _exr_subsampled_raw_size(nlines::Int, width::Int, channels, sampling)
    total = 0
    for (ci, (_, pt)) in enumerate(channels)
        xs, ys = sampling[ci]
        samples = _checked_mul_int(cld(nlines, ys), cld(width, xs), "EXR block")
        total = _checked_add_int(total, _checked_mul_int(samples, _exr_chan_size(pt), "EXR block"),
                                 "EXR block")
    end
    return total
end

# Expand an uncompressed subsampled block (per line, the samples of each
# channel sampled on that line) to the full-resolution block layout,
# replicating each HALF sample over its xs x ys footprint and skipping
# subsampled non-HALF channels, as `_exr_b44_decode` does.
function _exr_expand_subsampled(src::AbstractVector{UInt8}, nlines::Int, width::Int,
                                channels, sampling, row_bytes::Int)
    out = zeros(UInt8, nlines * row_bytes)
    so = firstindex(src)
    for y in 0:(nlines - 1)
        cbyte = 0
        for (ci, (_, pt)) in enumerate(channels)
            psize = _exr_chan_size(pt)
            xs, ys = sampling[ci]
            if y % ys == 0
                cw = cld(width, xs)
                if xs == 1 && ys == 1
                    copyto!(out, y * row_bytes + cbyte * width + 1, src, so, cw * psize)
                elseif pt == 1
                    @inbounds for cx in 0:(cw - 1), fy in y:min(y + ys - 1, nlines - 1),
                                  fx in (cx * xs):min(cx * xs + xs - 1, width - 1)
                        o = fy * row_bytes + cbyte * width + fx * 2
                        out[o + 1] = src[so + 2cx]
                        out[o + 2] = src[so + 2cx + 1]
                    end
                end
                so += cw * psize
            end
            cbyte += psize
        end
    end
    return out
end

# Decompress one EXR block (scanline group or tile) of `nlines` x `width` pixels.
function _exr_decode_block(blockbytes::AbstractVector{UInt8}, nlines::Int, width::Int,
                          compression::Int, channels, plinear,
                          piz_workspace::Union{Nothing,_ExrPizWorkspace}=nothing,
                          inflate_tables::Union{Nothing,_InflateTables}=nothing;
                          sampling=nothing)
    bytes_per_pixel = 0
    for (_, pt) in channels
        bytes_per_pixel = _checked_add_int(
            bytes_per_pixel, _exr_chan_size(pt), "EXR block")
    end
    row_bytes = _checked_mul_int(width, bytes_per_pixel, "EXR block")
    uncompressed = _checked_mul_int(nlines, row_bytes, "EXR block")
    dsize = length(blockbytes)
    # With subsampled channels OpenEXR's uncompressed size counts only the
    # stored samples, so a block of exactly that size is raw (OpenEXR writes
    # the trailing 2-line block of its own comp_b44.exr test image this way;
    # three.js EXRLoader compares with the full-resolution size and B44-decodes
    # those bytes, which misreads them).
    if sampling !== nothing &&
       dsize == _exr_subsampled_raw_size(nlines, width, channels, sampling)
        return _exr_expand_subsampled(blockbytes, nlines, width, channels, sampling, row_bytes)
    end
    # A block is stored uncompressed (per OpenEXR) whenever its compressed size
    # would be >= the uncompressed size — common for small/incompressible data
    # and trailing partial blocks. This must be checked BEFORE the codec
    # branches, for every compression mode, or a raw block reaches a codec.
    raw = if compression == 0 || dsize >= uncompressed
        blockbytes
    elseif compression == 4                               # PIZ
        workspace = piz_workspace === nothing ? _ExrPizWorkspace() : piz_workspace
        _exr_piz_decode(blockbytes, nlines, channels, width, workspace)
    elseif compression == 6 || compression == 7          # B44 / B44A
        _exr_b44_decode(blockbytes, nlines, channels, plinear, width, compression == 7;
                        sampling)
    elseif compression == 8 || compression == 9          # DWAA / DWAB
        workspace = piz_workspace === nothing ? _ExrPizWorkspace() : piz_workspace
        _exr_dwa_decode(blockbytes, nlines, width, channels, workspace, inflate_tables)
    elseif compression == 1                               # RLE
        _exr_deinterleave(_exr_unpredict!(_exr_rle_decompress(blockbytes, uncompressed)))
    elseif compression == 5                               # PXR24
        dsize >= 2 || error("EXR PXR24 block is truncated (too short for a zlib stream)")
        expected = _exr_pxr24_inflated_size(
            nlines, width, channels)
        inflated = _zlib_inflate(
            blockbytes, _inflate_limit_for_exact(expected), inflate_tables)
        length(inflated) == expected ||
            error("EXR PXR24 block inflated to $(length(inflated)) bytes, expected $expected")
        _exr_pxr24_decode(inflated, nlines, channels, width)
    else                                                  # ZIP / ZIPS
        dsize >= 2 || error("EXR ZIP block is truncated (too short for a zlib stream)")
        inflated = _zlib_inflate(
            blockbytes, _inflate_limit_for_exact(uncompressed), inflate_tables)
        length(inflated) == uncompressed ||
            error("EXR ZIP block inflated to $(length(inflated)) bytes, expected $uncompressed")
        _exr_deinterleave(_exr_unpredict!(inflated))
    end
    length(raw) >= uncompressed ||
        error("EXR block decoded to $(length(raw)) bytes, expected at least $uncompressed")
    return raw
end

# Output layout of the decoded channels, chosen as three.js EXRLoader
# `setupDecoder` does: Y+RY+BY is luminance-chroma (converted to RGB after
# decoding), else R+G+B, else Y alone (replicated into R, G and B).
@inline function _exr_output_planes(mode::Symbol, cname::String)
    if mode === :rgb
        return cname == "R" ? (1, 1) : cname == "G" ? (2, 2) : cname == "B" ? (3, 3) : (1, 0)
    elseif mode === :y
        return cname == "Y" ? (1, 3) : (1, 0)
    else                                         # :yc
        return cname == "Y" ? (1, 1) : cname == "RY" ? (2, 2) : cname == "BY" ? (3, 3) : (1, 0)
    end
end

# Place a decoded block's pixels into the output image at (startX, startY).
# `raw` is laid out per line, then per channel, then `cols` samples; it holds
# at least `lines` full lines (checked by `_exr_decode_block`). Each channel
# is written column by column to follow the column-major image.
function _exr_place_block!(img::Array{Float64,3}, raw::AbstractVector{UInt8},
                           startX::Int, startY::Int, cols::Int, lines::Int,
                           channels, mode::Symbol)
    line_bytes = 0
    for (_, pt) in channels
        line_bytes += cols * _exr_chan_size(pt)
    end
    checkbounds(raw, 1:(lines * line_bytes))
    checkbounds(img, (startY + 1):(startY + lines), (startX + 1):(startX + cols), 1:3)
    channel_offset = 0
    for (cname, pt) in channels
        csz = _exr_chan_size(pt)
        t1, t2 = _exr_output_planes(mode, cname)
        if t1 <= t2
            @inbounds for x in 1:cols, ln in 0:(lines - 1)
                base = 1 + ln * line_bytes + channel_offset + (x - 1) * csz
                v = pt == 1 ? Float64(_half_to_float(_rd_le16(raw, base))) :
                    pt == 2 ? Float64(_rd_f32(raw, base)) :
                              Float64(_rd_le32(raw, base))      # UINT
                for t in t1:t2
                    img[startY + ln + 1, startX + x, t] = v
                end
            end
        end
        channel_offset += cols * csz
    end
    return img
end

# Luminance-chroma to RGB (three.js EXRLoader, FloatType output): with Y, RY
# and BY held as Float32, R = (1 + RY) Y, B = (1 + BY) Y and
# G = (Y - 0.2126 R - 0.0722 B) / 0.7152, each clamped below at 0 and stored
# as Float32.
function _exr_yc_to_rgb!(img::Array{Float64,3})
    @inbounds for j in axes(img, 2), i in axes(img, 1)
        Y = Float64(Float32(img[i, j, 1]))
        RY = Float64(Float32(img[i, j, 2]))
        BY = Float64(Float32(img[i, j, 3]))
        R = (1 + RY) * Y
        B = (1 + BY) * Y
        G = (Y - R * 0.2126 - B * 0.0722) / 0.7152
        img[i, j, 1] = Float64(Float32(max(0, R)))
        img[i, j, 2] = Float64(Float32(max(0, G)))
        img[i, j, 3] = Float64(Float32(max(0, B)))
    end
    return img
end

# Parsed header of one EXR part.
mutable struct _ExrHeader
    channels::Vector{Tuple{String,Int}}          # (name, pixelType) in stored order
    plinear::Vector{Int}                         # per-channel pLinear flag (B44)
    sampling::Vector{Tuple{Int,Int}}             # per-channel (xSampling, ySampling)
    compression::Int
    xmin::Int
    ymin::Int
    xmax::Int
    ymax::Int
    have_dw::Bool
    lineorder::Int
    tile_x::Int
    tile_y::Int
    tile_mode::Int
    part_type::String                            # "" when the attribute is absent
    chunk_count::Int                             # -1 when the attribute is absent
end

_ExrHeader() = _ExrHeader(Tuple{String,Int}[], Int[], Tuple{Int,Int}[], -1, 0, 0, 0, 0,
                          false, 0, 0, 0, 0, "", -1)

# Read one header (attributes up to the empty name that ends it) at `pos`;
# returns `(header, position after its terminating NUL)`.
function _exr_read_header(bytes::Vector{UInt8}, pos::Int, n::Int)
    h = _ExrHeader()
    while true
        pos <= n || error("EXR header is truncated")
        bytes[pos] == 0x00 && return h, pos + 1     # empty name -> end of header
        name, pos = _exr_str(bytes, pos, n)
        _atype, pos = _exr_str(bytes, pos, n)
        pos + 3 <= n || error("EXR header attribute size field is truncated")
        asize = _rd_i32(bytes, pos); pos += 4
        asize >= 0 || error("EXR attribute '$name' has negative size")
        vstart = pos; vstop = pos + asize - 1
        vstop <= n || error("EXR attribute '$name' exceeds the file length")
        if name == "channels"
            cp = vstart
            while cp <= vstop && bytes[cp] != 0x00
                cname, cp = _exr_str(bytes, cp, vstop)
                cp + 15 <= vstop || error("EXR channel '$cname' descriptor is truncated")
                ptype = _rd_i32(bytes, cp); cp += 4
                pl = Int(bytes[cp]); cp += 4       # pLinear (1) + reserved (3)
                xs = _rd_i32(bytes, cp); cp += 4
                ys = _rd_i32(bytes, cp); cp += 4
                (xs >= 1 && ys >= 1) ||
                    error("EXR channel '$cname' has invalid sampling $(xs)x$(ys)")
                ptype in (0, 1, 2) || error("EXR channel '$cname' has unknown pixel type $ptype")
                push!(h.channels, (cname, ptype))
                push!(h.plinear, pl)
                push!(h.sampling, (xs, ys))
            end
        elseif name == "compression"
            asize >= 1 || error("EXR compression attribute is too short")
            h.compression = Int(bytes[vstart])
        elseif name == "dataWindow"
            asize >= 16 || error("EXR dataWindow attribute is too short")
            h.xmin = _rd_i32(bytes, vstart);     h.ymin = _rd_i32(bytes, vstart + 4)
            h.xmax = _rd_i32(bytes, vstart + 8); h.ymax = _rd_i32(bytes, vstart + 12)
            h.have_dw = true
        elseif name == "lineOrder"
            asize >= 1 || error("EXR lineOrder attribute is too short")
            h.lineorder = Int(bytes[vstart])
        elseif name == "tiles"
            asize >= 9 || error("EXR tiles attribute is too short")
            h.tile_x = _rd_le32(bytes, vstart)
            h.tile_y = _rd_le32(bytes, vstart + 4)
            h.tile_mode = Int(bytes[vstart + 8]) & 0xf      # levelMode
        elseif name == "type"
            h.part_type = String(bytes[vstart:vstop])
        elseif name == "chunkCount"
            asize >= 4 || error("EXR chunkCount attribute is too short")
            h.chunk_count = _rd_i32(bytes, vstart)
            h.chunk_count >= 0 || error("EXR chunkCount $(h.chunk_count) is negative")
        end
        pos = vstop + 1
    end
end

const _EXR_COMPRESSION_NAMES = ("NONE", "RLE", "ZIPS", "ZIP", "PIZ", "PXR24", "B44", "B44A",
                                "DWAA", "DWAB")

# Unpack one deep-data section (sample count table or sample data) of
# `expected` bytes. OpenEXR stores a section raw when compression would not
# shrink it, so a section exactly `expected` bytes long is raw (three.js
# EXRLoader `decompressDeepData` always decompresses, and fails on such
# files); any other length is decompressed, as three.js does.
function _exr_deep_unpack(data::AbstractVector{UInt8}, compression::Int, expected::Int,
                          tables::_InflateTables)
    length(data) == expected && return data
    compression == 0 &&
        error("EXR deep data section of $(length(data)) bytes does not hold its $expected bytes")
    if compression == 1
        # An RLE pair (count, byte) expands to at most 128 bytes.
        expected <= 64 * length(data) ||
            error("EXR deep RLE section of $(length(data)) bytes cannot hold $expected bytes")
        return _exr_deinterleave(_exr_unpredict!(_exr_rle_decompress(data, expected)))
    end
    length(data) >= 2 || error("EXR deep ZIPS section is truncated (too short for a zlib stream)")
    inflated = _zlib_inflate(data, _inflate_limit_for_exact(expected), tables)
    length(inflated) == expected ||
        error("EXR deep ZIPS section inflated to $(length(inflated)) bytes, expected $expected")
    return _exr_deinterleave(_exr_unpredict!(inflated))
end

@inline function _exr_deep_value(data::AbstractVector{UInt8}, base::Int, pt::Int)
    pt == 1 && return Float64(_half_to_float(_rd_le16(data, base)))
    pt == 2 && return Float64(_rd_f32(data, base))
    return Float64(_rd_le32(data, base))                     # UINT
end

# Deep scanline data (one line per chunk for NONE/RLE/ZIPS), flattened as
# three.js EXRLoader `parseDeepScanline` does: samples are composited front
# to back, each output channel accumulating `value * (1 - alpha so far)` in
# Float32 and the alpha in Float64, stopping once the alpha reaches 1.
# Pixels without samples keep the fill value of `img`.
function _exr_decode_deep!(img::Array{Float64,3}, bytes::Vector{UInt8}, h::_ExrHeader,
                           table_pos::Int, multi::Bool, part::Int, mode::Symbol)
    n = length(bytes)
    width = h.xmax - h.xmin + 1
    height = h.ymax - h.ymin + 1
    h.chunk_count == height ||
        error("EXR deep scanline chunkCount $(h.chunk_count) does not match the $height-line data window")
    channels = h.channels
    nch = length(channels)
    bps = [pt == 1 ? 2 : 4 for (_, pt) in channels]
    bytes_per_sample = sum(bps)
    alpha = findfirst(c -> c[1] == "A", channels)
    planes = [_exr_output_planes(mode, c[1]) for c in channels]
    composited = zeros(Float32, 3)
    channel_offsets = zeros(Int, nch)
    counts = Vector{Int}(undef, width)
    seen = falses(height)
    tables = _InflateTables()
    sct_bytes = _checked_mul_int(width, 4, "EXR deep sample count table")
    for k in 0:(height - 1)
        off = Int(_rd_le64(bytes, table_pos + 8k))
        header_bytes = multi ? 32 : 28
        (0 <= off && off <= n - header_bytes) ||
            error("EXR deep scanline chunk offset is out of range")
        bp = off + 1
        if multi
            _rd_i32(bytes, bp) == part ||
                error("EXR deep chunk belongs to part $(_rd_i32(bytes, bp)), not part $part")
            bp += 4
        end
        y = _rd_i32(bytes, bp); bp += 4
        sct_size = Int(_rd_le64(bytes, bp))
        data_size = Int(_rd_le64(bytes, bp + 8))
        unpacked = Int(_rd_le64(bytes, bp + 16))
        bp += 24
        (h.ymin <= y <= h.ymax) || error("EXR deep scanline chunk has out-of-range y=$y")
        line = y - h.ymin
        !seen[line + 1] || error("EXR deep scanline y=$y appears more than once")
        seen[line + 1] = true
        (0 <= sct_size <= n - bp + 1 && 0 <= data_size <= n - bp + 1 - sct_size &&
         unpacked >= 0) || error("EXR deep scanline y=$y data is truncated")
        sct_size == 0 && continue                # no sample table: nothing stored
        sct = _exr_deep_unpack(@view(bytes[bp:(bp + sct_size - 1)]), h.compression,
                               sct_bytes, tables)
        previous = 0
        for x in 1:width
            c = _rd_le32(sct, 4x - 3)
            c >= previous ||
                error("EXR deep scanline y=$y sample counts are not cumulative")
            counts[x] = c
            previous = c
        end
        total = counts[width]
        total == 0 && continue
        expected = _checked_mul_int(total, bytes_per_sample, "EXR deep scanline")
        unpacked == expected ||
            error("EXR deep scanline y=$y declares $unpacked unpacked bytes for $total samples ($expected bytes)")
        data = _exr_deep_unpack(@view(bytes[(bp + sct_size):(bp + sct_size + data_size - 1)]),
                                h.compression, expected, tables)
        pos = 0
        for c in 1:nch
            channel_offsets[c] = pos
            pos += total * bps[c]
        end
        @inbounds for x in 1:width
            first_sample = x == 1 ? 0 : counts[x - 1]
            nsamples = counts[x] - first_sample
            nsamples == 0 && continue
            fill!(composited, 0.0f0)
            acc_alpha = 0.0
            for s in 0:(nsamples - 1)
                sample = first_sample + s
                factor = 1 - acc_alpha
                factor <= 0 && break
                sample_alpha = alpha === nothing ? 1.0 :
                    _exr_deep_value(data, channel_offsets[alpha] + sample * bps[alpha] + 1,
                                    channels[alpha][2])
                for c in 1:nch
                    t1, t2 = planes[c]
                    t1 <= t2 || continue
                    value = _exr_deep_value(data, channel_offsets[c] + sample * bps[c] + 1,
                                            channels[c][2])
                    composited[t1] = Float32(Float64(composited[t1]) + value * factor)
                end
                acc_alpha += sample_alpha * factor
            end
            for c in 1:nch
                t1, t2 = planes[c]
                for t in t1:t2
                    img[line + 1, x, t] = Float64(composited[t1])
                end
            end
        end
    end
    return img
end

function _decode_exr(bytes::Vector{UInt8}; part::Integer=0)
    length(bytes) >= 8 || error("EXR file is truncated")
    _rd_le32(bytes, 1) == _EXR_MAGIC || error("not an OpenEXR file (bad magic number)")
    version = _rd_le32(bytes, 5)
    (version & 0xff) == 2 || error("unsupported EXR version $(version & 0xff); only version 2 is supported")
    tiled_flag = (version & 0x200) != 0
    deep_flag = (version & 0x800) != 0
    multi = (version & 0x1000) != 0

    n = length(bytes)
    pos = 9
    headers = _ExrHeader[]
    if multi
        while true
            pos <= n || error("EXR multi-part header list is truncated")
            if bytes[pos] == 0x00                  # empty header ends the list
                pos += 1
                break
            end
            h, pos = _exr_read_header(bytes, pos, n)
            push!(headers, h)
        end
        isempty(headers) && error("EXR multi-part file has no part headers")
    else
        h, pos = _exr_read_header(bytes, pos, n)
        push!(headers, h)
    end
    0 <= part < length(headers) || throw(ArgumentError(
        "EXR part $part does not exist; the file has $(length(headers)) part(s) numbered from 0"))
    part = Int(part)
    h = headers[part + 1]
    table_pos = pos
    if multi || deep_flag
        # Multi-part and deep files list each part's chunk offsets in part
        # order; three.js reads the counts from the chunkCount attributes.
        for (i, hp) in enumerate(headers)
            hp.chunk_count >= 0 ||
                error("EXR part $(i - 1) has no chunkCount attribute (required in multi-part and deep files)")
            i == part + 1 && (table_pos = pos)
            pos = _checked_add_int(pos, _checked_mul_int(hp.chunk_count, 8, "EXR offset table"),
                                   "EXR offset table")
            pos - 1 <= n || error("EXR chunk offset table is truncated")
        end
    end
    kind = h.part_type
    kind in ("", "scanlineimage", "tiledimage", "deepscanline", "deeptile") ||
        error("EXR part type '$kind' is not supported")
    deep = kind == "" ? deep_flag : startswith(kind, "deep")
    tiled = kind == "" ? (tiled_flag && !multi) : endswith(kind, "tile") || kind == "tiledimage"
    multi && tiled && !deep &&
        error("EXR multi-part tiled parts are not supported; three.js EXRLoader reads multi-part scanline parts")
    deep && tiled &&
        error("EXR deep tiled images are not supported; three.js EXRLoader reads deep scanline images")

    h.have_dw || error("EXR dataWindow attribute is required")
    compression = h.compression
    compression >= 0 || error("EXR compression attribute is required")
    channels = h.channels
    plinear = h.plinear
    isempty(channels) && error("EXR channels attribute is required")
    ymin = h.ymin
    ymax = h.ymax
    width = h.xmax - h.xmin + 1
    height = ymax - ymin + 1
    (width > 0 && height > 0) || error("EXR data window is empty")
    # Reject an implausibly large data window from a corrupt/crafted file before
    # allocating the image: even maximally compressed pixel data cannot expand to
    # more than ~1e5x the file size, so cap width*height accordingly (overflow-safe).
    pixel_bytes = sum(_exr_chan_size(pt) for (_, pt) in channels)
    maxpix = (length(bytes) * 100000) ÷ max(1, pixel_bytes)
    (width <= maxpix && height <= maxpix && width <= maxpix ÷ height) ||
        error("EXR data window $(width)x$(height) is implausibly large for a $(length(bytes))-byte file")
    lineorder = h.lineorder
    lineorder in (0, 1, 2) || error("EXR lineOrder $lineorder is invalid")
    !tiled && !deep && lineorder == 2 &&
        error("EXR random-order scanlines are not supported")

    compression <= 9 || error("EXR compression mode $compression is not supported")
    lines_per_block = compression == 0 ? 1 :        # NONE
                      compression == 1 ? 1 :        # RLE
                      compression == 2 ? 1 :        # ZIPS
                      compression == 3 ? 16 :       # ZIP
                      compression == 4 ? 32 :       # PIZ
                      compression == 5 ? 16 :       # PXR24
                      compression == 6 ? 32 :       # B44
                      compression == 7 ? 32 :       # B44A
                      compression == 8 ? 32 :       # DWAA
                      compression == 9 ? 256 :      # DWAB
                      error("EXR compression $(_EXR_COMPRESSION_NAMES[compression + 1]) is not supported")
    deep && compression > 2 &&
        error("EXR deep data with $(_EXR_COMPRESSION_NAMES[compression + 1]) compression is not supported; three.js EXRLoader reads NONE, RLE and ZIPS deep data")

    cnames = first.(channels)
    found = join(cnames, ", ")
    has_rgb = ("R" in cnames) && ("G" in cnames) && ("B" in cnames)
    has_y = "Y" in cnames
    has_yc = has_y && ("RY" in cnames) && ("BY" in cnames)
    (has_rgb || has_y) ||
        error("EXR image must contain R/G/B or a Y luminance channel; found $found")
    mode = has_yc ? :yc : has_rgb ? :rgb : :y
    subsampled = any(s -> s != (1, 1), h.sampling)
    subsampled && (deep || tiled || !(compression in (6, 7))) &&
        error("EXR subsampled channels are supported only in B44/B44A scanline images, as three.js EXRLoader decodes them")
    sampling = subsampled ? h.sampling : nothing

    # three.js fills its output with 1 when the file has no alpha to write
    # (an RGB image without A, or Y and luminance-chroma images); only deep
    # pixels without samples keep that fill.
    fill_value = deep && (mode !== :rgb || !("A" in cnames)) ? 1.0 : 0.0
    img = fill(fill_value, height, width, 3)
    piz_workspace = compression in (4, 8, 9) ? _ExrPizWorkspace() : nothing
    # ZIP/ZIPS/PXR24/DWA blocks hold separate zlib streams that share one set of tables.
    inflate_tables = compression in (2, 3, 5, 8, 9) ? _InflateTables() : nothing
    if deep
        _exr_decode_deep!(img, bytes, h, table_pos, multi, part, mode)
    elseif tiled
        tile_x = h.tile_x; tile_y = h.tile_y; tile_mode = h.tile_mode
        # ONE_LEVEL (0) and MIPMAP_LEVELS (1): the offset table is level-0-first,
        # so reading the level-0 tile count decodes the full-resolution image.
        # RIPMAP_LEVELS (2) has a different table order and is rejected.
        tile_mode in (0, 1) || error("EXR tiled images: RIPMAP levels are not supported (mode $tile_mode)")
        (tile_x > 0 && tile_y > 0) || error("EXR tiled images require a tiles attribute")
        numXTiles = cld(width, tile_x)
        numYTiles = cld(height, tile_y)
        ntiles = numXTiles * numYTiles
        pos + ntiles * 8 - 1 <= n || error("EXR tile offset table is truncated")
        seen_tiles = falses(ntiles)
        for i in 1:ntiles
            off = Int(_rd_le64(bytes, pos + 8 * (i - 1)))
            (0 <= off && off <= n - 20) ||   # 20-byte tile header; overflow-safe
                error("EXR tile block offset is out of range")
            bp = off + 1
            tileX = _rd_i32(bytes, bp); tileY = _rd_i32(bytes, bp + 4)
            levelX = _rd_i32(bytes, bp + 8); levelY = _rd_i32(bytes, bp + 12)
            (levelX == 0 && levelY == 0) ||
                error("EXR level-0 tile offset references level ($levelX,$levelY)")
            bp += 16                                   # tileX, tileY, levelX, levelY
            dsize = _rd_i32(bytes, bp); bp += 4
            (dsize >= 0 && bp + dsize - 1 <= n) || error("EXR tile data is truncated")
            startX = tileX * tile_x; startY = tileY * tile_y
            (0 <= startX < width && 0 <= startY < height) ||
                error("EXR tile coordinate ($tileX,$tileY) is out of range")
            tile_index = tileY * numXTiles + tileX + 1
            !seen_tiles[tile_index] ||
                error("EXR tile coordinate ($tileX,$tileY) appears more than once")
            seen_tiles[tile_index] = true
            cols = min(tile_x, width - startX)
            lines = min(tile_y, height - startY)
            raw = _exr_decode_block(@view(bytes[bp:(bp + dsize - 1)]), lines, cols,
                                    compression, channels, plinear, piz_workspace,
                                    inflate_tables)
            _exr_place_block!(img, raw, startX, startY, cols, lines, channels, mode)
        end
        all(seen_tiles) || error("EXR level-0 tile coverage is incomplete")
    else
        nblocks = cld(height, lines_per_block)
        multi && h.chunk_count != nblocks &&
            error("EXR part $part chunkCount $(h.chunk_count) does not match its $nblocks scanline blocks")
        # A multi-part chunk starts with its part number.
        prefix = multi ? 4 : 0
        table_pos + nblocks * 8 - 1 <= n || error("EXR scanline offset table is truncated")
        seen_blocks = falses(nblocks)
        for i in 1:nblocks
            off = Int(_rd_le64(bytes, table_pos + 8 * (i - 1)))
            (0 <= off && off <= n - 8 - prefix) ||    # scanline header; overflow-safe
                error("EXR scanline block offset is out of range")
            bp = off + 1
            if multi
                _rd_i32(bytes, bp) == part ||
                    error("EXR chunk belongs to part $(_rd_i32(bytes, bp)), not part $part")
                bp += 4
            end
            y0 = _rd_i32(bytes, bp); bp += 4
            dsize = _rd_i32(bytes, bp); bp += 4
            (dsize >= 0 && bp + dsize - 1 <= n) || error("EXR scanline block data is truncated")
            (ymin <= y0 <= ymax) || error("EXR scanline block has out-of-range y=$y0")
            row_offset = y0 - ymin
            row_offset % lines_per_block == 0 ||
                error("EXR scanline block starts at misaligned y=$y0")
            block_index = row_offset ÷ lines_per_block + 1
            !seen_blocks[block_index] ||
                error("EXR scanline block starting at y=$y0 appears more than once")
            seen_blocks[block_index] = true
            nlines = min(lines_per_block, height - row_offset)
            raw = _exr_decode_block(@view(bytes[bp:(bp + dsize - 1)]), nlines, width,
                                    compression, channels, plinear, piz_workspace,
                                    inflate_tables; sampling)
            _exr_place_block!(img, raw, 0, y0 - ymin, width, nlines, channels, mode)
        end
        all(seen_blocks) || error("EXR scanline block coverage is incomplete")
    end
    mode === :yc && _exr_yc_to_rgb!(img)
    return img
end

"""
    load_exr(path; part=0) -> Array{Float64,3}

Decode an OpenEXR image into a linear, unclamped `H×W×3` RGB array, reading
what three.js `EXRLoader` reads:

- scanline and tiled images (tiled: `ONE_LEVEL` or `MIPMAP_LEVELS`, whose
  full-resolution level 0 is returned) with `NONE`, `RLE`, `ZIP`, `ZIPS`,
  `PIZ`, `PXR24`, `B44`/`B44A` and `DWAA`/`DWAB` compression and
  `HALF`/`FLOAT`/`UINT` channels (`PXR24`/`B44` cover HALF/FLOAT and lossy
  `DWA` channels HALF/FLOAT, matching three.js);
- `R`/`G`/`B` channels; a `Y` luminance channel alone, replicated across RGB;
  and luminance-chroma `Y`/`RY`/`BY` images, converted to RGB with the Rec.709
  weights and clamped at 0 as three.js does (their 2×2-subsampled chroma is
  read from `B44`/`B44A` files, the only compression whose subsampled channels
  three.js decodes);
- `pLinear` `B44` channels, mapped back through three.js's `8 log(x)` table;
- multi-part files: `part` selects the scanline part to decode (three.js
  `EXRLoader.setPart`); a part number outside the file is an `ArgumentError`
  rather than three.js's clamp to the nearest part;
- deep scanline images (`NONE`, `RLE` or `ZIPS`), flattened front to back with
  premultiplied alpha as three.js does; pixels without samples are 0, or 1
  when the image has no alpha channel (three.js's alpha fill).

`DWA` blocks are decoded as three.js `uncompressDWA` does (inverse DCT,
Rec.709 colour conversion and its `toLinear` curve, whatever the `pLinear`
flag); where three.js misreads valid files (lossy channels outside the R/G/B
set, several RLE channels, `DEFLATE` AC data, FLOAT lossy channels) the
OpenEXR layout is read instead, and channels without a `DWA` rule are
rejected, as in three.js. A `B44`/`B44A` block of subsampled channels whose
size equals its stored samples is read raw, as OpenEXR writes it (three.js
B44-decodes it and returns NaNs). Multi-part tiled parts, deep tiled images,
`RIPMAP` tiles and subsampled channels outside `B44`/`B44A` (three.js returns
an all-zero image for subsampled `PIZ`) raise a clear error rather than being
approximated.
"""
load_exr(path::String; part::Integer=0) = _decode_exr(read(path); part)

"""
    EXRLoader(path; part=0, colorspace=:linear, kwargs...) -> Texture

Load an OpenEXR image with [`load_exr`](@ref) (`part` selects the part of a
multi-part file) into a linear [`Texture`]; other keywords go to `Texture`.
"""
EXRLoader(path::String; part::Integer=0, colorspace::Symbol=:linear, kwargs...) =
    Texture(load_exr(path; part); colorspace=colorspace, kwargs...)

# ========================== DEFLATE / zlib encoder ==========================
# RFC 1951 encoder: greedy LZ77 over a 32 KiB window (hash chains), then per
# block of at most 16384 tokens the cheapest of a stored, fixed-Huffman or
# dynamic-Huffman block (code lengths from length-limited package-merge).

mutable struct _DeflateWriter
    out::Vector{UInt8}
    acc::UInt64
    n::Int
end

@inline function _dw_bits!(w::_DeflateWriter, v::Integer, nbits::Int)   # LSB first
    w.acc |= UInt64(v) << w.n
    w.n += nbits
    while w.n >= 8
        push!(w.out, UInt8(w.acc & 0xff))
        w.acc >>= 8
        w.n -= 8
    end
end

function _dw_align!(w::_DeflateWriter)
    if w.n > 0
        push!(w.out, UInt8(w.acc & 0xff))
        w.acc = 0
        w.n = 0
    end
end

const _DEFLATE_LEN_SYM = let                        # length 3..258 -> code index 1..29
    t = zeros(Int, 258)
    for len in 3:258
        t[len] = findlast(<=(len), _LEN_BASE)
    end
    t
end
const _DEFLATE_DIST_SYM = let                       # distance 1..32768 -> code index 1..30
    t = zeros(UInt8, 32768)
    for d in 1:32768
        t[d] = findlast(<=(d), _DIST_BASE)
    end
    t
end
@inline _deflate_dist_index(d::Int) = Int(@inbounds _DEFLATE_DIST_SYM[d])
const _DEFLATE_CL_ORDER = (16, 17, 18, 0, 8, 7, 9, 6, 10, 5, 11, 4, 12, 3, 13, 2, 14, 1, 15)
const _DEFLATE_FIXED_LIT = [i <= 143 ? 8 : i <= 255 ? 9 : i <= 279 ? 7 : 8 for i in 0:287]
const _DEFLATE_FIXED_DIST = fill(5, 30)

# Scratch memory of the encoder, reused across the blocks of a stream and
# across the streams of one save_exr call. `head` and `prev` hold match
# positions offset by `base`; a slot at or below `base` belongs to an earlier
# stream and reads as empty, so the 32768-entry tables never need clearing.
mutable struct _DeflateWorkspace
    head::Vector{Int}
    prev::Vector{Int}
    base::Int
    tokens::Vector{UInt32}
    leaves::Vector{Int}                               # package-merge items and levels
    weight::Vector{Int}
    child1::Vector{Int}
    child2::Vector{Int}
    cur::Vector{Int}
    merged::Vector{Int}
    stack::Vector{Int}
end
_DeflateWorkspace() = _DeflateWorkspace(zeros(Int, 1 << 15), zeros(Int, 1 << 15), 0, UInt32[],
                                        Int[], Int[], Int[], Int[], Int[], Int[], Int[])

# Huffman code lengths of at most `limit` bits by package-merge; a tree with
# fewer than two used symbols gets two codes of length 1 so every code is
# complete (zlib's inflate accepts no other incomplete codes).
function _deflate_lengths(freq::Vector{Int}, limit::Int, ws::_DeflateWorkspace=_DeflateWorkspace())
    n = length(freq)
    lens = zeros(Int, n)
    leaves = empty!(ws.leaves)
    for i in 1:n
        freq[i] > 0 && push!(leaves, i)
    end
    nsyms = length(leaves)
    if nsyms <= 1
        a = nsyms == 0 ? 1 : leaves[1]
        lens[a] = 1
        lens[a == 1 ? 2 : 1] = 1
        return lens
    end
    # Items are leaves (child1 = -symbol) or packages of two earlier items;
    # each level merges the sorted leaves with the packaged previous level,
    # a leaf first on equal weight.
    sort!(leaves; by=s -> (freq[s], s))
    weight = empty!(ws.weight); child1 = empty!(ws.child1); child2 = empty!(ws.child2)
    for s in leaves
        push!(weight, freq[s]); push!(child1, -s); push!(child2, 0)
    end
    cur = empty!(ws.cur)
    append!(cur, 1:nsyms)
    merged = ws.merged
    for _ in 2:limit
        empty!(merged)
        i = 1; j = 1; npk = length(cur) ÷ 2
        while i <= nsyms || j <= npk
            if j > npk || (i <= nsyms && weight[i] <= weight[cur[2j - 1]] + weight[cur[2j]])
                push!(merged, i); i += 1
            else
                push!(weight, weight[cur[2j - 1]] + weight[cur[2j]])
                push!(child1, cur[2j - 1]); push!(child2, cur[2j])
                push!(merged, length(weight)); j += 1
            end
        end
        cur, merged = merged, cur
    end
    ws.cur = cur; ws.merged = merged
    # A symbol's code length is how often its leaf occurs under the first
    # 2n - 2 items of the last level.
    stack = empty!(ws.stack)
    for k in 1:(2 * nsyms - 2)
        push!(stack, cur[k])
        while !isempty(stack)
            it = pop!(stack)
            if child1[it] < 0
                lens[-child1[it]] += 1
            else
                push!(stack, child1[it], child2[it])
            end
        end
    end
    return lens
end

# Canonical codes (RFC 1951 §3.2.2), bit-reversed for LSB-first output.
function _deflate_codes(lens::Vector{Int})
    maxl = maximum(lens)
    count = zeros(Int, maxl + 1)
    for l in lens
        l > 0 && (count[l + 1] += 1)
    end
    next = zeros(Int, maxl + 1)
    code = 0
    for bits in 1:maxl
        code = (code + count[bits]) << 1
        next[bits + 1] = code
    end
    codes = zeros(Int, length(lens))
    for (i, l) in enumerate(lens)
        l == 0 && continue
        c = next[l + 1]; next[l + 1] += 1
        r = 0
        for _ in 1:l
            r = (r << 1) | (c & 1); c >>= 1
        end
        codes[i] = r
    end
    return codes
end

# Greedy LZ77: tokens are literals (< 256) or (length << 16) | distance.
# The tokens live in `ws.tokens` until the next call.
function _deflate_lz77(data::Vector{UInt8}, ws::_DeflateWorkspace=_DeflateWorkspace())
    n = length(data)
    tokens = empty!(ws.tokens)
    # A reused workspace keeps its capacity (sizehint! may shrink it on 1.11+).
    ws.base == 0 && sizehint!(tokens, n ÷ 2)
    head = ws.head
    prev = ws.prev
    base = ws.base
    # Slots store base + i; reading subtracts base, so a slot from an earlier
    # stream gives a position <= 0, the same "empty" a zeroed table gives.
    hash(i) = ((Int(data[i]) << 10) ⊻ (Int(data[i + 1]) << 5) ⊻ Int(data[i + 2])) & 0x7fff
    link!(i) = (h = hash(i); prev[(i & 0x7fff) + 1] = head[h + 1]; head[h + 1] = base + i)
    i = 1
    @inbounds while i <= n
        best_len = 0; best_dist = 0
        if i + 2 <= n
            cand = head[hash(i) + 1] - base
            chain = 0
            maxlen = min(258, n - i + 1)
            while cand > 0 && i - cand <= 32768 && chain < 128
                if data[cand + best_len] == data[i + best_len]
                    len = 0
                    while len < maxlen && data[cand + len] == data[i + len]
                        len += 1
                    end
                    if len > best_len
                        best_len = len; best_dist = i - cand
                        # zlib's nice_length at level 6: a 128-byte match ends the search.
                        len >= min(maxlen, 128) && break
                    end
                end
                next = prev[(cand & 0x7fff) + 1] - base
                next < cand || break                  # stale slot from an older window
                cand = next
                chain += 1
            end
            link!(i)
        end
        if best_len >= 3
            push!(tokens, (UInt32(best_len) << 16) | UInt32(best_dist))
            for k in (i + 1):min(i + best_len - 1, n - 2)
                link!(k)
            end
            i += best_len
        else
            push!(tokens, UInt32(data[i]))
            i += 1
        end
    end
    ws.base = base + n                                # every slot now reads as empty
    return tokens
end

function _deflate_block_cost(lit_freq, dist_freq, llens, dlens)
    bits = 0
    for s in eachindex(lit_freq)
        # array index s is symbol s - 1; length symbols 257..285 use _LEN_EXTRA[s - 257]
        bits += lit_freq[s] * (llens[s] + (s >= 258 ? _LEN_EXTRA[s - 257] : 0))
    end
    for s in eachindex(dist_freq)
        bits += dist_freq[s] * (dlens[s] + _DIST_EXTRA[s])
    end
    return bits
end

# Run-length coded code-length sequence: (symbol, extra value) pairs.
function _deflate_cl_runs(seq::Vector{Int})
    runs = Tuple{Int,Int}[]
    i = 1
    while i <= length(seq)
        l = seq[i]
        run = 1
        while i + run <= length(seq) && seq[i + run] == l
            run += 1
        end
        i += run
        if l == 0
            while run >= 11
                r = min(run, 138); push!(runs, (18, r - 11)); run -= r
            end
            if run >= 3
                push!(runs, (17, run - 3)); run = 0
            end
        else
            push!(runs, (l, 0)); run -= 1
            while run >= 3
                r = min(run, 6); push!(runs, (16, r - 3)); run -= r
            end
        end
        for _ in 1:run
            push!(runs, (l, 0))
        end
    end
    return runs
end

function _deflate_emit_tokens!(w::_DeflateWriter, tokens, range, lcodes, llens, dcodes, dlens)
    @inbounds for t in range
        tok = tokens[t]
        if tok < 256
            _dw_bits!(w, lcodes[tok + 1], llens[tok + 1])
        else
            len = Int(tok >> 16); dist = Int(tok & 0xffff)
            j = _DEFLATE_LEN_SYM[len]
            _dw_bits!(w, lcodes[257 + j], llens[257 + j])
            _LEN_EXTRA[j] > 0 && _dw_bits!(w, len - _LEN_BASE[j], _LEN_EXTRA[j])
            k = _deflate_dist_index(dist)
            _dw_bits!(w, dcodes[k], dlens[k])
            _DIST_EXTRA[k] > 0 && _dw_bits!(w, dist - _DIST_BASE[k], _DIST_EXTRA[k])
        end
    end
    _dw_bits!(w, lcodes[257], llens[257])             # end of block
end

# Raw DEFLATE stream of `data`.
_deflate(data::AbstractVector{UInt8}, ws::_DeflateWorkspace=_DeflateWorkspace()) =
    _deflate(Vector{UInt8}(data), ws)
function _deflate(data::Vector{UInt8}, ws::_DeflateWorkspace=_DeflateWorkspace())
    tokens = _deflate_lz77(data, ws)
    w = _DeflateWriter(UInt8[], UInt64(0), 0)
    sizehint!(w.out, length(data) ÷ 2 + 64)
    fixed_lcodes = _deflate_codes(_DEFLATE_FIXED_LIT)
    fixed_dcodes = _deflate_codes(_DEFLATE_FIXED_DIST)
    nt = length(tokens)
    pos = 1                                           # data index of the block start
    t0 = 1
    while true
        t1 = min(nt, t0 + 16383)
        last = t1 == nt
        lit_freq = zeros(Int, 286); dist_freq = zeros(Int, 30)
        nbytes = 0
        for t in t0:t1
            tok = tokens[t]
            if tok < 256
                lit_freq[tok + 1] += 1; nbytes += 1
            else
                len = Int(tok >> 16)
                lit_freq[257 + _DEFLATE_LEN_SYM[len]] += 1
                dist_freq[_deflate_dist_index(Int(tok & 0xffff))] += 1
                nbytes += len
            end
        end
        lit_freq[257] += 1
        llens = _deflate_lengths(lit_freq, 15, ws)
        dlens = _deflate_lengths(dist_freq, 15, ws)
        hlit = max(257, findlast(>(0), llens))
        hdist = max(1, findlast(>(0), dlens))
        runs = _deflate_cl_runs(vcat(llens[1:hlit], dlens[1:hdist]))
        cl_freq = zeros(Int, 19)
        for (s, _) in runs
            cl_freq[s + 1] += 1
        end
        cl_lens = _deflate_lengths(cl_freq, 7, ws)
        hclen = max(4, findlast(k -> cl_lens[_DEFLATE_CL_ORDER[k] + 1] > 0, 1:19))
        dyn_bits = 3 + 14 + 3 * hclen +
                   sum(cl_lens[s + 1] + (s == 16 ? 2 : s == 17 ? 3 : s == 18 ? 7 : 0) for (s, _) in runs) +
                   _deflate_block_cost(lit_freq, dist_freq, llens, dlens)
        fixed_bits = 3 + _deflate_block_cost(lit_freq, dist_freq, _DEFLATE_FIXED_LIT[1:286], _DEFLATE_FIXED_DIST)
        stored_bits = 8 * (nbytes + 5 * max(1, cld(nbytes, 65535))) + 7
        if stored_bits < min(dyn_bits, fixed_bits)
            k = 0
            while true
                chunk = min(65535, nbytes - k)
                final = last && k + chunk == nbytes
                _dw_bits!(w, final ? 1 : 0, 1); _dw_bits!(w, 0, 2)
                _dw_align!(w)
                append!(w.out, (UInt8(chunk & 0xff), UInt8(chunk >> 8),
                                UInt8(~chunk & 0xff), UInt8((~chunk >> 8) & 0xff)))
                append!(w.out, @view(data[(pos + k):(pos + k + chunk - 1)]))
                k += chunk
                k == nbytes && break
            end
        elseif fixed_bits <= dyn_bits
            _dw_bits!(w, last ? 1 : 0, 1); _dw_bits!(w, 1, 2)
            _deflate_emit_tokens!(w, tokens, t0:t1, fixed_lcodes, _DEFLATE_FIXED_LIT, fixed_dcodes,
                                  _DEFLATE_FIXED_DIST)
        else
            _dw_bits!(w, last ? 1 : 0, 1); _dw_bits!(w, 2, 2)
            _dw_bits!(w, hlit - 257, 5); _dw_bits!(w, hdist - 1, 5); _dw_bits!(w, hclen - 4, 4)
            for k in 1:hclen
                _dw_bits!(w, cl_lens[_DEFLATE_CL_ORDER[k] + 1], 3)
            end
            cl_codes = _deflate_codes(cl_lens)
            for (s, extra) in runs
                _dw_bits!(w, cl_codes[s + 1], cl_lens[s + 1])
                s == 16 && _dw_bits!(w, extra, 2)
                s == 17 && _dw_bits!(w, extra, 3)
                s == 18 && _dw_bits!(w, extra, 7)
            end
            _deflate_emit_tokens!(w, tokens, t0:t1, _deflate_codes(llens), llens,
                                  _deflate_codes(dlens), dlens)
        end
        pos += nbytes
        t0 = t1 + 1
        last && break
    end
    _dw_align!(w)
    return w.out
end

# zlib stream (RFC 1950): CMF 0x78 (deflate, 32 KiB window), FLG 0x9c
# (default level, check bits), DEFLATE data, Adler-32 big-endian.
function _zlib_deflate(data::AbstractVector{UInt8}, ws::_DeflateWorkspace=_DeflateWorkspace())
    out = UInt8[0x78, 0x9c]
    append!(out, _deflate(data, ws))
    a = _zlib_adler32(data)
    append!(out, (UInt8(a >> 24), UInt8((a >> 16) & 0xff), UInt8((a >> 8) & 0xff), UInt8(a & 0xff)))
    return out
end

# ========================== OpenEXR writer ==========================

"""
    save_exr(path, image; compression=:zip, type=:half) -> path

Write an `H×W×3` (RGB) or `H×W×4` (RGBA) real array as a single-part
scanline OpenEXR file, as three.js `EXRExporter` writes a `DataTexture`:
channels `A`, `B`, `G`, `R` (alpha 1 for RGB input), all `HALF`
(`type=:half`) or `FLOAT` (`type=:float`); `compression` `:none`
(`NO_COMPRESSION`), `:zips` (`ZIPS`, one line per block) or `:zip` (`ZIP`,
16 lines per block); `INCREASING_Y` line order with row 1 of `image` as the
top line, and the exporter's header attributes in its order.

Half values are converted with three.js `DataUtils.toHalfFloat`: clamped to
±65504 and truncated, not rounded, so infinities become ±65504. Float values
are rounded to `Float32`. [`load_exr`](@ref) of the file returns exactly
these quantised values.

ZIP data is compressed with Diff3D's own DEFLATE encoder (greedy LZ77 with
fixed or dynamic Huffman blocks). Unlike `EXRExporter`, a block that
compression would not shrink is stored raw, as OpenEXR does (readers,
three.js `EXRLoader` included, treat such blocks as raw), and the last
partial `ZIP` block holds only its own lines (EXRExporter compresses a full
16-line buffer there, which no reader decodes correctly).
"""
function save_exr(path::AbstractString, image::AbstractArray{<:Real,3};
                  compression::Symbol=:zip, type::Symbol=:half)
    H, W, C = size(image)
    C in (3, 4) || throw(ArgumentError("save_exr needs an H×W×3 or H×W×4 array, got $C channels"))
    (H >= 1 && W >= 1) || throw(ArgumentError("save_exr needs a non-empty image, got $(H)×$(W)"))
    (H <= typemax(Int32) && W <= typemax(Int32)) ||
        throw(ArgumentError("save_exr image dimensions exceed the OpenEXR int32 data window"))
    comp = compression === :none ? 0 : compression === :zips ? 2 : compression === :zip ? 3 :
        throw(ArgumentError("save_exr compression must be :none, :zips or :zip, got :$compression"))
    dtype = type === :half ? 1 : type === :float ? 2 :
        throw(ArgumentError("save_exr type must be :half or :float, got :$type"))
    u32!(b, v) = append!(b, reinterpret(UInt8, [htol(UInt32(v))]))
    str!(b, s) = (append!(b, codeunits(s)); push!(b, 0x00))
    hdr = UInt8[]
    u32!(hdr, _EXR_MAGIC); u32!(hdr, 2)
    str!(hdr, "compression"); str!(hdr, "compression"); u32!(hdr, 1); push!(hdr, UInt8(comp))
    str!(hdr, "screenWindowCenter"); str!(hdr, "v2f"); u32!(hdr, 8); u32!(hdr, 0); u32!(hdr, 0)
    for name in ("screenWindowWidth", "pixelAspectRatio")
        str!(hdr, name); str!(hdr, "float"); u32!(hdr, 4); u32!(hdr, reinterpret(UInt32, 1.0f0))
    end
    str!(hdr, "lineOrder"); str!(hdr, "lineOrder"); u32!(hdr, 1); push!(hdr, 0x00)
    for name in ("dataWindow", "displayWindow")
        str!(hdr, name); str!(hdr, "box2i"); u32!(hdr, 16)
        u32!(hdr, 0); u32!(hdr, 0); u32!(hdr, W - 1); u32!(hdr, H - 1)
    end
    str!(hdr, "channels"); str!(hdr, "chlist"); u32!(hdr, 4 * 18 + 1)
    for name in ("A", "B", "G", "R")
        str!(hdr, name); u32!(hdr, dtype); u32!(hdr, 0); u32!(hdr, 1); u32!(hdr, 1)
    end
    push!(hdr, 0x00)                                  # end of chlist
    push!(hdr, 0x00)                                  # end of header
    lines = comp == 3 ? 16 : 1
    nblocks = cld(H, lines)
    ssize = 2 * dtype
    chunks = Vector{Vector{UInt8}}(undef, nblocks)
    ws = comp == 0 ? nothing : _DeflateWorkspace()
    t = UInt8[]                                       # ZIP pre-pass buffer, reused
    first_row, first_channel = firstindex(image, 1), firstindex(image, 3)
    for b in 1:nblocks
        y0 = (b - 1) * lines
        nl = min(lines, H - y0)
        raw = Vector{UInt8}(undef, nl * 4 * W * ssize)
        o = 0
        for y in y0:(y0 + nl - 1), c in (3, 2, 1, 0), x in axes(image, 2)
            v = c == 3 && C == 3 ? 1.0 : Float64(image[first_row + y, x, first_channel + c])
            if dtype == 1
                h = _three_to_half(v)
                raw[o + 1] = UInt8(h & 0xff); raw[o + 2] = UInt8(h >> 8)
            else
                bits = reinterpret(UInt32, Float32(v))
                for k in 0:3
                    raw[o + k + 1] = UInt8((bits >> (8k)) & 0xff)
                end
            end
            o += ssize
        end
        chunks[b] = if comp == 0
            raw
        else
            # OpenEXR ZIP pre-pass (EXRExporter compressZIP): even bytes, then
            # odd bytes, then byte deltas offset by 128.
            n = length(raw)
            resize!(t, n)
            half = cld(n, 2)
            @inbounds for i in 1:half
                t[i] = raw[2i - 1]
            end
            @inbounds for i in 1:(n - half)
                t[half + i] = raw[2i]
            end
            for i in n:-1:2
                t[i] = UInt8((Int(t[i]) - Int(t[i - 1]) + 384) & 0xff)
            end
            z = _zlib_deflate(t, ws)
            length(z) < n ? z : raw
        end
        length(chunks[b]) <= typemax(UInt32) ||
            throw(ArgumentError("save_exr scanline block exceeds the OpenEXR size field"))
    end
    # The encoded blocks are already in file order. Write their offsets and
    # then the blocks directly, without building a second image-sized buffer.
    open(path, "w") do io
        write(io, hdr)
        pos = length(hdr) + 8 * nblocks
        for chunk in chunks
            write(io, htol(UInt64(pos)))
            pos += 8 + length(chunk)
        end
        for (b, chunk) in enumerate(chunks)
            write(io, htol(UInt32((b - 1) * lines)), htol(UInt32(length(chunk))), chunk)
        end
    end
    return path
end

# ========================== OBJ .mtl materials ==========================

function _mtl_texture_path(tokens::Vector{SubString{String}})
    numeric_option_max = Dict("-boost"=>1, "-mm"=>2, "-o"=>3, "-s"=>3,
                              "-t"=>3, "-texres"=>1, "-bm"=>1)
    string_option_counts = Dict("-blendu"=>1, "-blendv"=>1, "-clamp"=>1,
                                "-imfchan"=>1, "-type"=>1, "-cc"=>1)
    i = 2
    while i <= length(tokens)
        tok = String(tokens[i])
        if startswith(tok, "-")
            if haskey(numeric_option_max, tok)
                i += 1
                skipped = 0
                while i <= length(tokens) && skipped < numeric_option_max[tok] &&
                      tryparse(Float64, String(tokens[i])) !== nothing
                    i += 1
                    skipped += 1
                end
            else
                i += 1 + get(string_option_counts, tok, 0)
            end
        else
            return join(String.(tokens[i:end]), " ")
        end
    end
    return ""
end

function _mtl_parse_float(tok, label::String)
    value = tryparse(Float64, tok)
    value === nothing && error("MTL $label must be a number")
    isfinite(value) || error("MTL $label must be finite")
    return value
end

@noinline function _mtl_require_values_error(count::Int, label::String)
    error("MTL $label requires $count $(count == 1 ? "value" : "values")")
end

@inline function _mtl_required_token(parts, state, count::Int, label::String)
    token_state = iterate(parts, state)
    token_state === nothing && _mtl_require_values_error(count, label)
    return token_state
end

function _mtl_parse_color_tokens(parts, state, label::String,
                                 red_label::String, green_label::String,
                                 blue_label::String)
    r_state = _mtl_required_token(parts, state, 3, label)
    g_state = _mtl_required_token(parts, r_state[2], 3, label)
    b_state = _mtl_required_token(parts, g_state[2], 3, label)
    return Color3(_mtl_parse_float(r_state[1], red_label),
                  _mtl_parse_float(g_state[1], green_label),
                  _mtl_parse_float(b_state[1], blue_label))
end

function _mtl_parse_scalar_token(parts, state, label::String)
    value_state = _mtl_required_token(parts, state, 1, label)
    return _mtl_parse_float(value_state[1], label)
end

function _mtl_key_is(tag::AbstractString, key::String)
    ncodeunits(tag) == ncodeunits(key) || return false
    @inbounds for j in 1:ncodeunits(key)
        b = codeunit(tag, j)
        UInt8('A') <= b <= UInt8('Z') && (b += 0x20)
        b == codeunit(key, j) || return false
    end
    return true
end

# Statement value after the keyword, as three.js MTLLoader/OBJLoader read it.
_mtl_rest_of_line(line::AbstractString, tag::AbstractString) =
    strip(SubString(line, ncodeunits(tag) + 1))

# The texture of a map statement, or nothing for a file that does not exist
# under missing_textures=:skip (TextureLoader fails; the texture stays empty).
function _mtl_texture(dir::String, line::AbstractString, label::String,
                      colorspace::Symbol, missing::Union{Nothing,_MissingTextures}=nothing,
                      slot::Symbol=:map)
    tokens = split(line)
    texpath = _mtl_texture_path(tokens)
    isempty(texpath) && error("MTL $label requires a texture path")
    scale = _mtl_texture_option(tokens, "-s", 1.0, label)
    offset = _mtl_texture_option(tokens, "-o", 0.0, label)
    file = isabspath(texpath) ? texpath : joinpath(dir, texpath)
    if missing !== nothing && !isfile(file)
        _record_missing_texture!(missing, slot, texpath, file)
        return nothing
    end
    return TextureLoader(file; colorspace=colorspace, repeat=scale, offset=offset)
end

function _mtl_texture_option(tokens, option::String, default::Float64, label::String)
    i = findfirst(==(option), tokens)
    i === nothing && return Vec2(default, default)
    u = i + 1 <= length(tokens) ? tryparse(Float64, tokens[i + 1]) : nothing
    u === nothing && error("MTL $label $option requires a number")
    v = i + 2 <= length(tokens) ? tryparse(Float64, tokens[i + 2]) : nothing
    return Vec2(u, v === nothing ? default : v)
end

# MTLLoader keeps the last value of each keyword (`info[key] = value`) and
# applies the keywords in the order they were first seen (MTLLoader.js:150,
# 478-500): `d n` sets the opacity only when n < 1, `Tr n` only when n > 0 (to
# 1 - n), and either one makes the material transparent. So `Tr 0` beside
# `d 0.5` keeps 0.5, and `d 0.5` followed by `d 1` leaves the material opaque.
# A `d` below 0 or a `Tr` above 1 would give MTLLoader a negative opacity;
# that is an error here.
function _mtl_opacity(name::String, has_dissolve::Bool, dissolve::Float64,
                      has_transmission::Bool, transmission::Float64,
                      transmission_first::Bool)
    opacity = 1.0
    translucent = false
    for step in (transmission_first ? (:tr, :d) : (:d, :tr))
        if step === :d && has_dissolve && dissolve < 1.0
            dissolve >= 0.0 ||
                error("MTL material $name: d $dissolve gives a negative opacity")
            opacity = dissolve
            translucent = true
        elseif step === :tr && has_transmission && transmission > 0.0
            transmission <= 1.0 ||
                error("MTL material $name: Tr $transmission gives a negative opacity")
            opacity = 1.0 - transmission
            translucent = true
        end
    end
    return opacity, translucent
end

# MTL colours are sRGB; MTLLoader.js:395-409 converts Kd, Ks and Ke with
# ColorManagement.colorSpaceToWorking(color, SRGBColorSpace).
_mtl_linear_color(c::Color3) =
    Color3(srgb_to_linear(c.r), srgb_to_linear(c.g), srgb_to_linear(c.b))

const _MTL_DEFAULT_SPECULAR = MeshPhongMaterial().specular

# Accumulated statements of one `newmtl` block.
mutable struct _MTLState
    name::String
    kd::Color3{Float64}
    ks::Union{Nothing,Color3{Float64}}  # nothing: MeshPhongMaterial's default
    ke::Color3{Float64}
    ns::Float64
    dissolve::Float64
    has_dissolve::Bool
    transmission::Float64
    has_transmission::Bool
    transmission_first::Bool
    # Texture statements (whole line), keyed like MTLLoader's lower-cased keys.
    map_kd::String
    map_ks::String
    map_ke::String
    norm::String
    map_d::String
end

_MTLState(name::String) =
    _MTLState(name, Color3(1.0, 1.0, 1.0), nothing, Color3(0.0, 0.0, 0.0),
              30.0, 1.0, false, 0.0, false, false, "", "", "", "", "")

function _mtl_flush!(mats::Dict{String,MeshPhongMaterial}, st::_MTLState, dir::String,
                     missing::Union{Nothing,_MissingTextures}=nothing)
    isempty(st.name) && return mats
    opacity, translucent = _mtl_opacity(st.name, st.has_dissolve, st.dissolve,
                                        st.has_transmission, st.transmission,
                                        st.transmission_first)
    texture(line, label, colorspace, slot) =
        isempty(line) ? nothing : _mtl_texture(dir, line, label, colorspace, missing, slot)
    alpha_map = texture(st.map_d, "map_d", :linear, :alpha_map)
    # MTLLoader createMaterial_: `params = { name: materialName, ... }`.
    mats[st.name] = MeshPhongMaterial(
        name=st.name, color=_mtl_linear_color(st.kd),
        specular=st.ks === nothing ? _MTL_DEFAULT_SPECULAR : _mtl_linear_color(st.ks),
        emissive=_mtl_linear_color(st.ke), shininess=st.ns, opacity=opacity,
        # MTLLoader sets transparent for map_d whether or not its image loads.
        transparent=(translucent || !isempty(st.map_d)),
        map=texture(st.map_kd, "map_Kd", :srgb, :map),
        specular_map=texture(st.map_ks, "map_Ks", :linear, :specular_map),
        emissive_map=texture(st.map_ke, "map_Ke", :srgb, :emissive_map),
        normal_map=texture(st.norm, "norm", :linear, :normal_map), alpha_map=alpha_map)
    return mats
end

"""
    load_mtl(path; missing_textures=:error, missing_texture_report=nothing) -> Dict{String, MeshPhongMaterial}

Parse a Wavefront .mtl file like three.js `MTLLoader`: keywords are
case-insensitive and `newmtl` names are the rest of the line. Reads `Kd`
(diffuse), `Ks` (specular), `Ns` (shininess), `Ke` (emissive), `d`/`Tr`
(opacity: as in MTLLoader, the last `d` and the last `Tr` of a material are
applied in the order their keywords first appear, and only `d` below 1 or `Tr`
above 0 sets the opacity, to `d` or `1 - Tr`; a `d` below 0 or a `Tr` above 1,
which would give a negative opacity, is an error), and the texture maps
`map_Kd` (`map`), `map_Ks` (`specular_map`), `map_Ke` (`emissive_map`), `norm`
(`normal_map`), and `map_d` (`alpha_map`, which also makes the material
transparent). `Kd`, `Ks` and `Ke` are sRGB and stored linear, as `MTLLoader`
converts them. As in `MTLLoader`, the last statement of each kind wins, and
only that map's texture is loaded; texture `-s` and `-o` options set the
texture `repeat` and `offset`. Other statements, such as `Ka`, `illum`,
`bump`, and `disp`, are ignored.

A texture file that does not exist raises the error of [`TextureLoader`](@ref)
reading it by default (`missing_textures=:error`). With
`missing_textures=:skip` that map is left empty (as three.js ends up with a
texture whose image failed to load; `map_d` still makes the material
transparent, as in `MTLLoader`) and a [`MissingTexture`](@ref) is appended to
`missing_texture_report` when that is a `Vector{MissingTexture}`. Any other
`missing_textures` value raises an `ArgumentError`.
"""
function load_mtl(path::String; missing_textures=:error,
                  missing_texture_report::Union{Nothing,Vector{MissingTexture}}=nothing)
    return _load_mtl(path, _missing_textures_context(missing_textures, missing_texture_report))
end

function _load_mtl(path::String, missing::Union{Nothing,_MissingTextures})
    mats = Dict{String, MeshPhongMaterial}()
    sizehint!(mats, max(0, filesize(path) ÷ 80))
    dir = dirname(path)
    st = _MTLState("")
    io = open(path, "r")
    try
        _skip_utf8_bom!(io)
        for raw in eachline(io)
            line = strip(raw)
            (isempty(line) || startswith(line, "#")) && continue
            parts = eachsplit(line)
            tag_state = iterate(parts)
            tag_state === nothing && continue
            tag = tag_state[1]
            if _mtl_key_is(tag, "newmtl")
                _mtl_flush!(mats, st, dir, missing)
                name = String(_mtl_rest_of_line(line, tag))
                isempty(name) && error("MTL newmtl requires a material name")
                st = _MTLState(name)
            elseif _mtl_key_is(tag, "kd")
                st.kd = _mtl_parse_color_tokens(parts, tag_state[2],
                                                "Kd", "Kd red", "Kd green", "Kd blue")
            elseif _mtl_key_is(tag, "ks")
                st.ks = _mtl_parse_color_tokens(parts, tag_state[2],
                                                "Ks", "Ks red", "Ks green", "Ks blue")
            elseif _mtl_key_is(tag, "ke")
                st.ke = _mtl_parse_color_tokens(parts, tag_state[2],
                                                "Ke", "Ke red", "Ke green", "Ke blue")
            elseif _mtl_key_is(tag, "ns")
                st.ns = _mtl_parse_scalar_token(parts, tag_state[2], "Ns")
            elseif _mtl_key_is(tag, "d")
                st.dissolve = _mtl_parse_scalar_token(parts, tag_state[2], "d")
                st.has_dissolve = true
            elseif _mtl_key_is(tag, "tr")
                st.transmission = _mtl_parse_scalar_token(parts, tag_state[2], "Tr")
                st.has_dissolve || (st.transmission_first = true)
                st.has_transmission = true
            elseif _mtl_key_is(tag, "map_kd")
                st.map_kd = _mtl_checked_texture_line(line, "map_Kd")
            elseif _mtl_key_is(tag, "map_ks")
                st.map_ks = _mtl_checked_texture_line(line, "map_Ks")
            elseif _mtl_key_is(tag, "map_ke")
                st.map_ke = _mtl_checked_texture_line(line, "map_Ke")
            elseif _mtl_key_is(tag, "norm")
                st.norm = _mtl_checked_texture_line(line, "norm")
            elseif _mtl_key_is(tag, "map_d")
                st.map_d = _mtl_checked_texture_line(line, "map_d")
            end
        end
    finally
        close(io)
    end
    _mtl_flush!(mats, st, dir, missing)
    return mats
end

# A texture statement with its path checked now, so a malformed line is
# reported even when a later statement of the same kind replaces it.
function _mtl_checked_texture_line(line::AbstractString, label::String)
    isempty(_mtl_texture_path(split(line))) && error("MTL $label requires a texture path")
    return String(line)
end

# three.js reads the whole statement value as one library name; the OBJ format
# also allows a space-separated list, used when no single file matches.
function _obj_load_mtllib!(materials, dir::String, value::AbstractString,
                           missing::Union{Nothing,_MissingTextures}=nothing)
    whole = joinpath(dir, value)
    paths = isfile(whole) ? [whole] : [joinpath(dir, name) for name in split(value)]
    for mp in paths
        isfile(mp) || error("OBJ mtllib file $mp does not exist")
        merge!(materials, _load_mtl(mp, missing))
    end
    return materials
end

"""
    load_obj_groups(path; missing_textures=:error, missing_texture_report=nothing) -> (geometry, face_material_names, materials)

Like [`load_obj`](@ref), and producing the same geometry for the same file,
but also returns, per triangle, the active `usemtl` name (`""` before the first
one) and the material dictionary parsed from any referenced `mtllib`. As in
three.js `OBJLoader`, `usemtl` and `mtllib` values are the rest of the line; an
`mtllib` value naming no file is read as a space-separated library list. A
referenced library that does not exist is an error. `missing_textures` and
`missing_texture_report` apply to the libraries' texture maps as in
[`load_mtl`](@ref).
"""
load_obj_groups(path::String; missing_textures=:error,
                missing_texture_report::Union{Nothing,Vector{MissingTexture}}=nothing) =
    _obj_load(path, true, nothing, _missing_textures_context(missing_textures, missing_texture_report))

"""
    load_obj_scene(path; missing_textures=:error, missing_texture_report=nothing) -> Group

Load a Wavefront OBJ file as a scene, like three.js `OBJLoader.parse`: a
[`Group`](@ref) with one child per `o`/`g` object that has geometry, named
after the object. Faces become [`Mesh`](@ref) children with the geometry
[`load_obj`](@ref) builds for them (one mesh per `usemtl` material of the
object), `l` polylines become [`LineSegments`](@ref) and `p` points become
[`PointsObject`](@ref)s. Materials come from the `mtllib` libraries as in
[`load_obj_groups`](@ref). As with `OBJLoader` given those libraries through
`setMaterials`, a file with a library gives every mesh its library material (a
default `MeshPhongMaterial` for a name the library lacks or for faces before
any `usemtl`), lines a `LineBasicMaterial` and points a `PointsMaterial` (size
10, `size_attenuation=false`) that copy its colour and opacity, and vertex
colours are not used. Without a library, as with `OBJLoader` alone, meshes get a
`MeshPhongMaterial` with `vertex_colors` set when the file has vertex colours,
lines a default `LineBasicMaterial`, and points a `PointsMaterial` of size 1
(`size_attenuation=false`) coloured by their vertex colours. A file with
vertices but no faces, lines or points loads as one unnamed point cloud.

Unlike `OBJLoader`, which draws the vertices of a polyline `l a b c` pairwise,
a polyline becomes the segments `a-b` and `b-c`, and the faces, lines and points
of one object become separate children instead of one object of the last kind.
An object whose faces use several materials becomes one mesh per material,
where `OBJLoader` builds one mesh with geometry groups and a material array:
Diff3D's renderers and exporters draw a mesh with a single material (a
material vector is rejected), so the split is what keeps each material.
Smoothing groups (`s`) are ignored.

`missing_textures` and `missing_texture_report` apply to the libraries'
texture maps as in [`load_mtl`](@ref): with `missing_textures=:skip` a map
whose file does not exist is left empty and recorded in the report vector.
"""
function load_obj_scene(path::String; missing_textures=:error,
                        missing_texture_report::Union{Nothing,Vector{MissingTexture}}=nothing)
    missing = _missing_textures_context(missing_textures, missing_texture_report)
    rec = _OBJSceneRecords()
    geo, face_mtl, materials = _obj_load(path, true, rec, missing)
    root = Group(name="")
    nobj = length(rec.object_names)
    has_colors = has_attribute(geo, :color)
    # OBJLoader.js parse with setMaterials(library): MaterialCreator.create
    # returns a material for every name (a default MeshPhongMaterial for one
    # the library lacks), so OBJLoader's own defaults and its vertexColors
    # flag apply only when there is no library.
    has_lib = !isempty(materials)
    # MaterialCreator.create of a name the library lacks: a MeshPhongMaterial
    # named after it (MTLLoader createMaterial_); OBJLoader's own defaults take
    # the usemtl name (`material.name = sourceMaterial.name`).
    library_material(mtl) = get(() -> MeshPhongMaterial(name=mtl), materials, mtl)
    nothing_emitted = geo.n_faces == 0 && isempty(rec.line_vertices) &&
                      isempty(rec.point_vertices)
    if nothing_emitted
        # OBJLoader.js parse: a single object without geometry is an unnamed
        # point cloud with a default material.
        nobj == 1 && length(rec.verts) >= 3 &&
            add!(root, _obj_points_object(rec, collect(1:(length(rec.verts) ÷ 3)),
                                          nothing, ""))
        return root
    end
    tri_buckets = _obj_buckets(rec.face_object, face_mtl, nobj)
    seg_buckets = _obj_buckets(rec.line_object, rec.line_material, nobj)
    pt_buckets = _obj_buckets(rec.point_object, rec.point_material, nobj)
    for k in 1:nobj
        name = rec.object_names[k]
        # One child per material of the object, in first-use order.
        for (mtl, tris) in tri_buckets[k]
            material = has_lib ? library_material(mtl) :
                       MeshPhongMaterial(vertex_colors=has_colors, name=mtl)
            add!(root, Mesh(_obj_triangle_subset(geo, tris), material; name=name))
        end
        for (mtl, segs) in seg_buckets[k]
            sel = Vector{Int}(undef, 2 * length(segs))
            for (j, s) in enumerate(segs)
                sel[2j - 1] = rec.line_vertices[2s - 1]
                sel[2j] = rec.line_vertices[2s]
            end
            # OBJLoader.js: a LineBasicMaterial given the library material's
            # Material properties (Material.prototype.copy) and colour.
            line_mat = if has_lib
                lib = library_material(mtl)
                _with_material_state(
                    LineBasicMaterial(color=lib.color, opacity=lib.opacity,
                                      depth_test=lib.depth_test, depth_write=lib.depth_write),
                    material_state(lib))
            else
                LineBasicMaterial(name=mtl)
            end
            add!(root, LineSegments(_obj_vertex_subset(rec.verts, sel), line_mat; name=name))
        end
        for (mtl, pts) in pt_buckets[k]
            sel = rec.point_vertices[pts]
            add!(root, _obj_points_object(rec, sel, has_lib ? library_material(mtl) : nothing,
                                          name, mtl))
        end
    end
    return root
end

# Items (triangles, segments or points) of each object, grouped by material
# in first-use order: buckets[object] = [(material, item indices), ...].
function _obj_buckets(objects::Vector{Int}, mtls::Vector{String}, nobj::Int)
    buckets = [Tuple{String,Vector{Int}}[] for _ in 1:nobj]
    slot = Dict{Tuple{Int,String},Int}()
    for i in eachindex(objects)
        k = objects[i]
        j = get(slot, (k, mtls[i]), 0)
        if j == 0
            push!(buckets[k], (mtls[i], Int[]))
            j = slot[(k, mtls[i])] = length(buckets[k])
        end
        push!(buckets[k][j][2], i)
    end
    return buckets
end

# Positions of the given file vertices, one geometry vertex each.
function _obj_vertex_subset(verts::Vector{Float64}, sel::Vector{Int})
    pos = Vector{Float64}(undef, 3 * length(sel))
    @inbounds for (k, v) in enumerate(sel)
        pos[3k - 2] = verts[3v - 2]; pos[3k - 1] = verts[3v - 1]; pos[3k] = verts[3v]
    end
    return BufferGeometry(pos, Float64[], Float64[], Int[], length(sel), 0)
end

# `lib` is the library material, or nothing for OBJLoader's default material.
function _obj_points_object(rec, sel::Vector{Int}, lib, name::String, mtl::String="")
    g = _obj_vertex_subset(rec.verts, sel)
    if lib === nothing
        # OBJLoader.js: PointsMaterial({size: 1, sizeAttenuation: false}) with
        # vertexColors when the points have colours.
        colored = !isempty(rec.colors) && all(v -> !isnan(rec.colors[3v - 2]), sel)
        colored && set_attribute!(g, :color, _obj_vertex_subset(rec.colors, sel).positions, 3)
        mat = PointsMaterial(size=1.0, size_attenuation=false, name=mtl)
    else
        # OBJLoader.js: PointsMaterial({size: 10, sizeAttenuation: false}) given
        # the library material's Material properties, colour and map; its
        # vertexColors stays off, so vertex colours are not attached.
        mat = _with_material_state(
            PointsMaterial(color=lib.color, size=10.0, size_attenuation=false,
                           opacity=lib.opacity, transparent=lib.transparent,
                           map=lib.map, alpha_test=lib.alpha_test,
                           depth_test=lib.depth_test, depth_write=lib.depth_write),
            material_state(lib))
    end
    return PointsObject(g, mat; name=name)
end

# The triangles `sel` of a load_obj geometry (whose corners are unshared).
function _obj_triangle_subset(geo::BufferGeometry, sel::Vector{Int})
    order = Int[]
    sizehint!(order, 3 * length(sel))
    for t in sel
        push!(order, 3t - 2, 3t - 1, 3t)
    end
    corners = [geo.indices[c] for c in order]
    out = BufferGeometry(_ply_expand_by_index(geo.positions, 3, corners),
                         _ply_expand_by_index(geo.normals, 3, corners),
                         isempty(geo.uvs) ? Float64[] : _ply_expand_by_index(geo.uvs, 2, corners),
                         collect(1:length(corners)), length(corners), length(sel))
    for (name, attr) in geo.attributes
        set_attribute!(out, name, _ply_expand_by_index(attr.data, attr.item_size, corners),
                       attr.item_size)
    end
    return out
end

# ========================== Minimal JSON parser ==========================
# RFC 8259 JSON with ECMAScript JSON.parse results: numbers are Float64
# (correctly rounded, underflow to ±0), objects are Dict{String,Any} keeping the
# last duplicate key, arrays are Vector{Any}, null is `nothing`. Unlike
# JSON.parse, numbers that round to ±Inf and unpaired \u surrogates (which
# UTF-8 cannot hold) are errors. Containers are tracked on an explicit stack,
# so nesting depth is limited only by memory.

mutable struct _JSONByteParser{B<:AbstractVector{UInt8}}
    s::B
    i::Int
end

_json_parse(s::String) = _json_parse(codeunits(s))

function _json_parse(bytes::AbstractVector{UInt8})
    Base.require_one_based_indexing(bytes)
    p = _JSONByteParser(bytes, 1)
    _jsonb_ws(p)
    p.i <= length(p.s) || error("empty JSON input")
    v = _jsonb_value(p)
    _jsonb_ws(p)
    p.i > length(p.s) || error("unexpected trailing JSON content")
    return v
end

@inline function _jsonb_ws(p)
    n = length(p.s)
    while p.i <= n
        c = p.s[p.i]
        (c == 0x20 || c == 0x09 || c == 0x0a || c == 0x0d) || break
        p.i += 1
    end
end

function _jsonb_current(p, context::String)
    p.i <= length(p.s) || error("unexpected end of JSON $context")
    return p.s[p.i]
end

function _jsonb_literal(p, literal::String, value)
    n = length(p.s)
    last = p.i + ncodeunits(literal) - 1
    last <= n || error("invalid JSON literal at byte $(p.i)")
    @inbounds for j in 1:ncodeunits(literal)
        p.s[p.i + j - 1] == codeunit(literal, j) ||
            error("invalid JSON literal at byte $(p.i)")
    end
    p.i = last + 1
    return value
end

# Read `"key" :` of an object entry, leaving `p` at the entry's value.
function _jsonb_key(p)
    _jsonb_ws(p)
    _jsonb_current(p, "object key") == UInt8('"') ||
        error("JSON object key must be a string")
    key = _jsonb_string(p)
    _jsonb_ws(p)
    _jsonb_current(p, "object entry") == UInt8(':') ||
        error("JSON object entry is missing ':'")
    p.i += 1
    return key
end

# Parse one value. Open arrays and objects wait on `stack`; each open object
# has the key of the value being parsed for it on `keys`.
function _jsonb_value(p)
    stack = Any[]
    keys = String[]
    while true
        _jsonb_ws(p)
        c = _jsonb_current(p, "value")
        if c == UInt8('{')
            p.i += 1
            _jsonb_ws(p)
            if _jsonb_current(p, "object") != UInt8('}')
                push!(stack, Dict{String,Any}())
                push!(keys, _jsonb_key(p))
                continue
            end
            p.i += 1
            v = Dict{String,Any}()
        elseif c == UInt8('[')
            p.i += 1
            _jsonb_ws(p)
            if _jsonb_current(p, "array") != UInt8(']')
                push!(stack, Any[])
                continue
            end
            p.i += 1
            v = Any[]
        elseif c == UInt8('"')
            v = _jsonb_string(p)
        elseif c == UInt8('t')
            v = _jsonb_literal(p, "true", true)
        elseif c == UInt8('f')
            v = _jsonb_literal(p, "false", false)
        elseif c == UInt8('n')
            v = _jsonb_literal(p, "null", nothing)
        else
            v = _jsonb_number(p)
        end
        # Give `v` to the innermost open container; a closing bracket makes
        # that container the next value to hand outwards.
        while true
            isempty(stack) && return v
            top = stack[end]
            _jsonb_ws(p)
            if top isa Dict{String,Any}
                top[pop!(keys)] = v
                c = _jsonb_current(p, "object entry")
                if c == UInt8(',')
                    p.i += 1
                    push!(keys, _jsonb_key(p))
                    break
                elseif c == UInt8('}')
                    p.i += 1
                    v = pop!(stack)
                else
                    error("JSON object entry must end with ',' or '}'")
                end
            else
                push!(top::Vector{Any}, v)
                c = _jsonb_current(p, "array entry")
                if c == UInt8(',')
                    p.i += 1
                    break
                elseif c == UInt8(']')
                    p.i += 1
                    v = pop!(stack)
                else
                    error("JSON array entry must end with ',' or ']'")
                end
            end
        end
    end
end

function _jsonb_hex_value(c::UInt8)
    UInt8('0') <= c <= UInt8('9') && return Int(c - UInt8('0'))
    UInt8('a') <= c <= UInt8('f') && return Int(c - UInt8('a')) + 10
    UInt8('A') <= c <= UInt8('F') && return Int(c - UInt8('A')) + 10
    error("invalid JSON unicode escape")
end

function _jsonb_hex4!(p)
    n = length(p.s)
    p.i + 3 <= n || error("incomplete JSON unicode escape")
    v = 0
    for _ in 1:4
        v = (v << 4) | _jsonb_hex_value(p.s[p.i])
        p.i += 1
    end
    return v
end

function _jsonb_utf8_string(bytes::Vector{UInt8})
    s = String(bytes)
    isvalid(s) || error("invalid UTF-8 in JSON string")
    return s
end

function _jsonb_string(p)
    s = p.s
    n = length(s)
    start = p.i + 1
    i = start
    # Fast path: no escapes, so the string is the bytes up to the closing quote.
    @inbounds while i <= n
        c = s[i]
        if c == UInt8('"')
            p.i = i + 1
            return _jsonb_utf8_string(s[start:(i - 1)])
        end
        c == UInt8('\\') && break
        c >= 0x20 || error("JSON string contains an unescaped control character")
        i += 1
    end
    i <= n || error("unterminated JSON string")
    io = IOBuffer()
    write(io, @view s[start:(i - 1)])
    p.i = i
    while p.i <= n
        c = s[p.i]
        if c == UInt8('"')
            p.i += 1
            return _jsonb_utf8_string(take!(io))
        elseif c == UInt8('\\')
            p.i += 1
            p.i <= n || error("unterminated JSON escape")
            e = s[p.i]
            if e == UInt8('u')
                p.i += 1
                cp = _jsonb_hex4!(p)
                if 0xD800 <= cp <= 0xDBFF
                    (p.i + 1 <= n && s[p.i] == UInt8('\\') && s[p.i + 1] == UInt8('u')) ||
                        error("JSON unicode high surrogate without low surrogate")
                    p.i += 2
                    lo = _jsonb_hex4!(p)
                    0xDC00 <= lo <= 0xDFFF ||
                        error("JSON unicode high surrogate without low surrogate")
                    cp = 0x10000 + ((cp - 0xD800) << 10) + (lo - 0xDC00)
                elseif 0xDC00 <= cp <= 0xDFFF
                    error("JSON unicode low surrogate without high surrogate")
                end
                print(io, Char(cp))
                continue
            elseif e == UInt8('"')
                write(io, UInt8('"'))
            elseif e == UInt8('\\')
                write(io, UInt8('\\'))
            elseif e == UInt8('/')
                write(io, UInt8('/'))
            elseif e == UInt8('b')
                write(io, UInt8('\b'))
            elseif e == UInt8('f')
                write(io, UInt8('\f'))
            elseif e == UInt8('n')
                write(io, UInt8('\n'))
            elseif e == UInt8('r')
                write(io, UInt8('\r'))
            elseif e == UInt8('t')
                write(io, UInt8('\t'))
            else
                error("unsupported JSON escape: \\$(Char(e))")
            end
            p.i += 1
        else
            c >= 0x20 || error("JSON string contains an unescaped control character")
            write(io, c)
            p.i += 1
        end
    end
    error("unterminated JSON string")
end

@inline _jsonb_digit(c::UInt8) = UInt8('0') <= c <= UInt8('9')

@inline _jsonb_number_char(c::UInt8) =
    _jsonb_digit(c) || c == UInt8('-') || c == UInt8('+') || c == UInt8('.') ||
    c == UInt8('e') || c == UInt8('E')

# Name the number-like text at `start` (at most 40 bytes) in the error.
@noinline function _jsonb_bad_number(s, start::Int)
    stop = start
    while stop <= length(s) && stop - start < 40 && _jsonb_number_char(s[stop])
        stop += 1
    end
    stop == start && error("invalid JSON value at byte $start")
    error("invalid JSON number $(String(s[start:(stop - 1)])) at byte $start")
end

# Powers of ten that Float64 holds exactly (5^22 < 2^53).
const _JSON_POW10 = (1e0, 1e1, 1e2, 1e3, 1e4, 1e5, 1e6, 1e7, 1e8, 1e9, 1e10, 1e11,
                     1e12, 1e13, 1e14, 1e15, 1e16, 1e17, 1e18, 1e19, 1e20, 1e21, 1e22)

function _jsonb_number(p)
    s = p.s
    n = length(s)
    start = p.i
    i = start
    negative = i <= n && s[i] == UInt8('-')
    negative && (i += 1)
    i <= n || _jsonb_bad_number(s, start)
    # The value is m * 10^scale with m holding at most 19 significant digits
    # (m < 10^19 < 2^64); `dropped` marks nonzero digits beyond the 19th.
    m = UInt64(0)
    ndigits = 0
    scale = 0
    dropped = false
    c = s[i]
    if c == UInt8('0')
        i += 1
    elseif UInt8('1') <= c <= UInt8('9')
        while i <= n && _jsonb_digit(s[i])
            if ndigits < 19
                m = 10m + (s[i] - UInt8('0'))
                ndigits += 1
            else
                scale += 1
                dropped |= s[i] != UInt8('0')
            end
            i += 1
        end
    else
        _jsonb_bad_number(s, start)
    end
    if i <= n && s[i] == UInt8('.')
        i += 1
        frac_start = i
        while i <= n && _jsonb_digit(s[i])
            d = s[i] - UInt8('0')
            if m == 0 && d == 0
                scale -= 1
            elseif ndigits < 19
                m = 10m + d
                ndigits += 1
                scale -= 1
            else
                dropped |= d != 0
            end
            i += 1
        end
        i > frac_start || _jsonb_bad_number(s, start)
    end
    if i <= n && (s[i] == UInt8('e') || s[i] == UInt8('E'))
        i += 1
        exp_negative = i <= n && s[i] == UInt8('-')
        (i <= n && (s[i] == UInt8('+') || s[i] == UInt8('-'))) && (i += 1)
        exp_start = i
        e = 0
        while i <= n && _jsonb_digit(s[i])
            # Saturate far beyond the Float64 range so huge exponents cannot overflow.
            e = min(10e + Int(s[i] - UInt8('0')), 1_000_000)
            i += 1
        end
        i > exp_start || _jsonb_bad_number(s, start)
        scale += exp_negative ? -e : e
    end
    # JSON.parse rejects "01", "1.2.3" and "1-2": the number must end here.
    i <= n && _jsonb_number_char(s[i]) && _jsonb_bad_number(s, start)
    p.i = i
    # Clinger's fast path: m and 10^|scale| are exact, so one IEEE multiply
    # or divide gives the correctly rounded value.
    if !dropped && m <= UInt64(1) << 53 && -22 <= scale <= 22
        x = Float64(m)
        x = scale >= 0 ? x * _JSON_POW10[scale + 1] : x / _JSON_POW10[1 - scale]
        return negative ? -x : x
    end
    raw = String(s[start:(i - 1)])
    value = tryparse(Float64, raw)
    if value === nothing
        # tryparse returns nothing only when the correctly rounded value is
        # ±0 (underflow, which JSON.parse returns) or ±Inf (overflow).
        abs(parse(BigFloat, raw)) < 1 || error("JSON number $raw must be finite")
        value = negative ? -0.0 : 0.0
    end
    isfinite(value) || error("JSON number $raw must be finite")
    return value
end

# ========================== FontLoader / typeface JSON ==========================

"""One parsed command from a three.js typeface glyph outline."""
struct FontCommand
    kind::Symbol
    points::Vector{Vec2{Float64}}
end

"""Typeface glyph metadata and parsed outline commands."""
struct FontGlyph
    char::String
    advance_width::Float64
    x_min::Float64
    x_max::Float64
    outline::String
    commands::Vector{FontCommand}
end

"""
Decoded three.js typeface JSON font data.

`line_height` is the line advance in font units used for `\\n` in text,
`boundingBox.yMax - boundingBox.yMin + underlineThickness` as in three.js
`Font.generateShapes`; it is `NaN` when the JSON lacks those fields.
"""
struct FontData
    family_name::String
    resolution::Float64
    ascender::Float64
    descender::Float64
    glyphs::Dict{String,FontGlyph}
    kernings::Dict{Tuple{String,String},Float64}
    line_height::Float64
end

FontData(family_name, resolution, ascender, descender, glyphs) =
    FontData(String(family_name), Float64(resolution), Float64(ascender),
             Float64(descender), glyphs, Dict{Tuple{String,String},Float64}(), NaN)

FontData(family_name, resolution, ascender, descender, glyphs, kernings) =
    FontData(String(family_name), Float64(resolution), Float64(ascender),
             Float64(descender), glyphs, kernings, NaN)

_font_float(d::AbstractDict, key::String, default::Real=0.0) =
    haskey(d, key) && d[key] !== nothing ? Float64(d[key]) : Float64(default)

function _font_outline_parse_float(tok, char::String, cmd::String, field::String)
    value = tryparse(Float64, String(tok))
    value === nothing &&
        error("font glyph $char outline command $cmd $field must be a number")
    isfinite(value) ||
        error("font glyph $char outline command $cmd $field must be finite")
    return value
end

function _font_parse_outline(outline::AbstractString, char::String)
    tokens = split(strip(String(outline)))
    commands = FontCommand[]
    i = 1
    function need(n::Int, cmd)
        i + n - 1 <= length(tokens) || error("font glyph command $cmd is missing coordinates")
    end
    while i <= length(tokens)
        cmd = lowercase(String(tokens[i]))
        i += 1
        if cmd == "m" || cmd == "l"
            need(2, cmd)
            x = _font_outline_parse_float(tokens[i], char, cmd, "x")
            y = _font_outline_parse_float(tokens[i + 1], char, cmd, "y")
            i += 2
            push!(commands, FontCommand(cmd == "m" ? :move : :line,
                                        [Vec2(x, y)]))
        elseif cmd == "q"
            need(4, cmd)
            # Typeface outlines store the endpoint before the control points.
            p = Vec2(_font_outline_parse_float(tokens[i], char, cmd, "x"),
                     _font_outline_parse_float(tokens[i + 1], char, cmd, "y"))
            c = Vec2(_font_outline_parse_float(tokens[i + 2], char, cmd, "control x"),
                     _font_outline_parse_float(tokens[i + 3], char, cmd, "control y"))
            i += 4
            push!(commands, FontCommand(:quadratic, [c, p]))
        elseif cmd == "z"
            # Contour close from three.js TTFLoader output; FontLoader.js
            # createPath has no case for it and ignores it.
            continue
        elseif cmd == "b"
            need(6, cmd)
            p = Vec2(_font_outline_parse_float(tokens[i], char, cmd, "x"),
                     _font_outline_parse_float(tokens[i + 1], char, cmd, "y"))
            c1 = Vec2(_font_outline_parse_float(tokens[i + 2], char, cmd, "control 1 x"),
                      _font_outline_parse_float(tokens[i + 3], char, cmd, "control 1 y"))
            c2 = Vec2(_font_outline_parse_float(tokens[i + 4], char, cmd, "control 2 x"),
                      _font_outline_parse_float(tokens[i + 5], char, cmd, "control 2 y"))
            i += 6
            push!(commands, FontCommand(:bezier, [c1, c2, p]))
        else
            error("unsupported font glyph outline command $cmd")
        end
    end
    return commands
end

function _font_glyph(char::String, raw)
    raw isa AbstractDict || error("font glyph $char must be a JSON object")
    outline = String(get(raw, "o", ""))
    return FontGlyph(char,
                     _font_float(raw, "ha", _font_float(raw, "x_max", 0.0)),
                     _font_float(raw, "x_min", 0.0),
                     _font_float(raw, "x_max", 0.0),
                     outline,
                     _font_parse_outline(outline, char))
end

function _font_kerning_amount(raw, context::AbstractString)
    amount = Float64(raw)
    isfinite(amount) || error("font kerning $context must be finite")
    return amount
end

function _font_kerning_pair(raw::AbstractString)
    key = strip(String(raw))
    chars = collect(key)
    if length(chars) == 2
        return string(chars[1]), string(chars[2])
    end
    parts = split(key, r"[\s,]+", keepempty=false)
    length(parts) == 2 && return String(parts[1]), String(parts[2])
    error("font kerning key $(repr(key)) must name two glyphs")
end

function _font_kernings(raw)
    out = Dict{Tuple{String,String},Float64}()
    raw === nothing && return out
    raw isa AbstractDict || error("font kernings must be a JSON object")
    for (left_raw, value) in raw
        left = String(left_raw)
        if value isa AbstractDict
            for (right_raw, amount_raw) in value
                right = String(right_raw)
                out[(left, right)] =
                    _font_kerning_amount(amount_raw, "$(repr(left)) $(repr(right))")
            end
        else
            left_key, right_key = _font_kerning_pair(left)
            out[(left_key, right_key)] =
                _font_kerning_amount(value, repr(left))
        end
    end
    return out
end

function _font_data(raw)
    raw isa AbstractDict || error("font JSON root must be an object")
    haskey(raw, "glyphs") || error("font JSON is missing glyphs")
    glyph_defs = raw["glyphs"]
    glyph_defs isa AbstractDict || error("font glyphs must be an object")
    glyphs = Dict{String,FontGlyph}()
    for (char, glyph_raw) in glyph_defs
        glyphs[String(char)] = _font_glyph(String(char), glyph_raw)
    end
    resolution = _font_float(raw, "resolution", 1000.0)
    resolution > 0 || error("font resolution must be positive")
    return FontData(String(get(raw, "familyName", "")),
                    resolution,
                    _font_float(raw, "ascender", 0.0),
                    _font_float(raw, "descender", 0.0),
                    glyphs,
                    _font_kernings(get(raw, "kernings", get(raw, "kerning", nothing))),
                    _font_line_height(raw))
end

_font_json_number(value) = value isa Real && !(value isa Bool)

# three.js FontLoader.js createPaths: line_height = (boundingBox.yMax -
# boundingBox.yMin + underlineThickness) * scale. NaN when the JSON lacks them.
function _font_line_height(raw::AbstractDict)
    box = get(raw, "boundingBox", nothing)
    thickness = get(raw, "underlineThickness", nothing)
    (box isa AbstractDict && _font_json_number(thickness)) || return NaN
    y_max = get(box, "yMax", nothing)
    y_min = get(box, "yMin", nothing)
    (_font_json_number(y_max) && _font_json_number(y_min)) || return NaN
    height = Float64(y_max) - Float64(y_min) + Float64(thickness)
    isfinite(height) || error("font line height must be finite")
    return height
end

# A leading UTF-8 byte-order mark is skipped, as the browser decoder three.js
# reads the file through does; the JSON parser itself stays strict.
"""Load a three.js typeface JSON font."""
load_font(path::String) = _font_data(_json_parse(_strip_utf8_bom(read(path, String))))

"""Alias for [`load_font`](@ref), matching three.js `FontLoader` naming."""
FontLoader(path::String) = load_font(path)

"""Return the typeface kerning adjustment from `left` to `right`, in font units."""
font_kerning(font::FontData, left::AbstractString, right::AbstractString) =
    get(font.kernings, (String(left), String(right)), 0.0)

function _font_quadratic(p0::Vec2, c::Vec2, p1::Vec2, t::Float64)
    u = 1.0 - t
    return p0 * (u * u) + c * (2.0 * u * t) + p1 * (t * t)
end

function _font_bezier(p0::Vec2, c1::Vec2, c2::Vec2, p1::Vec2, t::Float64)
    u = 1.0 - t
    return p0 * (u * u * u) + c1 * (3.0 * u * u * t) +
           c2 * (3.0 * u * t * t) + p1 * (t * t * t)
end

function _font_push_scaled!(shape::Vector{Vec2{Float64}}, p::Vec2, scale::Float64,
                            offset_x::Float64, offset_y::Float64)
    push!(shape, Vec2(offset_x + p.x * scale, offset_y + p.y * scale))
end

function _font_scale(font::FontData, size::Real)
    scale = Float64(size) / font.resolution
    isfinite(scale) && scale >= 0.0 ||
        throw(ArgumentError("font size must be finite and non-negative"))
    return scale
end

function _font_curve_segments(curve_segments::Integer)
    curve_segments > 0 || throw(ArgumentError("curve_segments must be positive"))
    curve_segments <= _GEOMETRY_MAX_SUBDIVISIONS ||
        throw(ArgumentError("curve_segments is too large"))
    return Int(curve_segments)
end

function _font_glyph_loops(glyph::FontGlyph, segments::Int, scale::Float64,
                           xoff::Float64, yoff::Float64)
    shapes = Vector{Vec2{Float64}}[]
    current = Vec2(0.0, 0.0)
    active = Vec2{Float64}[]
    for cmd in glyph.commands
        if cmd.kind === :move
            length(active) >= 2 && push!(shapes, active)
            active = Vec2{Float64}[]
            current = cmd.points[1]
            _font_push_scaled!(active, current, scale, xoff, yoff)
        elseif cmd.kind === :line
            current = cmd.points[1]
            _font_push_scaled!(active, current, scale, xoff, yoff)
        elseif cmd.kind === :quadratic
            start = current
            control, stop = cmd.points
            for step in 1:segments
                p = _font_quadratic(start, control, stop, step / Float64(segments))
                _font_push_scaled!(active, p, scale, xoff, yoff)
            end
            current = stop
        elseif cmd.kind === :bezier
            start = current
            c1, c2, stop = cmd.points
            for step in 1:segments
                p = _font_bezier(start, c1, c2, stop, step / Float64(segments))
                _font_push_scaled!(active, p, scale, xoff, yoff)
            end
            current = stop
        else
            error("unsupported font command $(cmd.kind)")
        end
    end
    length(active) >= 2 && push!(shapes, active)
    return shapes
end

"""
    font_glyph_shapes(font, char; size=1.0, curve_segments=8, offset_x=0.0)

Flatten one glyph outline from a loaded typeface JSON font into one or more
point loops suitable for `ShapeGeometry` when the glyph outline is simple.
Quadratic (`q`) and cubic (`b`) commands are subdivided into `curve_segments`
line segments.
"""
function font_glyph_shapes(font::FontData, char::AbstractString;
                           size::Real=1.0, curve_segments::Integer=8,
                           offset_x::Real=0.0)
    haskey(font.glyphs, String(char)) || error("font has no glyph for $(repr(String(char)))")
    segments = _font_curve_segments(curve_segments)
    scale = _font_scale(font, size)
    xoff = Float64(offset_x)
    isfinite(xoff) || throw(ArgumentError("offset_x must be finite"))
    return _font_glyph_loops(font.glyphs[String(char)], segments, scale, xoff, 0.0)
end

# Lay out `text` like three.js Font.generateShapes (FontLoader.js createPaths
# and createPath): `\n` returns to x = 0 one line height lower, a character
# without a glyph is drawn with the `?` glyph, and each glyph advances by its
# `ha`. Characters with neither glyph are skipped. Kerning pairs from the JSON
# are applied between consecutive drawn glyphs. Calls `emit(glyph, x, y)` per
# glyph with its pen position.
function _font_layout(emit, font::FontData, text::AbstractString, scale::Float64)
    cursor_x = 0.0
    cursor_y = 0.0
    previous_key = nothing
    for ch in text
        if ch == '\n'
            isfinite(font.line_height) ||
                error("font JSON lacks boundingBox and underlineThickness, " *
                      "which define the line height for line breaks")
            cursor_x = 0.0
            cursor_y -= font.line_height * scale
            previous_key = nothing
            continue
        end
        key = string(ch)
        glyph = get(font.glyphs, key, nothing)
        if glyph === nothing
            key = "?"
            glyph = get(font.glyphs, key, nothing)
        end
        if glyph === nothing
            previous_key = nothing
            continue
        end
        previous_key !== nothing &&
            (cursor_x += font_kerning(font, previous_key, key) * scale)
        emit(glyph, cursor_x, cursor_y)
        cursor_x += glyph.advance_width * scale
        previous_key = key
    end
    return nothing
end

"""
    font_text_shapes(font, text; size=1.0, curve_segments=8)

Flatten the glyph outlines for `text` into point loops, laid out as three.js
`Font.generateShapes` does: each glyph advances by its `ha` metric plus any
kerning pair adjustment parsed from the typeface JSON, `\\n` starts a new line
`font.line_height` lower, and a character missing from the font is drawn with
its `?` glyph (or skipped when the font has none).
"""
function font_text_shapes(font::FontData, text::AbstractString;
                          size::Real=1.0, curve_segments::Integer=8)
    shapes = Vector{Vec2{Float64}}[]
    segments = _font_curve_segments(curve_segments)
    scale = _font_scale(font, size)
    _font_layout(font, text, scale) do glyph, x, y
        append!(shapes, _font_glyph_loops(glyph, segments, scale, x, y))
    end
    return shapes
end

function _font_loop_points(shape::Vector{Vec2{Float64}})
    points = Vec2{Float64}[]
    for p in shape
        if isempty(points) || hypot(points[end].x - p.x, points[end].y - p.y) > 1e-9
            push!(points, p)
        end
    end
    if length(points) > 1 && hypot(points[1].x - points[end].x,
                                   points[1].y - points[end].y) <= 1e-9
        pop!(points)
    end
    return points
end

function _font_polygon_area_big(shape::Vector{Vec2{Float64}})
    # A Float64 product spans roughly 2^(-2148)..2^2048. The extra margin
    # covers cancellation across every polygon size admitted by the geometry
    # buffer limits, so this exceptional path preserves the final Float64 sign
    # and magnitude instead of returning NaN after overflowing edge products.
    return setprecision(BigFloat, 4352) do
        area = BigFloat(0)
        n = length(shape)
        for i in 1:n
            a = shape[i]
            b = shape[i == n ? 1 : i + 1]
            area += BigFloat(a.x) * BigFloat(b.y) -
                    BigFloat(b.x) * BigFloat(a.y)
        end
        Float64(area / 2)
    end
end

function _font_polygon_area(shape::Vector{Vec2{Float64}})
    area = _float_zero_representation(Float64)
    n = length(shape)
    for i in 1:n
        a = shape[i]
        b = shape[i == n ? 1 : i + 1]
        edge_area = _float_product_difference(
            a.x, b.y, b.x, a.y)
        isfinite(edge_area) ||
            return _font_polygon_area_big(shape)
        area = _float_representation_add(
            area, _float_value_representation(edge_area))
    end
    area.nonzero || return 0.0
    return ldexp(area.mantissa, area.exponent - 1)
end

function _font_orient_loop(shape::Vector{Vec2{Float64}}, ccw::Bool)
    area = _font_polygon_area(shape)
    if (area >= 0.0) == ccw
        return copy(shape)
    end
    return reverse(copy(shape))
end

_font_same_point(a::Vec2{Float64}, b::Vec2{Float64}) =
    hypot(a.x - b.x, a.y - b.y) <= 1e-9

function _font_point_in_loop(p::Vec2{Float64}, loop::Vector{Vec2{Float64}})
    inside = false
    n = length(loop)
    j = n
    for i in 1:n
        a = loop[i]
        b = loop[j]
        if ((a.y > p.y) != (b.y > p.y))
            y_span = _float_difference_representation(a.y, b.y)
            y_offset = _float_difference_representation(a.y, p.y)
            t = _float_representation_ratio(
                y_offset, y_span)
            x = _stable_lerp(a.x, b.x, t)
            x > p.x && (inside = !inside)
        end
        j = i
    end
    return inside
end

const _FontFillGroup = NamedTuple{(:outer, :holes),
                                  Tuple{Vector{Vec2{Float64}},Vector{Vector{Vec2{Float64}}}}}

# A point strictly inside a simple loop: the bounding-box center when it is
# inside, otherwise the midpoint of the first two crossings of a horizontal
# ray through it (three.js ShapePath.js getInteriorPoint).
function _font_interior_point(loop::Vector{Vec2{Float64}}, bbox::NTuple{4,Float64})
    center = Vec2((bbox[1] + bbox[3]) / 2, (bbox[2] + bbox[4]) / 2)
    _font_point_in_loop(center, loop) && return center
    y = center.y
    first_x = Inf
    second_x = Inf
    n = length(loop)
    for i in 1:n
        a = loop[i]
        b = loop[i == n ? 1 : i + 1]
        (a.y > y) != (b.y > y) || continue
        x = a.x + (y - a.y) * (b.x - a.x) / (b.y - a.y)
        if x < first_x
            second_x = first_x
            first_x = x
        elseif x < second_x
            second_x = x
        end
    end
    isfinite(second_x) || return center
    return Vec2((first_x + second_x) / 2, y)
end

_font_bbox_contains(outer::NTuple{4,Float64}, inner::NTuple{4,Float64}) =
    outer[1] <= inner[1] && inner[3] <= outer[3] &&
    outer[2] <= inner[2] && inner[4] <= outer[4]

_font_fill_inside(winding::Int, fill_rule::Symbol) =
    fill_rule === :evenodd ? isodd(winding) : winding != 0

# Group closed loops into filled outers and their holes under `fill_rule`, as
# three.js r186 `ShapePath.toShapes` does (src/extras/core/ShapePath.js:146-366;
# `SVGLoader.createShapes` forwards to it): loops are visited by decreasing
# area, each takes the winding of the innermost larger loop whose bounding box
# contains it and that contains its interior point, and a loop that does not
# change the fill state under the rule is dropped. Outers are returned
# counter-clockwise and holes clockwise, in input order.
function _font_fill_groups(loops::Vector{Vector{Vec2{Float64}}}, fill_rule::Symbol)
    fill_rule === :nonzero || fill_rule === :evenodd ||
        error("unsupported fill rule $(fill_rule)")
    groups = _FontFillGroup[]
    clean = Vector{Vec2{Float64}}[]
    areas = Float64[]
    for loop in loops
        points = _font_loop_points(loop)
        length(points) >= 3 || continue
        area = _font_polygon_area(points)
        abs(area) > 1e-12 || continue
        push!(clean, points)
        push!(areas, area)
    end
    isempty(clean) && return groups
    n = length(clean)
    boxes = Vector{NTuple{4,Float64}}(undef, n)
    for i in 1:n
        xmin = ymin = Inf
        xmax = ymax = -Inf
        for p in clean[i]
            xmin = min(xmin, p.x); xmax = max(xmax, p.x)
            ymin = min(ymin, p.y); ymax = max(ymax, p.y)
        end
        boxes[i] = (xmin, ymin, xmax, ymax)
    end
    # JavaScript's Array.prototype.sort is stable; keep equal areas in input order.
    order = sortperm(abs.(areas); rev=true, alg=MergeSort)
    winding = [area < 0.0 ? -1 : 1 for area in areas]
    container = zeros(Int, n)
    exclude = falses(n)
    for (position, i) in enumerate(order)
        interior = _font_interior_point(clean[i], boxes[i])
        container_winding = 0
        for back in (position - 1):-1:1
            j = order[back]
            _font_bbox_contains(boxes[j], boxes[i]) || continue
            _font_point_in_loop(interior, clean[j]) || continue
            container[i] = exclude[j] ? container[j] : j
            container_winding = winding[j]
            winding[i] += container_winding
            break
        end
        _font_fill_inside(winding[i], fill_rule) ==
            _font_fill_inside(container_winding, fill_rule) && (exclude[i] = true)
    end
    # 0: excluded, 1: outer, 2: hole. A solid inside a hole starts a new shape.
    role = zeros(Int, n)
    for i in order
        exclude[i] && continue
        role[i] = container[i] == 0 || role[container[i]] == 2 ? 1 : 2
    end
    group_of = zeros(Int, n)
    for i in 1:n
        role[i] == 1 || continue
        push!(groups, (outer=_font_orient_loop(clean[i], true),
                       holes=Vector{Vec2{Float64}}[]))
        group_of[i] = length(groups)
    end
    for i in 1:n
        role[i] == 2 || continue
        group = group_of[container[i]]
        group == 0 && continue
        push!(groups[group].holes, _font_orient_loop(clean[i], false))
    end
    return groups
end

function _font_ray_edge_intersection_x(p::Vec2{Float64}, a::Vec2{Float64},
                                       b::Vec2{Float64})
    abs(a.y - b.y) > 1e-12 || return nothing
    ymin = min(a.y, b.y)
    ymax = max(a.y, b.y)
    (p.y >= ymin && p.y < ymax) || return nothing
    t = (p.y - a.y) / (b.y - a.y)
    (t >= -1e-12 && t <= 1.0 + 1e-12) || return nothing
    x = a.x + (b.x - a.x) * t
    x > p.x + 1e-12 || return nothing
    return x
end

function _font_insert_bridge_point(poly::Vector{Vec2{Float64}},
                                   point::Vec2{Float64}, edge_index::Int)
    a = poly[edge_index]
    b = poly[edge_index == length(poly) ? 1 : edge_index + 1]
    if hypot(point.x - a.x, point.y - a.y) <= 1e-9
        return copy(poly), edge_index
    elseif hypot(point.x - b.x, point.y - b.y) <= 1e-9
        return copy(poly), edge_index == length(poly) ? 1 : edge_index + 1
    end
    out = Vec2{Float64}[]
    append!(out, poly[1:edge_index])
    push!(out, point)
    edge_index < length(poly) && append!(out, poly[edge_index + 1:end])
    return out, edge_index + 1
end

function _font_bridge_one_hole(poly::Vector{Vec2{Float64}},
                               hole::Vector{Vec2{Float64}})
    hidx = argmax([p.x for p in hole])
    hp = hole[hidx]
    best_x = Inf
    best_edge = 0
    for i in eachindex(poly)
        a = poly[i]
        b = poly[i == length(poly) ? 1 : i + 1]
        x = _font_ray_edge_intersection_x(hp, a, b)
        x === nothing && continue
        if x < best_x
            best_x = x
            best_edge = i
        end
    end
    if best_edge == 0
        best_edge = argmin([hypot(p.x - hp.x, p.y - hp.y) for p in poly])
        bridge = poly[best_edge]
    else
        bridge = Vec2(best_x, hp.y)
    end
    bridged_poly, bridge_index = _font_insert_bridge_point(poly, bridge, best_edge)
    ordered_hole = Vec2{Float64}[]
    hidx < length(hole) && append!(ordered_hole, hole[hidx + 1:end])
    hidx > 1 && append!(ordered_hole, hole[1:hidx - 1])
    out = Vec2{Float64}[]
    append!(out, bridged_poly[1:bridge_index])
    push!(out, hp)
    append!(out, ordered_hole)
    push!(out, hp)
    push!(out, bridged_poly[bridge_index])
    bridge_index < length(bridged_poly) && append!(out, bridged_poly[bridge_index + 1:end])
    return out
end

function _font_point_in_triangle(p::Vec2{Float64}, a::Vec2{Float64},
                                 b::Vec2{Float64}, c::Vec2{Float64})
    c1 = (b.x - a.x) * (p.y - a.y) - (b.y - a.y) * (p.x - a.x)
    c2 = (c.x - b.x) * (p.y - b.y) - (c.y - b.y) * (p.x - b.x)
    c3 = (a.x - c.x) * (p.y - c.y) - (a.y - c.y) * (p.x - c.x)
    return c1 >= -1e-10 && c2 >= -1e-10 && c3 >= -1e-10
end

function _font_triangulate_simple(poly::Vector{Vec2{Float64}})
    points = _font_loop_points(poly)
    length(points) >= 3 || return points, NTuple{3,Int}[]
    _font_polygon_area(points) < 0.0 && reverse!(points)
    remaining = collect(eachindex(points))
    tris = NTuple{3,Int}[]
    guard = 0
    while length(remaining) > 3 && guard < length(points)^2
        guard += 1
        clipped = false
        for pos in eachindex(remaining)
            ip = remaining[pos == 1 ? end : pos - 1]
            ic = remaining[pos]
            inext = remaining[pos == length(remaining) ? 1 : pos + 1]
            a = points[ip]
            b = points[ic]
            c = points[inext]
            cross = (b.x - a.x) * (c.y - a.y) - (b.y - a.y) * (c.x - a.x)
            cross > 1e-12 || continue
            contains = false
            for other in remaining
                (other == ip || other == ic || other == inext) && continue
                q = points[other]
                # The cheap containment test runs first; only a contained
                # vertex pays for the coincidence checks.
                _font_point_in_triangle(q, a, b, c) || continue
                (_font_same_point(q, a) || _font_same_point(q, b) ||
                 _font_same_point(q, c)) && continue
                contains = true
                break
            end
            contains && continue
            push!(tris, (ip, ic, inext))
            deleteat!(remaining, pos)
            clipped = true
            break
        end
        clipped && continue
        # Repeated collinear boundary runs can block every remaining ear even
        # though they enclose no area. Remove such a vertex before retrying.
        for pos in eachindex(remaining)
            ip = remaining[pos == 1 ? end : pos - 1]
            ic = remaining[pos]
            inext = remaining[pos == length(remaining) ? 1 : pos + 1]
            iszero(_shape_turn(points[ip], points[ic], points[inext])) || continue
            deleteat!(remaining, pos)
            clipped = true
            break
        end
        clipped && continue
        break
    end
    if length(remaining) == 3
        a, b, c = remaining
        pa, pb, pc = points[a], points[b], points[c]
        cross = (pb.x - pa.x) * (pc.y - pa.y) - (pb.y - pa.y) * (pc.x - pa.x)
        abs(cross) > 1e-12 && push!(tris, cross > 0.0 ? (a, b, c) : (a, c, b))
    end
    length(tris) > 0 || error("font glyph loop triangulation failed")
    return points, tris
end

function _font_triangulate_group(outer::Vector{Vec2{Float64}},
                                 holes::Vector{Vector{Vec2{Float64}}})
    poly = _font_orient_loop(_font_loop_points(outer), true)
    clean_holes = Vector{Vec2{Float64}}[]
    for h in holes
        loop = _font_loop_points(h)
        length(loop) >= 3 || continue
        abs(_font_polygon_area(loop)) > 1e-12 || continue
        push!(clean_holes, _font_orient_loop(loop, false))
    end
    ordered_holes = sort(clean_holes, by=h -> maximum(p.x for p in h),
                         rev=true)
    for hole in ordered_holes
        length(hole) >= 3 || continue
        poly = _font_bridge_one_hole(poly, hole)
    end
    return _font_triangulate_simple(poly)
end

function _font_text_shape_groups(font::FontData, text::AbstractString;
                                 size::Real=1.0,
                                 curve_segments::Integer=8)
    groups = _FontFillGroup[]
    segments = _font_curve_segments(curve_segments)
    scale = _font_scale(font, size)
    # Each glyph is its own ShapePath in three.js, so loops never group across glyphs.
    _font_layout(font, text, scale) do glyph, x, y
        loops = _font_glyph_loops(glyph, segments, scale, x, y)
        append!(groups, _font_fill_groups(loops, :nonzero))
    end
    return groups
end

function _font_clean_group(outer::Vector{Vec2{Float64}},
                           holes::Vector{Vector{Vec2{Float64}}})
    clean_outer = _font_loop_points(outer)
    length(clean_outer) >= 3 || return clean_outer, Vector{Vec2{Float64}}[]
    clean_outer = _font_orient_loop(clean_outer, true)
    clean_holes = Vector{Vec2{Float64}}[]
    for hole in holes
        loop = _font_loop_points(hole)
        length(loop) >= 3 || continue
        abs(_font_polygon_area(loop)) > 1e-12 || continue
        push!(clean_holes, _font_orient_loop(loop, false))
    end
    return clean_outer, clean_holes
end

function _font_shape_geometry_with_holes(outer::Vector{Vec2{Float64}},
                                         holes::Vector{Vector{Vec2{Float64}}})
    clean_outer, clean_holes = _font_clean_group(outer, holes)
    length(clean_outer) >= 3 || return BufferGeometry()
    points, tris = _font_triangulate_group(clean_outer, clean_holes)
    positions = Float64[]
    normals = Float64[]
    uvs = Float64[]
    indices = Int[]
    for p in points
        _font_push_geo_vertex!(positions, normals, uvs, p, 0.0,
                               Vec3(0.0, 0.0, 1.0))
    end
    for (a, b, c) in tris
        push!(indices, a, b, c)
    end
    return BufferGeometry(positions, normals, uvs, indices,
                          length(points), length(indices) ÷ 3)
end

function _font_push_geo_vertex!(positions::Vector{Float64}, normals::Vector{Float64},
                                uvs::Vector{Float64}, p::Vec2{Float64},
                                z::Float64, normal::Vec3{Float64})
    push!(positions, p.x, p.y, z)
    push!(normals, normal.x, normal.y, normal.z)
    push!(uvs, p.x, p.y)
    return length(positions) ÷ 3
end

function _font_push_side_quad!(positions::Vector{Float64}, normals::Vector{Float64},
                               uvs::Vector{Float64}, indices::Vector{Int},
                               a::Vec2{Float64}, b::Vec2{Float64},
                               c::Vec2{Float64}, d::Vec2{Float64},
                               za::Float64, zb::Float64)
    ux = b.x - a.x
    uy = b.y - a.y
    vx = d.x - a.x
    vy = d.y - a.y
    vz = zb - za
    normal = normalize(Vec3(uy * vz, -ux * vz, ux * vy - uy * vx))
    i1 = _font_push_geo_vertex!(positions, normals, uvs, a, za, normal)
    i2 = _font_push_geo_vertex!(positions, normals, uvs, b, za, normal)
    i3 = _font_push_geo_vertex!(positions, normals, uvs, c, zb, normal)
    i4 = _font_push_geo_vertex!(positions, normals, uvs, d, zb, normal)
    push!(indices, i1, i2, i3, i1, i3, i4)
end

function _font_push_ring_sides!(positions::Vector{Float64},
                                normals::Vector{Float64},
                                uvs::Vector{Float64},
                                indices::Vector{Int},
                                lo::Vector{Vec2{Float64}},
                                hi::Vector{Vec2{Float64}},
                                za::Float64, zb::Float64)
    n = length(lo)
    n == length(hi) || error("font bevel rings have mismatched vertex counts")
    for i in 1:n
        j = i == n ? 1 : i + 1
        _font_push_side_quad!(positions, normals, uvs, indices,
                              lo[i], lo[j], hi[j], hi[i], za, zb)
    end
end

function _font_extrude_geometry_with_holes(outer::Vector{Vec2{Float64}},
                                           holes::Vector{Vector{Vec2{Float64}}};
                                           depth::Float64)
    clean_outer, clean_holes = _font_clean_group(outer, holes)
    length(clean_outer) >= 3 || return BufferGeometry()
    depth > 0.0 || return _font_shape_geometry_with_holes(clean_outer, clean_holes)
    points, tris = _font_triangulate_group(clean_outer, clean_holes)
    positions = Float64[]
    normals = Float64[]
    uvs = Float64[]
    indices = Int[]
    front = Int[]
    back = Int[]
    for p in points
        push!(front, _font_push_geo_vertex!(positions, normals, uvs, p, 0.0,
                                            Vec3(0.0, 0.0, -1.0)))
    end
    for p in points
        push!(back, _font_push_geo_vertex!(positions, normals, uvs, p, depth,
                                           Vec3(0.0, 0.0, 1.0)))
    end
    for (a, b, c) in tris
        push!(indices, front[a], front[c], front[b])
        push!(indices, back[a], back[b], back[c])
    end
    _font_push_ring_sides!(positions, normals, uvs, indices,
                           clean_outer, clean_outer, 0.0, depth)
    for hole in clean_holes
        _font_push_ring_sides!(positions, normals, uvs, indices,
                               hole, hole, 0.0, depth)
    end
    return BufferGeometry(positions, normals, uvs, indices,
                          length(positions) ÷ 3, length(indices) ÷ 3)
end

# Bevelled extrusion of one glyph group with three.js ExtrudeGeometry's layer
# schedule (src/geometries/ExtrudeGeometry.js:380-470): `bevel_segments`
# layers rise from the original outline at z = -bevel_thickness to the outline
# grown by `bevel_size` at z = 0 along the quarter-circle profile
# (z = -thickness*cos(t*pi/2), offset = size*sin(t*pi/2)), the body spans
# z = 0..depth at the full offset, and the top mirrors the bottom up to
# z = depth + bevel_thickness. Points move along three.js `getBevelVec`.
function _font_beveled_extrude_geometry(outer::Vector{Vec2{Float64}},
                                        holes::Vector{Vector{Vec2{Float64}}};
                                        depth::Float64,
                                        bevel_size::Float64,
                                        bevel_thickness::Float64,
                                        bevel_segments::Int)
    base_outer, base_holes = _font_clean_group(outer, holes)
    length(base_outer) >= 3 || return BufferGeometry()
    if bevel_size == 0.0 && bevel_thickness == 0.0
        return depth > 0.0 ?
               _font_extrude_geometry_with_holes(base_outer, base_holes; depth=depth) :
               _font_shape_geometry_with_holes(base_outer, base_holes)
    end
    loops = vcat([base_outer], base_holes)
    # Outer loops are counter-clockwise and holes clockwise here, the reverse
    # of three.js, so swapping prev/next keeps each move pointing out of the
    # solid (as in ExtrudeGeometry's `_extrude_bevel_vectors`).
    moves = [[_extrude_bevel_vec(loop[i], loop[i == length(loop) ? 1 : i + 1],
                                 loop[i == 1 ? length(loop) : i - 1])
              for i in eachindex(loop)] for loop in loops]
    zs = Float64[]
    offsets = Float64[]
    for b in 0:(bevel_segments - 1)
        t = b / bevel_segments
        push!(zs, -bevel_thickness * cos(t * π / 2))
        push!(offsets, bevel_size * sin(t * π / 2))
    end
    push!(zs, 0.0, depth)
    push!(offsets, bevel_size, bevel_size)
    for b in (bevel_segments - 1):-1:0
        t = b / bevel_segments
        push!(zs, depth + bevel_thickness * cos(t * π / 2))
        push!(offsets, bevel_size * sin(t * π / 2))
    end

    positions = Float64[]
    normals = Float64[]
    uvs = Float64[]
    indices = Int[]
    # Both lids lie on the original outline (offset 0), so one triangulation
    # serves the bottom and the top.
    points, tris = _font_triangulate_group(base_outer, base_holes)
    bottom = Int[]
    top = Int[]
    for p in points
        push!(bottom, _font_push_geo_vertex!(positions, normals, uvs, p, zs[1],
                                             Vec3(0.0, 0.0, -1.0)))
    end
    for p in points
        push!(top, _font_push_geo_vertex!(positions, normals, uvs, p, zs[end],
                                          Vec3(0.0, 0.0, 1.0)))
    end
    for (a, b, c) in tris
        push!(indices, bottom[a], bottom[c], bottom[b])
    end
    for (a, b, c) in tris
        push!(indices, top[a], top[b], top[c])
    end
    ring(k, layer) = [loops[k][i] + moves[k][i] * offsets[layer]
                      for i in eachindex(loops[k])]
    for layer in 1:(length(zs) - 1)
        # A zero-depth body joins two identical rings; it has no side area.
        zs[layer] == zs[layer + 1] && offsets[layer] == offsets[layer + 1] && continue
        for k in eachindex(loops)
            _font_push_ring_sides!(positions, normals, uvs, indices,
                                   ring(k, layer), ring(k, layer + 1),
                                   zs[layer], zs[layer + 1])
        end
    end
    return BufferGeometry(positions, normals, uvs, indices,
                          length(positions) ÷ 3, length(indices) ÷ 3)
end

# three.js Font.generateShapes (FontLoader.js createPath): one ShapePath per
# glyph from its outline commands, scaled and offset, sorted by `to_shapes`.
function _font_glyph_shape_path(glyph::FontGlyph, scale::Float64, xoff::Float64,
                                yoff::Float64)
    sp = ShapePath()
    sx(p) = p.x * scale + xoff
    sy(p) = p.y * scale + yoff
    for cmd in glyph.commands
        pts = cmd.points
        if cmd.kind === :move
            move_to!(sp, sx(pts[1]), sy(pts[1]))
        elseif cmd.kind === :line
            line_to!(sp, sx(pts[1]), sy(pts[1]))
        elseif cmd.kind === :quadratic
            quadratic_curve_to!(sp, sx(pts[1]), sy(pts[1]), sx(pts[2]), sy(pts[2]))
        elseif cmd.kind === :bezier
            bezier_curve_to!(sp, sx(pts[1]), sy(pts[1]), sx(pts[2]), sy(pts[2]),
                             sx(pts[3]), sy(pts[3]))
        else
            error("unsupported font command $(cmd.kind)")
        end
    end
    return sp
end

# three.js `new TextGeometry(text, {font, size, depth, curveSegments, bevel...})`:
# ExtrudeGeometry of `font.generateShapes(text, size)` with Earcut.
function _font_text_geometry_earcut(font::FontData, text::AbstractString, scale::Float64,
                                    segments::Int, opt)
    shapes = Tuple{Vector{Vec2{Float64}},Vector{Vector{Vec2{Float64}}}}[]
    _font_layout(font, text, scale) do glyph, x, y
        for shape in to_shapes(_font_glyph_shape_path(glyph, scale, x, y))
            points = extract_points(shape, segments)
            push!(shapes, (points.shape, points.holes))
        end
    end
    return _extrude_threejs_geometry(shapes, opt, nothing)
end

"""
    TextGeometry(font, text; size=1.0, curve_segments=8, depth=0.0,
                 bevel_enabled=false, bevel_size=0.0,
                 bevel_thickness=bevel_size, bevel_segments=1,
                 triangulation=:ear_clip)

Build a flat or extruded `BufferGeometry` from loaded typeface JSON outlines.
Glyph contours are grouped into outer loops and holes by the nonzero rule
before triangulation. With beveling enabled the bevel follows three.js
`ExtrudeGeometry`: the lids keep the glyph outline at `z = -bevel_thickness`
and `z = depth + bevel_thickness`, and `bevel_segments` rings per side grow the
outline by up to `bevel_size` towards the body, which spans `z = 0` to `depth`.

`triangulation=:earcut` builds what three.js r186 `TextGeometry` builds with
these parameters: `ExtrudeGeometry(font.generateShapes(text, size), {depth,
curveSegments, bevelEnabled, bevelThickness, bevelSize, bevelSegments})` with
its Earcut triangulation (see [`ExtrudeGeometry`](@ref)), an unindexed
triangle list with flat normals, without draw groups. Glyph outlines become
[`ShapePath`](@ref)s sorted by [`to_shapes`](@ref), and the glyphs are laid
out as in the default mode. A zero `depth` then yields both lids and zero-area
side walls, as in three.js.

[`geometry_parameters`](@ref) of the result is the NamedTuple `(; font, text,
size, curve_segments, depth, bevel_enabled, bevel_size, bevel_thickness,
bevel_segments, triangulation)` of the arguments (three.js keeps
`{shapes, options}` from its ExtrudeGeometry base instead).
"""
function TextGeometry(font::FontData, text::AbstractString;
                      size::Real=1.0, curve_segments::Integer=8,
                      depth::Real=0.0, bevel_enabled::Bool=false,
                      bevel_size::Real=0.0,
                      bevel_thickness::Real=bevel_size,
                      bevel_segments::Integer=1,
                      triangulation::Symbol=:ear_clip)
    params = (; font, text, size, curve_segments, depth, bevel_enabled, bevel_size,
                bevel_thickness, bevel_segments, triangulation)
    return _with_parameters(_text_geometry(font, text, size, curve_segments, depth,
                                           bevel_enabled, bevel_size, bevel_thickness,
                                           bevel_segments, triangulation), params)
end

function _text_geometry(font::FontData, text::AbstractString, size, curve_segments, depth,
                        bevel_enabled, bevel_size, bevel_thickness, bevel_segments,
                        triangulation)
    zdepth = Float64(depth)
    isfinite(zdepth) && zdepth >= 0.0 ||
        throw(ArgumentError("depth must be finite and non-negative"))
    bsize = Float64(bevel_size)
    isfinite(bsize) && bsize >= 0.0 ||
        throw(ArgumentError("bevel_size must be finite and non-negative"))
    bthick = Float64(bevel_thickness)
    isfinite(bthick) && bthick >= 0.0 ||
        throw(ArgumentError("bevel_thickness must be finite and non-negative"))
    if _shape_triangulation(triangulation, "TextGeometry") === :earcut
        segments = _font_curve_segments(curve_segments)
        opt = _ExtrudeThreeOptions(zdepth, 1, bevel_enabled, bthick, bsize, 0.0,
                                   bevel_enabled ? _font_curve_segments(bevel_segments) : 0)
        return _font_text_geometry_earcut(font, text, _font_scale(font, size), segments, opt)
    end
    bsegs = bevel_enabled ? _font_curve_segments(bevel_segments) : 1
    geos = BufferGeometry[]
    for group in _font_text_shape_groups(font, text; size=size,
                                         curve_segments=curve_segments)
        length(group.outer) >= 3 || continue
        push!(geos, bevel_enabled ?
                    _font_beveled_extrude_geometry(group.outer, group.holes;
                                                   depth=zdepth,
                                                   bevel_size=bsize,
                                                   bevel_thickness=bthick,
                                                   bevel_segments=bsegs) :
                    (zdepth == 0.0 ?
                        _font_shape_geometry_with_holes(group.outer,
                                                        group.holes) :
                        _font_extrude_geometry_with_holes(group.outer,
                                                          group.holes;
                                                          depth=zdepth)))
    end
    isempty(geos) && return BufferGeometry()
    return merge_geometries(geos; with_groups=false)
end

"""Alias accepting text first, matching three.js constructor order."""
TextGeometry(text::AbstractString, font::FontData; kwargs...) =
    TextGeometry(font, text; kwargs...)

# ---- TTFLoader: TrueType / OpenType fonts to typeface FontData ----
# Mirrors three.js r186 examples/jsm/loaders/TTFLoader.js on top of the parts
# of opentype.js 1.3.4 it uses (tables/{cmap,glyf,hmtx,head,hhea,maxp,post,
# name,cff}.js, glyphset.js, encoding.js). Every read is bounds-checked against
# its table, so truncated or corrupt files raise an ArgumentError.

@noinline _ttf_error(msg::AbstractString) =
    throw(ArgumentError("TTFLoader: " * msg))

struct _TTFTable
    lo::Int   # 0-based absolute offset of the table
    hi::Int   # 0-based absolute end (exclusive)
end

@noinline _ttf_bounds_error(what) = _ttf_error("$what reads past the end of its table")
@inline function _ttf_check(data::Vector{UInt8}, t::_TTFTable, off::Int, n::Int, what)
    (off >= t.lo && off <= t.hi - n) || _ttf_bounds_error(what)
    return nothing
end
@inline function _ttf_u8(data::Vector{UInt8}, t::_TTFTable, off::Int, what="font data")
    _ttf_check(data, t, off, 1, what)
    @inbounds return Int(data[off + 1])
end
@inline function _ttf_i8(data::Vector{UInt8}, t::_TTFTable, off::Int, what="font data")
    _ttf_check(data, t, off, 1, what)
    @inbounds return Int(reinterpret(Int8, data[off + 1]))
end
@inline function _ttf_u16(data::Vector{UInt8}, t::_TTFTable, off::Int, what="font data")
    _ttf_check(data, t, off, 2, what)
    @inbounds return (Int(data[off + 1]) << 8) | Int(data[off + 2])
end
@inline function _ttf_i16(data::Vector{UInt8}, t::_TTFTable, off::Int, what="font data")
    v = _ttf_u16(data, t, off, what)
    return v >= 0x8000 ? v - 0x10000 : v
end
@inline function _ttf_u32(data::Vector{UInt8}, t::_TTFTable, off::Int, what="font data")
    _ttf_check(data, t, off, 4, what)
    @inbounds return (Int(data[off + 1]) << 24) | (Int(data[off + 2]) << 16) |
                     (Int(data[off + 3]) << 8) | Int(data[off + 4])
end

# JavaScript Math.round: the nearest integer, halves rounded up.
@inline function _js_round(x::Float64)
    r = floor(x)
    return x - r >= 0.5 ? r + 1.0 : r + 0.0   # + 0.0: JSON has no negative zero
end

# One opentype.js path command; `kind` is lowercase m/l/q/c/z. Unused
# coordinates are NaN (opentype.js leaves them undefined).
struct _TTFCommand
    kind::Char
    x::Float64
    y::Float64
    x1::Float64
    y1::Float64
    x2::Float64
    y2::Float64
end
_ttf_cmd(kind::Char, x=NaN, y=NaN, x1=NaN, y1=NaN, x2=NaN, y2=NaN) =
    _TTFCommand(kind, Float64(x), Float64(y), Float64(x1), Float64(y1), Float64(x2), Float64(y2))

struct _TTFPoint
    x::Float64
    y::Float64
    on_curve::Bool
    last_of_contour::Bool
end

mutable struct _TTFGlyph
    simple_points::Vector{_TTFPoint}   # glyf points (accumulated for composites)
    has_points::Bool                   # opentype.js `glyph.points` is defined
    x_min::Float64                     # NaN when the glyph has no glyf entry
    x_max::Float64
    advance::Float64
    commands::Union{Nothing,Vector{_TTFCommand}}
    state::Int                         # 0 unparsed, 1 building, 2 built
end

mutable struct _TTFFont
    data::Vector{UInt8}
    tables::Dict{String,_TTFTable}
    units_per_em::Int
    num_glyphs::Int
    glyf::_TTFTable
    loca::Vector{Int}
    glyphs::Dict{Int,_TTFGlyph}
    cff::Any
    elements::Int     # glyph points and path commands built so far
    operations::Int   # charstring operations run so far
end

# Malformed fonts must not recurse, allocate or run without limit (three.js
# overflows its stack or hangs instead). A glyph may hold at most 65536 points
# (maxp stores maxCompositePoints as uint16); a font at most 2^23 points and
# path commands, and its charstrings may run at most 2^26 operations in all.
const _TTF_MAX_COMPONENT_DEPTH = 64
const _TTF_MAX_GLYPH_POINTS = 1 << 16
const _TTF_MAX_FONT_ELEMENTS = 1 << 23
const _TTF_MAX_FONT_OPERATIONS = 1 << 26

function _ttf_charge!(font::_TTFFont, g::_TTFGlyph)
    font.elements += length(g.simple_points) + length(g.commands)
    font.elements <= _TTF_MAX_FONT_ELEMENTS ||
        _ttf_error("font outlines exceed $(_TTF_MAX_FONT_ELEMENTS) points and commands")
    return nothing
end

function _ttf_table_directory(data::Vector{UInt8})
    whole = _TTFTable(0, length(data))
    length(data) >= 12 || _ttf_error("file is too short for a font header")
    sig = data[1:4]
    flavor = if sig == UInt8[0, 1, 0, 0] || sig == codeunits("true") || sig == codeunits("typ1")
        :truetype
    elseif sig == codeunits("OTTO")
        :cff
    elseif sig == codeunits("wOFF")
        return _ttf_woff_directory(data)
    elseif sig == codeunits("ttcf")
        _ttf_error("font collections (.ttc) are not supported, as in opentype.js 1.3.4")
    else
        _ttf_error("unsupported OpenType signature $(repr(String(copy(sig))))")
    end
    num_tables = _ttf_u16(data, whole, 4, "table directory")
    tables = Dict{String,_TTFTable}()
    for i in 0:(num_tables - 1)
        rec = 12 + 16i
        _ttf_check(data, whole, rec, 16, "table directory")
        tag = String(data[rec + 1:rec + 4])
        offset = _ttf_u32(data, whole, rec + 8)
        len = _ttf_u32(data, whole, rec + 12)
        (offset <= length(data) && len <= length(data) - offset) ||
            _ttf_error("table $(repr(tag)) lies outside the file")
        tables[tag] = _TTFTable(offset, offset + len)
    end
    return flavor, tables, data
end

# The tables load_ttf reads; a WOFF file's other tables are not decompressed
# (opentype.js decompresses only the tables it parses).
const _TTF_READ_TABLES = ("head", "hhea", "maxp", "hmtx", "cmap", "name", "post", "glyf", "loca", "CFF ")
# Decompressed WOFF tables may hold at most 256 MiB in all. A DEFLATE stream
# can expand about 1000-fold and origLength is attacker-controlled up to
# 4 GiB per table; the largest real fonts hold a few tens of MiB of tables.
const _TTF_MAX_WOFF_BYTES = 1 << 28

# WOFF 1.0 (opentype.js parseWOFFTableEntries / uncompressTable): tables whose
# compressed length is below their original length are zlib streams. The
# tables are copied into a new buffer that the readers address as usual.
function _ttf_woff_directory(data::Vector{UInt8})
    whole = _TTFTable(0, length(data))
    _ttf_check(data, whole, 0, 44, "WOFF header")
    flavor_tag = data[5:8]
    flavor = if flavor_tag == UInt8[0, 1, 0, 0]
        :truetype
    elseif flavor_tag == codeunits("OTTO")
        :cff
    else
        _ttf_error("unsupported WOFF flavor $(repr(String(copy(flavor_tag))))")
    end
    num_tables = _ttf_u16(data, whole, 12, "WOFF header")
    out = UInt8[]
    tables = Dict{String,_TTFTable}()
    for i in 0:(num_tables - 1)
        rec = 44 + 20i
        _ttf_check(data, whole, rec, 20, "WOFF table directory")
        tag = String(data[rec + 1:rec + 4])
        offset = _ttf_u32(data, whole, rec + 4)
        comp_length = _ttf_u32(data, whole, rec + 8)
        orig_length = _ttf_u32(data, whole, rec + 12)
        tag in _TTF_READ_TABLES || continue
        length(out) + orig_length <= _TTF_MAX_WOFF_BYTES ||
            _ttf_error("WOFF tables decompress to more than $(_TTF_MAX_WOFF_BYTES) bytes")
        if comp_length < orig_length
            comp_length >= 2 || _ttf_error("WOFF table $(repr(tag)) is too short")
            _ttf_check(data, whole, offset, comp_length, "WOFF table $(repr(tag))")
            # The zlib header is skipped and the DEFLATE stream inflated, as
            # opentype.js does; the output may not exceed the recorded length.
            table = try
                inflate(data[(offset + 3):(offset + comp_length)]; max_output=orig_length)
            catch err
                err isa ErrorException || rethrow()
                _ttf_error("WOFF table $(repr(tag)) does not decompress: $(err.msg)")
            end
            length(table) == orig_length ||
                _ttf_error("decompression error: $(repr(tag)) decompressed length doesn't match recorded length")
        else
            _ttf_check(data, whole, offset, orig_length, "WOFF table $(repr(tag))")
            table = data[(offset + 1):(offset + orig_length)]
        end
        lo = length(out)
        append!(out, table)
        tables[tag] = _TTFTable(lo, lo + orig_length)
    end
    return flavor, tables, out
end

function _ttf_required(tables::Dict{String,_TTFTable}, tag::String)
    haskey(tables, tag) || _ttf_error("font has no $(repr(tag)) table")
    return tables[tag]
end

# cmap (tables/cmap.js): the last Unicode subtable (platform 3 encoding
# 0/1/10 or platform 0 encoding 0-4) in record order; formats 4 and 12.
function _ttf_cmap(data::Vector{UInt8}, t::_TTFTable)
    _ttf_u16(data, t, t.lo, "cmap") == 0 || _ttf_error("cmap table version should be 0")
    n = _ttf_u16(data, t, t.lo + 2, "cmap")
    offset = -1
    for i in (n - 1):-1:0
        platform = _ttf_u16(data, t, t.lo + 4 + 8i, "cmap")
        encoding = _ttf_u16(data, t, t.lo + 6 + 8i, "cmap")
        if (platform == 3 && encoding in (0, 1, 10)) || (platform == 0 && encoding in 0:4)
            offset = _ttf_u32(data, t, t.lo + 8 + 8i, "cmap")
            break
        end
    end
    offset == -1 && _ttf_error("no valid cmap sub-tables found")
    p = t.lo + offset
    format = _ttf_u16(data, t, p, "cmap subtable")
    map = Dict{Int,Int}()
    if format == 12
        groups = _ttf_u32(data, t, p + 12, "cmap format 12")
        total = 0
        for g in 0:(groups - 1)
            q = p + 16 + 12g
            start_code = _ttf_u32(data, t, q, "cmap format 12 group")
            end_code = _ttf_u32(data, t, q + 4, "cmap format 12 group")
            glyph = _ttf_u32(data, t, q + 8, "cmap format 12 group")
            end_code >= start_code || continue
            end_code <= 0x10FFFF || _ttf_error("cmap maps a code point beyond U+10FFFF")
            total += end_code - start_code + 1
            total <= 0x110000 || _ttf_error("cmap format 12 groups overlap")
            for c in start_code:end_code
                map[c] = glyph
                glyph += 1
            end
        end
    elseif format == 4
        seg_count = _ttf_u16(data, t, p + 6, "cmap format 4") >> 1
        ends = p + 14
        starts = p + 16 + 2seg_count
        deltas = p + 16 + 4seg_count
        ranges = p + 16 + 6seg_count
        total = 0
        for i in 0:(seg_count - 2)
            end_code = _ttf_u16(data, t, ends + 2i, "cmap format 4")
            start_code = _ttf_u16(data, t, starts + 2i, "cmap format 4")
            delta = _ttf_i16(data, t, deltas + 2i, "cmap format 4")
            range_offset = _ttf_u16(data, t, ranges + 2i, "cmap format 4")
            end_code >= start_code || continue
            total += end_code - start_code + 1
            total <= 4 * 0x10000 || _ttf_error("cmap format 4 segments overlap")
            for c in start_code:end_code
                glyph = if range_offset != 0
                    g = _ttf_u16(data, t, ranges + 2i + range_offset + 2 * (c - start_code),
                                 "cmap format 4 glyph index array")
                    g != 0 ? (g + delta) & 0xFFFF : 0
                else
                    (c + delta) & 0xFFFF
                end
                map[c] = glyph
            end
        end
    else
        _ttf_error("only format 4 and 12 cmap tables are supported (found format $format)")
    end
    return map
end

# name (tables/name.js) record 4 (`fullName`) in English: Macintosh language 0
# (Mac Roman) or Windows language 0x0409 (UTF-16BE); a later record wins.
const _TTF_MAC_ROMAN_HIGH = collect("ÄÅÇÉÑÖÜáàâäãåçéèêëíìîïñóòôöõúùûü†°¢£§•¶ß®©™´¨≠ÆØ∞±≤≥¥µ∂∑∏π∫ªºΩæø¿¡¬√ƒ≈∆«»… ÀÃÕŒœ–—“”‘’÷◊ÿŸ⁄€‹›ﬁﬂ‡·‚„‰ÂÊÁËÈÍÎÏÌÓÔÒÚÛÙıˆ˜¯˘˙˚¸˝˛ˇ")

function _ttf_full_name(data::Vector{UInt8}, t::_TTFTable)
    count = _ttf_u16(data, t, t.lo + 2, "name")
    strings = t.lo + _ttf_u16(data, t, t.lo + 4, "name")
    name = ""
    for i in 0:(count - 1)
        rec = t.lo + 6 + 12i
        platform = _ttf_u16(data, t, rec, "name record")
        encoding = _ttf_u16(data, t, rec + 2, "name record")
        language = _ttf_u16(data, t, rec + 4, "name record")
        name_id = _ttf_u16(data, t, rec + 6, "name record")
        len = _ttf_u16(data, t, rec + 8, "name record")
        off = strings + _ttf_u16(data, t, rec + 10, "name record")
        name_id == 4 || continue
        text = if platform == 1 && language == 0 && encoding == 0
            _ttf_check(data, t, off, len, "name string")
            String(map(b -> b <= 0x7f ? Char(b) : _TTF_MAC_ROMAN_HIGH[b - 0x7f], data[off + 1:off + len]))
        elseif platform == 3 && encoding in (1, 10) && language == 0x0409
            units = UInt16[_ttf_u16(data, t, off + 2k, "name string") for k in 0:(cld(len, 2) - 1)]
            transcode(String, units)
        else
            ""
        end
        isempty(text) || (name = text)
    end
    return name
end

# loca (tables/loca.js): numGlyphs + 1 glyph offsets into glyf.
function _ttf_loca(data::Vector{UInt8}, t::_TTFTable, num_glyphs::Int, short::Bool)
    return [short ? 2 * _ttf_u16(data, t, t.lo + 2i, "loca") : _ttf_u32(data, t, t.lo + 4i, "loca")
            for i in 0:num_glyphs]
end

function _ttf_glyph!(font::_TTFFont, index::Int)
    haskey(font.glyphs, index) && return font.glyphs[index]
    0 <= index < font.num_glyphs || _ttf_error("glyph index $index is beyond numGlyphs")
    g = _TTFGlyph(_TTFPoint[], false, NaN, NaN, NaN, nothing, 0)
    font.glyphs[index] = g
    return g
end

# glyf parseGlyphCoordinate
@inline function _ttf_coordinate(data, t, p::Int, flag::Int, previous::Int, short_bit::Int,
                                 same_bit::Int)
    if flag & short_bit != 0
        v = _ttf_u8(data, t, p, "glyf coordinates")
        flag & same_bit == 0 && (v = -v)
        return previous + v, p + 1
    elseif flag & same_bit != 0
        return previous, p
    end
    return previous + _ttf_i16(data, t, p, "glyf coordinates"), p + 2
end

# glyf parseGlyph + buildPath (tables/glyf.js) for one glyph, recursively
# building its components; fills `points`, x bounds and path commands.
function _ttf_build_glyph!(font::_TTFFont, index::Int, depth::Int=0)
    g = _ttf_glyph!(font, index)
    g.state == 2 && return g
    g.state == 1 && _ttf_error("composite glyph $index is part of a component cycle")
    depth <= _TTF_MAX_COMPONENT_DEPTH || _ttf_error("composite glyphs are nested too deeply")
    font.cff !== nothing && return _ttf_cff_build_glyph!(font, index, g)
    g.state = 1
    offset = font.loca[index + 1]
    if offset == font.loca[index + 2]
        # glyphLoader: no outline, no bounds, no points
        g.commands = _TTFCommand[]
        g.state = 2
        return g
    end
    data = font.data
    t = font.glyf
    p = t.lo + offset
    contours = _ttf_i16(data, t, p, "glyf header")
    g.x_min = _ttf_i16(data, t, p + 2, "glyf header")
    g.x_max = _ttf_i16(data, t, p + 6, "glyf header")
    p += 10
    g.has_points = true
    if contours > 0
        ends_at = p
        for k in 0:(contours - 1)                 # bounds of every end point
            _ttf_u16(data, t, ends_at + 2k, "glyf end points")
        end
        ncoords = _ttf_u16(data, t, ends_at + 2 * (contours - 1), "glyf end points") + 1
        p += 2contours
        instruction_length = _ttf_u16(data, t, p, "glyf instructions")
        p += 2 + instruction_length
        flags = Vector{UInt8}(undef, ncoords)
        i = 0
        while i < ncoords
            flag = _ttf_u8(data, t, p, "glyf flags")
            p += 1
            flags[i + 1] = flag
            if flag & 8 != 0
                repeat = _ttf_u8(data, t, p, "glyf flags")
                p += 1
                i + 1 + repeat <= ncoords || _ttf_error("bad glyf flags in glyph $index")
                for _ in 1:repeat
                    i += 1
                    flags[i + 1] = flag
                end
            end
            i += 1
        end
        # The x pass stores x, the y pass completes each point; a point ends
        # a contour when its index is one of the end points.
        points = Vector{_TTFPoint}(undef, ncoords)
        px = 0
        for k in 1:ncoords
            px, p = _ttf_coordinate(data, t, p, Int(flags[k]), px, 2, 16)
            points[k] = _TTFPoint(px, 0.0, flags[k] & 1 != 0, false)
        end
        py = 0
        for k in 1:ncoords
            py, p = _ttf_coordinate(data, t, p, Int(flags[k]), py, 4, 32)
            points[k] = _TTFPoint(points[k].x, py, points[k].on_curve, false)
        end
        for k in 0:(contours - 1)
            e = _ttf_u16(data, t, ends_at + 2k, "glyf end points")
            if e < ncoords
                q = points[e + 1]
                points[e + 1] = _TTFPoint(q.x, q.y, q.on_curve, true)
            end
        end
        g.simple_points = points
    elseif contours < 0
        more = true
        while more
            flags = _ttf_u16(data, t, p, "glyf component")
            component = _ttf_u16(data, t, p + 2, "glyf component")
            p += 4
            dx = 0.0; dy = 0.0
            matched = nothing
            if flags & 1 != 0
                if flags & 2 != 0
                    dx = _ttf_i16(data, t, p, "glyf component"); dy = _ttf_i16(data, t, p + 2, "glyf component")
                else
                    matched = (_ttf_u16(data, t, p, "glyf component"), _ttf_u16(data, t, p + 2, "glyf component"))
                end
                p += 4
            else
                if flags & 2 != 0
                    dx = _ttf_i8(data, t, p, "glyf component"); dy = _ttf_i8(data, t, p + 1, "glyf component")
                else
                    matched = (_ttf_u8(data, t, p, "glyf component"), _ttf_u8(data, t, p + 1, "glyf component"))
                end
                p += 2
            end
            xscale = 1.0; scale01 = 0.0; scale10 = 0.0; yscale = 1.0
            f2dot14(q) = _ttf_i16(data, t, q, "glyf component") / 16384
            if flags & 8 != 0
                xscale = yscale = f2dot14(p); p += 2
            elseif flags & 64 != 0
                xscale = f2dot14(p); yscale = f2dot14(p + 2); p += 4
            elseif flags & 128 != 0
                xscale = f2dot14(p); scale01 = f2dot14(p + 2)
                scale10 = f2dot14(p + 4); yscale = f2dot14(p + 6); p += 8
            end
            more = flags & 32 != 0
            # buildPath: build the component, then append its transformed points.
            cg = _ttf_build_glyph!(font, component, depth + 1)
            cg.has_points || continue
            if matched !== nothing
                (matched[1] > length(g.simple_points) - 1 || matched[2] > length(cg.simple_points) - 1) &&
                    _ttf_error("matched points out of range in composite glyph $index")
                first_pt = g.simple_points[matched[1] + 1]
                second = cg.simple_points[matched[2] + 1]
                sx = xscale * second.x + scale01 * second.y
                sy = scale10 * second.x + yscale * second.y
                dx = first_pt.x - sx
                dy = first_pt.y - sy
            end
            length(g.simple_points) + length(cg.simple_points) <= _TTF_MAX_GLYPH_POINTS ||
                _ttf_error("composite glyph $index has too many points")
            for pt in cg.simple_points
                push!(g.simple_points,
                      _TTFPoint(xscale * pt.x + scale01 * pt.y + dx,
                                scale10 * pt.x + yscale * pt.y + dy,
                                pt.on_curve, pt.last_of_contour))
            end
        end
    end
    g.commands = _ttf_contour_path(g.simple_points, index)
    _ttf_charge!(font, g)
    g.state = 2
    return g
end

# Outline pre-count (TrueType). Before any outline is built, the points and
# contours of every glyph the build will reach are read from the glyf data
# alone (end points and component records), so a font past
# _TTF_MAX_FONT_ELEMENTS is rejected before allocating its outlines. A glyph
# adds its points and its path commands (a move, one segment per point and a
# close per contour): 2 points + 2 contours, what _ttf_charge! adds when the
# glyph is built. Glyphs are visited in the build's order with its range,
# cycle, depth and per-glyph point checks, so the same fonts are accepted.
function _ttf_precount_outlines!(font::_TTFFont, gids)
    counts = Dict{Int,NTuple{3,Int}}()           # gid => (points, contours, has_points)
    active = Set{Int}()
    total = Ref(0)
    for gid in gids
        _ttf_precount_glyph!(font, gid, 0, counts, active, total)
    end
    return total[]
end

function _ttf_precount_glyph!(font::_TTFFont, index::Int, depth::Int,
                              counts::Dict{Int,NTuple{3,Int}}, active::Set{Int},
                              total::Base.RefValue{Int})
    0 <= index < font.num_glyphs || _ttf_error("glyph index $index is beyond numGlyphs")
    haskey(counts, index) && return counts[index]
    index in active && _ttf_error("composite glyph $index is part of a component cycle")
    depth <= _TTF_MAX_COMPONENT_DEPTH || _ttf_error("composite glyphs are nested too deeply")
    offset = font.loca[index + 1]
    offset == font.loca[index + 2] && return (counts[index] = (0, 0, 0))
    data = font.data
    t = font.glyf
    p = t.lo + offset
    ncontours = _ttf_i16(data, t, p, "glyf header")
    p += 10
    points = 0
    contours = 0
    if ncontours > 0
        e_last = -1
        increasing = true
        for k in 0:(ncontours - 1)
            e = _ttf_u16(data, t, p + 2k, "glyf end points")
            increasing &= e > e_last
            e_last = e
        end
        points = e_last + 1
        # A contour ends at each distinct end point inside the glyph.
        contours = increasing ? ncontours :
            length(unique(e for e in (_ttf_u16(data, t, p + 2k, "glyf end points")
                                      for k in 0:(ncontours - 1)) if e < points))
    elseif ncontours < 0
        push!(active, index)
        more = true
        while more
            flags = _ttf_u16(data, t, p, "glyf component")
            component = _ttf_u16(data, t, p + 2, "glyf component")
            p += 4 + (flags & 1 != 0 ? 4 : 2) +
                 (flags & 8 != 0 ? 2 : flags & 64 != 0 ? 4 : flags & 128 != 0 ? 8 : 0)
            more = flags & 32 != 0
            cp, cc, has = _ttf_precount_glyph!(font, component, depth + 1, counts, active, total)
            has == 1 || continue
            points + cp <= _TTF_MAX_GLYPH_POINTS ||
                _ttf_error("composite glyph $index has too many points")
            points += cp
            contours += cc
        end
        delete!(active, index)
    end
    total[] += 2 * points + 2 * contours
    total[] <= _TTF_MAX_FONT_ELEMENTS ||
        _ttf_error("font outlines exceed $(_TTF_MAX_FONT_ELEMENTS) points and commands")
    return (counts[index] = (points, contours, 1))
end

# glyf getPath: quadratic contours with implied on-curve midpoints.
function _ttf_contour_path(points::Vector{_TTFPoint}, index::Int)
    commands = _TTFCommand[]
    # Each contour of n points gives a move, n segments and a close.
    sizehint!(commands, length(points) + 2 * count(pt -> pt.last_of_contour, points))
    contour_start = 1
    for k in eachindex(points)
        points[k].last_of_contour || continue
        contour = view(points, contour_start:k)
        contour_start = k + 1
        n = length(contour)
        curr = contour[n]
        next = contour[1]
        if curr.on_curve
            push!(commands, _ttf_cmd('m', curr.x, curr.y))
        elseif next.on_curve
            push!(commands, _ttf_cmd('m', next.x, next.y))
        else
            push!(commands, _ttf_cmd('m', (curr.x + next.x) * 0.5, (curr.y + next.y) * 0.5))
        end
        for i in 0:(n - 1)
            curr = next
            next = contour[mod(i + 1, n) + 1]
            if curr.on_curve
                push!(commands, _ttf_cmd('l', curr.x, curr.y))
            else
                nx, ny = next.on_curve ? (next.x, next.y) :
                         ((curr.x + next.x) * 0.5, (curr.y + next.y) * 0.5)
                push!(commands, _ttf_cmd('q', nx, ny, curr.x, curr.y))
            end
        end
        push!(commands, _ttf_cmd('z'))
    end
    contour_start == length(points) + 1 ||
        _ttf_error("glyph $index has points left after its last contour")
    return commands
end

# TTFLoader.js reverseCommands
# A path is a move and the commands after it up to the next move, `z`
# dropped; it is held as indices into `commands`.
function _ttf_reverse_commands(commands::Vector{_TTFCommand})
    reversed = _TTFCommand[]
    sizehint!(reversed, length(commands))
    path = Int[]
    started = false
    for k in 1:(length(commands) + 1)
        c = k <= length(commands) ? commands[k] : _ttf_cmd('m')     # sentinel ends the last path
        if c.kind == 'm'
            if !isempty(path)
                last = commands[path[end]]
                push!(reversed, _ttf_cmd('m', last.x, last.y))
                for i in length(path):-1:2
                    cc = commands[path[i]]
                    before = commands[path[i - 1]]
                    x1, y1, x2, y2 = if !isnan(cc.x2)
                        cc.x2, cc.y2, cc.x1, cc.y1
                    elseif !isnan(cc.x1)
                        cc.x1, cc.y1, NaN, NaN
                    else
                        NaN, NaN, NaN, NaN
                    end
                    push!(reversed, _TTFCommand(cc.kind, before.x, before.y, x1, y1, x2, y2))
                end
                empty!(path)
            end
            started = true
            k <= length(commands) && push!(path, k)
        elseif c.kind != 'z'
            started || _ttf_error("glyph outline does not start with a move")
            push!(path, k)
        end
    end
    return reversed
end

# TTFLoader.js token.o, with the FontCommands that _font_parse_outline reads
# back from it (built from the same rounded values instead of re-parsing).
# Append the decimal digits of `v`, as print(io, v) writes them.
@inline function _ttf_put_int!(buf::Vector{UInt8}, v::Int)
    v < 0 && push!(buf, UInt8('-'))
    u = abs(v)
    nd = ndigits(u)
    n0 = length(buf)
    resize!(buf, n0 + nd)
    @inbounds for i in (n0 + nd):-1:(n0 + 1)
        buf[i] = UInt8('0') + UInt8(u % 10)
        u = u ÷ 10
    end
    return buf
end

# One coordinate pair: rounded as Math.round, appended as "x y ".
@inline function _ttf_emit!(buf::Vector{UInt8}, x::Float64, y::Float64, scale::Float64)
    point = Vec2(_js_round(x * scale), _js_round(y * scale))
    # Exact integers print as JavaScript prints them; larger values
    # (possible only through nested scaled components) are rejected.
    (abs(point.x) < 2.0^53 && abs(point.y) < 2.0^53) ||
        _ttf_error("glyph coordinate ($x, $y) is out of range")
    _ttf_put_int!(buf, Int(point.x)); push!(buf, UInt8(' '))
    _ttf_put_int!(buf, Int(point.y)); push!(buf, UInt8(' '))
    return point
end

function _ttf_outline(commands::Vector{_TTFCommand}, scale::Float64)
    buf = UInt8[]
    sizehint!(buf, 12 * length(commands))
    parsed = FontCommand[]
    sizehint!(parsed, length(commands))
    for c in commands
        push!(buf, UInt8(c.kind == 'c' ? 'b' : c.kind), UInt8(' '))
        # Coordinates print in x, x1, x2 order, each when defined.
        p = isnan(c.x) ? nothing : _ttf_emit!(buf, c.x, c.y, scale)
        c1 = isnan(c.x1) ? nothing : _ttf_emit!(buf, c.x1, c.y1, scale)
        c2 = isnan(c.x2) ? nothing : _ttf_emit!(buf, c.x2, c.y2, scale)
        if c.kind == 'm' || c.kind == 'l'
            push!(parsed, FontCommand(c.kind == 'm' ? :move : :line, Vec2{Float64}[p]))
        elseif c.kind == 'q'
            push!(parsed, FontCommand(:quadratic, Vec2{Float64}[c1, p]))
        elseif c.kind == 'c'
            push!(parsed, FontCommand(:bezier, Vec2{Float64}[c1, c2, p]))
        end
    end
    return String(buf), parsed
end

function _ttf_font(data::Vector{UInt8})
    flavor, tables, data = _ttf_table_directory(data)
    head = _ttf_required(tables, "head")
    _ttf_u32(data, head, head.lo + 12, "head") == 0x5F0F3CF5 ||
        _ttf_error("font header has wrong magic number")
    units_per_em = _ttf_u16(data, head, head.lo + 18, "head")
    index_to_loc = _ttf_i16(data, head, head.lo + 50, "head")
    bbox = (_ttf_i16(data, head, head.lo + 36, "head"), _ttf_i16(data, head, head.lo + 38, "head"),
            _ttf_i16(data, head, head.lo + 40, "head"), _ttf_i16(data, head, head.lo + 42, "head"))
    maxp = _ttf_required(tables, "maxp")
    num_glyphs = _ttf_u16(data, maxp, maxp.lo + 4, "maxp")
    font = _TTFFont(data, tables, units_per_em, num_glyphs, _TTFTable(0, 0), Int[],
                    Dict{Int,_TTFGlyph}(), nothing, 0, 0)
    if haskey(tables, "glyf") && haskey(tables, "loca")
        font.glyf = tables["glyf"]
        font.loca = _ttf_loca(data, tables["loca"], num_glyphs, index_to_loc == 0)
    elseif haskey(tables, "CFF ")
        font.cff = _ttf_cff_parse(data, tables["CFF "], num_glyphs)
    else
        _ttf_error("font doesn't contain TrueType or CFF outlines")
    end
    return font, flavor, bbox
end

"""
    load_ttf(path::AbstractString; reversed=false) -> FontData
    load_ttf(data::AbstractVector{UInt8}; reversed=false) -> FontData

Read a TrueType (`glyf`) or CFF-flavoured OpenType font and convert it to the
typeface [`FontData`](@ref) that [`load_font`](@ref) reads from typeface JSON,
exactly as three.js r186 `TTFLoader` converts a font through opentype.js 1.3.4:
every character of the Unicode `cmap` subtable (format 4 or 12) gets its glyph
outline (quadratic TrueType contours with implied on-curve points, composite
glyphs, or Type 2 charstrings) as `m`/`l`/`q`/`b`/`z` commands in units of
`100000 / (unitsPerEm * 72)` rounded to integers, its `hmtx` advance as the
advance width and its `glyf` x bounds (CFF glyphs have none: 0), at
`resolution = 1000`. `ascender` and `descender` come from `hhea`, the family
name from the English full name, and the line height from the unscaled `head`
bounding box and `post` underline thickness, as three.js uses them. Kerning is
not read, as in three.js. `reversed=true` reverses every contour
(`TTFLoader.reversed`).

three.js quirks are kept: a glyph reached from several code points is
reversed once per code point (so an even count restores the original order
without `z`), and a CFF glyph reached from several code points takes its
charstring width instead of the `hmtx` advance.

WOFF 1.0 files are decompressed as opentype.js does; the tables read may
hold at most 256 MiB decompressed. Font collections
(`.ttc`), WOFF2 and fonts with other `cmap` formats are rejected, as are fonts
without the `head`, `hhea`, `maxp`, `hmtx`, `cmap`, `name` and `post` tables
three.js reads. Truncated or corrupt data raises an `ArgumentError`, and so do
fonts past the work limits: composite glyphs nested over 64 levels or holding
over 65536 points, over 2^23 outline points and commands in all, and
charstrings running over 10^6 operations per glyph or 2^26 in all. For
TrueType outlines the 2^23 total is counted from the `glyf` end points and
component records before any outline is built, so such a font fails at once.
"""
load_ttf(path::AbstractString; reversed::Bool=false) = load_ttf(read(path); reversed=reversed)

function load_ttf(bytes::AbstractVector{UInt8}; reversed::Bool=false)
    font, _, bbox = _ttf_font(Vector{UInt8}(bytes))
    data = font.data
    tables = font.tables
    hhea = _ttf_required(tables, "hhea")
    ascender = _ttf_i16(data, hhea, hhea.lo + 4, "hhea")
    descender = _ttf_i16(data, hhea, hhea.lo + 6, "hhea")
    num_metrics = _ttf_u16(data, hhea, hhea.lo + 34, "hhea")
    num_metrics >= 1 || _ttf_error("hhea numberOfHMetrics must be at least 1")
    hmtx = _ttf_required(tables, "hmtx")
    advance = 0
    advances = Vector{Float64}(undef, font.num_glyphs)
    for i in 0:(font.num_glyphs - 1)
        i < num_metrics && (advance = _ttf_u16(data, hmtx, hmtx.lo + 4i, "hmtx"))
        advances[i + 1] = advance
    end
    cmap = _ttf_cmap(data, _ttf_required(tables, "cmap"))
    family = _ttf_full_name(data, _ttf_required(tables, "name"))
    post = _ttf_required(tables, "post")
    underline_thickness = _ttf_i16(data, post, post.lo + 10, "post")

    scale = 100000 / ((font.units_per_em == 0 ? 2048 : font.units_per_em) * 72)
    # addGlyphNamesAll: each glyph's code points in ascending order.
    codes = sort!(collect(keys(cmap)))
    unicodes = Dict{Int,Vector{Int}}()
    for c in codes
        gid = cmap[c]
        0 <= gid < font.num_glyphs || _ttf_error("cmap maps U+$(string(c; base=16)) to missing glyph $gid")
        push!(get!(Vector{Int}, unicodes, gid), c)
    end
    # TrueType outlines past the element limit are rejected before building.
    font.cff === nothing && _ttf_precount_outlines!(font, keys(unicodes))
    glyphs = Dict{String,FontGlyph}()
    for (gid, list) in unicodes
        g = _ttf_glyph!(font, gid)
        # TTFLoader visits the glyph once per code point; the last visit's
        # token is stored for all of them. Building the path (on the first
        # visit) replaces a CFF glyph's hmtx advance by its charstring width,
        # which a second visit reads.
        ha = advances[gid + 1]
        _ttf_build_glyph!(font, gid)
        length(list) > 1 && font.cff !== nothing && (ha = g.advance)
        if reversed
            # Each visit reverses the path again. Reversal drops `z` and is
            # its own inverse after that, so only the parity matters.
            g.commands = _ttf_reverse_commands(g.commands)
            iseven(length(list)) && (g.commands = _ttf_reverse_commands(g.commands))
        end
        outline, commands = _ttf_outline(g.commands, scale)
        x_min = isnan(g.x_min) ? 0.0 : _js_round(g.x_min * scale)
        x_max = isnan(g.x_max) ? 0.0 : _js_round(g.x_max * scale)
        for c in list
            ch = string(Char(c))
            glyphs[ch] = FontGlyph(ch, _js_round(ha * scale), x_min, x_max, outline, commands)
        end
    end
    line_height = Float64(bbox[4]) - Float64(bbox[2]) + Float64(underline_thickness)
    return FontData(family, 1000.0, _js_round(ascender * scale), _js_round(descender * scale),
                    glyphs, Dict{Tuple{String,String},Float64}(), line_height)
end

"""Alias for [`load_ttf`](@ref), matching three.js `TTFLoader` naming."""
TTFLoader(path::AbstractString; reversed::Bool=false) = load_ttf(path; reversed=reversed)

# CFF (tables/cff.js): INDEX/DICT structures, the private DICTs (per font
# dict for CID-keyed fonts) and the Type 2 charstring interpreter
# parseCFFCharstring. Index objects are 1-based byte ranges into the file.
struct _TTFCffPrivate
    subrs::Vector{UnitRange{Int}}
    subrs_bias::Int
    default_width::Float64
    nominal_width::Float64
end

struct _TTFCff
    table::_TTFTable
    charstrings::Vector{UnitRange{Int}}
    gsubrs::Vector{UnitRange{Int}}
    gsubrs_bias::Int
    privates::Vector{_TTFCffPrivate}
    fd_select::Vector{Int}   # 1-based private per glyph; empty when not CID-keyed
end

# A glyph's charstring may not run more operators or nest subroutines deeper
# than this (Type 2 allows 10 levels); malformed fonts loop forever in JS.
const _TTF_CFF_MAX_OPERATIONS = 1_000_000
const _TTF_CFF_MAX_SUBR_DEPTH = 64

_ttf_cff_bias(n::Int) = n < 1240 ? 107 : n < 33900 ? 1131 : 32768

function _ttf_cff_index(data::Vector{UInt8}, t::_TTFTable, start::Int)
    count = _ttf_u16(data, t, start, "CFF INDEX")
    count == 0 && return UnitRange{Int}[], start + 2
    size = _ttf_u8(data, t, start + 2, "CFF INDEX")
    1 <= size <= 4 || _ttf_error("CFF INDEX offset size $size is not 1-4")
    _ttf_check(data, t, start + 3, (count + 1) * size, "CFF INDEX")
    offsets = Vector{Int}(undef, count + 1)
    for i in 0:count
        v = 0
        for k in 0:(size - 1)
            v = (v << 8) | Int(data[start + 3 + i * size + k + 1])
        end
        offsets[i + 1] = v
    end
    base = start + (count + 1) * size + 2
    objects = Vector{UnitRange{Int}}(undef, count)
    for i in 1:count
        lo = base + offsets[i]
        hi = base + offsets[i + 1]
        if hi > lo
            _ttf_check(data, t, lo, hi - lo, "CFF INDEX data")
            objects[i] = (lo + 1):hi
        else
            objects[i] = 1:0
        end
    end
    return objects, base + offsets[end]
end

# parseFloatOperand: nibbles to a string, then JavaScript parseFloat (the
# longest numeric prefix; NaN when there is none).
function _ttf_cff_real(data::Vector{UInt8}, t::_TTFTable, p::Int)
    io = IOBuffer()
    lookup = ("0", "1", "2", "3", "4", "5", "6", "7", "8", "9", ".", "E", "E-", "null", "-")
    while true
        b = _ttf_u8(data, t, p, "CFF DICT real")
        p += 1
        n1 = b >> 4
        n1 == 15 && break
        print(io, lookup[n1 + 1])
        n2 = b & 15
        n2 == 15 && break
        print(io, lookup[n2 + 1])
    end
    m = match(r"^[-+]?(\d+\.?\d*|\.\d+)([eE][-+]?\d+)?", String(take!(io)))
    return (m === nothing ? NaN : parse(Float64, m.match)), p
end

# parseCFFDict over [t.lo, t.hi): operator => operands. As in opentype.js a
# repeated operator is an error unless its earlier entry had several operands.
function _ttf_cff_dict(data::Vector{UInt8}, t::_TTFTable)
    dict = Dict{Int,Vector{Float64}}()
    operands = Float64[]
    p = t.lo
    while p < t.hi
        b0 = _ttf_u8(data, t, p, "CFF DICT")
        p += 1
        if b0 <= 21
            op = b0
            if b0 == 12
                op = 1200 + _ttf_u8(data, t, p, "CFF DICT")
                p += 1
            end
            if haskey(dict, op) && length(dict[op]) <= 1 && !(length(dict[op]) == 1 && isnan(dict[op][1]))
                _ttf_error("CFF DICT repeats operator $op")
            end
            dict[op] = operands
            operands = Float64[]
        elseif b0 == 28
            push!(operands, _ttf_u16(data, t, p, "CFF DICT"))   # unsigned, as opentype.js reads it
            p += 2
        elseif b0 == 29
            v = _ttf_u32(data, t, p, "CFF DICT")
            push!(operands, v >= 0x80000000 ? v - 0x100000000 : v)
            p += 4
        elseif b0 == 30
            v, p = _ttf_cff_real(data, t, p)
            push!(operands, v)
        elseif 32 <= b0 <= 246
            push!(operands, b0 - 139)
        elseif 247 <= b0 <= 250
            push!(operands, (b0 - 247) * 256 + _ttf_u8(data, t, p, "CFF DICT") + 108)
            p += 1
        elseif 251 <= b0 <= 254
            push!(operands, -(b0 - 251) * 256 - _ttf_u8(data, t, p, "CFF DICT") - 108)
            p += 1
        else
            _ttf_error("invalid CFF DICT operand byte $b0")
        end
    end
    return dict
end

function _ttf_cff_number(dict, op::Int, default::Float64, what)
    haskey(dict, op) || return default
    (length(dict[op]) == 1 && isfinite(dict[op][1])) ||
        _ttf_error("CFF DICT entry $what needs one finite operand")
    return dict[op][1]
end

# Offsets and sizes are non-negative integers that fit the 32-bit operands.
_ttf_cff_is_offset(v::Float64) = isinteger(v) && 0 <= v <= typemax(Int32)

function _ttf_cff_offset(dict, op::Int, what)
    v = _ttf_cff_number(dict, op, 0.0, what)
    _ttf_cff_is_offset(v) || _ttf_error("CFF DICT entry $what is not an offset")
    return Int(v)
end

# gatherCFFTopDicts: the Private DICT (and its local subroutines) of a Top
# DICT or of a CID font dict.
function _ttf_cff_private(data::Vector{UInt8}, t::_TTFTable, top)
    haskey(top, 18) || return _TTFCffPrivate(UnitRange{Int}[], 0, 0.0, 0.0)
    length(top[18]) == 2 && all(_ttf_cff_is_offset, top[18]) ||
        _ttf_error("CFF Private DICT size/offset is malformed")
    size, offset = Int(top[18][1]), Int(top[18][2])
    (size == 0 || offset == 0) && return _TTFCffPrivate(UnitRange{Int}[], 0, 0.0, 0.0)
    lo = t.lo + offset
    (lo <= t.hi && size <= t.hi - lo) || _ttf_error("CFF Private DICT lies outside the CFF table")
    priv = _ttf_cff_dict(data, _TTFTable(lo, lo + size))
    subrs = UnitRange{Int}[]
    bias = 0
    subrs_offset = _ttf_cff_offset(priv, 19, "Subrs")
    if subrs_offset != 0
        subrs, _ = _ttf_cff_index(data, t, lo + subrs_offset)
        bias = _ttf_cff_bias(length(subrs))
    end
    return _TTFCffPrivate(subrs, bias, _ttf_cff_number(priv, 20, 0.0, "defaultWidthX"),
                          _ttf_cff_number(priv, 21, 0.0, "nominalWidthX"))
end

function _ttf_cff_fd_select(data::Vector{UInt8}, t::_TTFTable, p::Int, num_glyphs::Int, nfd::Int)
    format = _ttf_u8(data, t, p, "CFF FDSelect")
    fds = Int[]
    check(fd) = fd < nfd || _ttf_error("CFF FDSelect has bad FD index $fd (FD count $nfd)")
    if format == 0
        for g in 0:(num_glyphs - 1)
            fd = _ttf_u8(data, t, p + 1 + g, "CFF FDSelect")
            check(fd)
            push!(fds, fd + 1)
        end
    elseif format == 3
        nranges = _ttf_u16(data, t, p + 1, "CFF FDSelect")
        first = _ttf_u16(data, t, p + 3, "CFF FDSelect")
        first == 0 || _ttf_error("CFF FDSelect format 3 has bad initial GID $first")
        next = first
        for r in 0:(nranges - 1)
            fd = _ttf_u8(data, t, p + 5 + 3r, "CFF FDSelect")
            next = _ttf_u16(data, t, p + 6 + 3r, "CFF FDSelect")
            check(fd)
            first <= next <= num_glyphs || _ttf_error("CFF FDSelect format 3 has bad GID $next")
            for _ in first:(next - 1)
                push!(fds, fd + 1)
            end
            first = next
        end
        next == num_glyphs || _ttf_error("CFF FDSelect format 3 has bad final GID $next")
    else
        _ttf_error("CFF FDSelect format $format is not supported")
    end
    return fds
end

function _ttf_cff_parse(data::Vector{UInt8}, t::_TTFTable, num_glyphs::Int)
    # opentype.js starts the Name INDEX 4 bytes in, whatever hdrSize says.
    _ttf_u8(data, t, t.lo + 3, "CFF header")
    _, p = _ttf_cff_index(data, t, t.lo + 4)                 # Name INDEX
    top_dicts, p = _ttf_cff_index(data, t, p)
    _, p = _ttf_cff_index(data, t, p)                        # String INDEX
    gsubrs, _ = _ttf_cff_index(data, t, p)
    length(top_dicts) == 1 ||
        _ttf_error("CFF table must hold exactly one font (found $(length(top_dicts)))")
    r = top_dicts[1]
    top = _ttf_cff_dict(data, _TTFTable(first(r) - 1, last(r)))
    charstrings_offset = _ttf_cff_offset(top, 17, "CharStrings")
    charstrings_offset == 0 && _ttf_error("CFF Top DICT has no CharStrings")
    charstrings, _ = _ttf_cff_index(data, t, t.lo + charstrings_offset)
    num_glyphs <= length(charstrings) ||
        _ttf_error("maxp numGlyphs $num_glyphs exceeds the $(length(charstrings)) CFF charstrings")
    privates = _TTFCffPrivate[]
    fd_select = Int[]
    if haskey(top, 1230) && length(top[1230]) >= 2
        fd_array_offset = _ttf_cff_offset(top, 1236, "FDArray")
        fd_select_offset = _ttf_cff_offset(top, 1237, "FDSelect")
        (fd_array_offset == 0 || fd_select_offset == 0) &&
            _ttf_error("font is marked as a CID font, but FDArray and/or FDSelect information is missing")
        fd_dicts, _ = _ttf_cff_index(data, t, t.lo + fd_array_offset)
        for fr in fd_dicts
            push!(privates, _ttf_cff_private(data, t, _ttf_cff_dict(data, _TTFTable(first(fr) - 1, last(fr)))))
        end
        fd_select = _ttf_cff_fd_select(data, t, t.lo + fd_select_offset, num_glyphs, length(privates))
    else
        push!(privates, _ttf_cff_private(data, t, top))
    end
    return _TTFCff(t, charstrings, gsubrs, _ttf_cff_bias(length(gsubrs)), privates, fd_select)
end

mutable struct _TTFCffRun
    stack::Vector{Float64}
    commands::Vector{_TTFCommand}
    nstems::Int
    have_width::Bool
    open::Bool
    x::Float64
    y::Float64
    width::Float64
    operations::Int
    glyph::Int
end

@noinline _cs_error(r::_TTFCffRun, msg::AbstractString) = _ttf_error("$msg in glyph $(r.glyph)")
function _cs_shift!(r::_TTFCffRun)
    isempty(r.stack) && _cs_error(r, "charstring stack underflow")
    return popfirst!(r.stack)
end
function _cs_pop!(r::_TTFCffRun)
    isempty(r.stack) && _cs_error(r, "charstring stack underflow")
    return pop!(r.stack)
end
@inline function _cs_byte(r::_TTFCffRun, data::Vector{UInt8}, lo::Int, n::Int, k::Int)
    k < n || _cs_error(r, "truncated charstring")
    @inbounds return Int(data[lo + k])
end

function _cs_new_contour!(r::_TTFCffRun)
    r.open && push!(r.commands, _ttf_cmd('z'))
    push!(r.commands, _ttf_cmd('m', r.x, r.y))
    r.open = true
    return nothing
end
@inline _cs_line!(r::_TTFCffRun) = push!(r.commands, _ttf_cmd('l', r.x, r.y))
@inline _cs_curve!(r::_TTFCffRun, c1x, c1y, c2x, c2y, x, y) =
    push!(r.commands, _ttf_cmd('c', x, y, c1x, c1y, c2x, c2y))

function _cs_stems!(r::_TTFCffRun, nominal::Float64)
    if isodd(length(r.stack)) && !r.have_width
        r.width = _cs_shift!(r) + nominal
    end
    r.nstems += length(r.stack) >> 1
    empty!(r.stack)
    r.have_width = true
    return nothing
end

function _cs_take_width!(r::_TTFCffRun, more_than::Int, nominal::Float64)
    if length(r.stack) > more_than && !r.have_width
        r.width = _cs_shift!(r) + nominal
        r.have_width = true
    end
    return nothing
end

# parseCFFCharstring's inner `parse`, one (sub)routine at a time.
function _cs_run!(r::_TTFCffRun, cff::_TTFCff, data::Vector{UInt8}, code::UnitRange{Int},
                  priv::_TTFCffPrivate, depth::Int)
    depth <= _TTF_CFF_MAX_SUBR_DEPTH || _cs_error(r, "charstring subroutines nest too deeply")
    nominal = priv.nominal_width
    lo = first(code)
    n = length(code)
    i = 0
    while i < n
        r.operations += 1
        r.operations <= _TTF_CFF_MAX_OPERATIONS || _cs_error(r, "charstring runs too many operations")
        v = _cs_byte(r, data, lo, n, i)
        i += 1
        if v == 1 || v == 3 || v == 18 || v == 23            # hstem vstem hstemhm vstemhm
            _cs_stems!(r, nominal)
        elseif v == 4                                        # vmoveto
            _cs_take_width!(r, 1, nominal)
            r.y += _cs_pop!(r)
            _cs_new_contour!(r)
        elseif v == 5                                        # rlineto
            while !isempty(r.stack)
                r.x += _cs_shift!(r)
                r.y += _cs_shift!(r)
                _cs_line!(r)
            end
        elseif v == 6 || v == 7                              # hlineto vlineto
            horizontal = v == 6
            while !isempty(r.stack)
                horizontal ? (r.x += _cs_shift!(r)) : (r.y += _cs_shift!(r))
                _cs_line!(r)
                isempty(r.stack) && break
                horizontal ? (r.y += _cs_shift!(r)) : (r.x += _cs_shift!(r))
                _cs_line!(r)
            end
        elseif v == 8                                        # rrcurveto
            while !isempty(r.stack)
                c1x = r.x + _cs_shift!(r); c1y = r.y + _cs_shift!(r)
                c2x = c1x + _cs_shift!(r); c2y = c1y + _cs_shift!(r)
                r.x = c2x + _cs_shift!(r); r.y = c2y + _cs_shift!(r)
                _cs_curve!(r, c1x, c1y, c2x, c2y, r.x, r.y)
            end
        elseif v == 10 || v == 29                            # callsubr callgsubr
            subrs, bias = v == 10 ? (priv.subrs, priv.subrs_bias) : (cff.gsubrs, cff.gsubrs_bias)
            index = _cs_pop!(r) + bias
            # A missing subroutine is skipped, as opentype.js does.
            if isinteger(index) && 0 <= index < length(subrs)
                _cs_run!(r, cff, data, subrs[Int(index) + 1], priv, depth + 1)
            end
        elseif v == 11                                       # return
            return nothing
        elseif v == 12
            esc = i < n ? Int(data[lo + i]) : -1
            i += 1
            if esc == 35                                     # flex
                c1x = r.x + _cs_shift!(r); c1y = r.y + _cs_shift!(r)
                c2x = c1x + _cs_shift!(r); c2y = c1y + _cs_shift!(r)
                jpx = c2x + _cs_shift!(r); jpy = c2y + _cs_shift!(r)
                c3x = jpx + _cs_shift!(r); c3y = jpy + _cs_shift!(r)
                c4x = c3x + _cs_shift!(r); c4y = c3y + _cs_shift!(r)
                r.x = c4x + _cs_shift!(r); r.y = c4y + _cs_shift!(r)
                _cs_shift!(r)
                _cs_curve!(r, c1x, c1y, c2x, c2y, jpx, jpy)
                _cs_curve!(r, c3x, c3y, c4x, c4y, r.x, r.y)
            elseif esc == 34                                 # hflex
                c1x = r.x + _cs_shift!(r); c1y = r.y
                c2x = c1x + _cs_shift!(r); c2y = c1y + _cs_shift!(r)
                jpx = c2x + _cs_shift!(r); jpy = c2y
                c3x = jpx + _cs_shift!(r); c3y = c2y
                c4x = c3x + _cs_shift!(r); c4y = r.y
                r.x = c4x + _cs_shift!(r)
                _cs_curve!(r, c1x, c1y, c2x, c2y, jpx, jpy)
                _cs_curve!(r, c3x, c3y, c4x, c4y, r.x, r.y)
            elseif esc == 36                                 # hflex1
                c1x = r.x + _cs_shift!(r); c1y = r.y + _cs_shift!(r)
                c2x = c1x + _cs_shift!(r); c2y = c1y + _cs_shift!(r)
                jpx = c2x + _cs_shift!(r); jpy = c2y
                c3x = jpx + _cs_shift!(r); c3y = c2y
                c4x = c3x + _cs_shift!(r); c4y = c3y + _cs_shift!(r)
                r.x = c4x + _cs_shift!(r)
                _cs_curve!(r, c1x, c1y, c2x, c2y, jpx, jpy)
                _cs_curve!(r, c3x, c3y, c4x, c4y, r.x, r.y)
            elseif esc == 37                                 # flex1
                c1x = r.x + _cs_shift!(r); c1y = r.y + _cs_shift!(r)
                c2x = c1x + _cs_shift!(r); c2y = c1y + _cs_shift!(r)
                jpx = c2x + _cs_shift!(r); jpy = c2y + _cs_shift!(r)
                c3x = jpx + _cs_shift!(r); c3y = jpy + _cs_shift!(r)
                c4x = c3x + _cs_shift!(r); c4y = c3y + _cs_shift!(r)
                if abs(c4x - r.x) > abs(c4y - r.y)
                    r.x = c4x + _cs_shift!(r)
                else
                    r.y = c4y + _cs_shift!(r)
                end
                _cs_curve!(r, c1x, c1y, c2x, c2y, jpx, jpy)
                _cs_curve!(r, c3x, c3y, c4x, c4y, r.x, r.y)
            else
                # Other escaped operators are dropped with their operands.
                empty!(r.stack)
            end
        elseif v == 14                                       # endchar
            _cs_take_width!(r, 0, nominal)
            if r.open
                push!(r.commands, _ttf_cmd('z'))
                r.open = false
            end
        elseif v == 19 || v == 20                            # hintmask cntrmask
            _cs_stems!(r, nominal)
            i += (r.nstems + 7) >> 3
        elseif v == 21                                       # rmoveto
            _cs_take_width!(r, 2, nominal)
            r.y += _cs_pop!(r)
            r.x += _cs_pop!(r)
            _cs_new_contour!(r)
        elseif v == 22                                       # hmoveto
            _cs_take_width!(r, 1, nominal)
            r.x += _cs_pop!(r)
            _cs_new_contour!(r)
        elseif v == 24                                       # rcurveline
            while length(r.stack) > 2
                c1x = r.x + _cs_shift!(r); c1y = r.y + _cs_shift!(r)
                c2x = c1x + _cs_shift!(r); c2y = c1y + _cs_shift!(r)
                r.x = c2x + _cs_shift!(r); r.y = c2y + _cs_shift!(r)
                _cs_curve!(r, c1x, c1y, c2x, c2y, r.x, r.y)
            end
            r.x += _cs_shift!(r)
            r.y += _cs_shift!(r)
            _cs_line!(r)
        elseif v == 25                                       # rlinecurve
            while length(r.stack) > 6
                r.x += _cs_shift!(r)
                r.y += _cs_shift!(r)
                _cs_line!(r)
            end
            c1x = r.x + _cs_shift!(r); c1y = r.y + _cs_shift!(r)
            c2x = c1x + _cs_shift!(r); c2y = c1y + _cs_shift!(r)
            r.x = c2x + _cs_shift!(r); r.y = c2y + _cs_shift!(r)
            _cs_curve!(r, c1x, c1y, c2x, c2y, r.x, r.y)
        elseif v == 26                                       # vvcurveto
            isodd(length(r.stack)) && (r.x += _cs_shift!(r))
            while !isempty(r.stack)
                c1x = r.x; c1y = r.y + _cs_shift!(r)
                c2x = c1x + _cs_shift!(r); c2y = c1y + _cs_shift!(r)
                r.x = c2x; r.y = c2y + _cs_shift!(r)
                _cs_curve!(r, c1x, c1y, c2x, c2y, r.x, r.y)
            end
        elseif v == 27                                       # hhcurveto
            isodd(length(r.stack)) && (r.y += _cs_shift!(r))
            while !isempty(r.stack)
                c1x = r.x + _cs_shift!(r); c1y = r.y
                c2x = c1x + _cs_shift!(r); c2y = c1y + _cs_shift!(r)
                r.x = c2x + _cs_shift!(r); r.y = c2y
                _cs_curve!(r, c1x, c1y, c2x, c2y, r.x, r.y)
            end
        elseif v == 28                                       # shortint
            u = (_cs_byte(r, data, lo, n, i) << 8) | _cs_byte(r, data, lo, n, i + 1)
            push!(r.stack, u >= 0x8000 ? u - 0x10000 : u)
            i += 2
        elseif v == 30 || v == 31                            # vhcurveto hvcurveto
            vertical = v == 30
            while !isempty(r.stack)
                if vertical
                    c1x = r.x; c1y = r.y + _cs_shift!(r)
                    c2x = c1x + _cs_shift!(r); c2y = c1y + _cs_shift!(r)
                    r.x = c2x + _cs_shift!(r)
                    r.y = c2y + (length(r.stack) == 1 ? _cs_shift!(r) : 0.0)
                else
                    c1x = r.x + _cs_shift!(r); c1y = r.y
                    c2x = c1x + _cs_shift!(r); c2y = c1y + _cs_shift!(r)
                    r.y = c2y + _cs_shift!(r)
                    r.x = c2x + (length(r.stack) == 1 ? _cs_shift!(r) : 0.0)
                end
                _cs_curve!(r, c1x, c1y, c2x, c2y, r.x, r.y)
                isempty(r.stack) && break
                if vertical
                    c1x = r.x + _cs_shift!(r); c1y = r.y
                    c2x = c1x + _cs_shift!(r); c2y = c1y + _cs_shift!(r)
                    r.y = c2y + _cs_shift!(r)
                    r.x = c2x + (length(r.stack) == 1 ? _cs_shift!(r) : 0.0)
                else
                    c1x = r.x; c1y = r.y + _cs_shift!(r)
                    c2x = c1x + _cs_shift!(r); c2y = c1y + _cs_shift!(r)
                    r.x = c2x + _cs_shift!(r)
                    r.y = c2y + (length(r.stack) == 1 ? _cs_shift!(r) : 0.0)
                end
                _cs_curve!(r, c1x, c1y, c2x, c2y, r.x, r.y)
            end
        elseif v < 32
            # Reserved operators are ignored and leave the stack alone.
        elseif v < 247
            push!(r.stack, v - 139)
        elseif v < 251
            push!(r.stack, (v - 247) * 256 + _cs_byte(r, data, lo, n, i) + 108)
            i += 1
        elseif v < 255
            push!(r.stack, -(v - 251) * 256 - _cs_byte(r, data, lo, n, i) - 108)
            i += 1
        else
            u = (_cs_byte(r, data, lo, n, i) << 24) | (_cs_byte(r, data, lo, n, i + 1) << 16) | (_cs_byte(r, data, lo, n, i + 2) << 8) | _cs_byte(r, data, lo, n, i + 3)
            push!(r.stack, (u >= 0x80000000 ? u - 0x100000000 : u) / 65536)
            i += 4
        end
    end
    return nothing
end

function _ttf_cff_build_glyph!(font, index::Int, g)
    cff = font.cff::_TTFCff
    g.state = 1
    priv = isempty(cff.fd_select) ? cff.privates[1] : cff.privates[cff.fd_select[index + 1]]
    r = _TTFCffRun(Float64[], _TTFCommand[], 0, false, false, 0.0, 0.0, priv.default_width, 0, index)
    _cs_run!(r, cff, font.data, cff.charstrings[index + 1], priv, 0)
    font.operations += r.operations
    font.operations <= _TTF_MAX_FONT_OPERATIONS ||
        _ttf_error("font charstrings run more than $(_TTF_MAX_FONT_OPERATIONS) operations")
    g.commands = r.commands
    _ttf_charge!(font, g)
    g.advance = r.width
    g.state = 2
    return g
end

# ========================== SVGLoader / basic SVG shapes ==========================

"""Inherited SVG fill/stroke presentation data for one parsed path."""
struct SVGStyle
    fill::Union{Nothing,Color3{Float64}}
    stroke::Union{Nothing,Color3{Float64}}
    stroke_width::Float64
    opacity::Float64
    fill_opacity::Float64
    stroke_opacity::Float64
    stroke_dasharray::Vector{Float64}
    stroke_dashoffset::Float64
    stroke_linecap::Symbol
    stroke_linejoin::Symbol
    stroke_miterlimit::Float64
    fill_rule::Symbol
end

SVGStyle(fill, stroke, stroke_width, opacity, fill_opacity, stroke_opacity) =
    SVGStyle(fill, stroke, Float64(stroke_width), Float64(opacity),
             Float64(fill_opacity), Float64(stroke_opacity), Float64[], 0.0,
             :butt, :miter, 4.0, :nonzero)

SVGStyle(fill, stroke, stroke_width, opacity, fill_opacity, stroke_opacity,
         stroke_dasharray, stroke_dashoffset) =
    SVGStyle(fill, stroke, Float64(stroke_width), Float64(opacity),
             Float64(fill_opacity), Float64(stroke_opacity),
             [Float64(x) for x in stroke_dasharray],
             Float64(stroke_dashoffset), :butt, :miter, 4.0, :nonzero)

SVGStyle(fill, stroke, stroke_width, opacity, fill_opacity, stroke_opacity,
         stroke_dasharray, stroke_dashoffset, stroke_linecap) =
    SVGStyle(fill, stroke, Float64(stroke_width), Float64(opacity),
             Float64(fill_opacity), Float64(stroke_opacity),
             [Float64(x) for x in stroke_dasharray],
             Float64(stroke_dashoffset), stroke_linecap, :miter, 4.0, :nonzero)

SVGStyle(fill, stroke, stroke_width, opacity, fill_opacity, stroke_opacity,
         stroke_dasharray, stroke_dashoffset, stroke_linecap, stroke_linejoin,
         stroke_miterlimit) =
    SVGStyle(fill, stroke, Float64(stroke_width), Float64(opacity),
             Float64(fill_opacity), Float64(stroke_opacity),
             [Float64(x) for x in stroke_dasharray],
             Float64(stroke_dashoffset), stroke_linecap, stroke_linejoin,
             Float64(stroke_miterlimit), :nonzero)

const _SVG_DEFAULT_STYLE =
    SVGStyle(Color3(0.0, 0.0, 0.0), nothing, 1.0, 1.0, 1.0, 1.0)
const _SVG_STYLE_KEYS = ("fill", "stroke", "stroke-width", "opacity",
                         "fill-opacity", "stroke-opacity", "stroke-dasharray",
                         "stroke-dashoffset", "stroke-linecap",
                         "stroke-linejoin", "stroke-miterlimit", "fill-rule",
                         "display", "visibility", "clip-path", "mask", "mask-type")

const _SVG_STATEFUL_PSEUDO_CLASSES = (
    "active", "autofill", "checked", "current", "default", "disabled",
    "enabled", "focus", "focus-visible", "focus-within", "fullscreen",
    "hover", "in-range", "indeterminate", "invalid", "modal", "optional",
    "out-of-range", "past", "paused", "placeholder-shown", "playing",
    "popover-open", "read-only", "read-write", "required", "target",
    "target-within", "user-invalid", "user-valid", "valid", "visited",
)

struct _SVGAttributeSelector
    key::String
    op::Symbol
    value::String
end

# Specificities are (ids, classes/attributes/pseudo-classes, types) and compare
# lexicographically (Selectors Level 4 section 17).
const _SVGSpecificity = NTuple{3,Int}
const _SVG_PSEUDO_CLASS_SPECIFICITY = (0, 1, 0)

struct _SVGPseudoSelector
    name::Symbol
    a::Int
    b::Int
    argument::String
    specificity::_SVGSpecificity
end

struct _SVGSimpleSelector
    tag::Union{Nothing,String}
    # Every id selector of the compound (`#a#a` is valid and needs id `a`).
    ids::Vector{String}
    classes::Vector{String}
    attributes::Vector{_SVGAttributeSelector}
    pseudos::Vector{_SVGPseudoSelector}
    specificity::_SVGSpecificity
end

# One selector of a style rule with the declarations of one importance: a rule
# with both normal and `!important` declarations becomes two of these.
struct _SVGStyleRule
    chain::Vector{_SVGSimpleSelector}
    combinators::Vector{Symbol}
    declarations::Dict{String,String}
    specificity::_SVGSpecificity
    order::Int
    important::Bool
end

"""One parsed SVG primitive or path subpath."""
struct SVGPath
    tag::Symbol
    points::Vector{Vec2{Float64}}
    closed::Bool
    style::SVGStyle
    element_id::Int

    SVGPath(tag::Symbol, points::Vector{Vec2{Float64}}, closed::Bool,
            style::SVGStyle, element_id::Integer) =
        new(tag, points, closed, style, Int(element_id))
    SVGPath(tag::Symbol, points::Vector{Vec2{Float64}}, closed::Bool,
            style::SVGStyle) = new(tag, points, closed, style, 0)
    SVGPath(tag::Symbol, points::Vector{Vec2{Float64}}, closed::Bool) =
        new(tag, points, closed, _SVG_DEFAULT_STYLE, 0)
end

struct _SVGClipDefinition
    paths::Vector{SVGPath}
    units::Symbol
    mask_type::Symbol
end

struct _SVGMaskEntry
    loops::Vector{Vector{Vec2{Float64}}}
    alpha::Float64
    intensity::Float64
end

struct _SVGInsetValue
    value::Float64
    percent::Bool
end

struct _SVGShapeRadius
    kind::Symbol
    value::_SVGInsetValue
end

struct _SVGRectEdge
    value::_SVGInsetValue
    auto::Bool
end

struct _SVGCornerRadii
    x::_SVGInsetValue
    y::_SVGInsetValue
end

struct _SVGClipSpec
    kind::Symbol
    id::Union{Nothing,String}
    inset::NTuple{4,_SVGInsetValue}
    rect::NTuple{4,_SVGRectEdge}
    xywh::NTuple{4,_SVGInsetValue}
    corners::NTuple{4,_SVGCornerRadii}
    radius::_SVGShapeRadius
    radii::NTuple{2,_SVGShapeRadius}
    position::NTuple{2,_SVGInsetValue}
    points::Vector{NTuple{2,_SVGInsetValue}}
    polygon_round::Float64
    path_loops::Vector{Vector{Vec2{Float64}}}
    path_fill_rule::Symbol
    reference_box::Symbol
    segments::Int
end

const _SVG_ZERO_INSET_VALUE = _SVGInsetValue(0.0, false)
const _SVG_ZERO_INSET = (_SVG_ZERO_INSET_VALUE, _SVG_ZERO_INSET_VALUE,
                         _SVG_ZERO_INSET_VALUE, _SVG_ZERO_INSET_VALUE)
const _SVG_CENTER_VALUE = _SVGInsetValue(50.0, true)
const _SVG_DEFAULT_POSITION = (_SVG_CENTER_VALUE, _SVG_CENTER_VALUE)
const _SVG_CLOSEST_SIDE_RADIUS = _SVGShapeRadius(:closest_side,
                                                 _SVG_ZERO_INSET_VALUE)
const _SVG_AUTO_RECT_EDGE = _SVGRectEdge(_SVG_ZERO_INSET_VALUE, true)
const _SVG_ZERO_RECT = (_SVG_AUTO_RECT_EDGE, _SVG_AUTO_RECT_EDGE,
                       _SVG_AUTO_RECT_EDGE, _SVG_AUTO_RECT_EDGE)
const _SVG_ZERO_CORNER_RADII = _SVGCornerRadii(_SVG_ZERO_INSET_VALUE,
                                               _SVG_ZERO_INSET_VALUE)
const _SVG_ZERO_CORNERS = (_SVG_ZERO_CORNER_RADII, _SVG_ZERO_CORNER_RADII,
                           _SVG_ZERO_CORNER_RADII, _SVG_ZERO_CORNER_RADII)

# A clip-path or mask applied by one element. `transform` maps the user space
# of the referencing element (its CTM, including its own `transform`) to the
# root frame where parsed paths live: userSpaceOnUse clip and mask content,
# object bounding boxes and basic-shape reference boxes are all defined in that
# user space (SVG 1.1 sections 14.3.5 and 14.4; CSS Masking 1 section 5.1).
struct _SVGClipApplication
    spec::_SVGClipSpec
    scope::Symbol
    reference_bbox::Union{Nothing,NTuple{4,Float64}}
    transform::NTuple{6,Float64}
end

struct _SVGContainerDefinition
    kind::Symbol
    id::Union{Nothing,String}
    units::Symbol
    bbox_clip::Union{Nothing,_SVGClipApplication}
    bbox_mask::Union{Nothing,_SVGClipApplication}
    mask_type::Symbol
    render_start::Int
end

"""Decoded SVG document with common path, shape, line, bounded URL/basic-shape clipped, and vector-masked primitives converted to point paths."""
struct SVGDocument
    width::Float64
    height::Float64
    paths::Vector{SVGPath}
end

const _SVG_NUMBER_RE =
    r"[-+]?(?:(?:\d+\.\d*)|(?:\.\d+)|(?:\d+))(?:[eE][-+]?\d+)?"
const _SVG_PATH_TOKEN_RE =
    r"[AaCcHhLlMmQqSsTtVvZz]|[-+]?(?:(?:\d+\.\d*)|(?:\.\d+)|(?:\d+))(?:[eE][-+]?\d+)?"
const _SVG_ATTR_RE =
    r"([A-Za-z_:][-A-Za-z0-9_:.]*)\s*=\s*(?:\"([^\"]*)\"|'([^']*)')"
const _SVG_PATH_COMMANDS = Set("AaCcHhLlMmQqSsTtVvZz")

_svg_is_command(token::AbstractString) =
    ncodeunits(token) == 1 && token[1] in _SVG_PATH_COMMANDS

function _svg_lex(raw::AbstractString, re::Regex, context::AbstractString)
    s = String(raw)
    tokens = String[]
    pos = firstindex(s)
    for m in eachmatch(re, s)
        if pos < m.offset
            gap = SubString(s, pos, prevind(s, m.offset))
            occursin(r"[^\s,]", gap) &&
                error("$context contains unsupported syntax near $(repr(String(gap)))")
        end
        push!(tokens, m.match)
        pos = nextind(s, m.offset, length(m.match))
    end
    if pos <= lastindex(s)
        gap = SubString(s, pos, lastindex(s))
        occursin(r"[^\s,]", gap) &&
            error("$context contains unsupported syntax near $(repr(String(gap)))")
    end
    return tokens
end

function _svg_unescape_attr(value::AbstractString)
    return replace(String(value),
                   "&quot;" => "\"",
                   "&apos;" => "'",
                   "&lt;" => "<",
                   "&gt;" => ">",
                   "&amp;" => "&")
end

function _svg_attrs(raw::AbstractString)
    attrs = Dict{String,String}()
    for m in eachmatch(_SVG_ATTR_RE, raw)
        value = m.captures[2] === nothing ? m.captures[3] : m.captures[2]
        attrs[lowercase(m.captures[1])] = _svg_unescape_attr(value)
    end
    return attrs
end

# Declarations of a style attribute or rule block, split by importance
# (CSS Cascade 4 section 6.4: `!important` follows the value, optionally
# separated by whitespace). Later declarations of a property replace earlier
# ones of the same importance; an important one is never replaced by a normal one.
function _svg_style_declaration_sets(raw::AbstractString)
    normal = Dict{String,String}()
    important = Dict{String,String}()
    for decl in split(raw, ';')
        parts = split(decl, ':'; limit=2)
        length(parts) == 2 || continue
        key = lowercase(strip(parts[1]))
        value = strip(parts[2])
        m = match(r"^(.*?)\s*!\s*important$"is, value)
        if m === nothing
            normal[key] = value
        else
            important[key] = strip(m.captures[1])
            delete!(normal, key)
        end
    end
    return normal, important
end

function _svg_drop_prefix_bytes(s::String, n::Integer)
    n <= 0 && return s
    n >= ncodeunits(s) && return ""
    return s[nextind(s, n):end]
end

function _svg_unquote_css_attr_value(raw::AbstractString)
    value = String(strip(String(raw)))
    isempty(value) && return nothing
    if (startswith(value, "\"") && endswith(value, "\"")) ||
       (startswith(value, "'") && endswith(value, "'"))
        if ncodeunits(value) == 2
            return ""
        end
        lo = nextind(value, firstindex(value))
        hi = prevind(value, lastindex(value))
        return _svg_unescape_attr(value[lo:hi])
    end
    occursin(r"\s", value) && return nothing
    return _svg_unescape_attr(value)
end

function _svg_attribute_selector(raw::AbstractString)
    s = String(strip(String(raw)))
    m = match(r"^([A-Za-z_:][-A-Za-z0-9_:.]*)$", s)
    if m !== nothing
        return _SVGAttributeSelector(lowercase(m.captures[1]), :exists, "")
    end
    m = match(r"^([A-Za-z_:][-A-Za-z0-9_:.]*)\s*(~=|\|=|\^=|\$=|\*=|=)\s*(.+)$", s)
    if m !== nothing
        value = _svg_unquote_css_attr_value(m.captures[3])
        value === nothing && return nothing
        op = Dict("=" => :equals, "~=" => :includes, "|=" => :dashmatch,
                  "^=" => :prefix, "\$=" => :suffix, "*=" => :substring)[m.captures[2]]
        return _SVGAttributeSelector(lowercase(m.captures[1]), op, value)
    end
    return nothing
end

function _svg_unsupported_selector_syntax(raw::String)
    bracket_depth = 0
    active_quote = nothing
    for ch in raw
        if active_quote !== nothing
            ch == active_quote && (active_quote = nothing)
        elseif ch == '"' || ch == '\''
            active_quote = ch
        elseif ch == '['
            bracket_depth += 1
        elseif ch == ']'
            bracket_depth == 0 && return true
            bracket_depth -= 1
        end
    end
    return active_quote !== nothing || bracket_depth != 0
end

function _svg_split_selector_list(raw::AbstractString)
    selectors = String[]
    buf = IOBuffer()
    bracket_depth = 0
    paren_depth = 0
    active_quote = nothing

    function push_selector!()
        selector = String(strip(String(take!(buf))))
        isempty(selector) && return false
        push!(selectors, selector)
        return true
    end

    for ch in String(raw)
        if active_quote !== nothing
            print(buf, ch)
            ch == active_quote && (active_quote = nothing)
        elseif ch == '"' || ch == '\''
            active_quote = ch
            print(buf, ch)
        elseif ch == '['
            bracket_depth += 1
            print(buf, ch)
        elseif ch == ']'
            bracket_depth == 0 && return nothing
            bracket_depth -= 1
            print(buf, ch)
        elseif ch == '(' && bracket_depth == 0
            paren_depth += 1
            print(buf, ch)
        elseif ch == ')' && bracket_depth == 0
            paren_depth == 0 && return nothing
            paren_depth -= 1
            print(buf, ch)
        elseif ch == ',' && bracket_depth == 0 && paren_depth == 0
            push_selector!() || return nothing
        else
            print(buf, ch)
        end
    end
    active_quote === nothing || return nothing
    bracket_depth == 0 && paren_depth == 0 || return nothing
    push_selector!() || return nothing
    return selectors
end

function _svg_selector_parts(raw::String)
    parts = String[]
    combinators = Symbol[]
    buf = IOBuffer()
    bracket_depth = 0
    paren_depth = 0
    active_quote = nothing

    function push_part!(part::String)
        isempty(part) && return true
        if isempty(parts)
            isempty(combinators) || return false
        elseif length(combinators) == length(parts) - 1
            push!(combinators, :descendant)
        elseif length(combinators) != length(parts)
            return false
        end
        push!(parts, part)
        return true
    end

    for ch in raw
        if active_quote !== nothing
            print(buf, ch)
            ch == active_quote && (active_quote = nothing)
        elseif ch == '"' || ch == '\''
            active_quote = ch
            print(buf, ch)
        elseif ch == '['
            bracket_depth += 1
            print(buf, ch)
        elseif ch == ']'
            bracket_depth == 0 && return nothing
            bracket_depth -= 1
            print(buf, ch)
        elseif ch == '(' && bracket_depth == 0
            paren_depth += 1
            print(buf, ch)
        elseif ch == ')' && bracket_depth == 0
            paren_depth == 0 && return nothing
            paren_depth -= 1
            print(buf, ch)
        elseif (ch == '>' || ch == '+' || ch == '~') &&
               bracket_depth == 0 && paren_depth == 0
            part = String(strip(String(take!(buf))))
            push_part!(part) || return nothing
            isempty(parts) && return nothing
            length(combinators) == length(parts) && return nothing
            combinator = ch == '>' ? :child : (ch == '+' ? :adjacent : :sibling)
            push!(combinators, combinator)
        elseif isspace(ch) && bracket_depth == 0 && paren_depth == 0
            part = String(strip(String(take!(buf))))
            push_part!(part) || return nothing
        else
            print(buf, ch)
        end
    end
    active_quote === nothing || return nothing
    bracket_depth == 0 && paren_depth == 0 || return nothing
    part = String(strip(String(take!(buf))))
    push_part!(part) || return nothing
    isempty(parts) && return nothing
    length(combinators) == length(parts) - 1 || return nothing
    return parts, combinators
end

function _svg_selector_bracket_close(rest::String)
    first(rest) == '[' || return nothing
    active_quote = nothing
    for i in eachindex(rest)
        ch = rest[i]
        if active_quote !== nothing
            ch == active_quote && (active_quote = nothing)
        elseif ch == '"' || ch == '\''
            active_quote = ch
        elseif ch == ']' && i != firstindex(rest)
            return i
        end
    end
    return nothing
end

function _svg_function_argument(rest::String)
    startswith(rest, "(") || return nothing
    active_quote = nothing
    bracket_depth = 0
    paren_depth = 0
    content_start = nextind(rest, firstindex(rest))
    for i in eachindex(rest)
        ch = rest[i]
        if active_quote !== nothing
            ch == active_quote && (active_quote = nothing)
        elseif ch == '"' || ch == '\''
            active_quote = ch
        elseif ch == '['
            bracket_depth += 1
        elseif ch == ']'
            bracket_depth == 0 && return nothing
            bracket_depth -= 1
        elseif ch == '(' && bracket_depth == 0
            paren_depth += 1
        elseif ch == ')' && bracket_depth == 0
            paren_depth == 0 && return nothing
            paren_depth -= 1
            if paren_depth == 0
                content = content_start == i ? "" :
                          rest[content_start:prevind(rest, i)]
                next_idx = nextind(rest, i)
                remainder = next_idx > lastindex(rest) ? "" : rest[next_idx:end]
                return content, remainder
            end
        end
    end
    return nothing
end

_svg_chain_specificity(chain::Vector{_SVGSimpleSelector}) =
    reduce(.+, (sel.specificity for sel in chain); init=(0, 0, 0))

function _svg_selector_list_specificity(raw::AbstractString)
    selectors = _svg_split_selector_list(raw)
    selectors === nothing && return nothing
    specificity = (0, 0, 0)
    for selector in selectors
        parsed = _svg_selector_chain(selector)
        parsed === nothing && return nothing
        chain, _ = parsed
        specificity = max(specificity, _svg_chain_specificity(chain))
    end
    return specificity
end

function _svg_nth_formula(raw::AbstractString)
    s = replace(lowercase(strip(String(raw))), r"\s+" => "")
    isempty(s) && return nothing
    s == "odd" && return (2, 1)
    s == "even" && return (2, 0)
    if !occursin('n', s)
        m = match(r"^[+-]?\d+$", s)
        m === nothing && return nothing
        b = tryparse(Int, s)
        b === nothing && return nothing
        return (0, b)
    end
    count(==('n'), s) == 1 || return nothing
    n_idx = findfirst(==('n'), s)
    prefix = n_idx == firstindex(s) ? "" : s[firstindex(s):prevind(s, n_idx)]
    suffix = n_idx == lastindex(s) ? "" : s[nextind(s, n_idx):lastindex(s)]
    a = if prefix == "" || prefix == "+"
        1
    elseif prefix == "-"
        -1
    elseif match(r"^[+-]?\d+$", prefix) !== nothing
        parsed = tryparse(Int, prefix)
        parsed === nothing && return nothing
        parsed
    else
        return nothing
    end
    b = if suffix == ""
        0
    elseif match(r"^[+-]\d+$", suffix) !== nothing
        parsed = tryparse(Int, suffix)
        parsed === nothing && return nothing
        parsed
    else
        return nothing
    end
    return (a, b)
end

const _SVG_STRUCTURAL_PSEUDO_CLASSES = Dict(
    "root" => :root, "first-child" => :first_child, "last-child" => :last_child,
    "only-child" => :only_child, "first-of-type" => :first_of_type,
    "last-of-type" => :last_of_type, "only-of-type" => :only_of_type)

function _svg_pseudo_selector(rest::String)
    m = match(r"^:([A-Za-z-]+)", rest)
    m === nothing && return nothing
    name = lowercase(m.captures[1])
    after = _svg_drop_prefix_bytes(rest, ncodeunits(m.match))
    structural = get(_SVG_STRUCTURAL_PSEUDO_CLASSES, name, nothing)
    if structural !== nothing
        startswith(after, "(") && return nothing
        return _SVGPseudoSelector(structural, 0, 0, "", _SVG_PSEUDO_CLASS_SPECIFICITY), after
    elseif name in ("nth-child", "nth-of-type", "nth-last-child", "nth-last-of-type")
        parsed_arg = _svg_function_argument(after)
        parsed_arg === nothing && return nothing
        content, remainder = parsed_arg
        formula = _svg_nth_formula(content)
        formula === nothing && return nothing
        symbol = Symbol(replace(name, "-" => "_"))
        a, b = formula
        return _SVGPseudoSelector(symbol, a, b, "", _SVG_PSEUDO_CLASS_SPECIFICITY), remainder
    elseif name == "is" || name == "not" || name == "where"
        parsed_arg = _svg_function_argument(after)
        parsed_arg === nothing && return nothing
        argument, remainder = parsed_arg
        specificity = _svg_selector_list_specificity(argument)
        specificity === nothing && return nothing
        symbol = name == "is" ? :is : (name == "not" ? :not : :where)
        return _SVGPseudoSelector(symbol, 0, 0, String(argument),
                                  symbol === :where ? (0, 0, 0) : specificity), remainder
    elseif name in _SVG_STATEFUL_PSEUDO_CLASSES
        startswith(after, "(") && return nothing
        return _SVGPseudoSelector(:stateful, 0, 0, name, _SVG_PSEUDO_CLASS_SPECIFICITY), after
    end
    return nothing
end

function _svg_simple_selector(selector::AbstractString)
    raw = String(strip(String(selector)))
    isempty(raw) && return nothing
    _svg_unsupported_selector_syntax(raw) && return nothing

    rest = raw
    tag = nothing
    ids = String[]
    classes = String[]
    attributes = _SVGAttributeSelector[]
    pseudos = _SVGPseudoSelector[]
    if startswith(rest, "*")
        rest = _svg_drop_prefix_bytes(rest, 1)
    elseif !startswith(rest, ".") && !startswith(rest, "#") &&
           !startswith(rest, "[") && !startswith(rest, ":")
        m = match(r"^[A-Za-z][A-Za-z0-9_-]*", rest)
        m === nothing && return nothing
        tag = lowercase(m.match)
        rest = _svg_drop_prefix_bytes(rest, ncodeunits(m.match))
    end

    while !isempty(rest)
        prefix = rest[1]
        if prefix == '['
            close_idx = _svg_selector_bracket_close(rest)
            close_idx === nothing && return nothing
            content = rest[nextind(rest, firstindex(rest)):prevind(rest, close_idx)]
            attr = _svg_attribute_selector(content)
            attr === nothing && return nothing
            push!(attributes, attr)
            rest = _svg_drop_prefix_bytes(rest, close_idx)
        elseif prefix == ':'
            parsed = _svg_pseudo_selector(rest)
            parsed === nothing && return nothing
            pseudo, rest = parsed
            push!(pseudos, pseudo)
        else
            (prefix == '.' || prefix == '#') || return nothing
            m = match(r"^[#.][A-Za-z_][A-Za-z0-9_-]*", rest)
            m === nothing && return nothing
            name = m.match[2:end]
            if prefix == '#'
                push!(ids, name)
            else
                push!(classes, name)
            end
            rest = _svg_drop_prefix_bytes(rest, ncodeunits(m.match))
        end
    end

    specificity = reduce(.+, (p.specificity for p in pseudos);
                         init=(length(ids),
                               length(classes) + length(attributes),
                               tag === nothing ? 0 : 1))
    return _SVGSimpleSelector(tag, ids, classes, attributes, pseudos, specificity)
end

function _svg_selector_chain(selector::AbstractString)
    raw = String(strip(String(selector)))
    isempty(raw) && return nothing
    _svg_unsupported_selector_syntax(raw) && return nothing
    chain = _SVGSimpleSelector[]
    parsed_parts = _svg_selector_parts(raw)
    parsed_parts === nothing && return nothing
    parts, combinators = parsed_parts
    for part in parts
        parsed = _svg_simple_selector(part)
        parsed === nothing && return nothing
        push!(chain, parsed)
    end
    isempty(chain) && return nothing
    return chain, combinators
end

# At-rules whose blocks hold keyframes, descriptors or page boxes rather than
# style rules for elements (CSS Animations 1 section 3, CSS Fonts 4 section
# 4, CSS Paged Media 3 section 3, ...). Their contents never style a static
# shape, and keyframe selectors (`0%`, `from`) are not element selectors.
const _SVG_CSS_INERT_AT_RULE_RE =
    r"(?i)@(?:-[a-z]+-)?(?:keyframes|font-face|font-feature-values|font-palette-values|counter-style|property|page)(?![-A-Za-z0-9_])"

# Remove every inert at-rule (see `_SVG_CSS_INERT_AT_RULE_RE`) with its
# brace-balanced block; an unterminated block extends to the end of the
# style sheet, as CSS Syntax 3 section 5.4 closes it at end of input.
function _svg_css_drop_inert_at_rules(css::AbstractString)
    text = String(css)
    out = IOBuffer()
    position = firstindex(text)
    while true
        m = findnext(_SVG_CSS_INERT_AT_RULE_RE, text, position)
        m === nothing && break
        write(out, SubString(text, position, prevind(text, first(m))))
        open_brace = findnext('{', text, last(m))
        statement_end = findnext(';', text, last(m))
        if open_brace === nothing ||
           (statement_end !== nothing && statement_end < open_brace)
            # A block-less statement form: drop it up to its semicolon.
            statement_end === nothing && return String(take!(out))
            position = nextind(text, statement_end)
            continue
        end
        depth = 0
        k = open_brace
        close_brace = nothing
        while k <= lastindex(text)
            c = text[k]
            if c == '{'
                depth += 1
            elseif c == '}'
                depth -= 1
                if depth == 0
                    close_brace = k
                    break
                end
            end
            k = nextind(text, k)
        end
        close_brace === nothing && return String(take!(out))
        position = nextind(text, close_brace)
    end
    position <= lastindex(text) && write(out, SubString(text, position))
    return String(take!(out))
end

function _svg_css_rules(raw::AbstractString)
    rules = _SVGStyleRule[]
    order = 0
    for style_match in eachmatch(r"(?is)<\s*style\b[^>]*>(.*?)<\s*/\s*style\s*>",
                                 raw)
        # XML comments were removed with the markup; `<!--` and `-->` left in
        # CDATA are CSS CDO/CDC tokens, which a style sheet ignores (CSS
        # Syntax 3 section 5.4.1).
        css = replace(style_match.captures[1], "<![CDATA[" => "",
                      "]]>" => "", "<!--" => " ", "-->" => " ")
        css = replace(css, r"(?s)/\*.*?\*/" => "")
        css = _svg_css_drop_inert_at_rules(css)
        for block in eachmatch(r"(?s)([^{}]+)\{([^{}]*)\}", css)
            normal, important = _svg_style_declaration_sets(block.captures[2])
            filter!(kv -> kv.first in _SVG_STYLE_KEYS, normal)
            filter!(kv -> kv.first in _SVG_STYLE_KEYS, important)
            isempty(normal) && isempty(important) && continue
            selector_text = strip(block.captures[1])
            selectors = _svg_split_selector_list(selector_text)
            selectors === nothing &&
                error("SVG <style> selector list $(repr(String(selector_text))) is not supported")
            for selector in selectors
                # A pseudo-element (`::before`, ...) never matches an SVG
                # shape or container, so its rule cannot apply.
                occursin("::", selector) && continue
                parsed = _svg_selector_chain(selector)
                parsed === nothing &&
                    error("SVG <style> selector $(repr(selector)) is not supported")
                chain, combinators = parsed
                specificity = _svg_chain_specificity(chain)
                order += 1
                isempty(normal) ||
                    push!(rules, _SVGStyleRule(chain, combinators, normal,
                                               specificity, order, false))
                isempty(important) ||
                    push!(rules, _SVGStyleRule(chain, combinators, important,
                                               specificity, order, true))
            end
        end
    end
    return rules
end

function _svg_simple_selector_matches(selector::_SVGSimpleSelector, tag::String,
                                      attrs::AbstractDict)
    selector.tag !== nothing && selector.tag != lowercase(tag) && return false
    if !isempty(selector.ids)
        element_id = get(attrs, "id", "")
        all(==(element_id), selector.ids) || return false
    end
    if !isempty(selector.classes)
        classes = Set(split(get(attrs, "class", "")))
        all(cls -> cls in classes, selector.classes) || return false
    end
    for attr in selector.attributes
        value = get(attrs, attr.key, nothing)
        if attr.op === :exists
            haskey(attrs, attr.key) || return false
        elseif attr.op === :equals
            value == attr.value || return false
        elseif attr.op === :includes
            value !== nothing || return false
            !isempty(attr.value) || return false
            attr.value in split(value) || return false
        elseif attr.op === :dashmatch
            value !== nothing || return false
            if value != attr.value
                !isempty(attr.value) || return false
                startswith(value, attr.value * "-") || return false
            end
        elseif attr.op === :prefix
            value !== nothing || return false
            !isempty(attr.value) || return false
            startswith(value, attr.value) || return false
        elseif attr.op === :suffix
            value !== nothing || return false
            !isempty(attr.value) || return false
            endswith(value, attr.value) || return false
        elseif attr.op === :substring
            value !== nothing || return false
            !isempty(attr.value) || return false
            occursin(attr.value, value) || return false
        else
            return false
        end
    end
    return true
end

# Reference links avoid copying every ancestor and preceding sibling. The
# context fields are fixed at construction; only the parser's sibling state grows.
# `css` caches the declarations the document's style rules give this element:
# matching depends only on the fixed context, and the cascade asks for it once
# per property group (style, display, clip-path, mask, ...).
# `counts` is shared by all children of one parent; once the document is
# scanned it holds their totals, which `:last-child` and friends compare with.
mutable struct _SVGSiblingCounts
    count::Int
    type_counts::Dict{String,Int}
end

mutable struct _SVGElementContext
    tag::String
    attrs::Dict{String,String}
    parent::Union{Nothing,_SVGElementContext}
    previous_sibling::Union{Nothing,_SVGElementContext}
    child_index::Int
    type_index::Int
    counts::_SVGSiblingCounts
    # Matching (normal, important) declarations; see `_svg_css_attrs`.
    css::Union{Nothing,NTuple{2,Dict{String,String}}}
end

mutable struct _SVGSiblingState
    last::Union{Nothing,_SVGElementContext}
    counts::_SVGSiblingCounts
end
_SVGSiblingState() = _SVGSiblingState(nothing, _SVGSiblingCounts(0, Dict{String,Int}()))

const _SVGAncestorStack = Vector{_SVGElementContext}
const _SVGSiblingStack = Vector{_SVGSiblingState}

function _svg_element_context(tag::String, attrs::AbstractDict,
                              ancestors::_SVGAncestorStack,
                              siblings::_SVGSiblingState)
    parent = isempty(ancestors) ? nothing : ancestors[end]
    counts = siblings.counts
    return _SVGElementContext(tag,Dict{String,String}(attrs),parent,siblings.last,
                              counts.count+1,get(counts.type_counts,tag,0)+1,
                              counts,nothing)
end

function _svg_record_sibling!(siblings::_SVGSiblingState, context::_SVGElementContext)
    siblings.last = context
    siblings.counts.count = context.child_index
    siblings.counts.type_counts[context.tag] = context.type_index
    return nothing
end

function _svg_context_matches(selector::_SVGSimpleSelector,
                              context::_SVGElementContext)
    _svg_simple_selector_matches(selector, context.tag, context.attrs) ||
        return false
    return all(pseudo -> _svg_pseudo_selector_matches(pseudo, context),
               selector.pseudos)
end

function _svg_nth_matches(index::Int, a::Int, b::Int)
    index >= 1 || return false
    a == 0 && return index == b
    delta = index - b
    rem(delta, a) == 0 || return false
    return div(delta, a) >= 0
end

function _svg_selector_list_matches(raw::AbstractString,
                                    context::_SVGElementContext)
    selectors = _svg_split_selector_list(raw)
    selectors === nothing && return false
    for selector in selectors
        parsed = _svg_selector_chain(selector)
        parsed === nothing && return false
        chain, combinators = parsed
        rule = _SVGStyleRule(chain, combinators, Dict{String,String}(), (0, 0, 0), 0,
                             false)
        _svg_rule_matches(rule, context) && return true
    end
    return false
end

function _svg_pseudo_selector_matches(pseudo::_SVGPseudoSelector,
                                      context::_SVGElementContext)
    child_index = context.child_index
    type_index = context.type_index
    if pseudo.name === :root
        return context.parent === nothing
    elseif pseudo.name === :first_child
        return child_index == 1
    elseif pseudo.name === :last_child
        return child_index == context.counts.count
    elseif pseudo.name === :only_child
        return context.counts.count == 1
    elseif pseudo.name === :nth_child
        return _svg_nth_matches(child_index, pseudo.a, pseudo.b)
    elseif pseudo.name === :nth_last_child
        return _svg_nth_matches(context.counts.count - child_index + 1, pseudo.a, pseudo.b)
    elseif pseudo.name === :first_of_type
        return type_index == 1
    elseif pseudo.name === :last_of_type
        return type_index == context.counts.type_counts[context.tag]
    elseif pseudo.name === :only_of_type
        return context.counts.type_counts[context.tag] == 1
    elseif pseudo.name === :nth_of_type
        return _svg_nth_matches(type_index, pseudo.a, pseudo.b)
    elseif pseudo.name === :nth_last_of_type
        return _svg_nth_matches(context.counts.type_counts[context.tag] - type_index + 1,
                                pseudo.a, pseudo.b)
    elseif pseudo.name === :is || pseudo.name === :where
        return _svg_selector_list_matches(pseudo.argument, context)
    elseif pseudo.name === :not
        return !_svg_selector_list_matches(pseudo.argument, context)
    elseif pseudo.name === :stateful
        return false
    end
    return false
end

function _svg_rule_matches_from(rule::_SVGStyleRule, current::_SVGElementContext,
                                  selector_index::Int, failed)
    state = (selector_index,current)
    failed !== nothing && state in failed && return false
    while true
        _svg_context_matches(rule.chain[selector_index],current) || break
        selector_index == 1 && return true
        combinator = rule.combinators[selector_index-1]
        selector_index -= 1
        if combinator === :child
            current.parent === nothing && break
            current = current.parent
        elseif combinator === :adjacent
            current.previous_sibling === nothing && break
            current = current.previous_sibling
        elseif combinator === :descendant
            ancestor = current.parent
            while ancestor !== nothing
                _svg_rule_matches_from(rule,ancestor,selector_index,failed) && return true
                ancestor = ancestor.parent
            end
            break
        elseif combinator === :sibling
            sibling = current.previous_sibling
            while sibling !== nothing
                _svg_rule_matches_from(rule,sibling,selector_index,failed) && return true
                sibling = sibling.previous_sibling
            end
            break
        else
            break
        end
    end
    failed === nothing || push!(failed,state)
    return false
end

function _svg_rule_matches(rule::_SVGStyleRule, context::_SVGElementContext)
    has_choices = any(combinator -> combinator === :descendant || combinator === :sibling,
                      rule.combinators)
    failed = has_choices ? Set{Tuple{Int,_SVGElementContext}}() : nothing
    return _svg_rule_matches_from(rule,context,length(rule.chain),failed)
end

# (normal, important) declarations from `rules` that apply to the element, each
# resolved by specificity and then source order. With a document `context` the
# result is cached on it (every call for a document passes that document's
# rules); callers must not mutate it.
function _svg_css_attrs(tag::String, attrs::AbstractDict,
                        rules::Vector{_SVGStyleRule},
                        context::Union{Nothing,_SVGElementContext}=nothing)
    if context === nothing
        # A detached element: the only child of no parent.
        siblings = _SVGSiblingState()
        detached = _svg_element_context(tag, attrs, _SVGAncestorStack(), siblings)
        _svg_record_sibling!(siblings, detached)
        return _svg_css_matches(rules, detached)
    end
    cached = context.css
    cached === nothing || return cached
    out = _svg_css_matches(rules, context)
    context.css = out
    return out
end

function _svg_css_matches(rules::Vector{_SVGStyleRule}, match_context::_SVGElementContext)
    normal = Dict{String,String}()
    important = Dict{String,String}()
    isempty(rules) && return normal, important
    for rule in sort([rule for rule in rules
                      if _svg_rule_matches(rule, match_context)];
                     by=rule -> (rule.specificity, rule.order))
        out = rule.important ? important : normal
        for (key, value) in rule.declarations
            out[key] = value
        end
    end
    return normal, important
end

function _svg_numbers(raw::AbstractString)
    values = Float64[]
    for token in _svg_lex(raw, _SVG_NUMBER_RE, "SVG numeric list")
        v = parse(Float64, token)
        isfinite(v) || error("SVG numeric value must be finite")
        push!(values, v)
    end
    return values
end

function _svg_unit_interval(raw::AbstractString, key::String)
    value = _svg_length(Dict(key => raw), key)
    0.0 <= value <= 1.0 || error("SVG $key must be between 0 and 1")
    return value
end

# CSS color keywords, as three.js Color.NAMES (src/math/Color.js:6-30); 148 entries.
const _SVG_COLOR_KEYWORDS = Dict{String,UInt32}(
    "aliceblue" => 0xF0F8FF, "antiquewhite" => 0xFAEBD7, "aqua" => 0x00FFFF,
    "aquamarine" => 0x7FFFD4, "azure" => 0xF0FFFF, "beige" => 0xF5F5DC,
    "bisque" => 0xFFE4C4, "black" => 0x000000, "blanchedalmond" => 0xFFEBCD,
    "blue" => 0x0000FF, "blueviolet" => 0x8A2BE2, "brown" => 0xA52A2A,
    "burlywood" => 0xDEB887, "cadetblue" => 0x5F9EA0, "chartreuse" => 0x7FFF00,
    "chocolate" => 0xD2691E, "coral" => 0xFF7F50, "cornflowerblue" => 0x6495ED,
    "cornsilk" => 0xFFF8DC, "crimson" => 0xDC143C, "cyan" => 0x00FFFF,
    "darkblue" => 0x00008B, "darkcyan" => 0x008B8B, "darkgoldenrod" => 0xB8860B,
    "darkgray" => 0xA9A9A9, "darkgreen" => 0x006400, "darkgrey" => 0xA9A9A9,
    "darkkhaki" => 0xBDB76B, "darkmagenta" => 0x8B008B,
    "darkolivegreen" => 0x556B2F, "darkorange" => 0xFF8C00,
    "darkorchid" => 0x9932CC, "darkred" => 0x8B0000, "darksalmon" => 0xE9967A,
    "darkseagreen" => 0x8FBC8F, "darkslateblue" => 0x483D8B,
    "darkslategray" => 0x2F4F4F, "darkslategrey" => 0x2F4F4F,
    "darkturquoise" => 0x00CED1, "darkviolet" => 0x9400D3, "deeppink" => 0xFF1493,
    "deepskyblue" => 0x00BFFF, "dimgray" => 0x696969, "dimgrey" => 0x696969,
    "dodgerblue" => 0x1E90FF, "firebrick" => 0xB22222, "floralwhite" => 0xFFFAF0,
    "forestgreen" => 0x228B22, "fuchsia" => 0xFF00FF, "gainsboro" => 0xDCDCDC,
    "ghostwhite" => 0xF8F8FF, "gold" => 0xFFD700, "goldenrod" => 0xDAA520,
    "gray" => 0x808080, "green" => 0x008000, "greenyellow" => 0xADFF2F,
    "grey" => 0x808080, "honeydew" => 0xF0FFF0, "hotpink" => 0xFF69B4,
    "indianred" => 0xCD5C5C, "indigo" => 0x4B0082, "ivory" => 0xFFFFF0,
    "khaki" => 0xF0E68C, "lavender" => 0xE6E6FA, "lavenderblush" => 0xFFF0F5,
    "lawngreen" => 0x7CFC00, "lemonchiffon" => 0xFFFACD, "lightblue" => 0xADD8E6,
    "lightcoral" => 0xF08080, "lightcyan" => 0xE0FFFF,
    "lightgoldenrodyellow" => 0xFAFAD2, "lightgray" => 0xD3D3D3,
    "lightgreen" => 0x90EE90, "lightgrey" => 0xD3D3D3, "lightpink" => 0xFFB6C1,
    "lightsalmon" => 0xFFA07A, "lightseagreen" => 0x20B2AA,
    "lightskyblue" => 0x87CEFA, "lightslategray" => 0x778899,
    "lightslategrey" => 0x778899, "lightsteelblue" => 0xB0C4DE,
    "lightyellow" => 0xFFFFE0, "lime" => 0x00FF00, "limegreen" => 0x32CD32,
    "linen" => 0xFAF0E6, "magenta" => 0xFF00FF, "maroon" => 0x800000,
    "mediumaquamarine" => 0x66CDAA, "mediumblue" => 0x0000CD,
    "mediumorchid" => 0xBA55D3, "mediumpurple" => 0x9370DB,
    "mediumseagreen" => 0x3CB371, "mediumslateblue" => 0x7B68EE,
    "mediumspringgreen" => 0x00FA9A, "mediumturquoise" => 0x48D1CC,
    "mediumvioletred" => 0xC71585, "midnightblue" => 0x191970,
    "mintcream" => 0xF5FFFA, "mistyrose" => 0xFFE4E1, "moccasin" => 0xFFE4B5,
    "navajowhite" => 0xFFDEAD, "navy" => 0x000080, "oldlace" => 0xFDF5E6,
    "olive" => 0x808000, "olivedrab" => 0x6B8E23, "orange" => 0xFFA500,
    "orangered" => 0xFF4500, "orchid" => 0xDA70D6, "palegoldenrod" => 0xEEE8AA,
    "palegreen" => 0x98FB98, "paleturquoise" => 0xAFEEEE,
    "palevioletred" => 0xDB7093, "papayawhip" => 0xFFEFD5, "peachpuff" => 0xFFDAB9,
    "peru" => 0xCD853F, "pink" => 0xFFC0CB, "plum" => 0xDDA0DD,
    "powderblue" => 0xB0E0E6, "purple" => 0x800080, "rebeccapurple" => 0x663399,
    "red" => 0xFF0000, "rosybrown" => 0xBC8F8F, "royalblue" => 0x4169E1,
    "saddlebrown" => 0x8B4513, "salmon" => 0xFA8072, "sandybrown" => 0xF4A460,
    "seagreen" => 0x2E8B57, "seashell" => 0xFFF5EE, "sienna" => 0xA0522D,
    "silver" => 0xC0C0C0, "skyblue" => 0x87CEEB, "slateblue" => 0x6A5ACD,
    "slategray" => 0x708090, "slategrey" => 0x708090, "snow" => 0xFFFAFA,
    "springgreen" => 0x00FF7F, "steelblue" => 0x4682B4, "tan" => 0xD2B48C,
    "teal" => 0x008080, "thistle" => 0xD8BFD8, "tomato" => 0xFF6347,
    "turquoise" => 0x40E0D0, "violet" => 0xEE82EE, "wheat" => 0xF5DEB3,
    "white" => 0xFFFFFF, "whitesmoke" => 0xF5F5F5, "yellow" => 0xFFFF00,
    "yellowgreen" => 0x9ACD32
)

_svg_hex_color(hex::UInt32) =
    Color3(Float64((hex >> 16) & 0xff) / 255, Float64((hex >> 8) & 0xff) / 255,
           Float64(hex & 0xff) / 255)

function _svg_color_number(part::AbstractString, raw::AbstractString)
    value = tryparse(Float64, part)
    value === nothing && error("unsupported SVG color $raw")
    isfinite(value) || error("SVG color channel must be finite")
    return value
end

function _svg_color_percent(part::AbstractString, raw::AbstractString)
    endswith(part, "%") || error("unsupported SVG color $raw")
    return _svg_color_number(part[1:prevind(part, lastindex(part))], raw) / 100
end

# three.js Color.setHSL (src/math/Color.js:248-272) with its hue2rgb helper.
function _svg_hsl_color(h::Float64, s::Float64, l::Float64)
    # MathUtils.euclideanModulo (src/math/MathUtils.js), ((n % m) + m) % m;
    # its rounding differs from `mod` for some hues.
    h = rem(rem(h, 1.0) + 1.0, 1.0)
    s = clamp(s, 0.0, 1.0)
    l = clamp(l, 0.0, 1.0)
    s == 0.0 && return Color3(l, l, l)
    p = l <= 0.5 ? l * (1 + s) : l + s - l * s
    q = 2 * l - p
    function hue(t)
        t < 0 && (t += 1)
        t > 1 && (t -= 1)
        t < 1 / 6 && return q + (p - q) * 6 * t
        t < 1 / 2 && return p
        t < 2 / 3 && return q + (p - q) * 6 * (2 / 3 - t)
        return q
    end
    return Color3(hue(h + 1 / 3), hue(h), hue(h - 1 / 3))
end

# three.js SRGBToLinear (src/math/ColorManagement.js:205-209) with its
# rounded constants, so parsed colors match three.js bit for bit.
_svg_srgb_to_linear(c::Float64) =
    c < 0.04045 ? c * 0.0773993808 : (c * 0.9478672986 + 0.0521327014)^2.4
# Exact inverse of `_svg_srgb_to_linear`. three.js LinearToSRGB
# (ColorManagement.js:211-215) uses independently rounded constants and would
# not return the authored sRGB value (128/255 comes back as 0.501966).
_svg_linear_to_srgb(c::Float64) =
    c < 0.04045 * 0.0773993808 ? c / 0.0773993808 :
    (c^(1 / 2.4) - 0.0521327014) / 0.9478672986

# SVGLoader parses paint with Color.setStyle(style, SRGBColorSpace)
# (SVGLoader.js:23, 245, 2228), which converts the sRGB CSS value into the
# linear working color space (Color.js setRGB/setHSL/setHex ->
# ColorManagement.colorSpaceToWorking). SVG paint colors are therefore stored
# linear, like every other material color in Diff3D.
# Fill and stroke paint. A paint server reference (`url(#gradient)`, with or
# without a fallback) is painted white: SVGLoader skips Color.setStyle for a
# fill starting with `url` and leaves the path's Color at its white default
# (SVGLoader.js:243-245), and the stroke Color a consumer builds from
# `style.stroke` (Color.setStyle) keeps that default too.
_svg_paint(raw::AbstractString) =
    startswith(lowercase(lstrip(String(raw))), "url") ? Color3(1.0, 1.0, 1.0) : _svg_color(raw)

function _svg_color(raw::AbstractString)
    srgb = _svg_color_srgb(raw)
    srgb === nothing && return nothing
    return Color3(_svg_srgb_to_linear(srgb.r), _svg_srgb_to_linear(srgb.g),
                  _svg_srgb_to_linear(srgb.b))
end

# Parse an SVG paint color the way three.js Color.setStyle does for SVGLoader
# (src/math/Color.js:296-440): CSS keywords, #rgb / #rrggbb, rgb()/rgba() with
# numbers or percentages, and hsl()/hsla(). As in three.js, the alpha of
# rgba()/hsla() does not change the color; opacity comes from the opacity
# properties. Returns the sRGB-encoded channels.
function _svg_color_srgb(raw::AbstractString)
    s = lowercase(strip(String(raw)))
    s == "none" && return nothing
    s == "transparent" && return nothing
    keyword = get(_SVG_COLOR_KEYWORDS, s, nothing)
    keyword === nothing || return _svg_hex_color(keyword)
    if startswith(s, "#")
        hex = s[2:end]
        all(isxdigit, hex) || error("unsupported SVG color $raw")
        if ncodeunits(hex) == 3
            return Color3((parse(Int, string(ch); base=16) / 15 for ch in hex)...)
        elseif ncodeunits(hex) == 6
            return _svg_hex_color(parse(UInt32, hex; base=16))
        end
        error("unsupported SVG color $raw")
    end
    m = match(r"^(rgba?|hsla?)\((.*)\)$", s)
    m === nothing && error("unsupported SVG color $raw")
    model = m.captures[1]
    parts = strip.(split(m.captures[2], ','))
    length(parts) == 3 || length(parts) == 4 ||
        error("SVG $(model)() color needs three channels and an optional alpha")
    if length(parts) == 4
        alpha = _svg_color_number(parts[4], raw)
        0.0 <= alpha <= 1.0 || error("SVG $(model)() alpha must be between 0 and 1")
    end
    if startswith(model, "rgb")
        channels = ntuple(3) do i
            part = parts[i]
            v = endswith(part, "%") ? _svg_color_percent(part, raw) :
                _svg_color_number(part, raw) / 255
            clamp(v, 0.0, 1.0)
        end
        return Color3(channels...)
    end
    return _svg_hsl_color(_svg_color_number(parts[1], raw) / 360,
                          _svg_color_percent(parts[2], raw),
                          _svg_color_percent(parts[3], raw))
end

function _svg_cascaded_style_attrs(attrs::AbstractDict,
                                   css_rules::Vector{_SVGStyleRule},
                                   tag::String,
                                   context::Union{Nothing,_SVGElementContext},
                                   keys)
    # CSS Cascade 4 section 6.4 within the author origin, lowest first:
    # presentation attributes (SVG 2 section 6.6), normal stylesheet
    # declarations, the normal style attribute, important stylesheet
    # declarations, the important style attribute.
    local_attrs = Dict{String,String}()
    for key in keys
        haskey(attrs, key) && (local_attrs[key] = attrs[key])
    end
    css_normal, css_important = _svg_css_attrs(tag, attrs, css_rules, context)
    inline_normal, inline_important = haskey(attrs, "style") ?
                                      _svg_style_declaration_sets(attrs["style"]) :
                                      (nothing, nothing)
    for layer in (css_normal, inline_normal, css_important, inline_important)
        layer === nothing && continue
        for (key, value) in layer
            key in keys && (local_attrs[key] = value)
        end
    end
    return local_attrs
end

function _svg_style_from_attrs(parent::SVGStyle, attrs::AbstractDict,
                               css_rules::Vector{_SVGStyleRule}=_SVGStyleRule[],
                               tag::String="",
                               context::Union{Nothing,_SVGElementContext}=nothing;
                               viewport::Union{Nothing,NTuple{2,Float64}}=nothing)
    local_attrs = _svg_cascaded_style_attrs(attrs, css_rules, tag, context,
                                            _SVG_STYLE_KEYS)
    fill = haskey(local_attrs, "fill") ? _svg_paint(local_attrs["fill"]) : parent.fill
    stroke = haskey(local_attrs, "stroke") ? _svg_paint(local_attrs["stroke"]) : parent.stroke
    stroke_width = haskey(local_attrs, "stroke-width") ?
                   _svg_length(local_attrs, "stroke-width"; viewport) :
                   parent.stroke_width
    opacity = haskey(local_attrs, "opacity") ?
              _svg_unit_interval(local_attrs["opacity"], "opacity") : parent.opacity
    fill_opacity = haskey(local_attrs, "fill-opacity") ?
                   _svg_unit_interval(local_attrs["fill-opacity"], "fill-opacity") :
                   parent.fill_opacity
    stroke_opacity = haskey(local_attrs, "stroke-opacity") ?
                     _svg_unit_interval(local_attrs["stroke-opacity"], "stroke-opacity") :
                     parent.stroke_opacity
    dasharray = haskey(local_attrs, "stroke-dasharray") ?
                _svg_dasharray(local_attrs["stroke-dasharray"]) :
                copy(parent.stroke_dasharray)
    dashoffset = haskey(local_attrs, "stroke-dashoffset") ?
                 _svg_length(local_attrs, "stroke-dashoffset"; viewport) :
                 parent.stroke_dashoffset
    linecap = haskey(local_attrs, "stroke-linecap") ?
              _svg_linecap(local_attrs["stroke-linecap"]) :
              parent.stroke_linecap
    linejoin = haskey(local_attrs, "stroke-linejoin") ?
               _svg_linejoin(local_attrs["stroke-linejoin"]) :
               parent.stroke_linejoin
    miterlimit = haskey(local_attrs, "stroke-miterlimit") ?
                 _svg_miterlimit(local_attrs["stroke-miterlimit"]) :
                 parent.stroke_miterlimit
    fill_rule = haskey(local_attrs, "fill-rule") ?
                _svg_fill_rule(local_attrs["fill-rule"]) :
                parent.fill_rule
    stroke_width >= 0.0 || error("SVG stroke-width must be non-negative")
    return SVGStyle(fill, stroke, stroke_width, opacity, fill_opacity,
                    stroke_opacity, dasharray, dashoffset, linecap, linejoin,
                    miterlimit, fill_rule)
end

function _svg_display_visibility(parent_display::Bool, parent_visibility::Symbol,
                                 attrs::AbstractDict,
                                 css_rules::Vector{_SVGStyleRule},
                                 tag::String,
                                 context::Union{Nothing,_SVGElementContext})
    local_attrs = _svg_cascaded_style_attrs(attrs, css_rules, tag, context,
                                            ("display", "visibility"))
    display = lowercase(strip(get(local_attrs, "display", "")))
    display_ok = parent_display && display != "none"
    visibility = parent_visibility
    if haskey(local_attrs, "visibility")
        raw = lowercase(strip(local_attrs["visibility"]))
        if raw == "hidden" || raw == "collapse"
            visibility = :hidden
        elseif raw == "visible"
            visibility = :visible
        elseif raw == "inherit" || raw == ""
            visibility = parent_visibility
        else
            error("unsupported SVG visibility $raw")
        end
    end
    return display_ok, visibility
end

# Pixels per absolute unit at three.js SVGLoader's default 90 DPI
# (SVGLoader.js:83, 1527-1622: unitConversion[unit]["in"] * defaultDPI).
_svg_unit_scale(unit::Nothing) = 1.0
function _svg_unit_scale(unit::AbstractString)
    unit == "px" && return 1.0
    unit == "in" && return 90.0
    unit == "mm" && return (1 / 25.4) * 90.0
    unit == "cm" && return (1 / 2.54) * 90.0
    unit == "pt" && return (1 / 72) * 90.0
    unit == "pc" && return (1 / 6) * 90.0
    error("unsupported SVG length unit $unit")
end

const _SVG_X_LENGTH_KEYS = ("x", "x1", "x2", "cx", "width", "rx")
const _SVG_Y_LENGTH_KEYS = ("y", "y1", "y2", "cy", "height", "ry")

# Reference length of a percentage (SVG 1.1 section 7.10): the viewport width
# for horizontal lengths, its height for vertical ones, and
# sqrt((w^2 + h^2) / 2) for the others (r, stroke-width, stroke-dashoffset).
function _svg_percent_reference(key::String, viewport::NTuple{2,Float64})
    w, h = viewport
    key in _SVG_X_LENGTH_KEYS && return w
    key in _SVG_Y_LENGTH_KEYS && return h
    return sqrt((w * w + h * h) / 2)
end

# `viewport` is the size of the user coordinate system that percentages refer
# to; without one a percentage is an error.
function _svg_length(attrs::AbstractDict, key::String, default::Real=0.0;
                     viewport::Union{Nothing,NTuple{2,Float64}}=nothing)
    raw = get(attrs, key, nothing)
    raw === nothing && return Float64(default)
    m = match(r"^\s*([-+]?(?:(?:\d+\.\d*)|(?:\.\d+)|(?:\d+))(?:[eE][-+]?\d+)?)\s*(px|mm|cm|in|pt|pc|%)?\s*$",
              raw)
    m === nothing && error("unsupported SVG length for $key")
    if m.captures[2] == "%"
        viewport === nothing &&
            error("SVG percentage length for $key is not supported here")
        reference = _svg_percent_reference(key, viewport)
        reference > 0.0 ||
            error("SVG percentage length for $key needs a root viewport size (width/height or viewBox)")
        v = parse(Float64, m.captures[1]) / 100 * reference
    else
        v = parse(Float64, m.captures[1]) * _svg_unit_scale(m.captures[2])
    end
    isfinite(v) || error("SVG length for $key must be finite")
    return v
end

function _svg_dasharray(raw::AbstractString)
    lowercase(strip(String(raw))) == "none" && return Float64[]
    values = Float64[]
    for token in _svg_lex(raw,
                          r"[-+]?(?:(?:\d+\.\d*)|(?:\.\d+)|(?:\d+))(?:[eE][-+]?\d+)?(?:px)?",
                          "SVG stroke-dasharray")
        value = endswith(token, "px") ? token[1:prevind(token, lastindex(token), 2)] : token
        dash = parse(Float64, value)
        isfinite(dash) || error("SVG stroke-dasharray values must be finite")
        dash >= 0.0 || error("SVG stroke-dasharray values must be non-negative")
        push!(values, dash)
    end
    isempty(values) && return Float64[]
    all(iszero, values) && return Float64[]
    isodd(length(values)) && append!(values, copy(values))
    return values
end

function _svg_linecap(raw::AbstractString)
    value = lowercase(strip(String(raw)))
    value == "butt" && return :butt
    value == "round" && return :round
    value == "square" && return :square
    # SVGLoader copies any other value (such as an editor's "undefined") and
    # strokes it as butt, the default branch of addCapGeometry
    # (SVGLoader.js:3069-3073).
    return :butt
end

function _svg_linejoin(raw::AbstractString)
    value = lowercase(strip(String(raw)))
    value == "miter" && return :miter
    value == "round" && return :round
    value == "bevel" && return :bevel
    value == "miter-clip" && return :miter_clip
    # SVGLoader copies any other value and joins it as a miter, the default
    # branch of its join switch (SVGLoader.js:2509-2546).
    return :miter
end

function _svg_fill_rule(raw::AbstractString)
    value = lowercase(strip(String(raw)))
    value == "nonzero" && return :nonzero
    value == "evenodd" && return :evenodd
    error("unsupported SVG fill-rule $raw")
end

function _svg_miterlimit(raw::AbstractString)
    value = _svg_length(Dict("stroke-miterlimit" => raw), "stroke-miterlimit")
    value >= 1.0 || error("SVG stroke-miterlimit must be at least 1")
    return value
end

function _svg_root_size(root_attrs::AbstractDict)
    view_box = get(root_attrs, "viewbox", nothing)
    view_numbers = view_box === nothing ? Float64[] : _svg_numbers(view_box)
    (!isempty(view_numbers) && length(view_numbers) != 4) &&
        error("SVG viewBox must contain four numbers")
    view_size = length(view_numbers) == 4 ? (view_numbers[3], view_numbers[4]) : nothing
    return _svg_root_dimension(root_attrs, "width", view_size, 1),
           _svg_root_dimension(root_attrs, "height", view_size, 2)
end

# A root percentage refers to the embedding viewport, which a standalone file
# does not have; the viewBox gives the document's own size, so 100% is the
# viewBox size. Without a viewBox the size stays unknown (0), as when the
# attribute is absent.
function _svg_root_dimension(root_attrs::AbstractDict, key::String,
                             view_size::Union{Nothing,NTuple{2,Float64}}, axis::Int)
    raw = get(root_attrs, key, nothing)
    if raw === nothing || (view_size === nothing && endswith(strip(raw), "%"))
        return view_size === nothing ? 0.0 : view_size[axis]
    end
    return _svg_length(root_attrs, key; viewport=view_size)
end

function _svg_root_reference_bbox(root_attrs::AbstractDict, width::Float64,
                                  height::Float64)
    view_box = get(root_attrs, "viewbox", nothing)
    if view_box !== nothing
        values = _svg_numbers(view_box)
        length(values) == 4 || error("SVG viewBox must contain four numbers")
        values[3] > 0.0 && values[4] > 0.0 ||
            error("SVG viewBox width/height must be positive")
        return (values[1], values[2], values[1] + values[3],
                values[2] + values[4])
    end
    return (0.0, 0.0, width, height)
end

function _svg_curve_segments(curve_segments::Integer)
    curve_segments > 0 || throw(ArgumentError("curve_segments must be positive"))
    curve_segments <= _GEOMETRY_MAX_SUBDIVISIONS ||
        throw(ArgumentError("curve_segments is too large"))
    return Int(curve_segments)
end

function _svg_circle_segments(circle_segments::Integer)
    circle_segments >= 3 || throw(ArgumentError("circle_segments must be at least 3"))
    circle_segments <= _GEOMETRY_MAX_SUBDIVISIONS ||
        throw(ArgumentError("circle_segments is too large"))
    return Int(circle_segments)
end

function _svg_points(raw::AbstractString)
    values = _svg_numbers(raw)
    iseven(length(values)) || error("SVG points attribute must contain x/y pairs")
    points = Vec2{Float64}[]
    for i in 1:2:length(values)
        push!(points, Vec2(values[i], values[i + 1]))
    end
    return points
end

function _svg_rect(attrs::AbstractDict, segments::Int,
                   viewport::Union{Nothing,NTuple{2,Float64}}=nothing)
    x = _svg_length(attrs, "x", 0.0; viewport)
    y = _svg_length(attrs, "y", 0.0; viewport)
    w = _svg_length(attrs, "width", 0.0; viewport)
    h = _svg_length(attrs, "height", 0.0; viewport)
    w < 0.0 && error("SVG rect width must be non-negative")
    h < 0.0 && error("SVG rect height must be non-negative")
    (w == 0.0 || h == 0.0) && return nothing
    has_rx = haskey(attrs, "rx")
    has_ry = haskey(attrs, "ry")
    rx = has_rx ? _svg_length(attrs, "rx"; viewport) :
         (has_ry ? _svg_length(attrs, "ry"; viewport) : 0.0)
    ry = has_ry ? _svg_length(attrs, "ry"; viewport) : rx
    rx < 0.0 && error("SVG rect radius must be non-negative")
    ry < 0.0 && error("SVG rect radius must be non-negative")
    rx = min(rx, w / 2.0)
    ry = min(ry, h / 2.0)
    if rx > 0.0 && ry > 0.0
        points = Vec2{Float64}[]
        function push_point!(p::Vec2{Float64})
            if isempty(points) ||
               hypot(points[end].x - p.x, points[end].y - p.y) > 1e-9
                push!(points, p)
            end
            return nothing
        end
        function push_arc!(cx::Float64, cy::Float64, start_angle, stop_angle)
            for step in 1:segments
                t = step / Float64(segments)
                θ = start_angle + (stop_angle - start_angle) * t
                push_point!(Vec2(cx + rx * cos(θ), cy + ry * sin(θ)))
            end
            return nothing
        end
        push_point!(Vec2(x + rx, y))
        push_point!(Vec2(x + w - rx, y))
        push_arc!(x + w - rx, y + ry, -π / 2.0, 0.0)
        push_point!(Vec2(x + w, y + h - ry))
        push_arc!(x + w - rx, y + h - ry, 0.0, π / 2.0)
        push_point!(Vec2(x + rx, y + h))
        push_arc!(x + rx, y + h - ry, π / 2.0, π)
        push_point!(Vec2(x, y + ry))
        push_arc!(x + rx, y + ry, π, 3π / 2.0)
        if length(points) > 1 &&
           hypot(points[end].x - points[1].x,
                 points[end].y - points[1].y) <= 1e-9
            pop!(points)
        end
        return SVGPath(:rect, points, true)
    end
    return SVGPath(:rect, [Vec2(x, y), Vec2(x + w, y),
                           Vec2(x + w, y + h), Vec2(x, y + h)], true)
end

function _svg_line(attrs::AbstractDict,
                   viewport::Union{Nothing,NTuple{2,Float64}}=nothing)
    x1 = _svg_length(attrs, "x1", 0.0; viewport)
    y1 = _svg_length(attrs, "y1", 0.0; viewport)
    x2 = _svg_length(attrs, "x2", 0.0; viewport)
    y2 = _svg_length(attrs, "y2", 0.0; viewport)
    a = Vec2(x1, y1)
    b = Vec2(x2, y2)
    a == b && return nothing
    return SVGPath(:line, [a, b], false)
end

function _svg_ellipse_points(cx::Float64, cy::Float64, rx::Float64, ry::Float64,
                             segments::Int)
    rx < 0.0 && error("SVG radius must be non-negative")
    ry < 0.0 && error("SVG radius must be non-negative")
    (rx == 0.0 || ry == 0.0) && return Vec2{Float64}[]
    return [Vec2(cx + rx * cos(2π * i / segments),
                 cy + ry * sin(2π * i / segments)) for i in 0:segments-1]
end

_svg_identity_transform() = (1.0, 0.0, 0.0, 1.0, 0.0, 0.0)

function _svg_compose_transform(a, b)
    aa, ab, ac, ad, ae, af = a
    ba, bb, bc, bd, be, bf = b
    return (aa * ba + ac * bb,
            ab * ba + ad * bb,
            aa * bc + ac * bd,
            ab * bc + ad * bd,
            aa * be + ac * bf + ae,
            ab * be + ad * bf + af)
end

function _svg_apply_transform(t, p::Vec2{Float64})
    a, b, c, d, e, f = t
    return Vec2(a * p.x + c * p.y + e, b * p.x + d * p.y + f)
end

function _svg_transform_path(path::SVGPath, t)
    t == _svg_identity_transform() && return path
    # Stroke lengths are user-space lengths, while the points move to the root
    # frame. three.js SVGLoader.js:254 scales strokeWidth by
    # getTransformScale (sqrt|det|, SVGLoader.js:2040-2046); dash lengths
    # scale the same way.
    a, b, c, d = t
    scale = sqrt(abs(a * d - b * c))
    style = path.style
    if scale != 1.0
        style = SVGStyle(style.fill, style.stroke, style.stroke_width * scale,
                         style.opacity, style.fill_opacity, style.stroke_opacity,
                         style.stroke_dasharray .* scale,
                         style.stroke_dashoffset * scale, style.stroke_linecap,
                         style.stroke_linejoin, style.stroke_miterlimit,
                         style.fill_rule)
    end
    return SVGPath(path.tag, [_svg_apply_transform(t, p) for p in path.points],
                   path.closed, style, path.element_id)
end

_svg_style_path(path::SVGPath, style::SVGStyle) =
    SVGPath(path.tag, path.points, path.closed, style, path.element_id)

_svg_element_path(path::SVGPath, element_id::Int) =
    SVGPath(path.tag, path.points, path.closed, path.style, element_id)

function _svg_local_href_id(attrs::AbstractDict)
    raw = get(attrs, "href", get(attrs, "xlink:href", nothing))
    raw === nothing && return nothing
    value = strip(String(raw))
    isempty(value) && return nothing
    startswith(value, "#") && return value[nextind(value, firstindex(value)):end]
    error("unsupported SVG use reference $value")
end

function _svg_clip_path_units(attrs::AbstractDict)
    raw = lowercase(strip(get(attrs, "clippathunits", "userSpaceOnUse")))
    raw == "userspaceonuse" && return :userSpaceOnUse
    raw == "objectboundingbox" && return :objectBoundingBox
    error("unsupported SVG clipPathUnits $raw")
end

function _svg_mask_content_units(attrs::AbstractDict)
    raw = lowercase(strip(get(attrs, "maskcontentunits", "userSpaceOnUse")))
    raw == "userspaceonuse" && return :userSpaceOnUse
    raw == "objectboundingbox" && return :objectBoundingBox
    error("unsupported SVG maskContentUnits $raw")
end

function _svg_mask_type(attrs::AbstractDict,
                        css_rules::Vector{_SVGStyleRule},
                        tag::String,
                        context::Union{Nothing,_SVGElementContext})
    local_attrs = _svg_cascaded_style_attrs(attrs, css_rules, tag, context,
                                            ("mask-type",))
    raw = lowercase(strip(get(local_attrs, "mask-type", "luminance")))
    raw == "luminance" && return :luminance
    raw == "alpha" && return :alpha
    error("unsupported SVG mask-type $raw")
end

function _svg_clip_spec(kind::Symbol; id::Union{Nothing,AbstractString}=nothing,
                        inset::NTuple{4,_SVGInsetValue}=_SVG_ZERO_INSET,
                        rect::NTuple{4,_SVGRectEdge}=_SVG_ZERO_RECT,
                        xywh::NTuple{4,_SVGInsetValue}=_SVG_ZERO_INSET,
                        corners::NTuple{4,_SVGCornerRadii}=_SVG_ZERO_CORNERS,
                        radius::_SVGShapeRadius=_SVG_CLOSEST_SIDE_RADIUS,
                        radii::NTuple{2,_SVGShapeRadius}=(_SVG_CLOSEST_SIDE_RADIUS,
                                                          _SVG_CLOSEST_SIDE_RADIUS),
                        position::NTuple{2,_SVGInsetValue}=_SVG_DEFAULT_POSITION,
                        points::Vector{NTuple{2,_SVGInsetValue}}=NTuple{2,_SVGInsetValue}[],
                        polygon_round::Float64=0.0,
                        path_loops::Vector{Vector{Vec2{Float64}}}=Vector{Vec2{Float64}}[],
                        path_fill_rule::Symbol=:nonzero,
                        reference_box::Symbol=:fillBox,
                        segments::Int=32)
    return _SVGClipSpec(kind, id === nothing ? nothing : String(id), inset,
                        rect, xywh, corners, radius, radii, position, points,
                        polygon_round, path_loops, path_fill_rule, reference_box,
                        segments)
end

function _svg_clip_spec_reference_box(spec::_SVGClipSpec, reference_box::Symbol)
    return _SVGClipSpec(spec.kind, spec.id, spec.inset, spec.rect, spec.xywh,
                        spec.corners, spec.radius, spec.radii, spec.position,
                        spec.points, spec.polygon_round, spec.path_loops,
                        spec.path_fill_rule, reference_box, spec.segments)
end

_svg_url_clip_spec(id::AbstractString, circle_segments::Int) =
    _svg_clip_spec(:url; id, segments=circle_segments)
_svg_inset_clip_spec(inset::NTuple{4,_SVGInsetValue},
                     corners::NTuple{4,_SVGCornerRadii},
                     circle_segments::Int) =
    _svg_clip_spec(:inset; inset, corners, segments=circle_segments)
_svg_rect_clip_spec(rect::NTuple{4,_SVGRectEdge},
                    corners::NTuple{4,_SVGCornerRadii},
                    circle_segments::Int) =
    _svg_clip_spec(:rect; rect, corners, segments=circle_segments)
_svg_xywh_clip_spec(xywh::NTuple{4,_SVGInsetValue},
                    corners::NTuple{4,_SVGCornerRadii},
                    circle_segments::Int) =
    _svg_clip_spec(:xywh; xywh, corners, segments=circle_segments)
_svg_circle_clip_spec(radius::_SVGShapeRadius,
                      position::NTuple{2,_SVGInsetValue},
                      circle_segments::Int) =
    _svg_clip_spec(:circle; radius, position, segments=circle_segments)
_svg_ellipse_clip_spec(radii::NTuple{2,_SVGShapeRadius},
                       position::NTuple{2,_SVGInsetValue},
                       circle_segments::Int) =
    _svg_clip_spec(:ellipse; radii, position, segments=circle_segments)
_svg_polygon_clip_spec(points::Vector{NTuple{2,_SVGInsetValue}},
                       polygon_round::Float64,
                       circle_segments::Int) =
    _svg_clip_spec(:polygon; points, polygon_round, segments=circle_segments)
_svg_path_clip_spec(path_loops::Vector{Vector{Vec2{Float64}}},
                    fill_rule::Symbol,
                    circle_segments::Int) =
    _svg_clip_spec(:path; path_loops, path_fill_rule=fill_rule,
                   segments=circle_segments)

const _SVG_LENGTH_PERCENT_RE =
    r"^([-+]?(?:(?:\d+\.\d*)|(?:\.\d+)|(?:\d+))(?:[eE][-+]?\d+)?)(%|px)?$"

function _svg_length_percentage_value(raw::AbstractString,
                                      context::AbstractString;
                                      nonnegative::Bool=false)
    value = strip(String(raw))
    m = match(_SVG_LENGTH_PERCENT_RE, value)
    m === nothing && error("unsupported $context $raw")
    amount = parse(Float64, m.captures[1])
    isfinite(amount) || error("$context must be finite")
    nonnegative && amount < 0.0 && error("$context must be non-negative")
    return _SVGInsetValue(amount, m.captures[2] == "%")
end

_svg_inset_value(raw::AbstractString) =
    _svg_length_percentage_value(raw, "SVG clip-path inset value")

function _svg_basic_shape_value_tokens(raw::AbstractString)
    return split(replace(replace(strip(String(raw)), "," => " "), "/" => " / "))
end

function _svg_rectangular_round_tokens(raw::AbstractString,
                                       context::AbstractString)
    tokens = _svg_basic_shape_value_tokens(raw)
    round_indexes = findall(token -> lowercase(String(token)) == "round", tokens)
    length(round_indexes) > 1 && error("$context contains multiple round keywords")
    isempty(round_indexes) && return tokens, _SVG_ZERO_CORNERS
    round_index = only(round_indexes)
    round_index == length(tokens) && error("$context round corners are missing")
    main = tokens[1:(round_index - 1)]
    corners = _svg_corner_radii(tokens[(round_index + 1):end], context)
    return main, corners
end

function _svg_radius_values(tokens::Vector{SubString{String}},
                            context::AbstractString)
    1 <= length(tokens) <= 4 || error("$context needs one to four radius values")
    values = [_svg_length_percentage_value(token, "$context radius";
                                           nonnegative=true)
              for token in tokens]
    top_left = values[1]
    top_right = length(values) >= 2 ? values[2] : values[1]
    bottom_right = length(values) >= 3 ? values[3] : values[1]
    bottom_left = length(values) >= 4 ? values[4] : top_right
    return (top_left, top_right, bottom_right, bottom_left)
end

function _svg_corner_radii(tokens::Vector{SubString{String}},
                           context::AbstractString)
    slash_indexes = findall(token -> String(token) == "/", tokens)
    length(slash_indexes) > 1 && error("$context round corners contain multiple slashes")
    if isempty(slash_indexes)
        x_values = _svg_radius_values(tokens, context)
        y_values = x_values
    else
        slash_index = only(slash_indexes)
        (slash_index > 1 && slash_index < length(tokens)) ||
            error("$context round corners need radii on both sides of /")
        x_values = _svg_radius_values(tokens[1:(slash_index - 1)], context)
        y_values = _svg_radius_values(tokens[(slash_index + 1):end], context)
    end
    return (_SVGCornerRadii(x_values[1], y_values[1]),
            _SVGCornerRadii(x_values[2], y_values[2]),
            _SVGCornerRadii(x_values[3], y_values[3]),
            _SVGCornerRadii(x_values[4], y_values[4]))
end

function _svg_inset_values(raw::AbstractString)
    tokens, corners = _svg_rectangular_round_tokens(raw, "SVG clip-path inset")
    1 <= length(tokens) <= 4 || error("SVG clip-path inset needs 1 to 4 values")
    values = [_svg_inset_value(token) for token in tokens]
    top = values[1]
    right = length(values) >= 2 ? values[2] : values[1]
    bottom = length(values) >= 3 ? values[3] : values[1]
    left = length(values) >= 4 ? values[4] : right
    return (top, right, bottom, left), corners
end

function _svg_rect_edge_value(raw::AbstractString)
    value = lowercase(strip(String(raw)))
    value == "auto" && return _SVG_AUTO_RECT_EDGE
    return _SVGRectEdge(_svg_length_percentage_value(raw,
                                                     "SVG clip-path rect value"),
                        false)
end

function _svg_rect_clip_spec(raw::AbstractString, circle_segments::Int)
    tokens, corners = _svg_rectangular_round_tokens(raw, "SVG clip-path rect")
    length(tokens) == 4 || error("SVG clip-path rect needs four values")
    rect = (_svg_rect_edge_value(tokens[1]), _svg_rect_edge_value(tokens[2]),
            _svg_rect_edge_value(tokens[3]), _svg_rect_edge_value(tokens[4]))
    return _svg_rect_clip_spec(rect, corners, circle_segments)
end

function _svg_xywh_clip_spec(raw::AbstractString, circle_segments::Int)
    tokens, corners = _svg_rectangular_round_tokens(raw, "SVG clip-path xywh")
    length(tokens) == 4 || error("SVG clip-path xywh needs four values")
    x = _svg_length_percentage_value(tokens[1], "SVG clip-path xywh x value")
    y = _svg_length_percentage_value(tokens[2], "SVG clip-path xywh y value")
    width = _svg_length_percentage_value(tokens[3],
                                         "SVG clip-path xywh width";
                                         nonnegative=true)
    height = _svg_length_percentage_value(tokens[4],
                                          "SVG clip-path xywh height";
                                          nonnegative=true)
    return _svg_xywh_clip_spec((x, y, width, height), corners, circle_segments)
end

function _svg_shape_radius(raw::AbstractString, context::AbstractString)
    value = lowercase(strip(String(raw)))
    value == "closest-side" && return _SVGShapeRadius(:closest_side,
                                                      _SVG_ZERO_INSET_VALUE)
    value == "farthest-side" && return _SVGShapeRadius(:farthest_side,
                                                       _SVG_ZERO_INSET_VALUE)
    return _SVGShapeRadius(:length,
                           _svg_length_percentage_value(raw, context;
                                                        nonnegative=true))
end

function _svg_basic_shape_tokens(raw::AbstractString, context::AbstractString)
    value = strip(String(raw))
    isempty(value) && return String[]
    occursin(',', value) && error("$context contains unsupported comma syntax")
    return String.(split(value))
end

function _svg_split_basic_shape_at(tokens::Vector{String},
                                   context::AbstractString)
    at_positions = findall(token -> lowercase(token) == "at", tokens)
    length(at_positions) > 1 && error("$context contains multiple at keywords")
    if isempty(at_positions)
        return tokens, String[]
    end
    at_index = only(at_positions)
    at_index == length(tokens) && error("$context position is missing")
    return tokens[1:(at_index - 1)], tokens[(at_index + 1):end]
end

function _svg_position_axis(token::AbstractString)
    value = lowercase(strip(String(token)))
    value in ("left", "x-start") && return :x
    value in ("right", "x-end") && return :x
    value in ("top", "y-start") && return :y
    value in ("bottom", "y-end") && return :y
    value == "center" && return :both
    match(_SVG_LENGTH_PERCENT_RE, value) !== nothing && return :length
    return nothing
end

function _svg_position_value(token::AbstractString, axis::Symbol)
    value = lowercase(strip(String(token)))
    if axis === :x
        (value == "left" || value == "x-start") &&
            return _SVGInsetValue(0.0, true)
        (value == "right" || value == "x-end") &&
            return _SVGInsetValue(100.0, true)
    elseif axis === :y
        (value == "top" || value == "y-start") &&
            return _SVGInsetValue(0.0, true)
        (value == "bottom" || value == "y-end") &&
            return _SVGInsetValue(100.0, true)
    end
    value == "center" && return _SVG_CENTER_VALUE
    return _svg_length_percentage_value(token,
                                        "SVG clip-path basic-shape position value")
end

function _svg_basic_shape_position(tokens::Vector{String},
                                   context::AbstractString)
    isempty(tokens) && return _SVG_DEFAULT_POSITION
    length(tokens) <= 2 ||
        error("$context supports one- or two-value positions")
    axes = [_svg_position_axis(token) for token in tokens]
    any(axis -> axis === nothing, axes) &&
        error("unsupported SVG clip-path basic-shape position $(join(tokens, " "))")
    if length(tokens) == 1
        axis = axes[1]
        if axis === :y
            return (_SVG_CENTER_VALUE, _svg_position_value(tokens[1], :y))
        else
            return (_svg_position_value(tokens[1], :x), _SVG_CENTER_VALUE)
        end
    end

    a1, a2 = axes
    if (a1 === :x || a1 === :both) && (a2 === :y || a2 === :both)
        return (_svg_position_value(tokens[1], :x),
                _svg_position_value(tokens[2], :y))
    elseif a1 === :y && (a2 === :x || a2 === :both)
        return (_svg_position_value(tokens[2], :x),
                _svg_position_value(tokens[1], :y))
    elseif a1 === :length && (a2 === :length || a2 === :y || a2 === :both)
        return (_svg_position_value(tokens[1], :x),
                _svg_position_value(tokens[2], :y))
    elseif (a1 === :x || a1 === :both) && a2 === :length
        return (_svg_position_value(tokens[1], :x),
                _svg_position_value(tokens[2], :y))
    elseif a1 === :y && a2 === :length
        return (_svg_position_value(tokens[2], :x),
                _svg_position_value(tokens[1], :y))
    end
    error("unsupported SVG clip-path basic-shape position $(join(tokens, " "))")
end

function _svg_circle_clip_spec(raw::AbstractString, circle_segments::Int)
    tokens = _svg_basic_shape_tokens(raw, "SVG clip-path circle")
    radius_tokens, position_tokens = _svg_split_basic_shape_at(tokens,
                                                               "SVG clip-path circle")
    length(radius_tokens) <= 1 ||
        error("SVG clip-path circle needs zero or one radius")
    radius = isempty(radius_tokens) ? _SVG_CLOSEST_SIDE_RADIUS :
             _svg_shape_radius(radius_tokens[1],
                               "SVG clip-path circle radius")
    position = _svg_basic_shape_position(position_tokens,
                                         "SVG clip-path circle")
    return _svg_circle_clip_spec(radius, position, circle_segments)
end

function _svg_ellipse_clip_spec(raw::AbstractString, circle_segments::Int)
    tokens = _svg_basic_shape_tokens(raw, "SVG clip-path ellipse")
    radius_tokens, position_tokens = _svg_split_basic_shape_at(tokens,
                                                               "SVG clip-path ellipse")
    radii = if isempty(radius_tokens)
        (_SVG_CLOSEST_SIDE_RADIUS, _SVG_CLOSEST_SIDE_RADIUS)
    elseif length(radius_tokens) == 1
        radius = _svg_shape_radius(radius_tokens[1],
                                   "SVG clip-path ellipse radius")
        radius.kind === :length &&
            error("SVG clip-path ellipse needs zero, one keyword, or two radii")
        (radius, radius)
    elseif length(radius_tokens) == 2
        (_svg_shape_radius(radius_tokens[1],
                           "SVG clip-path ellipse x radius"),
         _svg_shape_radius(radius_tokens[2],
                           "SVG clip-path ellipse y radius"))
    else
        error("SVG clip-path ellipse needs zero, one keyword, or two radii")
    end
    position = _svg_basic_shape_position(position_tokens,
                                         "SVG clip-path ellipse")
    return _svg_ellipse_clip_spec(radii, position, circle_segments)
end

function _svg_polygon_round_value(raw::AbstractString)
    radius = _svg_length_percentage_value(raw, "SVG clip-path polygon round radius";
                                          nonnegative=true)
    radius.percent &&
        error("SVG clip-path polygon round radius must be a length")
    return radius.value
end

function _svg_polygon_header!(raw_points::Vector{String})
    isempty(raw_points) && error("SVG clip-path polygon needs at least three points")
    tokens = _svg_basic_shape_value_tokens(raw_points[1])
    isempty(tokens) && error("SVG clip-path polygon contains an empty component")
    head = lowercase(String(tokens[1]))
    is_header = head == "nonzero" || head == "evenodd" || head == "round"
    is_header || return 0.0

    index = 1
    if head == "nonzero" || head == "evenodd"
        index += 1
    end
    polygon_round = 0.0
    if index <= length(tokens) && lowercase(String(tokens[index])) == "round"
        index += 1
        index <= length(tokens) ||
            error("SVG clip-path polygon round radius is missing")
        polygon_round = _svg_polygon_round_value(tokens[index])
        index += 1
    end
    index > length(tokens) ||
        error("unsupported SVG clip-path polygon header $(raw_points[1])")
    popfirst!(raw_points)
    return polygon_round
end

function _svg_polygon_clip_spec(raw::AbstractString, circle_segments::Int)
    value = strip(String(raw))
    raw_points = String.(strip.(split(value, ",")))
    filter!(!isempty, raw_points)
    isempty(raw_points) && error("SVG clip-path polygon needs at least three points")
    polygon_round = _svg_polygon_header!(raw_points)
    length(raw_points) >= 3 ||
        error("SVG clip-path polygon needs at least three points")
    points = NTuple{2,_SVGInsetValue}[]
    for raw_point in raw_points
        tokens = _svg_basic_shape_tokens(raw_point,
                                         "SVG clip-path polygon point")
        length(tokens) == 2 ||
            error("SVG clip-path polygon points need x/y pairs")
        push!(points, (_svg_length_percentage_value(tokens[1],
                                                    "SVG clip-path polygon point value"),
                       _svg_length_percentage_value(tokens[2],
                                                    "SVG clip-path polygon point value")))
    end
    return _svg_polygon_clip_spec(points, polygon_round, circle_segments)
end

function _svg_split_css_function_args(raw::AbstractString, context::AbstractString)
    args = String[]
    buf = IOBuffer()
    active_quote = nothing
    escaped = false

    function push_arg!()
        arg = String(strip(String(take!(buf))))
        isempty(arg) && error("$context contains an empty argument")
        push!(args, arg)
        return nothing
    end

    for ch in String(raw)
        if active_quote !== nothing
            print(buf, ch)
            if escaped
                escaped = false
            elseif ch == '\\'
                escaped = true
            elseif ch == active_quote
                active_quote = nothing
            end
        elseif ch == '"' || ch == '\''
            active_quote = ch
            print(buf, ch)
        elseif ch == ','
            push_arg!()
        else
            print(buf, ch)
        end
    end
    active_quote === nothing || error("$context contains an unterminated string")
    escaped && error("$context contains an unterminated escape")
    push_arg!()
    return args
end

function _svg_css_string(raw::AbstractString, context::AbstractString)
    value = strip(String(raw))
    ncodeunits(value) >= 2 || error("$context needs a quoted path string")
    quote_char = value[firstindex(value)]
    (quote_char == '"' || quote_char == '\'') || error("$context needs a quoted path string")
    value[lastindex(value)] == quote_char || error("$context contains an unterminated string")
    buf = IOBuffer()
    escaped = false
    lo = nextind(value, firstindex(value))
    hi = prevind(value, lastindex(value))
    lo > hi && return ""
    for ch in value[lo:hi]
        if escaped
            print(buf, ch)
            escaped = false
        elseif ch == '\\'
            escaped = true
        else
            print(buf, ch)
        end
    end
    escaped && error("$context contains an unterminated escape")
    return String(take!(buf))
end

function _svg_path_clip_spec(raw::AbstractString, curve_segments::Int,
                             circle_segments::Int)
    args = _svg_split_css_function_args(raw, "SVG clip-path path")
    length(args) <= 2 || error("SVG clip-path path needs a string or fill-rule and string")
    fill_rule = :nonzero
    path_arg = if length(args) == 1
        args[1]
    else
        raw_fill_rule = lowercase(strip(args[1]))
        (raw_fill_rule == "nonzero" || raw_fill_rule == "evenodd") ||
            error("unsupported SVG clip-path path fill-rule $(args[1])")
        fill_rule = Symbol(raw_fill_rule)
        args[2]
    end
    path_data = _svg_css_string(path_arg, "SVG clip-path path")
    raw_paths = _svg_path_points(path_data, curve_segments)
    isempty(raw_paths) && error("SVG clip-path path must define a non-empty path")
    loops = Vector{Vec2{Float64}}[]
    for path in raw_paths
        length(path.points) >= 3 ||
            error("SVG clip-path path must contain closed areas")
        loop = _font_loop_points(path.points)
        length(loop) >= 3 && abs(_font_polygon_area(loop)) > 1e-12 ||
            error("SVG clip-path path must define a non-empty path")
        push!(loops, loop)
    end
    return _svg_path_clip_spec(loops, fill_rule, circle_segments)
end

const _SVG_SHAPE_BOX_MAP = Dict(
    "content-box" => :cssLayoutBox,
    "fill-box" => :fillBox,
    "padding-box" => :cssLayoutBox,
    "border-box" => :cssLayoutBox,
    "margin-box" => :cssLayoutBox,
    "stroke-box" => :strokeBox,
    "view-box" => :viewBox,
)

function _svg_parse_shape_box(raw::AbstractString)
    token = lowercase(strip(String(raw)))
    haskey(_SVG_SHAPE_BOX_MAP, token) && return _SVG_SHAPE_BOX_MAP[token]
    return nothing
end

function _svg_clip_shape_and_box(raw::AbstractString)
    value = strip(String(raw))
    m = match(r"(?is)^([A-Za-z-]+)\s+(.+)$", value)
    if m !== nothing
        box = _svg_parse_shape_box(m.captures[1])
        box !== nothing && return strip(m.captures[2]), box
    end
    m = match(r"(?is)^(.+)\s+([A-Za-z-]+)$", value)
    if m !== nothing
        box = _svg_parse_shape_box(m.captures[2])
        box !== nothing && return strip(m.captures[1]), box
    end
    return value, :fillBox
end

function _svg_clip_spec_from_raw(raw::AbstractString, curve_segments::Int,
                                 circle_segments::Int)
    value = strip(String(raw))
    isempty(value) && return nothing
    lowercase(value) == "none" && return nothing
    m = match(r"^url\(\s*(['\"]?)#([^'\"\)\s]+)\1\s*\)$", value)
    m !== nothing && return _svg_url_clip_spec(m.captures[2], circle_segments)
    shape_value, reference_box = _svg_clip_shape_and_box(value)
    spec = nothing
    m = match(r"(?is)^inset\((.*)\)$", shape_value)
    if m !== nothing
        inset, corners = _svg_inset_values(m.captures[1])
        spec = _svg_inset_clip_spec(inset, corners, circle_segments)
    end
    if spec === nothing
        m = match(r"(?is)^rect\((.*)\)$", shape_value)
        m !== nothing && (spec = _svg_rect_clip_spec(m.captures[1],
                                                     circle_segments))
    end
    if spec === nothing
        m = match(r"(?is)^xywh\((.*)\)$", shape_value)
        m !== nothing && (spec = _svg_xywh_clip_spec(m.captures[1],
                                                     circle_segments))
    end
    if spec === nothing
        m = match(r"(?is)^circle\((.*)\)$", shape_value)
        m !== nothing && (spec = _svg_circle_clip_spec(m.captures[1],
                                                       circle_segments))
    end
    if spec === nothing
        m = match(r"(?is)^ellipse\((.*)\)$", shape_value)
        m !== nothing && (spec = _svg_ellipse_clip_spec(m.captures[1],
                                                        circle_segments))
    end
    if spec === nothing
        m = match(r"(?is)^polygon\((.*)\)$", shape_value)
        m !== nothing && (spec = _svg_polygon_clip_spec(m.captures[1],
                                                        circle_segments))
    end
    if spec === nothing
        m = match(r"(?is)^path\((.*)\)$", shape_value)
        m !== nothing && (spec = _svg_path_clip_spec(m.captures[1],
                                                     curve_segments,
                                                     circle_segments))
    end
    spec !== nothing && return _svg_clip_spec_reference_box(spec, reference_box)
    error("unsupported SVG clip-path $value")
end

function _svg_clip_spec_from_attrs(attrs::AbstractDict,
                                   css_rules::Vector{_SVGStyleRule},
                                   tag::String,
                                   context::Union{Nothing,_SVGElementContext},
                                   curve_segments::Int,
                                   circle_segments::Int)
    local_attrs = _svg_cascaded_style_attrs(attrs, css_rules, tag, context,
                                            ("clip-path",))
    haskey(local_attrs, "clip-path") || return nothing
    return _svg_clip_spec_from_raw(local_attrs["clip-path"], curve_segments,
                                   circle_segments)
end

function _svg_url_reference_id(raw::AbstractString, context::AbstractString)
    value = strip(String(raw))
    isempty(value) && return nothing
    lowercase(value) == "none" && return nothing
    m = match(r"^url\(\s*(['\"]?)#([^'\"\)\s]+)\1\s*\)$", value)
    m !== nothing && return m.captures[2]
    error("unsupported $context $value")
end

function _svg_mask_spec_from_attrs(attrs::AbstractDict,
                                   css_rules::Vector{_SVGStyleRule},
                                   tag::String,
                                   context::Union{Nothing,_SVGElementContext},
                                   circle_segments::Int)
    local_attrs = _svg_cascaded_style_attrs(attrs, css_rules, tag, context,
                                            ("mask",))
    haskey(local_attrs, "mask") || return nothing
    id = _svg_url_reference_id(local_attrs["mask"], "SVG mask")
    id === nothing && return nothing
    return _svg_clip_spec(:url; id, segments=circle_segments)
end

function _svg_path_with_points(path::SVGPath, points::Vector{Vec2{Float64}},
                               closed::Bool)
    return SVGPath(path.tag, points, closed, path.style, path.element_id)
end

function _svg_style_with_opacity_factor(style::SVGStyle, factor::Float64)
    opacity = clamp(style.opacity * factor, 0.0, 1.0)
    return SVGStyle(style.fill, style.stroke, style.stroke_width, opacity,
                    style.fill_opacity, style.stroke_opacity,
                    copy(style.stroke_dasharray), style.stroke_dashoffset,
                    style.stroke_linecap, style.stroke_linejoin,
                    style.stroke_miterlimit, style.fill_rule)
end

function _svg_path_with_opacity_factor(path::SVGPath, factor::Float64)
    return SVGPath(path.tag, path.points, path.closed,
                   _svg_style_with_opacity_factor(path.style, factor),
                   path.element_id)
end

function _svg_is_convex_clip_loop(loop::Vector{Vec2{Float64}})
    length(loop) >= 3 || return false
    area = _font_polygon_area(loop)
    abs(area) > 1e-12 || return false
    sign = area >= 0.0 ? 1.0 : -1.0
    for i in eachindex(loop)
        a = loop[i == 1 ? end : i - 1]
        b = loop[i]
        c = loop[i == length(loop) ? 1 : i + 1]
        cross = (b.x - a.x) * (c.y - b.y) - (b.y - a.y) * (c.x - b.x)
        cross * sign >= -1e-9 || return false
    end
    return true
end

function _svg_clip_loop_pieces(loop::Vector{Vec2{Float64}},
                               context::AbstractString)
    clean = _font_loop_points(loop)
    length(clean) >= 3 && abs(_font_polygon_area(clean)) > 1e-12 ||
        error("$context must define a non-empty clip loop")
    _svg_is_convex_clip_loop(clean) && return [clean]
    points, tris = try
        _font_triangulate_simple(clean)
    catch err
        err isa ErrorException || rethrow()
        error("$context must be a simple non-convex clip loop")
    end
    pieces = Vector{Vec2{Float64}}[]
    for (a, b, c) in tris
        tri = [points[a], points[b], points[c]]
        abs(_font_polygon_area(tri)) > 1e-12 && push!(pieces, tri)
    end
    isempty(pieces) && error("$context must be a simple non-convex clip loop")
    return pieces
end

function _svg_clip_area_loop_pieces(loops::Vector{Vector{Vec2{Float64}}},
                                    fill_rule::Symbol,
                                    context::AbstractString)
    # A self-intersecting loop can have zero net signed area (a bow tie) and
    # still enclose a region, so only the point count is screened here.
    clean = Vector{Vec2{Float64}}[]
    for loop in loops
        points = _font_loop_points(loop)
        length(points) >= 3 && push!(clean, points)
    end
    if _svg_loops_touch(clean)
        pieces = _svg_exact_fill_pieces(clean, fill_rule)
        return isempty(pieces) ? nothing : pieces
    end
    pieces = Vector{Vec2{Float64}}[]
    for group in _font_fill_groups(loops, fill_rule)
        if isempty(group.holes) && _svg_is_convex_clip_loop(group.outer)
            push!(pieces, group.outer)
            continue
        end
        points, tris = try
            _font_triangulate_group(group.outer, group.holes)
        catch err
            err isa ErrorException || rethrow()
            error("$context must contain simple clip loops")
        end
        for (a, b, c) in tris
            tri = [points[a], points[b], points[c]]
            abs(_font_polygon_area(tri)) > 1e-12 && push!(pieces, tri)
        end
    end
    isempty(pieces) && return nothing
    return pieces
end

# CSS Masking 1 section 7.2 luminance with the coefficients of SVG 1.1 feColorMatrix
# luminanceToAlpha, evaluated in sRGB: the initial color-interpolation of a
# mask is sRGB. Paint colors are stored linear (see `_svg_color`), so they are
# re-encoded first.
_svg_mask_fill_luminance(color::Color3) =
    0.2126 * _svg_linear_to_srgb(color.r) + 0.7152 * _svg_linear_to_srgb(color.g) +
    0.0722 * _svg_linear_to_srgb(color.b)

_svg_mask_path_alpha(path::SVGPath) =
    clamp(path.style.opacity * path.style.fill_opacity, 0.0, 1.0)

function _svg_mask_path_opacity(path::SVGPath, mask_type::Symbol)
    fill = path.style.fill
    fill === nothing && return 0.0
    alpha = _svg_mask_path_alpha(path)
    mask_type === :alpha && return clamp(alpha, 0.0, 1.0)
    mask_type === :luminance &&
        return clamp(alpha * _svg_mask_fill_luminance(fill), 0.0, 1.0)
    error("unsupported SVG mask-type $(mask_type)")
end

function _svg_mask_definition_paths(paths::Vector{SVGPath}, mask_type::Symbol)
    mask_type === :luminance || mask_type === :alpha ||
        error("unsupported SVG mask-type $(mask_type)")
    out = SVGPath[]
    for path in paths
        # An open subpath fills as if closed (SVG 1.1 section 11.3).
        length(path.points) >= 3 || continue
        path.style.fill !== nothing || continue
        _svg_mask_path_alpha(path) > 1e-12 || continue
        push!(out, path)
    end
    return out
end

function _svg_clip_loops(definitions::Dict{String,_SVGClipDefinition},
                         clip_id::String)
    haskey(definitions, clip_id) ||
        error("SVG clip-path references unknown id $clip_id")
    definition = definitions[clip_id]
    isempty(definition.paths) && return nothing
    # The clipping region is the union of the children's fill areas (SVG 1.1
    # section 14.3.5): open subpaths count as implicitly closed, and lines or
    # two-point subpaths enclose nothing.
    closed = [path for path in definition.paths if length(path.points) >= 3]
    pieces = Vector{Vec2{Float64}}[]
    for group in _svg_element_path_groups(closed)
        fill_rule = group[1].style.fill_rule
        loops = [_font_loop_points(path.points) for path in group]
        group_pieces = _svg_clip_area_loop_pieces(loops, fill_rule,
                                                  "SVG clipPath #$clip_id")
        group_pieces === nothing || append!(pieces, group_pieces)
    end
    return pieces
end

function _svg_paths_bbox(paths::Vector{SVGPath})
    found = false
    minx = Inf
    miny = Inf
    maxx = -Inf
    maxy = -Inf
    for path in paths, p in path.points
        found = true
        minx = min(minx, p.x)
        miny = min(miny, p.y)
        maxx = max(maxx, p.x)
        maxy = max(maxy, p.y)
    end
    found || return nothing
    return minx, miny, maxx, maxy
end

function _svg_include_xy_bbox(bbox::Union{Nothing,NTuple{4,Float64}},
                              x::Float64, y::Float64)
    bbox === nothing && return (x, y, x, y)
    minx, miny, maxx, maxy = bbox
    return min(minx, x), min(miny, y), max(maxx, x), max(maxy, y)
end

function _svg_include_geometry_bbox(bbox::Union{Nothing,NTuple{4,Float64}},
                                    geo::BufferGeometry)
    @inbounds for i in 1:3:length(geo.positions)
        bbox = _svg_include_xy_bbox(bbox, geo.positions[i], geo.positions[i + 1])
    end
    return bbox
end

function _svg_paths_stroke_bbox(paths::Vector{SVGPath})
    bbox = nothing
    for path in paths
        for p in path.points
            bbox = _svg_include_xy_bbox(bbox, p.x, p.y)
        end
        style = path.style
        style.stroke === nothing && continue
        length(path.points) >= 2 || continue
        style.stroke_width > 0.0 || continue
        style.opacity * style.stroke_opacity > 0.0 || continue
        for (subpath, subpath_closed) in
            _svg_stroke_subpaths(copy(path.points), path.closed,
                                 style.stroke_dasharray, style.stroke_dashoffset)
            geo = _svg_stroke_outline_geometry(subpath, subpath_closed,
                                               style.stroke_width,
                                               style.stroke_linecap,
                                               style.stroke_linejoin,
                                               style.stroke_miterlimit)
            bbox = _svg_include_geometry_bbox(bbox, geo)
        end
    end
    return bbox
end

function _svg_bbox_rect_path(bbox::NTuple{4,Float64})
    minx, miny, maxx, maxy = bbox
    return SVGPath(:rect, [Vec2(minx, miny), Vec2(maxx, miny),
                           Vec2(maxx, maxy), Vec2(minx, maxy)], true)
end

function _svg_reference_box_paths(application::_SVGClipApplication,
                                  paths::Vector{SVGPath})
    spec = application.spec
    (spec.reference_box === :fillBox || spec.reference_box === :cssLayoutBox) &&
        return paths
    if spec.reference_box === :strokeBox
        bbox = _svg_paths_stroke_bbox(paths)
        bbox === nothing && return SVGPath[]
        return [_svg_bbox_rect_path(bbox)]
    end
    if spec.reference_box === :viewBox
        bbox = application.reference_bbox
        bbox === nothing &&
            error("SVG view-box clip-path requires root viewBox or viewport bounds")
        return [_svg_bbox_rect_path(bbox)]
    end
    error("unsupported SVG clip-path shape box $(spec.reference_box)")
end

function _svg_object_bbox_clip_loops(loops::Vector{Vector{Vec2{Float64}}},
                                     paths::Vector{SVGPath})
    bbox = _svg_paths_bbox(paths)
    bbox === nothing && return nothing
    minx, miny, maxx, maxy = bbox
    width = maxx - minx
    height = maxy - miny
    (width > 0.0 && height > 0.0) || return nothing
    mapped_loops = Vector{Vec2{Float64}}[]
    for loop in loops
        mapped = [Vec2(minx + p.x * width, miny + p.y * height) for p in loop]
        _svg_is_convex_clip_loop(mapped) || return nothing
        push!(mapped_loops, mapped)
    end
    return mapped_loops
end

function _svg_inset_amount(value::_SVGInsetValue, extent::Float64)
    return value.percent ? extent * value.value / 100.0 : value.value
end

function _svg_inset_clip_loops(spec::_SVGClipSpec, paths::Vector{SVGPath})
    bbox = _svg_paths_bbox(paths)
    bbox === nothing && return nothing
    minx, miny, maxx, maxy = bbox
    width = maxx - minx
    height = maxy - miny
    (width > 0.0 && height > 0.0) || return nothing
    top, right, bottom, left = spec.inset
    x0 = minx + _svg_inset_amount(left, width)
    x1 = maxx - _svg_inset_amount(right, width)
    y0 = miny + _svg_inset_amount(top, height)
    y1 = maxy - _svg_inset_amount(bottom, height)
    loop = _svg_rect_loop(x0, y0, x1, y1, spec.corners, spec.segments)
    loop === nothing && return nothing
    return [loop]
end

_svg_clip_spec_uses_bbox(spec::_SVGClipSpec) =
    spec.kind === :inset || spec.kind === :rect || spec.kind === :xywh ||
    spec.kind === :circle ||
    spec.kind === :ellipse || spec.kind === :polygon || spec.kind === :path

function _svg_position_amount(value::_SVGInsetValue, origin::Float64,
                              extent::Float64)
    return origin + _svg_inset_amount(value, extent)
end

function _svg_rect_edge_amount(edge::_SVGRectEdge, fallback::Float64,
                               origin::Float64, extent::Float64)
    return edge.auto ? fallback : _svg_position_amount(edge.value, origin, extent)
end

function _svg_resolved_corner_radii(corners::NTuple{4,_SVGCornerRadii},
                                    width::Float64, height::Float64)
    radii = [(max(0.0, _svg_inset_amount(corner.x, width)),
              max(0.0, _svg_inset_amount(corner.y, height)))
             for corner in corners]
    scale = 1.0
    for (sum_r, extent) in ((radii[1][1] + radii[2][1], width),
                            (radii[4][1] + radii[3][1], width),
                            (radii[1][2] + radii[4][2], height),
                            (radii[2][2] + radii[3][2], height))
        sum_r > 0.0 && (scale = min(scale, extent / sum_r))
    end
    scale = min(scale, 1.0)
    return [(rx * scale, ry * scale) for (rx, ry) in radii]
end

function _svg_rect_loop(x0::Float64, y0::Float64, x1::Float64, y1::Float64,
                        corners::NTuple{4,_SVGCornerRadii}, segments::Int)
    (x1 > x0 && y1 > y0) || return nothing
    width = x1 - x0
    height = y1 - y0
    radii = _svg_resolved_corner_radii(corners, width, height)
    all(((rx, ry),) -> rx <= 1e-12 || ry <= 1e-12, radii) &&
        return [Vec2(x0, y0), Vec2(x1, y0), Vec2(x1, y1), Vec2(x0, y1)]

    points = Vec2{Float64}[]
    arc_segments = max(1, segments)

    function push_corner!(rx::Float64, ry::Float64, cx::Float64, cy::Float64,
                          start_angle, stop_angle,
                          square_point::Vec2{Float64})
        if rx <= 1e-12 || ry <= 1e-12
            _svg_push_unique_point!(points, square_point)
        else
            for step in 1:arc_segments
                t = step / Float64(arc_segments)
                θ = start_angle + (stop_angle - start_angle) * t
                _svg_push_unique_point!(points,
                                        Vec2(cx + rx * cos(θ),
                                             cy + ry * sin(θ)))
            end
        end
        return nothing
    end

    tl, tr, br, bl = radii
    tl_rx, tl_ry = tl
    tr_rx, tr_ry = tr
    br_rx, br_ry = br
    bl_rx, bl_ry = bl

    _svg_push_unique_point!(points, Vec2(x0 + tl_rx, y0))
    _svg_push_unique_point!(points, Vec2(x1 - tr_rx, y0))
    push_corner!(tr_rx, tr_ry, x1 - tr_rx, y0 + tr_ry,
                 -π / 2.0, 0.0, Vec2(x1, y0))
    _svg_push_unique_point!(points, Vec2(x1, y1 - br_ry))
    push_corner!(br_rx, br_ry, x1 - br_rx, y1 - br_ry,
                 0.0, π / 2.0, Vec2(x1, y1))
    _svg_push_unique_point!(points, Vec2(x0 + bl_rx, y1))
    push_corner!(bl_rx, bl_ry, x0 + bl_rx, y1 - bl_ry,
                 π / 2.0, π, Vec2(x0, y1))
    _svg_push_unique_point!(points, Vec2(x0, y0 + tl_ry))
    push_corner!(tl_rx, tl_ry, x0 + tl_rx, y0 + tl_ry,
                 π, 3π / 2.0, Vec2(x0, y0))

    if length(points) > 1 && _font_same_point(points[end], points[1])
        pop!(points)
    end
    length(points) >= 3 || return nothing
    return points
end

function _svg_rect_clip_loops(spec::_SVGClipSpec, paths::Vector{SVGPath})
    bbox = _svg_paths_bbox(paths)
    bbox === nothing && return nothing
    minx, miny, maxx, maxy = bbox
    width = maxx - minx
    height = maxy - miny
    (width > 0.0 && height > 0.0) || return nothing
    top, right, bottom, left = spec.rect
    y0 = _svg_rect_edge_amount(top, miny, miny, height)
    x1 = _svg_rect_edge_amount(right, maxx, minx, width)
    y1 = _svg_rect_edge_amount(bottom, maxy, miny, height)
    x0 = _svg_rect_edge_amount(left, minx, minx, width)
    loop = _svg_rect_loop(x0, y0, x1, y1, spec.corners, spec.segments)
    loop === nothing && return nothing
    return [loop]
end

function _svg_xywh_clip_loops(spec::_SVGClipSpec, paths::Vector{SVGPath})
    bbox = _svg_paths_bbox(paths)
    bbox === nothing && return nothing
    minx, miny, maxx, maxy = bbox
    width = maxx - minx
    height = maxy - miny
    (width > 0.0 && height > 0.0) || return nothing
    x, y, w, h = spec.xywh
    x0 = _svg_position_amount(x, minx, width)
    y0 = _svg_position_amount(y, miny, height)
    x1 = x0 + _svg_inset_amount(w, width)
    y1 = y0 + _svg_inset_amount(h, height)
    loop = _svg_rect_loop(x0, y0, x1, y1, spec.corners, spec.segments)
    loop === nothing && return nothing
    return [loop]
end

function _svg_resolve_shape_radius(radius::_SVGShapeRadius, axis::Symbol,
                                   minx::Float64, miny::Float64,
                                   maxx::Float64, maxy::Float64,
                                   cx::Float64, cy::Float64)
    width = maxx - minx
    height = maxy - miny
    if radius.kind === :length
        extent = axis === :circle ? hypot(width, height) / sqrt(2.0) :
                 (axis === :x ? width : height)
        return _svg_inset_amount(radius.value, extent)
    elseif radius.kind === :closest_side
        if axis === :circle
            return min(abs(cx - minx), abs(maxx - cx),
                       abs(cy - miny), abs(maxy - cy))
        elseif axis === :x
            return min(abs(cx - minx), abs(maxx - cx))
        elseif axis === :y
            return min(abs(cy - miny), abs(maxy - cy))
        end
    elseif radius.kind === :farthest_side
        if axis === :circle
            return max(abs(cx - minx), abs(maxx - cx),
                       abs(cy - miny), abs(maxy - cy))
        elseif axis === :x
            return max(abs(cx - minx), abs(maxx - cx))
        elseif axis === :y
            return max(abs(cy - miny), abs(maxy - cy))
        end
    end
    error("unsupported SVG clip-path radius kind $(radius.kind)")
end

function _svg_bbox_shape_center(spec::_SVGClipSpec,
                                bbox::NTuple{4,Float64})
    minx, miny, maxx, maxy = bbox
    width = maxx - minx
    height = maxy - miny
    x = _svg_position_amount(spec.position[1], minx, width)
    y = _svg_position_amount(spec.position[2], miny, height)
    return x, y
end

function _svg_circle_clip_loops(spec::_SVGClipSpec, paths::Vector{SVGPath})
    bbox = _svg_paths_bbox(paths)
    bbox === nothing && return nothing
    minx, miny, maxx, maxy = bbox
    width = maxx - minx
    height = maxy - miny
    (width > 0.0 && height > 0.0) || return nothing
    cx, cy = _svg_bbox_shape_center(spec, bbox)
    r = _svg_resolve_shape_radius(spec.radius, :circle,
                                  minx, miny, maxx, maxy, cx, cy)
    r > 0.0 || return nothing
    points = _svg_ellipse_points(cx, cy, r, r, spec.segments)
    isempty(points) && return nothing
    return [points]
end

function _svg_ellipse_clip_loops(spec::_SVGClipSpec, paths::Vector{SVGPath})
    bbox = _svg_paths_bbox(paths)
    bbox === nothing && return nothing
    minx, miny, maxx, maxy = bbox
    width = maxx - minx
    height = maxy - miny
    (width > 0.0 && height > 0.0) || return nothing
    cx, cy = _svg_bbox_shape_center(spec, bbox)
    rx = _svg_resolve_shape_radius(spec.radii[1], :x,
                                   minx, miny, maxx, maxy, cx, cy)
    ry = _svg_resolve_shape_radius(spec.radii[2], :y,
                                   minx, miny, maxx, maxy, cx, cy)
    (rx > 0.0 && ry > 0.0) || return nothing
    points = _svg_ellipse_points(cx, cy, rx, ry, spec.segments)
    isempty(points) && return nothing
    return [points]
end

function _svg_shortest_angle_delta(from::Float64, to::Float64)
    delta = mod(to - from + π, 2π) - π
    delta <= -π && (delta += 2π)
    return delta
end

function _svg_rounded_polygon_loop(loop::Vector{Vec2{Float64}},
                                   radius::Float64, segments::Int)
    radius > 0.0 || return loop
    rounded = Vec2{Float64}[]
    arc_segments = max(1, segments)
    n = length(loop)
    for i in eachindex(loop)
        prev = loop[i == 1 ? n : i - 1]
        vertex = loop[i]
        next = loop[i == n ? 1 : i + 1]
        to_prev = prev - vertex
        to_next = next - vertex
        len_prev = hypot(to_prev.x, to_prev.y)
        len_next = hypot(to_next.x, to_next.y)
        if len_prev <= 1e-12 || len_next <= 1e-12
            _svg_push_unique_point!(rounded, vertex)
            continue
        end
        v_prev = Vec2(to_prev.x / len_prev, to_prev.y / len_prev)
        v_next = Vec2(to_next.x / len_next, to_next.y / len_next)
        dotv = clamp(v_prev.x * v_next.x + v_prev.y * v_next.y, -1.0, 1.0)
        angle = acos(dotv)
        if angle <= 1e-12 || abs(π - angle) <= 1e-12
            _svg_push_unique_point!(rounded, vertex)
            continue
        end
        tan_half = tan(angle / 2.0)
        max_radius = tan_half * min(len_prev, len_next) / 2.0
        local_radius = min(radius, max_radius)
        if local_radius <= 1e-12
            _svg_push_unique_point!(rounded, vertex)
            continue
        end
        distance = local_radius / tan_half
        start_point = vertex + v_prev * distance
        stop_point = vertex + v_next * distance
        bisector = v_prev + v_next
        bisector_len = hypot(bisector.x, bisector.y)
        if bisector_len <= 1e-12
            _svg_push_unique_point!(rounded, vertex)
            continue
        end
        center_distance = local_radius / sin(angle / 2.0)
        center = vertex + Vec2(bisector.x / bisector_len,
                               bisector.y / bisector_len) * center_distance
        start_angle = atan(start_point.y - center.y, start_point.x - center.x)
        stop_angle = atan(stop_point.y - center.y, stop_point.x - center.x)
        delta = _svg_shortest_angle_delta(start_angle, stop_angle)

        _svg_push_unique_point!(rounded, start_point)
        for step in 1:arc_segments
            t = step / Float64(arc_segments)
            θ = start_angle + delta * t
            _svg_push_unique_point!(rounded,
                                    Vec2(center.x + local_radius * cos(θ),
                                         center.y + local_radius * sin(θ)))
        end
    end
    if length(rounded) > 1 && _font_same_point(rounded[end], rounded[1])
        pop!(rounded)
    end
    length(rounded) >= 3 || return loop
    return rounded
end

function _svg_polygon_clip_loops(spec::_SVGClipSpec, paths::Vector{SVGPath})
    bbox = _svg_paths_bbox(paths)
    bbox === nothing && return nothing
    minx, miny, maxx, maxy = bbox
    width = maxx - minx
    height = maxy - miny
    (width > 0.0 && height > 0.0) || return nothing
    loop = [Vec2(_svg_position_amount(p[1], minx, width),
                 _svg_position_amount(p[2], miny, height))
            for p in spec.points]
    loop = _font_loop_points(loop)
    length(loop) >= 3 && abs(_font_polygon_area(loop)) > 1e-12 || return nothing
    if spec.polygon_round > 0.0
        _svg_is_convex_clip_loop(loop) ||
            error("SVG clip-path rounded polygon must be convex")
        loop = _svg_rounded_polygon_loop(loop, spec.polygon_round, spec.segments)
        _svg_is_convex_clip_loop(loop) ||
            error("SVG clip-path rounded polygon must be convex")
        return [loop]
    end
    return _svg_clip_loop_pieces(loop, "SVG clip-path polygon")
end

function _svg_path_clip_loops(spec::_SVGClipSpec, paths::Vector{SVGPath})
    bbox = _svg_paths_bbox(paths)
    bbox === nothing && return nothing
    minx, miny, maxx, maxy = bbox
    width = maxx - minx
    height = maxy - miny
    (width > 0.0 && height > 0.0) || return nothing
    loops = [[Vec2(minx + p.x, miny + p.y) for p in loop]
             for loop in spec.path_loops]
    return _svg_clip_area_loop_pieces(loops, spec.path_fill_rule,
                                      "SVG clip-path path")
end

# Inverse of an SVG affine `(a, b, c, d, e, f)`, or `nothing` when singular.
function _svg_inverse_transform(t::NTuple{6,Float64})
    a, b, c, d, e, f = t
    det = a * d - b * c
    (isfinite(det) && det != 0.0) || return nothing
    ia = d / det
    ib = -b / det
    ic = -c / det
    id = a / det
    return (ia, ib, ic, id, -(ia * e + ic * f), -(ib * e + id * f))
end

_svg_transform_loops(loops::Vector{Vector{Vec2{Float64}}}, t) =
    t == _svg_identity_transform() ? loops :
    [[_svg_apply_transform(t, p) for p in loop] for loop in loops]

function _svg_user_space_paths(paths::Vector{SVGPath}, inverse)
    inverse == _svg_identity_transform() && return paths
    return [SVGPath(path.tag, [_svg_apply_transform(inverse, p) for p in path.points],
                    path.closed, path.style, path.element_id) for path in paths]
end

# Clip loops of `application` in the root frame. Geometry-dependent loops are
# computed from `paths` brought back into the referencing element's user space
# and then mapped forward with its CTM. A singular CTM collapses the element
# to zero area, so it clips everything.
function _svg_resolved_clip_loops(definitions::Dict{String,_SVGClipDefinition},
                                  application::_SVGClipApplication,
                                  paths::Vector{SVGPath})
    spec = application.spec
    if spec.kind === :url
        definition = get(definitions, spec.id::String, nothing)
        if definition !== nothing && definition.units === :userSpaceOnUse
            loops = _svg_user_clip_loops(definitions, application, paths)
            loops === nothing && return nothing
            return _svg_transform_loops(loops, application.transform)
        end
    end
    inverse = _svg_inverse_transform(application.transform)
    inverse === nothing && return nothing
    loops = _svg_user_clip_loops(definitions, application,
                                 _svg_user_space_paths(paths, inverse))
    loops === nothing && return nothing
    return _svg_transform_loops(loops, application.transform)
end

function _svg_user_clip_loops(definitions::Dict{String,_SVGClipDefinition},
                              application::_SVGClipApplication,
                              paths::Vector{SVGPath})
    spec = application.spec
    reference_paths =
        spec.kind === :url ? paths : _svg_reference_box_paths(application, paths)
    if spec.kind === :inset
        (application.scope === :local || application.scope === :container_bbox) ||
            error("SVG inset clip-path requires local or deferred container bounds")
        return _svg_inset_clip_loops(spec, reference_paths)
    elseif spec.kind === :rect
        (application.scope === :local || application.scope === :container_bbox) ||
            error("SVG rect clip-path requires local or deferred container bounds")
        return _svg_rect_clip_loops(spec, reference_paths)
    elseif spec.kind === :xywh
        (application.scope === :local || application.scope === :container_bbox) ||
            error("SVG xywh clip-path requires local or deferred container bounds")
        return _svg_xywh_clip_loops(spec, reference_paths)
    elseif spec.kind === :circle
        (application.scope === :local || application.scope === :container_bbox) ||
            error("SVG circle clip-path requires local or deferred container bounds")
        return _svg_circle_clip_loops(spec, reference_paths)
    elseif spec.kind === :ellipse
        (application.scope === :local || application.scope === :container_bbox) ||
            error("SVG ellipse clip-path requires local or deferred container bounds")
        return _svg_ellipse_clip_loops(spec, reference_paths)
    elseif spec.kind === :polygon
        (application.scope === :local || application.scope === :container_bbox) ||
            error("SVG polygon clip-path requires local or deferred container bounds")
        return _svg_polygon_clip_loops(spec, reference_paths)
    elseif spec.kind === :path
        (application.scope === :local || application.scope === :container_bbox) ||
            error("SVG path clip-path requires local or deferred container bounds")
        return _svg_path_clip_loops(spec, reference_paths)
    elseif spec.kind === :url
        clip_id = spec.id::String
        haskey(definitions, clip_id) ||
            error("SVG clip-path references unknown id $clip_id")
        definition = definitions[clip_id]
        loops = _svg_clip_loops(definitions, clip_id)
        loops === nothing && return nothing
        if definition.units === :userSpaceOnUse
            return loops
        elseif definition.units === :objectBoundingBox
            (application.scope === :local || application.scope === :container_bbox) ||
                error("SVG objectBoundingBox clipPath requires local or deferred container bounds")
            return _svg_object_bbox_clip_loops(loops, paths)
        else
            error("unsupported SVG clipPathUnits $(definition.units)")
        end
    else
        error("unsupported SVG clip-path kind $(spec.kind)")
    end
end

function _svg_resolved_mask_entries(definitions::Dict{String,_SVGClipDefinition},
                                    application::_SVGClipApplication,
                                    paths::Vector{SVGPath})
    spec = application.spec
    spec.kind === :url || error("unsupported SVG mask kind $(spec.kind)")
    mask_id = spec.id::String
    haskey(definitions, mask_id) ||
        error("SVG mask references unknown id $mask_id")
    definition = definitions[mask_id]
    isempty(definition.paths) && return nothing
    entries = _SVGMaskEntry[]
    user_paths = nothing
    for group in _svg_element_path_groups(definition.paths)
        alpha = _svg_mask_path_alpha(group[1])
        alpha > 1e-12 || continue
        intensity = _svg_mask_path_opacity(group[1], definition.mask_type)
        loops = [_font_loop_points(path.points) for path in group]
        pieces = _svg_clip_area_loop_pieces(loops, group[1].style.fill_rule,
                                            "SVG mask #$mask_id")
        pieces === nothing && continue
        if definition.units === :objectBoundingBox
            (application.scope === :local || application.scope === :container_bbox) ||
                error("SVG objectBoundingBox mask requires local or deferred container bounds")
            inverse = _svg_inverse_transform(application.transform)
            inverse === nothing && continue
            user_paths === nothing &&
                (user_paths = _svg_user_space_paths(paths, inverse))
            mapped = _svg_object_bbox_clip_loops(pieces, user_paths)
            mapped === nothing && continue
            pieces = mapped
        elseif definition.units !== :userSpaceOnUse
            error("unsupported SVG maskContentUnits $(definition.units)")
        end
        push!(entries, _SVGMaskEntry(_svg_transform_loops(pieces, application.transform),
                                     alpha, intensity))
    end
    isempty(entries) && return nothing
    return entries
end

function _svg_clip_signed_distance(p::Vec2{Float64}, a::Vec2{Float64},
                                   b::Vec2{Float64}, ccw::Bool)
    edge_x = b.x - a.x
    edge_y = b.y - a.y
    point_x = p.x - a.x
    point_y = p.y - a.y
    if isfinite(edge_x) && isfinite(edge_y) &&
       isfinite(point_x) && isfinite(point_y)
        # Preserve the original arithmetic on the ordinary finite path.  In
        # addition to avoiding the exceptional-path machinery, this keeps
        # clipping intersections bit-for-bit compatible with the distances
        # used to compute their parameters.
        cross_value = edge_x * point_y - edge_y * point_x
        isfinite(cross_value) &&
            return ccw ? cross_value : -cross_value
    end

    scale_x = max(1.0, max(abs(a.x), max(abs(b.x), abs(p.x))))
    scale_y = max(1.0, max(abs(a.y), max(abs(b.y), abs(p.y))))
    edge_x = b.x / scale_x - a.x / scale_x
    edge_y = b.y / scale_y - a.y / scale_y
    point_x = p.x / scale_x - a.x / scale_x
    point_y = p.y / scale_y - a.y / scale_y
    normalized_cross = _float_product_difference(
        edge_x, point_y, edge_y, point_x)
    representation = _float_representation_multiply(
        _float_representation_multiply(
            _float_value_representation(normalized_cross),
            _float_value_representation(scale_x)),
        _float_value_representation(scale_y),
    )
    cross_value = _float_representation_value(representation)
    return ccw ? cross_value : -cross_value
end

function _svg_clip_edge_intersection(
        s::Vec2{Float64}, e::Vec2{Float64},
        ds::Float64, de::Float64,
        a::Vec2{Float64}, b::Vec2{Float64})
    denom = ds - de
    if isfinite(denom) && abs(denom) > 1e-15
        t = ds / denom
        candidate = Vec2(
            s.x + (e.x - s.x) * t,
            s.y + (e.y - s.y) * t,
        )
        isfinite(candidate.x) && isfinite(candidate.y) &&
            return candidate
    end

    params = _svg_line_intersection_parameters(s, e, a, b)
    params === nothing && return e
    candidate = _svg_lerp_point(
        s, e, clamp(params[1], 0.0, 1.0))
    residual = _svg_clip_signed_distance(
        candidate, a, b, true)
    if isfinite(residual) && abs(residual) <= 1e-9
        return candidate
    end
    precise = _svg_line_intersection_big(s, e, a, b)
    return precise === nothing ? e : precise[1]
end

function _svg_clip_polygon_to_loop(subject::Vector{Vec2{Float64}},
                                   clip_loop::Vector{Vec2{Float64}})
    out = _font_loop_points(subject)
    length(out) >= 3 || return Vec2{Float64}[]
    ccw = _font_polygon_area(clip_loop) >= 0.0
    for i in eachindex(clip_loop)
        a = clip_loop[i]
        b = clip_loop[i == length(clip_loop) ? 1 : i + 1]
        input = out
        out = Vec2{Float64}[]
        isempty(input) && break
        s = input[end]
        ds = _svg_clip_signed_distance(s, a, b, ccw)
        s_inside = ds >= -1e-9
        for e in input
            de = _svg_clip_signed_distance(e, a, b, ccw)
            e_inside = de >= -1e-9
            if e_inside
                !s_inside &&
                    _svg_push_unique_point!(out,
                                            _svg_clip_edge_intersection(s, e,
                                                                        ds, de,
                                                                        a, b))
                _svg_push_unique_point!(out, e)
            elseif s_inside
                _svg_push_unique_point!(out,
                                        _svg_clip_edge_intersection(s, e,
                                                                    ds, de,
                                                                    a, b))
            end
            s = e
            ds = de
            s_inside = e_inside
        end
        out = _font_loop_points(out)
    end
    length(out) >= 3 && abs(_font_polygon_area(out)) > 1e-12 || return Vec2{Float64}[]
    return out
end

function _svg_lerp_point(a::Vec2{Float64}, b::Vec2{Float64}, t::Float64)
    x = a.x + (b.x - a.x) * t
    y = a.y + (b.y - a.y) * t
    if isfinite(x) && isfinite(y)
        return Vec2(x, y)
    end
    return Vec2(
        _stable_lerp(a.x, b.x, t),
        _stable_lerp(a.y, b.y, t),
    )
end

function _svg_lerp_point(
        a::Vec2{Float64}, b::Vec2{Float64}, t::BigFloat)
    return setprecision(BigFloat, 4352) do
        x = BigFloat(a.x) +
            (BigFloat(b.x) - BigFloat(a.x)) * t
        y = BigFloat(a.y) +
            (BigFloat(b.y) - BigFloat(a.y)) * t
        xf = Float64(x)
        yf = Float64(y)
        (isfinite(xf) && isfinite(yf)) ||
            throw(ArgumentError(
                "SVG clipped point is outside the Float64 range"))
        Vec2(xf, yf)
    end
end

function _svg_clip_segment_interval_to_loop_big(
        a::Vec2{Float64}, b::Vec2{Float64},
        clip_loop::Vector{Vec2{Float64}})
    return setprecision(BigFloat, 4352) do
        ax = BigFloat(a.x)
        ay = BigFloat(a.y)
        bx = BigFloat(b.x)
        by = BigFloat(b.y)
        t0 = BigFloat(0)
        t1 = BigFloat(1)
        ccw = _font_polygon_area(clip_loop) >= 0.0
        inside_tolerance = BigFloat("-1e-9")
        segment_length = hypot(bx - ax, by - ay)
        interval_tolerance = BigFloat("1e-12") /
                             max(segment_length, one(segment_length))
        for i in eachindex(clip_loop)
            c = clip_loop[i]
            d = clip_loop[
                i == length(clip_loop) ? 1 : i + 1]
            cx = BigFloat(c.x)
            cy = BigFloat(c.y)
            dx = BigFloat(d.x)
            dy = BigFloat(d.y)
            edge_x = dx - cx
            edge_y = dy - cy
            da = edge_x * (ay - cy) -
                 edge_y * (ax - cx)
            db = edge_x * (by - cy) -
                 edge_y * (bx - cx)
            !ccw && ((da, db) = (-da, -db))
            ina = da >= inside_tolerance
            inb = db >= inside_tolerance
            ina && inb && continue
            (!ina && !inb) && return nothing
            denom = da - db
            iszero(denom) && return nothing
            t = clamp(da / denom, zero(da), one(da))
            if ina
                t1 = min(t1, t)
            else
                t0 = max(t0, t)
            end
            t1 - t0 > interval_tolerance ||
                return nothing
        end
        return t0, t1
    end
end

function _svg_clip_segment_interval_to_loop(a::Vec2{Float64}, b::Vec2{Float64},
                                            clip_loop::Vector{Vec2{Float64}})
    t0 = 0.0
    t1 = 1.0
    segment_length = hypot(b.x - a.x, b.y - a.y)
    interval_tolerance =
        1e-12 / max(segment_length, 1.0)
    ccw = _font_polygon_area(clip_loop) >= 0.0
    for i in eachindex(clip_loop)
        c = clip_loop[i]
        d = clip_loop[i == length(clip_loop) ? 1 : i + 1]
        da = _svg_clip_signed_distance(a, c, d, ccw)
        db = _svg_clip_signed_distance(b, c, d, ccw)
        (!isfinite(da) || !isfinite(db)) &&
            return _svg_clip_segment_interval_to_loop_big(
                a, b, clip_loop)
        ina = da >= -1e-9
        inb = db >= -1e-9
        ina && inb && continue
        (!ina && !inb) && return nothing
        denom = da - db
        (!isfinite(denom) || abs(denom) <= 1e-15) &&
            return _svg_clip_segment_interval_to_loop_big(
                a, b, clip_loop)
        t = clamp(da / denom, 0.0, 1.0)
        if ina
            t1 = min(t1, t)
        else
            t0 = max(t0, t)
        end
        t1 - t0 > interval_tolerance || return nothing
    end
    return t0, t1
end

function _svg_merge_intervals(
        intervals::Vector{NTuple{2,Float64}},
        merge_tolerance::Float64,
        minimum_width::Float64)
    isempty(intervals) && return intervals
    sort!(intervals, by=first)
    merged = NTuple{2,Float64}[]
    lo, hi = intervals[1]
    for i in 2:length(intervals)
        next_lo, next_hi = intervals[i]
        if next_lo <= hi + merge_tolerance
            hi = max(hi, next_hi)
        else
            hi - lo > minimum_width && push!(merged, (lo, hi))
            lo, hi = next_lo, next_hi
        end
    end
    hi - lo > minimum_width && push!(merged, (lo, hi))
    return merged
end

function _svg_merge_intervals(
        intervals::Vector{NTuple{2,BigFloat}},
        tolerance::BigFloat,
        minimum_width::BigFloat)
    isempty(intervals) && return intervals
    sort!(intervals, by=first)
    merged = NTuple{2,BigFloat}[]
    lo, hi = intervals[1]
    for i in 2:length(intervals)
        next_lo, next_hi = intervals[i]
        if next_lo <= hi + tolerance
            hi = max(hi, next_hi)
        else
            hi - lo > minimum_width && push!(merged, (lo, hi))
            lo, hi = next_lo, next_hi
        end
    end
    hi - lo > minimum_width && push!(merged, (lo, hi))
    return merged
end

function _svg_clip_open_path_to_union(path::SVGPath,
                                      clip_loops::Vector{Vector{Vec2{Float64}}})
    fragments = SVGPath[]
    current = Vec2{Float64}[]
    function flush_current!()
        if length(current) >= 2
            push!(fragments, _svg_path_with_points(path, copy(current), false))
        end
        empty!(current)
        return nothing
    end

    for i in 1:(length(path.points) - 1)
        a = path.points[i]
        b = path.points[i + 1]
        _font_same_point(a, b) && continue
        intervals = NTuple{2,Float64}[]
        precise_intervals = NTuple{2,BigFloat}[]
        for clip_loop in clip_loops
            interval = _svg_clip_segment_interval_to_loop(a, b, clip_loop)
            if interval isa NTuple{2,BigFloat}
                push!(precise_intervals, interval)
            elseif interval !== nothing
                push!(intervals, interval)
            end
        end
        merged_intervals = if isempty(precise_intervals)
            segment_length = hypot(b.x - a.x, b.y - a.y)
            scale = max(segment_length, 1.0)
            _svg_merge_intervals(
                intervals, 1e-9 / scale, 1e-12 / scale)
        else
            for (lo, hi) in intervals
                push!(precise_intervals, (
                    BigFloat(lo), BigFloat(hi)))
            end
            setprecision(BigFloat, 4352) do
                segment_length = hypot(
                    BigFloat(b.x) - BigFloat(a.x),
                    BigFloat(b.y) - BigFloat(a.y))
                scale = max(segment_length, one(segment_length))
                _svg_merge_intervals(
                    precise_intervals,
                    BigFloat("1e-9") / scale,
                    BigFloat("1e-12") / scale)
            end
        end
        for (lo, hi) in merged_intervals
            p0 = _svg_lerp_point(a, b, lo)
            p1 = _svg_lerp_point(a, b, hi)
            if isempty(current)
                push!(current, p0)
                push!(current, p1)
            elseif _font_same_point(current[end], p0)
                _svg_push_unique_point!(current, p1)
            else
                flush_current!()
                push!(current, p0)
                push!(current, p1)
            end
        end
        isempty(intervals) && isempty(precise_intervals) &&
            flush_current!()
    end
    flush_current!()
    return fragments
end

function _svg_line_intersection_parameters(
        a::Vec2{Float64}, b::Vec2{Float64},
        c::Vec2{Float64}, d::Vec2{Float64})
    scale_x = max(
        1.0,
        max(max(abs(a.x), abs(b.x)),
            max(abs(c.x), abs(d.x))),
    )
    scale_y = max(
        1.0,
        max(max(abs(a.y), abs(b.y)),
            max(abs(c.y), abs(d.y))),
    )
    an = Vec2(a.x / scale_x, a.y / scale_y)
    bn = Vec2(b.x / scale_x, b.y / scale_y)
    cn = Vec2(c.x / scale_x, c.y / scale_y)
    dn = Vec2(d.x / scale_x, d.y / scale_y)
    rx = bn.x - an.x
    ry = bn.y - an.y
    sx = dn.x - cn.x
    sy = dn.y - cn.y
    denom = rx * sy - ry * sx
    denom_tolerance = 1e-12 / scale_x / scale_y
    abs(denom) > denom_tolerance || return nothing
    qx = cn.x - an.x
    qy = cn.y - an.y
    t = (qx * sy - qy * sx) / denom
    u = (qx * ry - qy * rx) / denom
    return t, u
end

function _svg_line_intersection_big(
        a::Vec2{Float64}, b::Vec2{Float64},
        c::Vec2{Float64}, d::Vec2{Float64})
    return setprecision(BigFloat, 4352) do
        ax = BigFloat(a.x)
        ay = BigFloat(a.y)
        bx = BigFloat(b.x)
        by = BigFloat(b.y)
        cx = BigFloat(c.x)
        cy = BigFloat(c.y)
        dx = BigFloat(d.x)
        dy = BigFloat(d.y)
        rx = bx - ax
        ry = by - ay
        sx = dx - cx
        sy = dy - cy
        denom = rx * sy - ry * sx
        iszero(denom) && return nothing
        qx = cx - ax
        qy = cy - ay
        t = (qx * sy - qy * sx) / denom
        u = (qx * ry - qy * rx) / denom
        x = Float64(ax + rx * t)
        y = Float64(ay + ry * t)
        (isfinite(x) && isfinite(y)) || return nothing
        return Vec2(x, y), t, u
    end
end

function _svg_segment_intersection_point(a::Vec2{Float64}, b::Vec2{Float64},
                                         c::Vec2{Float64}, d::Vec2{Float64})
    params = _svg_line_intersection_parameters(a, b, c, d)
    params === nothing && return nothing
    t, u = params
    -1e-9 <= t <= 1.0 + 1e-9 || return nothing
    -1e-9 <= u <= 1.0 + 1e-9 || return nothing
    t = clamp(t, 0.0, 1.0)
    candidate = _svg_lerp_point(a, b, t)
    residual = _svg_clip_signed_distance(
        candidate, c, d, true)
    if isfinite(residual) && abs(residual) <= 1e-9
        return candidate
    end
    precise = _svg_line_intersection_big(a, b, c, d)
    precise === nothing && return nothing
    point, precise_t, precise_u = precise
    big_tolerance = BigFloat("1e-9")
    -big_tolerance <= precise_t <= one(BigFloat) + big_tolerance ||
        return nothing
    -big_tolerance <= precise_u <= one(BigFloat) + big_tolerance ||
        return nothing
    return point
end

function _svg_loop_edges(loops::Vector{Vector{Vec2{Float64}}})
    edges = NTuple{2,Vec2{Float64}}[]
    for loop in loops
        for i in eachindex(loop)
            push!(edges, (loop[i], loop[i == length(loop) ? 1 : i + 1]))
        end
    end
    return edges
end

function _svg_unique_sorted_values(values::Vector{Float64})
    sort!(filter!(isfinite, values))
    out = Float64[]
    for value in values
        if isempty(out) || abs(value - out[end]) > 1e-9
            push!(out, value)
        end
    end
    return out
end

function _svg_boolean_x_breaks(loops::Vector{Vector{Vec2{Float64}}})
    xs = Float64[]
    for loop in loops, p in loop
        push!(xs, p.x)
    end
    edges = _svg_loop_edges(loops)
    n = length(edges)
    # Bounding-box sweep over the edge pairs. `_svg_segment_intersection_point`
    # accepts a point within a 1e-9 parameter tolerance of both segments, so
    # it can only report a pair whose boxes, each widened by its own
    # parameter tolerance plus floating-point rounding, overlap; the widening
    # below is larger than that. Every pair is still tested in edge order
    # (i < j), so the reported points are those of the all-pairs loop.
    lo_x = Vector{Float64}(undef, n)
    hi_x = Vector{Float64}(undef, n)
    lo_y = Vector{Float64}(undef, n)
    hi_y = Vector{Float64}(undef, n)
    for (k, (a, b)) in enumerate(edges)
        pad = 1e-8 * (abs(b.x - a.x) + abs(b.y - a.y)) +
              16 * eps(max(abs(a.x), abs(a.y), abs(b.x), abs(b.y), 1.0))
        lo_x[k] = min(a.x, b.x) - pad
        hi_x[k] = max(a.x, b.x) + pad
        lo_y[k] = min(a.y, b.y) - pad
        hi_y[k] = max(a.y, b.y) + pad
    end
    order = sortperm(lo_x)
    for (position, i) in enumerate(order)
        for next in (position + 1):n
            j = order[next]
            lo_x[j] > hi_x[i] && break
            (lo_y[j] > hi_y[i] || lo_y[i] > hi_y[j]) && continue
            first_edge, second_edge = i < j ? (i, j) : (j, i)
            a, b = edges[first_edge]
            c, d = edges[second_edge]
            hit = _svg_segment_intersection_point(a, b, c, d)
            hit === nothing || push!(xs, hit.x)
        end
    end
    return _svg_unique_sorted_values(xs)
end

function _svg_edge_y_at_x(a::Vec2{Float64}, b::Vec2{Float64},
                          x::Float64; strict::Bool)
    dx = _float_difference_representation(a.x, b.x)
    dx.nonzero &&
        abs(_float_representation_value(dx)) > 1e-12 ||
        return nothing
    xmin = min(a.x, b.x)
    xmax = max(a.x, b.x)
    if strict
        xmin + 1e-10 < x < xmax - 1e-10 || return nothing
    else
        xmin - 1e-9 <= x <= xmax + 1e-9 || return nothing
    end
    offset = _float_difference_representation(a.x, x)
    t = clamp(
        _float_representation_ratio(offset, dx), 0.0, 1.0)
    return _stable_lerp(a.y, b.y, t)
end

function _svg_slab_crossings(loops::Vector{Vector{Vec2{Float64}}},
                             x0::Float64, x1::Float64)
    xm = _stable_midpoint(x0, x1)
    crossings = NamedTuple{(:y0, :y1, :ym),Tuple{Float64,Float64,Float64}}[]
    for (a, b) in _svg_loop_edges(loops)
        ym = _svg_edge_y_at_x(a, b, xm; strict=true)
        ym === nothing && continue
        y0 = _svg_edge_y_at_x(a, b, x0; strict=false)
        y1 = _svg_edge_y_at_x(a, b, x1; strict=false)
        (y0 === nothing || y1 === nothing) && continue
        push!(crossings, (y0=y0, y1=y1, ym=ym))
    end
    sort!(crossings, by=c -> c.ym)
    return crossings
end

function _svg_loops_overlap_positive(a::Vector{Vec2{Float64}},
                                     b::Vector{Vec2{Float64}})
    loops = [_font_loop_points(a), _font_loop_points(b)]
    any(length(loop) < 3 || abs(_font_polygon_area(loop)) <= 1e-12 for loop in loops) &&
        return false
    xs = _svg_boolean_x_breaks(loops)
    length(xs) >= 2 || return false
    for i in 1:(length(xs) - 1)
        x0 = xs[i]
        x1 = xs[i + 1]
        x1 - x0 > 1e-9 || continue
        xm = _stable_midpoint(x0, x1)
        crossings = _svg_slab_crossings(loops, x0, x1)
        for j in 1:(length(crossings) - 1)
            lower = crossings[j]
            upper = crossings[j + 1]
            upper.ym - lower.ym > 1e-9 || continue
            p = Vec2(
                xm, _stable_midpoint(lower.ym, upper.ym))
            if _font_point_in_loop(p, loops[1]) && _font_point_in_loop(p, loops[2])
                return true
            end
        end
    end
    return false
end

function _svg_fragments_overlap_positive(fragments::Vector{SVGPath})
    for i in 1:length(fragments)
        for j in (i + 1):length(fragments)
            _svg_loops_overlap_positive(fragments[i].points,
                                        fragments[j].points) && return true
        end
    end
    return false
end

function _svg_clip_closed_path_to_union(path::SVGPath,
                                        clip_loops::Vector{Vector{Vec2{Float64}}})
    subject = _font_loop_points(path.points)
    length(subject) >= 3 && abs(_font_polygon_area(subject)) > 1e-12 ||
        return SVGPath[]
    clean_clips = Vector{Vec2{Float64}}[]
    for clip_loop in clip_loops
        loop = _font_loop_points(clip_loop)
        length(loop) >= 3 && abs(_font_polygon_area(loop)) > 1e-12 &&
            push!(clean_clips, loop)
    end
    isempty(clean_clips) && return SVGPath[]
    loops = Vector{Vec2{Float64}}[subject]
    append!(loops, clean_clips)
    xs = _svg_boolean_x_breaks(loops)
    fragments = SVGPath[]
    length(xs) >= 2 || return fragments
    for i in 1:(length(xs) - 1)
        x0 = xs[i]
        x1 = xs[i + 1]
        x1 - x0 > 1e-9 || continue
        xm = _stable_midpoint(x0, x1)
        crossings = _svg_slab_crossings(loops, x0, x1)
        for j in 1:(length(crossings) - 1)
            lower = crossings[j]
            upper = crossings[j + 1]
            upper.ym - lower.ym > 1e-9 || continue
            sample = Vec2(
                xm, _stable_midpoint(lower.ym, upper.ym))
            _font_point_in_loop(sample, subject) || continue
            any(loop -> _font_point_in_loop(sample, loop), clean_clips) || continue
            points = _font_loop_points([Vec2(x0, lower.y0),
                                        Vec2(x1, lower.y1),
                                        Vec2(x1, upper.y1),
                                        Vec2(x0, upper.y0)])
            length(points) >= 3 && abs(_font_polygon_area(points)) > 1e-12 ||
                continue
            push!(fragments,
                  _svg_path_with_points(path, _font_orient_loop(points, true),
                                        true))
        end
    end
    return fragments
end

# An open subpath with a fill paints its implicitly closed area but strokes
# only the open polyline (SVG 1.1 section 11.3), so clipping or masking it
# splits it into a closed fill-only path and an open stroke-only path.
function _svg_split_open_fill(path::SVGPath)
    style = path.style
    filled = SVGPath(path.tag, path.points, true,
                     SVGStyle(style.fill, nothing, style.stroke_width,
                              style.opacity, style.fill_opacity,
                              style.stroke_opacity, style.stroke_dasharray,
                              style.stroke_dashoffset, style.stroke_linecap,
                              style.stroke_linejoin, style.stroke_miterlimit,
                              style.fill_rule),
                     path.element_id)
    style.stroke === nothing && return filled, nothing
    stroked = SVGPath(path.tag, path.points, false,
                      SVGStyle(nothing, style.stroke, style.stroke_width,
                               style.opacity, style.fill_opacity,
                               style.stroke_opacity, style.stroke_dasharray,
                               style.stroke_dashoffset, style.stroke_linecap,
                               style.stroke_linejoin, style.stroke_miterlimit,
                               style.fill_rule),
                      path.element_id)
    return filled, stroked
end

_svg_open_fill(path::SVGPath) =
    !path.closed && path.style.fill !== nothing && length(path.points) >= 3

function _svg_clip_path_to_loops(path::SVGPath,
                                 clip_loops::Vector{Vector{Vec2{Float64}}})
    if _svg_open_fill(path)
        filled, stroked = _svg_split_open_fill(path)
        fragments = _svg_clip_path_to_loops(filled, clip_loops)
        stroked === nothing ||
            append!(fragments, _svg_clip_open_path_to_union(stroked, clip_loops))
        return fragments
    end
    fragments = SVGPath[]
    if path.closed
        for clip_loop in clip_loops
            points = _svg_clip_polygon_to_loop(path.points, clip_loop)
            isempty(points) ||
                push!(fragments, _svg_path_with_points(path, points, true))
        end
        length(fragments) > 1 && _svg_fragments_overlap_positive(fragments) &&
            return _svg_clip_closed_path_to_union(path, clip_loops)
    else
        return _svg_clip_open_path_to_union(path, clip_loops)
    end
    return fragments
end

function _svg_mask_entry_covers(entry::_SVGMaskEntry, p::Vec2{Float64})
    return any(loop -> _font_point_in_loop(p, loop), entry.loops)
end

function _svg_mask_source_over_intensity(entries::Vector{_SVGMaskEntry},
                                         p::Vec2{Float64})
    intensity = 0.0
    for entry in entries
        _svg_mask_entry_covers(entry, p) || continue
        intensity = entry.intensity + intensity * (1.0 - entry.alpha)
    end
    return clamp(intensity, 0.0, 1.0)
end

function _svg_mask_closed_path_to_entries(path::SVGPath,
                                          entries::Vector{_SVGMaskEntry})
    subject = _font_loop_points(path.points)
    length(subject) >= 3 && abs(_font_polygon_area(subject)) > 1e-12 ||
        return SVGPath[]
    loops = Vector{Vec2{Float64}}[subject]
    for entry in entries
        append!(loops, entry.loops)
    end
    xs = _svg_boolean_x_breaks(loops)
    fragments = SVGPath[]
    length(xs) >= 2 || return fragments
    for i in 1:(length(xs) - 1)
        x0 = xs[i]
        x1 = xs[i + 1]
        x1 - x0 > 1e-9 || continue
        xm = _stable_midpoint(x0, x1)
        crossings = _svg_slab_crossings(loops, x0, x1)
        for j in 1:(length(crossings) - 1)
            lower = crossings[j]
            upper = crossings[j + 1]
            upper.ym - lower.ym > 1e-9 || continue
            sample = Vec2(
                xm, _stable_midpoint(lower.ym, upper.ym))
            _font_point_in_loop(sample, subject) || continue
            intensity = _svg_mask_source_over_intensity(entries, sample)
            intensity > 1e-12 || continue
            points = _font_loop_points([Vec2(x0, lower.y0),
                                        Vec2(x1, lower.y1),
                                        Vec2(x1, upper.y1),
                                        Vec2(x0, upper.y0)])
            length(points) >= 3 && abs(_font_polygon_area(points)) > 1e-12 ||
                continue
            push!(fragments,
                  _svg_path_with_opacity_factor(
                      _svg_path_with_points(path, _font_orient_loop(points, true),
                                            true),
                      intensity))
        end
    end
    return fragments
end

function _svg_push_segment_mask_breaks!(breaks::Vector{Float64},
                                        a::Vec2{Float64}, b::Vec2{Float64},
                                        loop::Vector{Vec2{Float64}})
    rx = b.x - a.x
    ry = b.y - a.y
    len2 = rx * rx + ry * ry
    len2 > 1e-24 || return breaks
    for (c, d) in _svg_loop_edges(Vector{Vec2{Float64}}[loop])
        sx = d.x - c.x
        sy = d.y - c.y
        qx = c.x - a.x
        qy = c.y - a.y
        denom = rx * sy - ry * sx
        if abs(denom) <= 1e-12
            abs(qx * ry - qy * rx) <= 1e-12 || continue
            t0 = ((c.x - a.x) * rx + (c.y - a.y) * ry) / len2
            t1 = ((d.x - a.x) * rx + (d.y - a.y) * ry) / len2
            lo = max(0.0, min(t0, t1))
            hi = min(1.0, max(t0, t1))
            hi >= lo - 1e-12 || continue
            push!(breaks, clamp(lo, 0.0, 1.0), clamp(hi, 0.0, 1.0))
            continue
        end
        t = (qx * sy - qy * sx) / denom
        u = (qx * ry - qy * rx) / denom
        if -1e-9 <= t <= 1.0 + 1e-9 && -1e-9 <= u <= 1.0 + 1e-9
            push!(breaks, clamp(t, 0.0, 1.0))
        end
    end
    return breaks
end

function _svg_segment_mask_breaks(a::Vec2{Float64}, b::Vec2{Float64},
                                  entries::Vector{_SVGMaskEntry})
    breaks = [0.0, 1.0]
    for entry in entries, loop in entry.loops
        _svg_push_segment_mask_breaks!(breaks, a, b, loop)
    end
    return _svg_unique_sorted_values(breaks)
end

function _svg_mask_open_path_to_entries(path::SVGPath,
                                        entries::Vector{_SVGMaskEntry})
    fragments = SVGPath[]
    current = Vec2{Float64}[]
    current_intensity = 0.0

    function flush_current!()
        if length(current) >= 2
            fragment = _svg_path_with_points(path, copy(current), false)
            push!(fragments, _svg_path_with_opacity_factor(fragment,
                                                           current_intensity))
        end
        empty!(current)
        current_intensity = 0.0
        return nothing
    end

    for i in 1:(length(path.points) - 1)
        a = path.points[i]
        b = path.points[i + 1]
        _font_same_point(a, b) && continue
        breaks = _svg_segment_mask_breaks(a, b, entries)
        for j in 1:(length(breaks) - 1)
            t0 = breaks[j]
            t1 = breaks[j + 1]
            t1 - t0 > 1e-12 || continue
            mid = _svg_lerp_point(a, b, (t0 + t1) / 2.0)
            intensity = _svg_mask_source_over_intensity(entries, mid)
            if intensity <= 1e-12
                flush_current!()
                continue
            end
            p0 = _svg_lerp_point(a, b, t0)
            p1 = _svg_lerp_point(a, b, t1)
            if isempty(current) ||
               abs(current_intensity - intensity) > 1e-9 ||
               !_font_same_point(current[end], p0)
                flush_current!()
                push!(current, p0, p1)
                current_intensity = intensity
            else
                _svg_push_unique_point!(current, p1)
            end
        end
    end
    flush_current!()
    return fragments
end

function _svg_mask_path_to_entries(path::SVGPath,
                                   entries::Vector{_SVGMaskEntry})
    if _svg_open_fill(path)
        filled, stroked = _svg_split_open_fill(path)
        fragments = _svg_mask_closed_path_to_entries(filled, entries)
        stroked === nothing ||
            append!(fragments, _svg_mask_open_path_to_entries(stroked, entries))
        return fragments
    end
    if path.closed
        return _svg_mask_closed_path_to_entries(path, entries)
    end
    return _svg_mask_open_path_to_entries(path, entries)
end

function _svg_apply_clip_paths(paths::Vector{SVGPath},
                               clip_applications::Vector{_SVGClipApplication},
                               definitions::Dict{String,_SVGClipDefinition})
    out = paths
    for application in clip_applications
        loops = _svg_resolved_clip_loops(definitions, application, out)
        loops === nothing && return SVGPath[]
        clipped = SVGPath[]
        for path in out
            append!(clipped, _svg_clip_path_to_loops(path, loops))
        end
        out = clipped
        isempty(out) && break
    end
    return out
end

function _svg_apply_mask_paths(paths::Vector{SVGPath},
                               mask_applications::Vector{_SVGClipApplication},
                               definitions::Dict{String,_SVGClipDefinition})
    out = paths
    for application in mask_applications
        entries = _svg_resolved_mask_entries(definitions, application, out)
        entries === nothing && return SVGPath[]
        masked = SVGPath[]
        if all(entry -> entry.intensity >= 1.0 - 1e-12 &&
                        entry.alpha >= 1.0 - 1e-12, entries)
            loops = Vector{Vec2{Float64}}[]
            for entry in entries
                append!(loops, entry.loops)
            end
            for path in out
                append!(masked, _svg_clip_path_to_loops(path, loops))
            end
        else
            for path in out
                append!(masked, _svg_mask_path_to_entries(path, entries))
            end
        end
        out = masked
        isempty(out) && break
    end
    return out
end

function _svg_transform_numbers(raw::AbstractString)
    values = _svg_numbers(raw)
    isempty(values) && error("SVG transform is missing numeric arguments")
    return values
end

function _svg_transform_from_attrs(attrs::AbstractDict)
    raw = get(attrs, "transform", nothing)
    raw === nothing && return _svg_identity_transform()
    s = String(raw)
    transform = _svg_identity_transform()
    pos = firstindex(s)
    for m in eachmatch(r"([A-Za-z]+)\s*\(([^)]*)\)", s)
        if pos < m.offset
            gap = SubString(s, pos, prevind(s, m.offset))
            occursin(r"[^\s,]", gap) &&
                error("SVG transform list contains unsupported syntax near $(repr(String(gap)))")
        end
        name = lowercase(m.captures[1])
        args = _svg_transform_numbers(m.captures[2])
        local t
        if name == "matrix"
            length(args) == 6 || error("SVG matrix transform needs 6 arguments")
            t = (args[1], args[2], args[3], args[4], args[5], args[6])
        elseif name == "translate"
            (length(args) == 1 || length(args) == 2) ||
                error("SVG translate transform needs 1 or 2 arguments")
            t = (1.0, 0.0, 0.0, 1.0, args[1], length(args) == 2 ? args[2] : 0.0)
        elseif name == "scale"
            (length(args) == 1 || length(args) == 2) ||
                error("SVG scale transform needs 1 or 2 arguments")
            sy = length(args) == 2 ? args[2] : args[1]
            t = (args[1], 0.0, 0.0, sy, 0.0, 0.0)
        elseif name == "rotate"
            (length(args) == 1 || length(args) == 3) ||
                error("SVG rotate transform needs 1 or 3 arguments")
            θ = args[1] * π / 180.0
            c = cos(θ)
            sn = sin(θ)
            r = (c, sn, -sn, c, 0.0, 0.0)
            if length(args) == 3
                cx, cy = args[2], args[3]
                t = _svg_compose_transform(
                    _svg_compose_transform((1.0, 0.0, 0.0, 1.0, cx, cy), r),
                    (1.0, 0.0, 0.0, 1.0, -cx, -cy))
            else
                t = r
            end
        elseif name == "skewx"
            length(args) == 1 || error("SVG skewX transform needs 1 argument")
            t = (1.0, 0.0, tan(args[1] * π / 180.0), 1.0, 0.0, 0.0)
        elseif name == "skewy"
            length(args) == 1 || error("SVG skewY transform needs 1 argument")
            t = (1.0, tan(args[1] * π / 180.0), 0.0, 1.0, 0.0, 0.0)
        else
            error("unsupported SVG transform $name")
        end
        transform = _svg_compose_transform(transform, t)
        pos = nextind(s, m.offset, length(m.match))
    end
    if pos <= lastindex(s)
        gap = SubString(s, pos, lastindex(s))
        occursin(r"[^\s,]", gap) &&
            error("SVG transform list contains unsupported syntax near $(repr(String(gap)))")
    end
    return transform
end

const _SVG_NUMBER_TOKEN_RE =
    r"^[-+]?(?:(?:\d+\.\d*)|(?:\.\d+)|(?:\d+))(?:[eE][-+]?\d+)?$"

# The path grammar makes each arc flag the single character `0` or `1`, so
# a flag may run straight into the next value ("a1 1 0 0110 10" has flags 0
# and 1 and endpoint (10, 10)). Consume the flag character and leave any
# remaining characters of the lexed number as the next token.
function _svg_take_arc_flag!(tokens::Vector{String}, i::Int, name)
    i <= length(tokens) && !_svg_is_command(tokens[i]) ||
        error("SVG path command A is missing numbers")
    token = tokens[i]
    flag = token[1]
    (flag == '0' || flag == '1') || error("SVG arc $name flag must be 0 or 1")
    ncodeunits(token) == 1 && return flag == '1', i + 1
    rest = token[2:end]
    occursin(_SVG_NUMBER_TOKEN_RE, rest) || error("SVG arc $name flag must be 0 or 1")
    tokens[i] = rest
    return flag == '1', i
end

function _svg_arc_parameters(
        start_x::T, start_y::T, rx::T, ry::T,
        rotation_deg::T, large_arc::Bool, sweep::Bool,
        stop_x::T, stop_y::T) where {T<:AbstractFloat}
    φ = mod(rotation_deg, T(360)) * T(π) / T(180)
    cosφ = cos(φ)
    sinφ = sin(φ)
    dx = _stable_midpoint(start_x, -stop_x)
    dy = _stable_midpoint(start_y, -stop_y)
    x1p = cosφ * dx + sinφ * dy
    y1p = -sinφ * dx + cosφ * dy

    λ = x1p^2 / rx^2 + y1p^2 / ry^2
    isfinite(λ) || return nothing
    if λ > one(T)
        radius_scale = sqrt(λ)
        rx *= radius_scale
        ry *= radius_scale
    end

    rx2 = rx^2
    ry2 = ry^2
    x1p2 = x1p^2
    y1p2 = y1p^2
    denom = rx2 * y1p2 + ry2 * x1p2
    (isfinite(denom) && !iszero(denom)) || return nothing
    numer = rx2 * ry2 - rx2 * y1p2 - ry2 * x1p2
    ratio = numer / denom
    isfinite(ratio) || return nothing
    coef = (large_arc == sweep ? -one(T) : one(T)) *
           sqrt(max(zero(T), ratio))
    cxp = coef * rx * y1p / ry
    cyp = coef * -ry * x1p / rx
    cx = cosφ * cxp - sinφ * cyp +
         _stable_midpoint(start_x, stop_x)
    cy = sinφ * cxp + cosφ * cyp +
         _stable_midpoint(start_y, stop_y)

    ux = (x1p - cxp) / rx
    uy = (y1p - cyp) / ry
    vx = (-x1p - cxp) / rx
    vy = (-y1p - cyp) / ry
    θ1 = atan(uy, ux)
    Δθ = atan(ux * vy - uy * vx, ux * vx + uy * vy)
    two_pi = T(2) * T(π)
    !sweep && Δθ > zero(T) && (Δθ -= two_pi)
    sweep && Δθ < zero(T) && (Δθ += two_pi)
    params = (cosφ, sinφ, rx, ry, cx, cy, θ1, Δθ)
    return all(isfinite, params) ? params : nothing
end

function _svg_arc_sample_points(
        params, segments::Int, output_scale)
    cosφ, sinφ, rx, ry, cx, cy, θ1, Δθ = params
    quarter_turns = max(
        1, ceil(Int, abs(Float64(Δθ)) / (π / 2.0)))
    n = _geometry_checked_mul(
        quarter_turns, segments, "SVG arc sample count")
    n <= _GEOMETRY_MAX_BUFFER_ELEMENTS ||
        throw(ArgumentError(
            "SVG arc generated buffer exceeds the " *
            "$_GEOMETRY_MAX_BUFFER_ELEMENTS-element safety limit"))
    points = Vector{Vec2{Float64}}(undef, n)
    for step in 1:n
        θ = θ1 + Δθ * step / n
        x = (cosφ * rx * cos(θ) -
             sinφ * ry * sin(θ) + cx) * output_scale
        y = (sinφ * rx * cos(θ) +
             cosφ * ry * sin(θ) + cy) * output_scale
        xf = Float64(x)
        yf = Float64(y)
        (isfinite(xf) && isfinite(yf)) || return nothing
        points[step] = Vec2(xf, yf)
    end
    return points
end

function _svg_arc_points_big(
        start::Vec2{Float64}, rx::Float64, ry::Float64,
        rotation_deg::Float64, large_arc::Bool, sweep::Bool,
        stop::Vec2{Float64}, segments::Int)
    return setprecision(BigFloat, 4352) do
        params = _svg_arc_parameters(
            BigFloat(start.x), BigFloat(start.y),
            BigFloat(rx), BigFloat(ry), BigFloat(rotation_deg),
            large_arc, sweep,
            BigFloat(stop.x), BigFloat(stop.y))
        params === nothing && return nothing
        _svg_arc_sample_points(params, segments, one(BigFloat))
    end
end

function _svg_arc_points(start::Vec2{Float64}, rx::Float64, ry::Float64,
                         rotation_deg::Float64, large_arc::Bool, sweep::Bool,
                         stop::Vec2{Float64}, segments::Int)
    rx < 0.0 && error("SVG arc radius must be non-negative")
    ry < 0.0 && error("SVG arc radius must be non-negative")
    (isfinite(start.x) && isfinite(start.y) &&
     isfinite(stop.x) && isfinite(stop.y) &&
     isfinite(rx) && isfinite(ry) && isfinite(rotation_deg)) ||
        throw(ArgumentError("SVG arc values must be finite"))
    (start == stop) && return Vec2{Float64}[]
    (rx == 0.0 || ry == 0.0) && return [stop]

    rx = abs(rx)
    ry = abs(ry)
    params = _svg_arc_parameters(
        start.x, start.y, rx, ry, rotation_deg,
        large_arc, sweep, stop.x, stop.y)
    if params !== nothing
        points = _svg_arc_sample_points(params, segments, 1.0)
        if points !== nothing
            points[end] = stop
            return points
        end
    end

    coordinate_scale = max(
        max(max(abs(start.x), abs(start.y)),
            max(abs(stop.x), abs(stop.y))),
        max(rx, ry))
    scaled_params = _svg_arc_parameters(
        start.x / coordinate_scale,
        start.y / coordinate_scale,
        rx / coordinate_scale,
        ry / coordinate_scale,
        rotation_deg,
        large_arc, sweep,
        stop.x / coordinate_scale,
        stop.y / coordinate_scale)
    if scaled_params !== nothing
        points = _svg_arc_sample_points(
            scaled_params, segments, coordinate_scale)
        if points !== nothing
            points[end] = stop
            return points
        end
    end

    points = _svg_arc_points_big(
        start, rx, ry, rotation_deg,
        large_arc, sweep, stop, segments)
    points === nothing &&
        throw(ArgumentError(
            "SVG arc cannot be represented with finite Float64 points"))
    points[end] = stop
    return points
end

# Token cursor of `_svg_path_points`. Keeping the mutable parse position in a
# struct (instead of variables captured and reassigned by closures, which Julia
# boxes) keeps the per-number path type-stable.
mutable struct _SVGPathCursor
    tokens::Vector{String}
    i::Int
    current::Vec2{Float64}
end

_svg_path_next_is_number(c::_SVGPathCursor) =
    c.i <= length(c.tokens) && !_svg_is_command(c.tokens[c.i])

function _svg_path_read_number!(c::_SVGPathCursor, context)
    c.i <= length(c.tokens) || error("SVG path command $context is missing numbers")
    token = c.tokens[c.i]
    _svg_is_command(token) && error("SVG path command $context is missing numbers")
    v = parse(Float64, token)
    isfinite(v) || error("SVG path number must be finite")
    c.i += 1
    return v
end

function _svg_path_read_point!(c::_SVGPathCursor, relative::Bool, context)
    x = _svg_path_read_number!(c, context)
    y = _svg_path_read_number!(c, context)
    p = Vec2(x, y)
    return relative ? c.current + p : p
end

_svg_path_reflect(c::_SVGPathCursor, control::Vec2{Float64}) =
    Vec2(2.0 * c.current.x - control.x, 2.0 * c.current.y - control.y)

# Emit the active subpath (when it has points) and return the next one.
function _svg_path_finish!(paths::Vector{SVGPath}, active::Vector{Vec2{Float64}},
                           closed::Bool)
    isempty(active) && return active
    closed && length(active) > 1 && active[end] == active[1] && pop!(active)
    length(active) >= 2 && push!(paths, SVGPath(:path, active, closed))
    return Vec2{Float64}[]
end

function _svg_path_points(raw::AbstractString, segments::Int)
    c = _SVGPathCursor(_svg_lex(raw, _SVG_PATH_TOKEN_RE, "SVG path data"), 1,
                       Vec2(0.0, 0.0))
    tokens = c.tokens
    paths = SVGPath[]
    cmd = '\0'
    start = Vec2(0.0, 0.0)
    active = Vec2{Float64}[]
    last_cubic_control::Union{Nothing,Vec2{Float64}} = nothing
    last_quadratic_control::Union{Nothing,Vec2{Float64}} = nothing

    while c.i <= length(tokens)
        if _svg_is_command(tokens[c.i])
            cmd = tokens[c.i][1]
            c.i += 1
        elseif cmd == '\0'
            error("SVG path data must start with a command")
        end
        upper = uppercase(cmd)
        relative = islowercase(cmd)

        if upper == 'M'
            p = _svg_path_read_point!(c, relative, cmd)
            active = _svg_path_finish!(paths, active, false)
            c.current = p
            start = p
            active = [p]
            cmd = relative ? 'l' : 'L'
            while _svg_path_next_is_number(c)
                c.current = _svg_path_read_point!(c, relative, cmd)
                push!(active, c.current)
            end
            last_cubic_control = nothing
            last_quadratic_control = nothing
        elseif upper == 'L'
            while _svg_path_next_is_number(c)
                c.current = _svg_path_read_point!(c, relative, cmd)
                push!(active, c.current)
            end
            last_cubic_control = nothing
            last_quadratic_control = nothing
        elseif upper == 'H'
            while _svg_path_next_is_number(c)
                x = _svg_path_read_number!(c, cmd)
                c.current = Vec2(relative ? c.current.x + x : x, c.current.y)
                push!(active, c.current)
            end
            last_cubic_control = nothing
            last_quadratic_control = nothing
        elseif upper == 'V'
            while _svg_path_next_is_number(c)
                y = _svg_path_read_number!(c, cmd)
                c.current = Vec2(c.current.x, relative ? c.current.y + y : y)
                push!(active, c.current)
            end
            last_cubic_control = nothing
            last_quadratic_control = nothing
        elseif upper == 'Q'
            while _svg_path_next_is_number(c)
                control = _svg_path_read_point!(c, relative, cmd)
                stop = _svg_path_read_point!(c, relative, cmd)
                origin = c.current
                for step in 1:segments
                    push!(active, _font_quadratic(origin, control, stop,
                                                  step / Float64(segments)))
                end
                c.current = stop
                last_quadratic_control = control
            end
            last_cubic_control = nothing
        elseif upper == 'T'
            while _svg_path_next_is_number(c)
                control = last_quadratic_control === nothing ? c.current :
                          _svg_path_reflect(c, last_quadratic_control)
                stop = _svg_path_read_point!(c, relative, cmd)
                origin = c.current
                for step in 1:segments
                    push!(active, _font_quadratic(origin, control, stop,
                                                  step / Float64(segments)))
                end
                c.current = stop
                last_quadratic_control = control
            end
            last_cubic_control = nothing
        elseif upper == 'C'
            while _svg_path_next_is_number(c)
                c1 = _svg_path_read_point!(c, relative, cmd)
                c2 = _svg_path_read_point!(c, relative, cmd)
                stop = _svg_path_read_point!(c, relative, cmd)
                origin = c.current
                for step in 1:segments
                    push!(active, _font_bezier(origin, c1, c2, stop,
                                               step / Float64(segments)))
                end
                c.current = stop
                last_cubic_control = c2
            end
            last_quadratic_control = nothing
        elseif upper == 'S'
            while _svg_path_next_is_number(c)
                c1 = last_cubic_control === nothing ? c.current :
                     _svg_path_reflect(c, last_cubic_control)
                c2 = _svg_path_read_point!(c, relative, cmd)
                stop = _svg_path_read_point!(c, relative, cmd)
                origin = c.current
                for step in 1:segments
                    push!(active, _font_bezier(origin, c1, c2, stop,
                                               step / Float64(segments)))
                end
                c.current = stop
                last_cubic_control = c2
            end
            last_quadratic_control = nothing
        elseif upper == 'A'
            while _svg_path_next_is_number(c)
                rx = _svg_path_read_number!(c, cmd)
                ry = _svg_path_read_number!(c, cmd)
                rotation = _svg_path_read_number!(c, cmd)
                large_arc, c.i = _svg_take_arc_flag!(tokens, c.i, "large-arc")
                sweep, c.i = _svg_take_arc_flag!(tokens, c.i, "sweep")
                stop = _svg_path_read_point!(c, relative, cmd)
                append!(active, _svg_arc_points(c.current, rx, ry, rotation,
                                                large_arc, sweep, stop,
                                                segments))
                c.current = stop
            end
            last_cubic_control = nothing
            last_quadratic_control = nothing
        elseif upper == 'Z'
            active = _svg_path_finish!(paths, active, true)
            c.current = start
            # Closepath has no implicit coordinate form. A later explicit
            # drawing command starts a new subpath at the closed origin.
            cmd = '\0'
            active = [c.current]
            last_cubic_control = nothing
            last_quadratic_control = nothing
        else
            error("unsupported SVG path command $cmd")
        end
    end
    _svg_path_finish!(paths, active, false)
    return paths
end

# preserveAspectRatio (SVG 1.1 section 7.8): alignment per axis
# (:min/:mid/:max, or :none for non-uniform scaling) and :meet or :slice.
function _svg_preserve_aspect_ratio(raw::Union{Nothing,AbstractString})
    raw === nothing && return :mid, :mid, :meet
    tokens = split(strip(String(raw)))
    !isempty(tokens) && tokens[1] == "defer" && (tokens = tokens[2:end])
    (1 <= length(tokens) <= 2) || error("unsupported SVG preserveAspectRatio $raw")
    align = tokens[1]
    mode = length(tokens) == 2 ? tokens[2] : "meet"
    (mode == "meet" || mode == "slice") ||
        error("unsupported SVG preserveAspectRatio $raw")
    align == "none" && return :none, :none, :meet
    m = match(r"^x(Min|Mid|Max)Y(Min|Mid|Max)$", align)
    m === nothing && error("unsupported SVG preserveAspectRatio $raw")
    axis(name) = name == "Min" ? :min : name == "Mid" ? :mid : :max
    return axis(m.captures[1]), axis(m.captures[2]), Symbol(mode)
end

# The viewBox-to-viewport transform of SVG 2 section 8.2 for the viewport
# (ex, ey, ew, eh); a plain translation without a viewBox.
function _svg_viewbox_transform(attrs::AbstractDict, ex::Float64, ey::Float64,
                                ew::Float64, eh::Float64)
    raw = get(attrs, "viewbox", nothing)
    raw === nothing && return (1.0, 0.0, 0.0, 1.0, ex, ey)
    values = _svg_numbers(raw)
    length(values) == 4 || error("SVG viewBox must contain four numbers")
    vx, vy, vw, vh = values
    (vw > 0.0 && vh > 0.0) || error("SVG viewBox width/height must be positive")
    align_x, align_y, mode = _svg_preserve_aspect_ratio(get(attrs, "preserveaspectratio", nothing))
    sx = ew / vw
    sy = eh / vh
    if align_x !== :none
        sx = sy = mode === :slice ? max(sx, sy) : min(sx, sy)
    end
    tx = ex - vx * sx
    ty = ey - vy * sy
    align_x === :mid && (tx += (ew - vw * sx) / 2)
    align_x === :max && (tx += ew - vw * sx)
    align_y === :mid && (ty += (eh - vh * sy) / 2)
    align_y === :max && (ty += eh - vh * sy)
    return (sx, 0.0, 0.0, sy, tx, ty)
end

# Viewport box and content transform of a symbol instantiated by `use`: the
# symbol becomes a nested viewport whose width/height come from the `use`,
# then from the symbol, and default to 100% (SVG 2 sections 5.5 and 5.6.2).
# A zero width or height disables rendering (`nothing`). The third value is
# the size of the symbol's own user coordinate system (its viewBox, else the
# viewport), which percentage lengths of its content refer to (SVG 1.1
# section 7.10: the viewport in place for the current user coordinate system).
function _svg_symbol_viewport(use_attrs::AbstractDict, symbol_attrs::AbstractDict,
                              viewport::NTuple{2,Float64})
    dimension(key, axis) =
        haskey(use_attrs, key) ? _svg_length(use_attrs, key; viewport) :
        haskey(symbol_attrs, key) ? _svg_length(symbol_attrs, key; viewport) :
        viewport[axis]
    w = dimension("width", 1)
    h = dimension("height", 2)
    (w < 0.0 || h < 0.0) && error("SVG symbol viewport width/height must be non-negative")
    (w > 0.0 && h > 0.0) || return nothing, _svg_identity_transform(), viewport
    x = _svg_length(symbol_attrs, "x", 0.0; viewport)
    y = _svg_length(symbol_attrs, "y", 0.0; viewport)
    transform = _svg_viewbox_transform(symbol_attrs, x, y, w, h)
    view_box = get(symbol_attrs, "viewbox", nothing)
    inner = view_box === nothing ? (w, h) : (begin
        values = _svg_numbers(view_box)
        (values[3], values[4])
    end)
    return (x, y, x + w, y + h), transform, inner
end

# The user-agent style sheet gives symbol `overflow: hidden` (SVG 2 section
# 5.5 and appendix D), clipping its content to the viewport.
function _svg_symbol_clips_overflow(attrs::AbstractDict,
                                    css_rules::Vector{_SVGStyleRule},
                                    context::Union{Nothing,_SVGElementContext})
    local_attrs = _svg_cascaded_style_attrs(attrs, css_rules, "symbol", context,
                                            ("overflow",))
    value = lowercase(strip(get(local_attrs, "overflow", "hidden")))
    (value == "hidden" || value == "scroll" || value == "clip") && return true
    (value == "visible" || value == "auto") && return false
    error("unsupported SVG overflow $value")
end

struct _SVGTag
    closing::Bool
    name::String
    attrs::Dict{String,String}
    self_closing::Bool
end

_svg_is_container_tag(name::String) =
    name == "svg" || name == "g" || name == "defs" || name == "clippath" ||
    name == "mask" || name == "symbol"

mutable struct _SVGParseState
    tags::Vector{_SVGTag}
    # Selector-matching context of every opening tag in document order.
    contexts::Vector{Union{Nothing,_SVGElementContext}}
    # Index of the tag that closes each opening tag's element.
    closers::Vector{Int}
    # Index of the container tag enclosing each opening tag (0 at the top).
    parents::Vector{Int}
    ids::Dict{String,Int}
    css_rules::Vector{_SVGStyleRule}
    segments::Int
    circle_n::Int
    root_reference_bbox::NTuple{4,Float64}
    # Size of the root user coordinate system, for percentage lengths.
    viewport::NTuple{2,Float64}
    clip_definitions::Dict{String,_SVGClipDefinition}
    mask_definitions::Dict{String,_SVGClipDefinition}
    next_element_id::Int
    # Elements currently instantiated by `use`, to reject circular references.
    active_uses::Vector{Int}
    # clipPath/mask elements whose content is being parsed, likewise.
    active_definitions::Vector{Int}
    # Number of `use` instantiations so far (see `_svg_use_instance_limit`).
    use_instances::Int
end

# Every `use` re-parses the element it references, so a chain in which each
# level uses the previous one twice doubles the work per level and a few
# hundred bytes can demand gigabytes. Documents that place one `use` per
# marker have as many instances as tags, so the limit grows with the document:
# it bounds the expansion factor, not the document size.
const _SVG_MIN_USE_INSTANCES = 4096
const _SVG_USE_INSTANCES_PER_TAG = 32
_svg_use_instance_limit(state::_SVGParseState) =
    max(_SVG_MIN_USE_INSTANCES, _SVG_USE_INSTANCES_PER_TAG * length(state.tags))

const _SVG_RENDERED_TAGS = Set(["svg", "g", "defs", "clippath", "mask", "symbol",
                                "path", "rect", "line", "circle", "ellipse",
                                "polygon", "polyline", "use"])

# Comments are not markup: tags inside them are neither rendered nor selector
# siblings (XML 1.0 section 2.5). Inside a CDATA section `<!--` is character
# data (XML 1.0 section 2.7), so CDATA sections are kept whole.
const _SVG_CDATA_OR_COMMENT_RE = r"(?s)<!\[CDATA\[.*?\]\]>|<!--.*?-->"
_svg_strip_comments(raw::AbstractString) =
    replace(String(raw),
            _SVG_CDATA_OR_COMMENT_RE => s -> startswith(s, "<!--") ? "" : s)

# Markup with CDATA sections removed: their character data (a script's
# `a<b`, say) holds no elements.
_svg_strip_cdata(raw::AbstractString) =
    replace(String(raw), r"(?s)<!\[CDATA\[.*?\]\]>" => "")

# The element tags the parser renders, with the selector context of each
# opening tag. Every element of the document (including `style`, `title`,
# `desc`, `text`, `a` and other elements that are not rendered here) is a
# node of the selector tree, so structural pseudo-classes, sibling and
# child/descendant combinators see the document's real element tree
# (Selectors Level 4 sections 13-15).
function _svg_tags(raw::AbstractString)
    tags = _SVGTag[]
    contexts = Union{Nothing,_SVGElementContext}[]
    ancestors = _SVGAncestorStack()
    siblings = _SVGSiblingStack([_SVGSiblingState()])
    for m in eachmatch(r"<\s*(/)?\s*([A-Za-z_][-A-Za-z0-9_:.]*)([^>]*)>",
                       _svg_strip_cdata(raw))
        closing = m.captures[1] !== nothing
        name = lowercase(m.captures[2])
        self_closing = occursin(r"/\s*>$", m.match)
        attrs = _svg_attrs(m.captures[3])
        context = nothing
        if closing
            !isempty(ancestors) && pop!(ancestors)
            length(siblings) > 1 && pop!(siblings)
        else
            context = _svg_element_context(name, attrs, ancestors, siblings[end])
            _svg_record_sibling!(siblings[end], context)
            if !self_closing
                push!(ancestors, context)
                push!(siblings, _SVGSiblingState())
            end
        end
        name in _SVG_RENDERED_TAGS || continue
        push!(tags, _SVGTag(closing, name, attrs, self_closing))
        push!(contexts, context)
    end
    return tags, contexts
end

# Element extents depend only on document structure, so they are resolved
# once; `use` instantiation reuses them (and the selector contexts from
# `_svg_tags`), matching CSS selectors against the referenced element's
# original position in the tree.
function _svg_tag_structure(tags::Vector{_SVGTag})
    closers = collect(eachindex(tags))
    parents = zeros(Int, length(tags))
    ids = Dict{String,Int}()
    open_containers = Int[]
    for (k, tag) in enumerate(tags)
        container = _svg_is_container_tag(tag.name)
        if tag.closing
            container || continue
            !isempty(open_containers) && (closers[pop!(open_containers)] = k)
            continue
        end
        isempty(open_containers) || (parents[k] = open_containers[end])
        haskey(tag.attrs, "id") && get!(ids, tag.attrs["id"], k)
        container && !tag.self_closing && push!(open_containers, k)
    end
    # An unclosed container extends to the end of the document.
    for k in open_containers
        closers[k] = length(tags)
    end
    return closers, parents, ids
end

# Presentation style that the element at tag index `k` inherits from its
# document ancestors.
function _svg_inherited_style(state::_SVGParseState, k::Int)
    chain = Int[]
    a = state.parents[k]
    while a != 0
        push!(chain, a)
        a = state.parents[a]
    end
    style = _SVG_DEFAULT_STYLE
    for a in Iterators.reverse(chain)
        tag = state.tags[a]
        style = _svg_style_from_attrs(style, tag.attrs, state.css_rules, tag.name,
                                      state.contexts[a]; viewport=state.viewport)
    end
    return style
end

# The clipPath (`kind === :clip`) or mask definition with the given id. Its
# content is parsed on first use, wherever the element appears in the
# document, so references may precede definitions. The content is parsed in
# the clipPath/mask element's own frame (its `transform` included, its
# ancestors' transforms excluded), which is the user space of the referencing
# element (SVG 1.1 sections 14.3.5 and 14.4); its presentation properties
# inherit from the definition's own ancestors.
const _SVG_MAX_REFERENCE_DEPTH = 256

function _svg_definition!(state::_SVGParseState, id::String, kind::Symbol)
    definitions = kind === :clip ? state.clip_definitions : state.mask_definitions
    definition = get(definitions, id, nothing)
    definition === nothing || return definition
    label = kind === :clip ? "clip-path" : "mask"
    target = get(state.ids, id, 0)
    (target != 0 && state.tags[target].name == (kind === :clip ? "clippath" : "mask")) ||
        error("SVG $label references unknown id $id")
    target in state.active_definitions &&
        error("SVG $label creates a circular reference to $id")
    # Each nested definition parses recursively; a bound keeps a long chain
    # of clip-path/mask references from overflowing the stack (about 800
    # levels on the main task).
    length(state.active_definitions) + length(state.active_uses) <
        _SVG_MAX_REFERENCE_DEPTH ||
        error("SVG $label references nest deeper than $(_SVG_MAX_REFERENCE_DEPTH) levels at $id")
    style = _svg_inherited_style(state, target)
    push!(state.active_definitions, target)
    try
        _svg_parse_range!(state, target, state.closers[target], SVGPath[],
                          _svg_identity_transform(), style, true, :visible)
    finally
        pop!(state.active_definitions)
    end
    return definitions[id]
end

function _svg_load_spec_definition!(state::_SVGParseState,
                                    spec::Union{Nothing,_SVGClipSpec}, kind::Symbol)
    spec === nothing && return nothing
    spec.kind === :url || return nothing
    return _svg_definition!(state, spec.id::String, kind)
end

# Render the tags `first:last` into `out`, starting from the given inherited
# transform, style, display and visibility. clipPath and mask elements are not
# rendered in the normal flow: their content is parsed by `_svg_definition!`
# when an element references them, and a range that starts at such an element
# registers its definition.
function _svg_parse_range!(state::_SVGParseState, first::Int, last::Int,
                           out::Vector{SVGPath}, transform0, style0::SVGStyle,
                           display0::Bool, visibility0::Symbol)
    segments = state.segments
    circle_n = state.circle_n
    viewport = state.viewport
    css_rules = state.css_rules
    root_reference_bbox = state.root_reference_bbox
    clip_definitions = state.clip_definitions
    mask_definitions = state.mask_definitions
    paths = out
    transform_stack = [transform0]
    style_stack = [style0]
    display_stack = [display0]
    visibility_stack = [visibility0]
    clip_stack = [_SVGClipApplication[]]
    mask_stack = [_SVGClipApplication[]]
    container_definition_stack = Union{Nothing,_SVGContainerDefinition}[nothing]
    container_paths_stack = [SVGPath[]]

    k = first - 1
    while k < last
        k += 1
        parsed = state.tags[k]
        closing = parsed.closing
        tag = parsed.name
        attrs = parsed.attrs
        self_closing = parsed.self_closing
        context = state.contexts[k]

        if _svg_is_container_tag(tag)
            if closing
                if length(container_paths_stack) > 1
                    collected_paths = pop!(container_paths_stack)
                    definition = pop!(container_definition_stack)
                    if definition !== nothing && definition.bbox_clip !== nothing
                        if definition.kind === :element &&
                           display_stack[end] && visibility_stack[end] === :visible &&
                           length(paths) > definition.render_start
                            rendered_paths = paths[(definition.render_start + 1):end]
                            deleteat!(paths, (definition.render_start + 1):length(paths))
                            append!(paths,
                                    _svg_apply_clip_paths(rendered_paths,
                                                          [definition.bbox_clip],
                                                          clip_definitions))
                        end
                        collected_paths =
                            _svg_apply_clip_paths(collected_paths,
                                                  [definition.bbox_clip],
                                                  clip_definitions)
                    end
                    if definition !== nothing && definition.bbox_mask !== nothing
                        if definition.kind === :element &&
                           display_stack[end] && visibility_stack[end] === :visible &&
                           length(paths) > definition.render_start
                            rendered_paths = paths[(definition.render_start + 1):end]
                            deleteat!(paths, (definition.render_start + 1):length(paths))
                            append!(paths,
                                    _svg_apply_mask_paths(rendered_paths,
                                                          [definition.bbox_mask],
                                                          mask_definitions))
                        end
                        collected_paths =
                            _svg_apply_mask_paths(collected_paths,
                                                  [definition.bbox_mask],
                                                  mask_definitions)
                    end
                    if definition !== nothing && definition.kind === :clip
                        definition.id !== nothing &&
                            (clip_definitions[definition.id] =
                                _SVGClipDefinition(copy(collected_paths),
                                                   definition.units,
                                                   :luminance))
                    elseif definition !== nothing && definition.kind === :mask
                        definition.id !== nothing &&
                            (mask_definitions[definition.id] =
                                _SVGClipDefinition(_svg_mask_definition_paths(collected_paths,
                                                                              definition.mask_type),
                                                   definition.units,
                                                   definition.mask_type))
                    else
                        append!(container_paths_stack[end], collected_paths)
                    end
                end
                length(transform_stack) > 1 && pop!(transform_stack)
                length(style_stack) > 1 && pop!(style_stack)
                length(display_stack) > 1 && pop!(display_stack)
                length(visibility_stack) > 1 && pop!(visibility_stack)
                length(clip_stack) > 1 && pop!(clip_stack)
                length(mask_stack) > 1 && pop!(mask_stack)
            else
                # A symbol renders only through `use` (SVG 1.1 section 5.5).
                if (tag == "clippath" || tag == "mask" || tag == "symbol") && k != first
                    k = state.closers[k]
                    continue
                end
                if self_closing && tag == "clippath" && haskey(attrs, "id")
                    clip_definitions[attrs["id"]] =
                        _SVGClipDefinition(SVGPath[],
                                           _svg_clip_path_units(attrs),
                                           :luminance)
                end
                if self_closing && tag == "mask" && haskey(attrs, "id")
                    mask_definitions[attrs["id"]] =
                        _SVGClipDefinition(SVGPath[],
                                           _svg_mask_content_units(attrs),
                                           _svg_mask_type(attrs, css_rules, tag,
                                                          context))
                end
                if !self_closing
                    display_ok, visibility =
                        (tag == "defs" || tag == "clippath" || tag == "mask") ?
                        (false, visibility_stack[end]) :
                        _svg_display_visibility(display_stack[end],
                                                visibility_stack[end], attrs,
                                                css_rules, tag, context)
                    local_clip_spec =
                        tag == "defs" ? nothing :
                        _svg_clip_spec_from_attrs(attrs, css_rules, tag,
                                                  context, segments, circle_n)
                    local_mask_spec =
                        tag == "defs" ? nothing :
                        _svg_mask_spec_from_attrs(attrs, css_rules, tag,
                                                  context, circle_n)
                    child_clip_ids = copy(clip_stack[end])
                    child_mask_ids = copy(mask_stack[end])
                    local_bbox_clip = nothing
                    local_bbox_mask = nothing
                    # symbol has no transform attribute (SVG 1.1 section
                    # 5.5); `use` places it through its viewport instead.
                    container_transform = tag == "symbol" ? transform_stack[end] :
                        _svg_compose_transform(transform_stack[end],
                                               _svg_transform_from_attrs(attrs))
                    if local_clip_spec !== nothing
                        clip_definition =
                            _svg_load_spec_definition!(state, local_clip_spec, :clip)
                        if _svg_clip_spec_uses_bbox(local_clip_spec) ||
                           (clip_definition !== nothing &&
                            clip_definition.units === :objectBoundingBox)
                            local_bbox_clip =
                                _SVGClipApplication(local_clip_spec,
                                                    :container_bbox,
                                                    root_reference_bbox,
                                                    container_transform)
                        else
                            push!(child_clip_ids,
                                  _SVGClipApplication(local_clip_spec, :container,
                                                      root_reference_bbox,
                                                      container_transform))
                        end
                    end
                    if local_mask_spec !== nothing
                        mask_definition =
                            _svg_load_spec_definition!(state, local_mask_spec, :mask)
                        if mask_definition !== nothing &&
                           mask_definition.units === :objectBoundingBox
                            local_bbox_mask =
                                _SVGClipApplication(local_mask_spec,
                                                    :container_bbox,
                                                    root_reference_bbox,
                                                    container_transform)
                        else
                            push!(child_mask_ids,
                                  _SVGClipApplication(local_mask_spec, :container,
                                                      root_reference_bbox,
                                                      container_transform))
                        end
                    end
                    push!(transform_stack, container_transform)
                    push!(style_stack,
                          _svg_style_from_attrs(style_stack[end], attrs, css_rules,
                                                tag, context; viewport))
                    push!(display_stack, display_ok)
                    push!(visibility_stack, visibility)
                    push!(clip_stack, child_clip_ids)
                    push!(mask_stack, child_mask_ids)
                    definition = if tag == "clippath"
                        _SVGContainerDefinition(:clip, get(attrs, "id", nothing),
                                                _svg_clip_path_units(attrs),
                                                local_bbox_clip, local_bbox_mask,
                                                :luminance, length(paths))
                    elseif tag == "mask"
                        _SVGContainerDefinition(:mask, get(attrs, "id", nothing),
                                                _svg_mask_content_units(attrs),
                                                local_bbox_clip, local_bbox_mask,
                                                _svg_mask_type(attrs, css_rules, tag,
                                                               context),
                                                length(paths))
                    else
                        _SVGContainerDefinition(:element,
                                                get(attrs, "id", nothing),
                                                :userSpaceOnUse,
                                                local_bbox_clip, local_bbox_mask,
                                                :luminance, length(paths))
                    end
                    push!(container_definition_stack, definition)
                    push!(container_paths_stack, SVGPath[])
                end
            end
            continue
        end
        closing && continue

        local_transform = _svg_transform_from_attrs(attrs)
        total_transform = _svg_compose_transform(transform_stack[end],
                                                 local_transform)
        style = _svg_style_from_attrs(style_stack[end], attrs, css_rules, tag,
                                      context; viewport)
        display_ok, visibility =
            _svg_display_visibility(display_stack[end], visibility_stack[end],
                                    attrs, css_rules, tag, context)
        tag == "use" && (!display_ok || visibility !== :visible) && continue
        # The user space of a `use` element includes its x/y translation
        # (SVG 1.1 section 5.6; SVG 2 section 5.6.2).
        user_transform = tag == "use" ?
            _svg_compose_transform(total_transform,
                                   (1.0, 0.0, 0.0, 1.0,
                                    _svg_length(attrs, "x", 0.0; viewport),
                                    _svg_length(attrs, "y", 0.0; viewport))) :
            total_transform
        clip_applications = copy(clip_stack[end])
        mask_applications = copy(mask_stack[end])
        local_clip_spec = _svg_clip_spec_from_attrs(attrs, css_rules, tag,
                                                    context, segments, circle_n)
        if local_clip_spec !== nothing
            _svg_load_spec_definition!(state, local_clip_spec, :clip)
            push!(clip_applications,
                  _SVGClipApplication(local_clip_spec, :local,
                                      root_reference_bbox, user_transform))
        end
        local_mask_spec = _svg_mask_spec_from_attrs(attrs, css_rules, tag,
                                                    context, circle_n)
        if local_mask_spec !== nothing
            _svg_load_spec_definition!(state, local_mask_spec, :mask)
            push!(mask_applications,
                  _SVGClipApplication(local_mask_spec, :local,
                                      root_reference_bbox, user_transform))
        end
        raw_paths = SVGPath[]
        if tag == "use"
            href_id = _svg_local_href_id(attrs)
            if href_id !== nothing
                target = get(state.ids, href_id, 0)
                target == 0 && error("SVG use references unknown id $href_id")
                target_tag = state.tags[target].name
                (target_tag == "clippath" || target_tag == "mask") &&
                    error("SVG use cannot reference $(target_tag == "mask" ? "mask" : "clipPath") $href_id")
                (target in state.active_uses || target <= k <= state.closers[target]) &&
                    error("SVG use creates a circular reference to $href_id")
                use_transform = user_transform
                # SVG 1.1 section 5.6 (three.js SVGLoader.js:218-226): the
                # referenced content is rendered as a child of `use`; it
                # inherits from `use`, not from its original ancestors, and its
                # own presentation attributes take precedence. It is rendered
                # in its own frame and then moved by the `use` transform, so
                # clip paths and masks on the referenced content move with it.
                viewport_box = nothing
                content_transform = _svg_identity_transform()
                content_viewport = viewport
                if target_tag == "symbol"
                    viewport_box, content_transform, content_viewport =
                        _svg_symbol_viewport(attrs, state.tags[target].attrs, viewport)
                end
                if viewport_box !== nothing || target_tag != "symbol"
                    state.use_instances += 1
                    state.use_instances <= _svg_use_instance_limit(state) ||
                        throw(ArgumentError(
                            "SVG use elements expand to more than " *
                            "$(_svg_use_instance_limit(state)) instances"))
                    push!(state.active_uses, target)
                    state.viewport = content_viewport
                    try
                        _svg_parse_range!(state, target, state.closers[target],
                                          raw_paths, content_transform,
                                          style, true, :visible)
                    finally
                        state.viewport = viewport
                        pop!(state.active_uses)
                    end
                end
                if viewport_box !== nothing &&
                   _svg_symbol_clips_overflow(state.tags[target].attrs, css_rules,
                                              state.contexts[target])
                    x0, y0, x1, y1 = viewport_box
                    viewport_loop = [Vec2(x0, y0), Vec2(x1, y0), Vec2(x1, y1), Vec2(x0, y1)]
                    clipped_paths = SVGPath[]
                    for path in raw_paths
                        if all(p -> x0 <= p.x <= x1 && y0 <= p.y <= y1, path.points)
                            push!(clipped_paths, path)
                        else
                            append!(clipped_paths,
                                    _svg_clip_path_to_loops(path, [viewport_loop]))
                        end
                    end
                    raw_paths = clipped_paths
                end
                for idx in eachindex(raw_paths)
                    raw_paths[idx] = _svg_transform_path(raw_paths[idx],
                                                         use_transform)
                end
            end
        elseif tag == "path"
            d = get(attrs, "d", nothing)
            d !== nothing && append!(raw_paths, _svg_path_points(d, segments))
        elseif tag == "rect"
            rect = _svg_rect(attrs, segments, viewport)
            rect !== nothing && push!(raw_paths, rect)
        elseif tag == "line"
            line = _svg_line(attrs, viewport)
            line !== nothing && push!(raw_paths, line)
        elseif tag == "circle"
            cx = _svg_length(attrs, "cx", 0.0; viewport)
            cy = _svg_length(attrs, "cy", 0.0; viewport)
            r = _svg_length(attrs, "r", 0.0; viewport)
            points = _svg_ellipse_points(cx, cy, r, r, circle_n)
            !isempty(points) && push!(raw_paths, SVGPath(:circle, points, true))
        elseif tag == "ellipse"
            cx = _svg_length(attrs, "cx", 0.0; viewport)
            cy = _svg_length(attrs, "cy", 0.0; viewport)
            rx = _svg_length(attrs, "rx", 0.0; viewport)
            ry = _svg_length(attrs, "ry", 0.0; viewport)
            points = _svg_ellipse_points(cx, cy, rx, ry, circle_n)
            !isempty(points) && push!(raw_paths, SVGPath(:ellipse, points, true))
        elseif tag == "polygon" || tag == "polyline"
            points_raw = get(attrs, "points", "")
            points = _svg_points(points_raw)
            length(points) >= 2 &&
                push!(raw_paths, SVGPath(Symbol(tag), points, tag == "polygon"))
        end
        # Instantiated `use` content is already transformed and styled, and
        # each referenced element keeps its own element id.
        element_paths = tag == "use" ? raw_paths :
                        [_svg_transform_path(_svg_style_path(path, style),
                                             total_transform)
                         for path in raw_paths]
        !isempty(clip_applications) &&
            (element_paths = _svg_apply_clip_paths(element_paths,
                                                   clip_applications,
                                                   clip_definitions))
        !isempty(mask_applications) &&
            (element_paths = _svg_apply_mask_paths(element_paths,
                                                   mask_applications,
                                                   mask_definitions))
        if tag != "use" && !isempty(element_paths)
            state.next_element_id += 1
            element_paths = [_svg_element_path(path, state.next_element_id)
                             for path in element_paths]
        end
        append!(container_paths_stack[end], element_paths)
        (display_ok && visibility === :visible) || continue
        append!(paths, element_paths)
    end
    return out
end

function _svg_parse(raw::AbstractString; curve_segments::Integer=16,
                    circle_segments::Integer=32)
    segments = _svg_curve_segments(curve_segments)
    circle_n = _svg_circle_segments(circle_segments)
    markup = _svg_strip_comments(raw)
    root = match(r"(?is)<\s*svg\b([^>]*)>", markup)
    root === nothing && error("SVG document is missing <svg> root")
    root_attrs = _svg_attrs(root.captures[1])
    width, height = _svg_root_size(root_attrs)
    root_reference_bbox = _svg_root_reference_bbox(root_attrs, width, height)
    css_rules = _svg_css_rules(markup)
    tags, contexts = _svg_tags(markup)
    closers, parents, ids = _svg_tag_structure(tags)
    viewport = (root_reference_bbox[3] - root_reference_bbox[1],
                root_reference_bbox[4] - root_reference_bbox[2])
    state = _SVGParseState(tags, contexts, closers, parents, ids, css_rules,
                           segments, circle_n, root_reference_bbox, viewport,
                           Dict{String,_SVGClipDefinition}(),
                           Dict{String,_SVGClipDefinition}(), 0, Int[], Int[], 0)
    paths = _svg_parse_range!(state, 1, length(tags), SVGPath[],
                              _svg_identity_transform(), _SVG_DEFAULT_STYLE,
                              true, :visible)
    return SVGDocument(width, height, paths)
end

"""
    load_svg(path; curve_segments=16, circle_segments=32) -> SVGDocument

Load common SVG path, primitive, bounded URL/basic-shape clip-path, and
vector URL mask geometry into an `SVGDocument`.

Paints are read as three.js `SVGLoader` (and the paths' consumers) read
them: a paint server reference (`url(#gradient)`, `url(#pattern)`, with or
without a fallback colour) paints white, the colour `SVGLoader` leaves when it
skips it (SVGLoader.js:243-245), on fill and stroke alike; an unknown
`stroke-linecap` is butt and an unknown `stroke-linejoin` is miter, the default
branches of SVGLoader's cap and join code. Differences from `SVGLoader`:
`currentColor`, `inherit`, `context-fill` and other values that are not a
colour raise an error (SVGLoader warns and paints white). Diff3D applies
`clip-path` and skips drawing the contents of `<clipPath>`
(SVGLoader ignores `clip-path` and draws the contents as ordinary paths);
lengths in a `style` attribute are read at full precision (SVGLoader reads the
browser's style object, which keeps six significant digits); `rect`, `circle`,
`ellipse` and `polygon` paths are marked closed (SVGLoader closes their points
but leaves `autoClose` false); and curves and arcs are sampled into points
here (`curve_segments`; `circle_segments` for circles and ellipses), where
SVGLoader returns curves for the consumer to sample.
"""
load_svg(path::String; kwargs...) = _svg_parse(read(path, String); kwargs...)

"""Alias for [`load_svg`](@ref), matching three.js `SVGLoader` naming."""
SVGLoader(path::String; kwargs...) = load_svg(path; kwargs...)

"""Return closed SVG point loops that can be consumed by `ShapeGeometry`."""
svg_shapes(svg::SVGDocument) =
    [copy(path.points) for path in svg.paths if path.closed && length(path.points) >= 3]

svg_shapes(path::String; kwargs...) = svg_shapes(load_svg(path; kwargs...))

function _svg_element_path_groups(paths::Vector{SVGPath})
    buckets = Dict{Int,Vector{SVGPath}}()
    order = Int[]
    for (idx, path) in enumerate(paths)
        key = path.element_id == 0 ? -idx : path.element_id
        if !haskey(buckets, key)
            buckets[key] = SVGPath[]
            push!(order, key)
        end
        push!(buckets[key], path)
    end
    return [buckets[key] for key in order]
end

function _svg_fill_geometries(paths::Vector{SVGPath})
    # Open subpaths are filled as if closed (SVG 1.1 section 11.3; three.js
    # ShapePath.toShapes triangulates every subpath regardless of autoClose).
    # An open subpath without a fill (a stroked polyline) encloses nothing.
    closed = [path for path in paths
              if length(path.points) >= 3 && (path.closed || path.style.fill !== nothing)]
    isempty(closed) && return BufferGeometry[]
    fill_rule = closed[1].style.fill_rule
    # A self-intersecting loop can have zero net signed area (a bow tie) and
    # still enclose a region, so only the point count is screened here.
    loops = Vector{Vec2{Float64}}[]
    for path in closed
        loop = _font_loop_points(path.points)
        length(loop) >= 3 && push!(loops, loop)
    end
    if _svg_loops_touch(loops)
        geo = _svg_pieces_geometry(_svg_exact_fill_pieces(loops, fill_rule))
        return geo.n_faces > 0 ? [geo] : BufferGeometry[]
    end
    geos = BufferGeometry[]
    for group in _font_fill_groups(loops, fill_rule)
        geo = _font_shape_geometry_with_holes(group.outer, group.holes)
        geo.n_faces > 0 && push!(geos, geo)
    end
    return geos
end

_svg_orient(a::Vec2{Float64}, b::Vec2{Float64}, c::Vec2{Float64}) =
    (b.x - a.x) * (c.y - a.y) - (b.y - a.y) * (c.x - a.x)

# Whether the closed segments ab and cd meet. Orientations within a tolerance
# relative to the segment lengths count as touching, so near-degenerate
# contacts are reported (the caller then takes the exact, always-correct path).
function _svg_segments_meet(a::Vec2{Float64}, b::Vec2{Float64},
                            c::Vec2{Float64}, d::Vec2{Float64})
    eps = 1e-9 * max(1.0, hypot(b.x - a.x, b.y - a.y) * hypot(d.x - c.x, d.y - c.y))
    o1 = _svg_orient(a, b, c)
    o2 = _svg_orient(a, b, d)
    ((o1 > eps && o2 > eps) || (o1 < -eps && o2 < -eps)) && return false
    o3 = _svg_orient(c, d, a)
    o4 = _svg_orient(c, d, b)
    ((o3 > eps && o4 > eps) || (o3 < -eps && o4 < -eps)) && return false
    # Collinear (or nearly): the projections must overlap.
    if abs(o1) <= eps && abs(o2) <= eps
        return max(min(a.x, b.x), min(c.x, d.x)) <= min(max(a.x, b.x), max(c.x, d.x)) + 1e-9 &&
               max(min(a.y, b.y), min(c.y, d.y)) <= min(max(a.y, b.y), max(c.y, d.y)) + 1e-9
    end
    return true
end

# Whether any two non-adjacent edges of `loops` cross or touch: a loop that
# intersects itself or another loop, or meets it at a vertex. The containment
# model of ShapePath.toShapes (`_font_fill_groups`) is exact only for loops
# that do not meet. Edges are swept in x order.
function _svg_loops_touch(loops::Vector{Vector{Vec2{Float64}}})
    edges = NTuple{3,Int}[]  # (loop, edge index, loop length)
    xmin = Float64[]
    for (l, loop) in enumerate(loops), i in eachindex(loop)
        a = loop[i]
        b = loop[i == length(loop) ? 1 : i + 1]
        push!(edges, (l, i, length(loop)))
        push!(xmin, min(a.x, b.x))
    end
    order = sortperm(xmin)
    endpoint(e, second) = (loop = loops[e[1]]; i = e[2];
                           second ? loop[i == e[3] ? 1 : i + 1] : loop[i])
    for (position, ei) in enumerate(order)
        e = edges[ei]
        a = endpoint(e, false)
        b = endpoint(e, true)
        xmax = max(a.x, b.x) + 1e-9
        ylo = min(a.y, b.y) - 1e-9
        yhi = max(a.y, b.y) + 1e-9
        for next in (position + 1):length(order)
            fi = order[next]
            xmin[fi] > xmax && break
            f = edges[fi]
            if e[1] == f[1]
                n = e[3]
                (abs(e[2] - f[2]) == 1 || abs(e[2] - f[2]) == n - 1) && continue
            end
            c = endpoint(f, false)
            d = endpoint(f, true)
            (max(c.y, d.y) < ylo || min(c.y, d.y) > yhi) && continue
            _svg_segments_meet(a, b, c, d) && return true
        end
    end
    return false
end

# Exact fill region of `loops` under `fill_rule` as disjoint convex pieces:
# the plane is cut into vertical slabs at every vertex and edge intersection,
# where edges cannot cross, and each run of filled winding numbers between
# consecutive edge crossings of a slab is one trapezoid (SVG 1.1 section
# 11.3 fill-rule semantics for self-intersecting and overlapping subpaths).
function _svg_exact_fill_pieces(loops::Vector{Vector{Vec2{Float64}}},
                                fill_rule::Symbol)
    fill_rule === :nonzero || fill_rule === :evenodd ||
        error("unsupported fill rule $(fill_rule)")
    xs = _svg_boolean_x_breaks(loops)
    edges = _svg_loop_edges(loops)
    pieces = Vector{Vec2{Float64}}[]
    crossings = NamedTuple{(:y0, :y1, :ym, :dir),Tuple{Float64,Float64,Float64,Int}}[]
    # Only edges whose x range strictly contains a slab's midpoint cross it.
    # The midpoints increase, so edges enter the active set in order of their
    # minimum x and leave it for good once their maximum x is passed; the
    # active edges are visited in edge order, as a scan of all edges would.
    by_min_x = sortperm([min(a.x, b.x) for (a, b) in edges])
    next_edge = 1
    active = Int[]
    for i in 1:(length(xs) - 1)
        x0 = xs[i]
        x1 = xs[i + 1]
        x1 - x0 > 1e-9 || continue
        xm = _stable_midpoint(x0, x1)
        while next_edge <= length(by_min_x)
            a, b = edges[by_min_x[next_edge]]
            min(a.x, b.x) < xm || break
            push!(active, by_min_x[next_edge])
            next_edge += 1
        end
        filter!(e -> max(edges[e][1].x, edges[e][2].x) > xm, active)
        sort!(active)
        empty!(crossings)
        for e in active
            a, b = edges[e]
            ym = _svg_edge_y_at_x(a, b, xm; strict=true)
            ym === nothing && continue
            y0 = _svg_edge_y_at_x(a, b, x0; strict=false)
            y1 = _svg_edge_y_at_x(a, b, x1; strict=false)
            (y0 === nothing || y1 === nothing) && continue
            push!(crossings, (y0=y0, y1=y1, ym=ym, dir=b.x > a.x ? 1 : -1))
        end
        sort!(crossings, by=c -> c.ym)
        winding = 0
        run_start = 0
        for j in eachindex(crossings)
            winding += crossings[j].dir
            inside = _font_fill_inside(winding, fill_rule)
            if inside && run_start == 0
                run_start = j
            elseif !inside && run_start != 0
                lower = crossings[run_start]
                upper = crossings[j]
                points = _font_loop_points([Vec2(x0, lower.y0), Vec2(x1, lower.y1),
                                            Vec2(x1, upper.y1), Vec2(x0, upper.y0)])
                length(points) >= 3 && abs(_font_polygon_area(points)) > 1e-12 &&
                    push!(pieces, _font_orient_loop(points, true))
                run_start = 0
            end
        end
    end
    return pieces
end

# Fan-triangulated geometry of convex counter-clockwise pieces.
function _svg_pieces_geometry(pieces::Vector{Vector{Vec2{Float64}}})
    positions = Float64[]
    normals = Float64[]
    uvs = Float64[]
    indices = Int[]
    for piece in pieces
        first_index = length(positions) ÷ 3 + 1
        for p in piece
            _font_push_geo_vertex!(positions, normals, uvs, p, 0.0, Vec3(0.0, 0.0, 1.0))
        end
        for k in 2:(length(piece) - 1)
            push!(indices, first_index, first_index + k - 1, first_index + k)
        end
    end
    return BufferGeometry(positions, normals, uvs, indices, length(positions) ÷ 3,
                          length(indices) ÷ 3)
end

function _svg_same_fill_mesh_style(a::SVGStyle, b::SVGStyle)
    return a.fill == b.fill &&
           a.opacity == b.opacity &&
           a.fill_opacity == b.fill_opacity &&
           a.fill_rule === b.fill_rule
end

function _svg_fill_mesh_path_groups(paths::Vector{SVGPath})
    groups = Vector{SVGPath}[]
    for path in paths
        inserted = false
        for group in groups
            if _svg_same_fill_mesh_style(group[1].style, path.style)
                push!(group, path)
                inserted = true
                break
            end
        end
        inserted || push!(groups, SVGPath[path])
    end
    return groups
end

"""Triangulate closed SVG loops and filled open subpaths (which fill as if closed) into a merged `BufferGeometry`."""
function svg_geometry(svg::SVGDocument)
    geos = BufferGeometry[]
    for paths in _svg_element_path_groups(svg.paths)
        append!(geos, _svg_fill_geometries(paths))
    end
    isempty(geos) && return BufferGeometry()
    return merge_geometries(geos; with_groups=false)
end

svg_geometry(path::String; kwargs...) = svg_geometry(load_svg(path; kwargs...))

function _svg_line_geometry(points::Vector{Vec2{Float64}})
    positions = Float64[]
    for p in points
        push!(positions, p.x, p.y, 0.0)
    end
    return BufferGeometry(positions, Float64[], Float64[], Int[], length(points), 0)
end

# One path is cut into at most this many dashes. The count is the path length
# over the dash period, so a short file can ask for any number of them.
const _SVG_MAX_DASHES = 200_000

# Visible intervals of a path of length `total` under `dasharray` (odd entries
# drawn, even entries skipped, repeating). The pattern is walked entry by
# entry: recomputing the phase from the accumulated distance with `mod` can
# land a few ulps short of a dash boundary and then never advance.
function _svg_dash_intervals(total::Float64, dasharray::Vector{Float64},
                             dashoffset::Float64)
    intervals = Tuple{Float64,Float64}[]
    total > 0.0 || return intervals
    isempty(dasharray) && return [(0.0, total)]
    period = sum(dasharray)
    (period > 0.0 && isfinite(period)) || return [(0.0, total)]
    count = length(dasharray)
    (total / period) * count <= _SVG_MAX_DASHES ||
        throw(ArgumentError(
            "SVG stroke-dasharray cuts one path into more than $(_SVG_MAX_DASHES) dashes"))
    # Entry holding the start of the path, and what is left of it.
    phase = mod(dashoffset, period)
    index = 0
    remain = 0.0
    boundary = 0.0
    for (i, dash) in enumerate(dasharray)
        boundary += dash
        if phase < boundary
            index = i
            remain = boundary - phase
            break
        end
    end
    if index == 0
        # `phase` rounded up to the period: start again at the first entry.
        index = 1
        remain = dasharray[1]
    end
    cursor = 0.0
    while cursor < total
        stop = min(cursor + remain, total)
        if stop > cursor
            isodd(index) && push!(intervals, (cursor, stop))
            cursor = stop
        end
        index = index == count ? 1 : index + 1
        remain = dasharray[index]
    end
    return intervals
end

function _svg_path_segments(points::Vector{Vec2{Float64}}, closed::Bool)
    segments = NamedTuple{(:a, :b, :s0, :s1),
                          Tuple{Vec2{Float64},Vec2{Float64},Float64,Float64}}[]
    closed_path = closed && length(points) >= 3
    segment_count = closed_path ? length(points) : length(points) - 1
    total = 0.0
    for i in 1:segment_count
        a = points[i]
        b = points[i == length(points) ? 1 : i + 1]
        len = hypot(b.x - a.x, b.y - a.y)
        len > 0.0 || continue
        push!(segments, (a=a, b=b, s0=total, s1=total + len))
        total += len
    end
    return segments, total, closed_path
end

function _svg_segment_point(segment, distance::Float64)
    t = (distance - segment.s0) / (segment.s1 - segment.s0)
    return Vec2(segment.a.x + (segment.b.x - segment.a.x) * t,
                segment.a.y + (segment.b.y - segment.a.y) * t)
end

function _svg_path_point_at(segments, distance::Float64)
    isempty(segments) && return Vec2(0.0, 0.0)
    distance <= segments[1].s0 && return segments[1].a
    distance >= segments[end].s1 && return segments[end].b
    for segment in segments
        distance <= segment.s1 && return _svg_segment_point(segment, distance)
    end
    return segments[end].b
end

function _svg_push_unique_point!(points::Vector{Vec2{Float64}},
                                 p::Vec2{Float64})
    if isempty(points) || hypot(points[end].x - p.x, points[end].y - p.y) > 1e-9
        push!(points, p)
    end
    return points
end

function _svg_interval_subpath(segments, start_distance::Float64,
                               stop_distance::Float64)
    points = Vec2{Float64}[]
    stop_distance > start_distance || return points
    _svg_push_unique_point!(points, _svg_path_point_at(segments, start_distance))
    for segment in segments
        if segment.s1 > start_distance + 1e-9 &&
           segment.s1 < stop_distance - 1e-9
            _svg_push_unique_point!(points, segment.b)
        end
    end
    _svg_push_unique_point!(points, _svg_path_point_at(segments, stop_distance))
    return points
end

function _svg_stroke_subpaths(points::Vector{Vec2{Float64}}, closed::Bool,
                              dasharray::Vector{Float64}, dashoffset::Float64)
    length(points) >= 2 || return Tuple{Vector{Vec2{Float64}},Bool}[]
    segments, total, closed_path = _svg_path_segments(points, closed)
    isempty(segments) && return Tuple{Vector{Vec2{Float64}},Bool}[]
    intervals = _svg_dash_intervals(total, dasharray, dashoffset)
    if length(intervals) == 1 && intervals[1][1] <= 1e-9 &&
       intervals[1][2] >= total - 1e-9
        return [(copy(points), closed_path)]
    end
    out = Tuple{Vector{Vec2{Float64}},Bool}[]
    for (start_distance, stop_distance) in intervals
        subpath = _svg_interval_subpath(segments, start_distance, stop_distance)
        length(subpath) >= 2 && push!(out, (subpath, false))
    end
    return out
end

const _SVG_ROUND_CAP_SEGMENTS = 12

function _svg_compact_consecutive_points(points::Vector{Vec2{Float64}})
    out = Vec2{Float64}[]
    for p in points
        _svg_push_unique_point!(out, p)
    end
    return out
end

function _svg_endpoint_directions(points::Vector{Vec2{Float64}})
    first_dir = nothing
    for i in 1:(length(points) - 1)
        a = points[i]
        b = points[i + 1]
        len = hypot(b.x - a.x, b.y - a.y)
        if len > 0.0
            first_dir = ((b.x - a.x) / len, (b.y - a.y) / len)
            break
        end
    end
    first_dir === nothing && return nothing
    for i in (length(points) - 1):-1:1
        a = points[i]
        b = points[i + 1]
        len = hypot(b.x - a.x, b.y - a.y)
        if len > 0.0
            return first_dir, ((b.x - a.x) / len, (b.y - a.y) / len)
        end
    end
    return nothing
end

function _svg_square_cap_points(points::Vector{Vec2{Float64}}, half_width::Float64)
    dirs = _svg_endpoint_directions(points)
    dirs === nothing && return points
    first_dir, last_dir = dirs
    out = copy(points)
    out[1] = Vec2(out[1].x - first_dir[1] * half_width,
                  out[1].y - first_dir[2] * half_width)
    out[end] = Vec2(out[end].x + last_dir[1] * half_width,
                    out[end].y + last_dir[2] * half_width)
    return out
end

function _svg_push_stroke_vertex!(positions::Vector{Float64},
                                  normals::Vector{Float64},
                                  uvs::Vector{Float64}, p::Vec2{Float64},
                                  u::Float64, v::Float64)
    push!(positions, p.x, p.y, 0.0)
    push!(normals, 0.0, 0.0, 1.0)
    push!(uvs, u, v)
    return length(positions) ÷ 3
end

function _svg_add_round_cap!(positions::Vector{Float64},
                             normals::Vector{Float64}, uvs::Vector{Float64},
                             indices::Vector{Int}, center::Vec2{Float64},
                             start_angle::Float64, stop_angle::Float64,
                             half_width::Float64)
    center_idx = _svg_push_stroke_vertex!(positions, normals, uvs, center, 0.5, 0.5)
    prev = _svg_push_stroke_vertex!(positions, normals, uvs,
                                    Vec2(center.x + cos(start_angle) * half_width,
                                         center.y + sin(start_angle) * half_width),
                                    0.0, 0.0)
    for step in 1:_SVG_ROUND_CAP_SEGMENTS
        t = step / Float64(_SVG_ROUND_CAP_SEGMENTS)
        angle = start_angle + (stop_angle - start_angle) * t
        next = _svg_push_stroke_vertex!(positions, normals, uvs,
                                        Vec2(center.x + cos(angle) * half_width,
                                             center.y + sin(angle) * half_width),
                                        t, 1.0)
        push!(indices, center_idx, prev, next)
        prev = next
    end
    return nothing
end

_svg_cross2(ax::Float64, ay::Float64, bx::Float64, by::Float64) = ax * by - ay * bx

function _svg_join_directions(prev::Vec2{Float64}, p::Vec2{Float64},
                              next::Vec2{Float64})
    d1x = p.x - prev.x
    d1y = p.y - prev.y
    d2x = next.x - p.x
    d2y = next.y - p.y
    len1 = hypot(d1x, d1y)
    len2 = hypot(d2x, d2y)
    (len1 > 0.0 && len2 > 0.0) || return nothing
    return (d1x / len1, d1y / len1), (d2x / len2, d2y / len2)
end

function _svg_offset_line_intersection(p1::Vec2{Float64}, d1,
                                       p2::Vec2{Float64}, d2)
    denom = _svg_cross2(d1[1], d1[2], d2[1], d2[2])
    abs(denom) > 1e-12 || return nothing
    qx = p2.x - p1.x
    qy = p2.y - p1.y
    t = _svg_cross2(qx, qy, d2[1], d2[2]) / denom
    return Vec2(p1.x + d1[1] * t, p1.y + d1[2] * t)
end

function _svg_join_outer_points(prev::Vec2{Float64}, p::Vec2{Float64},
                                next::Vec2{Float64}, half_width::Float64)
    dirs = _svg_join_directions(prev, p, next)
    dirs === nothing && return nothing
    d1, d2 = dirs
    turn = _svg_cross2(d1[1], d1[2], d2[1], d2[2])
    abs(turn) > 1e-12 || return nothing
    side = turn > 0.0 ? -1.0 : 1.0
    n1 = (-d1[2] * side, d1[1] * side)
    n2 = (-d2[2] * side, d2[1] * side)
    outer1 = Vec2(p.x + n1[1] * half_width, p.y + n1[2] * half_width)
    outer2 = Vec2(p.x + n2[1] * half_width, p.y + n2[2] * half_width)
    return d1, d2, turn, outer1, outer2
end

function _svg_add_bevel_join!(positions::Vector{Float64},
                              normals::Vector{Float64}, uvs::Vector{Float64},
                              indices::Vector{Int}, p::Vec2{Float64},
                              outer1::Vec2{Float64}, outer2::Vec2{Float64})
    center = _svg_push_stroke_vertex!(positions, normals, uvs, p, 0.5, 0.5)
    a = _svg_push_stroke_vertex!(positions, normals, uvs, outer1, 0.0, 0.0)
    b = _svg_push_stroke_vertex!(positions, normals, uvs, outer2, 1.0, 1.0)
    push!(indices, center, a, b)
    return nothing
end

function _svg_add_miter_join!(positions::Vector{Float64},
                              normals::Vector{Float64}, uvs::Vector{Float64},
                              indices::Vector{Int}, p::Vec2{Float64}, d1, d2,
                              outer1::Vec2{Float64}, outer2::Vec2{Float64},
                              half_width::Float64, miterlimit::Float64, clip::Bool)
    miter = _svg_offset_line_intersection(outer1, d1, outer2, d2)
    miter === nothing &&
        return _svg_add_bevel_join!(positions, normals, uvs, indices, p, outer1, outer2)
    distance = hypot(miter.x - p.x, miter.y - p.y)
    limit = half_width * miterlimit
    if clip && distance > limit && isfinite(distance)
        # SVGLoader r186 interpolates each outer corner towards the tip
        # by the same fraction. Keep the complete fan on either turn.
        fraction = limit / distance
        left = _svg_lerp_point(outer1, miter, fraction)
        right = _svg_lerp_point(outer2, miter, fraction)
        center = _svg_push_stroke_vertex!(positions, normals, uvs, p, 0.5, 0.5)
        a = _svg_push_stroke_vertex!(positions, normals, uvs, outer1, 0.0, 0.0)
        l = _svg_push_stroke_vertex!(positions, normals, uvs, left, 0.0, 1.0)
        r = _svg_push_stroke_vertex!(positions, normals, uvs, right, 1.0, 1.0)
        b = _svg_push_stroke_vertex!(positions, normals, uvs, outer2, 1.0, 0.0)
        push!(indices, center, a, l, center, l, r, center, r, b)
        return nothing
    elseif !isfinite(distance) || distance > limit + 1e-9
        return _svg_add_bevel_join!(positions, normals, uvs, indices, p, outer1, outer2)
    end
    # The join covers the quadrilateral p-outer1-miter-outer2: the segment
    # quads end on the normals through p, so the triangle p-outer1-outer2
    # belongs to the join as much as the miter tip does. three.js
    # pointsToStroke (SVGLoader.js:2537-2600) covers that whole region.
    center = _svg_push_stroke_vertex!(positions, normals, uvs, p, 0.5, 0.5)
    a = _svg_push_stroke_vertex!(positions, normals, uvs, outer1, 0.0, 0.0)
    m = _svg_push_stroke_vertex!(positions, normals, uvs, miter, 0.5, 1.0)
    b = _svg_push_stroke_vertex!(positions, normals, uvs, outer2, 1.0, 0.0)
    push!(indices, center, a, m, center, m, b)
    return nothing
end

function _svg_round_join_sweep(start_angle::Float64, stop_angle::Float64,
                               turn::Float64)
    if turn > 0.0
        while stop_angle <= start_angle
            stop_angle += 2pi
        end
    else
        while stop_angle >= start_angle
            stop_angle -= 2pi
        end
    end
    return start_angle, stop_angle
end

function _svg_add_round_join!(positions::Vector{Float64},
                              normals::Vector{Float64}, uvs::Vector{Float64},
                              indices::Vector{Int}, p::Vec2{Float64},
                              outer1::Vec2{Float64}, outer2::Vec2{Float64},
                              half_width::Float64, turn::Float64)
    start_angle = atan(outer1.y - p.y, outer1.x - p.x)
    stop_angle = atan(outer2.y - p.y, outer2.x - p.x)
    start_angle, stop_angle = _svg_round_join_sweep(start_angle, stop_angle, turn)
    sweep = stop_angle - start_angle
    segments = max(1, ceil(Int, abs(sweep) / pi * _SVG_ROUND_CAP_SEGMENTS))
    center_idx = _svg_push_stroke_vertex!(positions, normals, uvs, p, 0.5, 0.5)
    prev = _svg_push_stroke_vertex!(positions, normals, uvs, outer1, 0.0, 0.0)
    for step in 1:segments
        t = step / Float64(segments)
        angle = start_angle + sweep * t
        next_idx = _svg_push_stroke_vertex!(positions, normals, uvs,
                                            Vec2(p.x + cos(angle) * half_width,
                                                 p.y + sin(angle) * half_width),
                                            t, 1.0)
        push!(indices, center_idx, prev, next_idx)
        prev = next_idx
    end
    return nothing
end

function _svg_add_stroke_join!(positions::Vector{Float64},
                               normals::Vector{Float64}, uvs::Vector{Float64},
                               indices::Vector{Int}, prev::Vec2{Float64},
                               p::Vec2{Float64}, next::Vec2{Float64},
                               half_width::Float64, linejoin::Symbol,
                               miterlimit::Float64)
    info = _svg_join_outer_points(prev, p, next, half_width)
    info === nothing && return nothing
    d1, d2, turn, outer1, outer2 = info
    if linejoin === :bevel
        _svg_add_bevel_join!(positions, normals, uvs, indices, p, outer1, outer2)
    elseif linejoin === :round
        _svg_add_round_join!(positions, normals, uvs, indices, p, outer1, outer2,
                             half_width, turn)
    elseif linejoin === :miter || linejoin === :miter_clip
        _svg_add_miter_join!(positions, normals, uvs, indices, p, d1, d2,
                             outer1, outer2, half_width, miterlimit, linejoin === :miter_clip)
    else
        error("unsupported SVG stroke-linejoin $(linejoin)")
    end
    return nothing
end

function _svg_stroke_outline_geometry(points::Vector{Vec2{Float64}},
                                      closed::Bool, stroke_width::Float64,
                                      linecap::Symbol=:butt,
                                      linejoin::Symbol=:miter,
                                      miterlimit::Float64=4.0)
    positions = Float64[]
    normals = Float64[]
    uvs = Float64[]
    indices = Int[]
    work_points = _svg_compact_consecutive_points(points)
    length(work_points) >= 2 && stroke_width > 0.0 || return BufferGeometry()
    linecap in (:butt, :round, :square) ||
        error("unsupported SVG stroke-linecap $(linecap)")
    linejoin in (:miter, :miter_clip, :round, :bevel) ||
        error("unsupported SVG stroke-linejoin $(linejoin)")
    miterlimit >= 1.0 || error("SVG stroke-miterlimit must be at least 1")
    half_width = stroke_width / 2.0
    closed_path = closed && length(work_points) >= 3
    if !closed_path && linecap === :square
        work_points = _svg_square_cap_points(work_points, half_width)
    end
    segment_count = closed_path ? length(work_points) : length(work_points) - 1
    sizehint!(positions, 12 * segment_count)
    sizehint!(normals, 12 * segment_count)
    sizehint!(uvs, 8 * segment_count)
    sizehint!(indices, 6 * segment_count)
    for i in 1:segment_count
        a = work_points[i]
        b = work_points[i == length(work_points) ? 1 : i + 1]
        dx = b.x - a.x
        dy = b.y - a.y
        len = hypot(dx, dy)
        len > 0.0 || continue
        nx = -dy / len * half_width
        ny = dx / len * half_width
        quad = (Vec2(a.x + nx, a.y + ny),
                Vec2(a.x - nx, a.y - ny),
                Vec2(b.x - nx, b.y - ny),
                Vec2(b.x + nx, b.y + ny))
        v = i == 1 ? 0.0 : 1.0
        i1 = _svg_push_stroke_vertex!(positions, normals, uvs, quad[1], 0.0, v)
        i2 = _svg_push_stroke_vertex!(positions, normals, uvs, quad[2], 0.0, v)
        i3 = _svg_push_stroke_vertex!(positions, normals, uvs, quad[3], 1.0, v)
        i4 = _svg_push_stroke_vertex!(positions, normals, uvs, quad[4], 1.0, v)
        push!(indices, i1, i2, i3, i1, i3, i4)
    end
    if closed_path
        for i in 1:length(work_points)
            prev = work_points[i == 1 ? end : i - 1]
            p = work_points[i]
            next = work_points[i == length(work_points) ? 1 : i + 1]
            _svg_add_stroke_join!(positions, normals, uvs, indices, prev, p, next,
                                  half_width, linejoin, miterlimit)
        end
    else
        for i in 2:(length(work_points) - 1)
            _svg_add_stroke_join!(positions, normals, uvs, indices,
                                  work_points[i - 1], work_points[i],
                                  work_points[i + 1], half_width, linejoin,
                                  miterlimit)
        end
    end
    if !closed_path && linecap === :round
        dirs = _svg_endpoint_directions(work_points)
        if dirs !== nothing
            first_dir, last_dir = dirs
            start_angle = atan(first_dir[2], first_dir[1]) + pi / 2.0
            _svg_add_round_cap!(positions, normals, uvs, indices, work_points[1],
                                start_angle, start_angle + pi, half_width)
            stop_angle = atan(last_dir[2], last_dir[1]) - pi / 2.0
            _svg_add_round_cap!(positions, normals, uvs, indices, work_points[end],
                                stop_angle, stop_angle + pi, half_width)
        end
    end
    return BufferGeometry(positions, normals, uvs, indices, length(positions) ÷ 3,
                          length(indices) ÷ 3)
end

"""
    points_to_stroke_geometry(points; closed=false, stroke_width=1.0,
                              linecap=:butt, linejoin=:miter,
                              miterlimit=4.0)

Build triangle geometry for a stroked 2D point loop or polyline, similar to
three.js `SVGLoader.pointsToStroke`. The tessellator expands each
non-degenerate segment into quads and supports square/round caps plus
miter, clipped miter, bevel and round joins. Use `linejoin=:miter_clip` to
truncate long miters at a fraction set by `miterlimit`.
"""
function points_to_stroke_geometry(points::AbstractVector{<:Vec2};
                                   closed::Bool=false,
                                   stroke_width::Real=1.0,
                                   linecap::Symbol=:butt,
                                   linejoin::Symbol=:miter,
                                   miterlimit::Real=4.0)
    width = Float64(stroke_width)
    isfinite(width) && width >= 0.0 ||
        throw(ArgumentError("stroke_width must be finite and non-negative"))
    limit = Float64(miterlimit)
    isfinite(limit) && limit >= 1.0 ||
        throw(ArgumentError("miterlimit must be finite and at least 1"))
    clean = Vec2{Float64}[]
    sizehint!(clean, length(points))
    for point in points
        x = Float64(point.x)
        y = Float64(point.y)
        isfinite(x) && isfinite(y) ||
            throw(ArgumentError("stroke points must have finite coordinates"))
        push!(clean, Vec2(x, y))
    end
    return _svg_stroke_outline_geometry(clean, closed, width, linecap, linejoin,
                                        limit)
end

"""Build `Mesh` objects for filled, closed SVG paths using parsed fill styles."""
function svg_meshes(svg::SVGDocument)
    out = Mesh[]
    for paths in _svg_element_path_groups(svg.paths)
        for styled_paths in _svg_fill_mesh_path_groups(paths)
            isempty(styled_paths) && continue
            style = styled_paths[1].style
            fill = style.fill
            fill === nothing && continue
            opacity = style.opacity * style.fill_opacity
            opacity > 0.0 || continue
            geos = _svg_fill_geometries(styled_paths)
            isempty(geos) && continue
            geo = length(geos) == 1 ? geos[1] :
                  merge_geometries(geos; with_groups=false)
            mat = MeshBasicMaterial(color=fill, opacity=opacity,
                                    transparent=opacity < 1.0, side=:double)
            push!(out, Mesh(geo, mat; name="SVGFill"))
        end
    end
    return out
end

svg_meshes(path::String; kwargs...) = svg_meshes(load_svg(path; kwargs...))

"""Build triangle meshes for stroked SVG paths using parsed stroke styles.

The outline tessellator emits a quad per non-degenerate path segment, expands
`stroke-dasharray`/`stroke-dashoffset` into visible stroked subpaths, and adds
square/round caps plus miter, miter-clip, bevel and round exterior joins. It is useful when a
downstream renderer needs triangle meshes instead of native line primitives.
"""
function svg_stroke_meshes(svg::SVGDocument)
    out = Mesh[]
    for path in svg.paths
        stroke = path.style.stroke
        stroke === nothing && continue
        length(path.points) >= 2 || continue
        path.style.stroke_width > 0.0 || continue
        opacity = path.style.opacity * path.style.stroke_opacity
        opacity > 0.0 || continue
        geos = BufferGeometry[]
        for (subpath, subpath_closed) in
            _svg_stroke_subpaths(copy(path.points), path.closed,
                                 path.style.stroke_dasharray,
                                 path.style.stroke_dashoffset)
            geo = _svg_stroke_outline_geometry(subpath, subpath_closed,
                                               path.style.stroke_width,
                                               path.style.stroke_linecap,
                                               path.style.stroke_linejoin,
                                               path.style.stroke_miterlimit)
            geo.n_faces > 0 && push!(geos, geo)
        end
        isempty(geos) && continue
        geo = length(geos) == 1 ? geos[1] : merge_geometries(geos; with_groups=false)
        geo.n_faces > 0 || continue
        mat = MeshBasicMaterial(color=stroke, opacity=opacity,
                                transparent=opacity < 1.0, side=:double)
        push!(out, Mesh(geo, mat; name="SVGStrokeMesh"))
    end
    return out
end

svg_stroke_meshes(path::String; kwargs...) = svg_stroke_meshes(load_svg(path; kwargs...))

"""Build line objects for stroked SVG paths using parsed stroke styles."""
function svg_strokes(svg::SVGDocument)
    out = AbstractObject3D[]
    for path in svg.paths
        stroke = path.style.stroke
        stroke === nothing && continue
        length(path.points) >= 2 || continue
        path.style.stroke_width > 0.0 || continue
        opacity = path.style.opacity * path.style.stroke_opacity
        opacity > 0.0 || continue
        mat = LineBasicMaterial(color=stroke, linewidth=path.style.stroke_width,
                                opacity=opacity)
        for (subpath, subpath_closed) in
            _svg_stroke_subpaths(copy(path.points), path.closed,
                                 path.style.stroke_dasharray,
                                 path.style.stroke_dashoffset)
            geo = _svg_line_geometry(subpath)
            push!(out, subpath_closed ? LineLoop(geo, mat; name="SVGStroke") :
                                        LineObject(geo, mat; name="SVGStroke"))
        end
    end
    return out
end

svg_strokes(path::String; kwargs...) = svg_strokes(load_svg(path; kwargs...))

# ========================== base64 ==========================

const _B64_CHARS = "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/"
const _B64_LUT = let lut = fill(-1, 256); for (k, ch) in enumerate(_B64_CHARS); lut[Int(ch)+1] = k-1; end; lut end

function base64_decode(s::AbstractString)
    out = UInt8[]; acc = 0; nbits = 0
    # Base64 is ASCII, so code units are enough; iterating characters would
    # throw on a string that is not valid UTF-8 instead of skipping the junk.
    for unit in codeunits(s)
        c = Int(unit)
        c > 255 && continue          # wider code units can't be base64; skip (lenient)
        v = _B64_LUT[c + 1]
        v < 0 && continue
        acc = (acc << 6) | v; nbits += 6
        if nbits >= 8
            nbits -= 8; push!(out, UInt8((acc >> nbits) & 0xff))
        end
    end
    return out
end

@inline _gltf_base64_space(unit::Integer) =
    unit == UInt8(' ') || unit == UInt8('\n') || unit == UInt8('\r') || unit == UInt8('\t')

# Decodes code units: base64 is ASCII, so any non-ASCII byte is rejected as an
# invalid character.
function _gltf_base64_decode_strict(s::AbstractString)
    units = codeunits(s)
    nchars = 0
    pad_run = 0
    for unit in units
        _gltf_base64_space(unit) && continue
        nchars += 1
        pad_run = unit == UInt8('=') ? pad_run + 1 : 0
    end
    out_len = (nchars ÷ 4) * 3
    if nchars % 4 == 0
        out_len -= min(pad_run, 2)
    end
    out = Vector{UInt8}(undef, max(out_len, 0))
    oi = 1
    q1 = 0
    q2 = 0
    q3 = 0
    q4 = 0
    qlen = 0
    done = false
    # Fast path: complete quads of four valid symbols (no whitespace or
    # padding) decode directly. The general loop below resumes at the first
    # quad that needs its padding, whitespace, and error handling.
    start = firstindex(units)
    last_unit = lastindex(units)
    while start + 3 <= last_unit
        u1, u2, u3, u4 = units[start], units[start + 1], units[start + 2], units[start + 3]
        (u1 | u2 | u3 | u4) <= 0xff || break
        a = @inbounds _B64_LUT[Int(u1) + 1]
        b = @inbounds _B64_LUT[Int(u2) + 1]
        c = @inbounds _B64_LUT[Int(u3) + 1]
        d = @inbounds _B64_LUT[Int(u4) + 1]
        (a | b | c | d) >= 0 || break
        out[oi] = UInt8((a << 2) | (b >> 4))
        out[oi + 1] = UInt8(((b & 0x0f) << 4) | (c >> 2))
        out[oi + 2] = UInt8(((c & 0x03) << 6) | d)
        oi += 3
        start += 4
    end
    for unit_index in start:last_unit
        unit = units[unit_index]
        _gltf_base64_space(unit) && continue
        done && error("glTF data URI base64 has data after padding")
        v = 0
        if unit == UInt8('=')
            v = -1
        else
            v = unit <= 0xff ? (@inbounds _B64_LUT[Int(unit) + 1]) : -1
            v >= 0 || error("glTF data URI base64 contains invalid character")
            (q1 < 0 || q2 < 0 || q3 < 0 || q4 < 0) &&
                error("glTF data URI base64 has data after padding")
        end
        qlen += 1
        if qlen == 1
            q1 = v
        elseif qlen == 2
            q2 = v
        elseif qlen == 3
            q3 = v
        elseif qlen == 4
            q4 = v
            q1 >= 0 && q2 >= 0 ||
                error("glTF data URI base64 has invalid padding")
            if q3 < 0
                q4 < 0 || error("glTF data URI base64 has invalid padding")
                (q2 & 0x0f) == 0 ||
                    error("glTF data URI base64 has non-zero padding bits")
                out[oi] = UInt8((q1 << 2) | (q2 >> 4))
                oi += 1
                done = true
            elseif q4 < 0
                (q3 & 0x03) == 0 ||
                    error("glTF data URI base64 has non-zero padding bits")
                out[oi] = UInt8((q1 << 2) | (q2 >> 4))
                oi += 1
                out[oi] = UInt8(((q2 & 0x0f) << 4) | (q3 >> 2))
                oi += 1
                done = true
            else
                out[oi] = UInt8((q1 << 2) | (q2 >> 4))
                oi += 1
                out[oi] = UInt8(((q2 & 0x0f) << 4) | (q3 >> 2))
                oi += 1
                out[oi] = UInt8(((q3 & 0x03) << 6) | q4)
                oi += 1
            end
            q1 = 0
            q2 = 0
            q3 = 0
            q4 = 0
            qlen = 0
        end
    end
    qlen == 0 || error("glTF data URI base64 length is not a multiple of 4")
    oi == length(out) + 1 || resize!(out, oi - 1)
    return out
end

# ========================== glTF 2.0 ==========================

const _GLTF_COMP_SIZE = Dict("SCALAR"=>1, "VEC2"=>2, "VEC3"=>3, "VEC4"=>4,
                             "MAT2"=>4, "MAT3"=>9, "MAT4"=>16)

struct GLTFAsset
    scene::Scene
    animations::Vector{AnimationClip}
    missing_textures::Vector{MissingTexture}
end
# The two-field constructor of Diff3D 2.0, without missing textures.
GLTFAsset(scene, animations) = GLTFAsset(scene, animations, MissingTexture[])

function _gltf_uri_without_query_fragment(uri::AbstractString)
    return String(split(split(uri, '#', limit=2)[1], '?', limit=2)[1])
end

function _gltf_uri_hex_value(c::Char)
    '0' <= c <= '9' && return Int(c) - Int('0')
    'a' <= c <= 'f' && return Int(c) - Int('a') + 10
    'A' <= c <= 'F' && return Int(c) - Int('A') + 10
    error("glTF URI has invalid percent escape")
end

function _gltf_percent_decode_uri_path(path::AbstractString)
    bytes = UInt8[]
    i = firstindex(path)
    while i <= lastindex(path)
        c = path[i]
        if c == '%'
            j1 = nextind(path, i)
            j1 <= lastindex(path) || error("glTF URI has incomplete percent escape")
            j2 = nextind(path, j1)
            j2 <= lastindex(path) || error("glTF URI has incomplete percent escape")
            push!(bytes, UInt8((_gltf_uri_hex_value(path[j1]) << 4) |
                               _gltf_uri_hex_value(path[j2])))
            i = nextind(path, j2)
        else
            append!(bytes, codeunits(string(c)))
            i = nextind(path, i)
        end
    end
    try
        return String(bytes)
    catch
        error("glTF URI percent-decoded path is not valid UTF-8")
    end
end

function _gltf_external_resource_path(dir::String, uri::String)
    raw_path = _gltf_uri_without_query_fragment(uri)
    isempty(raw_path) && error("glTF external URI path is empty")
    m = match(r"^([A-Za-z][A-Za-z0-9+.-]*):", raw_path)
    if m !== nothing
        scheme = lowercase(String(m.captures[1]))
        scheme == "file" || error("glTF external URI scheme $scheme is not supported")
        path_uri = if startswith(raw_path, "file://")
            rest = lastindex(raw_path) >= 8 ? raw_path[8:end] : ""
            if startswith(rest, "localhost/")
                rest[10:end]
            elseif startswith(rest, "/")
                rest
            elseif isempty(rest)
                ""
            else
                error("glTF file URI authorities are not supported")
            end
        else
            lastindex(raw_path) >= 6 ? raw_path[6:end] : ""
        end
        path = _gltf_percent_decode_uri_path(path_uri)
        isempty(path) && error("glTF external URI path is empty")
        return isabspath(path) ? path : joinpath(dir, path)
    end
    path = _gltf_percent_decode_uri_path(raw_path)
    isempty(path) && error("glTF external URI path is empty")
    return isabspath(path) ? path : joinpath(dir, path)
end

function _gltf_read_buffer(buf::Dict, dir::String, what::String="buffer")
    _gltf_meshopt_fallback(buf) && return UInt8[]   # loaders_image_formats.jl
    uri = get(buf, "uri", nothing)
    uri === nothing && error("glTF buffer without uri; use load_glb for binary .glb containers")
    uri = _gltf_string(uri, what, "uri")
    data = if startswith(uri, "data:")
        _gltf_data_uri_parts(uri)[2]
    else
        read(_gltf_external_resource_path(dir, uri))
    end
    return _gltf_trim_declared_buffer(buf, data, "glTF buffer")
end

function _gltf_trim_declared_buffer(buf::Dict, data::AbstractVector{UInt8},
                                    label::String;
                                    max_padding::Union{Nothing,Int}=nothing)
    declared = get(buf, "byteLength", length(data))
    expected = _gltf_checked_declared_byte_length(declared, label)
    length(data) >= expected ||
        error("$label byteLength $expected exceeds available bytes $(length(data))")
    padding = length(data) - expected
    max_padding !== nothing && padding > max_padding &&
        error("$label has $padding padding bytes; at most $max_padding are permitted")
    length(data) == expected && return data
    return expected == 0 ? view(data, 1:0) : @view data[1:expected]
end

function _gltf_document_buffers(gltf)
    buffers = _gltf_list(gltf, "buffers")
    for i in eachindex(buffers)
        _gltf_entry(buffers, i - 1, "buffers")
    end
    return buffers
end

function _gltf_checked_declared_byte_length(raw, label::String)
    raw isa Bool && error("$label byteLength must be an integer")
    if raw isa Integer
        raw >= 0 || error("$label byteLength must be non-negative")
        raw <= typemax(Int) ||
            error("$label byteLength is outside the supported integer range")
        return Int(raw)
    end
    raw isa Real || error("$label byteLength must be an integer")
    valid_integer = try
        isfinite(raw) && isinteger(raw)
    catch
        false
    end
    valid_integer ||
        error("$label byteLength must be an integer")
    raw >= 0 || error("$label byteLength must be non-negative")
    raw <= typemax(Int) ||
        error("$label byteLength is outside the supported integer range")
    try
        return Int(raw)
    catch
        error("$label byteLength is outside the supported integer range")
    end
end

function _gltf_checked_integer(raw, label::String)
    raw isa Bool && error("glTF $label must be an integer")
    if raw isa Integer
        typemin(Int) <= raw <= typemax(Int) ||
            error("glTF $label is outside the supported integer range")
        return Int(raw)
    end
    raw isa Real || error("glTF $label must be an integer")
    valid_integer = try
        isfinite(raw) && isinteger(raw)
    catch
        false
    end
    valid_integer ||
        error("glTF $label must be an integer")
    typemin(Int) <= raw <= typemax(Int) ||
        error("glTF $label is outside the supported integer range")
    try
        return Int(raw)
    catch
        error("glTF $label is outside the supported integer range")
    end
end

function _gltf_checked_nonnegative_integer(raw, label::String)
    value = _gltf_checked_integer(raw, label)
    value >= 0 || error("glTF $label must be non-negative")
    return value
end

function _gltf_checked_finite_number(raw, label::String)
    raw isa Bool && error("glTF $label must be a finite number")
    raw isa Real || error("glTF $label must be a finite number")
    value = Float64(raw)
    isfinite(value) || error("glTF $label must be a finite number")
    return value
end

function _gltf_checked_bool(raw, label::String)
    raw isa Bool || error("glTF $label must be a boolean")
    return raw
end

function _gltf_checked_number_tuple(raw, len::Int, label::String)
    raw isa AbstractVector && length(raw) == len ||
        error("glTF $label must be an array of length $len")
    return ntuple(i -> _gltf_checked_finite_number(raw[i], "$label[$i]"), len)
end

function _gltf_checked_number_vector(raw, label::String)
    raw isa AbstractVector || error("glTF $label must be an array")
    return [_gltf_checked_finite_number(raw[i], "$label[$i]") for i in eachindex(raw)]
end

function _gltf_checked_index(raw, count::Int, label::String)
    idx = _gltf_checked_integer(raw, "$label index")
    0 <= idx < count || error("glTF $label index $idx out of bounds")
    return idx
end

# A property the glTF 2.0 JSON schema lists as `required`, or an ArgumentError
# naming the object and the property (instead of a bare KeyError).
function _gltf_required(obj, key::String, what)
    obj isa AbstractDict || throw(ArgumentError("glTF $what must be a JSON object"))
    haskey(obj, key) ||
        throw(ArgumentError("glTF $what is missing required property \"$key\""))
    return obj[key]
end

# Typed JSON access. Parsed glTF JSON holds Dict{String,Any}, Vector{Any},
# String, Float64, Bool and `nothing`; every property the loader reads goes
# through these helpers (or the `_gltf_checked_*` number readers above), so a
# value of the wrong JSON type raises an ArgumentError naming its JSON path
# (`materials[0].pbrMetallicRoughness`, `textures[2]`, ...) instead of failing
# inside the reader. `path` names the value itself; with `key`, the value is
# property `key` (a string) or element `key` (a 0-based index) of `path` (""
# for the document root). A path is a string or a `_GLTFPath`, which is
# rendered only for an error message. A `_GLTFPath` built from `_GLTFKey`
# property names and integer indices holds no references (an isbits value), so
# passing one costs no allocation and loading a valid document builds no path
# strings for its per-element paths.
struct _GLTFKey{K} end                     # the property name K (a Symbol)
Base.print(io::IO, ::_GLTFKey{K}) where {K} = print(io, K)
struct _GLTFPath{P,K}
    parent::P                              # a _GLTFKey, _GLTFPath or String
    key::K                                 # a _GLTFKey, String or 0-based index
end
function Base.print(io::IO, p::_GLTFPath)
    parent = string(p.parent)
    if p.key isa Integer
        print(io, parent, '[', p.key, ']')
    else
        isempty(parent) ? print(io, p.key) : print(io, parent, '.', p.key)
    end
end

@noinline function _gltf_type_error(path, key, expected::String)
    full = key === nothing ? path : _GLTFPath(path, key)
    throw(ArgumentError("glTF $full must be $expected"))
end

@inline _gltf_object(raw, path, key=nothing) =
    raw isa AbstractDict ? raw : _gltf_type_error(path, key, "a JSON object")
@inline _gltf_array(raw, path, key=nothing) =
    raw isa AbstractVector ? raw : _gltf_type_error(path, key, "a JSON array")
@inline _gltf_string(raw, path, key=nothing) =
    raw isa AbstractString ? String(raw) : _gltf_type_error(path, key, "a string")

# Optional object- or array-valued property `key` of the object `obj` at
# `path`: the value, checked, or an empty object or array when it is absent.
_gltf_get_object(obj::AbstractDict, key::String, path) =
    haskey(obj, key) ? _gltf_object(obj[key], path, key) : Dict{String,Any}()
_gltf_get_array(obj::AbstractDict, key::String, path) =
    haskey(obj, key) ? _gltf_array(obj[key], path, key) : Any[]
# Optional string property `key` of `obj`, `default` when absent.
_gltf_get_string(obj::AbstractDict, key::String, default::String, path) =
    haskey(obj, key) ? _gltf_string(obj[key], path, key) : default
# Optional object property that is `nothing` when absent or null (a
# textureInfo, an extension's definition).
function _gltf_get_optional_object(obj::AbstractDict, key::String, path)
    raw = get(obj, key, nothing)
    raw === nothing && return nothing
    return _gltf_object(raw, path, key)
end

# The top-level array `key` of the document (empty when absent).
_gltf_list(gltf::AbstractDict, key::String) =
    haskey(gltf, key) ? _gltf_array(gltf[key], key) : Any[]
# Element `index` (0-based, in bounds) of the array `list` at `path`, which
# must be a JSON object.
_gltf_entry(list::AbstractVector, index::Int, path) =
    _gltf_object(list[index + 1], path, index)

function _gltf_checked_component_type(raw, label::String)
    return _gltf_checked_integer(raw, "$label componentType")
end

# Read accessor `ai` (0-based) as flat Float64 components and its shape.
function _gltf_accessor(gltf, buffers, ai::Int; name::String="", types::Tuple=(),
                        position_count::Union{Nothing,Int}=nothing,
                        primitive_mode::Union{Nothing,Int}=nothing)
    accessors = _gltf_list(gltf, "accessors")
    0 <= ai < length(accessors) || error("glTF accessor index $ai out of bounds")
    acc = _gltf_entry(accessors, ai, "accessors")
    what = "accessors[$ai]"
    count = _gltf_checked_nonnegative_integer(_gltf_required(acc, "count", what),
                                              "accessor count")
    typ = _gltf_string(_gltf_required(acc, "type", what), what, "type")
    haskey(_GLTF_COMP_SIZE, typ) || error("glTF accessor type $typ")
    ncomp = _GLTF_COMP_SIZE[typ]
    ctype = _gltf_checked_component_type(_gltf_required(acc, "componentType", what),
                                         "accessor")
    normalized = _gltf_checked_bool(get(acc, "normalized", false), "accessor normalized")
    dense_payload = haskey(acc, "bufferView")
    compbytes = _gltf_component_bytes(ctype)
    out_len = _checked_mul_int(count, ncomp, "glTF accessor output length")
    _checked_mul_int(out_len, sizeof(Float64), "glTF accessor output byte size")
    _gltf_check_accessor_allocation(count, ncomp, compbytes, what)
    # A MAT2 and a VEC4 both flatten to four components. Check the declared
    # type and count before losing that distinction or expanding a zero base.
    _gltf_validate_attribute_shape(name, typ, count, something(position_count, count), types)
    primitive_mode === nothing ||
        _gltf_validate_primitive_cardinality(primitive_mode, count, "vertex")
    element = _gltf_accessor_element_layout(typ, ncomp, compbytes)

    dense_layout = if dense_payload
        _gltf_accessor_buffer_layout(gltf, buffers, acc, ncomp, ctype, count,
                                     "accessor"; element_size=element.size,
                                     element_stride=element.stride, alignment=element.alignment)
    else
        nothing
    end

    sparse_layout = nothing
    if haskey(acc, "sparse")
        sparse = acc["sparse"]
        sparse isa AbstractDict || error("glTF accessor sparse must be an object")
        scount = _gltf_checked_nonnegative_integer(
            _gltf_required(sparse, "count", "$what.sparse"), "sparse accessor count")
        scount <= count || error("glTF sparse accessor count exceeds accessor count")
        indices_def = _gltf_required(sparse, "indices", "$what.sparse")
        values_def = _gltf_required(sparse, "values", "$what.sparse")
        indices_def isa AbstractDict ||
            error("glTF sparse accessor indices must be an object")
        values_def isa AbstractDict ||
            error("glTF sparse accessor values must be an object")
        ictype = _gltf_checked_component_type(
            _gltf_required(indices_def, "componentType", "$what.sparse.indices"),
            "sparse accessor indices")
        ictype in (5121, 5123, 5125) ||
            error("glTF sparse accessor indices componentType must be UNSIGNED_BYTE, UNSIGNED_SHORT, or UNSIGNED_INT")
        icompbytes = _gltf_component_bytes(ictype)
        vstride = element.stride
        ibuf, ioffset = _gltf_sparse_buffer_layout(
            gltf, buffers, indices_def, scount, icompbytes, "sparse indices")
        vbuf, voffset = _gltf_sparse_buffer_layout(
            gltf, buffers, values_def, scount, element.size, "sparse values";
            stride=vstride, alignment=element.alignment)
        sparse_layout = (scount, ictype, icompbytes, vstride,
                         ibuf, ioffset, vbuf, voffset)
    end

    out = dense_payload ? Vector{Float64}(undef, out_len) :
          zeros(Float64, out_len)
    if dense_layout !== nothing
        buf, offset, stride = dense_layout
        _gltf_read_accessor_payload!(out, buf, offset, count, ncomp, ctype, stride,
                                     normalized, element.offsets)
    end

    if sparse_layout !== nothing
        scount, ictype, icompbytes, vstride, ibuf, ioffset, vbuf, voffset =
            sparse_layout
        _gltf_apply_sparse_accessor!(out, ncomp, count, ctype, normalized, element.offsets,
                                     scount, ictype, icompbytes, vstride,
                                     ibuf, ioffset, vbuf, voffset)
    end
    return (out, ncomp, count)
end

# three.js GLTFLoader.js loadAccessor reads every accessor, including one
# without a bufferView (zeros, usually a sparse base), into a single typed
# array of count * itemSize components of the accessor's component type, and
# an accessor with a bufferView lies inside one ArrayBuffer at least that
# large. No JavaScript engine three.js runs on can create a buffer of 2^35
# bytes (V8's sandboxed buffer limit is just under 32 GiB: Node 26 allocates a
# 24 GiB Float32Array and aborts at 2^35 bytes; SpiderMonkey and
# JavaScriptCore allow less), so an accessor that large cannot be part of an
# asset three.js loads. Refusing it here, before anything is allocated, keeps a
# tiny file from declaring a bufferView-less accessor that would make Diff3D
# allocate without bound.
const _GLTF_MAX_ACCESSOR_BYTES = Int64(2)^35

function _gltf_check_accessor_allocation(count::Int, ncomp::Int, component_bytes::Int,
                                         what::AbstractString)
    count <= (_GLTF_MAX_ACCESSOR_BYTES - 1) ÷ (ncomp * component_bytes) ||
        throw(ArgumentError("glTF $what declares $count elements of $ncomp x " *
                            "$component_bytes bytes, which is beyond the largest typed " *
                            "array (2^35 bytes) a glTF loader can allocate"))
    return nothing
end

function _gltf_apply_sparse_accessor!(out::Vector{Float64}, ncomp::Int, count::Int,
                                      ctype::Int, normalized::Bool, component_offsets::O,
                                      scount::Int, ictype::Int, icompbytes::Int, vstride::Int,
                                      ibuf::AbstractVector{UInt8}, ioffset::Int,
                                      vbuf::AbstractVector{UInt8}, voffset::Int) where {O}
    prev_idx = -1
    for s in 0:scount-1
        raw_idx = _gltf_read_unsigned_index_component(
            ibuf, ioffset + s * icompbytes, ictype, "sparse accessor index")
        raw_idx <= UInt64(typemax(Int)) ||
            error("glTF sparse accessor index is outside the supported integer range")
        idx = Int(raw_idx)
        0 <= idx < count || error("glTF sparse accessor index $idx out of bounds")
        idx > prev_idx || error("glTF sparse accessor indices must be strictly increasing")
        prev_idx = idx
        src = voffset + s * vstride
        dst = idx * ncomp
        _gltf_read_accessor_payload!(out, vbuf, src, 1, ncomp, ctype, vstride,
                                     normalized, component_offsets, dst)
    end
    return out
end

function _gltf_accessor_element_layout(typ::String, ncomp::Int, compbytes::Int)
    rows = typ == "MAT2" ? 2 : typ == "MAT3" ? 3 : typ == "MAT4" ? 4 : 0
    size = ncomp * compbytes
    alignment = rows == 0 ? 1 : 4
    rows == 0 && return (offsets=nothing, size=size, stride=size, alignment=alignment)
    # glTF matrix columns begin on four-byte boundaries. Padding after the
    # final column affects the next element's stride, but is not required in
    # the final element's byte extent.
    column_size = rows * compbytes
    column_stride = cld(column_size, 4) * 4
    column_size == column_stride &&
        return (offsets=nothing, size=size, stride=size, alignment=alignment)
    offsets = ntuple(ncomp) do i
        column, row = divrem(i - 1, rows)
        column * column_stride + row * compbytes
    end
    return (offsets=offsets, size=offsets[end]+compbytes,
            stride=rows*column_stride, alignment=alignment)
end

@inline _gltf_accessor_component_offset(::Nothing, component::Int, compbytes::Int) =
    component * compbytes
@inline _gltf_accessor_component_offset(offsets::Tuple, component::Int, compbytes::Int) =
    offsets[component + 1]

function _gltf_component_bytes(ctype::Int)
    ctype == 5120 && return 1  # BYTE
    ctype == 5121 && return 1  # UNSIGNED_BYTE
    ctype == 5122 && return 2  # SHORT
    ctype == 5123 && return 2  # UNSIGNED_SHORT
    ctype == 5125 && return 4  # UNSIGNED_INT
    ctype == 5126 && return 4  # FLOAT
    error("glTF componentType $ctype")
end

@inline _gltf_read_u16_le(buf::AbstractVector{UInt8}, i::Int) =
    UInt16(buf[i]) | (UInt16(buf[i + 1]) << 8)

@inline _gltf_read_u32_le(buf::AbstractVector{UInt8}, i::Int) =
    UInt32(buf[i]) | (UInt32(buf[i + 1]) << 8) |
    (UInt32(buf[i + 2]) << 16) | (UInt32(buf[i + 3]) << 24)

# Little-endian component loads; callers have bounds-checked the byte range.
@inline _gltf_load_component(::Type{UInt8}, buf::AbstractVector{UInt8}, i::Int) =
    @inbounds buf[i]
@inline _gltf_load_component(::Type{Int8}, buf::AbstractVector{UInt8}, i::Int) =
    reinterpret(Int8, @inbounds buf[i])
@inline _gltf_load_component(::Type{UInt16}, buf::AbstractVector{UInt8}, i::Int) =
    @inbounds _gltf_read_u16_le(buf, i)
@inline _gltf_load_component(::Type{Int16}, buf::AbstractVector{UInt8}, i::Int) =
    reinterpret(Int16, @inbounds _gltf_read_u16_le(buf, i))
@inline _gltf_load_component(::Type{UInt32}, buf::AbstractVector{UInt8}, i::Int) =
    @inbounds _gltf_read_u32_le(buf, i)
@inline _gltf_load_component(::Type{Float32}, buf::AbstractVector{UInt8}, i::Int) =
    reinterpret(Float32, @inbounds _gltf_read_u32_le(buf, i))

# glTF 2.0 normalized-integer decoding (accessors, animation samplers):
# unsigned c / (2^b - 1), signed max(c / (2^(b-1) - 1), -1).
@inline _gltf_component_value(v::Float32, ::Bool) = Float64(v)
@inline _gltf_component_value(v::Unsigned, normalized::Bool) =
    normalized ? Float64(v) / Float64(typemax(v)) : Float64(v)
@inline _gltf_component_value(v::Signed, normalized::Bool) =
    normalized ? max(Float64(v) / Float64(typemax(v)), -1.0) : Float64(v)

@noinline _gltf_nonfinite_float_error(offset::Int) =
    error("glTF FLOAT accessor value at byte offset $offset must be finite")
@noinline _gltf_accessor_read_error(sz::Int, offset::Int, len::Int) =
    error("glTF accessor read of $sz bytes at offset $offset exceeds buffer length $len")

function _gltf_read_accessor_payload!(out::Vector{Float64}, buf::AbstractVector{UInt8}, offset::Int,
                                      count::Int, ncomp::Int, ctype::Int, stride::Int,
                                      normalized::Bool, component_offsets::O=nothing,
                                      out_offset::Int=0) where {O}
    count > 0 && ncomp > 0 || return out
    compbytes = _gltf_component_bytes(ctype)
    # Component offsets increase within an element, so the final component of
    # the final element bounds every read; check that range once.
    element_extent = _gltf_accessor_component_offset(component_offsets, ncomp - 1,
                                                     compbytes) + compbytes
    span = _gltf_checked_accessor_span(count, element_extent, stride, "accessor")
    (offset >= 0 && stride >= 0 &&
     _gltf_checked_byte_end(offset, span, "accessor") <= length(buf)) ||
        _gltf_accessor_read_error(span, offset, length(buf))
    out_offset >= 0 && out_offset + count * ncomp <= length(out) ||
        throw(BoundsError(out, out_offset + count * ncomp))
    ctype == 5126 && return _gltf_read_payload_kernel!(
        out, buf, Float32, offset, count, ncomp, stride, normalized, component_offsets, out_offset)
    ctype == 5125 && return _gltf_read_payload_kernel!(
        out, buf, UInt32, offset, count, ncomp, stride, normalized, component_offsets, out_offset)
    ctype == 5123 && return _gltf_read_payload_kernel!(
        out, buf, UInt16, offset, count, ncomp, stride, normalized, component_offsets, out_offset)
    ctype == 5121 && return _gltf_read_payload_kernel!(
        out, buf, UInt8, offset, count, ncomp, stride, normalized, component_offsets, out_offset)
    ctype == 5122 && return _gltf_read_payload_kernel!(
        out, buf, Int16, offset, count, ncomp, stride, normalized, component_offsets, out_offset)
    return _gltf_read_payload_kernel!(
        out, buf, Int8, offset, count, ncomp, stride, normalized, component_offsets, out_offset)
end

function _gltf_read_payload_kernel!(out::Vector{Float64}, buf::AbstractVector{UInt8},
                                    ::Type{T}, offset::Int, count::Int, ncomp::Int,
                                    stride::Int, normalized::Bool,
                                    component_offsets::O, out_offset::Int) where {T,O}
    compbytes = sizeof(T)
    @inbounds for e in 0:count-1
        base_offset = offset + e * stride
        base = out_offset + e * ncomp
        for c in 0:ncomp-1
            byte = base_offset + _gltf_accessor_component_offset(component_offsets, c, compbytes)
            value = _gltf_component_value(_gltf_load_component(T, buf, byte + 1), normalized)
            T === Float32 && !isfinite(value) && _gltf_nonfinite_float_error(byte)
            out[base + c + 1] = value
        end
    end
    return out
end

function _gltf_check_column_alignment(offset::Int, alignment::Int, label::String)
    offset % alignment == 0 ||
        error("glTF $label must preserve $alignment-byte column alignment")
    return nothing
end

@noinline _gltf_byte_range_overflow_error(label::String) =
    error("glTF $label byte range is outside the supported integer range")
@noinline _gltf_byte_span_overflow_error(label::String) =
    error("glTF $label byte span is outside the supported integer range")

@inline function _gltf_checked_byte_end(offset::Int, len::Int, label::String)::Int
    value, overflow = Base.Checked.add_with_overflow(offset, len)
    overflow && _gltf_byte_range_overflow_error(label)
    return value
end

function _gltf_checked_accessor_span(count::Int, element_size::Int, stride::Int,
                                     label::String)::Int
    count == 0 && return 0
    product, mul_overflow = Base.Checked.mul_with_overflow(count - 1, stride)
    mul_overflow && _gltf_byte_span_overflow_error(label)
    value, add_overflow = Base.Checked.add_with_overflow(product, element_size)
    add_overflow && _gltf_byte_span_overflow_error(label)
    return value
end

function _gltf_sparse_buffer_layout(gltf, buffers, sparse_def::AbstractDict,
                                    count::Int, element_size::Int,
                                    label::String; stride::Int=element_size,
                                    alignment::Int=1)::Tuple{AbstractVector{UInt8},Int}
    buffer_views = _gltf_list(gltf, "bufferViews")
    bv_index = _gltf_checked_index(_gltf_required(sparse_def, "bufferView", label),
                                   length(buffer_views), "$label bufferView")
    bv = _gltf_entry(buffer_views, bv_index, "bufferViews")
    haskey(bv, "byteStride") &&
        error("glTF $label bufferView must not define byteStride")
    buf = buffers[_gltf_checked_index(_gltf_required(bv, "buffer", "bufferViews[$bv_index]"),
                                      length(buffers), "$label buffer") + 1]::AbstractVector{UInt8}
    view_offset = _gltf_checked_nonnegative_integer(get(bv, "byteOffset", 0.0),
                                                    "$label bufferView byteOffset")
    view_len = _gltf_checked_nonnegative_integer(
        _gltf_required(bv, "byteLength", "bufferViews[$bv_index]"),
        "$label bufferView byteLength")
    view_end = _gltf_checked_byte_end(view_offset, view_len, "$label bufferView")
    view_end <= length(buf) ||
        error("glTF $label bufferView byteLength $view_len at byteOffset " *
              "$view_offset exceeds buffer length $(length(buf))")
    payload_offset = _gltf_checked_nonnegative_integer(
        get(sparse_def, "byteOffset", 0.0), "$label byteOffset")
    payload_offset <= view_len ||
        error("glTF $label byteOffset exceeds bufferView byteLength")
    span = _gltf_checked_accessor_span(count, element_size, stride, label)
    span <= view_len - payload_offset ||
        error("glTF $label payload exceeds bufferView byteLength")
    offset = _gltf_checked_byte_end(view_offset, payload_offset, "$label offset")
    _gltf_check_column_alignment(offset, alignment, "$label offset")
    return buf, offset
end

function _gltf_accessor_buffer_layout(gltf, buffers, acc, ncomp::Int, ctype::Int,
                                      count::Int, label::String;
                                      element_size::Int=ncomp * _gltf_component_bytes(ctype),
                                      element_stride::Int=element_size,
                                      alignment::Int=1)::Tuple{AbstractVector{UInt8},Int,Int}
    buffer_views = _gltf_list(gltf, "bufferViews")
    bv_index = _gltf_checked_index(acc["bufferView"], length(buffer_views),
                                   "$label bufferView")
    bv = _gltf_entry(buffer_views, bv_index, "bufferViews")
    buf = buffers[_gltf_checked_index(_gltf_required(bv, "buffer", "bufferViews[$bv_index]"),
                                      length(buffers), "bufferView buffer") + 1]::AbstractVector{UInt8}
    view_offset::Int = _gltf_checked_nonnegative_integer(get(bv, "byteOffset", 0.0),
                                                         "bufferView byteOffset")
    view_len::Int = _gltf_checked_nonnegative_integer(
        _gltf_required(bv, "byteLength", "bufferViews[$bv_index]"), "bufferView byteLength")
    view_end::Int = _gltf_checked_byte_end(view_offset, view_len, "$label bufferView")
    view_end <= length(buf) ||
        error("glTF $label bufferView byteLength $view_len at byteOffset $view_offset exceeds buffer length $(length(buf))")
    accessor_offset::Int = _gltf_checked_nonnegative_integer(get(acc, "byteOffset", 0.0),
                                                            "$label accessor byteOffset")
    accessor_offset <= view_len ||
        error("glTF $label accessor byteOffset exceeds bufferView byteLength")
    compbytes::Int = _gltf_component_bytes(ctype)
    raw_stride::Int = _gltf_checked_nonnegative_integer(get(bv, "byteStride", 0.0),
                                                        "bufferView byteStride")
    stride::Int = raw_stride == 0 ? element_stride : raw_stride
    stride >= element_stride ||
        error("glTF bufferView byteStride is smaller than accessor element size")
    stride % compbytes == 0 ||
        error("glTF bufferView byteStride must be a multiple of component size")
    _gltf_check_column_alignment(stride, alignment, "$label stride")
    span::Int = _gltf_checked_accessor_span(count, element_size, stride, label)
    if span > view_len - accessor_offset
        error(label == "accessor" ?
              "glTF accessor exceeds bufferView byteLength" :
              "glTF $label accessor exceeds bufferView byteLength")
    end
    offset = _gltf_checked_byte_end(view_offset, accessor_offset, "$label accessor offset")
    _gltf_check_column_alignment(offset, alignment, "$label offset")
    return buf, offset, stride
end

@inline function _gltf_read_unsigned_index_component(buf::AbstractVector{UInt8},
                                                     offset::Int, ctype::Int,
                                                     label::String)::UInt64
    sz::Int = _gltf_component_bytes(ctype)
    end_offset::Int = _gltf_checked_byte_end(offset, sz, label)
    (offset >= 0 && end_offset <= length(buf)) ||
        error("glTF $label read of $sz bytes at offset $offset exceeds buffer length $(length(buf))")
    i = offset + 1
    ctype == 5121 && return UInt64(buf[i])
    ctype == 5123 && return UInt64(_gltf_read_u16_le(buf, i))
    ctype == 5125 && return UInt64(_gltf_read_u32_le(buf, i))
    error("glTF $label componentType must be UNSIGNED_BYTE, UNSIGNED_SHORT, or UNSIGNED_INT")
end

@inline _gltf_primitive_index_display(raw::UInt64) = string(Float64(raw))

@inline function _gltf_store_primitive_index!(out::Vector{Int}, i::Int,
                                              raw::UInt64, nverts::Int)
    raw <= UInt64(typemax(Int)) ||
        error("glTF primitive index $raw is outside the supported integer range")
    idx = Int(raw)
    idx < nverts ||
        error("glTF primitive index $(_gltf_primitive_index_display(raw)) out of bounds for $nverts vertices")
    out[i] = idx + 1
    return nothing
end

function _gltf_fill_primitive_indices!(out::Vector{Int}, buf::AbstractVector{UInt8},
                                       offset::Int, stride::Int, ctype::Int,
                                       nverts::Int)
    @inbounds for i in eachindex(out)
        raw = _gltf_read_unsigned_index_component(buf, offset + (i - 1) * stride,
                                                  ctype, "primitive index")
        _gltf_store_primitive_index!(out, i, raw, nverts)
    end
    return out
end

const _GLTF_WRAP_MODES = Dict(33071 => :clamp, 33648 => :mirror, 10497 => :repeat)
const _GLTF_MAG_FILTERS = Dict(9728 => :nearest, 9729 => :linear)
const _GLTF_MIN_FILTERS = Dict(
    9728 => :nearest,
    9729 => :linear,
    9984 => :nearest_mipmap_nearest,
    9985 => :linear_mipmap_nearest,
    9986 => :nearest_mipmap_linear,
    9987 => :linear_mipmap_linear,
)

function _gltf_checked_sampler_enum(raw, modes::AbstractDict{Int,Symbol}, label::String)
    iv = _gltf_checked_integer(raw, "sampler $label")
    haskey(modes, iv) || error("glTF sampler $label value $iv is unsupported")
    return iv
end

_gltf_wrap_mode(v, label::String) =
    _GLTF_WRAP_MODES[_gltf_checked_sampler_enum(v, _GLTF_WRAP_MODES, label)]

function _gltf_filter_mode(v, modes::AbstractDict{Int,Symbol}, label::String)
    iv = _gltf_checked_sampler_enum(v, modes, label)
    return iv in (9728, 9984, 9986) ? :nearest : :bilinear
end

_gltf_mag_filter_mode(v) =
    _GLTF_MAG_FILTERS[_gltf_checked_sampler_enum(v, _GLTF_MAG_FILTERS, "magFilter")]
function _gltf_min_filter_mode(v)
    return _GLTF_MIN_FILTERS[_gltf_checked_sampler_enum(v, _GLTF_MIN_FILTERS, "minFilter")]
end
_gltf_uses_mipmaps(filter::Symbol) =
    filter in (:nearest_mipmap_nearest, :nearest_mipmap_linear,
               :linear_mipmap_nearest, :linear_mipmap_linear)

const _GLTF_SUPPORTED_EXTENSIONS = Set([
    "KHR_lights_punctual",
    "KHR_texture_transform",
    "KHR_materials_unlit",
    "KHR_materials_emissive_strength",
    "KHR_materials_clearcoat",
    "KHR_materials_transmission",
    "KHR_materials_ior",
    "KHR_materials_volume",
    "KHR_materials_sheen",
    "KHR_materials_iridescence",
    "KHR_materials_specular",
    "KHR_materials_pbrSpecularGlossiness",
    "KHR_materials_dispersion",
    "KHR_materials_anisotropy",
    "EXT_mesh_gpu_instancing",
    "KHR_mesh_quantization",
    "EXT_meshopt_compression",
    "KHR_meshopt_compression",
    "KHR_draco_mesh_compression",
    "KHR_texture_basisu",
])

# Accessor component types (unnormalized, normalized) accepted for vertex and
# morph-target attributes. KHR_mesh_quantization README, "Extending Mesh
# Attributes" and "Extending Morph Target Attributes", adds integer types to
# the glTF 2.0 core table (§3.7.2.1, morph targets §3.7.2.2).
const _GLTF_CORE_ATTRIBUTE_TYPES = (
    position = ((5126,), ()),
    normal = ((5126,), ()),
    tangent = ((5126,), ()),
    texcoord = ((5126,), (5121, 5123)),
    morph = ((5126,), ()),
)
const _GLTF_QUANTIZED_ATTRIBUTE_TYPES = (
    position = ((5126, 5120, 5121, 5122, 5123), (5120, 5121, 5122, 5123)),
    normal = ((5126,), (5120, 5122)),
    tangent = ((5126,), (5120, 5122)),
    texcoord = ((5126, 5120, 5121, 5122, 5123), (5120, 5121, 5122, 5123)),
    morph_position = ((5126, 5120, 5122), (5120, 5122)),
    morph = ((5126,), (5120, 5122)),
)

function _gltf_declares_extension(gltf, name::String)
    for key in ("extensionsUsed", "extensionsRequired")
        list = get(gltf, key, Any[])
        list isa AbstractVector || continue
        any(entry -> entry isa AbstractString && entry == name, list) && return true
    end
    return false
end

function _gltf_attribute_types(quantized::Bool, kind::Symbol)
    quantized || return kind === :morph_position ? _GLTF_CORE_ATTRIBUTE_TYPES.morph :
                        getfield(_GLTF_CORE_ATTRIBUTE_TYPES, kind)
    return getfield(_GLTF_QUANTIZED_ATTRIBUTE_TYPES, kind)
end

function _gltf_check_required_extensions(gltf)
    required = _gltf_list(gltf, "extensionsRequired")
    for i in eachindex(required)
        name = _gltf_string(required[i], "extensionsRequired", i - 1)
        name in _GLTF_SUPPORTED_EXTENSIONS ||
            error("glTF requires unsupported extension $name")
    end
    return nothing
end

const _GLTF_ASSET_VERSION_PATTERN =
    r"^(0|[1-9][0-9]{0,8})\.(0|[1-9][0-9]{0,8})\z"
const _GLTF_SUPPORTED_VERSION = (2, 0)

function _gltf_asset_version(value, label::String)
    value isa AbstractString ||
        error("glTF $label must be a major.minor version string")
    matched = match(_GLTF_ASSET_VERSION_PATTERN, value)
    matched === nothing &&
        error("glTF $label must be a major.minor version string")
    major = parse(Int, matched.captures[1])
    minor = parse(Int, matched.captures[2])
    return major, minor
end

@inline _gltf_version_le(left, right) =
    left[1] < right[1] || (left[1] == right[1] && left[2] <= right[2])

function _gltf_validate_node_hierarchy(gltf)
    nodes = get(gltf, "nodes", Any[])
    nodes isa AbstractVector || error("glTF nodes must be an array")
    node_count = length(nodes)
    parents = fill(-1, node_count)

    for (parent_slot, node) in enumerate(nodes)
        node isa AbstractDict || error("glTF node $(parent_slot - 1) must be an object")
        children = get(node, "children", Any[])
        children isa AbstractVector ||
            error("glTF node $(parent_slot - 1) children must be an array")
        parent_index = parent_slot - 1
        for raw_child in children
            child_index = _gltf_checked_index(
                raw_child, node_count, "child node")
            previous_parent = parents[child_index + 1]
            if previous_parent == parent_index
                error("glTF node $child_index appears more than once in node $parent_index children")
            elseif previous_parent >= 0
                error("glTF node $child_index has multiple parents $previous_parent and $parent_index")
            end
            parents[child_index + 1] = parent_index
        end
    end

    # With at most one parent per node, following parent links detects every
    # cycle without recursive traversal (and therefore without stack growth for
    # a deeply nested but valid hierarchy).
    states = zeros(UInt8, node_count) # 0=unseen, 1=current chain, 2=complete
    for start in 1:node_count
        states[start] == 0 || continue
        current = start
        while current != 0 && states[current] == 0
            states[current] = 1
            parent_index = parents[current]
            current = parent_index < 0 ? 0 : parent_index + 1
        end
        current != 0 && states[current] == 1 &&
            error("glTF node hierarchy contains a cycle at node $(current - 1)")
        current = start
        while current != 0 && states[current] == 1
            states[current] = 2
            parent_index = parents[current]
            current = parent_index < 0 ? 0 : parent_index + 1
        end
    end

    scenes = get(gltf, "scenes", Any[])
    scenes isa AbstractVector || error("glTF scenes must be an array")
    for (scene_slot, scene) in enumerate(scenes)
        scene isa AbstractDict || error("glTF scene $(scene_slot - 1) must be an object")
        roots = get(scene, "nodes", Any[])
        roots isa AbstractVector ||
            error("glTF scene $(scene_slot - 1) nodes must be an array")
        seen_roots = Set{Int}()
        for raw_root in roots
            root_index = _gltf_checked_index(
                raw_root, node_count, "scene root node")
            root_index in seen_roots &&
                error("glTF scene $(scene_slot - 1) lists root node $root_index more than once")
            push!(seen_roots, root_index)
            parent_index = parents[root_index + 1]
            parent_index < 0 ||
                error("glTF scene root node $root_index has parent node $parent_index")
        end
    end
    return parents
end

function _gltf_validate_document(gltf)
    gltf isa AbstractDict || error("glTF document root must be an object")
    asset = get(gltf, "asset", nothing)
    asset isa AbstractDict || error("glTF asset metadata is required and must be an object")
    haskey(asset, "version") || error("glTF asset.version is required")
    version_raw = asset["version"]
    version = _gltf_asset_version(version_raw, "asset.version")
    version[1] == _GLTF_SUPPORTED_VERSION[1] ||
        error("unsupported glTF asset version $version_raw; expected major version 2")
    if haskey(asset, "minVersion")
        minimum_raw = asset["minVersion"]
        minimum = _gltf_asset_version(minimum_raw, "asset.minVersion")
        _gltf_version_le(minimum, version) ||
            error("glTF asset.minVersion must not exceed asset.version")
        _gltf_version_le(minimum, _GLTF_SUPPORTED_VERSION) ||
            error("glTF asset requires unsupported minimum version $minimum_raw")
    end
    _gltf_check_required_extensions(gltf)
    _gltf_validate_node_hierarchy(gltf)
    return nothing
end

function _gltf_texture_transform(texinfo)
    ext = _gltf_get_object(_gltf_get_object(texinfo, "extensions", "textureInfo"),
                           "KHR_texture_transform", "textureInfo.extensions")
    offset = _gltf_checked_number_tuple(get(ext, "offset", [0.0, 0.0]), 2,
                                        "texture transform offset")
    scale = _gltf_checked_number_tuple(get(ext, "scale", [1.0, 1.0]), 2,
                                       "texture transform scale")
    rotation = _gltf_checked_finite_number(get(ext, "rotation", 0.0),
                                           "texture transform rotation")
    tex_coord = _gltf_checked_nonnegative_integer(
        get(ext, "texCoord", get(texinfo, "texCoord", 0.0)), "texture texCoord")
    tex_coord <= 1 ||
        error("glTF texture texCoord $tex_coord is not supported; textures can use TEXCOORD_0 or TEXCOORD_1")
    return (Vec2(offset[1], offset[2]),
            Vec2(scale[1], scale[2]),
            rotation,
            tex_coord)
end

function _gltf_data_uri_parts(uri::String)
    startswith(uri, "data:") || error("glTF data URI must start with data:")
    parts = split(uri, ",", limit=2)
    length(parts) == 2 || error("glTF data URI is missing its comma separator")
    header = String(parts[1])
    meta = lastindex(header) >= 6 ? header[6:end] : ""
    tokens = split(meta, ';')
    mime = isempty(tokens) || isempty(tokens[1]) ? "" : lowercase(String(tokens[1]))
    any(t -> lowercase(String(t)) == "base64", tokens) ||
        error("glTF data URI resources must be base64 encoded")
    return mime, _gltf_base64_decode_strict(parts[2])
end

function _gltf_image_mime_from_uri(uri::String)
    path = _gltf_percent_decode_uri_path(_gltf_uri_without_query_fragment(uri))
    ext = lowercase(splitext(path)[2])
    ext == ".png" && return "image/png"
    (ext == ".jpg" || ext == ".jpeg") && return "image/jpeg"
    ext == ".ktx2" && return "image/ktx2"
    return ""
end

function _gltf_buffer_view_bytes(gltf, buffers, buffer_view_index::Int, label::String)
    buffer_views = _gltf_list(gltf, "bufferViews")
    0 <= buffer_view_index < length(buffer_views) ||
        error("$label index $buffer_view_index out of bounds")
    bv = _gltf_entry(buffer_views, buffer_view_index, "bufferViews")
    what = "bufferViews[$buffer_view_index]"
    buf = buffers[_gltf_checked_index(_gltf_required(bv, "buffer", what), length(buffers),
                                      "bufferView buffer") + 1]
    offset = _gltf_checked_nonnegative_integer(get(bv, "byteOffset", 0.0),
                                               "bufferView byteOffset")
    len = _gltf_checked_nonnegative_integer(_gltf_required(bv, "byteLength", what),
                                            "bufferView byteLength")
    view_end = _gltf_checked_byte_end(offset, len, "image bufferView")
    view_end <= length(buf) ||
        error("$label byteLength $len at byteOffset $offset exceeds buffer length $(length(buf))")
    return len == 0 ? view(buf, 1:0) : @view buf[(offset + 1):view_end]
end

function _gltf_image_bytes_and_mime(gltf, buffers, dir::String, imgdef,
                                    what::String="image")
    declared_mime = lowercase(_gltf_get_string(imgdef, "mimeType", "", what))
    if haskey(imgdef, "uri")
        uri = _gltf_string(imgdef["uri"], what, "uri")
        if startswith(uri, "data:")
            data_mime, bytes = _gltf_data_uri_parts(uri)
            return bytes, !isempty(declared_mime) ? declared_mime : data_mime
        end
        bytes = read(_gltf_external_resource_path(dir, uri))
        inferred_mime = _gltf_image_mime_from_uri(uri)
        return bytes, !isempty(declared_mime) ? declared_mime : inferred_mime
    elseif haskey(imgdef, "bufferView")
        buffer_view_index = _gltf_checked_index(imgdef["bufferView"],
                                                length(_gltf_list(gltf, "bufferViews")),
                                                "image bufferView")
        bytes = _gltf_buffer_view_bytes(gltf, buffers, buffer_view_index,
                                        "glTF image bufferView")
        return bytes, declared_mime
    end
    error("glTF image is missing uri and bufferView")
end

# An image and, for KTX2, its authored mip levels.
_gltf_decode_image_levels(bytes::AbstractVector{UInt8}, mime::AbstractString) =
    lowercase(strip(String(mime))) == "image/ktx2" ? _decode_ktx2_levels(bytes) :
    [_gltf_decode_image(bytes, mime)]

function _gltf_decode_image(bytes::AbstractVector{UInt8}, mime::AbstractString)
    image_mime = lowercase(strip(String(mime)))
    if image_mime == "" || image_mime == "image/png"
        _is_png_bytes(bytes) ||
            error(image_mime == "" ?
                  "glTF image has unsupported or unknown format; image/png and image/jpeg are supported" :
                  "glTF image MIME image/png does not contain PNG data")
        return _decode_png(bytes)
    elseif image_mime == "image/jpeg" || image_mime == "image/jpg"
        return _decode_jpeg(bytes)
    elseif image_mime == "image/ktx2"
        return _decode_ktx2(bytes)
    end
    error("glTF image MIME $image_mime is not supported; image/png, image/jpeg and image/ktx2 are supported")
end

function _decode_jpeg(bytes::AbstractVector{UInt8}; label::AbstractString="glTF image MIME image/jpeg")
    try
        return _jpeg_decode_float64(bytes)
    catch err
        error("$label could not be decoded: $(sprint(showerror, err))")
    end
end

function _gltf_texture(gltf, buffers, dir::String, texinfo; colorspace::Symbol=:srgb,
                       texture_cache=nothing, missing::Union{Nothing,_MissingTextures}=nothing,
                       slot::Union{Symbol,Tuple{Vararg{Symbol}}}=:map)
    texinfo === nothing && return nothing
    textures = _gltf_list(gltf, "textures")
    ti = _gltf_checked_index(_gltf_required(texinfo, "index", "textureInfo"),
                             length(textures), "texture")
    texdef = _gltf_entry(textures, ti, "textures")
    # GLTFTextureBasisUExtension (GLTFLoader.js): the KTX2 image is used instead of the
    # texture's fallback `source`.
    basisu = haskey(texdef, "extensions") ? _gltf_get_optional_object(
        _gltf_get_object(texdef, "extensions", "textures[$ti]"),
        "KHR_texture_basisu", "textures[$ti].extensions") : nothing
    if basisu !== nothing
        haskey(basisu, "source") ||
            error("glTF KHR_texture_basisu texture requires a source image index")
    elseif !haskey(texdef, "source")
        error("glTF texture $ti has no supported image source")
    end
    images = _gltf_list(gltf, "images")
    source_idx = _gltf_checked_index((basisu === nothing ? texdef : basisu)["source"],
                                     length(images), "texture source")
    imgdef = _gltf_entry(images, source_idx, "images")
    image_what = "images[$source_idx]"
    sampler = if haskey(texdef, "sampler")
        samplers = _gltf_list(gltf, "samplers")
        sampler_idx = _gltf_checked_index(texdef["sampler"], length(samplers),
                                          "texture sampler")
        _gltf_entry(samplers, sampler_idx, "samplers")
    else
        Dict{String,Any}()
    end
    offset, scale, rotation, tex_coord = _gltf_texture_transform(texinfo)
    raw_mag_filter = get(sampler, "magFilter", 9729.0)
    mag_filter = _gltf_mag_filter_mode(raw_mag_filter)
    raw_min_filter = get(sampler, "minFilter", 9987.0)
    min_filter = _gltf_min_filter_mode(raw_min_filter)
    filter = _gltf_filter_mode(raw_mag_filter, _GLTF_MAG_FILTERS, "magFilter")
    wrap_s = _gltf_wrap_mode(get(sampler, "wrapS", 10497.0), "wrapS")
    wrap_t = _gltf_wrap_mode(get(sampler, "wrapT", 10497.0), "wrapT")
    cache_key = texture_cache === nothing ? nothing :
        (ti, colorspace, wrap_s, wrap_t, filter, min_filter, mag_filter,
         offset.x, offset.y, scale.x, scale.y, rotation, tex_coord)
    if texture_cache !== nothing && haskey(texture_cache, cache_key)
        return texture_cache[cache_key]
    end
    if missing !== nothing && haskey(imgdef, "uri") &&
       !startswith(_gltf_string(imgdef["uri"], image_what, "uri"), "data:")
        # missing_textures=:skip: GLTFLoader's image load fails, the texture
        # is null and the material slot is not set (assignTexture).
        uri = _gltf_string(imgdef["uri"], image_what, "uri")
        path = _gltf_external_resource_path(dir, uri)
        if !isfile(path)
            foreach(s -> _record_missing_texture!(missing, s, uri, path), slot isa Symbol ? (slot,) : slot)
            return nothing
        end
    end
    bytes, mime = _gltf_image_bytes_and_mime(gltf, buffers, dir, imgdef, image_what)
    levels = _gltf_decode_image_levels(bytes, mime)
    data = levels[1]
    # glTF UV (0,0) is the TOP-left corner, but the engine samples with a
    # bottom-left origin (the 1-v flip in `sample_texture`). Reverse the rows so
    # raw glTF UVs sample correctly — the flipY=false equivalent of three.js
    # GLTFLoader. Texture transforms then operate on the untouched glTF UVs.
    foreach(level -> reverse!(level; dims=1), levels)
    tex = Texture(data;
                  mipmaps=levels[2:end],
                  wrap_s=wrap_s,
                  wrap_t=wrap_t,
                  filter=filter,
                  min_filter=min_filter,
                  mag_filter=mag_filter,
                  colorspace=colorspace,
                  offset=offset,
                  repeat=scale,
                  rotation=rotation,
                  tex_coord=tex_coord)
    if !iszero(rotation)
        # glTF rotates scaled UV axes; Texture's editable defaults scale after
        # rotation. Retain authored fields for inspection and store the glTF
        # transform in the existing manual-matrix representation.
        cosine,sine = cos(rotation),sin(rotation)
        tex.matrix_auto_update = false
        tex.matrix = Mat3{Float64}((
            scale.x*cosine, scale.y*sine, offset.x,
            -scale.x*sine, scale.y*cosine, offset.y,
            0.0, 0.0, 1.0))
    end
    isempty(tex.mipmaps) && _gltf_uses_mipmaps(min_filter) && generate_mipmaps!(tex)
    texture_cache !== nothing && (texture_cache[cache_key] = tex)
    return tex
end

# KHR_materials_ior: `ior` is at least 1, or 0 for an infinite index of
# refraction, which three.js GLTFLoader.js:1277 represents as 1000.
function _gltf_material_ior(ext)
    ior = _gltf_checked_finite_number(get(ext, "ior", 1.5), "ior")
    ior == 0.0 && return 1000.0
    ior >= 1.0 || error("glTF KHR_materials_ior ior must be 0 or at least 1")
    return ior
end

function _gltf_material(gltf, buffers, dir::String, mi; texture_cache=nothing,
                        missing::Union{Nothing,_MissingTextures}=nothing)
    # An omitted reference is decoded as an empty glTF material with the
    # format's schema defaults.
    m, what = if mi === nothing
        Dict{String,Any}(), "material"
    else
        materials = _gltf_list(gltf, "materials")
        material_idx = _gltf_checked_index(mi, length(materials), "material")
        _gltf_entry(materials, material_idx, "materials"), _GLTFPath(_GLTFKey{:materials}(), material_idx)
    end
    pbr_what = _GLTFPath(what, _GLTFKey{:pbrMetallicRoughness}())
    pbr = _gltf_get_object(m, "pbrMetallicRoughness", what)
    ext_what = _GLTFPath(what, _GLTFKey{:extensions}())
    extensions = _gltf_get_object(m, "extensions", what)
    bc = _gltf_checked_number_tuple(get(pbr, "baseColorFactor", [1.0,1.0,1.0,1.0]),
                                    4, "baseColorFactor")
    emissive = _gltf_checked_number_tuple(get(m, "emissiveFactor", [0.0,0.0,0.0]),
                                          3, "emissiveFactor")
    alpha_mode = get(m, "alphaMode", "OPAQUE")
    alpha_mode in ("OPAQUE", "MASK", "BLEND") ||
        error("glTF material alphaMode must be OPAQUE, MASK, or BLEND")
    alpha_test = alpha_mode == "MASK" ?
                 _gltf_checked_finite_number(get(m, "alphaCutoff", 0.5),
                                             "alphaCutoff") : 0.0
    # OPAQUE ignores the alpha value entirely (spec); only BLEND alpha-blends.
    opacity = (alpha_mode == "BLEND" || alpha_mode == "MASK") ? bc[4] : 1.0
    transparent = alpha_mode == "BLEND"
    # three.js GLTFLoader.js:3672-3677 disables depth writes for BLEND
    # materials (three.js issue #17706).
    depth_write = !transparent
    side = _gltf_checked_bool(get(m, "doubleSided", false), "doubleSided") ? :double : :front
    base_color_texture = _gltf_texture(gltf, buffers, dir, _gltf_get_optional_object(pbr, "baseColorTexture", pbr_what);
                                       colorspace=:srgb, texture_cache=texture_cache,
        missing=missing, slot=:map)
    if haskey(extensions, "KHR_materials_unlit")
        return MeshBasicMaterial(color=Color3(bc[1], bc[2], bc[3]),
                                  opacity=opacity,
                                  transparent=transparent,
                                  depth_write=depth_write,
                                  side=side,
                                  map=base_color_texture,
                                  alpha_test=alpha_test)
    end
    normal_info = _gltf_get_optional_object(m, "normalTexture", what)
    normal_scale = normal_info isa AbstractDict ?
                   _gltf_checked_finite_number(get(normal_info, "scale", 1.0),
                                               "normalTexture scale") : 1.0
    occ = _gltf_get_optional_object(m, "occlusionTexture", what)
    emissive_strength = _gltf_checked_finite_number(
        get(_gltf_get_object(extensions, "KHR_materials_emissive_strength", ext_what),
            "emissiveStrength", 1.0), "emissiveStrength")
    ao_strength = occ isa AbstractDict ?
                  _gltf_checked_finite_number(get(occ, "strength", 1.0),
                                              "occlusionTexture strength") : 1.0
    if haskey(extensions, "KHR_materials_pbrSpecularGlossiness")
        specgloss_ext = _gltf_get_object(extensions, "KHR_materials_pbrSpecularGlossiness", ext_what)
        diffuse = _gltf_checked_number_tuple(
            get(specgloss_ext, "diffuseFactor", [1.0, 1.0, 1.0, 1.0]),
            4, "diffuseFactor")
        specular = _gltf_checked_number_tuple(
            get(specgloss_ext, "specularFactor", [1.0, 1.0, 1.0]),
            3, "specularFactor")
        glossiness = _gltf_checked_finite_number(
            get(specgloss_ext, "glossinessFactor", 1.0), "glossinessFactor")
        diffuse_texture = _gltf_texture(gltf, buffers, dir,
                                        _gltf_get_optional_object(specgloss_ext, "diffuseTexture", _GLTFPath(ext_what, _GLTFKey{:KHR_materials_pbrSpecularGlossiness}()));
                                        colorspace=:srgb, texture_cache=texture_cache,
        missing=missing, slot=:map)
        specgloss_texture = _gltf_texture(gltf, buffers, dir,
                                          _gltf_get_optional_object(specgloss_ext, "specularGlossinessTexture", _GLTFPath(ext_what, _GLTFKey{:KHR_materials_pbrSpecularGlossiness}()));
                                          colorspace=:srgb, texture_cache=texture_cache,
        missing=missing, slot=(:specular_map, :glossiness_map))
        specgloss_opacity = (alpha_mode == "BLEND" || alpha_mode == "MASK") ?
                            diffuse[4] : 1.0
        return MeshPhongMaterial(color=Color3(diffuse[1], diffuse[2], diffuse[3]),
                                 specular=Color3(specular[1], specular[2], specular[3]),
                                 emissive=Color3(emissive[1], emissive[2], emissive[3]),
                                 shininess=_phong_shininess_from_glossiness(glossiness),
                                 glossiness=glossiness,
                                 opacity=specgloss_opacity,
                                 transparent=transparent,
                                 depth_write=depth_write,
                                 alpha_test=alpha_test,
                                 side=side,
                                 map=diffuse_texture,
                                 specular_map=specgloss_texture,
                                 glossiness_map=specgloss_texture,
                                 normal_map=_gltf_texture(gltf, buffers, dir, normal_info;
                                                          colorspace=:linear, texture_cache=texture_cache,
        missing=missing, slot=:normal_map),
                                 normal_scale=normal_scale,
                                 ao_map=_gltf_texture(gltf, buffers, dir, occ;
                                                      colorspace=:linear, texture_cache=texture_cache,
        missing=missing, slot=:ao_map),
                                 emissive_map=_gltf_texture(gltf, buffers, dir, _gltf_get_optional_object(m, "emissiveTexture", what);
                                                            colorspace=:srgb, texture_cache=texture_cache,
        missing=missing, slot=:emissive_map),
                                 emissive_intensity=emissive_strength,
                                 ao_map_intensity=ao_strength)
    end
    metallic_roughness_texture = _gltf_texture(gltf, buffers, dir,
                                               _gltf_get_optional_object(pbr, "metallicRoughnessTexture", pbr_what);
                                               colorspace=:linear, texture_cache=texture_cache,
        missing=missing, slot=(:roughness_map, :metalness_map))
    physical_extension_keys = ("KHR_materials_clearcoat",
                               "KHR_materials_transmission",
                               "KHR_materials_ior",
                               "KHR_materials_volume",
                               "KHR_materials_sheen",
                               "KHR_materials_iridescence",
                               "KHR_materials_specular",
                               "KHR_materials_dispersion",
                               "KHR_materials_anisotropy")
    if any(k -> haskey(extensions, k), physical_extension_keys)
        clearcoat_ext = _gltf_get_object(extensions, "KHR_materials_clearcoat", ext_what)
        transmission_ext = _gltf_get_object(extensions, "KHR_materials_transmission", ext_what)
        ior_ext = _gltf_get_object(extensions, "KHR_materials_ior", ext_what)
        volume_ext = _gltf_get_object(extensions, "KHR_materials_volume", ext_what)
        sheen_ext = _gltf_get_object(extensions, "KHR_materials_sheen", ext_what)
        iridescence_ext = _gltf_get_object(extensions, "KHR_materials_iridescence", ext_what)
        specular_ext = _gltf_get_object(extensions, "KHR_materials_specular", ext_what)
        dispersion_ext = _gltf_get_object(extensions, "KHR_materials_dispersion", ext_what)
        anisotropy_ext = _gltf_get_object(extensions, "KHR_materials_anisotropy", ext_what)
        clearcoat_normal_info = _gltf_get_optional_object(clearcoat_ext, "clearcoatNormalTexture", _GLTFPath(ext_what, _GLTFKey{:KHR_materials_clearcoat}()))
        clearcoat_normal_scale = clearcoat_normal_info isa AbstractDict ?
                                 _gltf_checked_finite_number(
                                     get(clearcoat_normal_info, "scale", 1.0),
                                     "clearcoatNormalTexture scale") : 1.0
        sheen_color_factor = _gltf_checked_number_tuple(
            get(sheen_ext, "sheenColorFactor", [0.0, 0.0, 0.0]),
            3, "sheenColorFactor")
        for component in sheen_color_factor
            _validated_material_unit_interval(component, :sheenColorFactor)
        end
        attenuation_color = _gltf_checked_number_tuple(
            get(volume_ext, "attenuationColor", [1.0, 1.0, 1.0]),
            3, "attenuationColor")
        specular_color_factor = _gltf_checked_number_tuple(
            get(specular_ext, "specularColorFactor", [1.0, 1.0, 1.0]),
            3, "specularColorFactor")
        thickness_min = _gltf_checked_finite_number(
            get(iridescence_ext, "iridescenceThicknessMinimum", 100.0),
            "iridescenceThicknessMinimum")
        thickness_max = _gltf_checked_finite_number(
            get(iridescence_ext, "iridescenceThicknessMaximum", 400.0),
            "iridescenceThicknessMaximum")
        return MeshPhysicalMaterial(color=Color3(bc[1], bc[2], bc[3]),
                                    emissive=Color3(emissive[1], emissive[2], emissive[3]),
                                    metalness=_gltf_checked_finite_number(
                                        get(pbr, "metallicFactor", 1.0), "metallicFactor"),
                                    roughness=_gltf_checked_finite_number(
                                        get(pbr, "roughnessFactor", 1.0), "roughnessFactor"),
                                     opacity=opacity,
                                     transparent=transparent,
                                     depth_write=depth_write,
                                     alpha_test=alpha_test,
                                     side=side,
                                     map=base_color_texture,
                                     normal_map=_gltf_texture(gltf, buffers, dir, normal_info;
                                                              colorspace=:linear, texture_cache=texture_cache,
        missing=missing, slot=:normal_map),
                                     normal_scale=normal_scale,
                                     roughness_map=metallic_roughness_texture,
                                    metalness_map=metallic_roughness_texture,
                                    ao_map=_gltf_texture(gltf, buffers, dir, occ;
                                                         colorspace=:linear, texture_cache=texture_cache,
        missing=missing, slot=:ao_map),
                                    emissive_map=_gltf_texture(gltf, buffers, dir, _gltf_get_optional_object(m, "emissiveTexture", what);
                                                               colorspace=:srgb, texture_cache=texture_cache,
        missing=missing, slot=:emissive_map),
                                    emissive_intensity=emissive_strength,
                                    ao_map_intensity=ao_strength,
                                    clearcoat=_gltf_checked_finite_number(
                                        get(clearcoat_ext, "clearcoatFactor", 0.0), "clearcoatFactor"),
                                    clearcoat_roughness=_gltf_checked_finite_number(
                                        get(clearcoat_ext, "clearcoatRoughnessFactor", 0.0),
                                        "clearcoatRoughnessFactor"),
                                    clearcoat_map=_gltf_texture(gltf, buffers, dir, _gltf_get_optional_object(clearcoat_ext, "clearcoatTexture", _GLTFPath(ext_what, _GLTFKey{:KHR_materials_clearcoat}()));
                                                                colorspace=:linear, texture_cache=texture_cache,
        missing=missing, slot=:clearcoat_map),
                                    clearcoat_roughness_map=_gltf_texture(gltf, buffers, dir, _gltf_get_optional_object(clearcoat_ext, "clearcoatRoughnessTexture", _GLTFPath(ext_what, _GLTFKey{:KHR_materials_clearcoat}()));
                                                                          colorspace=:linear, texture_cache=texture_cache,
        missing=missing, slot=:clearcoat_roughness_map),
                                    clearcoat_normal_map=_gltf_texture(gltf, buffers, dir, clearcoat_normal_info;
                                                                       colorspace=:linear, texture_cache=texture_cache,
        missing=missing, slot=:clearcoat_normal_map),
                                    clearcoat_normal_scale=clearcoat_normal_scale,
                                    transmission=_gltf_checked_finite_number(
                                        get(transmission_ext, "transmissionFactor", 0.0),
                                        "transmissionFactor"),
                                    transmission_map=_gltf_texture(gltf, buffers, dir, _gltf_get_optional_object(transmission_ext, "transmissionTexture", _GLTFPath(ext_what, _GLTFKey{:KHR_materials_transmission}()));
                                                                   colorspace=:linear, texture_cache=texture_cache,
        missing=missing, slot=:transmission_map),
                                    thickness=_gltf_checked_finite_number(
                                        get(volume_ext, "thicknessFactor", 0.0), "thicknessFactor"),
                                    thickness_map=_gltf_texture(gltf, buffers, dir, _gltf_get_optional_object(volume_ext, "thicknessTexture", _GLTFPath(ext_what, _GLTFKey{:KHR_materials_volume}()));
                                                                colorspace=:linear, texture_cache=texture_cache,
        missing=missing, slot=:thickness_map),
                                    attenuation_distance=_gltf_checked_finite_number(
                                        get(volume_ext, "attenuationDistance", 0.0),
                                        "attenuationDistance"),
                                    attenuation_color=Color3(attenuation_color[1],
                                                             attenuation_color[2],
                                                             attenuation_color[3]),
                                    ior=_gltf_material_ior(ior_ext),
                                    sheen=haskey(extensions, "KHR_materials_sheen") ? 1.0 : 0.0,
                                    sheen_color=Color3(sheen_color_factor[1],
                                                       sheen_color_factor[2],
                                                       sheen_color_factor[3]),
                                    # KHR_materials_sheen defaults the factor to 0
                                    # (GLTFLoader.js:1109); without the extension the
                                    # material keeps three.js's 1.0
                                    # (MeshPhysicalMaterial.js:246).
                                    sheen_roughness=haskey(extensions, "KHR_materials_sheen") ?
                                        _gltf_checked_finite_number(
                                            get(sheen_ext, "sheenRoughnessFactor", 0.0),
                                            "sheenRoughnessFactor") : 1.0,
                                    sheen_color_map=_gltf_texture(gltf, buffers, dir, _gltf_get_optional_object(sheen_ext, "sheenColorTexture", _GLTFPath(ext_what, _GLTFKey{:KHR_materials_sheen}()));
                                                                  colorspace=:srgb, texture_cache=texture_cache,
        missing=missing, slot=:sheen_color_map),
                                    sheen_roughness_map=_gltf_texture(gltf, buffers, dir, _gltf_get_optional_object(sheen_ext, "sheenRoughnessTexture", _GLTFPath(ext_what, _GLTFKey{:KHR_materials_sheen}()));
                                                                      colorspace=:linear, texture_cache=texture_cache,
        missing=missing, slot=:sheen_roughness_map),
                                    iridescence=_gltf_checked_finite_number(
                                        get(iridescence_ext, "iridescenceFactor", 0.0),
                                        "iridescenceFactor"),
                                    iridescence_ior=_gltf_checked_finite_number(
                                        get(iridescence_ext, "iridescenceIor", 1.3),
                                        "iridescenceIor"),
                                    iridescence_thickness=thickness_max,
                                    iridescence_thickness_min=thickness_min,
                                    iridescence_map=_gltf_texture(gltf, buffers, dir, _gltf_get_optional_object(iridescence_ext, "iridescenceTexture", _GLTFPath(ext_what, _GLTFKey{:KHR_materials_iridescence}()));
                                                                  colorspace=:linear, texture_cache=texture_cache,
        missing=missing, slot=:iridescence_map),
                                    iridescence_thickness_map=_gltf_texture(gltf, buffers, dir, _gltf_get_optional_object(iridescence_ext, "iridescenceThicknessTexture", _GLTFPath(ext_what, _GLTFKey{:KHR_materials_iridescence}()));
                                                                            colorspace=:linear, texture_cache=texture_cache,
        missing=missing, slot=:iridescence_thickness_map),
                                    specular_intensity=_gltf_checked_finite_number(
                                        get(specular_ext, "specularFactor", 1.0), "specularFactor"),
                                    specular_color=Color3(specular_color_factor[1],
                                                          specular_color_factor[2],
                                                          specular_color_factor[3]),
                                    specular_intensity_map=_gltf_texture(gltf, buffers, dir, _gltf_get_optional_object(specular_ext, "specularTexture", _GLTFPath(ext_what, _GLTFKey{:KHR_materials_specular}()));
                                                                         colorspace=:linear, texture_cache=texture_cache,
        missing=missing, slot=:specular_intensity_map),
                                    specular_color_map=_gltf_texture(gltf, buffers, dir, _gltf_get_optional_object(specular_ext, "specularColorTexture", _GLTFPath(ext_what, _GLTFKey{:KHR_materials_specular}()));
                                                                     colorspace=:srgb, texture_cache=texture_cache,
        missing=missing, slot=:specular_color_map),
                                    dispersion=_gltf_checked_finite_number(
                                        get(dispersion_ext, "dispersion", 0.0), "dispersion"),
                                    anisotropy=_gltf_checked_finite_number(
                                        get(anisotropy_ext, "anisotropyStrength", 0.0),
                                        "anisotropyStrength"),
                                    anisotropy_rotation=_gltf_checked_finite_number(
                                        get(anisotropy_ext, "anisotropyRotation", 0.0),
                                        "anisotropyRotation"),
                                    anisotropy_map=_gltf_texture(gltf, buffers, dir, _gltf_get_optional_object(anisotropy_ext, "anisotropyTexture", _GLTFPath(ext_what, _GLTFKey{:KHR_materials_anisotropy}()));
                                                                 colorspace=:linear, texture_cache=texture_cache,
        missing=missing, slot=:anisotropy_map))
    end
    MeshStandardMaterial(color=Color3(bc[1], bc[2], bc[3]),
                         emissive=Color3(emissive[1], emissive[2], emissive[3]),
                         metalness=_gltf_checked_finite_number(
                             get(pbr, "metallicFactor", 1.0), "metallicFactor"),
                         roughness=_gltf_checked_finite_number(
                             get(pbr, "roughnessFactor", 1.0), "roughnessFactor"),
                          opacity=opacity,
                          transparent=transparent,
                          depth_write=depth_write,
                          alpha_test=alpha_test,
                          side=side,
                          map=base_color_texture,
                          normal_map=_gltf_texture(gltf, buffers, dir, normal_info;
                                                   colorspace=:linear, texture_cache=texture_cache,
        missing=missing, slot=:normal_map),
                          normal_scale=normal_scale,
                          roughness_map=metallic_roughness_texture,
                         metalness_map=metallic_roughness_texture,
                         ao_map=_gltf_texture(gltf, buffers, dir, occ;
                                              colorspace=:linear, texture_cache=texture_cache,
        missing=missing, slot=:ao_map),
                         emissive_map=_gltf_texture(gltf, buffers, dir, _gltf_get_optional_object(m, "emissiveTexture", what);
                                                    colorspace=:srgb, texture_cache=texture_cache,
        missing=missing, slot=:emissive_map),
                         emissive_intensity=emissive_strength,
                         ao_map_intensity=ao_strength)
end

_gltf_material_color(mat) =
    hasproperty(mat, :color) ? getproperty(mat, :color) : Color3(1.0, 1.0, 1.0)
_gltf_material_opacity(mat) =
    hasproperty(mat, :opacity) ? Float64(getproperty(mat, :opacity)) : 1.0
_gltf_material_transparent(mat) =
    hasproperty(mat, :transparent) ? Bool(getproperty(mat, :transparent)) :
    _gltf_material_opacity(mat) < 1.0
_gltf_material_depth_test(mat) =
    hasproperty(mat, :depth_test) ? Bool(getproperty(mat, :depth_test)) : true
_gltf_material_depth_write(mat) =
    hasproperty(mat, :depth_write) ? Bool(getproperty(mat, :depth_write)) : true
_gltf_material_map(mat) =
    hasproperty(mat, :map) ? getproperty(mat, :map) : nothing
_gltf_material_alpha_map(mat) =
    hasproperty(mat, :alpha_map) ? getproperty(mat, :alpha_map) : nothing
_gltf_material_alpha_test(mat) =
    hasproperty(mat, :alpha_test) ? Float64(getproperty(mat, :alpha_test)) : 0.0

# glTF material.name becomes Material.name (GLTFLoader assignExtrasToUserData
# and `materialDef.name`); line and point materials copy it with the other
# base properties (Material.prototype.copy, GLTFLoader.js:3500-3530).
function _gltf_named_material(mat::AbstractMaterial, gltf, mi)
    mi === nothing && return mat
    materials = _gltf_list(gltf, "materials")
    m = _gltf_entry(materials, _gltf_checked_index(mi, length(materials), "material"),
                    "materials")
    name = get(m, "name", "")
    name isa AbstractString ||
        throw(ArgumentError("glTF material name must be a string"))
    isempty(name) && return mat
    return _with_material_state(mat, _material_state_with_name(material_state(mat), name))
end

_material_state_with_name(s::MaterialState, name::AbstractString) =
    MaterialState(name, s.visible, s.tone_mapped, s.color_write, s.depth_func,
                  s.polygon_offset, s.polygon_offset_factor, s.polygon_offset_units,
                  s.shadow_side, s.clip_intersection, s.clip_shadows, s.dithering, s.fog,
                  s.alpha_to_coverage, _material_stencil_state(s))

_gltf_copy_state(new::AbstractMaterial, old::AbstractMaterial) =
    _with_material_state(new, material_state(old))

function _gltf_line_material(mat)
    _gltf_copy_state(_gltf_line_material_base(mat), mat)
end

function _gltf_line_material_base(mat)
    LineBasicMaterial(color=_gltf_material_color(mat),
                      opacity=_gltf_material_opacity(mat),
                      depth_test=_gltf_material_depth_test(mat),
                      depth_write=_gltf_material_depth_write(mat))
end

function _gltf_points_material(mat)
    _gltf_copy_state(_gltf_points_material_base(mat), mat)
end

function _gltf_points_material_base(mat)
    # glTF points are one pixel; three.js GLTFLoader.js:3514 disables size
    # attenuation for the same reason.
    PointsMaterial(color=_gltf_material_color(mat),
                   size_attenuation=false,
                   opacity=_gltf_material_opacity(mat),
                   transparent=_gltf_material_transparent(mat),
                   map=_gltf_material_map(mat),
                   alpha_map=_gltf_material_alpha_map(mat),
                   alpha_test=_gltf_material_alpha_test(mat),
                   depth_test=_gltf_material_depth_test(mat),
                   depth_write=_gltf_material_depth_write(mat))
end

_gltf_enable_vertex_colors(mat::AbstractMaterial) = mat
function _gltf_enable_vertex_colors(m::MeshBasicMaterial)
    MeshBasicMaterial(color=m.color, opacity=m.opacity, transparent=m.transparent,
                      wireframe=m.wireframe, side=m.side, map=m.map, alpha_map=m.alpha_map,
                      vertex_colors=true, alpha_test=m.alpha_test,
                      depth_test=m.depth_test, depth_write=m.depth_write)
end
function _gltf_enable_vertex_colors(m::MeshPhongMaterial)
    MeshPhongMaterial(color=m.color, specular=m.specular, emissive=m.emissive,
                      shininess=m.shininess, glossiness=m.glossiness,
                      opacity=m.opacity, transparent=m.transparent,
                      wireframe=m.wireframe, side=m.side, map=m.map,
                      specular_map=m.specular_map,
                      glossiness_map=m.glossiness_map,
                      normal_map=m.normal_map, normal_scale=m.normal_scale,
                      alpha_map=m.alpha_map, ao_map=m.ao_map,
                      emissive_map=m.emissive_map, light_map=m.light_map,
                      vertex_colors=true, alpha_test=m.alpha_test,
                      clipping_planes=m.clipping_planes,
                      emissive_intensity=m.emissive_intensity,
                      ao_map_intensity=m.ao_map_intensity,
                      light_map_intensity=m.light_map_intensity,
                      depth_test=m.depth_test, depth_write=m.depth_write)
end
function _gltf_enable_vertex_colors(m::MeshStandardMaterial)
    MeshStandardMaterial(color=m.color, emissive=m.emissive, metalness=m.metalness,
                         roughness=m.roughness, opacity=m.opacity,
                         transparent=m.transparent, side=m.side, map=m.map,
                         normal_map=m.normal_map, normal_scale=m.normal_scale,
                         roughness_map=m.roughness_map, metalness_map=m.metalness_map,
                         alpha_map=m.alpha_map, ao_map=m.ao_map,
                         emissive_map=m.emissive_map, vertex_colors=true,
                         alpha_test=m.alpha_test, envmap=m.envmap, light_map=m.light_map,
                         emissive_intensity=m.emissive_intensity,
                         ao_map_intensity=m.ao_map_intensity,
                         light_map_intensity=m.light_map_intensity,
                         env_map_intensity=m.env_map_intensity,
                         depth_test=m.depth_test, depth_write=m.depth_write)
end
function _gltf_enable_vertex_colors(m::MeshPhysicalMaterial)
    MeshPhysicalMaterial(color=m.color, emissive=m.emissive, metalness=m.metalness,
                         roughness=m.roughness, clearcoat=m.clearcoat,
                         clearcoat_roughness=m.clearcoat_roughness,
                         transmission=m.transmission, ior=m.ior, opacity=m.opacity,
                         transparent=m.transparent, side=m.side, envmap=m.envmap,
                         map=m.map, normal_map=m.normal_map, normal_scale=m.normal_scale,
                         roughness_map=m.roughness_map, metalness_map=m.metalness_map,
                         ao_map=m.ao_map, emissive_map=m.emissive_map, alpha_map=m.alpha_map,
                         emissive_intensity=m.emissive_intensity,
                         ao_map_intensity=m.ao_map_intensity,
                         light_map_intensity=m.light_map_intensity,
                         env_map_intensity=m.env_map_intensity,
                         alpha_test=m.alpha_test, sheen=m.sheen,
                         sheen_color=m.sheen_color, sheen_roughness=m.sheen_roughness,
                         iridescence=m.iridescence, iridescence_ior=m.iridescence_ior,
                         iridescence_thickness=m.iridescence_thickness,
                         iridescence_thickness_min=m.iridescence_thickness_min,
                         light_map=m.light_map, clearcoat_map=m.clearcoat_map,
                         clearcoat_roughness_map=m.clearcoat_roughness_map,
                         transmission_map=m.transmission_map, thickness=m.thickness,
                         thickness_map=m.thickness_map,
                         attenuation_distance=m.attenuation_distance,
                         attenuation_color=m.attenuation_color,
                         sheen_color_map=m.sheen_color_map,
                         sheen_roughness_map=m.sheen_roughness_map,
                         iridescence_map=m.iridescence_map,
                         iridescence_thickness_map=m.iridescence_thickness_map,
                         specular_intensity=m.specular_intensity,
                         specular_color=m.specular_color,
                         specular_intensity_map=m.specular_intensity_map,
                         specular_color_map=m.specular_color_map,
                         vertex_colors=true,
                         clearcoat_normal_map=m.clearcoat_normal_map,
                         clearcoat_normal_scale=m.clearcoat_normal_scale,
                         dispersion=m.dispersion,
                         anisotropy=m.anisotropy,
                         anisotropy_rotation=m.anisotropy_rotation,
                         anisotropy_map=m.anisotropy_map,
                         depth_test=m.depth_test, depth_write=m.depth_write)
end

function _gltf_triangulate_indices(order::Vector{Int}, mode::Int)
    out = Int[]
    length(order) < 3 && return out
    if mode == 5
        sizehint!(out, 3 * (length(order) - 2))
        for i in 1:(length(order) - 2)
            a, b, c = order[i], order[i + 1], order[i + 2]
            isodd(i) ? append!(out, (a, b, c)) : append!(out, (c, b, a))
        end
    elseif mode == 6
        sizehint!(out, 3 * (length(order) - 2))
        first_index = order[1]
        for i in 2:(length(order) - 1)
            append!(out, (first_index, order[i], order[i + 1]))
        end
    else
        error("glTF primitive mode $mode is not a triangle strip or fan")
    end
    return out
end

function _gltf_checked_zero_based_index(raw, count::Int, label::String)
    idx = _gltf_checked_integer(raw, "$label index")
    0 <= idx < count ||
        error("glTF $label index $idx out of bounds")
    return idx
end

function _gltf_checked_accessor_index(gltf, raw, label::String)
    return _gltf_checked_zero_based_index(raw, length(_gltf_list(gltf, "accessors")),
                                         "$label accessor")
end

# Compare related declarations before expanding any implicit zero arrays.
function _gltf_declared_count(gltf, index::Int)
    acc = _gltf_entry(_gltf_list(gltf, "accessors"), index, "accessors")
    return _gltf_checked_nonnegative_integer(
        _gltf_required(acc, "count", "accessors[$index]"), "accessor count")
end

function _gltf_check_implicit_position_counts(gltf, position_index::Int, attrs, targets,
                                              custom_attributes::Bool)
    position = _gltf_entry(_gltf_list(gltf, "accessors"), position_index, "accessors")
    haskey(position, "bufferView") && return
    count = _gltf_declared_count(gltf, position_index)
    for (name, raw) in attrs
        name in ("NORMAL", "TANGENT", "COLOR_0", "JOINTS_0", "WEIGHTS_0") ||
            occursin(r"^TEXCOORD_(0|[1-9][0-9]{0,8})$", name) ||
            (custom_attributes && startswith(name, "_")) || continue
        index = _gltf_checked_accessor_index(gltf, raw, name)
        _gltf_declared_count(gltf, index) == count ||
            error("glTF $name count does not match POSITION")
    end
    for target in targets
        target isa AbstractDict || continue # reported with its JSON path by build_primitive
        for name in ("POSITION", "NORMAL", "TANGENT")
            haskey(target, name) || continue
            index = _gltf_checked_accessor_index(gltf, target[name], "morph target $name")
            _gltf_declared_count(gltf, index) == count ||
                error("glTF morph target $name count does not match POSITION")
        end
    end
end

function _gltf_indices_header(acc, what)
    _gltf_required(acc, "type", what) == "SCALAR" ||
        error("glTF primitive indices accessor must be SCALAR")
    ctype::Int = _gltf_checked_component_type(_gltf_required(acc, "componentType", what),
                                              "primitive indices accessor")
    ctype in (5121, 5123, 5125) ||
        error("glTF primitive indices componentType must be UNSIGNED_BYTE, UNSIGNED_SHORT, or UNSIGNED_INT")
    normalized = _gltf_checked_bool(get(acc, "normalized", false),
                                    "primitive indices accessor normalized")
    !normalized ||
        error("glTF primitive indices accessor normalized must be false")
    count::Int = _gltf_checked_nonnegative_integer(_gltf_required(acc, "count", what),
                                                  "primitive indices accessor count")
    _checked_mul_int(count, sizeof(Int), "glTF primitive indices output byte size")
    _gltf_check_accessor_allocation(count, 1, _gltf_component_bytes(ctype), what)
    return ctype, count
end

function _gltf_primitive_indices(gltf, buffers, accessor_index::Int, nverts::Int;
                                  mode::Union{Nothing,Int}=nothing)
    accessors = _gltf_list(gltf, "accessors")
    0 <= accessor_index < length(accessors) ||
        error("glTF primitive indices accessor index $accessor_index out of bounds")
    acc = _gltf_entry(accessors, accessor_index, "accessors")
    what = "accessors[$accessor_index]"
    ctype, count = _gltf_indices_header(acc, what)
    mode === nothing || _gltf_validate_primitive_cardinality(mode, count, "index")
    dense_payload = haskey(acc, "bufferView")
    dense_layout = if dense_payload
        _gltf_accessor_buffer_layout(
            gltf, buffers, acc, 1, ctype, count, "primitive indices")
    else
        nothing
    end
    !dense_payload && count > 0 && nverts <= 0 &&
        error("glTF primitive index 0.0 out of bounds for 0 vertices")

    sparse_layout = nothing
    if haskey(acc, "sparse")
        sparse = _gltf_object(acc["sparse"], what, "sparse")
        scount::Int = _gltf_checked_nonnegative_integer(
            _gltf_required(sparse, "count", "$what.sparse"), "sparse accessor count")
        scount <= count || error("glTF sparse accessor count exceeds accessor count")
        indices_def = _gltf_object(_gltf_required(sparse, "indices", "$what.sparse"),
                                   "$what.sparse", "indices")
        values_def = _gltf_object(_gltf_required(sparse, "values", "$what.sparse"),
                                  "$what.sparse", "values")
        ictype::Int = _gltf_checked_component_type(
            _gltf_required(indices_def, "componentType", "$what.sparse.indices"),
            "sparse accessor indices")
        ictype in (5121, 5123, 5125) ||
            error("glTF sparse accessor indices componentType must be UNSIGNED_BYTE, UNSIGNED_SHORT, or UNSIGNED_INT")
        icompbytes::Int = _gltf_component_bytes(ictype)
        vcompbytes::Int = _gltf_component_bytes(ctype)
        ibuf, ioffset = _gltf_sparse_buffer_layout(
            gltf, buffers, indices_def, scount, icompbytes, "sparse indices")
        vbuf, voffset = _gltf_sparse_buffer_layout(
            gltf, buffers, values_def, scount, vcompbytes, "sparse values")
        sparse_layout = (scount, ictype, icompbytes, vcompbytes,
                         ibuf, ioffset, vbuf, voffset)
    end

    out::Vector{Int} = Vector{Int}(undef, count)
    if dense_layout !== nothing
        buf, offset, stride = dense_layout
        _gltf_fill_primitive_indices!(out, buf, offset, stride, ctype, nverts)
    else
        fill!(out, 1)
    end
    if sparse_layout !== nothing
        scount, ictype, icompbytes, vcompbytes, ibuf, ioffset, vbuf, voffset =
            sparse_layout
        prev_idx::Int = -1
        for s in 0:scount-1
            sparse_raw::UInt64 = _gltf_read_unsigned_index_component(
                ibuf, ioffset + s * icompbytes, ictype, "sparse accessor index")
            sparse_raw <= UInt64(typemax(Int)) ||
                error("glTF sparse accessor index is outside the supported integer range")
            sparse_idx::Int = Int(sparse_raw)
            0 <= sparse_idx < count ||
                error("glTF sparse accessor index $sparse_idx out of bounds")
            sparse_idx > prev_idx ||
                error("glTF sparse accessor indices must be strictly increasing")
            prev_idx = sparse_idx
            raw::UInt64 = _gltf_read_unsigned_index_component(
                vbuf, voffset + s * vcompbytes, ctype, "primitive index")
            _gltf_store_primitive_index!(out, sparse_idx + 1, raw, nverts)
        end
    end
    return out
end

function _gltf_expand_attribute(data::AbstractVector, item_size::Int,
                                order::Vector{Int}, nverts::Int, label::String)
    item_size > 0 || error("$label item_size must be positive")
    length(data) >= nverts * item_size ||
        error("$label count does not match POSITION")
    out = Vector{eltype(data)}(undef, length(order) * item_size)
    @inbounds for (oi, vi) in enumerate(order)
        1 <= vi <= nverts || error("glTF primitive index $(vi - 1) out of bounds")
        dst = (oi - 1) * item_size + 1
        src = (vi - 1) * item_size + 1
        for j in 0:(item_size - 1)
            out[dst + j] = data[src + j]
        end
    end
    return out
end

function _gltf_expand_nontriangle_geometry(geo::BufferGeometry, order::Vector{Int})
    nverts = geo.n_vertices
    positions = _gltf_expand_attribute(geo.positions, 3, order, nverts, "glTF POSITION")
    normals = isempty(geo.normals) ? Float64[] :
              _gltf_expand_attribute(geo.normals, 3, order, nverts, "glTF NORMAL")
    uvs = isempty(geo.uvs) ? Float64[] :
          _gltf_expand_attribute(geo.uvs, 2, order, nverts, "glTF TEXCOORD_0")
    attrs = Dict{Symbol, BufferAttribute}()
    for (name, attr) in geo.attributes
        attrs[name] = BufferAttribute(
            _gltf_expand_attribute(attr.data, attr.item_size, order, nverts, String(name)),
            attr.item_size)
    end
    return BufferGeometry(positions, normals, uvs, Int[], length(order), 0, attrs)
end

# A triangle geometry de-indexed by `order` (1-based corner indices), with
# face normals.
function _gltf_flat_triangle_geometry(geo::BufferGeometry, order::Vector{Int})
    flat = _gltf_expand_nontriangle_geometry(geo, order)
    out = BufferGeometry(flat.positions, Float64[], flat.uvs, collect(1:length(order)),
                         length(order), length(order) ÷ 3, flat.attributes)
    compute_vertex_normals!(out)
    return out
end

function _gltf_validate_node_matrix_trs(matrix::Mat4{Float64})
    values = matrix.e
    affine_tolerance = 1.0e-12
    abs(values[4]) <= affine_tolerance &&
        abs(values[8]) <= affine_tolerance &&
        abs(values[12]) <= affine_tolerance &&
        abs(values[16] - 1.0) <= affine_tolerance ||
        error("glTF node matrix must be decomposable to translation, rotation, and scale")

    columns = (
        Vec3(values[1], values[2], values[3]),
        Vec3(values[5], values[6], values[7]),
        Vec3(values[9], values[10], values[11]),
    )
    directions = ntuple(index -> normalize(columns[index]), 3)
    for (left, right) in ((1, 2), (1, 3), (2, 3))
        iszero(norm(columns[left])) && continue
        iszero(norm(columns[right])) && continue
        abs(dot(directions[left], directions[right])) <= 1.0e-6 ||
            error("glTF node matrix must be decomposable to translation, rotation, and scale")
    end
    return nothing
end

function _gltf_node_trs(node)
    t = _gltf_checked_number_tuple(get(node, "translation", [0.0,0.0,0.0]),
                                   3, "node translation")
    r = _gltf_checked_number_tuple(get(node, "rotation", [0.0,0.0,0.0,1.0]),
                                   4, "node rotation")
    s = _gltf_checked_number_tuple(get(node, "scale", [1.0,1.0,1.0]),
                                   3, "node scale")
    rotation_length = hypot(r[1], r[2], r[3], r[4])
    isfinite(rotation_length) && rotation_length > 0.0 &&
        abs(rotation_length - 1.0) <= 2.0e-6 ||
        error("glTF node rotation must be a unit quaternion")
    q = Quaternion(r[1] / rotation_length, r[2] / rotation_length,
                   r[3] / rotation_length, r[4] / rotation_length)
    return Vec3(t...), q, Vec3(s...)
end

function _gltf_node_matrix(node)
    if haskey(node, "matrix")
        any(name -> haskey(node, name),
            ("translation", "rotation", "scale")) &&
            error("glTF node matrix must not be combined with translation, rotation, or scale")
        values = _gltf_checked_number_tuple(node["matrix"], 16, "node matrix")
        matrix = Mat4{Float64}(values)
        _gltf_validate_node_matrix_trs(matrix)
        return matrix
    end
    position, rotation, scale = _gltf_node_trs(node)
    return mat4_translation(position.x, position.y, position.z) *
           quat_to_mat4(rotation) * mat4_scaling(scale.x, scale.y, scale.z)
end

function _gltf_node_pose(node)
    haskey(node, "matrix") && return _gltf_decompose(_gltf_node_matrix(node))
    position, rotation, scale = _gltf_node_trs(node)
    return position, _transform_quaternion_to_euler(rotation, :XYZ), scale
end

function _gltf_instance_attribute(gltf, buffers, attrs, name::String, ncomp::Int)
    haskey(attrs, name) || return nothing
    accessor_index = _gltf_checked_accessor_index(
        gltf, attrs[name], "EXT_mesh_gpu_instancing $name")
    if name == "ROTATION"
        _gltf_validate_attribute_format(
            gltf, accessor_index,
            "EXT_mesh_gpu_instancing ROTATION",
            (5126,), (5120, 5122))
    else
        _gltf_validate_attribute_format(
            gltf, accessor_index,
            "EXT_mesh_gpu_instancing $name", (5126,), ())
    end
    data, _, _ = _gltf_accessor(gltf, buffers, accessor_index;
        name="EXT_mesh_gpu_instancing $name", types=(ncomp == 3 ? "VEC3" : "VEC4",))
    return data
end

function _gltf_instance_matrices(gltf, buffers, node, what="node")
    ext = _gltf_get_optional_object(_gltf_get_object(node, "extensions", what),
                                    "EXT_mesh_gpu_instancing", _GLTFPath(what, _GLTFKey{:extensions}()))
    ext === nothing && return nothing
    attrs = get(ext, "attributes", nothing)
    attrs isa AbstractDict || error("EXT_mesh_gpu_instancing requires an attributes object")
    isempty(attrs) && error("EXT_mesh_gpu_instancing attributes must not be empty")
    count = nothing
    for name in ("TRANSLATION", "ROTATION", "SCALE", "_COLOR_0")
        haskey(attrs, name) || continue
        index = _gltf_checked_accessor_index(gltf, attrs[name], "EXT_mesh_gpu_instancing $name")
        declared = _gltf_declared_count(gltf, index)
        count === nothing || count == declared ||
            error("EXT_mesh_gpu_instancing attribute accessors must have matching counts")
        name == "_COLOR_0" || (count = declared)
    end
    count === nothing && error("EXT_mesh_gpu_instancing must define TRANSLATION, ROTATION, or SCALE")
    translation = _gltf_instance_attribute(gltf, buffers, attrs, "TRANSLATION", 3)
    rotation = _gltf_instance_attribute(gltf, buffers, attrs, "ROTATION", 4)
    scale = _gltf_instance_attribute(gltf, buffers, attrs, "SCALE", 3)
    matrices = Vector{Mat4{Float64}}(undef, count)
    for i in 1:count
        ti = translation === nothing ? (0.0, 0.0, 0.0) :
             (translation[3i - 2], translation[3i - 1], translation[3i])
        ri = rotation === nothing ? (0.0, 0.0, 0.0, 1.0) :
             (rotation[4i - 3], rotation[4i - 2], rotation[4i - 1], rotation[4i])
        si = scale === nothing ? (1.0, 1.0, 1.0) :
             (scale[3i - 2], scale[3i - 1], scale[3i])
        q = quat_normalize(Quaternion(ri[1], ri[2], ri[3], ri[4]))
        matrices[i] = mat4_translation(ti[1], ti[2], ti[3]) *
                      quat_to_mat4(q) *
                      mat4_scaling(si[1], si[2], si[3])
    end
    return matrices
end

# three.js GLTFLoader.js:1795-1798 maps the custom instance attribute
# `_COLOR_0` to `InstancedMesh.instanceColor`. Like COLOR_0 it holds linear
# RGB(A) as FLOAT or normalized UNSIGNED_BYTE/UNSIGNED_SHORT; alpha is unused.
function _gltf_instance_colors(gltf, buffers, node, count::Int, what="node")
    ext = _gltf_get_optional_object(_gltf_get_object(node, "extensions", what),
                                    "EXT_mesh_gpu_instancing", _GLTFPath(what, _GLTFKey{:extensions}()))
    ext === nothing && return nothing
    attrs = _gltf_required(ext, "attributes", "EXT_mesh_gpu_instancing")
    haskey(attrs, "_COLOR_0") || return nothing
    accessor_index = _gltf_checked_accessor_index(
        gltf, attrs["_COLOR_0"], "EXT_mesh_gpu_instancing _COLOR_0")
    _gltf_validate_attribute_format(
        gltf, accessor_index, "EXT_mesh_gpu_instancing _COLOR_0",
        (5126,), (5121, 5123))
    data, ncomp, _ = _gltf_accessor(gltf, buffers, accessor_index;
        name="EXT_mesh_gpu_instancing _COLOR_0", types=("VEC3", "VEC4"))
    return [Color3(data[ncomp * (i - 1) + 1], data[ncomp * (i - 1) + 2],
                   data[ncomp * (i - 1) + 3]) for i in 1:count]
end

# Decompose a validated TRS matrix. Missing zero-scale axes admit several
# rotations; complete a proper orthonormal basis that preserves the matrix.
function _gltf_decompose(M::Mat4)
    position = Vec3(mat4_get(M,1,4), mat4_get(M,2,4), mat4_get(M,3,4))
    # Column vectors of the upper-left 3x3.
    c1 = Vec3(mat4_get(M,1,1), mat4_get(M,2,1), mat4_get(M,3,1))
    c2 = Vec3(mat4_get(M,1,2), mat4_get(M,2,2), mat4_get(M,3,2))
    c3 = Vec3(mat4_get(M,1,3), mat4_get(M,2,3), mat4_get(M,3,3))
    sx = norm(c1); sy = norm(c2); sz = norm(c3)
    all(isfinite, (sx,sy,sz)) || error("glTF node matrix scale must be finite")
    r1, r2, r3 = normalize(c1), normalize(c2), normalize(c3)
    if iszero(sx)
        if iszero(sy)
            if iszero(sz)
                r1 = Vec3(one(sx),zero(sx),zero(sx))
                r2 = Vec3(zero(sx),one(sx),zero(sx))
                r3 = Vec3(zero(sx),zero(sx),one(sx))
            else
                r1, r2 = _perp_basis(r3)
            end
        elseif iszero(sz)
            r3, r1 = _perp_basis(r2)
        else
            r1 = normalize(cross(r2,r3))
        end
    elseif iszero(sy)
        if iszero(sz)
            r2, r3 = _perp_basis(r1)
        else
            r2 = normalize(cross(r3,r1))
        end
    elseif iszero(sz)
        r3 = normalize(cross(r1,r2))
    else
        # Unit columns keep the determinant sign finite across unequal scales.
        if dot(r1,cross(r2,r3)) < 0
            sx = -sx
            r1 = -r1
        end
    end
    z, o = zero(sx), one(sx)
    rotation = Mat4{typeof(sx)}((r1.x,r1.y,r1.z,z, r2.x,r2.y,r2.z,z,
                                r3.x,r3.y,r3.z,z, z,z,z,o))
    return position, _rotation_matrix_to_euler(rotation), Vec3(sx,sy,sz)
end

function _gltf_color3(v, label::String="color")
    c = _gltf_checked_number_tuple(v, 3, label)
    Color3(c[1], c[2], c[3])
end

function _gltf_camera(gltf, camera_idx::Int, name::String)
    camdef = _gltf_entry(_gltf_list(gltf, "cameras"), camera_idx, "cameras")
    what = "cameras[$camera_idx]"
    typ = _gltf_string(_gltf_required(camdef, "type", what), what, "type")
    cam = if typ == "perspective"
        p = _gltf_object(_gltf_required(camdef, "perspective", what), what, "perspective")
        far = haskey(p, "zfar") ?
              _gltf_checked_finite_number(p["zfar"], "camera zfar") : Inf
        PerspectiveCamera(fov=_gltf_checked_finite_number(_gltf_required(p, "yfov", "$what.perspective"),
                                                          "camera yfov"),
                          aspect=_gltf_checked_finite_number(
                              get(p, "aspectRatio", 1.0), "camera aspectRatio"),
                          near=_gltf_checked_finite_number(_gltf_required(p, "znear", "$what.perspective"),
                                                           "camera znear"),
                          far=far,
                          name=name)
    elseif typ == "orthographic"
        o = _gltf_object(_gltf_required(camdef, "orthographic", what), what, "orthographic")
        xmag = _gltf_checked_finite_number(_gltf_required(o, "xmag", "$what.orthographic"), "camera xmag")
        ymag = _gltf_checked_finite_number(_gltf_required(o, "ymag", "$what.orthographic"), "camera ymag")
        # xmag/ymag are HALF extents (spec: P[0][0] = 1/xmag, P[1][1] = 1/ymag).
        OrthographicCamera(left=-xmag, right=xmag,
                           bottom=-ymag, top=ymag,
                           near=_gltf_checked_finite_number(_gltf_required(o, "znear", "$what.orthographic"),
                                                            "camera znear"),
                           far=_gltf_checked_finite_number(_gltf_required(o, "zfar", "$what.orthographic"),
                                                           "camera zfar"),
                           name=name)
    else
        error("unsupported glTF camera type: $typ")
    end
    cam.ignore_parent_scale = true
    cam.rotation_driven = true
    return cam
end

function _gltf_punctual_lights(gltf)
    lights_ext = _gltf_get_optional_object(_gltf_get_object(gltf, "extensions", ""),
                                           "KHR_lights_punctual", "extensions")
    lights_ext === nothing && return Any[]
    return _gltf_get_array(lights_ext, "lights", "extensions.KHR_lights_punctual")
end

function _gltf_node_light(gltf, light_idx::Int, name::String)
    lights = _gltf_punctual_lights(gltf)
    what = "extensions.KHR_lights_punctual.lights[$light_idx]"
    ldef = _gltf_entry(lights, light_idx, "extensions.KHR_lights_punctual.lights")
    typ = _gltf_string(_gltf_required(ldef, "type", what), what, "type")
    color = _gltf_color3(get(ldef, "color", [1.0, 1.0, 1.0]), "light color")
    intensity = _gltf_checked_finite_number(get(ldef, "intensity", 1.0),
                                            "light intensity")
    light = if typ == "directional"
        DirectionalLight(color=color, intensity=intensity, name=name)
    elseif typ == "point"
        PointLight(color=color, intensity=intensity,
                   distance=_gltf_checked_finite_number(get(ldef, "range", 0.0),
                                                        "light range"),
                   name=name)
    elseif typ == "spot"
        spot = _gltf_get_object(ldef, "spot", what)
        outer = _gltf_checked_finite_number(get(spot, "outerConeAngle", pi/4),
                                            "spot outerConeAngle")
        inner = _gltf_checked_finite_number(get(spot, "innerConeAngle", 0.0),
                                            "spot innerConeAngle")
        penumbra = outer > 0 ? clamp(1.0 - inner / outer, 0.0, 1.0) : 0.0
        SpotLight(color=color, intensity=intensity,
                  distance=_gltf_checked_finite_number(get(ldef, "range", 0.0),
                                                       "light range"),
                  angle=outer, penumbra=penumbra,
                  name=name)
    else
        error("unsupported glTF punctual light type: $typ")
    end
    if light isa DirectionalLight || light isa SpotLight
        light.rotation_driven = true
    end
    return light
end

function _gltf_checked_node_index(raw, node_count::Int, label::String)
    return _gltf_checked_zero_based_index(raw, node_count, "$label node")
end

# A node's KHR_lights_punctual extension object when it names a light, else
# `nothing`.
function _gltf_node_lights_extension(node::AbstractDict, what)
    haskey(node, "extensions") || return nothing
    extensions = _gltf_object(node["extensions"], what, "extensions")
    haskey(extensions, "KHR_lights_punctual") || return nothing
    lights_ext = _gltf_object(extensions["KHR_lights_punctual"], _GLTFPath(what, _GLTFKey{:extensions}()),
                              "KHR_lights_punctual")
    return haskey(lights_ext, "light") ? lights_ext : nothing
end

# The `channels` array of animation `ai` (0-based), checked.
_gltf_animation_channel_list(animations::AbstractVector, ai::Int) =
    _gltf_get_array(_gltf_entry(animations, ai, "animations"), "channels",
                    _GLTFPath(_GLTFKey{:animations}(), ai))

function _gltf_animation_target_node(gltf, target)
    haskey(target, "node") || return nothing
    nodes = get(gltf, "nodes", Any[])
    index = _gltf_checked_node_index(target["node"], length(nodes), "animation target")
    haskey(nodes[index+1], "matrix") &&
        error("glTF animated node $index must not define matrix")
    return index
end

function _gltf_skin_node_sets(gltf)
    joint_nodes = Set{Int}()
    skin_root_nodes = Set{Int}()
    node_count = length(get(gltf, "nodes", Any[]))
    skins = _gltf_list(gltf, "skins")
    for skin_index in 0:(length(skins) - 1)
        skin = _gltf_entry(skins, skin_index, "skins")
        skin_joints = Set{Int}()
        for j in _gltf_get_array(skin, "joints", "skins[$skin_index]")
            idx = _gltf_checked_node_index(j, node_count, "skin joint")
            idx in skin_joints && error("glTF skin joints must be unique")
            push!(skin_joints, idx)
            push!(joint_nodes, idx)
        end
        if haskey(skin, "skeleton")
            push!(skin_root_nodes,
                  _gltf_checked_node_index(skin["skeleton"], node_count, "skin.skeleton"))
        end
    end
    return joint_nodes, skin_root_nodes
end

function _gltf_skin_tuples(geo::BufferGeometry, name::Symbol, nverts::Int;
                           indices::Bool=false, joint_count::Union{Nothing,Int}=nothing)
    has_attribute(geo, name) || error("glTF skinned mesh is missing $name")
    attr = get_attribute(geo, name)
    attr.item_size == 4 || error("glTF $name accessor must be VEC4")
    length(attr.data) == nverts * 4 || error("glTF $name count does not match POSITION")
    if indices
        joint_count === nothing &&
            error("glTF skin joint indices require a joint count")
        return [ntuple(k -> begin
                    idx = _gltf_checked_integer(attr.data[4i - 4 + k], "skin joint index")
                    0 <= idx < joint_count ||
                        error("glTF skin joint index $idx out of bounds for $joint_count joints")
                    idx + 1
                end, 4) for i in 1:nverts]
    end
    tuples = NTuple{4,Float64}[]
    sizehint!(tuples, nverts)
    for i in 1:nverts
        w = ntuple(k -> Float64(attr.data[4i - 4 + k]), 4)
        all(value -> isfinite(value) && value >= 0.0, w) ||
            error("glTF skin weights must be finite and non-negative")
        scale = maximum(w)
        if scale > 0.0
            scaled = ntuple(k -> w[k] / scale, 4)
            scaled_sum = sum(scaled)
            push!(tuples, ntuple(k -> scaled[k] / scaled_sum, 4))
        else
            # three.js GLTFLoader.js:3928 calls normalizeSkinWeights, which
            # binds an all-zero vertex to its first joint slot
            # (SkinnedMesh.js:274-280).
            push!(tuples, (1.0, 0.0, 0.0, 0.0))
        end
    end
    return tuples
end

function _gltf_inverse_bind_matrices(gltf, buffers, skin, joint_count::Int)
    haskey(skin, "inverseBindMatrices") || return fill(Mat4(),joint_count)
    accessor_index = _gltf_checked_zero_based_index(
        skin["inverseBindMatrices"], length(_gltf_list(gltf, "accessors")),
        "inverseBindMatrices accessor")
    _gltf_validate_attribute_format(
        gltf, accessor_index, "inverseBindMatrices", (5126,), ())
    _gltf_declared_count(gltf, accessor_index) >= joint_count ||
        error("glTF inverseBindMatrices count must be at least the joint count")
    data, _, _ = _gltf_accessor(gltf, buffers, accessor_index;
        name="inverseBindMatrices", types=("MAT4",))
    matrices = Vector{Mat4{Float64}}(undef,joint_count)
    for i in 1:joint_count
        matrix = Mat4{Float64}(ntuple(k -> data[(i-1)*16+k],16))
        iszero(matrix.e[4]) && iszero(matrix.e[8]) && iszero(matrix.e[12]) && matrix.e[16] == 1.0 ||
            error("glTF inverseBindMatrices must have affine fourth rows [0,0,0,1]")
        matrices[i] = matrix
    end
    return matrices
end

function _gltf_validate_attribute_shape(name::String, actual,
                                        count::Int, position_count::Int,
                                        valid_types::Tuple, expected_type=nothing)
    if !isempty(valid_types) && !(actual in valid_types)
        expected = expected_type === nothing ? join(valid_types, " or ") : expected_type
        error("glTF $name accessor must be $expected")
    end
    count == position_count ||
        error("glTF $name count does not match POSITION")
    return nothing
end

function _gltf_validate_attribute_format(gltf, accessor_index::Int,
                                         name::String,
                                         unnormalized_types::Tuple,
                                         normalized_types::Tuple)
    accessor = _gltf_entry(_gltf_list(gltf, "accessors"), accessor_index, "accessors")
    component_type = _gltf_checked_component_type(
        _gltf_required(accessor, "componentType", "accessors[$accessor_index]"),
        "$name accessor")
    normalized = _gltf_checked_bool(
        get(accessor, "normalized", false), "$name accessor normalized")
    valid = normalized ? component_type in normalized_types :
                         component_type in unnormalized_types
    valid || error("glTF $name accessor componentType/normalized combination is invalid")
    return nothing
end

function _gltf_validate_primitive_cardinality(mode::Int, count::Int,
                                              source::String, fail=error)
    valid = if mode == 0
        count > 0
    elseif mode == 1
        count > 0 && iseven(count)
    elseif mode in (2, 3)
        count >= 2
    elseif mode == 4
        count > 0 && count % 3 == 0
    else
        count >= 3
    end
    valid && return nothing

    topology = ("POINTS", "LINES", "LINE_LOOP", "LINE_STRIP",
                "TRIANGLES", "TRIANGLE_STRIP", "TRIANGLE_FAN")[mode + 1]
    requirement = count == 0 && mode in (0, 1, 4) ? "be non-zero" :
                  mode == 1 ? "be divisible by 2" :
                  mode in (2, 3) ? "be at least 2" :
                  mode == 4 ? "be divisible by 3" :
                  "be at least 3"
    fail("glTF $topology $source count must $requirement")
end

# ---- structure=:threejs: GLTFLoader r186 object names ----

# JavaScript `\s` (WhiteSpace and LineTerminator, ECMA-262 §22.2.2.9).
_gltf_js_whitespace(c::Char) =
    c in ('\t', '\n', '\v', '\f', '\r', ' ', '\u00a0', '\u1680', '\u2028', '\u2029',
          '\u202f', '\u205f', '\u3000', '\ufeff') || '\u2000' <= c <= '\u200a'

# PropertyBinding.sanitizeNodeName (PropertyBinding.js:185-189): whitespace
# becomes `_` and the reserved characters `[ ] . : /` are removed.
function _gltf_sanitize_node_name(name::AbstractString)
    io = IOBuffer()
    for c in name
        if _gltf_js_whitespace(c)
            write(io, '_')
        elseif !(c in ('[', ']', '.', ':', '/'))
            write(io, c)
        end
    end
    return String(take!(io))
end

# GLTFParser.createUniqueName keeps its counters in a plain object
# (GLTFLoader.js:2631, 3757-3773), so these Object.prototype names are already
# "in" it: `++` on the inherited value gives NaN and every use returns
# `<name>_NaN` (checked with Node on r186).
const _GLTF_JS_OBJECT_PROTOTYPE_KEYS = Set([
    "constructor", "__defineGetter__", "__defineSetter__", "hasOwnProperty",
    "__lookupGetter__", "__lookupSetter__", "isPrototypeOf", "propertyIsEnumerable",
    "toString", "valueOf", "__proto__", "toLocaleString"])

# A glTF `name` that GLTFLoader treats as present (a non-empty string; the
# glTF schema allows nothing else).
function _gltf_js_name(def, what::String)
    raw = get(def, "name", nothing)
    raw === nothing && return nothing
    raw isa AbstractString || error("glTF $what name must be a string")
    return isempty(raw) ? nothing : String(raw)
end

# The names GLTFLoader r186 gives the objects it creates. createUniqueName runs
# synchronously for the scenes (each scene's name, then its node trees
# depth-first: node name, mesh request, camera name, light name, then
# children, then the skin's joints), then for the animation target nodes and
# every camera (GLTFLoader.js parse, loadScene, loadNode, _loadNodeShallow,
# loadSkin, loadAnimation, loadCamera, _loadLight). Mesh primitive names are
# assigned afterwards, when each mesh's geometry and materials have loaded
# (loadMesh); they are taken here in the order the meshes are first requested,
# which is GLTFLoader's order when no mesh's dependencies finish after a later
# mesh's. A mesh, camera or light used by several nodes is cloned per node with
# `_instance_<k>` added to its name (_getNodeRef), k counting the uses.
function _gltf_threejs_names(gltf)
    nodes = get(gltf, "nodes", Any[])
    node_count = length(nodes)
    meshes = _gltf_list(gltf, "meshes")
    cameras = _gltf_list(gltf, "cameras")
    lights = _gltf_punctual_lights(gltf)
    used = Dict{String,Int}()
    function unique_name(raw::AbstractString)
        name = _gltf_sanitize_node_name(raw)
        name in _GLTF_JS_OBJECT_PROTOTYPE_KEYS && return name * "_NaN"
        if haskey(used, name)
            used[name] += 1
            return name * "_" * string(used[name])
        end
        used[name] = 0
        return name
    end
    node_light(nd, i) = begin
        kl = _gltf_node_lights_extension(nd, _GLTFPath(_GLTFKey{:nodes}(), i))
        kl === nothing && return nothing
        _gltf_checked_zero_based_index(kl["light"], length(lights), "node light")
    end
    # _markDefs / the lights extension's _markDefs count every node's uses.
    mesh_refs = Dict{Int,Int}()
    camera_refs = Dict{Int,Int}()
    light_refs = Dict{Int,Int}()
    for (slot, nd) in enumerate(nodes)
        haskey(nd, "mesh") && (m = _gltf_checked_zero_based_index(
            nd["mesh"], length(meshes), "node mesh"); mesh_refs[m] = get(mesh_refs, m, 0) + 1)
        haskey(nd, "camera") && (c = _gltf_checked_zero_based_index(
            nd["camera"], length(cameras), "node camera"); camera_refs[c] = get(camera_refs, c, 0) + 1)
        l = node_light(nd, slot - 1)
        l === nothing || (light_refs[l] = get(light_refs, l, 0) + 1)
    end
    node_name = fill("", node_count)
    node_named = falses(node_count)
    mesh_suffix = Dict{Int,String}()
    camera_suffix = Dict{Int,String}()
    light_suffix = Dict{Int,String}()
    camera_name = Dict{Int,String}()
    light_name = Dict{Int,String}()
    mesh_order = Int[]
    mesh_requested = falses(length(meshes))
    uses = Dict{Tuple{Symbol,Int},Int}()
    function instance_suffix(kind::Symbol, index::Int, refs)
        refs[index] > 1 || return ""
        k = get(uses, (kind, index), 0)
        uses[(kind, index)] = k + 1
        return "_instance_" * string(k)
    end
    function load_camera(c::Int)
        haskey(camera_name, c) && return
        name = _gltf_js_name(_gltf_entry(cameras, c, "cameras"), "camera")
        camera_name[c] = name === nothing ? "" : unique_name(name)
    end
    function load_light(l::Int)
        haskey(light_name, l) && return
        name = _gltf_js_name(_gltf_entry(lights, l, "extensions.KHR_lights_punctual.lights"),
                             "light")
        light_name[l] = unique_name(name === nothing ? "light_$l" : name)
    end
    shallow_done = falses(node_count)
    function shallow(i::Int)
        shallow_done[i + 1] && return
        shallow_done[i + 1] = true
        nd = nodes[i + 1]
        name = _gltf_js_name(nd, "node")
        if name !== nothing
            node_named[i + 1] = true
            node_name[i + 1] = unique_name(name)
        end
        if haskey(nd, "mesh")
            m = _gltf_checked_zero_based_index(nd["mesh"], length(meshes), "node mesh")
            mesh_requested[m + 1] || (mesh_requested[m + 1] = true; push!(mesh_order, m))
            mesh_suffix[i] = instance_suffix(:mesh, m, mesh_refs)
        end
        if haskey(nd, "camera")
            c = _gltf_checked_zero_based_index(nd["camera"], length(cameras), "node camera")
            load_camera(c)
            camera_suffix[i] = instance_suffix(:camera, c, camera_refs)
        end
        l = node_light(nd, i)
        if l !== nothing
            load_light(l)
            light_suffix[i] = instance_suffix(:light, l, light_refs)
        end
    end
    skin_done = Set{Int}()
    skins = _gltf_list(gltf, "skins")
    node_done = falses(node_count)
    # Iterative depth-first walk in loadNode's order, so a deep hierarchy does
    # not grow the stack.
    function load_node(root::Int)
        stack = [root]
        while !isempty(stack)
            item = pop!(stack)
            if item < 0
                # A node's skin: its joints are requested after the node's
                # whole child subtree (loadNode requests children first).
                s = -1 - item
                s in skin_done && continue
                push!(skin_done, s)
                for j in _gltf_array(_gltf_required(_gltf_entry(skins, s, "skins"), "joints",
                                                    "skins[$s]"), "skins[$s]", "joints")
                    shallow(_gltf_checked_node_index(j, node_count, "skin joint"))
                end
                continue
            end
            node_done[item + 1] && continue
            node_done[item + 1] = true
            shallow(item)
            nd = nodes[item + 1]
            haskey(nd, "skin") && push!(stack, -1 - _gltf_checked_zero_based_index(
                nd["skin"], length(skins), "skin"))
            for c in Iterators.reverse(get(nd, "children", Any[]))
                push!(stack, _gltf_checked_node_index(c, node_count, "child"))
            end
        end
    end
    scenes = get(gltf, "scenes", Any[])
    scene_names = String[]
    for sd in scenes
        name = _gltf_js_name(sd, "scene")
        push!(scene_names, name === nothing ? "" : unique_name(name))
        for n in get(sd, "nodes", Any[])
            load_node(_gltf_checked_node_index(n, node_count, "scene root"))
        end
    end
    animations = _gltf_list(gltf, "animations")
    for ai in 0:(length(animations) - 1)
        channels = _gltf_animation_channel_list(animations, ai)
        for ci in 0:(length(channels) - 1)
            ch = _gltf_entry(channels, ci, _GLTFPath(_GLTFPath(_GLTFKey{:animations}(), ai), _GLTFKey{:channels}()))
            target = get(ch, "target", nothing)
            target isa AbstractDict && haskey(target, "node") || continue
            load_node(_gltf_checked_node_index(target["node"], node_count, "animation target"))
        end
    end
    for c in 0:(length(cameras) - 1)
        load_camera(c)
    end
    mesh_names = Dict{Int,Vector{String}}()
    for m in mesh_order
        md = _gltf_entry(meshes, m, "meshes")
        name = _gltf_js_name(md, "mesh")
        base = name === nothing ? "mesh_$m" : name
        mesh_names[m] = [unique_name(base)
                         for _ in _gltf_array(_gltf_required(md, "primitives", "meshes[$m]"),
                                              "meshes[$m]", "primitives")]
    end
    return (; scene_names, node_name, node_named, camera_name, light_name, mesh_names,
            mesh_suffix, camera_suffix, light_suffix)
end

# Build a `Scene` from a parsed glTF document and its decoded buffers. Shared by
# `load_gltf` (text/embedded buffers) and `load_glb` (binary container, where
# the BIN chunk is supplied as buffer 0). `buffers` must already contain the raw
# bytes for every buffer referenced by the document.
function _gltf_build_scene(gltf, buffers; return_nodes::Bool=false, dir::String="",
                           custom_attributes::Bool=false,
                           missing::Union{Nothing,_MissingTextures}=nothing,
                           structure::Symbol=:diff3d,
                           node_primitives::Union{Nothing,Dict{Int,Vector{AbstractObject3D}}}=nothing)
    _gltf_check_required_extensions(gltf)
    threejs = _gltf_check_structure(structure) === :threejs
    scene = Scene()
    node_count = length(get(gltf, "nodes", Any[]))
    node_objects = Dict{Int, AbstractObject3D}()
    joint_nodes, skin_root_nodes = _gltf_skin_node_sets(gltf)
    three_names = threejs ? _gltf_threejs_names(gltf) : nothing
    # structure=:threejs: the camera and light objects of a node that GLTFLoader
    # makes a Group or Bone holding them (_loadNodeShallow), added after its mesh.
    node_attachments = Dict{Int, Vector{AbstractObject3D}}()
    morph_animated_nodes = Set{Int}()
    animations = _gltf_list(gltf, "animations")
    for ai in 0:(length(animations) - 1)
        channels = _gltf_animation_channel_list(animations, ai)
        for ci in 0:(length(channels) - 1)
            channels_path = _GLTFPath(_GLTFPath(_GLTFKey{:animations}(), ai), _GLTFKey{:channels}())
            ch = _gltf_entry(channels, ci, channels_path)
            target = _gltf_get_object(ch, "target", _GLTFPath(channels_path, ci))
            target_node = _gltf_animation_target_node(gltf, target)
            get(target, "path", "") == "weights" && target_node !== nothing &&
                push!(morph_animated_nodes, target_node)
        end
    end
    texture_cache = Dict{Any, Texture}()
    material_cache = Dict{Any, AbstractMaterial}()
    quantized = _gltf_declares_extension(gltf, "KHR_mesh_quantization")

    function _gltf_cached_material(mi, vertex_colors::Bool)
        material_key = mi === nothing ? (nothing, vertex_colors) :
            (_gltf_checked_index(mi, length(_gltf_list(gltf, "materials")), "material"), vertex_colors)
        if haskey(material_cache, material_key)
            return material_cache[material_key]
        end
        mat = _gltf_material(gltf, buffers, dir, mi; texture_cache=texture_cache, missing=missing)
        vertex_colors && (mat = _gltf_enable_vertex_colors(mat))
        mat = _gltf_named_material(mat, gltf, mi)
        material_cache[material_key] = mat
        return mat
    end

    # `extras` holds application data of any JSON type; like GLTFLoader.js:2488
    # only an object's array-valued `targetNames` names the targets.
    function _gltf_target_names(mesh_def, what)
        extras = get(mesh_def, "extras", nothing)
        extras isa AbstractDict || return String[]
        names = get(extras, "targetNames", nothing)
        names isa AbstractVector || return String[]
        return [_gltf_string(names[i], _GLTFPath(_GLTFPath(what, _GLTFKey{:extras}()), _GLTFKey{:targetNames}()), i - 1)
                for i in eachindex(names)]
    end

    function _gltf_instanced_draw_mode(obj)
        obj isa Mesh && return :triangles
        obj isa PointsObject && return :points
        obj isa LineSegments && return :lines
        obj isa LineLoop && return :line_loop
        obj isa LineObject && return :line_strip
        error("EXT_mesh_gpu_instancing only supports mesh, point, and line primitives")
    end

    function _gltf_bake_static_morphs!(geo::BufferGeometry,
                                       morph_weights::Vector{Float64})
        isempty(morph_weights) && return geo
        for (ti, weight) in enumerate(morph_weights)
            weight == 0.0 && continue
            pos_name = _morph_position_symbol(ti)
            if has_attribute(geo, pos_name)
                attr = get_attribute(geo, pos_name)
                attr.item_size == 3 && length(attr.data) == length(geo.positions) ||
                    error("glTF morph target POSITION count does not match primitive positions")
                @inbounds for i in eachindex(geo.positions)
                    geo.positions[i] += weight * attr.data[i]
                end
            end
            nrm_name = _morph_normal_symbol(ti)
            if !isempty(geo.normals) && has_attribute(geo, nrm_name)
                attr = get_attribute(geo, nrm_name)
                attr.item_size == 3 && length(attr.data) == length(geo.normals) ||
                    error("glTF morph target NORMAL count does not match primitive normals")
                @inbounds for i in eachindex(geo.normals)
                    geo.normals[i] += weight * attr.data[i]
                end
            end
        end
        return geo
    end

    function build_primitive(prim, skin_idx=nothing, morph_weights=Float64[],
                             morph_names=String[]; preserve_nontriangle_morphs::Bool=false,
                             what::String="mesh primitive")
        mode = _gltf_checked_integer(get(prim, "mode", 4), "primitive mode")
        0 <= mode <= 6 || error("unsupported glTF primitive mode $mode")
        skin_idx === nothing || mode in (4, 5, 6) ||
            error("glTF primitive mode $mode cannot be loaded as SkinnedMesh")
        attrs = _gltf_object(_gltf_required(prim, "attributes", what), what, "attributes")
        # glTF 2.0 3.7.2.1: a primitive without POSITION has nothing to draw,
        # and client implementations SHOULD skip it (the caller does).
        haskey(attrs, "POSITION") || return nothing
        position_accessor = _gltf_checked_accessor_index(gltf, attrs["POSITION"],
                                                         "POSITION")
        _gltf_validate_attribute_format(
            gltf, position_accessor, "POSITION",
            _gltf_attribute_types(quantized, :position)...)
        targets = _gltf_get_array(prim, "targets", what)
        _gltf_check_implicit_position_counts(gltf, position_accessor, attrs, targets,
                                             custom_attributes)
        # The mode constrains the vertex count for non-indexed primitives
        # and the index count for indexed ones.
        pos, _, nverts = _gltf_accessor(gltf, buffers, position_accessor;
            name="POSITION", types=("VEC3",),
            primitive_mode=haskey(prim, "indices") ? nothing : mode)
        normals = Float64[]
        if haskey(attrs, "NORMAL")
            normal_accessor = _gltf_checked_accessor_index(gltf, attrs["NORMAL"],
                                                           "NORMAL")
            _gltf_validate_attribute_format(
                gltf, normal_accessor, "NORMAL",
                _gltf_attribute_types(quantized, :normal)...)
            normals, _, _ = _gltf_accessor(gltf, buffers, normal_accessor;
                name="NORMAL", types=("VEC3",), position_count=nverts)
        end
        uvs = Float64[]
        if haskey(attrs, "TEXCOORD_0")
            uv_accessor = _gltf_checked_accessor_index(gltf, attrs["TEXCOORD_0"],
                                                       "TEXCOORD_0")
            _gltf_validate_attribute_format(
                gltf, uv_accessor, "TEXCOORD_0",
                _gltf_attribute_types(quantized, :texcoord)...)
            uvs, _, _ = _gltf_accessor(gltf, buffers, uv_accessor;
                name="TEXCOORD_0", types=("VEC2",), position_count=nverts)
        end
        if haskey(prim, "indices")
            indices_accessor = _gltf_checked_zero_based_index(
                prim["indices"], length(_gltf_list(gltf, "accessors")), "primitive indices accessor")
            indices = _gltf_primitive_indices(gltf, buffers, indices_accessor, nverts; mode)
        else
            indices = collect(1:nverts)
        end
        tri_indices = mode == 5 || mode == 6 ? _gltf_triangulate_indices(indices, mode) : indices
        geo_indices = mode in (0, 1, 2, 3) ? Int[] : tri_indices
        geo = BufferGeometry(pos, normals, uvs, geo_indices, nverts,
                             mode in (0, 1, 2, 3) ? 0 : length(geo_indices) ÷ 3)
        for (gltf_name, local_name, types) in (
            ("TEXCOORD_1", :uv2, ("VEC2",)),
            ("COLOR_0", :color, ("VEC3", "VEC4")),
            ("TANGENT", :tangent, ("VEC4",)),
            ("JOINTS_0", :skinIndex, ("VEC4",)),
            ("WEIGHTS_0", :skinWeight, ("VEC4",)),
        )
            haskey(attrs, gltf_name) || continue
            attr_accessor = _gltf_checked_zero_based_index(
                attrs[gltf_name], length(_gltf_list(gltf, "accessors")), "$gltf_name accessor")
            unnormalized_types, normalized_types =
                gltf_name == "TEXCOORD_1" ? _gltf_attribute_types(quantized, :texcoord) :
                gltf_name == "TANGENT" ? _gltf_attribute_types(quantized, :tangent) :
                gltf_name in ("COLOR_0", "WEIGHTS_0") ? ((5126,), (5121, 5123)) :
                ((5121, 5123), ())
            _gltf_validate_attribute_format(
                gltf, attr_accessor, gltf_name,
                unnormalized_types, normalized_types)
            data, item_size, _ = _gltf_accessor(gltf, buffers, attr_accessor;
                name=gltf_name, types, position_count=nverts)
            set_attribute!(geo, local_name, data, item_size)
        end
        # Texture coordinate sets after TEXCOORD_1. GLTFLoader keeps every
        # attribute, named by ATTRIBUTES or lower-cased (GLTFLoader.js:2277-2288,
        # addPrimitiveAttributes): uv2, uv3, texcoord_4, ... Diff3D names the
        # n-th set :uvn (geo.uvs, :uv2, ...), as the FBX loader does, so
        # TEXCOORD_k is :uv<k+1>; save_gltf writes it back as TEXCOORD_k.
        for gltf_name in sort!([String(k) for k in keys(attrs)])
            m = match(r"^TEXCOORD_(0|[1-9][0-9]{0,8})$", gltf_name)
            m === nothing && continue
            set_index = parse(Int, m.captures[1])
            set_index <= 1 && continue
            local_name = Symbol("uv", set_index + 1)
            attr_accessor = _gltf_checked_zero_based_index(
                attrs[gltf_name], length(_gltf_list(gltf, "accessors")), "$gltf_name accessor")
            _gltf_validate_attribute_format(
                gltf, attr_accessor, gltf_name, _gltf_attribute_types(quantized, :texcoord)...)
            data, item_size, _ = _gltf_accessor(gltf, buffers, attr_accessor;
                name=gltf_name, types=("VEC2",), position_count=nverts)
            set_attribute!(geo, local_name, data, item_size)
        end
        if custom_attributes
            # Application-specific attributes (glTF 2.0 §3.7.2.1) start with
            # `_`; GLTFLoader.js:4871 stores them under the lower-cased name.
            for gltf_name in sort!([String(k) for k in keys(attrs)])
                startswith(gltf_name, "_") || continue
                attr_accessor = _gltf_checked_accessor_index(gltf, attrs[gltf_name], gltf_name)
                data, item_size, _ = _gltf_accessor(gltf, buffers, attr_accessor;
                    name=gltf_name, position_count=nverts)
                set_attribute!(geo, Symbol(lowercase(gltf_name)), data, item_size)
            end
        end
        for ti in eachindex(targets)
            target = targets[ti]
            target isa AbstractDict ||
                _gltf_type_error(_GLTFPath(what, _GLTFKey{:targets}()), ti - 1, "a JSON object")
            for (gltf_name, local_kind) in (
                ("POSITION", :position),
                ("NORMAL", :normal),
                ("TANGENT", :tangent),
            )
                haskey(target, gltf_name) || continue
                target_accessor = _gltf_checked_accessor_index(
                    gltf, target[gltf_name], "morph target $gltf_name")
                _gltf_validate_attribute_format(
                    gltf, target_accessor, "morph target $gltf_name",
                    _gltf_attribute_types(
                        quantized, gltf_name == "POSITION" ? :morph_position : :morph)...)
                data, item_size, _ = _gltf_accessor(gltf, buffers, target_accessor;
                    name="morph target $gltf_name", types=("VEC3",), position_count=nverts)
                local_name = local_kind === :position ? _morph_position_symbol(ti) :
                             local_kind === :normal ? _morph_normal_symbol(ti) :
                             _morph_tangent_symbol(ti)
                set_attribute!(geo, local_name, data, item_size)
            end
        end
        if mode in (0, 1, 2, 3)
            geo = _gltf_expand_nontriangle_geometry(geo, indices)
            preserve_nontriangle_morphs || _gltf_bake_static_morphs!(geo, morph_weights)
        elseif isempty(normals)
            # glTF 2.0 §3.7.2.1: a primitive without NORMAL is rendered with
            # flat normals; three.js GLTFLoader.js:3559 sets
            # material.flatShading. Every triangle gets its own corners and its
            # face normal, so all renderers and the browser export shade it flat.
            geo = _gltf_flat_triangle_geometry(geo, tri_indices)
        end
        mat = _gltf_cached_material(get(prim, "material", nothing), has_attribute(geo, :color))
        nontriangle_weights = preserve_nontriangle_morphs ? morph_weights : Float64[]
        nontriangle_names = preserve_nontriangle_morphs ? morph_names : String[]
        mode == 0 && return PointsObject(geo, _gltf_points_material(mat);
                                         morph_target_influences=nontriangle_weights,
                                         morph_target_names=nontriangle_names)
        mode == 1 && return LineSegments(geo, _gltf_line_material(mat);
                                         morph_target_influences=nontriangle_weights,
                                         morph_target_names=nontriangle_names)
        mode == 2 && return LineLoop(geo, _gltf_line_material(mat);
                                     morph_target_influences=nontriangle_weights,
                                     morph_target_names=nontriangle_names)
        mode == 3 && return LineObject(geo, _gltf_line_material(mat);
                                       morph_target_influences=nontriangle_weights,
                                       morph_target_names=nontriangle_names)
        if skin_idx === nothing
            return Mesh(geo, mat; morph_target_influences=morph_weights,
                        morph_target_names=morph_names)
        end
        skins = _gltf_list(gltf, "skins")
        skin_index = _gltf_checked_zero_based_index(skin_idx, length(skins), "skin")
        skin = _gltf_entry(skins, skin_index, "skins")
        bones = Bone[]
        for j in _gltf_array(_gltf_required(skin, "joints", "skins[$skin_index]"),
                             "skins[$skin_index]", "joints")
            joint_idx = _gltf_checked_node_index(j, node_count, "skin joint")
            bone = node_objects[joint_idx]
            bone isa Bone || error("glTF skin joint node was not loaded as a Bone")
            push!(bones, bone)
        end
        inv = _gltf_inverse_bind_matrices(gltf, buffers, skin, length(bones))
        skeleton = Skeleton(bones, inv)
        skin_indices = _gltf_skin_tuples(geo, :skinIndex, geo.n_vertices;
                                         indices=true, joint_count=length(bones))
        skin_weights = _gltf_skin_tuples(geo, :skinWeight, geo.n_vertices)
        sm = SkinnedMesh(geo, mat, skeleton, skin_indices, skin_weights;
                         morph_target_influences=morph_weights,
                         morph_target_names=morph_names)
        return sm
    end

    function create_node_object!(node_idx)
        node = gltf["nodes"][node_idx + 1]
        pos, rot, scl = _gltf_node_pose(node)
        node_name = haskey(node, "name") ?
            _gltf_string(node["name"], _GLTFPath(_GLTFKey{:nodes}(), node_idx), "name") : "node_$node_idx"
        lights_ext = _gltf_node_lights_extension(node, _GLTFPath(_GLTFKey{:nodes}(), node_idx))
        obj = if haskey(node, "camera")
            camera_idx = _gltf_checked_zero_based_index(
                node["camera"], length(_gltf_list(gltf, "cameras")), "node camera")
            _gltf_camera(gltf, camera_idx, node_name)
        elseif lights_ext !== nothing
            light_idx = _gltf_checked_zero_based_index(
                lights_ext["light"], length(_gltf_punctual_lights(gltf)), "node light")
            _gltf_node_light(gltf, light_idx, node_name)
        elseif node_idx in joint_nodes
            Bone(name=node_name)
        else
            Group()
        end
        obj.position = pos
        obj.rotation = rot
        obj.scale = scl
        obj.name = node_name
        if obj isa AbstractCamera || obj isa DirectionalLight || obj isa SpotLight
            local_rotation = quat_to_mat4(quat_from_euler(rot.x,rot.y,rot.z;order=rot.order))
            obj.target = pos + normalize(mat4_transform_direction(local_rotation,Vec3(0.0,0.0,-1.0)))
            if obj isa AbstractCamera
                obj.up = normalize(mat4_transform_direction(local_rotation,Vec3(0.0,1.0,0.0)))
            end
        end
        # assignExtrasToUserData (GLTFLoader.js:2360-2376, called for nodes at
        # :4433): object-valued node extras are merged into the user data.
        extras = get(node, "extras", nothing)
        extras isa AbstractDict && !isempty(extras) && merge!(object_user_data(obj), extras)
        node_objects[node_idx] = obj
    end

    # Aim a camera or a directional/spot light by its local rotation, as
    # create_node_object! does.
    function aim_by_rotation!(obj, pos, rot)
        local_rotation = quat_to_mat4(quat_from_euler(rot.x, rot.y, rot.z; order=rot.order))
        obj.target = pos + normalize(mat4_transform_direction(local_rotation, Vec3(0.0, 0.0, -1.0)))
        if obj isa AbstractCamera
            obj.up = normalize(mat4_transform_direction(local_rotation, Vec3(0.0, 1.0, 0.0)))
        end
        return obj
    end

    # GLTFLoader _loadNodeShallow (GLTFLoader.js:4339-4488): a skin joint is a
    # Bone holding the node's objects; a node with several of mesh, camera and
    # light is a Group holding them; a node with one is that object; a node
    # with none is an Object3D. A mesh-only node gets an Object3D placeholder
    # here that add_node! replaces by the mesh object once it is built. A
    # camera or light held by a Bone or Group keeps an identity transform.
    function create_threejs_node_object!(node_idx)
        node = gltf["nodes"][node_idx + 1]
        pos, rot, scl = _gltf_node_pose(node)
        names = three_names
        camera = nothing
        if haskey(node, "camera")
            camera_idx = _gltf_checked_zero_based_index(
                node["camera"], length(_gltf_list(gltf, "cameras")), "node camera")
            camera = _gltf_camera(gltf, camera_idx, get(names.camera_name, camera_idx, "") *
                                                    get(names.camera_suffix, node_idx, ""))
        end
        light = nothing
        lights_ext = _gltf_node_lights_extension(node, _GLTFPath(_GLTFKey{:nodes}(), node_idx))
        if lights_ext !== nothing
            light_idx = _gltf_checked_zero_based_index(
                lights_ext["light"], length(_gltf_punctual_lights(gltf)), "node light")
            # A node GLTFLoader never loads (in no scene, not a joint or an
            # animation target) has no name of its own.
            light = _gltf_node_light(gltf, light_idx, get(names.light_name, light_idx, "") *
                                                      get(names.light_suffix, node_idx, ""))
        end
        held = AbstractObject3D[]
        camera === nothing || push!(held, camera)
        light === nothing || push!(held, light)
        count = length(held) + (haskey(node, "mesh") ? 1 : 0)
        obj = if node_idx in joint_nodes
            Bone(name="")
        elseif count > 1
            Group(name="")
        elseif count == 1 && !isempty(held)
            only(held)
        else
            Object3D(name="")
        end
        if any(x -> x === obj, held)
            empty!(held)
        else
            for attached in held
                attached.position = Vec3()
                attached.rotation = Euler()
                attached.scale = Vec3(1.0, 1.0, 1.0)
                attached isa Union{AbstractCamera, DirectionalLight, SpotLight} &&
                    aim_by_rotation!(attached, Vec3(), Euler())
            end
            isempty(held) || (node_attachments[node_idx] = held)
        end
        obj.position = pos
        obj.rotation = rot
        obj.scale = scl
        names.node_named[node_idx + 1] && (obj.name = names.node_name[node_idx + 1])
        obj isa Union{AbstractCamera, DirectionalLight, SpotLight} && aim_by_rotation!(obj, pos, rot)
        extras = get(node, "extras", nothing)
        extras isa AbstractDict && !isempty(extras) && merge!(object_user_data(obj), extras)
        node_objects[node_idx] = obj
    end

    for node_idx in 0:(length(get(gltf, "nodes", Any[])) - 1)
        threejs ? create_threejs_node_object!(node_idx) : create_node_object!(node_idx)
    end
    # GLTFLoader.js:4309-4329: a node whose extras hold `pivot` (the
    # GLTFExporter pivot container) with children gets that pivot back, its
    # position less the pivot, and its first child's position zeroed.
    for node_idx in 0:(length(get(gltf, "nodes", Any[])) - 1)
        node = gltf["nodes"][node_idx + 1]
        extras = get(node, "extras", nothing)
        extras isa AbstractDict && haskey(extras, "pivot") || continue
        kids = get(node, "children", Any[])
        kids isa AbstractVector && !isempty(kids) || continue
        pivot = Vec3(_gltf_checked_number_tuple(extras["pivot"], 3, "node extras pivot")...)
        container = node_objects[node_idx]
        container isa Union{AbstractCamera, DirectionalLight, SpotLight} &&
            error("glTF node pivot on a camera or light node is not supported")
        container.pivot = pivot
        container.position = container.position - pivot
        delete!(object_user_data(container), "pivot")
        first_child = node_objects[_gltf_checked_node_index(
            kids[1], length(gltf["nodes"]), "child")]
        offset = first_child.position
        first_child.position = Vec3()
        first_child isa Union{AbstractCamera, DirectionalLight, SpotLight} &&
            (first_child.target = first_child.target - offset)
    end

    scene_linked_nodes = Set{Int}()

    # structure=:threejs: name the primitives built for a mesh node as loadMesh
    # does, make the mesh object (the one primitive itself, or the Group of
    # several, GLTFLoader.js:3958-4011), and either put it in the node's Bone
    # or Group or make it the node: the mesh then takes the node's transform,
    # pivot, user data and (when the node is named) name, and replaces the
    # placeholder in `node_objects`, so animation tracks target it.
    function place_threejs_mesh!(obj, node_idx, mesh_idx, prim_parent, prim_slots,
                                 primitive_count)
        mesh_names = three_names.mesh_names[mesh_idx]
        suffix = three_names.mesh_suffix[node_idx]
        prims = copy(get_children(prim_parent))
        for (prim, slot) in zip(prims, prim_slots)
            prim.name = mesh_names[slot]
        end
        node_primitives === nothing || (node_primitives[node_idx] = prims)
        mesh_object = if primitive_count == 1
            isempty(prims) && return obj
            remove!(prim_parent, only(prims))
            only(prims)
        else
            prim_parent
        end
        mesh_object.name *= suffix
        obj isa Object3D || (add!(obj, mesh_object); return obj)
        mesh_object.position = obj.position
        mesh_object.rotation = obj.rotation
        mesh_object.scale = obj.scale
        three_names.node_named[node_idx + 1] && (mesh_object.name = obj.name)
        state = _object3d_state(obj)
        if state !== nothing
            user_data = @atomic state.user_data
            user_data === nothing || merge!(object_user_data(mesh_object), user_data)
            state.pivot === nothing || (mesh_object.pivot = state.pivot)
        end
        node_objects[node_idx] = mesh_object
        return mesh_object
    end

    function add_node!(parent, node_idx)
        push!(scene_linked_nodes, node_idx)
        node = gltf["nodes"][node_idx + 1]
        obj = node_objects[node_idx]
        # structure=:threejs adds the node once its mesh object is known.
        threejs || add!(parent, obj)
        instance_matrices = _gltf_instance_matrices(gltf, buffers, node, _GLTFPath(_GLTFKey{:nodes}(), node_idx))
        instance_colors = instance_matrices === nothing ? nothing :
            _gltf_instance_colors(gltf, buffers, node, length(instance_matrices),
                                  _GLTFPath(_GLTFKey{:nodes}(), node_idx))
        instance_matrices !== nothing && !haskey(node, "mesh") &&
            error("EXT_mesh_gpu_instancing can only be used on glTF mesh nodes")
        if haskey(node, "mesh")
            instance_matrices !== nothing && haskey(node, "skin") &&
                error("EXT_mesh_gpu_instancing with skinned meshes is not supported")
            meshes = _gltf_list(gltf, "meshes")
            mesh_idx = _gltf_checked_zero_based_index(node["mesh"], length(meshes), "node mesh")
            mesh_def = _gltf_entry(meshes, mesh_idx, "meshes")
            # glTF 2.0 mesh.weights defaults to zero for every morph target.
            # three.js sizes morphTargetInfluences to the target count, writes
            # mesh.weights over it element by element (GLTFLoader.js:2474-2486),
            # then writes node.weights over that (GLTFLoader.js:4228-4238).
            primitives = _gltf_array(_gltf_required(mesh_def, "primitives", "meshes[$mesh_idx]"),
                                     "meshes[$mesh_idx]", "primitives")
            target_count = 0
            for prim_index in 0:(length(primitives) - 1)
                prim_path = _GLTFPath(_GLTFPath(_GLTFPath(_GLTFKey{:meshes}(), mesh_idx), _GLTFKey{:primitives}()), prim_index)
                prim = _gltf_entry(primitives, prim_index, prim_path.parent)
                target_count = max(target_count, length(_gltf_get_array(prim, "targets", prim_path)))
            end
            mesh_weights = haskey(mesh_def, "weights") ?
                _gltf_checked_number_vector(mesh_def["weights"], "morph weights") : Float64[]
            node_weights = haskey(node, "weights") ?
                _gltf_checked_number_vector(node["weights"], "morph weights") : Float64[]
            morph_weights = zeros(max(target_count, length(mesh_weights), length(node_weights)))
            copyto!(morph_weights, mesh_weights)
            copyto!(morph_weights, node_weights)
            morph_names = _gltf_target_names(mesh_def, _GLTFPath(_GLTFKey{:meshes}(), mesh_idx))
            # structure=:threejs collects the primitives in GLTFLoader's mesh
            # Group (loadMesh) and records their primitive slots.
            prim_parent = threejs ? Group(name="") : obj
            prim_slots = Int[]
            for (prim_slot, prim) in enumerate(primitives)
                if instance_matrices !== nothing
                    (isempty(get(prim, "targets", Any[])) && isempty(morph_weights)) ||
                        error("EXT_mesh_gpu_instancing with morph targets is not supported")
                end
                mesh_obj = build_primitive(
                    prim, get(node, "skin", nothing), morph_weights, morph_names;
                    preserve_nontriangle_morphs=(node_idx in morph_animated_nodes),
                    what="meshes[$mesh_idx].primitives[$(prim_slot - 1)]")
                # A primitive without POSITION is skipped (build_primitive).
                mesh_obj === nothing && continue
                push!(prim_slots, prim_slot)
                if instance_matrices === nothing
                    add!(prim_parent, mesh_obj)
                else
                    draw_mode = _gltf_instanced_draw_mode(mesh_obj)
                    prim_matrices = prim_slot == 1 ? instance_matrices :
                                    copy(instance_matrices)
                    inst = InstancedMesh(mesh_obj.geometry, mesh_obj.material,
                                         prim_matrices;
                                         name=mesh_obj.name,
                                         cast_shadow=object_casts_shadow(mesh_obj),
                                         receive_shadow=object_receives_shadow(mesh_obj),
                                         draw_mode=draw_mode)
                    if instance_colors !== nothing
                        for (instance, color) in enumerate(instance_colors)
                            set_instance_color!(inst, instance, color)
                        end
                    end
                    add!(prim_parent, inst)
                end
            end
            threejs && (obj = place_threejs_mesh!(obj, node_idx, mesh_idx, prim_parent,
                                                  prim_slots, length(primitives)))
        end
        if threejs
            for attached in get(node_attachments, node_idx, AbstractObject3D[])
                add!(obj, attached)
            end
            add!(parent, obj)
        end
        for child in get(node, "children", Any[])
            child_idx = _gltf_checked_node_index(child, node_count, "child")
            add_node!(obj, child_idx)
        end
    end

    function link_node_hierarchy!(node_idx)
        node = gltf["nodes"][node_idx + 1]
        obj = node_objects[node_idx]
        for attached in get(node_attachments, node_idx, AbstractObject3D[])
            add!(obj, attached)
        end
        for child in get(node, "children", Any[])
            child_idx = _gltf_checked_node_index(child, node_count, "child")
            child_obj = node_objects[child_idx]
            add!(obj, child_obj)
            link_node_hierarchy!(child_idx)
        end
    end

    scenes = get(gltf, "scenes", Any[])
    scenes isa AbstractVector || error("glTF scenes must be an array")
    if isempty(scenes)
        haskey(gltf, "scene") &&
            _gltf_checked_zero_based_index(gltf["scene"], 0, "scene")
    else
        scene_idx = _gltf_checked_zero_based_index(
            get(gltf, "scene", 0.0), length(scenes), "scene")
        scene_def = scenes[scene_idx + 1]
        scene_def isa AbstractDict || error("glTF scene must be an object")
        roots = get(scene_def, "nodes", Any[])
        roots isa AbstractVector || error("glTF scene nodes must be an array")
        # GLTFLoader returns each glTF scene as a Group named after it
        # (loadScene, GLTFLoader.js:4493-4505).
        root = threejs ? Group(name=three_names.scene_names[scene_idx + 1]) : scene
        threejs && add!(scene, root)
        for n in roots
            add_node!(root, _gltf_checked_node_index(
                n, node_count, "scene root"))
        end
    end
    for root_idx in skin_root_nodes
        root_idx in scene_linked_nodes || link_node_hierarchy!(root_idx)
    end
    return return_nodes ? (scene, node_objects) : scene
end

function _gltf_track_values(data::Vector{Float64}, ncomp::Int, count::Int, path::String)
    if path == "rotation"
        ncomp == 4 || error("glTF rotation animation accessor must be VEC4")
        # Kept as decoded, as GLTFLoader does (_createAnimationTracks): the
        # mixer then interpolates the same quaternions as three.js
        # AnimationMixer, and the object rotation is the normalized result.
        return [Quaternion(data[4i-3], data[4i-2], data[4i-1], data[4i]) for i in 1:count]
    elseif path == "translation" || path == "scale"
        ncomp == 3 || error("glTF $path animation accessor must be VEC3")
        return [Vec3(data[3i-2], data[3i-1], data[3i]) for i in 1:count]
    else
        return nothing
    end
end

function _gltf_weight_values(data::Vector{Float64}, ncomp::Int, key_count::Int)
    ncomp == 1 || error("glTF weights animation accessor must be SCALAR")
    # The SCALAR output holds key_count * n_targets values; derive the
    # per-keyframe target count from the data length.
    targets = key_count > 0 ? length(data) ÷ key_count : 0
    (targets >= 1 && length(data) == key_count * targets) ||
        error("glTF weights animation input/output keyframe counts differ")
    return [collect(@view data[(i - 1) * targets + 1:i * targets]) for i in 1:key_count]
end

function _gltf_cubic_weight_values(data::Vector{Float64}, ncomp::Int, key_count::Int)
    ncomp == 1 || error("glTF CUBICSPLINE weights animation accessor must be SCALAR")
    # Per keyframe the layout is: in-tangents for all targets, then values,
    # then out-tangents. Derive the target count from the data length.
    targets = key_count > 0 ? length(data) ÷ (3 * key_count) : 0
    (targets >= 1 && length(data) == key_count * 3 * targets) ||
        error("glTF CUBICSPLINE weights output count must be 3x input count")
    ins = Vector{Float64}[]
    vals = Vector{Float64}[]
    outs = Vector{Float64}[]
    sizehint!(ins, key_count); sizehint!(vals, key_count); sizehint!(outs, key_count)
    for i in 1:key_count
        base = (i - 1) * 3 * targets
        push!(ins, collect(@view data[base + 1:base + targets]))
        push!(vals, collect(@view data[base + targets + 1:base + 2targets]))
        push!(outs, collect(@view data[base + 2targets + 1:base + 3targets]))
    end
    return ins, vals, outs
end

function _gltf_cubic_vec3_values(data::Vector{Float64}, ncomp::Int, key_count::Int, path::String)
    ncomp == 3 || error("glTF CUBICSPLINE $path animation accessor must be VEC3")
    length(data) == key_count * 3 * ncomp || error("glTF CUBICSPLINE output count must be 3x input count")
    ins = Vec3{Float64}[]; vals = Vec3{Float64}[]; outs = Vec3{Float64}[]
    sizehint!(ins, key_count); sizehint!(vals, key_count); sizehint!(outs, key_count)
    for i in 1:key_count
        base = (i - 1) * 9
        push!(ins, Vec3(data[base+1], data[base+2], data[base+3]))
        push!(vals, Vec3(data[base+4], data[base+5], data[base+6]))
        push!(outs, Vec3(data[base+7], data[base+8], data[base+9]))
    end
    return ins, vals, outs
end

function _gltf_cubic_quat_values(data::Vector{Float64}, ncomp::Int, key_count::Int)
    ncomp == 4 || error("glTF CUBICSPLINE rotation animation accessor must be VEC4")
    length(data) == key_count * 3 * ncomp || error("glTF CUBICSPLINE output count must be 3x input count")
    ins = Quaternion{Float64}[]; vals = Quaternion{Float64}[]; outs = Quaternion{Float64}[]
    sizehint!(ins, key_count); sizehint!(vals, key_count); sizehint!(outs, key_count)
    for i in 1:key_count
        base = (i - 1) * 12
        push!(ins, Quaternion(data[base+1], data[base+2], data[base+3], data[base+4]))
        push!(vals, Quaternion(data[base+5], data[base+6], data[base+7], data[base+8]))
        push!(outs, Quaternion(data[base+9], data[base+10], data[base+11], data[base+12]))
    end
    return ins, vals, outs
end

# GLTFLoader keeps an animation input as written (_createAnimationTracks,
# GLTFLoader.js:4579-4680), and three.js Interpolant.evaluate (Interpolant.js:85-250)
# plays a run of equal consecutive times as a jump: its search stops at the first
# time greater than t, so before the run it interpolates toward the run's first
# key and from the run's time on it starts from the run's last key. Diff3D tracks
# need strictly increasing times, so each run becomes one key with the last key's
# value and out-tangent and the first key's in-tangent. That is GLTFLoader's
# playback exactly when the run's first and last values agree (and always for
# STEP); otherwise it differs only before the run's time, by at most the
# difference of those two values. Returns the first and the last key index of
# every run, or `nothing` when no two consecutive times are equal.
function _gltf_equal_time_runs(times::Vector{Float64})
    n = length(times)
    any(k -> times[k] == times[k - 1], 2:n) || return nothing
    firsts = Int[]
    lasts = Int[]
    for k in 1:n
        (k == 1 || times[k] != times[k - 1]) && push!(firsts, k)
        (k == n || times[k + 1] != times[k]) && push!(lasts, k)
    end
    return firsts, lasts
end

function _gltf_animation_interpolation(value)
    raw = try
        String(value)
    catch
        throw(ArgumentError(
            "glTF animation interpolation must be LINEAR, STEP, or CUBICSPLINE"))
    end
    normalized = lowercase(raw)
    normalized == "linear" && return :linear
    normalized == "step" && return :step
    normalized == "cubicspline" && return :cubicspline
    throw(ArgumentError("unsupported glTF animation interpolation: $raw"))
end

# Objects driven by a glTF `weights` channel on one node: the node object
# itself when it carries influences, and its primitive objects. Child nodes are
# excluded; three.js GLTFLoader.js:4586-4607 likewise targets only the node and,
# for a multi-primitive Group, its direct primitive meshes.
function _gltf_morph_track_targets(obj, node_object_set)
    targets = AbstractObject3D[]
    _gltf_has_morph_targets(obj) && push!(targets, obj)
    for child in get_children(obj)
        child in node_object_set && continue
        _gltf_has_morph_targets(child) && push!(targets, child)
    end
    return targets
end

# Whether a loaded primitive has morph targets. three.js only gives such meshes
# morphTargetInfluences (Mesh.updateMorphTargets), so a weights channel on a
# mesh without targets creates no track (GLTFLoader.js loadAnimation).
_gltf_has_morph_targets(obj) =
    hasproperty(obj, :morph_target_influences) && hasproperty(obj, :geometry) &&
    any(name -> startswith(String(name), "morph"), keys(obj.geometry.attributes))

function _gltf_animation_clips(gltf, buffers, node_objects;
                               node_primitives::Union{Nothing,Dict{Int,Vector{AbstractObject3D}}}=nothing)
    haskey(gltf, "animations") || return AnimationClip[]
    clips = AnimationClip[]
    node_object_set = Base.IdSet{Any}(values(node_objects))
    animations = _gltf_list(gltf, "animations")
    for ai in eachindex(animations)
        what = "animations[$(ai - 1)]"
        anim = _gltf_entry(animations, ai - 1, "animations")
        samplers = _gltf_array(_gltf_required(anim, "samplers", what), what, "samplers")
        channels = _gltf_get_array(anim, "channels", what)
        tracks = AbstractKeyframeTrack[]
        for ci in eachindex(channels)
            ch_path = _GLTFPath(_GLTFPath(_GLTFPath(_GLTFKey{:animations}(), ai - 1), _GLTFKey{:channels}()), ci - 1)
            ch = _gltf_entry(channels, ci - 1, ch_path.parent)
            target = _gltf_object(_gltf_required(ch, "target", "$what channel"), ch_path, "target")
            node_idx = _gltf_animation_target_node(gltf, target)
            node_idx === nothing && continue
            haskey(node_objects, node_idx) || continue
            path = _gltf_string(_gltf_required(target, "path", "$what channel target"),
                                _GLTFPath(ch_path, _GLTFKey{:target}()), "path")
            path in ("translation", "rotation", "scale", "weights") || continue
            sampler_idx = _gltf_checked_zero_based_index(
                _gltf_required(ch, "sampler", "$what channel"), length(samplers),
                "animation sampler")
            sampler = _gltf_entry(samplers, sampler_idx,
                                  _GLTFPath(_GLTFPath(_GLTFKey{:animations}(), ai - 1), _GLTFKey{:samplers}()))
            interpolation = _gltf_animation_interpolation(
                get(sampler, "interpolation", "LINEAR"))
            input_accessor = _gltf_checked_accessor_index(
                gltf, _gltf_required(sampler, "input", "$what sampler"),
                                                          "animation input")
            _gltf_validate_attribute_format(
                gltf, input_accessor, "animation input", (5126,), ())
            output_accessor = _gltf_checked_accessor_index(
                gltf, _gltf_required(sampler, "output", "$what sampler"),
                                                           "animation output")
            _gltf_validate_attribute_format(
                gltf, output_accessor, "animation output", (5126,),
                path in ("rotation", "weights") ? (5120, 5121, 5122, 5123) : ())
            # Compare the original key counts, before decoding either payload
            # or coalescing equal timestamps. Each cubic key has three entries.
            tcount = _gltf_declared_count(gltf, input_accessor)
            count = _gltf_declared_count(gltf, output_accessor)
            entries = interpolation === :cubicspline ?
                _checked_mul_int(tcount, 3, "glTF CUBICSPLINE output count") : tcount
            obj = node_objects[node_idx]
            if path == "weights"
                # structure=:threejs: the node's primitives wherever its mesh
                # object sits, so a weights channel drives the same meshes as
                # in the default tree.
                morph_targets = node_primitives === nothing ?
                    _gltf_morph_track_targets(obj, node_object_set) :
                    AbstractObject3D[p for p in get(node_primitives, node_idx, AbstractObject3D[])
                                     if _gltf_has_morph_targets(p)]
                isempty(morph_targets) &&
                    error("glTF weights animation targets node $node_idx, which has no morph-target primitives")
                for target in morph_targets
                    width = length(target.morph_target_influences)
                    count == _checked_mul_int(entries, width, "glTF weights output count") ||
                        error("glTF weights animation input/output keyframe counts differ for $width morph targets")
                end
            elseif count != entries
                interpolation === :cubicspline &&
                    error("glTF CUBICSPLINE output count must be 3x input count")
                error("glTF animation input/output keyframe counts differ")
            end
            times, _, _ = _gltf_accessor(gltf, buffers, input_accessor;
                name="animation input", types=("SCALAR",))
            output_type = path == "rotation" ? "VEC4" : path == "weights" ? "SCALAR" : "VEC3"
            out, ncomp, _ = _gltf_accessor(gltf, buffers, output_accessor;
                name="$path animation", types=(output_type,))
            runs = _gltf_equal_time_runs(times)
            key_times = runs === nothing ? times : times[runs[2]]
            if path == "weights"
                if interpolation === :cubicspline
                    ins, vals, outs = _gltf_cubic_weight_values(out, ncomp, tcount)
                    if runs !== nothing
                        ins, vals, outs = ins[runs[1]], vals[runs[2]], outs[runs[2]]
                    end
                    times = key_times
                    for (slot, morph_target) in enumerate(morph_targets)
                        push!(tracks, slot == 1 ?
                              CubicSplineMorphWeightsKeyframeTrack(
                                  morph_target, :morph_target_influences, times, vals, ins, outs) :
                              CubicSplineMorphWeightsKeyframeTrack(
                                  morph_target, :morph_target_influences, copy(times),
                                  deepcopy(vals), deepcopy(ins), deepcopy(outs)))
                    end
                    continue
                end
                vals = _gltf_weight_values(out, ncomp, tcount)
                runs === nothing || (vals = vals[runs[2]])
                times = key_times
                for (slot, morph_target) in enumerate(morph_targets)
                    push!(tracks, slot == 1 ?
                          MorphWeightsKeyframeTrack(morph_target, :morph_target_influences,
                                                    times, vals; interpolation=interpolation) :
                          MorphWeightsKeyframeTrack(morph_target, :morph_target_influences,
                                                    copy(times), deepcopy(vals);
                                                    interpolation=interpolation))
                end
                continue
            end
            if interpolation === :cubicspline
                ins, vals, outs = path == "rotation" ?
                    _gltf_cubic_quat_values(out, ncomp, tcount) :
                    _gltf_cubic_vec3_values(out, ncomp, tcount, path)
                if runs !== nothing
                    ins, vals, outs = ins[runs[1]], vals[runs[2]], outs[runs[2]]
                end
                if path == "rotation"
                    push!(tracks, CubicSplineQuaternionKeyframeTrack(obj, :rotation, key_times, vals, ins, outs))
                else
                    prop = path == "translation" ? :position : :scale
                    push!(tracks, CubicSplineKeyframeTrack(obj, prop, key_times, vals, ins, outs))
                end
                continue
            end
            vals = _gltf_track_values(out, ncomp, count, path)
            vals === nothing && continue
            runs === nothing || (vals = vals[runs[2]])
            times = key_times
            if path == "rotation"
                qinterp = interpolation === :step ? :step : :slerp
                push!(tracks, QuaternionKeyframeTrack(obj, :rotation, times, vals;
                                                      interpolation=qinterp))
            else
                prop = path == "translation" ? :position : :scale
                push!(tracks, KeyframeTrack(obj, prop, times, vals; interpolation=interpolation))
            end
        end
        # GLTFLoader.js:4131: an animation without a (non-empty) name is
        # `animation_<index>`, the index counting from 0.
        name = _gltf_get_string(anim, "name", "", what)
        isempty(name) && (name = "animation_$(ai - 1)")
        push!(clips, AnimationClip(name, tracks))
    end
    return clips
end

function _gltf_build_asset(gltf, buffers; dir::String="", custom_attributes::Bool=false,
                           missing::Union{Nothing,_MissingTextures}=nothing,
                           structure::Symbol=:diff3d)
    node_primitives = structure === :threejs ? Dict{Int,Vector{AbstractObject3D}}() : nothing
    scene, node_objects = _gltf_build_scene(gltf, buffers; return_nodes=true, dir=dir,
                                            custom_attributes=custom_attributes, missing=missing,
                                            structure=structure, node_primitives=node_primitives)
    return GLTFAsset(scene, _gltf_animation_clips(gltf, buffers, node_objects;
                                                  node_primitives=node_primitives),
                     _missing_textures_list(missing))
end

function _gltf_check_structure(structure)
    structure === :diff3d || structure === :threejs ||
        throw(ArgumentError("glTF structure must be :diff3d or :threejs, got $(repr(structure))"))
    return structure::Symbol
end

"""
    load_gltf(path; custom_attributes=false, missing_textures=:error,
              missing_texture_report=nothing, structure=:diff3d) -> Scene

Load a text glTF 2.0 file into a `Scene`.

Supports data-URI and external buffers, node transforms, cameras, punctual
lights, mesh primitives, basic PBR metallic-roughness materials, skin binding,
morph targets, and texture references supported by Diff3D's built-in loaders.
Authored translation, rotation, and scale components are preserved for animation,
including zero and negative scales. Animated nodes must not define `matrix`.
A triangle primitive without `NORMAL` is shaded flat, as glTF requires: its
geometry is de-indexed so that every triangle has its own corners carrying the
triangle's face normal.
Use [`load_glb`](@ref) for binary `.glb` containers whose first buffer is stored
in the GLB BIN chunk.

Object-valued node `extras` are merged into the node's
[`object_user_data`](@ref) (GLTFLoader `assignExtrasToUserData`), and a node
whose extras hold a `pivot` and that has children (the GLTFExporter pivot
container, see [`save_gltf`](@ref)) gets that `pivot`, its position less the
pivot and its first child's position zeroed (GLTFLoader.js:4309-4329); such a
container that is a camera or light node raises.

Texture coordinate sets are geometry attributes named by their position, as
the FBX loader names them: `TEXCOORD_0` is `geo.uvs`, `TEXCOORD_1` is `:uv2`
(three.js `uv1`), and `TEXCOORD_k` is `:uv<k+1>` (`TEXCOORD_2` is `:uv3`,
three.js `uv2`; `TEXCOORD_3` is `:uv4`, three.js `uv3`; `TEXCOORD_4` is
`:uv5`, three.js `texcoord_4`). [`save_gltf`](@ref) writes a two-component
`:uv<n>` back as `TEXCOORD_<n-1>`. Diff3D's renderers, raycaster and web export
read `geo.uvs` and `:uv2` (a texture with `texCoord` 1 samples `:uv2`); the
later sets are kept as data that none of them reads, and a texture that
selects one with `texCoord` is rejected.

Animation rotation keys are kept as decoded, as three.js keeps them: a
quantised key is not re-normalised, so the sampled rotation follows three.js
`AnimationMixer`'s interpolation of those keys. The object rotation is the
normalised interpolated quaternion, while three.js composes the object matrix
from the quaternion as interpolated; for a key of length `1 + ε` the two
matrices differ by about `2ε` (as they did when the keys were normalised).
Equal consecutive animation input times (which three.js plays as a jump, the
later key taking effect at that time) become one key holding the last of them
(the first one's in-tangent for `CUBICSPLINE`), so the track plays as
`GLTFLoader`'s does at and after that time; before it the two differ by at most
the difference of the first and last of the equal keys' values. Decreasing
input times still raise.

The scene tree keeps one object per glTF node and differs from `GLTFLoader`'s
in shape and names: the root is a `Scene` (three.js: a `Group` named after the
glTF scene); a mesh node is a `Group` (a `Bone` for a skin joint, the camera or
light itself for those nodes) whose primitives are child objects with their
type's default name (three.js makes a node with one primitive that `Mesh`
itself, and puts several primitives in a `Group`, each named after the glTF
mesh, `mesh_<index>` when it has no name, with `_1`, `_2`, ... added to repeated
names); node names are kept as written, `node_<index>` when absent (three.js
removes the characters `PropertyBinding` reserves, such as `:` and `.`, adds
`_1`, ... to repeated names and leaves unnamed nodes `""`). Geometry,
materials, transforms and world matrices are the same either way.

With `structure=:threejs` the tree is `GLTFLoader` r186's instead: the `Scene`
holds one `Group` named after the glTF scene (`""` when unnamed); a node with
one mesh primitive and no camera or light is that `Mesh` (or `SkinnedMesh`,
`LineSegments`, ... ) itself, carrying the node's transform, pivot, user data
and name; a node with several primitives is a `Group` of them; a skin joint
is a `Bone` and a node with a mesh and a camera or light is a `Group`, each
holding the mesh object (a primitive or a `Group` of several) and then the
camera or light with an identity transform; a camera or light node is that
camera or light; any other node is an `Object3D`. Names follow
`createUniqueName`: `PropertyBinding.sanitizeNodeName` (whitespace becomes
`_`, `[ ] . : /` are removed), `_1`, `_2`, ... added to repeated names (as in
three.js, a later name can repeat one made this way, and a name of an
`Object.prototype` member such as `constructor` becomes `constructor_NaN`),
unnamed nodes `""` unless they are their mesh, camera or light (then its
name: the mesh's name or `mesh_<index>`, the camera's name or `""`, the
light's name or `light_<index>`), and `_instance_<k>` added for a mesh,
camera or light shared by several nodes. Mesh names are given in the order
the meshes are first used, which is GLTFLoader's order unless one mesh's
geometry or textures finish loading after a later mesh's. Animation tracks
and skins target the objects of this tree, so playback gives the same poses
as the default tree. Two differences from three.js remain: tracks bind to the
animated node itself, where three.js binds a track by name to the first
object of that name (a different one when names repeat); and a `weights`
channel drives the node's primitives wherever they sit, where three.js finds
no morph targets when the mesh is held by a `Bone` or by a `Group` with a
camera or light. A directional or spot light has no `target` child (Diff3D
lights aim by their `target` vector). Any other `structure` raises an
`ArgumentError`.

With `custom_attributes=true`, application-specific vertex attributes (names
starting with `_`, such as the ones [`save_gltf`](@ref) writes for custom
geometry attributes) are kept as geometry attributes under their lower-cased
name, as three.js `GLTFLoader` keeps them (`_TEMPERATURE` becomes
`:_temperature`). By default they are ignored.

An external image file that does not exist raises the error reading it gives
(a `SystemError`) by default (`missing_textures=:error`). With
`missing_textures=:skip` the scene loads as `GLTFLoader` loads it after its
"Couldn't load texture" error: every material slot using that image is left
empty, and a [`MissingTexture`](@ref) per slot is appended to
`missing_texture_report` when that is a `Vector{MissingTexture}`
([`load_gltf_asset`](@ref) also lists them in the asset). Any other
`missing_textures` value raises an `ArgumentError`.

A JSON value of a type the glTF 2.0 schema does not allow at its place (a
string where an object, array or number belongs, an object where an array
belongs, ...) raises an `ArgumentError` naming its JSON path, such as
`glTF meshes[0].primitives must be a JSON array`.
"""
function load_gltf(path::String; custom_attributes::Bool=false, missing_textures=:error,
                   missing_texture_report::Union{Nothing,Vector{MissingTexture}}=nothing,
                   structure=:diff3d)
    structure = _gltf_check_structure(structure)
    missing = _missing_textures_context(missing_textures, missing_texture_report)
    gltf = _json_parse(_strip_utf8_bom(read(path)))
    _gltf_validate_document(gltf)
    dir = dirname(path)
    buffers = _gltf_decompress_buffers(gltf, [_gltf_read_buffer(b, dir, "buffers[$(i - 1)]")
                                             for (i, b) in enumerate(_gltf_document_buffers(gltf))])
    return _gltf_build_scene(gltf, buffers; dir=dir, custom_attributes=custom_attributes, missing=missing,
                             structure=structure)
end

"""
    load_gltf_asset(path; custom_attributes=false, missing_textures=:error,
                    missing_texture_report=nothing, structure=:diff3d) -> GLTFAsset

Load a glTF 2.0 file and return both the scene and parsed animation clips.
Node `translation`, `rotation`, and `scale` channels are mapped to Diff3D.jl
`KeyframeTrack` / `QuaternionKeyframeTrack` objects targeting the loaded scene
nodes, and `weights` channels drive morph-target influences. Use
[`load_glb_asset`](@ref) for binary `.glb` containers. The keywords are as
for [`load_gltf`](@ref); the asset's `missing_textures` lists the
[`MissingTexture`](@ref) records of the images left out under
`missing_textures=:skip` (empty otherwise).
"""
function load_gltf_asset(path::String; custom_attributes::Bool=false, missing_textures=:error,
                         missing_texture_report::Union{Nothing,Vector{MissingTexture}}=nothing,
                         structure=:diff3d)
    structure = _gltf_check_structure(structure)
    missing = _missing_textures_context(missing_textures, missing_texture_report)
    gltf = _json_parse(_strip_utf8_bom(read(path)))
    _gltf_validate_document(gltf)
    dir = dirname(path)
    buffers = _gltf_decompress_buffers(gltf, [_gltf_read_buffer(b, dir, "buffers[$(i - 1)]")
                                             for (i, b) in enumerate(_gltf_document_buffers(gltf))])
    return _gltf_build_asset(gltf, buffers; dir=dir, custom_attributes=custom_attributes, missing=missing,
                             structure=structure)
end

# Resolve one indexed glTF buffer definition in a GLB container. Only buffer 0
# may omit `uri` and consume the BIN chunk; URI-bearing buffers retain the
# ordinary `.gltf` loading path.
function _glb_read_buffer(buf::Dict, dir::String, bin::AbstractVector{UInt8},
                          buffer_index::Int, have_bin::Bool)
    _gltf_meshopt_fallback(buf) && return UInt8[]   # loaders_image_formats.jl
    uri = get(buf, "uri", nothing)
    if uri !== nothing
        return _gltf_read_buffer(buf, dir, "buffers[$buffer_index]")
    end
    buffer_index == 0 ||
        error("GLB buffer $buffer_index has no uri; only buffer 0 may use the BIN chunk")
    have_bin || error("GLB buffer 0 has no uri but the BIN chunk is missing")
    return _gltf_trim_declared_buffer(
        buf, bin, "GLB BIN chunk"; max_padding=3)
end

@inline _rd_le32(b, i) = Int(b[i]) | (Int(b[i+1]) << 8) | (Int(b[i+2]) << 16) | (Int(b[i+3]) << 24)

function _parse_glb(path::String)
    bytes = read(path)
    length(bytes) >= 12 || error("GLB file too short")
    # 12-byte header: magic, version, total length (all little-endian uint32).
    magic = _rd_le32(bytes, 1)
    magic == 0x46546C67 || error("not a GLB file (bad magic)")   # 'glTF' little-endian
    version = _rd_le32(bytes, 5)
    version == 2 || error("unsupported GLB version $version")
    total = _rd_le32(bytes, 9)
    total == length(bytes) ||
        error("GLB declared length $total does not match file length $(length(bytes))")

    json_bytes = @view bytes[1:0]
    bin_bytes = @view bytes[1:0]
    have_json = false
    have_bin = false
    pos = 13                                                     # first chunk header
    chunk_index = 0
    while pos <= total
        chunk_index += 1
        pos + 7 <= total || error("GLB chunk header exceeds file bounds")
        clen = _rd_le32(bytes, pos)
        clen % 4 == 0 || error("GLB chunk length $clen is not 4-byte aligned")
        ctype = _rd_le32(bytes, pos + 4)
        dstart = pos + 8
        dend = dstart + clen - 1
        dend <= total || error("GLB chunk exceeds file bounds")
        chunk_index == 1 && ctype != 0x4E4F534A &&
            error("GLB first chunk must be JSON")
        if ctype == 0x4E4F534A          # 'JSON'
            !have_json || error("GLB has multiple JSON chunks")
            chunk_index == 1 || error("GLB JSON chunk must be first")
            json_bytes = @view bytes[dstart:dend]
            have_json = true
        elseif ctype == 0x004E4942      # 'BIN\0'
            !have_bin || error("GLB has multiple BIN chunks")
            chunk_index == 2 ||
                error("GLB BIN chunk must immediately follow the JSON chunk")
            bin_bytes = @view bytes[dstart:dend]
            have_bin = true
        end
        pos = dend + 1
    end
    have_json || error("GLB has no JSON chunk")

    # GLTFLoader decodes the JSON chunk with TextDecoder, which drops a BOM.
    _has_utf8_bom(json_bytes) && (json_bytes = @view json_bytes[4:end])
    gltf = _json_parse(json_bytes)
    _gltf_validate_document(gltf)
    dir = dirname(path)
    buffers = [_glb_read_buffer(buffer, dir, bin_bytes, index - 1, have_bin)
               for (index, buffer) in enumerate(_gltf_document_buffers(gltf))]
    return gltf, _gltf_decompress_buffers(gltf, buffers), dir
end

"""
    load_glb(path; custom_attributes=false, missing_textures=:error,
             missing_texture_report=nothing, structure=:diff3d) -> Scene

Load a binary glTF (`.glb`) container into a `Scene`. Parses the 12-byte header
(magic `glTF`, version, total length) and the chunk list, extracts the JSON
chunk (type `0x4E4F534A`) and the optional binary chunk (type `0x004E4942`),
then reuses the glTF document logic. A buffer view without a `uri` reads from
the embedded binary chunk (buffer 0). Mirrors [`load_gltf`](@ref) output,
including its `custom_attributes`, `missing_textures` and
`missing_texture_report` keywords.
"""
function load_glb(path::String; custom_attributes::Bool=false, missing_textures=:error,
                  missing_texture_report::Union{Nothing,Vector{MissingTexture}}=nothing,
                  structure=:diff3d)
    structure = _gltf_check_structure(structure)
    missing = _missing_textures_context(missing_textures, missing_texture_report)
    gltf, buffers, dir = _parse_glb(path)
    return _gltf_build_scene(gltf, buffers; dir=dir, custom_attributes=custom_attributes, missing=missing,
                             structure=structure)
end

"""
    load_glb_asset(path; custom_attributes=false, missing_textures=:error,
                   missing_texture_report=nothing, structure=:diff3d) -> GLTFAsset

Load a binary glTF (`.glb`) and return both scene and animation clips, as
[`load_gltf_asset`](@ref) does for `.gltf` files, with the same keywords.
"""
function load_glb_asset(path::String; custom_attributes::Bool=false, missing_textures=:error,
                        missing_texture_report::Union{Nothing,Vector{MissingTexture}}=nothing,
                        structure=:diff3d)
    structure = _gltf_check_structure(structure)
    missing = _missing_textures_context(missing_textures, missing_texture_report)
    gltf, buffers, dir = _parse_glb(path)
    return _gltf_build_asset(gltf, buffers; dir=dir, custom_attributes=custom_attributes, missing=missing,
                             structure=structure)
end

# ============================ glTF export ============================
# three.js GLTFExporter (examples/jsm/exporters/GLTFExporter.js): node
# hierarchy and transforms; triangle, line, point, skinned and instanced
# primitives with their vertex attributes, custom `_NAME` attributes, morph
# targets and draw ranges; materials with embedded PNG textures, samplers,
# KHR_texture_transform and the KHR_materials_* extensions; cameras;
# KHR_lights_punctual; skins; and transform, morph-weight and per-target
# morph animations. Everything else is reported, not dropped.

_gltfx_error(msg::AbstractString) = throw(ArgumentError("save_gltf: " * msg))

struct _GLTFGeometryRecord
    attributes::Dict{String,Any}
    indices::Union{Nothing,Int}
    targets::Vector{Dict{String,Any}}
end

const _GLTFGeometryKey = Tuple{BufferGeometry,Int,Bool,Bool}

mutable struct _GLTFExportWriter
    bin::Vector{UInt8}
    buffer_views::Vector{Any}
    accessors::Vector{Any}
    nodes::Vector{Any}
    meshes::Vector{Any}
    geometry_records::IdDict{_GLTFGeometryKey,_GLTFGeometryRecord}
    materials::Vector{Any}
    material_index::Dict{Any,Tuple{Int,Int}}  # material index and highest requested UV set
    node_index::IdDict{Any,Int}
    morph_counts::IdDict{Any,Int}
    extensions_used::Vector{String}
    extensions_required::Vector{String}
    textures::Vector{Any}
    texture_index::IdDict{Any,Int}
    images::Vector{Any}
    image_index::IdDict{Any,Int}
    samplers::Vector{Any}
    merged_maps::Dict{Any,Texture}
    cameras::Vector{Any}
    lights::Vector{Any}
    skins::Vector{Any}
    skinned::Vector{Any}
    binary::Bool
end

_GLTFExportWriter(binary::Bool=false) =
    _GLTFExportWriter(UInt8[], Any[], Any[], Any[], Any[],
                      IdDict{_GLTFGeometryKey,_GLTFGeometryRecord}(), Any[], Dict{Any,Tuple{Int,Int}}(),
                      IdDict{Any,Int}(), IdDict{Any,Int}(), String[], String[],
                      Any[], IdDict{Any,Int}(), Any[], IdDict{Any,Int}(), Any[],
                      Dict{Any,Texture}(), Any[], Any[], Any[], Any[], binary)

function _gltfx_use_extension!(w::_GLTFExportWriter, name::String; required::Bool=false)
    name in w.extensions_used || push!(w.extensions_used, name)
    required && !(name in w.extensions_required) && push!(w.extensions_required, name)
    return w
end

function _gltfx_reserve_buffer_view!(w::_GLTFExportWriter, byte_length::Int, target)
    # Accessor offsets must be multiples of the component size and vertex
    # attribute elements 4-byte aligned (glTF 2.0 §3.6.2.4); starting every
    # view on a 4-byte boundary covers every type written here.
    while length(w.bin) % 4 != 0
        push!(w.bin, 0x00)
    end
    view = Dict{String,Any}("buffer" => 0, "byteOffset" => length(w.bin),
                            "byteLength" => byte_length)
    target === nothing || (view["target"] = target)
    resize!(w.bin, length(w.bin) + byte_length)
    push!(w.buffer_views, view)
    return length(w.buffer_views) - 1
end

function _gltfx_buffer_view!(w::_GLTFExportWriter, bytes::AbstractVector{UInt8}, target)
    index = _gltfx_reserve_buffer_view!(w, length(bytes), target)
    copyto!(w.bin, length(w.bin) - length(bytes) + 1, bytes, firstindex(bytes), length(bytes))
    return index
end

const _GLTFX_TYPES = Dict(1 => "SCALAR", 2 => "VEC2", 3 => "VEC3", 4 => "VEC4", 16 => "MAT4")

_gltfx_component_type(::Type{UInt8}) = 5121
_gltfx_component_type(::Type{UInt16}) = 5123
_gltfx_component_type(::Type{UInt32}) = 5125
_gltfx_component_type(::Type{Float32}) = 5126

# Fill the aligned BIN region directly. The returned view is only used until
# this accessor is complete, before a subsequent reservation can resize w.bin.
function _gltfx_reserve_accessor!(w::_GLTFExportWriter, ::Type{T}, nvalues::Int,
                                  ncomp::Int, target) where {T}
    buffer_view = _gltfx_reserve_buffer_view!(w, sizeof(T) * nvalues, target)
    values = reinterpret(T, w.bin)
    acc = Dict{String,Any}("bufferView" => buffer_view, "componentType" => _gltfx_component_type(T),
                           "count" => nvalues ÷ ncomp, "type" => _GLTFX_TYPES[ncomp])
    push!(w.accessors, acc)
    return acc, @view values[end - nvalues + 1:end]
end

# A FLOAT accessor of `ncomp`-component items; min/max are written where glTF
# requires them (POSITION, animation inputs).
function _gltfx_float_accessor!(w::_GLTFExportWriter, data::AbstractVector, ncomp::Int,
                                what::String; minmax::Bool=false, target=nothing, unit_range::Bool=false)
    isempty(data) && _gltfx_error("$what is empty")
    length(data) % ncomp == 0 ||
        _gltfx_error("$what has $(length(data)) values, not a multiple of $ncomp")
    acc, values = _gltfx_reserve_accessor!(w, Float32, length(data), ncomp, target)
    for (i, v) in enumerate(data)
        v isa Real && !(v isa Bool) || _gltfx_error("$what value $(repr(v)) is not a real number")
        unit_range && !(0 <= v <= 1) && _gltfx_error("$what value $v is outside [0, 1]")
        x = Float32(v)
        isfinite(x) || _gltfx_error("$what value $v is not a finite 32-bit float")
        @inbounds values[i] = x
    end
    if minmax
        acc["min"] = [Float64(minimum(@view values[k:ncomp:end])) for k in 1:ncomp]
        acc["max"] = [Float64(maximum(@view values[k:ncomp:end])) for k in 1:ncomp]
    end
    return length(w.accessors) - 1
end

# Geometry attributes contain zero-based joints. SkinnedMesh tuples are one-based.
function _gltfx_joint_accessor!(w::_GLTFExportWriter, joints::AbstractVector, base::Int)
    use_bytes = true
    for v in joints
        v isa Real && !(v isa Bool) && isinteger(v) ||
            _gltfx_error("skinIndex attribute values must be integers")
        base <= v <= base + typemax(UInt16) ||
            _gltfx_error("JOINTS_0 value $v is outside $(base):$(base + typemax(UInt16))")
        use_bytes &= v <= base + typemax(UInt8)
    end
    return _gltfx_write_joints!(w, joints, base, use_bytes ? UInt8 : UInt16)
end

function _gltfx_write_joints!(w::_GLTFExportWriter, joints::AbstractVector,
                              base::Int, ::Type{T}) where {T}
    _, out = _gltfx_reserve_accessor!(w, T, length(joints), 4, 34962)
    for (i, value) in enumerate(joints)
        @inbounds out[i] = htol(T(Int(value) - base))
    end
    return length(w.accessors) - 1
end

# glTF forbids two nonzero weights for the same joint at one vertex. They
# multiply the same transform, so combine them before rounding to Float32.
function _gltfx_skin_weights!(w::_GLTFExportWriter, obj::SkinnedMesh)
    _, out = _gltfx_reserve_accessor!(w, Float32, 4length(obj.skin_weights), 4, 34962)
    @inbounds for i in eachindex(obj.skin_weights, obj.skin_indices)
        joints, weights = obj.skin_indices[i], obj.skin_weights[i]
        for k in 1:4
            weight = weights[k]
            if weight > 0
                for j in (k + 1):4
                    if joints[j] == joints[k] && weights[j] > 0
                        weight += weights[j]
                        weights = Base.setindex(weights, 0.0, j)
                    end
                end
            end
            out[4(i - 1) + k] = weight
        end
    end
    return length(w.accessors) - 1
end

function _gltfx_index_accessor!(w::_GLTFExportWriter, indices::AbstractVector{Int}, nverts::Int)
    # The largest value of the component type is reserved for primitive
    # restart (glTF 2.0 §3.7.2.1), so 16-bit indices reach 65534.
    nverts <= typemax(UInt32) || _gltfx_error("geometry has too many vertices for 32-bit indices")
    T = nverts <= typemax(UInt16) ? UInt16 : UInt32
    return _gltfx_write_indices!(w, indices, nverts, T)
end

function _gltfx_write_indices!(w::_GLTFExportWriter, indices::AbstractVector{Int},
                               nverts::Int, ::Type{T}) where {T}
    _, out = _gltfx_reserve_accessor!(w, T, length(indices), 1, 34963)
    for (k, i) in enumerate(indices)
        1 <= i <= nverts || _gltfx_error("geometry index $i is out of bounds for $nverts vertices")
        @inbounds out[k] = htol(T(i - 1))
    end
    return length(w.accessors) - 1
end

function _gltfx_color(c, what::String)
    for x in (c.r, c.g, c.b)
        isfinite(x) || _gltfx_error("$what has a non-finite component")
    end
    return Float64[c.r, c.g, c.b]
end

function _gltfx_unit_color(c, what::String)
    rgb = _gltfx_color(c, what)
    all(x -> 0.0 <= x <= 1.0, rgb) || _gltfx_error("$what components must lie in [0, 1]")
    return rgb
end

function _gltfx_nonnegative_color(c, what::String)
    rgb = _gltfx_color(c, what)
    all(x -> x >= 0.0, rgb) || _gltfx_error("$what components must be non-negative")
    return rgb
end

# ---- textures ----

const _GLTFX_WRAP = Dict(:repeat => 10497, :clamp => 33071, :mirror => 33648)
const _GLTFX_MIN_FILTER = Dict(:nearest => 9728, :linear => 9729,
                               :nearest_mipmap_nearest => 9984,
                               :linear_mipmap_nearest => 9985,
                               :nearest_mipmap_linear => 9986,
                               :linear_mipmap_linear => 9987)

# GLTFExporter.js:1552-1567 writes one sampler per texture.
function _gltfx_sampler!(w::_GLTFExportWriter, tex::Texture, what::String)
    # `filter` is what the CPU samplers magnify with and what load_gltf sets
    # from magFilter, so the two must agree for the texture to survive.
    (tex.filter === :nearest) == (tex.mag_filter === :nearest) ||
        _gltfx_error("$what has filter :$(tex.filter) but mag_filter :$(tex.mag_filter); glTF stores one magnification filter")
    def = Dict{String,Any}("magFilter" => tex.filter === :nearest ? 9728 : 9729,
                           "minFilter" => _GLTFX_MIN_FILTER[tex.min_filter],
                           "wrapS" => _GLTFX_WRAP[tex.wrap_s],
                           "wrapT" => _GLTFX_WRAP[tex.wrap_t])
    push!(w.samplers, def)
    return length(w.samplers) - 1
end

# One PNG image per distinct pixel array. Texture data is stored with row 1 at
# the top of the image under the flipY convention (UV v = 0 on the last row);
# glTF UV (0, 0) is the first image row, so the rows are written in reverse,
# as GLTFExporter.js:1464-1468 does for a texture with flipY = true and
# load_gltf undoes on import.
function _gltfx_image!(w::_GLTFExportWriter, tex::Texture, what::String)
    idx = get(w.image_index, tex.data, nothing)
    idx === nothing || return idx
    bytes = try
        _png_encode_bytes(tex.data; flip_rows=true)
    catch err
        err isa ArgumentError || rethrow()
        _gltfx_error("$what cannot be stored as an 8-bit PNG: $(err.msg)")
    end
    def = Dict{String,Any}("mimeType" => "image/png")
    if w.binary
        def["bufferView"] = _gltfx_buffer_view!(w, bytes, nothing)
    else
        def["uri"] = _gltfx_base64_uri("data:image/png;base64,", bytes)
    end
    push!(w.images, def)
    idx = length(w.images) - 1
    w.image_index[tex.data] = idx
    return idx
end

function _gltfx_texture!(w::_GLTFExportWriter, tex::Texture, what::String)
    idx = get(w.texture_index, tex, nothing)
    idx === nothing || return idx
    def = Dict{String,Any}("sampler" => _gltfx_sampler!(w, tex, what),
                           "source" => _gltfx_image!(w, tex, what))
    push!(w.textures, def)
    idx = length(w.textures) - 1
    w.texture_index[tex] = idx
    return idx
end

# KHR_texture_transform of a texture's UV matrix, or nothing for the identity.
# glTF applies uv' = offset + R(rotation) * (scale .* uv) with
# R = [cos sin; -sin cos] (KHR_texture_transform README). For an automatic
# matrix with a zero center and a rotation that commutes with the repeat
# (rotation 0 or equal repeats) the texture's own offset, rotation and repeat
# are that decomposition, and are written as GLTFExporter.js:908-942 writes
# them. Any other matrix (a center, unequal repeats under rotation, a manual
# matrix) is decomposed exactly; a sheared or projective matrix has no glTF
# form and is reported.
function _gltfx_uv_trs(tex::Texture, what::String)
    if tex.matrix_auto_update
        _texture_update_matrix_if_stale!(tex)
        tex.center == Vec2(0.0, 0.0) &&
            (tex.rotation == 0.0 || tex.repeat.x == tex.repeat.y) &&
            return tex.offset, tex.rotation, tex.repeat
    end
    e = _texture_validate_matrix(tex.matrix).e
    (e[7], e[8], e[9]) == (0.0, 0.0, 1.0) ||
        _gltfx_error("$what has a projective UV matrix, which KHR_texture_transform cannot store")
    a, b, d, f = e[1], e[2], e[4], e[5]
    b == 0.0 && d == 0.0 && return Vec2(e[3], e[6]), 0.0, Vec2(a, f)
    sx = hypot(a, d)
    rotation = sx > 0.0 ? atan(-d, a) : atan(b, f)
    sy = b * sin(rotation) + f * cos(rotation)
    tol = 1.0e-12 * max(1.0, abs(a), abs(b), abs(d), abs(f))
    (abs(sx * cos(rotation) - a) <= tol && abs(-sx * sin(rotation) - d) <= tol &&
     abs(sy * sin(rotation) - b) <= tol && abs(sy * cos(rotation) - f) <= tol) ||
        _gltfx_error("$what has a sheared UV matrix, which KHR_texture_transform cannot store")
    return Vec2(e[3], e[6]), rotation, Vec2(sx, sy)
end

function _gltfx_texture_transform(tex::Texture, what::String)
    offset, rotation, scale = _gltfx_uv_trs(tex, what)
    def = Dict{String,Any}()
    (offset.x != 0.0 || offset.y != 0.0) && (def["offset"] = Float64[offset.x, offset.y])
    rotation != 0.0 && (def["rotation"] = Float64(rotation))
    (scale.x != 1.0 || scale.y != 1.0) && (def["scale"] = Float64[scale.x, scale.y])
    return isempty(def) ? nothing : def
end

# A glTF textureInfo for `tex` in a material slot. Colour slots are decoded
# from sRGB by the renderers and loaded as sRGB by load_gltf, so a linear
# texture there would change the rendered colour after a round trip; data
# slots are sampled raw and ignore the colour space.
function _gltfx_texture_info!(w::_GLTFExportWriter, tex, what::String; color::Bool=false)
    tex isa Texture || _gltfx_error("$what must be a Texture, not $(typeof(tex))")
    color && tex.colorspace !== :srgb &&
        _gltfx_error("$what is a colour texture and must use colorspace :srgb")
    info = Dict{String,Any}("index" => _gltfx_texture!(w, tex, what))
    tex.tex_coord != 0 && (info["texCoord"] = tex.tex_coord)
    transform = _gltfx_texture_transform(tex, what)
    if transform !== nothing
        info["extensions"] = Dict{String,Any}("KHR_texture_transform" => transform)
        _gltfx_use_extension!(w, "KHR_texture_transform")
    end
    return info
end

# Channel `channel` (1 = R, 2 = G, 3 = B) of a texture as the material
# samplers read it: one- and two-channel textures expand their first channel.
_gltfx_texture_channel(data::Array{Float64,3}, channel::Int) =
    size(data, 3) <= 2 ? data[:, :, 1] : data[:, :, channel]

function _gltfx_same_sampling(a::Texture, b::Texture)
    _texture_update_matrix_if_stale!(a)
    _texture_update_matrix_if_stale!(b)
    return (a.wrap_s, a.wrap_t, a.filter, a.min_filter, a.mag_filter, a.tex_coord, a.matrix) ==
           (b.wrap_s, b.wrap_t, b.filter, b.min_filter, b.mag_filter, b.tex_coord, b.matrix)
end

# glTF has one metallicRoughnessTexture (roughness in G, metalness in B).
# GLTFExporter.js:944-1050 uses the texture itself when both maps are the same
# and otherwise composes R = 0, G = roughness, B = metalness over a
# (0, 1, 1) fill. The renderers read roughness from G and metalness from B
# raw (shading.jl _apply_pbr_maps), so no colour conversion is applied; both
# maps must have the same size, sampler, UV set and transform.
function _gltfx_metal_rough_texture(w::_GLTFExportWriter, roughness_map, metalness_map,
                                    what::String)
    roughness_map === metalness_map && return roughness_map
    for (map, label) in ((roughness_map, "roughness_map"), (metalness_map, "metalness_map"))
        map === nothing || map isa Texture ||
            _gltfx_error("$what.$label must be a Texture, not $(typeof(map))")
    end
    key = (roughness_map, metalness_map)
    haskey(w.merged_maps, key) && return w.merged_maps[key]
    reference = roughness_map === nothing ? metalness_map : roughness_map
    H, W = size(reference.data, 1), size(reference.data, 2)
    if roughness_map !== nothing && metalness_map !== nothing
        size(roughness_map.data)[1:2] == size(metalness_map.data)[1:2] ||
            _gltfx_error("$what roughness_map and metalness_map must have the same size to share glTF's metallicRoughnessTexture")
        _gltfx_same_sampling(roughness_map, metalness_map) ||
            _gltfx_error("$what roughness_map and metalness_map must have the same sampler, UV set and transform to share glTF's metallicRoughnessTexture")
    end
    data = zeros(Float64, H, W, 3)
    data[:, :, 2] .= roughness_map === nothing ? 1.0 : _gltfx_texture_channel(roughness_map.data, 2)
    data[:, :, 3] .= metalness_map === nothing ? 1.0 : _gltfx_texture_channel(metalness_map.data, 3)
    merged = Texture(data; wrap_s=reference.wrap_s, wrap_t=reference.wrap_t,
                     filter=reference.filter, min_filter=reference.min_filter,
                     mag_filter=reference.mag_filter, colorspace=:linear,
                     offset=reference.offset, repeat=reference.repeat,
                     rotation=reference.rotation, center=reference.center,
                     matrix=reference.matrix, matrix_auto_update=reference.matrix_auto_update,
                     tex_coord=reference.tex_coord)
    w.merged_maps[key] = merged
    return merged
end

# ---- materials ----

# Texture slots glTF can carry for each material type; any other texture
# field that is set is reported. Phong and Lambert write the slots
# GLTFExporter.js:1688-1807 writes for every material.
const _GLTFX_MATERIAL_MAPS = Dict{Any,Tuple}(
    MeshStandardMaterial => (:map, :normal_map, :roughness_map, :metalness_map, :ao_map,
                             :emissive_map),
    MeshPhysicalMaterial => (:map, :normal_map, :roughness_map, :metalness_map, :ao_map,
                             :emissive_map, :clearcoat_map, :clearcoat_roughness_map,
                             :clearcoat_normal_map, :transmission_map, :thickness_map,
                             :sheen_color_map, :sheen_roughness_map, :iridescence_map,
                             :iridescence_thickness_map, :specular_intensity_map,
                             :specular_color_map, :anisotropy_map),
    MeshBasicMaterial => (:map,),
    MeshPhongMaterial => (:map, :normal_map, :ao_map, :emissive_map),
    MeshLambertMaterial => (:map, :normal_map, :ao_map, :emissive_map),
    LineBasicMaterial => (),
    PointsMaterial => ())

function _gltfx_ext!(w::_GLTFExportWriter, def::Dict{String,Any}, name::String, ext)
    get!(() -> Dict{String,Any}(), def, "extensions")[name] = ext
    _gltfx_use_extension!(w, name)
    return def
end

# glTF normalTexture.scale is one factor for both tangent axes, so a per-axis
# normal scale with different components has no glTF form.
function _gltfx_normal_scale(scale, what::AbstractString)
    scale isa Vec2 || return Float64(scale)
    scale.x == scale.y ||
        _gltfx_error("$what has different x and y components; glTF stores a single normal scale")
    return Float64(scale.x)
end

# KHR_materials_* extensions of a MeshPhysicalMaterial, written under the same
# conditions as GLTFExporter.js:2986-3453.
function _gltfx_physical_extensions!(w::_GLTFExportWriter, def::Dict{String,Any},
                                     mat::MeshPhysicalMaterial)
    what = "MeshPhysicalMaterial"
    tinfo(tex, field; color=false) = _gltfx_texture_info!(w, tex, "$what.$field"; color=color)
    if mat.clearcoat != 0.0
        ext = Dict{String,Any}("clearcoatFactor" => mat.clearcoat,
                               "clearcoatRoughnessFactor" => mat.clearcoat_roughness)
        mat.clearcoat_map === nothing ||
            (ext["clearcoatTexture"] = tinfo(mat.clearcoat_map, "clearcoat_map"))
        mat.clearcoat_roughness_map === nothing ||
            (ext["clearcoatRoughnessTexture"] = tinfo(mat.clearcoat_roughness_map,
                                                      "clearcoat_roughness_map"))
        if mat.clearcoat_normal_map !== nothing
            info = tinfo(mat.clearcoat_normal_map, "clearcoat_normal_map")
            scale = _gltfx_normal_scale(mat.clearcoat_normal_scale,
                                        "$what.clearcoat_normal_scale")
            scale != 1.0 && (info["scale"] = scale)
            ext["clearcoatNormalTexture"] = info
        end
        _gltfx_ext!(w, def, "KHR_materials_clearcoat", ext)
    end
    if mat.dispersion != 0.0
        _gltfx_ext!(w, def, "KHR_materials_dispersion",
                    Dict{String,Any}("dispersion" => mat.dispersion))
    end
    if mat.iridescence != 0.0
        ext = Dict{String,Any}("iridescenceFactor" => mat.iridescence,
                               "iridescenceIor" => mat.iridescence_ior,
                               "iridescenceThicknessMinimum" => mat.iridescence_thickness_min,
                               "iridescenceThicknessMaximum" => mat.iridescence_thickness)
        mat.iridescence_map === nothing ||
            (ext["iridescenceTexture"] = tinfo(mat.iridescence_map, "iridescence_map"))
        mat.iridescence_thickness_map === nothing ||
            (ext["iridescenceThicknessTexture"] = tinfo(mat.iridescence_thickness_map,
                                                        "iridescence_thickness_map"))
        _gltfx_ext!(w, def, "KHR_materials_iridescence", ext)
    end
    if mat.transmission != 0.0
        ext = Dict{String,Any}("transmissionFactor" => mat.transmission)
        mat.transmission_map === nothing ||
            (ext["transmissionTexture"] = tinfo(mat.transmission_map, "transmission_map"))
        _gltfx_ext!(w, def, "KHR_materials_transmission", ext)
        # Diff3D stores three.js's infinite attenuation distance as 0, which
        # glTF expresses by leaving attenuationDistance out.
        vol = Dict{String,Any}("thicknessFactor" => mat.thickness,
                               "attenuationColor" => _gltfx_unit_color(
                                   mat.attenuation_color, "$what attenuation_color"))
        mat.attenuation_distance > 0.0 && (vol["attenuationDistance"] = mat.attenuation_distance)
        mat.thickness_map === nothing ||
            (vol["thicknessTexture"] = tinfo(mat.thickness_map, "thickness_map"))
        _gltfx_ext!(w, def, "KHR_materials_volume", vol)
    end
    if mat.ior != 1.5
        _gltfx_ext!(w, def, "KHR_materials_ior", Dict{String,Any}("ior" => mat.ior))
    end
    if mat.specular_intensity != 1.0 || mat.specular_color != Color3(1.0, 1.0, 1.0) ||
       mat.specular_intensity_map !== nothing || mat.specular_color_map !== nothing
        ext = Dict{String,Any}("specularFactor" => mat.specular_intensity,
                               "specularColorFactor" => _gltfx_nonnegative_color(
                                   mat.specular_color, "specularColorFactor"))
        mat.specular_intensity_map === nothing ||
            (ext["specularTexture"] = tinfo(mat.specular_intensity_map, "specular_intensity_map"))
        mat.specular_color_map === nothing ||
            (ext["specularColorTexture"] = tinfo(mat.specular_color_map, "specular_color_map";
                                                 color=true))
        _gltfx_ext!(w, def, "KHR_materials_specular", ext)
    end
    if mat.sheen != 0.0
        # glTF sheen has no strength and loaders set sheen = 1
        # (GLTFLoader.js:1105, load_gltf); the renderers scale the sheen
        # colour by `sheen` (shading.jl), so the strength folds into the
        # colour factor exactly. GLTFExporter.js:3398-3399 drops it instead.
        sheen_color = _gltfx_unit_color(mat.sheen_color * mat.sheen, "sheenColorFactor")
        ext = Dict{String,Any}("sheenColorFactor" => sheen_color,
                               "sheenRoughnessFactor" => mat.sheen_roughness)
        mat.sheen_color_map === nothing ||
            (ext["sheenColorTexture"] = tinfo(mat.sheen_color_map, "sheen_color_map"; color=true))
        mat.sheen_roughness_map === nothing ||
            (ext["sheenRoughnessTexture"] = tinfo(mat.sheen_roughness_map, "sheen_roughness_map"))
        _gltfx_ext!(w, def, "KHR_materials_sheen", ext)
    end
    if mat.anisotropy != 0.0
        ext = Dict{String,Any}("anisotropyStrength" => mat.anisotropy,
                               "anisotropyRotation" => mat.anisotropy_rotation)
        mat.anisotropy_map === nothing ||
            (ext["anisotropyTexture"] = tinfo(mat.anisotropy_map, "anisotropy_map"))
        _gltfx_ext!(w, def, "KHR_materials_anisotropy", ext)
    end
    return def
end

function _gltfx_material_def(w::_GLTFExportWriter, mat)
    T = typeof(mat)
    haskey(_GLTFX_MATERIAL_MAPS, T) ||
        _gltfx_error("$(nameof(T)) cannot be exported; use MeshStandardMaterial, MeshPhysicalMaterial, MeshBasicMaterial, MeshPhongMaterial, MeshLambertMaterial, LineBasicMaterial or PointsMaterial")
    slots = _GLTFX_MATERIAL_MAPS[T]
    uv_set = -1
    for f in fieldnames(T)
        name = String(f)
        if (name == "map" || endswith(name, "_map") || name == "envmap" || name == "matcap") &&
           getfield(mat, f) !== nothing
            f in slots || _gltfx_error("$(nameof(T)).$name is set; glTF has no slot for it")
            tex = getfield(mat, f)
            tex isa Texture && (uv_set = max(uv_set, _texture_tex_coord(tex.tex_coord)))
        end
    end
    hasfield(T, :clipping_planes) && !isempty(mat.clipping_planes) &&
        _gltfx_error("$(nameof(T)) clipping planes cannot be exported")
    hasfield(T, :wireframe) && mat.wireframe &&
        _gltfx_error("wireframe materials cannot be exported")
    # glTF materials have no environment-map rotation (GLTFExporter.js writes none).
    if hasfield(T, :env_map_rotation)
        _check_stored_env_map_rotation(mat.env_map_rotation)
        _env_map_rotation_active(mat.env_map_rotation) &&
            _gltfx_error("$(nameof(T)).env_map_rotation is set; glTF has no slot for it")
    end
    # glTF materials carry only their name of the three.js Material base state.
    _web_material_state_renders_default(mat) ||
        _gltfx_error("$(nameof(T)) uses MaterialState settings that glTF cannot represent")
    side = hasfield(T, :side) ? mat.side : :front
    side === :back &&
        _gltfx_error("back-side materials cannot be exported; glTF materials are single- or double-sided")
    what = String(nameof(T))
    pbr = Dict{String,Any}()
    def = Dict{String,Any}("pbrMetallicRoughness" => pbr)
    opacity = Float64(mat.opacity)
    0.0 <= opacity <= 1.0 || _gltfx_error("material opacity $opacity is outside [0, 1]")
    color = _gltfx_unit_color(mat.color, "baseColorFactor")
    if opacity != 1.0 || any(!=(1.0), color)
        push!(color, opacity)
        pbr["baseColorFactor"] = color
    end
    if mat isa Union{MeshStandardMaterial, MeshPhysicalMaterial}
        _validate_material_parameters(mat)
        pbr["metallicFactor"] = Float64(mat.metalness)
        pbr["roughnessFactor"] = Float64(mat.roughness)
        if mat.roughness_map !== nothing || mat.metalness_map !== nothing
            pbr["metallicRoughnessTexture"] = _gltfx_texture_info!(
                w, _gltfx_metal_rough_texture(w, mat.roughness_map, mat.metalness_map, what),
                "$what.roughness_map/metalness_map")
        end
    elseif mat isa MeshBasicMaterial
        # GLTFExporter.js:2962-2973 (KHR_materials_unlit)
        pbr["metallicFactor"] = 0.0
        pbr["roughnessFactor"] = 0.9
        _gltfx_ext!(w, def, "KHR_materials_unlit", Dict{String,Any}())
    else
        # GLTFExporter.js:1680-1684 for materials without metalness/roughness.
        pbr["metallicFactor"] = 0.0
        pbr["roughnessFactor"] = 1.0
    end
    if hasfield(T, :map) && mat.map !== nothing
        pbr["baseColorTexture"] = _gltfx_texture_info!(w, mat.map, "$what.map"; color=true)
    end
    if hasfield(T, :emissive)
        emissive = _gltfx_nonnegative_color(mat.emissive, "emissiveFactor")
        strength = Float64(mat.emissive_intensity)
        isfinite(strength) && strength >= 0 ||
            _gltfx_error("material emissive_intensity $strength must be finite and non-negative")
        if maximum(emissive) > 1.0
            # A core emissiveFactor must be in [0, 1]. Keep the emitted RGB
            # product and put any brightness above one in emissiveStrength.
            emissive .*= strength
            strength = max(1.0, maximum(emissive))
            isfinite(strength) || _gltfx_error("emissiveStrength overflows Float64")
            for i in eachindex(emissive)
                factor = emissive[i] / strength
                iszero(factor) && emissive[i] > 0.0 &&
                    _gltfx_error("emissiveFactor cannot preserve a nonzero channel at emissiveStrength $strength")
                emissive[i] = factor
            end
        end
        any(!iszero, emissive) && (def["emissiveFactor"] = emissive)
        if mat.emissive_map !== nothing
            def["emissiveTexture"] = _gltfx_texture_info!(w, mat.emissive_map,
                                                          "$what.emissive_map"; color=true)
        end
        if strength != 1.0
            # GLTFExporter.js:3478-3486
            _gltfx_ext!(w, def, "KHR_materials_emissive_strength",
                        Dict{String,Any}("emissiveStrength" => strength))
        end
    end
    if hasfield(T, :normal_map) && mat.normal_map !== nothing
        # Diff3D samples normal maps with glTF's convention (load_gltf keeps
        # the image and scale as stored), so both are written unchanged.
        info = _gltfx_texture_info!(w, mat.normal_map, "$what.normal_map")
        scale = _gltfx_normal_scale(mat.normal_scale, "$what.normal_scale")
        scale != 1.0 && (info["scale"] = scale)
        def["normalTexture"] = info
    end
    if hasfield(T, :ao_map) && mat.ao_map !== nothing
        info = _gltfx_texture_info!(w, mat.ao_map, "$what.ao_map")
        strength = Float64(mat.ao_map_intensity)
        0.0 <= strength <= 1.0 ||
            _gltfx_error("$what ao_map_intensity $strength is outside glTF's occlusion strength range [0, 1]")
        strength != 1.0 && (info["strength"] = strength)
        def["occlusionTexture"] = info
    end
    # GLTFExporter.js:1810-1826. LineBasicMaterial has no transparent flag and
    # blends whenever its opacity is below one.
    transparent = hasfield(T, :transparent) ? mat.transparent : opacity < 1.0
    alpha_test = hasfield(T, :alpha_test) ? Float64(mat.alpha_test) : 0.0
    if transparent
        def["alphaMode"] = "BLEND"
    elseif alpha_test > 0.0
        def["alphaMode"] = "MASK"
        def["alphaCutoff"] = alpha_test
    end
    side === :double && (def["doubleSided"] = true)
    mat isa MeshPhysicalMaterial && _gltfx_physical_extensions!(w, def, mat)
    # GLTFExporter.processMaterialAsync: `if ( material.name !== '' ) materialDef.name`.
    name = material_state(mat).name
    isempty(name) || (def["name"] = name)
    return def, uv_set
end

function _gltfx_material!(w::_GLTFExportWriter, mat)
    mat isa AbstractMaterial || _gltfx_error("objects need a single material, not $(typeof(mat))")
    return get!(w.material_index, mat) do
        def, uv_set = _gltfx_material_def(w, mat)
        push!(w.materials, def)
        return length(w.materials) - 1, uv_set
    end
end

# ---- meshes ----

# glTF requires unit normal and tangent directions (glTF 2.0 §3.7.2.1).
# Normalize before narrowing to Float32 to preserve extreme finite scales.
function _gltfx_direction_accessor!(w::_GLTFExportWriter, data::Vector, ::Val{N}) where {N}
    _, out = _gltfx_reserve_accessor!(w, Float32, length(data), N, 34962)
    what = N == 3 ? "normal" : "tangent"
    @inbounds for i in 1:N:length(data)
        x, y, z = data[i], data[i + 1], data[i + 2]
        x isa Real && y isa Real && z isa Real && !(x isa Bool || y isa Bool || z isa Bool) ||
            _gltfx_error("geometry $what components must be real numbers")
        v = Vec3(Float64(x), Float64(y), Float64(z))
        isfinite(v.x) && isfinite(v.y) && isfinite(v.z) &&
            !(iszero(v.x) && iszero(v.y) && iszero(v.z)) ||
            _gltfx_error("geometry $what $(cld(i, N)) is zero or not finite")
        n = normalize(v)
        out[i], out[i + 1], out[i + 2] = n.x, n.y, n.z
        if N == 4
            sign = data[i + 3]
            sign isa Real && !(sign isa Bool) && (sign == -1 || sign == 1) ||
                _gltfx_error("geometry tangent $(cld(i, N)) must have handedness -1 or 1")
            out[i + 3] = sign
        end
    end
    return length(w.accessors) - 1
end

const _GLTFX_MORPH_KINDS = (("morphPosition", "POSITION"), ("morphNormal", "NORMAL"),
                            ("morphTangent", "TANGENT"))

# (glTF target attribute, 0-based target) of a morph attribute name, or nothing.
function _gltfx_morph_slot(name::Symbol)
    s = String(name)
    for (prefix, gltf_name) in _GLTFX_MORPH_KINDS
        startswith(s, prefix) || continue
        digits = SubString(s, length(prefix) + 1)
        all(isdigit, digits) && !isempty(digits) || continue
        k = tryparse(Int, digits)
        k === nothing || return gltf_name, k
    end
    return nothing
end

const _GLTFX_PRIMITIVE_OBJECTS = Union{Mesh, SkinnedMesh, InstancedMesh, LineSegments,
                                       LineLoop, LineObject, PointsObject}
const _GLTFX_VERTEX_COLOR_MATERIALS = Union{MeshStandardMaterial, MeshPhysicalMaterial,
                                            MeshBasicMaterial, MeshPhongMaterial,
                                            MeshLambertMaterial}
# glTF vertex attribute semantics (GLTFExporter.js:1940-1941); a custom
# attribute whose upper-case name is one of these is not prefixed with `_`.
const _GLTFX_SEMANTIC = r"^(POSITION|NORMAL|TANGENT|TEXCOORD_\d+|COLOR_\d+|JOINTS_\d+|WEIGHTS_\d+)$"

# The glTF set index k of a two-component `:uv<k+1>` attribute with k >= 2
# (load_gltf's name for TEXCOORD_k), or nothing for any other attribute, which
# is then written as a custom attribute.
function _gltfx_uv_set(name::Symbol, attr)
    attr.item_size == 2 || return nothing
    m = match(r"^uv([1-9][0-9]{0,8})$", String(name))
    m === nothing && return nothing
    n = parse(Int, m.captures[1])
    return n >= 3 ? n - 1 : nothing
end

# A sparse semantic such as :uv999999999 must not expand to a billion
# dictionary entries. Limit only automatic padding, never explicit sets.
const _GLTFX_MAX_UV_GAPS = 16

function _gltfx_complete_uv_sets!(w::_GLTFExportWriter, attrs, n, highest, present)
    missing = highest + 1 - present
    missing == 0 && return
    missing <= _GLTFX_MAX_UV_GAPS ||
        _gltfx_error("TEXCOORD_$highest requires $missing missing UV sets; supply consecutive sets")
    # glTF 2.0 §3.7.2.1 requires continuous semantics. The renderers use
    # (0,0) for a missing primary UV and the primary UV for a missing :uv2.
    if !haskey(attrs, "TEXCOORD_0")
        # An accessor without a bufferView is implicitly filled with zeros.
        push!(w.accessors, Dict{String,Any}("componentType" => 5126, "type" => "VEC2", "count" => n))
        attrs["TEXCOORD_0"] = length(w.accessors) - 1
    end
    for k in 1:(highest - 1)
        get!(attrs, "TEXCOORD_$k", attrs["TEXCOORD_0"])
    end
end

function _gltfx_mode(obj)
    if obj isa InstancedMesh
        return Dict(:triangles => 4, :points => 0, :lines => 1, :line_loop => 2,
                    :line_strip => 3)[obj.draw_mode]
    end
    return obj isa Union{Mesh, SkinnedMesh} ? 4 : obj isa LineSegments ? 1 :
           obj isa LineLoop ? 2 : obj isa LineObject ? 3 : 0
end

# 1-based vertex indices when the draw range limits the geometry. A line list
# also needs indices if its implicit range ends with an unused vertex. The
# renderers draw only whole triangles and segment pairs.
function _gltfx_draw_range_indices(geo::BufferGeometry, mode::Int)
    if geo.draw_range === nothing
        mode == 1 && isodd(_draw_entry_count(geo)) || return nothing
        _validate_geometry_index_values(geo, "save_gltf", "indices")
    end
    entries = if mode == 4
        faces = _draw_face_range(geo)
        isempty(faces) ? (1:0) : ((3first(faces) - 2):(3last(faces)))
    else
        r = _draw_entry_range(geo)
        mode == 1 && isodd(length(r)) ? (first(r):(last(r) - 1)) : r
    end
    if geo.draw_range !== nothing && (isempty(entries) || (mode in (2, 3) && length(entries) == 1))
        _gltfx_error("the geometry draw range selects nothing to draw")
    end
    return isempty(geo.indices) ? entries : view(geo.indices, entries)
end

function _gltfx_geometry!(w::_GLTFExportWriter, geo::BufferGeometry, mode::Int,
                          vertex_colors::Bool, skip_skin_attributes::Bool, skin_bytes::Int=0)
    n = geo.n_vertices
    0 < n <= typemax(Int) ÷ 3 && length(geo.positions) == 3n ||
        _gltfx_error("geometry must have 3 position values for each of its $n vertices")
    indices = _gltfx_draw_range_indices(geo, mode)
    indices === nothing && !isempty(geo.indices) && (indices = geo.indices)
    count, source = indices === nothing ? (n, "vertex") : (length(indices), "index")
    _gltf_validate_primitive_cardinality(mode, count, source, _gltfx_error)
    # Check shapes before using any attribute length to reserve storage.
    isempty(geo.normals) || length(geo.normals) == 3n ||
        _gltfx_error("geometry normals do not match its vertices")
    isempty(geo.uvs) || length(geo.uvs) == 2n ||
        _gltfx_error("geometry uvs do not match its vertices")
    floats = length(geo.positions) + length(geo.normals) + length(geo.uvs)
    for (name, attr) in geo.attributes
        0 < attr.item_size <= typemax(Int) ÷ n && attr.item_size * n == length(attr.data) ||
            _gltfx_error("geometry attribute :$name does not match its vertices")
        name === :color && !vertex_colors && continue
        name in (:skinIndex, :skinWeight) && skip_skin_attributes && continue
        # Larger custom attributes are rejected below with a specific diagnostic.
        attr.item_size <= 4 && (floats += length(attr.data))
    end
    # Reserve the first primitive together. Let Vector grow geometrically
    # after that to avoid copying the scene for each successive primitive.
    if isempty(w.bin)
        index_bytes = indices === nothing ? 0 :
                      length(indices) * (n <= typemax(UInt16) ? sizeof(UInt16) : sizeof(UInt32))
        bytes = sizeof(Float32) * floats + index_bytes + mod(-index_bytes, 4) + skin_bytes
        sizehint!(w.bin, bytes)
    end
    attrs = Dict{String,Any}()
    attrs["POSITION"] = _gltfx_float_accessor!(w, geo.positions, 3, "POSITION";
                                               minmax=true, target=34962)
    if !isempty(geo.normals)
        attrs["NORMAL"] = _gltfx_direction_accessor!(w, geo.normals, Val(3))
    end
    if !isempty(geo.uvs)
        attrs["TEXCOORD_0"] = _gltfx_float_accessor!(w, geo.uvs, 2, "TEXCOORD_0"; target=34962)
    end
    uv_count = Int(!isempty(geo.uvs))
    highest_uv = uv_count - 1
    targets = Dict{Int,Dict{String,Any}}()
    for name in sort!(collect(keys(geo.attributes)))
        attr = geo.attributes[name]
        slot = _gltfx_morph_slot(name)
        if slot !== nothing
            gltf_name, k = slot
            attr.item_size == 3 || _gltfx_error("morph attribute :$name must have 3 components")
            t = get!(() -> Dict{String,Any}(), targets, k)
            haskey(t, gltf_name) && _gltfx_error("duplicate morph target $k $gltf_name attribute :$name")
            t[gltf_name] = _gltfx_float_accessor!(w, attr.data, 3, "morph attribute :$name";
                                                  minmax=gltf_name == "POSITION", target=34962)
        elseif name === :color
            attr.item_size in (3, 4) || _gltfx_error("colour attribute must have 3 or 4 components")
            # glTF loaders turn COLOR_0 into vertex colours (Diff3D load_gltf
            # and GLTFLoader.js assignFinalMaterial), so a mesh material that
            # ignores the attribute keeps it out of the file.
            vertex_colors || continue
            attrs["COLOR_0"] = _gltfx_float_accessor!(w, attr.data, attr.item_size, "COLOR_0";
                                                      target=34962, unit_range=true)
        elseif name === :uv2
            attr.item_size == 2 || _gltfx_error("uv2 attribute must have 2 components")
            uv_count += 1
            highest_uv = max(highest_uv, 1)
            attrs["TEXCOORD_1"] = _gltfx_float_accessor!(w, attr.data, 2, "TEXCOORD_1";
                                                         target=34962)
        elseif (uv_set = _gltfx_uv_set(name, attr)) !== nothing
            # The n-th texture coordinate set :uv<n> (load_gltf's name for
            # TEXCOORD_<n-1>), written under that semantic as GLTFExporter
            # writes three.js uv2/uv3 (GLTFExporter.js:1906-1914).
            uv_count += 1
            highest_uv = max(highest_uv, uv_set)
            gltf_name = "TEXCOORD_$uv_set"
            haskey(attrs, gltf_name) &&
                _gltfx_error("geometry attributes map to the same glTF attribute $gltf_name")
            attrs[gltf_name] = _gltfx_float_accessor!(w, attr.data, 2, gltf_name; target=34962)
        elseif name === :tangent
            attr.item_size == 4 || _gltfx_error("tangent attribute must have 4 components")
            attrs["TANGENT"] = _gltfx_direction_accessor!(w, attr.data, Val(4))
        elseif name === :skinIndex || name === :skinWeight
            # A SkinnedMesh writes its own skin_indices/skin_weights; on other
            # objects these are the JOINTS_0/WEIGHTS_0 data load_gltf keeps.
            skip_skin_attributes && continue
            attr.item_size == 4 || _gltfx_error("$name attribute must have 4 components")
            if name === :skinIndex
                attrs["JOINTS_0"] = _gltfx_joint_accessor!(w, attr.data, 0)
            else
                attrs["WEIGHTS_0"] = _gltfx_float_accessor!(w, attr.data, 4, "WEIGHTS_0";
                                                            target=34962)
            end
        else
            # Custom attribute (GLTFExporter.js:1936-1943): upper-cased and
            # prefixed with `_`; load_gltf(path; custom_attributes=true) and
            # GLTFLoader read it back under the lower-cased glTF name.
            gltf_name = uppercase(String(name))
            occursin(_GLTFX_SEMANTIC, gltf_name) &&
                _gltfx_error("geometry attribute :$name would be written as the glTF semantic $gltf_name; rename it")
            startswith(gltf_name, "_") || (gltf_name = "_" * gltf_name)
            haskey(attrs, gltf_name) &&
                _gltfx_error("geometry attributes map to the same glTF attribute $gltf_name")
            1 <= attr.item_size <= 4 ||
                _gltfx_error("geometry attribute :$name has $(attr.item_size) components; glTF vertex attributes have 1 to 4")
            attrs[gltf_name] = _gltfx_float_accessor!(w, attr.data, attr.item_size,
                                                      "geometry attribute :$name"; target=34962)
        end
    end
    _gltfx_complete_uv_sets!(w, attrs, n, highest_uv, uv_count)
    haskey(attrs, "JOINTS_0") == haskey(attrs, "WEIGHTS_0") ||
        _gltfx_error("geometry needs both :skinIndex and :skinWeight")
    # Geometry groups only select materials when an object has a material
    # array (GLTFExporter.js:2117-2118); Diff3D objects have one material, so
    # the groups are not written.
    index_accessor = indices === nothing ? nothing : _gltfx_index_accessor!(w, indices, n)
    target_indices = 0:(length(targets) - 1)
    for k in target_indices
        haskey(targets, k) || _gltfx_error("morph target $k has no attributes")
        # The base TANGENT may be visited after its morph deltas.
        for semantic in keys(targets[k])
            haskey(attrs, semantic) ||
                _gltfx_error("morph target $k requires a base $semantic attribute")
        end
    end
    return _GLTFGeometryRecord(attrs, index_accessor, Dict{String,Any}[targets[k] for k in target_indices])
end

function _gltfx_mesh!(w::_GLTFExportWriter, obj)
    geo = obj.geometry
    geo isa BufferGeometry || _gltfx_error("$(obj.name) has no BufferGeometry")
    obj isa Mesh && obj.flat_shading === true &&
        _gltfx_error("flat_shading=true cannot be exported; give the geometry face normals instead")
    mode, mat = _gltfx_mode(obj), obj.material
    skinned = obj isa SkinnedMesh
    vertex_colors = has_attribute(geo, :color) &&
                    (!(mat isa _GLTFX_VERTEX_COLOR_MATERIALS) || mat.vertex_colors)
    skip_skin_attributes = skinned && (has_attribute(geo, :skinIndex) || has_attribute(geo, :skinWeight))
    # Within one export, the geometry and its draw range are shared by identity.
    # The mode and the emitted attribute set determine which accessors can be reused.
    geometry = get!(w.geometry_records, (geo, mode, vertex_colors, skip_skin_attributes)) do
        # A skin adds four weights and up to four UInt16 joint codes per
        # vertex, plus a 4x4 inverse bind matrix for each bone.
        skin_bytes = if skinned && isempty(w.bin)
            4 * length(obj.skin_weights) * sizeof(Float32) +
                4 * length(obj.skin_indices) * sizeof(UInt16) +
                16 * length(obj.skeleton.bones) * sizeof(Float32)
        else
            0
        end
        _gltfx_geometry!(w, geo, mode, vertex_colors, skip_skin_attributes, skin_bytes)
    end
    ntargets = length(geometry.targets)
    obj isa InstancedMesh && ntargets > 0 &&
        _gltfx_error("instanced meshes with morph targets cannot be exported; EXT_mesh_gpu_instancing loaders reject them")
    attrs = geometry.attributes
    if skinned
        _validate_skinned_mesh(obj, "save_gltf SkinnedMesh")
        attrs = copy(attrs)
        # The NTuple vector already has the packed VEC4 layout.
        attrs["JOINTS_0"] = _gltfx_joint_accessor!(w, reinterpret(Int, obj.skin_indices), 1)
        attrs["WEIGHTS_0"] = _gltfx_skin_weights!(w, obj)
    end
    material, uv_set = _gltfx_material!(w, mat)
    if uv_set >= 0
        # With neither UV set the CPU ignores maps. Supplying zeros here
        # would activate them and change the rendered material on reload.
        _has_primary_uvs(geo) || has_attribute(geo, :uv2) ||
            _gltfx_error("a textured material requires geometry with :uv or :uv2")
        if uv_set == 1 && !haskey(attrs, "TEXCOORD_1")
            # Only this primitive needs the alias. Keep the geometry cache
            # unchanged for siblings using a different material.
            attrs === geometry.attributes && (attrs = copy(attrs))
            attrs["TEXCOORD_1"] = attrs["TEXCOORD_0"]
        end
    end
    prim = Dict{String,Any}("attributes" => attrs, "mode" => mode, "material" => material)
    geometry.indices === nothing || (prim["indices"] = geometry.indices)
    ntargets == 0 || (prim["targets"] = geometry.targets)
    mesh = Dict{String,Any}("primitives" => Any[prim])
    influences = hasproperty(obj, :morph_target_influences) ? obj.morph_target_influences : Float64[]
    if !isempty(influences)
        length(influences) == ntargets ||
            _gltfx_error("$(length(influences)) morph influences for $ntargets morph targets")
        all(isfinite, influences) || _gltfx_error("morph influences must be finite")
        any(!iszero, influences) && (mesh["weights"] = Float64.(influences))
    end
    names = hasproperty(obj, :morph_target_names) ? obj.morph_target_names : String[]
    if !isempty(names)
        length(names) == ntargets ||
            _gltfx_error("$(length(names)) morph target names for $ntargets morph targets")
        # GLTFExporter.js:2086-2090
        mesh["extras"] = Dict{String,Any}("targetNames" => collect(String, names))
    end
    w.morph_counts[obj] = ntargets
    push!(w.meshes, mesh)
    return length(w.meshes) - 1
end

# ---- cameras, lights, instancing ----

# Rotation (as a unit quaternion) whose -Z axis points along `direction` and
# whose +Y axis lies towards `up`, the orientation glTF cameras and lights
# look along (glTF 2.0 §3.10, KHR_lights_punctual).
function _gltfx_look_quaternion(direction::Vec3, up::Vec3)
    view = mat4_look_at(Vec3(0.0, 0.0, 0.0), direction, up)
    return quat_normalize(quat_from_rotation_matrix(mat4_transpose(view)))
end

function _gltfx_camera!(w::_GLTFExportWriter, cam)
    cam.view === nothing || !cam.view.enabled ||
        _gltfx_error("$(nameof(typeof(cam))) view offsets cannot be exported")
    zoom = cam.zoom
    def = if cam isa PerspectiveCamera
        cam.film_offset == 0.0 ||
            _gltfx_error("PerspectiveCamera film_offset cannot be exported")
        # three.js PerspectiveCamera.updateProjectionMatrix divides the
        # half-height by zoom, which is the projection of this field of view.
        yfov = zoom == 1.0 ? cam.fov : 2 * atan(tan(cam.fov / 2) / zoom)
        p = Dict{String,Any}("yfov" => yfov, "znear" => cam.near, "aspectRatio" => cam.aspect)
        # An infinite far plane is glTF's infinite projection (no zfar).
        isfinite(cam.far) && (p["zfar"] = cam.far)
        Dict{String,Any}("type" => "perspective", "perspective" => p)
    else
        # glTF xmag and ymag are half extents of a view centred on the axis
        # (glTF 2.0 §3.10.3; load_gltf builds left = -xmag). GLTFExporter.js:2268
        # writes right * 2, which GLTFLoader reads back as twice the width.
        (cam.left == -cam.right && cam.bottom == -cam.top) ||
            _gltfx_error("OrthographicCamera must be symmetric (left == -right, bottom == -top) to be exported")
        xmag, ymag = cam.right / zoom, cam.top / zoom
        (xmag > 0.0 && ymag > 0.0) ||
            _gltfx_error("OrthographicCamera right and top must be positive to be exported")
        Dict{String,Any}("type" => "orthographic",
                         "orthographic" => Dict{String,Any}("xmag" => xmag, "ymag" => ymag,
                                                            "znear" => cam.near,
                                                            "zfar" => cam.far))
    end
    push!(w.cameras, def)
    return length(w.cameras) - 1
end

function _gltfx_light!(w::_GLTFExportWriter, light)
    def = Dict{String,Any}("color" => _gltfx_unit_color(light.color, "light colour"),
                           "intensity" => light.intensity)
    isempty(light.name) || (def["name"] = light.name)
    if light isa DirectionalLight
        def["type"] = "directional"
    else
        light.ies_profile === nothing ||
            _gltfx_error("IES light profiles cannot be exported")
        # glTF punctual lights fall off with the inverse square (decay 2);
        # GLTFExporter.js:2908-2913 warns and drops other decays.
        light.decay == 2.0 ||
            _gltfx_error("light decay $(light.decay) cannot be exported; glTF lights use decay 2")
        light.distance >= 0.0 || _gltfx_error("light distance must be non-negative")
        light.distance > 0.0 && (def["range"] = light.distance)
        if light isa PointLight
            def["type"] = "point"
        else
            def["type"] = "spot"
            0.0 < light.angle <= pi / 2 ||
                _gltfx_error("SpotLight angle $(light.angle) is outside glTF's (0, π/2]")
            0.0 <= light.penumbra <= 1.0 ||
                _gltfx_error("SpotLight penumbra $(light.penumbra) is outside [0, 1]")
            # GLTFExporter.js:2903-2904
            def["spot"] = Dict{String,Any}("innerConeAngle" => (1.0 - light.penumbra) * light.angle,
                                           "outerConeAngle" => light.angle)
        end
    end
    push!(w.lights, def)
    _gltfx_use_extension!(w, "KHR_lights_punctual")
    return length(w.lights) - 1
end

# Node rotation of a camera or light aimed through `target`. A camera's target
# and up are in its parent frame, and the rotation is the look-at rotation
# Diff3D itself derives from them (cameras.jl _sync_camera_rotation_from_view!).
# A light's target is a world point; the rotation points the node's -Z (scaled
# by the node's own z scale, as the loaded rotation-driven light reads it) at
# it from the parent frame.
function _gltfx_aim_quaternion(obj)
    if obj isa AbstractCamera
        d = obj.target - obj.position
        iszero(d.x) && iszero(d.y) && iszero(d.z) &&
            _gltfx_error("$(nameof(typeof(obj))) target equals its position, so it has no view direction")
        return _gltfx_look_quaternion(d, obj.up)
    end
    world = obj.target - _light_world_position(obj)
    iszero(world.x) && iszero(world.y) && iszero(world.z) &&
        _gltfx_error("$(nameof(typeof(obj))) target equals its position, so it has no direction")
    parent = get_parent(obj)
    local_dir = parent === nothing ? world :
        mat4_transform_direction(mat4_inverse(compute_world_matrix(parent)), world)
    sz = obj.scale.z
    sz == 0.0 && _gltfx_error("$(nameof(typeof(obj))) with zero z scale has no direction")
    local_dir = normalize(sz > 0.0 ? local_dir : -local_dir)
    return _gltfx_look_quaternion(local_dir, _safe_up(local_dir))
end

# Translation, rotation and scale of an affine instance matrix with
# orthogonal axes (glTF EXT_mesh_gpu_instancing stores TRS per instance).
function _gltfx_instance_trs(M::Mat4{Float64}, i::Int)
    e = M.e
    tol = 1.0e-12 * max(1.0, maximum(abs, e))
    (abs(e[4]) <= tol && abs(e[8]) <= tol && abs(e[12]) <= tol && abs(e[16] - 1.0) <= tol) ||
        _gltfx_error("instance matrix $i is not affine")
    cols = (Vec3(e[1], e[2], e[3]), Vec3(e[5], e[6], e[7]), Vec3(e[9], e[10], e[11]))
    for (a, b) in ((1, 2), (1, 3), (2, 3))
        na, nb = norm(cols[a]), norm(cols[b])
        (na == 0.0 || nb == 0.0 || abs(dot(cols[a], cols[b])) <= 1.0e-9 * na * nb) ||
            _gltfx_error("instance matrix $i has sheared axes, which glTF TRS cannot store")
    end
    position, euler, scale = _gltf_decompose(M)
    q = quat_normalize(quat_from_euler(euler.x, euler.y, euler.z; order=euler.order))
    return position, q, scale
end

function _gltfx_instancing!(w::_GLTFExportWriter, node::Dict{String,Any}, obj::InstancedMesh)
    _validate_instanced_mesh(obj, "save_gltf InstancedMesh")
    count = length(obj.instance_matrices)
    count > 0 || _gltfx_error("an InstancedMesh with no instances cannot be exported")
    t = Float64[]; r = Float64[]; s = Float64[]
    for (i, M) in enumerate(obj.instance_matrices)
        p, q, sc = _gltfx_instance_trs(M, i)
        append!(t, (p.x, p.y, p.z)); append!(r, (q.x, q.y, q.z, q.w)); append!(s, (sc.x, sc.y, sc.z))
    end
    # GLTFExporter.js:3565-3592 writes all three; no bufferView target.
    attrs = Dict{String,Any}("TRANSLATION" => _gltfx_float_accessor!(w, t, 3, "instance translation"),
                             "ROTATION" => _gltfx_float_accessor!(w, r, 4, "instance rotation"),
                             "SCALE" => _gltfx_float_accessor!(w, s, 3, "instance scale"))
    if any(c -> c != Color3(1.0, 1.0, 1.0), obj.instance_colors)
        attrs["_COLOR_0"] = _gltfx_float_accessor!(
            w, [x for c in obj.instance_colors for x in (c.r, c.g, c.b)], 3, "instance colour")
    end
    get!(() -> Dict{String,Any}(), node, "extensions")["EXT_mesh_gpu_instancing"] =
        Dict{String,Any}("attributes" => attrs)
    _gltfx_use_extension!(w, "EXT_mesh_gpu_instancing"; required=true)
    return node
end

# ---- nodes ----

const _GLTFX_NODE_OBJECTS = Union{Group, Object3D, Bone, _GLTFX_PRIMITIVE_OBJECTS,
                                  PerspectiveCamera, OrthographicCamera,
                                  DirectionalLight, PointLight, SpotLight}

function _gltfx_node!(w::_GLTFExportWriter, obj)
    obj isa _GLTFX_NODE_OBJECTS ||
        _gltfx_error("$(nameof(typeof(obj))) objects cannot be exported; it writes groups, bones, meshes, lines, points, cameras and directional, point and spot lights")
    _validate_object_transform(obj)
    pivot = _object_pivot(obj)
    pivot === nothing || return _gltfx_pivot_node!(w, obj, pivot)
    node = Dict{String,Any}()
    push!(w.nodes, node)
    idx = length(w.nodes) - 1
    w.node_index[obj] = idx
    isempty(obj.name) || (node["name"] = obj.name)
    extras = _gltfx_user_extras(obj)
    extras === nothing || (node["extras"] = extras)
    p, r, s = obj.position, obj.rotation, obj.scale
    (p.x, p.y, p.z) == (0.0, 0.0, 0.0) || (node["translation"] = Float64[p.x, p.y, p.z])
    aimed = obj isa Union{AbstractCamera, DirectionalLight, SpotLight} && !obj.rotation_driven
    if aimed
        any(is_visible, get_children(obj)) &&
            _gltfx_error("$(nameof(typeof(obj))) aimed by its target cannot have exported children; set rotation_driven=true")
        q = _gltfx_aim_quaternion(obj)
        node["rotation"] = Float64[q.x, q.y, q.z, q.w]
    elseif (r.x, r.y, r.z) != (0.0, 0.0, 0.0)
        q = quat_normalize(quat_from_euler(r.x, r.y, r.z; order=r.order))
        node["rotation"] = Float64[q.x, q.y, q.z, q.w]
    end
    (s.x, s.y, s.z) == (1.0, 1.0, 1.0) || (node["scale"] = Float64[s.x, s.y, s.z])
    if obj isa _GLTFX_PRIMITIVE_OBJECTS
        node["mesh"] = _gltfx_mesh!(w, obj)
        obj isa SkinnedMesh && push!(w.skinned, (obj, idx))
        obj isa InstancedMesh && _gltfx_instancing!(w, node, obj)
    elseif obj isa AbstractCamera
        node["camera"] = _gltfx_camera!(w, obj)
    elseif obj isa AbstractLight
        node["extensions"] = Dict{String,Any}(
            "KHR_lights_punctual" => Dict{String,Any}("light" => _gltfx_light!(w, obj)))
    end
    children = Int[]
    for child in get_children(obj)
        # GLTFExporter's default onlyVisible: hidden objects are left out.
        is_visible(child) || continue
        push!(children, _gltfx_node!(w, child))
    end
    isempty(children) || (node["children"] = children)
    return idx
end

# GLTFExporter._processNodeWithPivotAsync (GLTFExporter.js:2570-2685): a
# container node holds position + pivot, the rotation and the scale, with
# `extras.pivot` for GLTFLoader to rebuild the pivot (GLTFLoader.js:4309-4329);
# its one child holds -pivot, the mesh or camera, and the object's children,
# so container * child = T(position) T(pivot) R S T(-pivot). Animations
# target the container. Node types whose glTF data three.js would attach to
# the wrong one of the two nodes (skins, joints, instancing, lights), and
# target-aimed cameras, are refused.
function _gltfx_pivot_node!(w::_GLTFExportWriter, obj, pivot::Vec3{Float64})
    kind = nameof(typeof(obj))
    obj isa Union{SkinnedMesh, Bone, InstancedMesh, AbstractLight} &&
        _gltfx_error("$kind with a pivot cannot be exported; glTF pivot containers hold meshes, lines, points, cameras and groups")
    obj isa AbstractCamera && !obj.rotation_driven &&
        _gltfx_error("$kind aimed by its target cannot have a pivot; set rotation_driven=true")
    container = Dict{String,Any}()
    push!(w.nodes, container)
    idx = length(w.nodes) - 1
    w.node_index[obj] = idx
    isempty(obj.name) || (container["name"] = obj.name)
    p, r, s = obj.position, obj.rotation, obj.scale
    t = (p.x + pivot.x, p.y + pivot.y, p.z + pivot.z)
    t == (0.0, 0.0, 0.0) || (container["translation"] = Float64[t...])
    if (r.x, r.y, r.z) != (0.0, 0.0, 0.0)
        q = quat_normalize(quat_from_euler(r.x, r.y, r.z; order=r.order))
        container["rotation"] = Float64[q.x, q.y, q.z, q.w]
    end
    (s.x, s.y, s.z) == (1.0, 1.0, 1.0) || (container["scale"] = Float64[s.x, s.y, s.z])
    # three.js then replaces these extras by the user data (serializeUserData),
    # losing the pivot on reload; the user data is merged in here instead.
    extras = _gltfx_user_extras(obj)
    extras === nothing && (extras = Dict{String,Any}())
    haskey(extras, "pivot") &&
        _gltfx_error("$kind $(repr(obj.name)) has a pivot and a user_data entry \"pivot\"; its glTF pivot container stores the pivot under that extras key")
    extras["pivot"] = Float64[pivot.x, pivot.y, pivot.z]
    container["extras"] = extras
    child = Dict{String,Any}()
    (pivot.x, pivot.y, pivot.z) == (0.0, 0.0, 0.0) ||
        (child["translation"] = Float64[-pivot.x, -pivot.y, -pivot.z])
    if obj isa _GLTFX_PRIMITIVE_OBJECTS
        child["mesh"] = _gltfx_mesh!(w, obj)
    elseif obj isa AbstractCamera
        child["camera"] = _gltfx_camera!(w, obj)
    end
    push!(w.nodes, child)
    child_idx = length(w.nodes) - 1
    children = Int[]
    for grandchild in get_children(obj)
        is_visible(grandchild) || continue
        push!(children, _gltfx_node!(w, grandchild))
    end
    isempty(children) || (child["children"] = children)
    container["children"] = Int[child_idx]
    return idx
end

# glTF skins of the exported skinned meshes (GLTFExporter.js:2412-2451): the
# joints are the skeleton's bone nodes and inverseBindMatrices[i] =
# boneInverse[i] * bindMatrix, so an attached skin poses the same vertices.
function _gltfx_skins!(w::_GLTFExportWriter)
    for (sm, node_idx) in w.skinned
        sm.bind_mode === :attached ||
            _gltfx_error("detached skinned meshes cannot be exported; glTF skins are attached")
        joints = Int[]
        for bone in sm.skeleton.bones
            j = get(w.node_index, bone, nothing)
            j === nothing &&
                _gltfx_error("skeleton bone $(repr(bone.name)) of $(repr(sm.name)) is not exported")
            push!(joints, j)
        end
        isempty(joints) && _gltfx_error("a skinned mesh needs at least one bone")
        ibm = Float64[]
        for inverse in sm.skeleton.bind_inverses
            e = (inverse * sm.bind_matrix).e
            tol = 1.0e-9 * max(1.0, maximum(abs, e))
            (abs(e[4]) <= tol && abs(e[8]) <= tol && abs(e[12]) <= tol &&
             abs(e[16] - 1.0) <= tol) ||
                _gltfx_error("inverse bind matrices must be affine")
            # The fourth row is written exactly [0, 0, 0, 1], as glTF requires.
            append!(ibm, (e[1], e[2], e[3], 0.0, e[5], e[6], e[7], 0.0,
                          e[9], e[10], e[11], 0.0, e[13], e[14], e[15], 1.0))
        end
        push!(w.skins, Dict{String,Any}(
            "joints" => joints,
            "inverseBindMatrices" => _gltfx_float_accessor!(w, ibm, 16, "inverse bind matrices")))
        w.nodes[node_idx + 1]["skin"] = length(w.skins) - 1
    end
    return w
end

# ---- animations ----

function _gltfx_times(times::Vector{Float64})
    for i in 2:length(times)
        times[i] > times[i - 1] || _gltfx_error("animation times must be strictly increasing")
    end
    return times
end

_gltfx_quat(q) = (q.x, q.y, q.z, q.w)
_gltfx_vec3(v) = (v.x, v.y, v.z)

function _gltfx_flat(values, f)
    out = Float64[]
    for v in values
        append!(out, f(v))
    end
    return out
end

# glTF CUBICSPLINE output: in-tangent, value, out-tangent per keyframe.
function _gltfx_cubic(ins, vals, outs, f)
    out = Float64[]
    for k in eachindex(vals)
        append!(out, f(ins[k])); append!(out, f(vals[k])); append!(out, f(outs[k]))
    end
    return out
end

function _gltfx_check_weights(values, count::Int)
    for v in values
        length(v) == count || _gltfx_error("morph weight keyframes need $count values each")
    end
    return nothing
end

# Value of a linear or step keyframe sequence at `t`, holding the end values
# outside the keyframes (three.js LinearInterpolant / DiscreteInterpolant).
function _gltfx_sample(times::Vector{Float64}, values::Vector, t::Float64, step::Bool)
    t <= times[1] && return values[1]
    t >= times[end] && return values[end]
    j = searchsortedlast(times, t)
    times[j] == t && return values[j]
    step && return values[j]
    a = (t - times[j]) / (times[j + 1] - times[j])
    return values[j] .* (1 - a) .+ values[j + 1] .* a
end

# 1-based morph target a scalar `morph_target_influences` track drives.
function _gltfx_morph_track_index(w::_GLTFExportWriter, track::NumberKeyframeTrack)
    count = get(w.morph_counts, track.target, 0)
    count > 0 || _gltfx_error("a morph weights track targets an object without morph targets")
    k = if isempty(track.morph_name)
        track.component
    else
        names = hasproperty(track.target, :morph_target_names) ? track.target.morph_target_names : String[]
        something(findfirst(==(track.morph_name), names), 0)
    end
    1 <= k <= count ||
        _gltfx_error("a morph influence track names target $(isempty(track.morph_name) ? k : repr(track.morph_name)), which its object does not have")
    return k, count
end

# GLTFExporter.Utils.mergeMorphTargetTracks (GLTFExporter.js:3695-3798): the
# per-target scalar tracks of one object become one weights track. The first
# track gives the keyframes (other targets 0) and its interpolation; each
# later track writes its value at every merged keyframe, then inserts its own
# keyframes (de-duplicated within 1 ms, GLTFExporter.js:3611-3693) with the
# merged track's values interpolated there.
function _gltfx_merge_morph_tracks(w::_GLTFExportWriter, tracks)
    out = Any[]
    merged = IdDict{Any,Int}()
    for track in tracks
        if !(track isa NumberKeyframeTrack && track.property === :morph_target_influences)
            push!(out, track)
            continue
        end
        track.interpolation === :cubic &&
            _gltfx_error("smooth (:cubic) morph influence tracks cannot be exported; glTF has LINEAR, STEP and CUBICSPLINE")
        track.interpolation === :bezier && _gltfx_error(_GLTFX_BEZIER_TRACK_MESSAGE)
        k, count = _gltfx_morph_track_index(w, track)
        _gltfx_times(track.times)
        step = track.interpolation === :step
        slot = get(merged, track.target, nothing)
        if slot === nothing
            values = [zeros(count) for _ in track.times]
            for j in eachindex(track.times)
                values[j][k] = track.values[j]
            end
            push!(out, (target=track.target, times=copy(track.times), values=values,
                        step=step))
            merged[track.target] = length(out)
            continue
        end
        m = out[slot]
        for j in eachindex(m.times)
            m.values[j][k] = _gltfx_sample(track.times, track.values, m.times[j], step)
        end
        for j in eachindex(track.times)
            t = track.times[j]
            at = findfirst(x -> abs(x - t) < 0.001, m.times)
            if at === nothing
                value = copy(_gltfx_sample(m.times, m.values, t, m.step))
                at = searchsortedfirst(m.times, t)
                insert!(m.times, at, t)
                insert!(m.values, at, value)
            end
            m.values[at][k] = track.values[j]
        end
    end
    return Any[t isa NamedTuple ?
               MorphWeightsKeyframeTrack(t.target, :morph_target_influences, t.times, t.values;
                                         interpolation=t.step ? :step : :linear) : t
               for t in out]
end

# three.js r186 GLTFExporter.processAnimation (GLTFExporter.js:2352-2374)
# writes every track that is neither discrete nor a glTF cubic spline as
# LINEAR with its key values, so a Bezier track's curve would silently become
# a polyline; Diff3D raises instead, as it does for InterpolateSmooth.
const _GLTFX_BEZIER_TRACK_MESSAGE =
    "Bezier (:bezier) tracks cannot be exported; glTF has LINEAR, STEP and CUBICSPLINE " *
    "(three.js GLTFExporter writes them as LINEAR, dropping the tangents); pass " *
    "bezier=:resample to write them as linear keys sampled 30 times a second"

# save_gltf(...; bezier=:resample): a Bezier track sampled into a linear one.
# Each segment between keys is cut into ceil(dt * 30) equal steps, so the keys
# stay and samples are at most 1/30 s apart. The tangents are not written:
# glTF has no Bezier interpolation.
const _GLTFX_BEZIER_SAMPLES_PER_SECOND = 30

# A resampled track holds at most this many keys (2^24, over six days at 30
# keys a second): a guard against key times far apart, whose samples would
# otherwise fill memory before the export fails.
const _GLTFX_BEZIER_MAX_SAMPLES = 2^24

function _gltfx_resample_times(times::Vector{Float64})
    total = 1.0
    for i in 2:length(times)
        total += max(1.0, ceil((times[i] - times[i - 1]) * _GLTFX_BEZIER_SAMPLES_PER_SECOND))
    end
    total <= _GLTFX_BEZIER_MAX_SAMPLES || _gltfx_error(
        "bezier=:resample would write $(total) keys for one track (at most " *
        "$(_GLTFX_BEZIER_MAX_SAMPLES)); its keys span $(times[end] - times[1]) seconds")
    out = Float64[times[1]]
    for i in 2:length(times)
        t0, t1 = times[i - 1], times[i]
        n = max(1, ceil(Int, (t1 - t0) * _GLTFX_BEZIER_SAMPLES_PER_SECOND))
        for k in 1:(n - 1)
            push!(out, t0 + (t1 - t0) * k / n)
        end
        push!(out, t1)
    end
    return out
end

_gltfx_resample_track(track) = track
_gltfx_resample_track(track::KeyframeTrack) = track.interpolation === :bezier ?
    (ts = _gltfx_resample_times(track.times);
     KeyframeTrack(track.target, track.property, ts,
                   Vec3{Float64}[sample_track(track, t) for t in ts], :linear)) : track
_gltfx_resample_track(track::NumberKeyframeTrack) = track.interpolation === :bezier ?
    (ts = _gltfx_resample_times(track.times);
     NumberKeyframeTrack(track.target, track.property, track.component, ts,
                         Float64[sample_track(track, t) for t in ts], :linear,
                         track.morph_name)) : track
_gltfx_resample_track(track::MorphWeightsKeyframeTrack) = track.interpolation === :bezier ?
    (ts = _gltfx_resample_times(track.times);
     MorphWeightsKeyframeTrack(track.target, track.property, ts,
                               Vector{Float64}[collect(Float64, sample_track(track, t)) for t in ts];
                               interpolation=:linear)) : track

function _gltfx_bezier_clips(animations::AbstractVector{AnimationClip}, bezier)
    bezier === :error && return animations
    bezier === :resample || _gltfx_error("bezier must be :error or :resample, got $(repr(bezier))")
    return AnimationClip[any(t -> !(t isa NamedKeyframeTrack) && hasproperty(t, :interpolation) &&
                                  t.interpolation === :bezier, clip.tracks) ?
                         _clip_with(clip, clip.name, clip.duration,
                                    AbstractKeyframeTrack[_gltfx_resample_track(t) for t in clip.tracks]) :
                         clip for clip in animations]
end

# glTF animation path, sampler interpolation, output values and their
# component count for one track.
function _gltfx_track_output(w::_GLTFExportWriter, track)
    if track isa KeyframeTrack
        track.property in (:position, :scale) ||
            _gltfx_error("KeyframeTrack property :$(track.property) cannot be exported")
        track.interpolation === :cubic &&
            _gltfx_error("smooth (:cubic) KeyframeTracks cannot be exported; glTF has LINEAR, STEP and CUBICSPLINE")
        track.interpolation === :bezier && _gltfx_error(_GLTFX_BEZIER_TRACK_MESSAGE)
        return track.property === :position ? "translation" : "scale",
               track.interpolation === :step ? "STEP" : "LINEAR",
               _gltfx_flat(track.values, _gltfx_vec3), 3
    elseif track isa QuaternionKeyframeTrack
        track.property in (:rotation, :quaternion) ||
            _gltfx_error("QuaternionKeyframeTrack property :$(track.property) cannot be exported")
        return "rotation", track.interpolation === :step ? "STEP" : "LINEAR",
               _gltfx_flat(track.values, _gltfx_quat), 4
    elseif track isa CubicSplineKeyframeTrack
        track.property in (:position, :scale) ||
            _gltfx_error("CubicSplineKeyframeTrack property :$(track.property) cannot be exported")
        return track.property === :position ? "translation" : "scale", "CUBICSPLINE",
               _gltfx_cubic(track.in_tangents, track.values, track.out_tangents, _gltfx_vec3), 3
    elseif track isa CubicSplineQuaternionKeyframeTrack
        track.property in (:rotation, :quaternion) ||
            _gltfx_error("CubicSplineQuaternionKeyframeTrack property :$(track.property) cannot be exported")
        return "rotation", "CUBICSPLINE",
               _gltfx_cubic(track.in_tangents, track.values, track.out_tangents, _gltfx_quat), 4
    elseif track isa Union{MorphWeightsKeyframeTrack, CubicSplineMorphWeightsKeyframeTrack}
        count = get(w.morph_counts, track.target, 0)
        count > 0 || _gltfx_error("a morph weights track targets an object without morph targets")
        _gltfx_check_weights(track.values, count)
        if track isa MorphWeightsKeyframeTrack
            track.interpolation === :bezier && _gltfx_error(_GLTFX_BEZIER_TRACK_MESSAGE)
            return "weights", track.interpolation === :step ? "STEP" : "LINEAR",
                   _gltfx_flat(track.values, identity), 1
        end
        _gltfx_check_weights(track.in_tangents, count)
        _gltfx_check_weights(track.out_tangents, count)
        return "weights", "CUBICSPLINE",
               _gltfx_cubic(track.in_tangents, track.values, track.out_tangents, identity), 1
    elseif track isa NumberKeyframeTrack
        _gltfx_error("NumberKeyframeTrack property :$(track.property) cannot be exported; glTF animates translation, rotation, scale and morph weights")
    elseif track isa Union{BooleanKeyframeTrack,StringKeyframeTrack}
        _gltfx_error("$(nameof(typeof(track))) property :$(track.property) cannot be exported; glTF animates translation, rotation, scale and morph weights (three.js GLTFExporter skips the track with a warning)")
    end
    _gltfx_error("$(nameof(typeof(track))) cannot be exported")
end

function _gltfx_animation(w::_GLTFExportWriter, clip::AnimationClip)
    isempty(clip.tracks) && _gltfx_error("animation $(repr(clip.name)) has no tracks")
    clip.blend_mode === :normal ||
        _gltfx_error("animation $(repr(clip.name)) is additive, which glTF cannot store")
    for track in clip.tracks
        track isa NamedKeyframeTrack && _gltfx_error(
            "animation $(repr(clip.name)) has the name-based track $(repr(track.name)); " *
            "bind the clip to the exported scene with clip_bind")
        track.target isa MaterialSlot && _gltfx_error(
            "animation $(repr(clip.name)) animates one material of a multi-material object " *
            "(MaterialSlot), which glTF cannot address")
    end
    samplers = Any[]
    channels = Any[]
    targeted = Set{Tuple{Int,String}}()
    for track in _gltfx_merge_morph_tracks(w, clip.tracks)
        node = get(w.node_index, track.target, nothing)
        node === nothing &&
            _gltfx_error("animation $(repr(clip.name)) targets an object that is not exported")
        path, interpolation, output, ncomp = _gltfx_track_output(w, track)
        # The container of a pivoted node holds position + pivot and no mesh.
        _object_pivot(track.target) !== nothing && path in ("translation", "weights") &&
            _gltfx_error("animation $(repr(clip.name)) animates the $path of an object with a pivot, which its glTF pivot container cannot store")
        # glTF 2.0 §5.5: a node and path are animated by at most one channel.
        (node, path) in targeted &&
            _gltfx_error("animation $(repr(clip.name)) animates the $path of one object twice")
        push!(targeted, (node, path))
        input = _gltfx_float_accessor!(w, _gltfx_times(track.times), 1, "animation input";
                                       minmax=true)
        out = _gltfx_float_accessor!(w, output, ncomp, "animation output")
        push!(samplers, Dict{String,Any}("input" => input, "output" => out,
                                         "interpolation" => interpolation))
        push!(channels, Dict{String,Any}("sampler" => length(samplers) - 1,
                                         "target" => Dict{String,Any}("node" => node,
                                                                      "path" => path)))
    end
    anim = Dict{String,Any}("samplers" => samplers, "channels" => channels)
    isempty(clip.name) || (anim["name"] = clip.name)
    return anim
end

# ---- JSON and document ----

# GLTFExporter.serializeUserData (GLTFExporter.js:772-806): a node's non-empty
# user data becomes its `extras` (a new top-level dictionary; nested values
# are written as they are). three.js drops user data JSON cannot hold with a
# warning; here it raises.
function _gltfx_user_extras(obj::AbstractObject3D)
    state = _object3d_state(obj)
    data = state === nothing ? nothing : (@atomic state.user_data)
    (data === nothing || isempty(data)) && return nothing
    _gltfx_check_json_data(data, obj, Base.IdSet{Any}())
    return Dict{String,Any}(data)
end

function _gltfx_check_json_data(x, obj::AbstractObject3D, ancestors::Base.IdSet{Any})
    x isa Union{Nothing,Bool,AbstractString} && return nothing
    if x isa Union{Integer,AbstractFloat}
        isfinite(Float64(x)) ||
            _gltfx_error("the user_data of $(nameof(typeof(obj))) $(repr(obj.name)) holds an out-of-range $(typeof(x)); glTF extras (JSON) numbers must be finite Float64 values")
        return nothing
    end
    x isa Union{AbstractVector,AbstractDict} ||
        _gltfx_error("the user_data of $(nameof(typeof(obj))) $(repr(obj.name)) holds a $(typeof(x)) value, which glTF extras (JSON) cannot store")
    x in ancestors &&
        _gltfx_error("the user_data of $(nameof(typeof(obj))) $(repr(obj.name)) has a circular reference; glTF extras (JSON) require acyclic containers")
    # Track only the current path. The same container may appear at multiple keys.
    push!(ancestors, x)
    if x isa AbstractVector
        for v in x
            _gltfx_check_json_data(v, obj, ancestors)
        end
    else
        for (k, v) in x
            k isa AbstractString ||
                _gltfx_error("the user_data of $(nameof(typeof(obj))) $(repr(obj.name)) has a $(typeof(k)) key; glTF extras (JSON) keys are strings")
            _gltfx_check_json_data(v, obj, ancestors)
        end
    end
    delete!(ancestors, x)
    return nothing
end

_gltfx_json(io::IO, ::Nothing) = print(io, "null")

function _gltfx_json(io::IO, x::AbstractString)
    isvalid(x) || _gltfx_error("strings must be valid UTF-8")
    print(io, '"')
    # Embedded base64 buffers are large UTF-8 strings with no characters to escape.
    if x isa String && !any(b -> b < 0x20 || b == 0x22 || b == 0x5c, codeunits(x))
        write(io, x)
        return print(io, '"')
    end
    for c in x
        if c == '"'
            print(io, "\\\"")
        elseif c == '\\'
            print(io, "\\\\")
        elseif c < ' '
            print(io, "\\u", string(UInt32(c); base=16, pad=4))
        else
            print(io, c)
        end
    end
    print(io, '"')
end
_gltfx_json(io::IO, x::Bool) = print(io, x ? "true" : "false")
_gltfx_json(io::IO, x::Integer) = print(io, x)
function _gltfx_json(io::IO, x::AbstractFloat)
    value = Float64(x)
    isfinite(value) || _gltfx_error("JSON numbers must be finite, got $x")
    print(io, repr(value))
end
function _gltfx_json(io::IO, x::AbstractVector)
    print(io, '[')
    for (i, v) in enumerate(x)
        i > 1 && print(io, ',')
        _gltfx_json(io, v)
    end
    print(io, ']')
end
function _gltfx_json(io::IO, x::AbstractDict)
    print(io, '{')
    for (i, k) in enumerate(sort!(collect(keys(x))))
        i > 1 && print(io, ',')
        _gltfx_json(io, k)
        print(io, ':')
        _gltfx_json(io, x[k])
    end
    print(io, '}')
end

const _GLTFX_BASE64 = b"ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/"

function _gltfx_base64_uri(prefix::String, bytes::Vector{UInt8})
    prefix_size = ncodeunits(prefix)
    out = Vector{UInt8}(undef, prefix_size + 4 * cld(length(bytes), 3))
    copyto!(out, 1, codeunits(prefix), 1, prefix_size)
    j = prefix_size + 1
    for i in 1:3:length(bytes)
        has2 = i + 1 <= length(bytes)
        has3 = i + 2 <= length(bytes)
        v = (UInt32(bytes[i]) << 16) | (has2 ? UInt32(bytes[i + 1]) << 8 : UInt32(0)) |
            (has3 ? UInt32(bytes[i + 2]) : UInt32(0))
        out[j] = _GLTFX_BASE64[((v >> 18) & 0x3f) + 1]
        out[j + 1] = _GLTFX_BASE64[((v >> 12) & 0x3f) + 1]
        out[j + 2] = has2 ? _GLTFX_BASE64[((v >> 6) & 0x3f) + 1] : UInt8('=')
        out[j + 3] = has3 ? _GLTFX_BASE64[(v & 0x3f) + 1] : UInt8('=')
        j += 4
    end
    return String(out)
end

function _gltfx_document(root::AbstractObject3D, animations; binary::Bool=false)
    w = _GLTFExportWriter(binary)
    scene = Dict{String,Any}()
    roots = Int[]
    if root isa Scene
        isempty(root.name) || (scene["name"] = root.name)
        for child in get_children(root)
            is_visible(child) || continue
            push!(roots, _gltfx_node!(w, child))
        end
    else
        push!(roots, _gltfx_node!(w, root))
    end
    isempty(roots) || (scene["nodes"] = roots)
    _gltfx_skins!(w)
    anims = Any[_gltfx_animation(w, clip) for clip in animations]
    doc = Dict{String,Any}("asset" => Dict{String,Any}("version" => "2.0",
                                                         "generator" => "Diff3D.jl save_gltf"),
                           "scene" => 0, "scenes" => Any[scene])
    isempty(w.nodes) || (doc["nodes"] = w.nodes)
    isempty(w.meshes) || (doc["meshes"] = w.meshes)
    isempty(w.materials) || (doc["materials"] = w.materials)
    isempty(w.textures) || (doc["textures"] = w.textures)
    isempty(w.images) || (doc["images"] = w.images)
    isempty(w.samplers) || (doc["samplers"] = w.samplers)
    isempty(w.cameras) || (doc["cameras"] = w.cameras)
    isempty(w.skins) || (doc["skins"] = w.skins)
    isempty(anims) || (doc["animations"] = anims)
    isempty(w.lights) ||
        (doc["extensions"] = Dict{String,Any}(
            "KHR_lights_punctual" => Dict{String,Any}("lights" => w.lights)))
    isempty(w.extensions_used) || (doc["extensionsUsed"] = w.extensions_used)
    isempty(w.extensions_required) || (doc["extensionsRequired"] = w.extensions_required)
    if !isempty(w.bin)
        while length(w.bin) % 4 != 0
            push!(w.bin, 0x00)
        end
        doc["accessors"] = w.accessors
        doc["bufferViews"] = w.buffer_views
        doc["buffers"] = Any[Dict{String,Any}("byteLength" => length(w.bin))]
    end
    return doc, w.bin
end

"""
    save_gltf(path, object; animations=AnimationClip[], binary=endswith(lowercase(path), ".glb"),
              bezier=:error)

Write `object` as a glTF 2.0 file, like three.js `GLTFExporter.parse`. A
[`Scene`](@ref) gives the glTF scene its visible children as root nodes; any
other exportable object becomes the only root node. With `binary=true` the file
is a `.glb` container (see `save_glb`); otherwise it is JSON with the
buffer and images embedded as base64 data URIs. [`load_gltf_asset`](@ref) and
[`load_glb_asset`](@ref) read the result back (with each mesh node loaded as a
`Group` holding its primitive). Hidden objects are left out, as with
`GLTFExporter`'s default `onlyVisible`.

Exported:

- Nodes: `Group`, `Object3D`, [`Bone`](@ref), [`Mesh`](@ref),
  [`SkinnedMesh`](@ref), [`InstancedMesh`](@ref) (`EXT_mesh_gpu_instancing`,
  per-instance TRS and non-white colours as `_COLOR_0`), [`LineSegments`](@ref),
  `LineObject`, `LineLoop`, [`PointsObject`](@ref), perspective and symmetric
  orthographic cameras (`zoom` folded into `yfov`/`xmag`/`ymag`; glTF's half
  extents, not GLTFExporter's doubled `xmag`), and directional, point and spot
  lights (`KHR_lights_punctual`, decay 2). A camera or light aimed through its
  `target` gets the matching node rotation.
- Geometry: positions, normalised normals and `:tangent` directions (tangent
  handedness must be -1 or 1), uvs, `:uv2`, `:color` (components in `[0, 1]`,
  for a mesh only when its material uses vertex colours), skin joints and
  weights, indices, morph targets, influences and target names, other
  attributes as custom `_NAME` attributes (read back by
  `load_gltf(path; custom_attributes=true)`), and the draw range (as the index
  list of what the renderers draw). Geometry groups select nothing for a
  single-material object and are not written (GLTFExporter.js:2117).
  Textured meshes need `:uv` or `:uv2`. To keep glTF texture coordinates
  consecutive, missing primary UVs use zeros and later gaps reuse the primary
  accessor. At most 16 missing sets are filled automatically.
- Materials: [`MeshStandardMaterial`](@ref), [`MeshPhysicalMaterial`](@ref)
  (`KHR_materials_clearcoat`, `_transmission`, `_volume`, `_ior`, `_specular`,
  `_sheen` with the sheen strength folded into the colour, `_iridescence`,
  `_anisotropy`, `_dispersion`), [`MeshBasicMaterial`](@ref)
  (`KHR_materials_unlit`), Phong, Lambert, line and points materials: base
  colour and opacity in `[0, 1]`, alpha mode and cutoff, double side, and
  non-negative emissive colour. Bright emissive colours are encoded with
  `KHR_materials_emissive_strength` when their emitted values exceed one.
  Values outside the format's range raise `ArgumentError`. Embedded textures
  are 8-bit PNGs (values in [0, 1]; rows stored top-first for glTF's UV origin), with
  samplers, texture coordinate sets and `KHR_texture_transform`. Different
  roughness and metalness maps are merged into one metallic-roughness image.
- Skins (`inverseBindMatrices = bind_inverse * bind_matrix` of attached
  skins, combining repeated nonzero weights for the same joint at a vertex), and [`AnimationClip`](@ref)s with position, scale, rotation and
  morph-weight tracks (linear, step or cubic spline); scalar
  `morph_target_influences` tracks are merged per object as GLTFExporter does.
  Smooth (`:cubic`) tracks raise `ArgumentError` (GLTFExporter writes them as
  LINEAR with the key values only), and so do `BooleanKeyframeTrack`s and
  `StringKeyframeTrack`s (GLTFExporter skips them with a warning). Bezier
  (`:bezier`) tracks, which GLTFExporter also writes as LINEAR with the key
  values only, raise `ArgumentError` with the default `bezier=:error`; with
  `bezier=:resample` each is written as a LINEAR track sampled from its curve
  ([`sample_track`](@ref)) at its keys and at equal steps between them, at
  least 30 keys a second (a segment of `dt` seconds gets `ceil(30 * dt)` steps),
  its tangents not kept; a track that would get more than 2^24 keys raises
  `ArgumentError`. Any other `bezier` value raises `ArgumentError`.
- Object3D state: a node's `pivot` as GLTFExporter's pivot container
  (GLTFExporter.js:2570-2685: a node at `position + pivot` with the rotation,
  scale, name and `extras.pivot`, whose one child at `-pivot` holds the mesh or
  camera and the object's children; `load_gltf` and GLTFLoader rebuild the
  pivot). Animations target the container, so rotation and scale tracks of a
  pivoted node are written; its translation and morph-weight tracks raise
  (the container holds `position + pivot` and no mesh), as do pivots on
  skinned meshes, bones, instanced meshes, lights and target-aimed cameras,
  whose glTF data three.js attaches to the wrong one of the two nodes. A
  node's non-empty [`object_user_data`](@ref) is written as its `extras`
  (GLTFExporter `serializeUserData`; [`load_gltf`](@ref) merges node extras
  back into the user data as GLTFLoader does); values JSON cannot hold raise
  instead of dropping the whole user data with a warning, and on a pivot
  container the user data is merged with `extras.pivot` (three.js replaces the
  pivot by the user data, losing it on reload).

Anything else raises an `ArgumentError` instead of being dropped: other
objects and lights, sprites, LODs, toon, normal and shader materials,
texture slots glTF lacks (alpha, light and environment maps), back-side or
wireframe materials, `flat_shading=true`, colour textures in linear colour
space, detached skins, sheared instance matrices, and other track kinds.
Line widths, point sizes, shadows and depth flags are not part of glTF and are
not written.
"""
function save_gltf(path::AbstractString, object::AbstractObject3D;
                   animations::AbstractVector{AnimationClip}=AnimationClip[],
                   binary::Bool=endswith(lowercase(path), ".glb"), bezier=:error)
    doc, bin = _gltfx_document(object, _gltfx_bezier_clips(animations, bezier); binary=binary)
    if binary
        io = IOBuffer()
        _gltfx_json(io, doc)
        json = take!(io)
        # GLB chunks are 4-byte aligned: JSON pads with spaces, BIN with zeros
        # (glTF 2.0 §4.4.3.1); _gltfx_document padded the buffer.
        while length(json) % 4 != 0
            push!(json, UInt8(' '))
        end
        total = htol(UInt32(12 + 8 + length(json) + (isempty(bin) ? 0 : 8 + length(bin))))
        json_size, bin_size = htol(UInt32(length(json))), htol(UInt32(length(bin)))
        open(path, "w") do out
            write(out, htol(UInt32(0x46546C67)), htol(UInt32(2)), total)
            write(out, json_size, htol(UInt32(0x4E4F534A)), json)
            isempty(bin) || write(out, bin_size, htol(UInt32(0x004E4942)), bin)
        end
    else
        if !isempty(bin)
            doc["buffers"][1]["uri"] =
                _gltfx_base64_uri("data:application/octet-stream;base64,", bin)
        end
        io = IOBuffer()
        _gltfx_json(io, doc)
        write(path, take!(io))
    end
    return path
end

"""
    save_glb(path, object; animations=AnimationClip[], bezier=:error)

Write `object` as a binary glTF (`.glb`) container: [`save_gltf`](@ref) with
`binary=true`, as three.js `GLTFExporter.parse` with `{ binary: true }`. The
JSON chunk is padded with spaces and the BIN chunk (vertex data and PNG
images) with zeros to 4-byte boundaries. `bezier` is that of `save_gltf`.
Returns `path`.
"""
save_glb(path::AbstractString, object::AbstractObject3D;
         animations::AbstractVector{AnimationClip}=AnimationClip[], bezier=:error) =
    save_gltf(path, object; animations=animations, binary=true, bezier=bezier)
