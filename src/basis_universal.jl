# ===== Basis Universal textures =====
# Pure-Julia decoders for the two LDR payloads of KTX2 files with vkFormat 0: ETC1S (BasisLZ
# supercompression) and UASTC 4x4. They are written from the reference transcoder
# (github.com/BinomialLLC/basis_universal, transcoder/basisu_transcoder.cpp, Apache-2.0) and
# return the pixels of its RGBA32 target, which three.js KTX2Loader uses when the GPU has no
# matching compressed format.

@noinline _basis_error(msg::AbstractString) = throw(ArgumentError("Basis Universal: $msg"))

# Bits are read from the low end of each byte; past the end they are 0.
mutable struct _BasisBits
    const data::Vector{UInt8}
    pos::Int                    # bytes consumed
    const stop::Int
    buf::UInt64
    n::Int
end

function _BasisBits(data::Vector{UInt8}, start::Int, size::Int)
    (start >= 0 && 0 <= size <= length(data) - start) || _basis_error("data is truncated")
    return _BasisBits(data, start, start + size, UInt64(0), 0)
end

@inline function _basis_fill!(r::_BasisBits, n::Int)
    while r.n < n
        if r.pos < r.stop
            r.pos += 1
            r.buf |= UInt64(@inbounds r.data[r.pos]) << r.n
        end
        r.n += 8
    end
    return nothing
end

@inline function _basis_bits!(r::_BasisBits, n::Int)
    _basis_fill!(r, n)
    v = Int(r.buf & ((UInt64(1) << n) - UInt64(1)))
    r.buf >>= n
    r.n -= n
    return v
end

# bitwise_decoder::decode_vlc: chunks of `n` bits, each followed by a continuation bit.
function _basis_vlc!(r::_BasisBits, n::Int)
    v = 0
    shift = 0
    while true
        s = _basis_bits!(r, n + 1)
        v |= (s & ((1 << n) - 1)) << shift
        shift += n
        s >> n == 0 && return v
        shift < 32 || _basis_error("run length is invalid")
    end
end

# Canonical Huffman codes of at most 16 bits, sent low bit first: every `bits`-bit window
# holds its symbol and the length of its code, or 0 when no code matches.
struct _BasisHuffman
    bits::Int
    lut::Vector{UInt32}
end

function _BasisHuffman(sizes::Vector{UInt8})
    bits = isempty(sizes) ? 0 : Int(maximum(sizes))
    bits == 0 && return _BasisHuffman(0, UInt32[])
    bits <= 16 || _basis_error("Huffman code is too long")
    counts = zeros(Int, 17)
    for s in sizes
        s > 0 && (counts[s + 1] += 1)
    end
    next = zeros(Int, 18)
    total = 0
    for len in 1:16
        total = (total + counts[len + 1]) << 1
        next[len + 2] = total
    end
    (total == 1 << 17 || sum(counts) == 1) || _basis_error("Huffman table is invalid")
    lut = zeros(UInt32, 1 << bits)
    for (i, s) in enumerate(sizes)
        s == 0 && continue
        len = Int(s)
        code = next[len + 1]
        next[len + 1] += 1
        reversed = Int(bitreverse(UInt32(code)) >> (32 - len))
        entry = (UInt32(len) << 16) | UInt32(i - 1)
        for k in (reversed + 1):(1 << len):length(lut)
            lut[k] = entry
        end
    end
    return _BasisHuffman(bits, lut)
end

@inline function _basis_symbol!(r::_BasisBits, h::_BasisHuffman)
    _basis_fill!(r, h.bits)
    entry = @inbounds h.lut[(r.buf & (UInt64(length(h.lut)) - UInt64(1))) + 1]
    entry == 0 && _basis_error("Huffman code is invalid")
    len = Int(entry >> 16)
    r.buf >>= len
    r.n -= len
    return Int(entry & 0xffff)
end

const _BASIS_CODE_ORDER = (17, 18, 19, 20, 0, 8, 7, 9, 6, 10, 5, 11, 4, 12, 3, 13, 2, 14, 1, 15, 16)

# bitwise_decoder::read_huffman_table: run-length-coded code sizes, themselves Huffman coded.
function _basis_huffman!(r::_BasisBits)
    n = _basis_bits!(r, 14)
    n == 0 && _basis_error("Huffman table is empty")
    ncodes = _basis_bits!(r, 5)
    1 <= ncodes <= 21 || _basis_error("Huffman table is invalid")
    lengths = zeros(UInt8, 21)
    for i in 1:ncodes
        lengths[_BASIS_CODE_ORDER[i] + 1] = _basis_bits!(r, 3)
    end
    table = _BasisHuffman(lengths)
    table.bits == 0 && _basis_error("Huffman table is invalid")
    sizes = zeros(UInt8, n)
    i = 0
    while i < n
        c = _basis_symbol!(r, table)
        if c <= 16
            sizes[i += 1] = c
        elseif c == 17
            i += _basis_bits!(r, 3) + 3
        elseif c == 18
            i += _basis_bits!(r, 7) + 11
        else
            run = c == 19 ? _basis_bits!(r, 2) + 3 : _basis_bits!(r, 7) + 7
            (i > 0 && sizes[i] != 0 && i + run <= n) || _basis_error("Huffman table is invalid")
            fill!(view(sizes, (i + 1):(i + run)), sizes[i])
            i += run
        end
    end
    i == n || _basis_error("Huffman table is invalid")
    h = _BasisHuffman(sizes)
    h.bits == 0 && _basis_error("Huffman table is empty")
    return h
end

# ---- ETC1S ----

const _BASIS_ETC1_TABLES = ((-8, -2, 2, 8), (-17, -5, 5, 17), (-29, -9, 9, 29),
                            (-42, -13, 13, 42), (-60, -18, 18, 60), (-80, -24, 24, 80),
                            (-106, -33, 33, 106), (-183, -47, 47, 183))

# The codebooks and symbol models every slice of a file shares.
struct _BasisETC1S
    colors::Matrix{UInt32}      # 4 RGBX colours per endpoint
    selectors::Vector{UInt32}   # 2 bits per pixel, raster order from the low bits
    endpoint_pred::_BasisHuffman
    delta_endpoint::_BasisHuffman
    selector::_BasisHuffman
    selector_run::_BasisHuffman
    history::Int
end

_basis_u16(d::Vector{UInt8}, at::Int) = Int(d[at + 1]) | (Int(d[at + 2]) << 8)
_basis_u32(d::Vector{UInt8}, at::Int) = _basis_u16(d, at) | (_basis_u16(d, at + 2) << 16)

# One slice's location in its level: byte offset and length of the colour and alpha slices.
struct _BasisSlices
    rgb::Tuple{Int,Int}
    alpha::Tuple{Int,Int}
end

# ktx2_transcoder::decompress_etc1s_global_data: the supercompression global data at byte
# `start` of the file, for `nimages` images.
function _basis_etc1s_global(d::Vector{UInt8}, start::Int, size::Int, nimages::Int, alpha::Bool)
    (start >= 0 && size >= 20 && size <= length(d) - start &&
     nimages <= (size - 20) ÷ 20) || _basis_error("global data is truncated")
    nendpoints, nselectors = _basis_u16(d, start), _basis_u16(d, start + 2)
    sizes = ntuple(i -> _basis_u32(d, start + 4i), 4)
    (nendpoints > 0 && nselectors > 0 && all(>(0), sizes[1:3])) ||
        _basis_error("global data is invalid")
    sum(sizes) + 20 + 20nimages <= size || _basis_error("global data is truncated")
    slices = _BasisSlices[]
    for i in 0:(nimages - 1)
        at = start + 20 + 20i
        _basis_u32(d, at) & 2 == 0 || _basis_error("video frames are not supported")
        s = _BasisSlices((_basis_u32(d, at + 4), _basis_u32(d, at + 8)),
                         (_basis_u32(d, at + 12), _basis_u32(d, at + 16)))
        (s.rgb[2] > 0 && (!alpha || s.alpha[2] > 0)) || _basis_error("an image has no data")
        push!(slices, s)
    end
    at = start + 20 + 20nimages
    colors = _basis_endpoints(_BasisBits(d, at, sizes[1]), nendpoints)
    selectors = _basis_selectors(_BasisBits(d, at + sizes[1], sizes[2]), nselectors)
    r = _BasisBits(d, at + sizes[1] + sizes[2], sizes[3])
    models = ntuple(_ -> _basis_huffman!(r), 4)
    history = _basis_bits!(r, 13)
    history > 0 || _basis_error("selector history is empty")
    return _BasisETC1S(colors, selectors, models..., history), slices
end

function _basis_endpoints(r::_BasisBits, n::Int)
    deltas = (_basis_huffman!(r), _basis_huffman!(r), _basis_huffman!(r))
    intensity = _basis_huffman!(r)
    gray = _basis_bits!(r, 1) == 1
    out = Matrix{UInt32}(undef, 4, n)
    c = [16, 16, 16]
    table = 0
    for i in 1:n
        table = (table + _basis_symbol!(r, intensity)) & 7
        for k in 1:(gray ? 1 : 3)
            model = deltas[c[k] <= 9 ? 1 : c[k] <= 21 ? 2 : 3]
            c[k] = (c[k] + _basis_symbol!(r, model)) & 31
        end
        gray && (c[2] = c[3] = c[1])
        for s in 1:4
            m = _BASIS_ETC1_TABLES[table + 1][s]
            v = UInt32(0)
            for k in 1:3
                v |= UInt32(clamp(((c[k] << 3) | (c[k] >> 2)) + m, 0, 255)) << (8 * (k - 1))
            end
            out[s, i] = v
        end
    end
    return out
end

function _basis_selectors(r::_BasisBits, n::Int)
    _basis_bits!(r, 2) == 0 || _basis_error("shared selector codebooks are not supported")
    raw = _basis_bits!(r, 1) == 1
    model = raw ? nothing : _basis_huffman!(r)
    out = Vector{UInt32}(undef, n)
    previous = UInt32(0)
    for i in 1:n
        v = UInt32(0)
        for j in 0:3
            byte = raw || i == 1 ? _basis_bits!(r, 8) :
                   _basis_symbol!(r, model::_BasisHuffman) & 0xff
            v |= UInt32(byte) << (8j)
        end
        raw || (v ⊻= previous)
        out[i] = previous = v
    end
    return out
end

# approx_move_to_front: recently used selectors.
mutable struct _BasisHistory
    const values::Vector{Int}
    rover::Int
end
_BasisHistory(n::Int) = _BasisHistory(zeros(Int, n), n ÷ 2)

# basisu_lowlevel_etc1s_transcoder::transcode_slice for a still image. The colours of a
# colour slice go to the first three of `channels` bytes per pixel, the green of an alpha slice
# to the last.
function _basis_etc1s_slice!(out::Vector{UInt8}, w::Int, h::Int, channels::Int, cb::_BasisETC1S,
                             d::Vector{UInt8}, start::Int, size::Int, alpha::Bool)
    r = _BasisBits(d, start, size)
    bw, bh = (w + 3) ÷ 4, (h + 3) ÷ 4
    nendpoints, nselectors = Base.size(cb.colors, 2), length(cb.selectors)
    above, row = zeros(Int, bw), zeros(Int, bw)      # endpoints of the row above and this one
    lower_pred = zeros(Int, bw)                      # predictions an even row holds for the next
    history = _BasisHistory(cb.history)
    pred = previous_pred = pred_repeat = 0
    endpoint = 0
    run = 0
    for by in 0:(bh - 1)
        above, row = row, above
        for bx in 0:(bw - 1)
            if iseven(bx)
                if isodd(by)
                    pred = lower_pred[bx + 1]
                else
                    if pred_repeat > 0
                        pred_repeat -= 1
                        pred = previous_pred
                    else
                        pred = _basis_symbol!(r, cb.endpoint_pred)
                        if pred == 256
                            pred_repeat = _basis_vlc!(r, 4) + 2
                            pred = previous_pred
                        else
                            previous_pred = pred
                        end
                    end
                    lower_pred[bx + 1] = pred >> 4
                end
            end
            mode = pred & 3
            pred >>= 2
            if mode == 0
                bx > 0 || _basis_error("block prediction is invalid")
            elseif mode == 1
                by > 0 || _basis_error("block prediction is invalid")
                endpoint = above[bx + 1]
            elseif mode == 2
                (bx > 0 && by > 0) || _basis_error("block prediction is invalid")
                endpoint = above[bx]
            else
                endpoint += _basis_symbol!(r, cb.delta_endpoint)
                endpoint >= nendpoints && (endpoint -= nendpoints)
            end
            endpoint < nendpoints || _basis_error("endpoint index is invalid")
            row[bx + 1] = endpoint

            if run > 0
                run -= 1
                symbol = nselectors
            else
                symbol = _basis_symbol!(r, cb.selector)
                if symbol == nselectors + cb.history
                    n = _basis_symbol!(r, cb.selector_run)
                    run = (n == 63 ? _basis_vlc!(r, 7) : n) + 3
                    run <= bw * bh || _basis_error("selector run is invalid")
                    run -= 1
                    symbol = nselectors
                end
            end
            selector = _basis_use!(history, symbol, nselectors)
            selector < nselectors || _basis_error("selector index is invalid")
            _basis_etc1s_block!(out, w, h, channels, 4bx, 4by, cb, endpoint + 1,
                                cb.selectors[selector + 1], alpha)
        end
    end
    return out
end

function _basis_use!(h::_BasisHistory, symbol::Int, nselectors::Int)
    v = h.values
    if symbol >= nselectors
        i = symbol - nselectors
        i < length(v) || _basis_error("selector history index is invalid")
        selector = v[i + 1]
        i > 0 && ((v[i + 1], v[i ÷ 2 + 1]) = (v[i ÷ 2 + 1], v[i + 1]))
        return selector
    end
    v[h.rover + 1] = symbol
    h.rover += 1
    h.rover == length(v) && (h.rover = length(v) ÷ 2)
    return symbol
end

@inline function _basis_etc1s_block!(out::Vector{UInt8}, w::Int, h::Int, channels::Int, x0::Int,
                                     y0::Int, cb::_BasisETC1S, endpoint::Int, selector::UInt32,
                                     alpha::Bool)
    @inbounds for y in 0:(min(4, h - y0) - 1)
        at = channels * ((y0 + y) * w + x0)
        bits = selector >> (8y)
        for _ in 1:min(4, w - x0)
            color = cb.colors[(bits & 3) + 1, endpoint]
            bits >>= 2
            if alpha
                out[at + channels] = (color >> 8) % UInt8
            else
                out[at + 1] = color % UInt8
                out[at + 2] = (color >> 8) % UInt8
                out[at + 3] = (color >> 16) % UInt8
            end
            at += channels
        end
    end
    return nothing
end

# One image of a BasisLZ file: RGB bytes, or RGBA with an alpha slice.
function _basis_etc1s_image(d::Vector{UInt8}, level::Tuple{Int,Int}, s::_BasisSlices,
                            cb::_BasisETC1S, w::Int, h::Int, alpha::Bool)
    for (offset, size) in (s.rgb, s.alpha)
        offset + size <= level[2] || _basis_error("an image exceeds its mip level")
    end
    channels = alpha ? 4 : 3
    out = Vector{UInt8}(undef, channels * w * h)
    _basis_etc1s_slice!(out, w, h, channels, cb, d, level[1] + s.rgb[1], s.rgb[2], false)
    alpha && _basis_etc1s_slice!(out, w, h, 4, cb, d, level[1] + s.alpha[1], s.alpha[2], true)
    return out
end

# ---- UASTC LDR 4x4 ----

# The mode of each value of a block's low 7 bits (g_uastc_huff_modes); 19 is reserved.
const _UASTC_MODES = UInt8[
    11, 0, 10, 3, 11, 15, 12, 7, 11, 18, 10, 5, 11, 14, 12, 9,
    11, 0, 10, 4, 11, 16, 12, 8, 11, 18, 10, 6, 11, 2, 12, 13,
    11, 0, 10, 3, 11, 17, 12, 7, 11, 18, 10, 5, 11, 14, 12, 9,
    11, 0, 10, 4, 11, 1, 12, 8, 11, 18, 10, 6, 11, 2, 12, 13,
    11, 0, 10, 3, 11, 19, 12, 7, 11, 18, 10, 5, 11, 14, 12, 9,
    11, 0, 10, 4, 11, 16, 12, 8, 11, 18, 10, 6, 11, 2, 12, 13,
    11, 0, 10, 3, 11, 17, 12, 7, 11, 18, 10, 5, 11, 14, 12, 9,
    11, 0, 10, 4, 11, 1, 12, 8, 11, 18, 10, 6, 11, 2, 12, 13]

# Per mode 0-18: mode code length, hint bits, weight bits, endpoint range, subsets, planes and
# colour components (the g_uastc_mode_* tables).
const _UASTC_CODE_BITS = (4, 6, 5, 5, 5, 5, 5, 5, 5, 5, 3, 2, 3, 5, 5, 7, 6, 6, 4)
const _UASTC_HINT_BITS = (15, 15, 15, 15, 15, 15, 15, 15, 0, 23, 17, 17, 17, 23, 23, 23, 23, 23, 15)
const _UASTC_WEIGHT_BITS = (4, 2, 3, 2, 2, 3, 2, 2, 0, 2, 4, 2, 3, 1, 2, 4, 2, 2, 5)
const _UASTC_RANGES = (19, 20, 8, 7, 12, 20, 18, 12, 0, 8, 13, 13, 19, 20, 20, 20, 20, 20, 11)
const _UASTC_SUBSETS = (1, 1, 2, 3, 2, 1, 1, 2, 0, 2, 1, 1, 1, 1, 1, 1, 2, 1, 1)
const _UASTC_PLANES = (1, 1, 1, 1, 1, 1, 2, 1, 0, 1, 1, 2, 1, 2, 1, 1, 1, 2, 1)
const _UASTC_COMPS = (3, 3, 3, 3, 3, 3, 3, 3, 4, 4, 4, 4, 4, 4, 4, 2, 2, 2, 3)

# The subset of each pixel in raster order (g_astc_bc7_patterns2, g_astc_bc7_patterns3 and
# g_bc7_3_astc2_patterns2).
const _UASTC_PATTERNS2 = (
    "0011001100110011", "0001000100010001", "1000100010001000", "0001001100110111",
    "1111111011101100", "0011011101111111", "1110110010000000", "1111111011001000",
    "0000000000010011", "1100100000000000", "0000000101111111", "1111111111101000",
    "1110100000000000", "1111111100000000", "0000111111111111", "1111111111110000",
    "1000111011111111", "1111111101110001", "0111001100010000", "0011000100000000",
    "0000100011001110", "1111111101110011", "1000110011001110", "0011000100010000",
    "1111011101110011", "0110011001100110", "1111000000001111", "1010101010101010",
    "1111000011110000", "1001001101101100")
const _UASTC_PATTERNS3 = (
    "0000000011221122", "1111111100002222", "1111000000002222", "1111222200000000",
    "1120112011201120", "0112011201120112", "0211021102110211", "2000200021112111",
    "2012201220122012", "1111000022221111", "0022001100110022")
const _UASTC_PATTERNS7 = (
    "0000111100000000", "0010001000100010", "1100110010000000", "0000000100110011",
    "1111111100001111", "0100010001000100", "0001001111111111", "0111001100110011",
    "1100000000111100", "0111011100000000", "0000000011101110", "1100000000001100",
    "0111001100000000", "0000000111111111", "1111111111110110", "1100110011001000",
    "1111111110001000", "0011011011001000", "1111011100000000")

# A pattern as 2 bits per pixel, with the pixels whose weight drops its top bit: the first of
# each subset.
struct _UASTCPattern
    subsets::UInt32
    anchors::UInt32
end

function _UASTCPattern(text::String)
    subsets = anchors = UInt32(0)
    seen = 0
    for (i, c) in enumerate(text)
        s = c - '0'
        subsets |= UInt32(s) << (2 * (i - 1))
        (seen >> s) & 1 == 0 && (anchors |= UInt32(1) << (i - 1))
        seen |= 1 << s
    end
    return _UASTCPattern(subsets, anchors)
end

const _UASTC_PATTERN_LISTS = map(list -> collect(map(_UASTCPattern, list)),
                                 (_UASTC_PATTERNS2, _UASTC_PATTERNS3, _UASTC_PATTERNS7))
const _UASTC_ONE_SUBSET = _UASTCPattern(0x00000000, 0x00000001)

const _UASTC_WEIGHTS = (
    (0, 64), (0, 21, 43, 64), (0, 9, 18, 27, 37, 46, 55, 64),
    (0, 4, 8, 12, 17, 21, 25, 29, 35, 39, 43, 47, 52, 56, 60, 64),
    (0, 2, 4, 6, 8, 10, 12, 14, 16, 18, 20, 22, 24, 26, 28, 30,
     34, 36, 38, 40, 42, 44, 46, 48, 50, 52, 54, 56, 58, 60, 62, 64))
const _UASTC_WEIGHT_TABLE = let t = zeros(UInt32, 32, 5)
    for (k, w) in enumerate(_UASTC_WEIGHTS), (i, v) in enumerate(w)
        t[i, k] = v
    end
    t
end

# ASTC colour endpoint ranges 7-20: bits, trits, quints, and the unquantization pattern and
# multiplier of the ranges with trits or quints (ASTC specification, "Color Endpoint
# Unquantization"; g_astc_bise_range_table and g_astc_endpoint_unquant_params).
const _UASTC_RANGE_TABLE = Dict(
    7 => (2, 1, 0, "b000b0bb0", 93), 8 => (4, 0, 0, "", 0),
    11 => (5, 0, 0, "", 0), 12 => (3, 0, 1, "cb0000cbc", 26),
    13 => (4, 1, 0, "dcb000dcb", 22), 18 => (5, 0, 1, "edcb0000e", 6),
    19 => (6, 1, 0, "fedcb000f", 5), 20 => (8, 0, 0, "", 0))

function _uastc_unquantize(value::Int, bits::Int, pattern::String, multiplier::Int)
    low = value & ((1 << bits) - 1)
    if isempty(pattern)
        v = 0
        left = 8
        while left > 0
            n = min(left, bits)
            v |= (low >> (bits - n)) << (left - n)
            left -= n
        end
        return v
    end
    a = isodd(low) ? 511 : 0
    b = 0
    for c in pattern
        b = (b << 1) | (c == '0' ? 0 : (low >> (c - 'a')) & 1)
    end
    v = ((value >> bits) * multiplier + b) ⊻ a
    return (a & 0x80) | (v >> 2)
end

const _UASTC_UNQUANTIZED = let t = zeros(UInt8, 256, 20)
    for (range, (bits, trits, quints, pattern, multiplier)) in _UASTC_RANGE_TABLE
        for value in 0:(((trits > 0 ? 3 : quints > 0 ? 5 : 1) << bits) - 1)
            t[value + 1, range] = _uastc_unquantize(value, bits, pattern, multiplier)
        end
    end
    t
end
const _UASTC_RANGE_BITS = ntuple(r -> haskey(_UASTC_RANGE_TABLE, r) ? _UASTC_RANGE_TABLE[r][1] : 0, 20)
const _UASTC_RANGE_BASE = ntuple(r -> !haskey(_UASTC_RANGE_TABLE, r) ? 0 :
                                      _UASTC_RANGE_TABLE[r][2] > 0 ? 3 :
                                      _UASTC_RANGE_TABLE[r][3] > 0 ? 5 : 1, 20)

@inline _uastc_bits(block::UInt128, at::Int, n::Int) =
    Int((block >> at) % UInt64 & ((UInt64(1) << n) - UInt64(1)))

# ASTC interpolates 16-bit endpoints obtained by replicating each byte.
@inline function _uastc_channel(ends, offset, w)
    @inbounds low = UInt32(ends[offset + 1])
    @inbounds high = UInt32(ends[offset + 2])
    return ((low * (0x00000040 - w) + high * w) * 0x00000101 + 0x00000020) >> 14
end

# unpack_uastc: the 16 RGBA pixels of one block, as little-endian words in raster order.
function _uastc_block!(pixels::Vector{UInt32}, ends::Vector{Int}, block::UInt128)
    mode = Int(_UASTC_MODES[_uastc_bits(block, 0, 7) + 1])
    mode < 19 || _basis_error("UASTC block mode is invalid")
    m = mode + 1
    at = _UASTC_CODE_BITS[m]
    if mode == 8
        fill!(pixels, _uastc_bits(block, at, 32) % UInt32)
        return nothing
    end
    at += _UASTC_HINT_BITS[m]
    subsets, planes, comps = _UASTC_SUBSETS[m], _UASTC_PLANES[m], _UASTC_COMPS[m]
    pattern = _UASTC_ONE_SUBSET
    if subsets > 1
        list = _UASTC_PATTERN_LISTS[mode == 3 ? 2 : mode == 7 ? 3 : 1]
        n = mode == 3 ? 4 : 5
        index = _uastc_bits(block, at, n) + 1
        at += n
        index <= length(list) || _basis_error("UASTC block pattern is invalid")
        pattern = list[index]
    end
    second = 3                                        # component of the second weight plane
    if planes == 2 && mode != 17
        second = _uastc_bits(block, at, 2)
        at += 2
    end

    # Endpoints: the packed trits or quints of every value, then the low bits of every value.
    range = _UASTC_RANGES[m]
    nvalues = 2 * comps * subsets
    bits, base = _UASTC_RANGE_BITS[range], _UASTC_RANGE_BASE[range]
    @inbounds if base > 1
        group = base == 3 ? 5 : 3
        i = 0
        while i < nvalues
            n = min(group, nvalues - i)
            width = base == 3 ? (2, 4, 5, 7, 8)[n] : (3, 5, 7)[n]
            packed = _uastc_bits(block, at, width)
            at += width
            for _ in 1:n
                packed, high = base == 3 ? divrem(packed, 3) : divrem(packed, 5)
                ends[i += 1] = high << bits
            end
        end
    else
        fill!(ends, 0)
    end
    @inbounds for i in 1:nvalues
        v = ends[i] | _uastc_bits(block, at, bits)
        at += bits
        ends[i] = _UASTC_UNQUANTIZED[v + 1, range]
    end

    wbits = _UASTC_WEIGHT_BITS[m]
    @inbounds for i in 0:15
        n = wbits - Int((pattern.anchors >> i) & 1)
        w1 = _UASTC_WEIGHT_TABLE[_uastc_bits(block, at, n) + 1, wbits]
        at += n
        w2 = w1
        if planes == 2
            w2 = _UASTC_WEIGHT_TABLE[_uastc_bits(block, at, n) + 1, wbits]
            at += n
        end
        first_value = 2 * comps * Int((pattern.subsets >> (2i)) & 3)
        r = _uastc_channel(ends, first_value, second == 0 ? w2 : w1)
        if comps == 2
            # Luminance-alpha stores a single endpoint pair for RGB.
            a = _uastc_channel(ends, first_value + 2, w2)
            pixels[i + 1] = r * 0x00010101 | (a << 24)
        else
            g = _uastc_channel(ends, first_value + 2, second == 1 ? w2 : w1)
            b = _uastc_channel(ends, first_value + 4, second == 2 ? w2 : w1)
            a = comps == 3 ? 0x000000ff : _uastc_channel(ends, first_value + 6, second == 3 ? w2 : w1)
            pixels[i + 1] = r | (g << 8) | (b << 16) | (a << 24)
        end
    end
    return nothing
end

# An image of UASTC blocks in raster order at byte `start`, as `channels` bytes per pixel.
function _basis_uastc_image(d::Vector{UInt8}, start::Int, w::Int, h::Int, channels::Int)
    channels in (3, 4) || _basis_error("expected RGB or RGBA output")
    bw, bh = (w + 3) ÷ 4, (h + 3) ÷ 4
    (start >= 0 && 16 * bw * bh <= length(d) - start) || _basis_error("data is truncated")
    out = Vector{UInt8}(undef, channels * w * h)
    pixels, ends = Vector{UInt32}(undef, 16), zeros(Int, 18)
    at = start
    for by in 0:(bh - 1), bx in 0:(bw - 1)
        block = UInt128(0)
        @inbounds for i in 1:16
            block |= UInt128(d[at + i]) << (8 * (i - 1))
        end
        at += 16
        _uastc_block!(pixels, ends, block)
        @inbounds for y in 0:(min(4, h - 4by) - 1), x in 0:(min(4, w - 4bx) - 1)
            color = pixels[4y + x + 1]
            to = channels * ((4by + y) * w + 4bx + x)
            out[to + 1] = color % UInt8
            out[to + 2] = (color >> 8) % UInt8
            out[to + 3] = (color >> 16) % UInt8
            channels == 4 && (out[to + 4] = (color >> 24) % UInt8)
        end
    end
    return out
end
