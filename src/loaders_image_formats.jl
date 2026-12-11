# --------------------------------------------------------------------------
# Image and texture loaders ported from three.js r186 examples/jsm: TIFF
# (TIFFLoader.js over UTIF, examples/jsm/libs/utif.module.js), cube textures
# (CubeTextureLoader, HDRCubeTextureLoader.js), Ultra HDR (UltraHDRLoader.js),
# the meshopt decoders (examples/jsm/libs/meshopt_decoder.module.js) with
# the glTF EXT_/KHR_meshopt_compression buffer view hook, and KTX 1
# (KTXLoader.js).
# Malformed and unsupported files raise an ArgumentError.
# --------------------------------------------------------------------------

@noinline _image_format_error(msg::AbstractString) = throw(ArgumentError(msg))

@inline function _image_checked_mul(a::Int, b::Int, context::AbstractString)
    r, overflow = Base.mul_with_overflow(a, b)
    overflow && _image_format_error("$context is too large")
    return r
end

# Run a decoder from another file of this package (inflate, JPEG) whose
# malformed-input errors are ErrorExceptions, reporting them as ArgumentErrors.
function _as_argument_error(f, context::AbstractString)
    try
        return f()
    catch err
        err isa ErrorException || rethrow()
        _image_format_error("$context: $(err.msg)")
    end
end

# ========================== TIFF ==========================
# UTIF.decode reads the IFD chain; TIFFLoader.parse decodes ifds[0] with
# UTIF.decodeImage and converts it with UTIF.toRGBA8. The port reproduces the
# byte layout UTIF builds (strips placed every RowsPerStrip rows of
# ceil(width * bitsPerPixel / 8) bytes, tiles copied with UTIF._copyTile,
# 16-bit big-endian samples swapped to little-endian, Predictor 2 undone per
# row) and the toRGBA8 conversions, so pixels match UTIF byte for byte. Writes
# past the end of a buffer are dropped, as in a JavaScript typed array.

struct _TiffTag
    typ::Int
    count::Int
    pos::Int          # 1-based index of the first value byte
end

struct _TiffIFD
    le::Bool
    tags::Dict{Int,_TiffTag}
end

const _TIFF_TYPE_BYTES = (1, 1, 2, 4, 8, 1, 1, 2, 4, 8, 4, 8, 4)   # types 1..13
# Types UTIF._readIFD converts.
const _TIFF_READ_TYPES = (1, 2, 3, 4, 5, 7, 8, 9, 10, 11, 12, 13)

@inline _tiff_u16(b::AbstractVector{UInt8}, le::Bool, p::Int) =
    le ? Int(b[p]) | (Int(b[p + 1]) << 8) : (Int(b[p]) << 8) | Int(b[p + 1])
@inline _tiff_u32(b::AbstractVector{UInt8}, le::Bool, p::Int) =
    le ? Int(b[p]) | (Int(b[p + 1]) << 8) | (Int(b[p + 2]) << 16) | (Int(b[p + 3]) << 24) :
         (Int(b[p]) << 24) | (Int(b[p + 1]) << 16) | (Int(b[p + 2]) << 8) | Int(b[p + 3])

# UTIF.decode: "II" selects little-endian. TIFFLoader decodes ifds[0], the
# first IFD; the IFD chain after it (which UTIF follows forever when it loops)
# is not read. Entries of a type UTIF cannot convert (SBYTE, or a type above
# 13) make UTIF call an undefined `log` and throw; they are ignored here, as
# TIFF 6.0 asks of readers, since no tag this decoder uses has such a type.
function _tiff_parse(bytes::AbstractVector{UInt8})
    n = length(bytes)
    n >= 8 || _image_format_error("TIFF file is truncated: the header needs 8 bytes, got $n")
    b1, b2 = bytes[1], bytes[2]
    le = b1 == 0x49 && b2 == 0x49
    (le || (b1 == 0x4d && b2 == 0x4d)) || _image_format_error("not a TIFF file (bad byte-order mark)")
    magic = _tiff_u16(bytes, le, 3)
    magic == 43 && _image_format_error("BigTIFF files are not supported")
    magic == 42 || _image_format_error("not a TIFF file (bad magic number $magic)")
    ifdo = _tiff_u32(bytes, le, 5)
    ifdo + 2 <= n || _image_format_error("TIFF IFD offset $ifdo is outside the file")
    cnt = _tiff_u16(bytes, le, ifdo + 1)
    cnt == 0 && _image_format_error("TIFF IFD at offset $ifdo has no entries")
    ifdo + 2 + 12 * cnt <= n || _image_format_error("TIFF IFD at offset $ifdo is truncated")
    tags = Dict{Int,_TiffTag}()
    for i in 0:(cnt - 1)
        e = ifdo + 2 + 12 * i + 1
        tag = _tiff_u16(bytes, le, e)
        typ = _tiff_u16(bytes, le, e + 2)
        num = _tiff_u32(bytes, le, e + 4)
        typ in _TIFF_READ_TYPES || continue
        size = _TIFF_TYPE_BYTES[typ]
        inline = typ in (5, 10, 11, 12) ? false : num * size <= 4
        pos = inline ? e + 8 : _tiff_u32(bytes, le, e + 8) + 1
        tags[tag] = _TiffTag(typ, num, pos)
    end
    return _TiffIFD(le, tags)
end

_tiff_has(ifd::_TiffIFD, tag::Int) = haskey(ifd.tags, tag)

# Integer values of a tag (BYTE, SHORT, LONG, SSHORT, SLONG, UNDEFINED, IFD).
function _tiff_ints(bytes::AbstractVector{UInt8}, ifd::_TiffIFD, tag::Int)
    t = ifd.tags[tag]
    t.typ in (1, 3, 4, 7, 8, 9, 13) ||
        _image_format_error("TIFF tag $tag has non-integer type $(t.typ)")
    size = _TIFF_TYPE_BYTES[t.typ]
    (t.pos >= 1 && t.count <= (length(bytes) - t.pos + 1) ÷ size) ||
        _image_format_error("TIFF tag $tag values lie outside the file")
    out = Vector{Int}(undef, t.count)
    le = ifd.le
    @inbounds for j in 1:t.count
        p = t.pos + (j - 1) * size
        out[j] = if size == 1
            Int(bytes[p])
        elseif size == 2
            v = _tiff_u16(bytes, le, p)
            t.typ == 8 && v >= 0x8000 ? v - 0x10000 : v
        else
            v = _tiff_u32(bytes, le, p)
            t.typ == 9 && v >= 0x80000000 ? v - 0x100000000 : v
        end
    end
    return out
end

function _tiff_first(bytes, ifd::_TiffIFD, tag::Int, default::Int)
    _tiff_has(ifd, tag) || return default
    v = _tiff_ints(bytes, ifd, tag)
    isempty(v) && _image_format_error("TIFF tag $tag has no values")
    return v[1]
end

function _tiff_ascii_is(bytes, ifd::_TiffIFD, tag::Int, s::String)
    _tiff_has(ifd, tag) || return false
    t = ifd.tags[tag]
    t.typ == 2 || return false
    len = max(0, min(t.count - 1, length(bytes) - t.pos + 1))
    len == ncodeunits(s) || return false
    return all(k -> bytes[t.pos + k - 1] == codeunit(s, k), 1:len)
end

# ---- strip and tile decompressors: UTIF.decode._decompress ----

# Strip and tile readers can normalize FillOrder 2 without copying the compressed
# data. Keep the file's metadata in the original byte order.
struct _TiffReversedBits <: AbstractVector{UInt8}
    data::Vector{UInt8}
end
Base.size(bytes::_TiffReversedBits) = size(bytes.data)
Base.IndexStyle(::Type{_TiffReversedBits}) = IndexLinear()
Base.@propagate_inbounds Base.getindex(bytes::_TiffReversedBits, i::Int) =
    bitreverse(bytes.data[i])

# Decoding state shared by the decompressors of one image.
mutable struct _TiffDecodeContext{Data<:AbstractVector{UInt8}}
    bytes::Data
    ifd::_TiffIFD
    width::Int
    cmpr::Int
    fill_order::Int
    t4_2d::Bool
    jpeg_tables::Vector{UInt8}
    photometric::Int          # t262 after the JPEG decoder's YCbCr -> RGB rewrite
    bps::Int                  # min(32, BitsPerSample[0])
    noc::Int                  # samples per pixel of the buffer being decoded
    predictor::Int
    swap16::Bool              # 16-bit big-endian samples converted to little-endian
    file_le::Bool
end

# Compression = 1: the strip bytes are copied.
function _tiff_copy!(ctx::_TiffDecodeContext, off::Int, len::Int, tgt::Vector{UInt8}, toff::Int)
    bytes = ctx.bytes
    off + len <= length(bytes) ||
        _image_format_error("TIFF strip or tile at offset $off ($len bytes) runs past the end of the file")
    m = min(len, length(tgt) - toff)
    m > 0 && copyto!(tgt, toff + 1, bytes, off + 1, m)
    return nothing
end

# Compression = 32773: UTIF.decode._decodePackBits.
function _tiff_packbits!(ctx::_TiffDecodeContext, off::Int, len::Int, tgt::Vector{UInt8}, toff::Int)
    data = ctx.bytes
    n = length(data)
    nt = length(tgt)
    lim = off + len
    @inbounds while off < lim && off < n && toff < nt
        c = Int(data[off + 1])
        c = c >= 128 ? c - 256 : c
        off += 1
        if c >= 0
            # A literal run is copied whole, even past the strip's byte count;
            # bytes past the end of the file read as 0 (undefined in UTIF).
            for _ in 0:c
                toff < nt && (tgt[toff + 1] = off < n ? data[off + 1] : 0x00)
                toff += 1
                off += 1
            end
        elseif c >= -127
            v = off < n ? data[off + 1] : 0x00
            for _ in 0:(-c)
                toff < nt && (tgt[toff + 1] = v)
                toff += 1
            end
            off += 1
        end
    end
    return nothing
end

# Compression = 5: UTIF.decode._decodeLZW. Table entry k holds, at 4k..4k+3,
# its last byte, the entry index * 4 of its prefix (65535 for none), its
# length and its first byte; the code width grows one code early, up to 12
# bits. A code after a Clear must be a literal (UTIF would read table entries
# left over from an earlier strip). Output past the end of `tgt` is dropped,
# so decoding stops once the buffer is full.
function _tiff_lzw!(ctx::_TiffDecodeContext, off::Int, len::Int, tgt::Vector{UInt8},
                    toff::Int, h::Vector{UInt32})
    data = ctx.bytes
    n = length(data)
    nt = length(tgt)
    @inbounds for a in 0:257
        h[4a + 1] = a
        h[4a + 2] = 65535
        h[4a + 3] = 1
        h[4a + 4] = a
    end
    e = off << 3
    stop = (off + len) << 3
    V = 9
    K = 258
    u = toff
    t = 0
    while e < stop && u < nt
        c = _tiff_lzw_code(data, n, e, V)
        e += V
        c == 257 && break
        if c == 256
            V = 9
            K = 258
            c = _tiff_lzw_code(data, n, e, V)
            e += V
            c == 257 && break
            c > 257 && _image_format_error("TIFF LZW data is corrupt: code $c follows a Clear code")
            u = _tiff_lzw_emit!(tgt, nt, h, c, u)
        elseif c < K
            u = _tiff_lzw_emit!(tgt, nt, h, c, u)
            K, V = _tiff_lzw_add!(h, K, V, t, c)
        elseif c == K
            K, V = _tiff_lzw_add!(h, K, V, t, t)
            u = _tiff_lzw_emit!(tgt, nt, h, K - 1, u)
        else
            # UTIF decodes a code past the next table entry as that entry and
            # then builds on the undefined entry it named.
            _image_format_error("TIFF LZW data is corrupt: code $c is past the next table entry $K")
        end
        t = c
    end
    return nothing
end

@inline _tiff_byte_or_zero(data::AbstractVector{UInt8}, n::Int, s::Int) =
    s < n ? Int(@inbounds data[s + 1]) : 0

@inline function _tiff_lzw_code(data::AbstractVector{UInt8}, n::Int, e::Int, V::Int)
    s = e >>> 3
    A = (_tiff_byte_or_zero(data, n, s) << 16) | (_tiff_byte_or_zero(data, n, s + 1) << 8) |
        _tiff_byte_or_zero(data, n, s + 2)
    return (A >>> (24 - (e & 7) - V)) & ((1 << V) - 1)
end

@inline function _tiff_lzw_emit!(tgt::Vector{UInt8}, nt::Int, h::Vector{UInt32}, code::Int, u::Int)
    A = code << 2
    j = Int(@inbounds h[A + 3])
    a = u + j - 1
    @inbounds while A != 65535
        a < nt && (tgt[a + 1] = h[A + 1] % UInt8)
        a -= 1
        A = Int(h[A + 2])
    end
    return u + j
end

@inline function _tiff_lzw_add!(h::Vector{UInt32}, K::Int, V::Int, s::Int, c::Int)
    j = K << 2
    if j < 16384
        a = s << 2
        @inbounds begin
            h[j + 1] = h[(c << 2) + 4]
            h[j + 2] = a
            h[j + 3] = h[a + 3] + 1
            h[j + 4] = h[a + 4]
        end
    end
    K += 1
    (K + 1 == 1 << V && V != 12) && (V += 1)
    return K, V
end

const _TIFF_INFLATE_LIMIT_MSG = "DEFLATE output exceeds expected size"

# Compression = 8 or 32946: UTIF inflates the bytes between the two-byte zlib
# header and the four-byte Adler-32 trailer, and drops a strip whose output
# would not fit in the buffer.
function _tiff_deflate!(ctx::_TiffDecodeContext, off::Int, len::Int, tgt::Vector{UInt8}, toff::Int)
    len >= 6 || _image_format_error("TIFF Deflate strip or tile at offset $off is shorter than its zlib framing")
    src = view(ctx.bytes, (off + 3):(off + len - 4))
    room = length(tgt) - toff
    out = try
        _inflate_stream!(_BitReader(src), room)
    catch err
        err isa ErrorException || rethrow()
        err.msg == _TIFF_INFLATE_LIMIT_MSG && return nothing
        _image_format_error("TIFF Deflate data at offset $off is corrupt: $(err.msg)")
    end
    copyto!(tgt, toff + 1, out, 1, length(out))
    return nothing
end

# Compression = 7: UTIF.decode._decodeNewJPEG joins JPEGTables (without its
# EOI) and the strip (without its SOI), decodes it to RGB and copies the
# samples. UTIF decodes with its own pdf.js-derived decoder; Diff3D uses its
# libjpeg-turbo decoder (see `load_tiff`).
function _tiff_jpeg!(ctx::_TiffDecodeContext, off::Int, len::Int, tgt::Vector{UInt8}, toff::Int)
    data = ctx.bytes
    tables = ctx.jpeg_tables
    buf = if !isempty(tables)
        b = UInt8[]
        sizehint!(b, length(tables) + len)
        for i in 1:(length(tables) - 1)
            (tables[i] == 0xff && tables[i + 1] == 0xd9) && break
            push!(b, tables[i])
        end
        if len >= 2 && !(data[off + 1] == 0xff && data[off + 2] == 0xd8)
            push!(b, data[off + 1], data[off + 2])
        end
        for i in 2:(len - 1)
            push!(b, data[off + i + 1])
        end
        b
    else
        data[(off + 1):(off + len)]
    end
    img = _as_argument_error(() -> _jpeg_decode_rgb8(buf), "TIFF JPEG strip or tile at offset $off")
    H, W = size(img, 1), size(img, 2)
    nt = length(tgt)
    @inbounds for y in 1:H, x in 1:W, c in 1:3
        q = toff + ((y - 1) * W + (x - 1)) * 3 + c
        q <= nt && (tgt[q] = img[y, x, c])
    end
    ctx.photometric == 6 && (ctx.photometric = 2)
    return nothing
end

# Compression = 32809: UTIF.decode._decodeThunder (4-bit ThunderScan). The
# nibble for output position q goes to the high half when q is even.
const _TIFF_THUNDER_D2 = (0, 1, 0, -1)
const _TIFF_THUNDER_D3 = (0, 1, 2, 3, 0, -3, -2, -1)

@inline function _tiff_thunder_put!(tgt::Vector{UInt8}, nt::Int, q::Int, v::Int,
                                    row_end::Int, row_stride::Int, padding::Int)
    k = q >>> 1
    k < nt || return q, row_end
    @inbounds tgt[k + 1] |= UInt8(v << (4 * ((1 - q) & 1)))
    q += 1
    return q == row_end ? (q + padding, row_end + row_stride) : (q, row_end)
end

function _tiff_thunder!(ctx::_TiffDecodeContext, off::Int, len::Int, tgt::Vector{UInt8},
                        toff::Int, w::Int, h::Int)
    data = ctx.bytes
    rowbytes = cld(w, 2)
    nt = toff + min(length(tgt) - toff, h * rowbytes)
    lim = off + len
    qoff = toff * 2
    row_end = qoff + w
    row_stride = 2 * rowbytes
    padding = row_stride - w
    px = 0
    @inbounds while off < lim && (qoff >>> 1) < nt
        b = Int(data[off + 1])
        msk = b >>> 6
        n = b & 63
        off += 1
        if msk == 3
            px = n & 15
            qoff, row_end = _tiff_thunder_put!(tgt, nt, qoff, px, row_end, row_stride, padding)
        elseif msk == 0
            for _ in 1:n
                qoff, row_end = _tiff_thunder_put!(tgt, nt, qoff, px, row_end, row_stride, padding)
            end
        elseif msk == 2
            for i in 0:1
                d = (n >>> (3 * (1 - i))) & 7
                if d != 4
                    px = (px + _TIFF_THUNDER_D3[d + 1]) & 15
                    qoff, row_end = _tiff_thunder_put!(tgt, nt, qoff, px, row_end, row_stride, padding)
                end
            end
        else
            for i in 0:2
                d = (n >>> (2 * (2 - i))) & 3
                if d != 2
                    px = (px + _TIFF_THUNDER_D2[d + 1]) & 15
                    qoff, row_end = _tiff_thunder_put!(tgt, nt, qoff, px, row_end, row_stride, padding)
                end
            end
        end
        # A new scanline starts with predictor zero. Keep decoding a legacy
        # run that spans rows, and reset when the next code starts a row.
        qoff == row_end - w && (px = 0)
    end
    return nothing
end

# ---- CCITT T.4 / T.6: UTIF.decode._decodeG2/_decodeG3/_decodeG4 ----
# UTIF matches the bits read so far, as a string, against the run-length code
# tables (UTIF.decode._lens) and the 2-D mode codes. Here a word of `len` bits
# with value `v` is keyed by (1 << len) | v. A coded line longer than the
# width is an error (UTIF stops producing rows).

const _TIFF_CCITT_LENS = let
    termW = split("00110101,000111,0111,1000,1011,1100,1110,1111,10011,10100,00111,01000,001000,000011,110100,110101," *
                  "101010,101011,0100111,0001100,0001000,0010111,0000011,0000100,0101000,0101011,0010011,0100100,0011000,00000010,00000011,00011010," *
                  "00011011,00010010,00010011,00010100,00010101,00010110,00010111,00101000,00101001,00101010,00101011,00101100,00101101,00000100,00000101,00001010," *
                  "00001011,01010010,01010011,01010100,01010101,00100100,00100101,01011000,01011001,01011010,01011011,01001010,01001011,00110010,00110011,00110100", ",")
    termB = split("0000110111,010,11,10,011,0011,0010,00011,000101,000100,0000100,0000101,0000111,00000100,00000111,000011000," *
                  "0000010111,0000011000,0000001000,00001100111,00001101000,00001101100,00000110111,00000101000,00000010111,00000011000,000011001010,000011001011,000011001100,000011001101,000001101000,000001101001," *
                  "000001101010,000001101011,000011010010,000011010011,000011010100,000011010101,000011010110,000011010111,000001101100,000001101101,000011011010,000011011011,000001010100,000001010101,000001010110,000001010111," *
                  "000001100100,000001100101,000001010010,000001010011,000000100100,000000110111,000000111000,000000100111,000000101000,000001011000,000001011001,000000101011,000000101100,000001011010,000001100110,000001100111", ",")
    makeW = split("11011,10010,010111,0110111,00110110,00110111,01100100,01100101,01101000,01100111,011001100,011001101,011010010,011010011,011010100,011010101,011010110," *
                  "011010111,011011000,011011001,011011010,011011011,010011000,010011001,010011010,011000,010011011", ",")
    makeB = split("0000001111,000011001000,000011001001,000001011011,000000110011,000000110100,000000110101,0000001101100,0000001101101,0000001001010,0000001001011,0000001001100," *
                  "0000001001101,0000001110010,0000001110011,0000001110100,0000001110101,0000001110110,0000001110111,0000001010010,0000001010011,0000001010100,0000001010101,0000001011010," *
                  "0000001011011,0000001100100,0000001100101", ",")
    makeA = split("00000001000,00000001100,00000001101,000000010010,000000010011,000000010100,000000010101,000000010110,000000010111,000000011100,000000011101,000000011110,000000011111", ",")
    tables = (fill(Int32(-1), 1 << 14), fill(Int32(-1), 1 << 14))
    for (tbl, term, make) in ((tables[1], termW, makeW), (tables[2], termB, makeB))
        for (codes, i0, inc) in ((term, 0, 1), (make, 64, 64), (makeA, 1792, 64))
            for (i, c) in enumerate(codes)
                tbl[((1 << length(c)) | parse(Int, c; base=2)) + 1] = i0 + (i - 1) * inc
            end
        end
    end
    tables
end

const _TIFF_CCITT_MAX_CODE_BITS = 13

@inline function _ccitt_lookup(clr::Int, wlen::Int, wval::UInt64)
    wlen <= _TIFF_CCITT_MAX_CODE_BITS || return -1
    key = (1 << wlen) | Int(wval & ((UInt64(1) << wlen) - 1))
    return Int(@inbounds _TIFF_CCITT_LENS[clr + 1][key + 1])
end

# UTIF.decode._dmap: vertical-mode codes and their offsets.
@inline function _ccitt_vertical(wlen::Int, wval::UInt64)
    wlen == 1 && wval == 0x1 && return 0
    if wlen == 3
        wval == 0x3 && return 1
        wval == 0x2 && return -1
    elseif wlen == 6
        wval == 0x3 && return 2
        wval == 0x2 && return -2
    elseif wlen == 7
        wval == 0x3 && return 3
        wval == 0x2 && return -3
    end
    return typemin(Int)
end

# One decoded line and the changing elements of the reference line
# (UTIF.decode._makeDiff: position and new colour, then (len, 0), (len, 1)).
mutable struct _CcittState
    line::Vector{Int8}
    nline::Int
    width::Int
    pos::Vector{Int}
    col::Vector{Int8}
    npos::Int
end

function _CcittState(w::Int)
    st = _CcittState(Vector{Int8}(undef, w), 0, w, Vector{Int}(undef, w + 3),
                     Vector{Int8}(undef, w + 3), 0)
    fill!(st.line, Int8(0))
    st.nline = w
    _ccitt_make_diff!(st)
    st.nline = 0
    return st
end

function _ccitt_add!(st::_CcittState, n::Int, clr::Int)
    n <= 0 && return nothing
    n <= st.width - st.nline ||
        _image_format_error("TIFF CCITT data is corrupt: a coded line is longer than the image width $(st.width)")
    fill!(view(st.line, (st.nline + 1):(st.nline + n)), Int8(clr))
    st.nline += n
    return nothing
end

# Reference line from the current line (positions are 0-based like UTIF's).
function _ccitt_make_diff!(st::_CcittState)
    k = 0
    line = st.line
    len = st.nline
    @inbounds begin
        if len >= 1 && line[1] == 1
            k += 1; st.pos[k] = 0; st.col[k] = 1
        end
        for i in 1:(len - 1)
            if line[i] != line[i + 1]
                k += 1; st.pos[k] = i; st.col[k] = line[i + 1]
            end
        end
        k += 1; st.pos[k] = len; st.col[k] = 0
        k += 1; st.pos[k] = len; st.col[k] = 1
    end
    st.npos = k
    return nothing
end

# UTIF.decode._findDiff: the first changing element at or after x with colour
# clr. Positions are non-decreasing, so a binary search finds the first one at
# or after x.
function _ccitt_find(st::_CcittState, x::Int, clr::Int)
    lo, hi = 1, st.npos + 1
    @inbounds while lo < hi
        mid = (lo + hi) >>> 1
        st.pos[mid] >= x ? (hi = mid) : (lo = mid + 1)
    end
    @inbounds for i in lo:st.npos
        st.col[i] == clr && return st.pos[i]
    end
    _image_format_error("TIFF CCITT data is corrupt: a 2-D code refers past the reference line")
end

function _ccitt_write!(st::_CcittState, tgt::Vector{UInt8}, boff::Int)
    nt = length(tgt)
    @inbounds for i in 0:(st.nline - 1)
        if st.line[i + 1] == 1
            q = (boff + i) >>> 3
            q < nt && (tgt[q + 1] |= UInt8(1) << (7 - ((boff + i) & 7)))
        end
    end
    return nothing
end

@inline function _ccitt_bit(data::Vector{UInt8}, boff::Int, fo::Int)
    b = @inbounds data[(boff >>> 3) + 1]
    return fo == 1 ? Int((b >>> (7 - (boff & 7))) & 0x1) : Int((b >>> (boff & 7)) & 0x1)
end

# 2-D mode codes (pass "0001", horizontal "001", vertical) for G3 2-D lines and
# G4. Returns (a0, clr, horizontal, matched).
@inline function _ccitt_2d_step!(st::_CcittState, a0::Int, clr::Int, wlen::Int, wval::UInt64)
    if wlen == 4 && wval == 0x1
        b1 = _ccitt_find(st, a0 + (a0 == 0 ? 0 : 1), 1 - clr)
        b2 = _ccitt_find(st, b1, clr)
        _ccitt_add!(st, b2 - a0, clr)
        return b2, clr, false, true
    elseif wlen == 3 && wval == 0x1
        return a0, clr, true, true
    end
    d = _ccitt_vertical(wlen, wval)
    if d != typemin(Int)
        b1 = _ccitt_find(st, a0 + (a0 == 0 ? 0 : 1), 1 - clr)
        a1 = b1 + d
        _ccitt_add!(st, a1 - a0, clr)
        return a1, 1 - clr, false, true
    end
    return a0, clr, false, false
end

# Bits past the end of the file read as 0 in UTIF; no code is all zeros, so
# decoding stops there without changing the output.
function _tiff_g4!(ctx::_TiffDecodeContext, off::Int, slen::Int, tgt::Vector{UInt8}, toff::Int, w::Int)
    data = ctx.bytes
    fo = ctx.fill_order
    st = _CcittState(w)
    boff = off << 3
    stop = min(off + slen, length(data))
    wlen = 0; wval = UInt64(0); runlen = 0
    a0 = 0; clr = 0; y = 0
    horizontal = false; to_read = 0
    bipl = cld(w, 8) * 8
    while (boff >>> 3) < stop
        bit = _ccitt_bit(data, boff, fo)
        boff += 1
        wlen = min(wlen + 1, 64); wval = (wval << 1) | UInt64(bit)
        if horizontal
            dl = _ccitt_lookup(clr, wlen, wval)
            if dl >= 0
                wlen = 0; wval = UInt64(0); runlen += dl
                if dl < 64
                    _ccitt_add!(st, runlen, clr)
                    a0 += runlen; clr = 1 - clr; runlen = 0
                    to_read -= 1
                    to_read == 0 && (horizontal = false)
                end
            end
        else
            a0, clr, horizontal, matched = _ccitt_2d_step!(st, a0, clr, wlen, wval)
            if matched
                wlen = 0; wval = UInt64(0)
                horizontal && (to_read = 2)
            end
        end
        if st.nline == w && !horizontal
            _ccitt_write!(st, tgt, toff * 8 + y * bipl)
            clr = 0; y += 1; a0 = 0
            _ccitt_make_diff!(st)
            st.nline = 0
        end
    end
    return nothing
end

function _tiff_g3!(ctx::_TiffDecodeContext, off::Int, slen::Int, tgt::Vector{UInt8}, toff::Int, w::Int)
    data = ctx.bytes
    fo = ctx.fill_order
    two_dim = ctx.t4_2d
    st = _CcittState(w)
    st.nline = w                 # UTIF starts from a line of w zeros
    st.npos = 0                  # and no reference line
    boff = off << 3
    stop = min(off + slen, length(data))
    wlen = 0; wval = UInt64(0); runlen = 0
    a0 = 0; clr = 0; y = -1
    horizontal = false; to_read = 0; is1d = true
    bipl = cld(w, 8) * 8
    while (boff >>> 3) < stop
        bit = _ccitt_bit(data, boff, fo)
        boff += 1
        wlen = min(wlen + 1, 64); wval = (wval << 1) | UInt64(bit)
        if is1d || horizontal
            dl = _ccitt_lookup(clr, wlen, wval)
            if dl >= 0
                wlen = 0; wval = UInt64(0); runlen += dl
                if dl < 64
                    _ccitt_add!(st, runlen, clr)
                    if !is1d
                        a0 += runlen
                        to_read -= 1
                        to_read == 0 && (horizontal = false)
                    end
                    clr = 1 - clr; runlen = 0
                end
            end
        else
            st.npos == 0 && _image_format_error("TIFF CCITT data is corrupt: a 2-D line has no reference line")
            a0, clr, horizontal, matched = _ccitt_2d_step!(st, a0, clr, wlen, wval)
            if matched
                wlen = 0; wval = UInt64(0)
                horizontal && (to_read = 2)
            end
        end
        if wlen >= 12 && (wval & 0xfff) == 0x001      # EOL "000000000001"
            y >= 0 && _ccitt_write!(st, tgt, toff * 8 + y * bipl)
            if two_dim
                is1d = (boff >>> 3) < length(data) && _ccitt_bit(data, boff, fo) == 1
                boff += 1
            end
            wlen = 0; wval = UInt64(0); clr = 0; y += 1; a0 = 0
            _ccitt_make_diff!(st)
            st.nline = 0
        end
    end
    st.nline == w && _ccitt_write!(st, tgt, toff * 8 + y * bipl)
    return nothing
end

function _tiff_g2!(ctx::_TiffDecodeContext, off::Int, slen::Int, tgt::Vector{UInt8}, toff::Int, w::Int)
    data = ctx.bytes
    fo = ctx.fill_order
    st = _CcittState(w)
    boff = off << 3
    stop = min(off + slen, length(data))
    wlen = 0; wval = UInt64(0)
    clr = 0; y = 0
    bipl = cld(w, 8) * 8
    while (boff >>> 3) < stop
        bit = _ccitt_bit(data, boff, fo)
        boff += 1
        wlen = min(wlen + 1, 64); wval = (wval << 1) | UInt64(bit)
        len = _ccitt_lookup(clr, wlen, wval)
        if len >= 0
            _ccitt_add!(st, len, clr)
            wlen = 0; wval = UInt64(0)
            len < 64 && (clr = 1 - clr)
            if st.nline == w
                _ccitt_write!(st, tgt, toff * 8 + y * bipl)
                st.nline = 0; y += 1; clr = 0
                (boff & 7) != 0 && (boff += 8 - (boff & 7))
                len >= 64 && (boff += 8)
            end
        end
    end
    return nothing
end

# ---- UTIF.decode._decompress: dispatch, 16-bit byte swap and predictors ----

@inline _tiff_get(tgt::Vector{UInt8}, nt::Int, i::Int) = i < nt ? Int(@inbounds tgt[i + 1]) : 0
@inline function _tiff_set!(tgt::Vector{UInt8}, nt::Int, i::Int, v::Int)
    i < nt && (@inbounds tgt[i + 1] = v % UInt8)
    return nothing
end

function _tiff_decompress!(ctx::_TiffDecodeContext, off::Int, len::Int, tgt::Vector{UInt8},
                           toff::Int, w::Int, h::Int, lzw::Vector{UInt32}, row::Vector{UInt8})
    toff < length(tgt) || return nothing          # nothing of this strip is kept
    (off >= 0 && len >= 0 && off + len <= length(ctx.bytes)) ||
        _image_format_error("TIFF strip or tile at offset $off ($len bytes) runs past the end of the file")
    cmpr = ctx.cmpr
    if cmpr == 1
        _tiff_copy!(ctx, off, len, tgt, toff)
    elseif cmpr == 2
        _tiff_g2!(ctx, off, len, tgt, toff, w)
    elseif cmpr == 3
        _tiff_g3!(ctx, off, len, tgt, toff, w)
    elseif cmpr == 4
        _tiff_g4!(ctx, off, len, tgt, toff, w)
    elseif cmpr == 5
        _tiff_lzw!(ctx, off, len, tgt, toff, lzw)
    elseif cmpr == 7
        _tiff_jpeg!(ctx, off, len, tgt, toff)
    elseif cmpr == 8 || cmpr == 32946
        _tiff_deflate!(ctx, off, len, tgt, toff)
    elseif cmpr == 32773
        _tiff_packbits!(ctx, off, len, tgt, toff)
    else
        _tiff_thunder!(ctx, off, len, tgt, toff, w, h)
    end
    bps = ctx.bps
    noc = ctx.noc
    bpp = (bps * noc) >>> 3
    bpl = cld(bps * noc * w, 8)
    nt = length(tgt)
    if ctx.swap16
        @inbounds for y in 0:(h - 1)
            roff = toff + y * bpl
            roff >= nt && break
            for x in 1:2:(bpl - 1)
                i = roff + x
                if i < nt
                    tgt[i + 1], tgt[i] = tgt[i], tgt[i + 1]
                elseif i - 1 < nt
                    tgt[i] = 0x00             # swapped with an undefined byte
                end
            end
        end
    end
    if ctx.predictor == 2
        @inbounds for y in 0:(h - 1)
            ntoff = toff + y * bpl
            ntoff >= nt && break
            if bps == 16
                for j in bpp:2:(bpl - 1)
                    k = ntoff + j
                    nv = ((_tiff_get(tgt, nt, k + 1) << 8) | _tiff_get(tgt, nt, k)) +
                         ((_tiff_get(tgt, nt, k - bpp + 1) << 8) | _tiff_get(tgt, nt, k - bpp))
                    _tiff_set!(tgt, nt, k, nv & 255)
                    _tiff_set!(tgt, nt, k + 1, (nv >>> 8) & 255)
                end
            elseif noc == 3
                for j in 3:3:(bpl - 1), c in 0:2
                    k = ntoff + j + c
                    _tiff_set!(tgt, nt, k, (_tiff_get(tgt, nt, k) + _tiff_get(tgt, nt, k - 3)) & 255)
                end
            else
                for j in bpp:(bpl - 1)
                    k = ntoff + j
                    _tiff_set!(tgt, nt, k, (_tiff_get(tgt, nt, k) + _tiff_get(tgt, nt, k - bpp)) & 255)
                end
            end
        end
    elseif ctx.predictor == 3
        _tiff_float_predictor!(tgt, toff, h, bpl, noc, ctx.file_le, row)
    end
    return nothing
end

# Predictor = 3 (floating point, Adobe Photoshop TIFF Technical Note 3), which
# UTIF ignores: undo the byte-wise horizontal differencing (stride = samples
# per pixel), then regroup the byte planes (most significant first) into
# 32-bit samples in the file's byte order, as uncompressed data would be.
function _tiff_float_predictor!(tgt::Vector{UInt8}, toff::Int, h::Int, bpl::Int,
                                noc::Int, file_le::Bool, row::Vector{UInt8})
    nt = length(tgt)
    wc = bpl ÷ 4
    @inbounds for y in 0:(h - 1)
        r0 = toff + y * bpl
        r0 + bpl <= nt || break
        for i in (noc + 1):bpl
            tgt[r0 + i] += tgt[r0 + i - noc]
        end
        copyto!(row, 1, tgt, r0 + 1, bpl)
        for k in 0:(wc - 1), b in 0:3
            src = row[b * wc + k + 1]                  # byte plane b: significance 3 - b
            tgt[r0 + 4k + (file_le ? 3 - b : b) + 1] = src
        end
    end
    return nothing
end

# UTIF._copyTile
function _tiff_copy_tile!(tb::Vector{UInt8}, tw::Int, th::Int, b::Vector{UInt8}, w::Int,
                          h::Int, xoff::Int, yoff::Int)
    xlim = min(tw, w - xoff)
    ylim = min(th, h - yoff)
    nb = length(b)
    ntb = length(tb)
    @inbounds for y in 0:(ylim - 1)
        tof = (yoff + y) * w + xoff
        sof = y * tw
        for x in 0:(xlim - 1)
            tof + x < nb || break
            b[tof + x + 1] = sof + x < ntb ? tb[sof + x + 1] : 0x00
        end
    end
    return nothing
end

const _TIFF_COMPRESSION_NAMES = Dict(
    6 => "old-style JPEG (6)", 9 => "JPEG XL / VC-5 (9)", 32767 => "Sony ARW (32767)",
    34316 => "Panasonic RW2 (34316)", 34676 => "SGI LogLuv32 (34676)",
    34677 => "SGI LogLuv24 (34677)", 34712 => "JPEG 2000 (34712)", 34713 => "Nikon NEF (34713)",
    34887 => "LERC (34887)", 34892 => "lossy JPEG (34892)", 34925 => "LZMA (34925)",
    50000 => "Zstandard (50000)", 50001 => "WebP (50001)", 32771 => "NeXT 2-bit (32771)")

# Maximum decoded bytes per file byte for each compression (no slack for
# uncompressed data, which must lie in the file; its buffer can be up to 1.5
# times the data for 2x1-subsampled YCbCr, so 2 is allowed): PackBits repeats one byte
# 128 times from 2, an LZW code of 12 bits yields at most 3839 bytes, DEFLATE
# at most 1032 bytes per byte, a baseline JPEG block needs 2 bits, and a
# ThunderScan byte expands to 63 4-bit pixels.
function _tiff_max_ratio(cmpr::Int)
    cmpr == 1 && return 2
    cmpr == 32773 && return 64
    cmpr == 5 && return 2560
    (cmpr == 8 || cmpr == 32946) && return 1032
    cmpr == 7 && return 1024
    cmpr == 32809 && return 32
    return 4096                                  # CCITT
end

# Compressed images may also be up to this many pixels larger than the ratio
# allows, for small files. The bound is in pixels because the output (RGBA8,
# then Float64 RGBA: 36 bytes per pixel) grows with the pixel count, not with
# the packed size: a 16 MiB byte slack let a 124-byte 1-bit file claim
# 134 million pixels, about 4.8 GB of output.
const _TIFF_SLACK_PIXELS = 1 << 20

# Most packed bytes (`bipp`-bit pixels) an `n`-byte file may decode to.
_tiff_decode_budget(cmpr::Int, n::Int, bipp::Int) =
    _tiff_max_ratio(cmpr) * n + (cmpr == 1 ? 0 : cld(_TIFF_SLACK_PIXELS * min(bipp, 128), 8))

# Decode the strips or tiles at `soff`/`bcnt` (0-based offsets, used from
# index `first`) into a `w`×`h` buffer of `bipp`-bit pixels laid out as
# UTIF.decodeImage does. Returns the number of decoded bytes (UTIF's
# ceil(bilen / 8)).
function _tiff_decode_into!(ctx::_TiffDecodeContext, buf::Vector{UInt8}, w::Int, h::Int,
                            bipp::Int, soff::Vector{Int}, bcnt::Vector{Int}, first::Int,
                            tiled::Bool, tw::Int, th::Int, rps::Int, nchunks::Int,
                            lzw::Vector{UInt32}, row::Vector{UInt8})
    if tiled
        tx = cld(w, tw)
        ty = cld(h, th)
        tbuff = zeros(UInt8, cld(tw * th * bipp, 8))
        for y in 0:(ty - 1), x in 0:(tx - 1)
            i = first + y * tx + x
            fill!(tbuff, 0x00)
            _tiff_decompress!(ctx, soff[i + 1], bcnt[i + 1], tbuff, 0, tw, th, lzw, row)
            _tiff_copy_tile!(tbuff, cld(tw * bipp, 8), th, buf, cld(w * bipp, 8), h,
                             cld(x * tw * bipp, 8), y * th)
        end
        return length(buf)
    end
    bipl = cld(w * bipp, 8) * 8
    bilen = 0
    for k in 0:(nchunks - 1)
        i = first + k
        _tiff_decompress!(ctx, soff[i + 1], bcnt[i + 1], buf, cld(bilen, 8), w, rps, lzw, row)
        bilen += bipl * rps
    end
    return cld(min(bilen, length(buf) * 8), 8)
end

# Validate the photometric interpretation, sample layout and the UTIF.toRGBA8
# branch that will convert the image, before anything is decoded.
function _tiff_check_conversion(intp::Int, bps::Int, smpls::Int, sfmt::Int, ifd::_TiffIFD,
                                bytes, tiled::Bool, w::Int, cmpr::Int)
    combo = "photometric interpretation $intp with $smpls $bps-bit sample(s)"
    if intp == 0 || intp == 1
        if intp == 1 && bps == 32 && sfmt != 3
            _image_format_error("TIFF greyscale images with 32-bit samples must be floating point (SampleFormat 3)")
        end
        bps in (1, 2, 4, 8, 16) || (intp == 1 && bps == 32) ||
            _image_format_error("TIFF $combo is not supported")
        # UTIF skips extra samples only for 8-bit black-is-zero data and
        # misreads the others.
        smpls == 1 || (intp == 1 && bps == 8) ||
            _image_format_error("TIFF greyscale $combo is not supported: three.js (UTIF) reads it with the wrong sample stride")
    elseif intp == 2
        ok = (bps == 8 && smpls != 2) || (bps == 16 && smpls in (3, 4)) ||
             (bps == 32 && smpls in (3, 4))
        ok || _image_format_error("TIFF RGB $combo is not supported")
        # UTIF reads every 32-bit RGB sample as a float (utif.module.js:1347).
        bps == 32 && sfmt != 3 &&
            _image_format_error("TIFF RGB images with 32-bit samples must be floating point (SampleFormat 3)")
    elseif intp == 3
        bps in (1, 2, 4, 8) || _image_format_error("TIFF palette $combo is not supported")
        smpls == 1 || bps == 8 ||
            _image_format_error("TIFF palette $combo is not supported: three.js (UTIF) reads it with the wrong sample stride")
        _tiff_has(ifd, 320) || _image_format_error("TIFF palette image has no ColorMap")
    elseif intp == 5
        (bps == 8 && smpls >= 4) || _image_format_error("TIFF CMYK $combo is not supported")
    elseif intp == 6
        cmpr == 7 && return nothing
        (bps == 8 && smpls == 3) || _image_format_error("TIFF YCbCr $combo is not supported")
        tiled && _image_format_error("TIFF tiled YCbCr images are not supported")
        _tiff_has(ifd, 278) || _image_format_error("TIFF YCbCr image has no RowsPerStrip")
        sub = _tiff_has(ifd, 530) ? _tiff_ints(bytes, ifd, 530) : [2, 2]
        sub == [2, 1] || _image_format_error("TIFF YCbCr subsampling $(join(sub, "x")) is not supported; three.js (UTIF) decodes only 2x1")
        iseven(w) || _image_format_error("TIFF YCbCr images must have an even width")
    elseif intp == 32803
        _image_format_error("TIFF colour filter array (raw sensor) images are not supported")
    else
        _image_format_error("TIFF photometric interpretation $intp is not supported")
    end
    return nothing
end

# JavaScript `~~x` stored into a Uint8Array: truncate, wrap modulo 256; NaN
# and infinities become 0.
@inline _js_uint8(x::Float64) = isfinite(x) ? UInt8(mod(trunc(x), 256.0)) : 0x00

@inline function _tiff_f32le(d::AbstractVector{UInt8}, p::Int)
    return reinterpret(Float32, UInt32(d[p]) | (UInt32(d[p + 1]) << 8) |
                                (UInt32(d[p + 2]) << 16) | (UInt32(d[p + 3]) << 24))
end

# UTIF.toRGBA8's gamma table (pmap) for 32-bit RGB floats: sRGB encoding of
# k / 65535, as Float64 values.
const _TIFF_SRGB_TABLE = let
    g(x) = x < 0.0031308 ? 12.92 * x : 1.055 * x^(1.0 / 2.4) - 0.055
    [g(k / 65535) for k in 0:65535]
end

# UTIF.toRGBA8 for a decoded buffer `data` holding `dlen` bytes.
function _tiff_to_rgba8(data::Vector{UInt8}, dlen::Int, w::Int, h::Int, intp::Int, bps::Int,
                        smpls::Int, ifd::_TiffIFD, bytes, scratch_rps::Int)
    area = w * h
    img = zeros(UInt8, 4 * area)
    bpl = cld(smpls * bps * w, 8)
    @inbounds if intp == 0
        for y in 0:(h - 1)
            off = y * bpl
            io = y * w
            for i in 0:(w - 1)
                qi = (io + i) << 2
                v = if bps == 1
                    (1 - ((data[off + (i >> 3) + 1] >> (7 - (i & 7))) & 1)) * 255
                elseif bps == 2
                    (3 - ((data[off + (i >> 2) + 1] >> (6 - 2 * (i & 3))) & 3)) * 85
                elseif bps == 4
                    (15 - ((data[off + (i >> 1) + 1] >> (4 - 4 * (i & 1))) & 15)) * 17
                elseif bps == 8
                    255 - data[off + i + 1]
                else
                    o = off + 2i
                    px = (Int(data[o + 2]) << 8) | data[o + 1]
                    min(255, 255 - (px >> 8))
                end
                img[qi + 1] = img[qi + 2] = img[qi + 3] = v % UInt8
                img[qi + 4] = 0xff
            end
        end
    elseif intp == 1
        for y in 0:(h - 1)
            off = y * bpl
            io = y * w
            for i in 0:(w - 1)
                qi = (io + i) << 2
                v = if bps == 1
                    ((data[off + (i >> 3) + 1] >> (7 - (i & 7))) & 1) * 0xff
                elseif bps == 2
                    ((data[off + (i >> 2) + 1] >> (6 - 2 * (i & 3))) & 3) * 0x55
                elseif bps == 4
                    ((data[off + (i >> 1) + 1] >> (4 - 4 * (i & 1))) & 15) * 0x11
                elseif bps == 8
                    data[off + i * smpls + 1]
                elseif bps == 16
                    o = off + 2i
                    UInt8(min(255, ((Int(data[o + 2]) << 8) | data[o + 1]) >> 8))
                else
                    _js_uint8(0.5 + 255 * Float64(_tiff_f32le(data, off + 4i + 1)))
                end
                img[qi + 1] = img[qi + 2] = img[qi + 3] = v
                img[qi + 4] = 0xff
            end
        end
    elseif intp == 2
        if bps == 8
            if smpls == 1
                for i in 0:(area - 1)
                    img[4i + 1] = img[4i + 2] = img[4i + 3] = data[i + 1]
                    img[4i + 4] = 0xff
                end
            elseif smpls == 3
                for i in 0:(area - 1)
                    ti = 3i
                    img[4i + 1] = data[ti + 1]; img[4i + 2] = data[ti + 2]; img[4i + 3] = data[ti + 3]
                    img[4i + 4] = 0xff
                end
            else
                for i in 0:(area - 1)
                    ti = i * smpls
                    img[4i + 1] = data[ti + 1]; img[4i + 2] = data[ti + 2]
                    img[4i + 3] = data[ti + 3]; img[4i + 4] = data[ti + 4]
                end
            end
        elseif bps == 16
            for i in 0:(area - 1)
                ti = smpls == 4 ? 8i + 1 : 6i + 1
                img[4i + 1] = data[ti + 1]; img[4i + 2] = data[ti + 3]; img[4i + 3] = data[ti + 5]
                img[4i + 4] = smpls == 4 ? data[ti + 7] : 0xff
            end
        else
            # `data` holds little-endian Float32s (_tiff_decode_rgba8 swaps a
            # big-endian file's words). UTIF instead guesses the byte order:
            # it reads the words as little-endian and byte-swaps all of them
            # when one is negative (utif.module.js:1348-1350), which scrambles
            # a little-endian image holding a negative sample and leaves a
            # big-endian one scrambled whenever no word, or a NaN word, reads
            # as negative; that guess is not reproduced.
            gam(k) = begin
                cv = Float64(_tiff_f32le(data, 4k + 1))
                cv = isnan(cv) ? NaN : max(0.0, min(1.0, cv))
                idx = isnan(cv) ? 0 : Int(trunc(0.5 + cv * 65535))
                Float64(Float32(_TIFF_SRGB_TABLE[idx + 1]))
            end
            for i in 0:(area - 1)
                ti = i * smpls
                img[4i + 1] = _js_uint8(0.5 + gam(ti) * 255)
                img[4i + 2] = _js_uint8(0.5 + gam(ti + 1) * 255)
                img[4i + 3] = _js_uint8(0.5 + gam(ti + 2) * 255)
                img[4i + 4] = smpls == 4 ? _js_uint8(0.5 + gam(ti + 3) * 255) : 0xff
            end
        end
    elseif intp == 3
        map = _tiff_ints(bytes, ifd, 320)
        nmap = length(map)
        cn = 1 << bps
        nexta = bps == 8 && smpls > 1 && _tiff_has(ifd, 338) &&
                _tiff_first(bytes, ifd, 338, 0) != 0
        mapv(k) = k < nmap ? (map[k + 1] >> 8) % UInt8 : 0x00
        for y in 0:(h - 1), x in 0:(w - 1)
            qi = (y * w + x) << 2
            dof = y * bpl
            mi = if bps == 1
                Int((data[dof + (x >>> 3) + 1] >>> (7 - (x & 7))) & 1)
            elseif bps == 2
                Int((data[dof + (x >>> 2) + 1] >>> (6 - 2 * (x & 3))) & 3)
            elseif bps == 4
                Int((data[dof + (x >>> 1) + 1] >>> (4 - 4 * (x & 1))) & 15)
            else
                Int(data[dof + x * smpls + 1])
            end
            img[qi + 1] = mapv(mi); img[qi + 2] = mapv(cn + mi); img[qi + 3] = mapv(2cn + mi)
            img[qi + 4] = nexta ? data[dof + x * smpls + 2] : 0xff
        end
    elseif intp == 5
        got_alpha = smpls > 4
        for i in 0:(area - 1)
            si = i * smpls
            C = 255 - Int(data[si + 1]); M = 255 - Int(data[si + 2]); Y = 255 - Int(data[si + 3])
            K = (255 - Int(data[si + 4])) * (1 / 255)
            img[4i + 1] = UInt8(trunc(C * K + 0.5))
            img[4i + 2] = UInt8(trunc(M * K + 0.5))
            img[4i + 3] = UInt8(trunc(Y * K + 0.5))
            # 255*(1-gotAlpha) + data[si+4]*gotAlpha: the byte after the last
            # pixel is undefined, which makes the last alpha NaN, stored as 0.
            img[4i + 4] = got_alpha ? data[si + 5] : (si + 4 < dlen ? 0xff : 0x00)
        end
    else                                          # intp == 6, 2x1 subsampled YCbCr
        rps = scratch_rps
        for y in 0:rps:(h - 1)
            i = y * w
            for j in 0:(rps * w - 1)
                qi = 4 * (i + j)
                qi < 4 * area || break
                si = 3i + 4 * (j >>> 1)
                Yv = Int(data[si + (j & 1) + 1])
                Cb = Int(data[si + 3]) - 128
                Cr = Int(data[si + 4]) - 128
                r = Yv + ((Cr >> 2) + (Cr >> 3) + (Cr >> 5))
                g = Yv - ((Cb >> 2) + (Cb >> 4) + (Cb >> 5)) - ((Cr >> 1) + (Cr >> 3) + (Cr >> 4) + (Cr >> 5))
                b = Yv + (Cb + (Cb >> 1) + (Cb >> 2) + (Cb >> 6))
                img[qi + 1] = clamp(r, 0, 255) % UInt8
                img[qi + 2] = clamp(g, 0, 255) % UInt8
                img[qi + 3] = clamp(b, 0, 255) % UInt8
                img[qi + 4] = 0xff
            end
        end
    end
    return img
end

# UTIF.decode + UTIF.decodeImage + UTIF.toRGBA8 on ifds[0] (TIFFLoader.parse).
# Returns (width, height, RGBA8 bytes in row-major order, top row first).
function _tiff_decode_rgba8(bytes::Vector{UInt8})
    ifd = _tiff_parse(bytes)
    n = length(bytes)
    get1(tag, default) = _tiff_first(bytes, ifd, tag, default)
    _tiff_has(ifd, 256) || _image_format_error("TIFF image has no ImageWidth")
    _tiff_has(ifd, 257) || _image_format_error("TIFF image has no ImageLength")
    w = get1(256, 0)
    h = get1(257, 0)
    (w > 0 && h > 0) || _image_format_error("TIFF image size $(w)x$(h) is invalid")
    cmpr = get1(259, 1)
    if _tiff_ascii_is(bytes, ifd, 271, "Panasonic") && get1(45, 0) == 6
        cmpr = 34316
    end
    cmpr in (1, 2, 3, 4, 5, 7, 8, 32946, 32773, 32809) ||
        _image_format_error("TIFF compression $(get(_TIFF_COMPRESSION_NAMES, cmpr, string(cmpr))) is not supported")
    fo = get1(266, 1)
    fo in (1, 2) || _image_format_error("TIFF FillOrder $fo is invalid")
    t258 = _tiff_has(ifd, 258) ? _tiff_ints(bytes, ifd, 258) : Int[]
    _tiff_has(ifd, 258) && isempty(t258) && _image_format_error("TIFF BitsPerSample has no values")
    cmpr == 7 && length(t258) > 3 && (t258 = t258[1:3])
    has277 = _tiff_has(ifd, 277)
    spp = get1(277, 1)
    spp >= 1 || _image_format_error("TIFF SamplesPerPixel $spp is invalid")
    !has277 && length(t258) > 1 &&
        _image_format_error("TIFF image lists $(length(t258)) BitsPerSample values but no SamplesPerPixel")
    bps0 = isempty(t258) ? 1 : t258[1]
    bps0 in (1, 2, 4, 8, 16, 32) || _image_format_error("TIFF $bps0-bit samples are not supported")
    all(==(bps0), t258) || _image_format_error("TIFF images with differing BitsPerSample values $(t258) are not supported")
    get1(50885, 0) == 4 && _image_format_error("TIFF Canon sRAW data is not supported")
    has262 = _tiff_has(ifd, 262)
    !has262 && (cmpr == 7 || (cmpr == 1 && _tiff_has(ifd, 279) && _tiff_has(ifd, 278))) &&
        _image_format_error("TIFF image has no PhotometricInterpretation")
    bps = min(32, bps0)
    intp = has262 ? get1(262, 2) : (bps == 1 ? 0 : 2)
    if cmpr == 7
        intp in (2, 6) || _image_format_error("TIFF JPEG-compressed images must be RGB or YCbCr, got photometric interpretation $intp")
        (spp == 3 && bps0 == 8) || _image_format_error("TIFF JPEG-compressed images must have three 8-bit samples")
    end
    cmpr in (2, 3, 4, 32809) && bps * spp != (cmpr == 32809 ? 4 : 1) &&
        _image_format_error("TIFF compression $cmpr needs $(cmpr == 32809 ? 4 : 1)-bit pixels, got $(bps * spp)")
    smpls = spp
    sfmt = get1(339, 1)
    tiled = _tiff_has(ifd, 322)
    _tiff_check_conversion(cmpr == 7 ? 2 : intp, bps, smpls, sfmt, ifd, bytes, tiled, w, cmpr)
    predictor = get1(317, 1)
    predictor == 3 && bps0 != 32 &&
        _image_format_error("TIFF floating-point predictor needs 32-bit samples, got $bps0-bit")
    predictor == 3 && sfmt != 3 &&
        _image_format_error("TIFF floating-point predictor needs floating-point samples (SampleFormat 3)")
    planar = get1(284, 1)
    planar in (1, 2) || _image_format_error("TIFF PlanarConfiguration $planar is invalid")
    separate = planar == 2 && spp > 1
    separate && !(bps0 in (8, 16, 32)) &&
        _image_format_error("TIFF planar (separate) images need 8, 16 or 32-bit samples, got $bps0-bit")
    separate && cmpr in (7, 32809, 2, 3, 4) &&
        _image_format_error("TIFF planar (separate) images cannot use compression $cmpr")
    bipp = bps0 * spp
    bipl = _image_checked_mul(cld(_image_checked_mul(w, bipp, "TIFF image row"), 8), 8, "TIFF image row")
    total = _image_checked_mul(h, bipl >>> 3, "TIFF image")
    budget = _tiff_decode_budget(cmpr, n, bipp)
    total <= budget ||
        _image_format_error("TIFF image $(w)x$(h) ($total decoded bytes) is implausibly large for a $n-byte file")
    # Strip or tile layout.
    tw = th = 0
    rps = 0
    nchunks = 0
    if tiled
        (_tiff_has(ifd, 323) && _tiff_has(ifd, 324) && _tiff_has(ifd, 325)) ||
            _image_format_error("TIFF tiled image lacks TileLength, TileOffsets or TileByteCounts")
        tw = get1(322, 0)
        th = get1(323, 0)
        (tw > 0 && th > 0) || _image_format_error("TIFF tile size $(tw)x$(th) is invalid")
        _image_checked_mul(_image_checked_mul(tw, th, "TIFF tile"), bipp, "TIFF tile") <=
            8 * budget ||
            _image_format_error("TIFF tile size $(tw)x$(th) is implausibly large for a $n-byte file")
        soff = _tiff_ints(bytes, ifd, 324)
        bcnt = _tiff_ints(bytes, ifd, 325)
        nchunks = cld(w, tw) * cld(h, th)
    else
        (_tiff_has(ifd, 273) || _tiff_has(ifd, 324)) ||
            _image_format_error("TIFF image has no StripOffsets")
        soff = _tiff_has(ifd, 273) ? _tiff_ints(bytes, ifd, 273) : _tiff_ints(bytes, ifd, 324)
        if cmpr == 1 && length(soff) == 1 && !separate
            bcnt = [h * (bipl >>> 3)]
        elseif _tiff_has(ifd, 279)
            bcnt = _tiff_ints(bytes, ifd, 279)
        elseif _tiff_has(ifd, 325)
            bcnt = _tiff_ints(bytes, ifd, 325)
        else
            _image_format_error("TIFF image has no StripByteCounts")
        end
        rps = min(get1(278, h), h)
        rps > 0 || _image_format_error("TIFF RowsPerStrip $rps is invalid")
        nchunks = cld(h, rps)
    end
    need = separate ? spp * nchunks : nchunks
    length(soff) >= need ||
        _image_format_error("TIFF image needs $need $(tiled ? "tiles" : "strips") but lists $(length(soff)) offsets")
    length(bcnt) >= need ||
        _image_format_error("TIFF image needs $need $(tiled ? "tile" : "strip") byte counts but lists $(length(bcnt))")
    if !tiled
        # UTIF decodes every listed strip, each RowsPerStrip rows further on;
        # strips after the image are invisible.
        nchunks = separate ? nchunks : length(soff)
        length(bcnt) >= nchunks ||
            _image_format_error("TIFF image lists $(length(soff)) strips but $(length(bcnt)) byte counts")
    end
    jpeg_tables = cmpr == 7 && _tiff_has(ifd, 347) ? _tiff_ints(bytes, ifd, 347) .% UInt8 : UInt8[]
    swap16 = bps == 16 && !ifd.le && !_tiff_has(ifd, 33422)
    # CCITT readers already select the stream's bit order. A TIFF FillOrder
    # of 2 does not reverse ordinary JPEG marker streams.
    payload = fo == 2 && !(cmpr in (2, 3, 4, 7)) ? _TiffReversedBits(bytes) : bytes
    ctx = _TiffDecodeContext(payload, ifd, w, cmpr, fo, (get1(292, 0) & 1) == 1, jpeg_tables,
                             intp, bps, separate ? 1 : spp, predictor, swap16, ifd.le)
    lzw = cmpr == 5 ? Vector{UInt32}(undef, 4096 * 4) : UInt32[]
    row = predictor == 3 ? Vector{UInt8}(undef, separate ? cld(w * bps0, 8) : cld(w * bipp, 8)) :
          UInt8[]
    buf = zeros(UInt8, total)
    dlen = if separate
        # PlanarConfiguration 2, which UTIF rejects: decode each plane as a
        # one-sample image and interleave the samples.
        sb = bps0 >>> 3
        plane = zeros(UInt8, h * cld(w * bps0, 8))
        for p in 0:(spp - 1)
            fill!(plane, 0x00)
            _tiff_decode_into!(ctx, plane, w, h, bps0, soff, bcnt, p * nchunks, tiled, tw, th,
                               rps, nchunks, lzw, row)
            @inbounds for px in 0:(w * h - 1), k in 1:sb
                buf[(px * spp + p) * sb + k] = plane[px * sb + k]
            end
        end
        total
    else
        _tiff_decode_into!(ctx, buf, w, h, bipp, soff, bcnt, 0, tiled, tw, th, rps, nchunks,
                           lzw, row)
    end
    dlen >= total || _image_format_error("TIFF strips do not cover the image")
    if bps == 32 && !ifd.le
        # 32-bit float samples to little-endian, the order _tiff_to_rgba8 reads.
        @inbounds for k in 1:4:(length(buf) - 3)
            buf[k], buf[k + 3] = buf[k + 3], buf[k]
            buf[k + 1], buf[k + 2] = buf[k + 2], buf[k + 1]
        end
    end
    rgba = _tiff_to_rgba8(buf, dlen, w, h, ctx.photometric == 6 && cmpr == 7 ? 2 : ctx.photometric,
                          bps, smpls, ifd, bytes, tiled ? 0 : get1(278, h))
    return w, h, rgba
end

function _decode_tiff(bytes::Vector{UInt8})
    w, h, rgba = _tiff_decode_rgba8(bytes)
    img = Array{Float64}(undef, h, w, 4)
    # Bands of 16 rows keep the row-major source lines in cache while the
    # column-major output is written in order (3.4x faster at 4096x4096).
    @inbounds for y0 in 1:16:h
        y1 = min(y0 + 15, h)
        for c in 1:4, x in 1:w, y in y0:y1
            img[y, x, c] = _JPEG_N0F8_TO_FLOAT64[rgba[((y - 1) * w + (x - 1)) * 4 + c] + 1]
        end
    end
    return img
end

"""
    load_tiff(path) -> Array{Float64,3}

Decode the first image of a TIFF file into an H×W×4 RGBA array with values in
[0, 1] and row 1 at the top of the image, with the pixels three.js
`TIFFLoader` produces (it decodes `ifds[0]` with UTIF.js and converts it with
`UTIF.toRGBA8`).

Supported: little- and big-endian files; strips and tiles; compression none,
CCITT modified Huffman (2), CCITT T.4 (3, 1-D and 2-D) and T.6 (4), LZW (5),
JPEG (7, three 8-bit RGB or YCbCr samples), Deflate (8 and 32946), PackBits
(32773) and ThunderScan (32809); horizontal differencing (Predictor 2) and
the floating-point predictor (3); white-is-zero and black-is-zero greyscale of
1, 2, 4, 8 and 16 bits and 32-bit floats, RGB of 8 and 16 bits (with alpha as
a fourth sample) and 32-bit floats, palette images of 1, 2, 4 and 8 bits
(8-bit with an extra alpha sample), 8-bit CMYK (a fifth sample is alpha) and
2×1-subsampled YCbCr.

Conversions follow UTIF: samples of more than 8 bits keep their high byte;
32-bit RGB floats are clamped to [0, 1] and sRGB-encoded, while 32-bit
greyscale floats are scaled by 255 and wrapped modulo 256 without encoding;
8-bit greyscale drops an alpha sample; CMYK is `(255 - c) (255 - k) / 255`
per channel, and the last pixel of 4-sample CMYK has alpha 0 as in UTIF;
alpha samples are returned as stored, whether associated or unassociated.
The Orientation tag is not applied, and only the first image (IFD) is read.

Pixels match UTIF byte for byte except for JPEG data, which is decoded with
Diff3D's libjpeg-turbo-compatible decoder instead of UTIF's own (pdf.js)
decoder, so JPEG pixels differ by small rounding and chroma-upsampling
amounts, and for Deflate strips that inflate to more than about 16 times
their compressed size: UTIF's inflater stops short there and three.js
returns the rest of the strip as transparent black, while these strips are
inflated completely, and for 32-bit floats, which are read in the file's byte
order: UTIF reads greyscale floats as little-endian and guesses the byte order
of RGB floats (it byte-swaps every word when one reads as negative), so
three.js scrambles big-endian float images and little-endian RGB images that
hold a negative sample. Beyond three.js, planar (`PlanarConfiguration = 2`) images and the
floating-point predictor are decoded; three.js throws on the first and
ignores the second. 2-bit white-is-zero and 4-bit black-is-zero images, which
UTIF leaves transparent black, are scaled like the other depths.

Low-bit-first (FillOrder 2) strips and tiles follow libtiff's byte order for
the chosen codec. JPEG streams are passed to the JPEG decoder in stored order.

Malformed and unsupported files raise an `ArgumentError`, including those
three.js decodes to scrambled or blank pixels: old-style JPEG and the raw
camera compressions, LogLuv, YCbCr subsampling other than 2×1, greyscale with
extra samples (other than 8-bit black-is-zero), 32-bit integer samples,
BigTIFF, and strips or tiles that do not cover the image
or lie outside the file. Tags of a type UTIF cannot read (which make
three.js throw) are ignored.

To bound memory on hostile files, the image's packed sample data may be at
most a fixed multiple of the file size: 2 for uncompressed data, 64 for
PackBits, 2560 for LZW, 1032 for Deflate, 1024 for JPEG, 32 for ThunderScan
and 4096 for CCITT, plus 2^20 pixels for compressed data; larger images raise
an `ArgumentError`. The result takes 32 bytes per pixel, and decoding peaks
at about 40 bytes per pixel.
"""
load_tiff(path::AbstractString) = _decode_tiff(read(path))

"""
    TIFFLoader(path; kwargs...) -> Texture

Load a `.tif`/`.tiff` file with [`load_tiff`](@ref) into a [`Texture`](@ref);
keywords are passed to `Texture`. three.js `TIFFLoader` returns a
`DataTexture` with `flipY = true` (Diff3D's row order, so UVs sample the same
texels), linear magnification, trilinear minification and clamp-to-edge
wrapping (TIFFLoader.js:48-53, DataTextureLoader.js:127-131), which are the
defaults here (`min_filter = :linear_mipmap_linear`, `wrap_s = wrap_t =
:clamp`). The colour space is `Texture`'s default `:srgb`, as the three.js
documentation example sets it.
"""
TIFFLoader(path::AbstractString; min_filter=:linear_mipmap_linear, wrap_s=:clamp, wrap_t=:clamp, kwargs...) =
    Texture(load_tiff(path); min_filter=min_filter, wrap_s=wrap_s, wrap_t=wrap_t, kwargs...)

# ============================== Cube textures ==============================
# three.js CubeTextureLoader (src/loaders/CubeTextureLoader.js) and
# HDRCubeTextureLoader (examples/jsm/loaders/HDRCubeTextureLoader.js): six
# images, `urls[i]` -> `images[i]`, in the CubeTexture order +x, -x, +y, -y,
# +z, -z.

function _cube_paths(paths, label::String)
    length(paths) == 6 ||
        _image_format_error("$label needs six face paths (+x, -x, +y, -y, +z, -z), got $(length(paths))")
    return [String(p) for p in paths]
end

# WebGL cube-map faces are square and share one size (texImage2D raises
# INVALID_VALUE for a non-square face and the texture is incomplete otherwise).
function _cube_check_faces(images, label::String)
    n = size(images[1], 1)
    for (i, img) in enumerate(images)
        h, w = size(img, 1), size(img, 2)
        (h == w == n) ||
            _image_format_error("$label faces must be square and of one size: face $i is $(h)×$(w), face 1 is $(n)×$(size(images[1], 2))")
    end
    return nothing
end

"""
    load_cube_texture(paths; kwargs...) -> CubeTexture

Load six PNG or JPEG images, given in the order +x, -x, +y, -y, +z, -z, into a
[`CubeTexture`](@ref), as three.js `CubeTextureLoader` does (`urls[i]`
becomes face `i`). The faces are sRGB, the colour space three.js sets
(CubeTextureLoader.js:63); other keywords are passed to each face's
[`Texture`](@ref). The faces must be square and of one size, as WebGL requires
of a cube map; otherwise, and for a file that is not PNG or JPEG, an
`ArgumentError` is raised.

Diff3D does not mirror cube textures in X (see the compatibility notes): the
faces are stored and sampled as given, with row 1 at the top of each image,
which is the texel layout three.js uploads (cube textures are not flipped in
Y), while three.js shaders look a cube map up with the X direction negated.
The same six images therefore appear mirrored left to right relative to a
three.js render.
"""
function load_cube_texture(paths::AbstractVector; colorspace::Symbol=:srgb, kwargs...)
    files = _cube_paths(paths, "load_cube_texture")
    images = map(files) do path
        bytes = read(path)
        if _is_png_bytes(bytes)
            _as_argument_error(() -> _decode_png(bytes), "PNG image $path")
        elseif _is_jpeg_bytes(bytes)
            _as_argument_error(() -> _decode_jpeg(bytes; label="JPEG image"), "JPEG image $path")
        else
            _image_format_error("load_cube_texture supports PNG and JPEG faces; $path is neither")
        end
    end
    _cube_check_faces(images, "load_cube_texture")
    return CubeTexture(ntuple(i -> Texture(images[i]; colorspace=colorspace, kwargs...), 6))
end

# One face as three.js HDRLoader.parse converts it (HDRLoader.js:368-395):
# `m * (2^(e - 128) / 255)` for every RGBE pixel, including e = 0, then
# rounded to Float32 (FloatType) or to half through DataUtils.toHalfFloat
# after `min(v, 65504)` (HalfFloatType). The header and scanlines are read with
# Diff3D's RGBE parser, which also accepts the other orientations of the
# resolution line (three.js only reads `-Y h +X w`).
function _hdr_cube_face(bytes::Vector{UInt8}, half::Bool)
    line, pos = _rgbe_read_line(bytes, 1)
    _rgbe_magic_ok(line) || _image_format_error("not a Radiance RGBE/HDR file")
    have_format = false
    resolution = nothing
    while pos <= length(bytes)
        line, pos = _rgbe_read_line(bytes, pos)
        s = strip(line)
        isempty(s) && continue
        resolution = _rgbe_parse_resolution(s)
        resolution === nothing || break
        if startswith(s, "FORMAT=")
            s == "FORMAT=32-bit_rle_rgbe" ||
                _image_format_error("unsupported RGBE format $(repr(s)); expected FORMAT=32-bit_rle_rgbe")
            have_format = true
        end
    end
    have_format || _image_format_error("RGBE FORMAT=32-bit_rle_rgbe header is required")
    resolution === nothing && _image_format_error("RGBE resolution line is missing")
    h, w = resolution.height, resolution.width
    use_rle = 8 <= w <= 0x7fff && _rgbe_has_rle_header(bytes, pos)
    if use_rle
        p = pos
        for _ in 1:h
            p = _rgbe_rle_scanline!(nothing, bytes, p, w)
        end
    else
        needed = _image_checked_mul(_image_checked_mul(4, w, "RGBE scanline data"), h, "RGBE scanline data")
        needed <= length(bytes) - pos + 1 || _image_format_error("RGBE flat scanline data is truncated")
    end
    img = Array{Float64}(undef, h, w, 3)
    buf = Matrix{UInt8}(undef, 4, w)
    flip_x = resolution.x_sign != '+'
    flip_y = resolution.y_sign != '-'
    @inbounds for sy in 1:h
        if use_rle
            pos = _rgbe_rle_scanline!(buf, bytes, pos, w)
        else
            copyto!(buf, 1, bytes, pos, 4w)
            pos += 4w
        end
        row = flip_y ? h - sy + 1 : sy
        for sx in 1:w
            col = flip_x ? w - sx + 1 : sx
            scale = ldexp(1.0, Int(buf[4, sx]) - 128) / 255
            for c in 1:3
                v = Float64(buf[c, sx]) * scale
                img[row, col, c] = half ? Float64(_half_to_float(_three_to_half(min(v, 65504.0)))) :
                                          Float64(Float32(v))
            end
        end
    end
    return img
end

"""
    load_hdr_cube_texture(paths; type=:half, kwargs...) -> CubeTexture

Load six Radiance RGBE (`.hdr`) files, given in the order +x, -x, +y, -y, +z,
-z, into a linear [`CubeTexture`](@ref) with the face values three.js
`HDRCubeTextureLoader` produces: each face is decoded by `HDRLoader`, i.e.
`mantissa / 255 * 2^(exponent - 128)` (HDRLoader.js:368-385), and stored as
half floats by default (`type = :half`, the loader's `HalfFloatType`: values
are clamped to 65504 and rounded to half precision as `DataUtils.toHalfFloat`
does, by truncation) or as single floats (`type = :float`, `FloatType`).
These values are 256/255 of the ones [`load_rgbe`](@ref) returns, which uses
the reference `rgbe.c` scale; an exponent of 0 gives `mantissa / 255 * 2^-128`
(zero at half precision) rather than black. The face textures use linear
minification and magnification without mipmaps, as three.js sets
(HDRCubeTextureLoader.js:70-90); `kwargs` are passed to each face's
[`Texture`](@ref). Faces have three channels (three.js's alpha is 1).

Faces must be square and of one size; malformed files raise an
`ArgumentError`. Beyond three.js, resolution lines other than `-Y h +X w`
are honoured as [`load_rgbe`](@ref) honours them.

Diff3D does not mirror cube textures in X (see [`load_cube_texture`](@ref)
and the compatibility notes): faces are stored as given, row 1 at the top.
"""
function load_hdr_cube_texture(paths::AbstractVector; type::Symbol=:half, colorspace::Symbol=:linear,
                               min_filter=:linear, mag_filter=:linear, kwargs...)
    type in (:half, :float) ||
        _image_format_error("load_hdr_cube_texture type must be :half or :float, got :$type")
    files = _cube_paths(paths, "load_hdr_cube_texture")
    images = map(path -> _as_argument_error(() -> _hdr_cube_face(read(path), type === :half),
                                            "RGBE image $path"), files)
    _cube_check_faces(images, "load_hdr_cube_texture")
    return CubeTexture(ntuple(i -> Texture(images[i]; colorspace=colorspace, min_filter=min_filter,
                                           mag_filter=mag_filter, kwargs...), 6))
end

# ============================== Ultra HDR ==============================
# three.js UltraHDRLoader (examples/jsm/loaders/UltraHDRLoader.js): a JPEG
# whose MPF index (APP2) locates a second JPEG, the gain map, with the gain
# map metadata in XMP (`hdrgm:` attributes, APP1). The HDR image is the SDR
# image scaled per channel by 2^(log boost), converted with three.js's sRGB
# approximation.
#
# r186 also has an ISO 21496-1 branch, but it compares the namespace with the
# bytes from the segment's length field on (UltraHDRLoader.js:216-222,
# `section[ 2 + j ]` with `section` starting at the 0xFF marker), so it never
# matches a well-formed segment and three.js reads no ISO metadata; neither
# does this port.

mutable struct _UltraHDRMeta
    version::String
    base_is_hdr::Bool
    gain_min::Float64
    gain_max::Float64
    gamma::Float64
    offset_sdr::Float64
    offset_hdr::Float64
    cap_min::Float64
    cap_max::Float64
end
_UltraHDRMeta() = _UltraHDRMeta("", false, 0.0, 1.0, 1.0, 0.0, 0.0, 0.0, 1.0)

const _XMP_NAMESPACE = b"http://ns.adobe.com/xap/1.0/\0"

# White space as JavaScript's String.prototype.trim and parseFloat skip it.
_uhdr_js_space(c::Char) = isspace(c) || c == '﻿'

# JavaScript `parseFloat`: leading white space, then the longest prefix that
# is a decimal literal or "Infinity" (with an optional sign); NaN otherwise.
function _uhdr_js_parse_float(s::AbstractString)
    t = String(lstrip(_uhdr_js_space, s))
    b = codeunits(t)
    n = length(b)
    i = 1
    sign = 1.0
    if i <= n && (b[i] == UInt8('+') || b[i] == UInt8('-'))
        b[i] == UInt8('-') && (sign = -1.0)
        i += 1
    end
    startswith(SubString(t, i), "Infinity") && return sign * Inf
    isdig(k) = k <= n && UInt8('0') <= b[k] <= UInt8('9')
    j = i
    digits = 0
    while isdig(j); j += 1; digits += 1; end
    if j <= n && b[j] == UInt8('.')
        j += 1
        while isdig(j); j += 1; digits += 1; end
    end
    digits == 0 && return NaN
    if j <= n && (b[j] == UInt8('e') || b[j] == UInt8('E'))
        k = j + 1
        k <= n && (b[k] == UInt8('+') || b[k] == UInt8('-')) && (k += 1)
        if isdig(k)
            while isdig(k); k += 1; end
            j = k
        end
    end
    lit = String(b[i:(j - 1)])
    return sign * parse(Float64, startswith(lit, ".") ? "0" * lit : lit)
end

# JavaScript `Number(string)`: trimmed; empty is 0; 0x/0o/0b integers; else
# the whole string must be a decimal literal or "Infinity".
function _uhdr_js_number(s::AbstractString)
    t = String(strip(_uhdr_js_space, s))
    isempty(t) && return 0.0
    for (pre, base) in (("0x", 16), ("0X", 16), ("0o", 8), ("0O", 8), ("0b", 2), ("0B", 2))
        if startswith(t, pre)
            digits = t[3:end]
            v = isempty(digits) ? nothing : tryparse(BigInt, digits; base=base)
            return v === nothing ? NaN : Float64(v)
        end
    end
    sign = startswith(t, "-") ? -1.0 : 1.0
    body = startswith(t, "-") || startswith(t, "+") ? t[2:end] : t
    body == "Infinity" && return sign * Inf
    occursin(r"^([0-9]+\.?[0-9]*|\.[0-9]+)([eE][+-]?[0-9]+)?$", body) || return NaN
    return sign * parse(Float64, startswith(body, ".") ? "0" * body : body)
end

const _XML_ENTITIES = Dict("lt" => '<', "gt" => '>', "amp" => '&', "quot" => '"', "apos" => '\'')

# An attribute value with its references replaced and white space normalized
# (XML 1.0 section 3.3.3).
function _xml_attribute_value(s::AbstractString)
    io = IOBuffer()
    i = firstindex(s)
    while i <= lastindex(s)
        c = s[i]
        if c == '&'
            j = findnext(';', s, i)
            j === nothing && _image_format_error("XMP attribute has an unterminated entity reference")
            name = s[nextind(s, i):prevind(s, j)]
            if startswith(name, "#")
                v = startswith(name, "#x") ? tryparse(UInt32, name[3:end]; base=16) : tryparse(UInt32, name[2:end])
                (v === nothing || !isvalid(Char, v) || v == 0) &&
                    _image_format_error("XMP attribute has an invalid character reference &$name;")
                write(io, Char(v))
            else
                haskey(_XML_ENTITIES, name) || _image_format_error("XMP attribute uses an undefined entity &$name;")
                write(io, _XML_ENTITIES[name])
            end
            i = nextind(s, j)
        else
            write(io, c in ('\t', '\n', '\r') ? ' ' : c)
            i = nextind(s, i)
        end
    end
    return String(take!(io))
end

_uhdr_xml_name_char(c::Char) = !(isspace(c) || c in ('/', '>', '=', '<', '"', '\''))

# The elements of an XML document as (qualified name, attributes) in document
# order. Malformed XML raises an ArgumentError: a browser DOMParser returns a
# parser-error document whose content depends on the browser.
function _xml_elements(s::String)
    elems = Tuple{String,Dict{String,String}}[]
    stack = String[]
    n = ncodeunits(s)
    bad(msg) = _image_format_error("XMP metadata is not well-formed XML: $msg")
    skip_space(p) = (while p <= n && isspace(s[p]); p = nextind(s, p); end; p)
    i = 1
    while i <= n
        j = findnext('<', s, i)
        j === nothing && break
        rest = SubString(s, j)
        if startswith(rest, "<!--")
            k = findnext("-->", s, j + 4); k === nothing && bad("unterminated comment"); i = last(k) + 1
        elseif startswith(rest, "<![CDATA[")
            k = findnext("]]>", s, j + 9); k === nothing && bad("unterminated CDATA section"); i = last(k) + 1
        elseif startswith(rest, "<?")
            k = findnext("?>", s, j + 2); k === nothing && bad("unterminated processing instruction"); i = last(k) + 1
        elseif startswith(rest, "<!")
            k = findnext('>', s, j + 2); k === nothing && bad("unterminated declaration"); i = k + 1
        elseif startswith(rest, "</")
            k = findnext('>', s, j + 2); k === nothing && bad("unterminated end tag")
            name = strip(s[(j + 2):prevind(s, k)])
            (isempty(stack) || stack[end] != name) && bad("mismatched end tag </$name>")
            pop!(stack)
            i = k + 1
        else
            p = j + 1
            q = p
            while q <= n && _uhdr_xml_name_char(s[q]); q = nextind(s, q); end
            q == p && bad("empty element name")
            name = s[p:prevind(s, q)]
            attrs = Dict{String,String}()
            p = q
            closed = false
            while true
                p = skip_space(p)
                p > n && bad("unterminated start tag <$name")
                if s[p] == '>'
                    p += 1
                    break
                elseif s[p] == '/'
                    (p + 1 <= n && s[p + 1] == '>') || bad("stray / in <$name")
                    p += 2
                    closed = true
                    break
                end
                a = p
                while p <= n && _uhdr_xml_name_char(s[p]); p = nextind(s, p); end
                a == p && bad("bad attribute in <$name")
                aname = s[a:prevind(s, p)]
                p = skip_space(p)
                (p <= n && s[p] == '=') || bad("attribute $aname has no value")
                p = skip_space(p + 1)
                (p <= n && (s[p] == '"' || s[p] == '\'')) || bad("attribute $aname is not quoted")
                e = findnext(s[p], s, p + 1)
                e === nothing && bad("unterminated value of $aname")
                raw = s[(p + 1):prevind(s, e)]
                occursin('<', raw) && bad("< in the value of $aname")
                haskey(attrs, aname) && bad("duplicate attribute $aname")
                attrs[aname] = _xml_attribute_value(raw)
                p = e + 1
            end
            isempty(stack) && !isempty(elems) && bad("more than one root element")
            push!(elems, (name, attrs))
            closed || push!(stack, name)
            i = p
        end
    end
    isempty(stack) || bad("unclosed element <$(stack[end])>")
    isempty(elems) && bad("no root element")
    return elems
end

# UltraHDRLoader._parseXMPMetadata (UltraHDRLoader.js:538-590): the XML
# between the first '<' and the last '>' of the segment (decoded as UTF-8); a
# packet with a `Container:Directory` element is the primary image's
# descriptor and is skipped; otherwise the attributes of the first
# `rdf:Description` set every field, with three.js's defaults and
# conversions (OffsetSDR/HDR are multiplied by 64).
function _uhdr_parse_xmp!(meta::_UltraHDRMeta, section::AbstractVector{UInt8})
    text = String(copy(section))
    isvalid(text) || (text = String(map(c -> isvalid(c) ? c : '�', collect(text))))
    a = findfirst('<', text)
    b = findlast('>', text)
    (a === nothing || b === nothing || b < a) && _image_format_error("XMP packet has no XML")
    elems = _xml_elements(text[a:b])
    any(e -> e[1] == "Container:Directory", elems) && return meta
    k = findfirst(e -> e[1] == "rdf:Description", elems)
    k === nothing && _image_format_error("XMP gain map packet has no rdf:Description element")
    for e in elems
        startswith(e[1], "hdrgm:") &&
            _image_format_error("XMP gain map field $(e[1]) is given as an element; only attribute values (one channel) are supported")
    end
    attrs = elems[k][2]
    getattr(name) = get(attrs, name, nothing)
    # `parseFloat( attr || default )`: a missing or empty attribute gives the default
    pf(name, default) = (v = getattr(name); v === nothing || isempty(v) ? default : _uhdr_js_parse_float(v))
    # `parseFloat( attr / ( 1 / 64 ) )`: null / (1/64) is 0, else Number(attr) * 64
    off(name) = (v = getattr(name); v === nothing ? 0.0 : _uhdr_js_number(v) / (1 / 64))
    v = getattr("hdrgm:Version")
    meta.version = v === nothing ? "" : v
    meta.base_is_hdr = getattr("hdrgm:BaseRenditionIsHDR") == "True"
    meta.gain_min = pf("hdrgm:GainMapMin", 0.0)
    meta.gain_max = pf("hdrgm:GainMapMax", 1.0)
    meta.gamma = pf("hdrgm:Gamma", 1.0)
    meta.offset_sdr = off("hdrgm:OffsetSDR")
    meta.offset_hdr = off("hdrgm:OffsetHDR")
    meta.cap_min = pf("hdrgm:HDRCapacityMin", 0.0)
    meta.cap_max = pf("hdrgm:HDRCapacityMax", 1.0)
    return meta
end

# The MPF entries (UltraHDRLoader.js:243-304) read at the fixed positions
# three.js uses, relative to the APP2 length field: primary size and offset
# at 60 and 64, gain map size and offset at 76 and 80, in the byte order of
# the MP header; the gain map offset is relative to that header.
function _uhdr_mpf(d::AbstractVector{UInt8}, section_offset::Int, n::Int, off::Int)
    length(d) >= 84 || _image_format_error("Ultra HDR MPF segment at byte $off is truncated")
    le = d[7] == 0x49 && d[8] == 0x49 && d[9] == 0x2a && d[10] == 0x00
    rd(p) = le ? Int(d[p + 1]) | Int(d[p + 2]) << 8 | Int(d[p + 3]) << 16 | Int(d[p + 4]) << 24 :
                 Int(d[p + 1]) << 24 | Int(d[p + 2]) << 16 | Int(d[p + 3]) << 8 | Int(d[p + 4])
    psize, poff = rd(60), rd(64)
    gsize, goff = rd(76), rd(80) + section_offset + 6
    (poff + psize <= n && goff + gsize <= n) || _image_format_error("Ultra HDR MPF entries point outside the file")
    return (poff + 1):(poff + psize), (goff + 1):(goff + gsize)
end

# UltraHDRLoader.parse (UltraHDRLoader.js:112-348): the marker scan, which
# runs over the whole file (both JPEGs, entropy-coded data included), parsing
# the APP1 and APP2 segments in file order. Returns the metadata and the two
# JPEG byte ranges.
function _uhdr_scan(bytes::Vector{UInt8})
    n = length(bytes)
    at(p) = p <= n ? Int(bytes[p]) : 0     # 1-based; an undefined byte is 0 in `<<` and `|`
    meta = _UltraHDRMeta()
    primary = nothing
    gainmap = nothing
    nx = length(_XMP_NAMESPACE)
    off = 0                                 # 0-based, as in three.js
    while off < n - 1
        if bytes[off + 1] != 0xff
            off += 1
            continue
        end
        marker = bytes[off + 2]
        if marker == 0xd8
            off += 2
        elseif marker == 0xe0 || marker == 0xe1 || marker == 0xe2
            seg_end = off + 2 + ((at(off + 3) << 8) | at(off + 4))
            seg_end <= n ||
                _image_format_error("Ultra HDR APP$(marker - 0xe0) segment at byte $off runs past the end of the file")
            section = view(bytes, (off + 1):seg_end)
            if marker == 0xe1
                length(section) >= 4 + nx && view(section, 5:(4 + nx)) == _XMP_NAMESPACE &&
                    _uhdr_parse_xmp!(meta, section)
            elseif marker == 0xe2
                # three.js reads 4 bytes after the length field (DataView RangeError otherwise)
                length(section) >= 8 || _image_format_error("Ultra HDR APP2 segment at byte $off is truncated")
                if view(section, 5:8) == b"MPF\0"
                    primary, gainmap = _uhdr_mpf(view(section, 3:length(section)), off + 2, n, off)
                end
            end
            off = seg_end
        elseif 0xc0 <= marker <= 0xfe && marker != 0xd9 && !(0xd0 <= marker <= 0xd7)
            off += 2 + ((at(off + 3) << 8) | at(off + 4))
        else
            off += 2
        end
    end
    isempty(meta.version) && _image_format_error("not a valid Ultra HDR image: no gain map metadata version")
    (primary === nothing || gainmap === nothing) &&
        _image_format_error("Ultra HDR image has no MPF index locating the primary and gain map images")
    return meta, primary, gainmap
end

# The gain map resampled to the SDR size as three.js gets it from
# `drawImage` on a 2D canvas (UltraHDRLoader.js:651-668). Browsers do not
# specify that filter; this is the one Chromium's software canvas (Skia,
# `willReadFrequently`) applies by default: bilinear with pixel centres at
# half-integers and edges clamped, 4-bit weights and the weighted sum
# truncated. Source columns advance from the first column's Float32 position
# in 32.32 fixed point by the Float64 step src/dst; rows are mapped directly
# in 16.16. Against Chromium (headless shell 1243) canvas output of noise
# images this is exact for 9 of 11 aspect-preserving sizes tested (100x75
# from 256x192, 1203x802 from 300x200, 192x144 from 64x48, 2048x1536 from
# 512x384, 148x116 from 37x29, 32x24 from 96x72, 51x39 from 17x13, 1000x500
# from 250x125, 404x304 from 101x76); 483x322 from 120x80 and 2000x1500
# from 40x30 differ in 0.29 % and 0.61 % of the samples (by up to 16 levels
# on noise, a source texel apart). three.js rejects other sizes.
function _uhdr_resample(gm::Array{UInt8,3}, H::Int, W::Int)
    h, w, _ = size(gm)
    (h, w) == (H, W) && return gm
    # (first texel, second texel, 4-bit weight of the second) from a 16.16 position
    tap(f, src) = (clamp(f >> 16, 0, src - 1) + 1, clamp((f >> 16) + 1, 0, src - 1) + 1, (f >> 12) & 15)
    xscale = w / W
    x0 = floor(Int, Float64(0.5f0 * Float32(xscale) - 0.5f0) * 4294967296.0)
    dx = floor(Int, xscale * 4294967296.0)
    tx = [tap(fld(x0 + (i - 1) * dx, 65536), w) for i in 1:W]
    ty = [tap(floor(Int, ((i - 0.5) * (h / H) - 0.5) * 65536), h) for i in 1:H]
    out = Array{UInt8}(undef, H, W, 3)
    @inbounds for c in 1:3, x in 1:W
        xa, xb, wx = tx[x]
        for y in 1:H
            ya, yb, wy = ty[y]
            v = Int(gm[ya, xa, c]) * (16 - wx) * (16 - wy) + Int(gm[ya, xb, c]) * wx * (16 - wy) +
                Int(gm[yb, xa, c]) * (16 - wx) * wy + Int(gm[yb, xb, c]) * wx * wy
            out[y, x, c] = UInt8(v >> 8)
        end
    end
    return out
end

# UltraHDRLoader.js:33-40 (SRGB_TO_LINEAR) and _srgbToLinear (:592-611).
const _UHDR_SRGB_TO_LINEAR = [(i * 0.003717127 + 0.0521327014)^2.4 for i in 0:1023]
@inline function _uhdr_srgb_to_linear(v::Float64)
    v < 10.31475 && return v * 0.000303527
    v < 1024 && return @inbounds _UHDR_SRGB_TO_LINEAR[unsafe_trunc(Int, v) + 1]
    return (v * 0.003717127 + 0.0521327014)^2.4
end

# _applyGainmapToSDR (UltraHDRLoader.js:682-740) on 8-bit SDR and gain map
# samples of one size. The boost depends only on the channel and the gain map
# sample, so it is tabulated: 2^(logBoost * weight), or 1 where that exponent
# is 0, with logBoost = min + (max - min) * (g / 255)^(1 / gamma).
function _uhdr_apply(meta::_UltraHDRMeta, sdr::Array{UInt8,3}, gm::Array{UInt8,3}, half::Bool)
    H, W, _ = size(sdr)
    max_boost = 1.8^(meta.cap_max * 0.5)
    weight = min(max((log2(max_boost) - meta.cap_min) / (meta.cap_max - meta.cap_min), 0.0), 1.0)
    isnan(weight) &&
        _image_format_error("Ultra HDR gain map metadata gives no display weight (HDRCapacityMin = HDRCapacityMax = 0)")
    gmin, gmax, gamma = meta.gain_min, meta.gain_max, meta.gamma
    inv_gamma = 1.0 / gamma
    boost = Vector{Float64}(undef, 256)
    for g in 0:255
        gv = g * 0.00392156862745098
        rec = gamma == 1.0 ? gv : gv^inv_gamma
        lb = gmin + (gmax - gmin) * rec
        boost[g + 1] = lb * weight == 0.0 ? 1.0 : 2.0^(lb * weight)
    end
    out = Array{Float64}(undef, H, W, 3)
    osdr, ohdr = meta.offset_sdr, meta.offset_hdr
    @inbounds for c in 1:3
        for x in 1:W, y in 1:H
            hdr = (Float64(sdr[y, x, c]) + osdr) * boost[Int(gm[y, x, c]) + 1] - ohdr
            lin = min(max(_uhdr_srgb_to_linear(hdr), 0.0), 65504.0)
            out[y, x, c] = half ? Float64(_half_to_float(_three_to_half(lin))) : Float64(Float32(lin))
        end
    end
    return out
end

function _uhdr_check_meta(meta::_UltraHDRMeta)
    meta.base_is_hdr &&
        _image_format_error("Ultra HDR images whose base rendition is HDR are not supported (three.js UltraHDRLoader does not implement them)")
    vals = (meta.gain_min, meta.gain_max, meta.gamma, meta.offset_sdr, meta.offset_hdr, meta.cap_min, meta.cap_max)
    all(isfinite, vals) || _image_format_error("Ultra HDR gain map metadata has a non-finite value")
    meta.gamma > 0 || _image_format_error("Ultra HDR gain map gamma must be positive")
    return nothing
end

function _decode_ultrahdr(bytes::Vector{UInt8}, half::Bool)
    meta, primary, gainmap = _uhdr_scan(bytes)
    _uhdr_check_meta(meta)
    sdr = _as_argument_error(() -> _jpeg_decode_rgb8(bytes[primary]), "Ultra HDR primary image")
    gm = _as_argument_error(() -> _jpeg_decode_rgb8(bytes[gainmap]), "Ultra HDR gain map image")
    H, W = size(sdr, 1), size(sdr, 2)
    W / H == size(gm, 2) / size(gm, 1) ||
        _image_format_error("Ultra HDR aspect ratio mismatch between the SDR ($(W)×$(H)) and gain map ($(size(gm, 2))×$(size(gm, 1))) images")
    return _uhdr_apply(meta, sdr, _uhdr_resample(gm, H, W), half)
end

"""
    load_ultrahdr(path; type=:half) -> Array{Float64,3}

Decode an Ultra HDR JPEG (a JPEG with a gain map) into a linear H×W×3 HDR
image with row 1 at the top, as three.js `UltraHDRLoader` reconstructs it:
the MPF index locates the SDR and gain map JPEGs, the gain map metadata is
read from XMP (`hdrgm:` attributes), both JPEGs are decoded
(with Diff3D's JPEG decoder; three.js uses the browser's), the gain map is
resampled to the SDR size, and each channel is

    hdr = (sdr + offsetSDR) · 2^(logBoost · w) − offsetHDR,
    logBoost = GainMapMin + (GainMapMax − GainMapMin) · (g / 255)^(1 / Gamma),

with `sdr` and `g` the 8-bit samples and `w` the display weight three.js
derives from `HDRCapacityMin/Max` (UltraHDRLoader.js:682-689), then passed
through three.js's sRGB-to-linear approximation and clamped to [0, 65504].
`type = :half` (three.js's default `HalfFloatType`) rounds the values to half
precision as `DataUtils.toHalfFloat` does (by truncation); `type = :float`
(`FloatType`) rounds them to Float32. three.js's conventions are kept,
including its defaults for missing attributes and `OffsetSDR`/`OffsetHDR`
multiplied by 64. ISO 21496-1 metadata is not read: three.js r186 has a
branch for it that never matches a well-formed segment, so files with only
ISO metadata raise an `ArgumentError`, as three.js throws on them.

Differences from three.js: the gain map is resampled here with the bilinear
filter of Chromium's software canvas, which three.js gets in Chromium (three.js
leaves the filter to the browser's `drawImage`, and other browsers differ;
for a few size ratios Chromium picks a neighbouring source texel in under 1 %
of the samples); APP1 segments other than XMP (such
as Exif) are ignored, where three.js tries to parse them as XML and throws.
Files whose base rendition is HDR (`hdrgm:BaseRenditionIsHDR="True"`), which
three.js does not implement (it treats them as SDR), raise an
`ArgumentError`, as do malformed files, XMP that is not well-formed XML or
gives a gain map field as an element, non-finite metadata (which gives NaN
pixels in three.js), a non-positive gamma, and SDR and gain map images of
different aspect ratios.
"""
function load_ultrahdr(path::AbstractString; type::Symbol=:half)
    type in (:half, :float) || _image_format_error("load_ultrahdr type must be :half or :float, got :$type")
    return _decode_ultrahdr(read(path), type === :half)
end

"""
    UltraHDRLoader(path; type=:half, kwargs...) -> Texture

Load an Ultra HDR JPEG with [`load_ultrahdr`](@ref) into a linear
[`Texture`](@ref); other keywords are passed to `Texture`. The defaults are
those of the three.js `UltraHDRLoader` texture (UltraHDRLoader.js:482-497):
linear colour space, clamp-to-edge wrapping, linear magnification and
trilinear minification.
"""
UltraHDRLoader(path::AbstractString; type::Symbol=:half, colorspace::Symbol=:linear, wrap_s=:clamp,
               wrap_t=:clamp, min_filter=:linear_mipmap_linear, mag_filter=:linear, kwargs...) =
    Texture(load_ultrahdr(path; type=type); colorspace=colorspace, wrap_s=wrap_s, wrap_t=wrap_t,
            min_filter=min_filter, mag_filter=mag_filter, kwargs...)

# ============================== meshopt ==============================
# The meshoptimizer 1.1 decoders that three.js r186 ships compiled to
# WebAssembly in examples/jsm/libs/meshopt_decoder.module.js (decodeVertexBuffer,
# decodeIndexBuffer, decodeIndexSequence, decodeGltfBuffer), ported from
# meshoptimizer src/vertexcodec.cpp, src/indexcodec.cpp and src/vertexfilter.cpp.
# The module instantiates the wasm build with SIMD wherever WebAssembly SIMD is
# available (meshopt_decoder.module.js: `WebAssembly.validate(detector)`), so
# the filters reproduce the SIMD kernels of vertexfilter.cpp (SIMD_WASM): float
# results are rounded to integers by adding 3 << 22 (round half to even, low
# bits kept), the octahedral 16-bit filter reads z as its low 15 bits, and the
# quaternion filter sums squares in the kernel's order. Malformed streams raise
# an ArgumentError where the wasm build returns a negative code.

const _MO_FSNAP = 12582912.0f0          # Float32(3 << 22): vertexfilter.cpp `fsnap`
const _MO_QUAT_SCALE = 32767.0f0 / sqrt(2.0f0)
const _MO_BITS_V0 = (0, 2, 4, 8)        # vertexcodec.cpp kBitsV0
const _MO_BITS_V1 = (0, 1, 2, 4, 8)     # vertexcodec.cpp kBitsV1
const _MO_FILTERS = (:none, :octahedral, :quaternion, :exponential, :color)

@noinline function _mo_malformed(what::AbstractString, code::Int)
    reason = code == -1 ? "unsupported header or version" :
             code == -2 ? "data ends early or is invalid" : "trailing data does not match the format"
    throw(ArgumentError("meshopt: malformed $what data (code $code: $reason)"))
end

function _mo_check_counts(count::Integer, size::Integer)
    count >= 0 || _image_format_error("meshopt: count must be non-negative, got $count")
    size > 0 || _image_format_error("meshopt: element size must be positive, got $size")
    count <= typemax(Int) && size <= typemax(Int) ||
        _image_format_error("meshopt: count or element size is too large")
    return Int(count), Int(size)
end

# Low bits of the float->int rounding of vertexfilter.cpp's SIMD kernels:
# bits(v + 3 << 22) holds round-half-even(v) in its low mantissa bits. A NaN
# (from 0 * Inf when a length or alpha scale is zero) gives a quiet NaN whose
# low bits are 0 on every target; it is mapped to 0 explicitly.
@inline function _mo_snap(v::Float32)
    r = v + _MO_FSNAP
    return isnan(r) ? UInt32(0) : reinterpret(UInt32, r)
end

@inline _mo_u16(b, o::Int) = UInt16(b[o]) | (UInt16(b[o + 1]) << 8)
@inline _mo_i16(b, o::Int) = reinterpret(Int16, _mo_u16(b, o))
@inline function _mo_put16!(b, o::Int, v::UInt32)
    b[o] = v % UInt8
    b[o + 1] = (v >> 8) % UInt8
    return nothing
end

# --------------------------- vertex codec ---------------------------

# vertexcodec.cpp getVertexBlockSize: the block size is part of the format.
_mo_vertex_block_size(vs::Int) = min((8192 ÷ vs) & ~15, 256)

# decodeBytesGroup: 16 values of `bits` bits (sentinel all-ones = escaped
# literal byte after the packed bytes). 2- and 4-bit values are packed most
# significant first, 1-bit values least significant first. `p` is the index
# of the group's first byte; the caller guarantees 24 readable bytes.
function _mo_decode_group!(buf::Vector{UInt8}, bo::Int, src, p::Int, bits::Int)
    if bits == 0
        for i in 1:16
            buf[bo + i] = 0x00
        end
        return p
    elseif bits == 8
        for i in 1:16
            buf[bo + i] = src[p + i - 1]
        end
        return p + 16
    end
    return bits == 1 ? _mo_decode_packed!(buf, bo, src, p, Val(1)) :
           bits == 2 ? _mo_decode_packed!(buf, bo, src, p, Val(2)) :
           _mo_decode_packed!(buf, bo, src, p, Val(4))
end

@inline function _mo_decode_packed!(buf::Vector{UInt8}, bo::Int, src, p::Int, ::Val{B}) where {B}
    sentinel = UInt8((1 << B) - 1)
    per = 8 ÷ B
    q = p + 2 * B
    for i in 0:15
        byte = src[p + i ÷ per]
        shift = B == 1 ? i % 8 : 8 - B * (i % per + 1)
        enc = (byte >> shift) & sentinel
        if enc == sentinel
            buf[bo + i + 1] = src[q]
            q += 1
        else
            buf[bo + i + 1] = enc
        end
    end
    return q
end

# decodeBytes: a 2-bit header per group of 16, then the groups.
function _mo_decode_bytes!(buf::Vector{UInt8}, bo::Int, src, p::Int, n::Int, vca::Int,
                           version::Int, ctrl::Int)
    groups = vca ÷ 16
    hsize = (groups + 3) ÷ 4
    n - p + 1 < hsize && _mo_malformed("vertex buffer", -2)
    hp = p
    p += hsize
    for g in 0:(groups - 1)
        n - p + 1 < 24 && _mo_malformed("vertex buffer", -2)      # kByteGroupDecodeLimit
        bitsk = (src[hp + g ÷ 4] >> (2 * (g % 4))) & 0x03
        bits = version == 0 ? _MO_BITS_V0[Int(bitsk) + 1] : _MO_BITS_V1[ctrl + Int(bitsk) + 1]
        p = _mo_decode_group!(buf, bo + 16 * g, src, p, bits)
    end
    return p
end

function _mo_decode_vertex_buffer(src::AbstractVector{UInt8}, count::Int, vs::Int)
    Base.require_one_based_indexing(src)
    vs <= 256 && vs % 4 == 0 ||
        _image_format_error("meshopt: vertex size must be a multiple of 4 up to 256, got $vs")
    n = length(src)
    n < 1 && _mo_malformed("vertex buffer", -2)
    header = src[1]
    header & 0xf0 == 0xa0 || _mo_malformed("vertex buffer", -1)
    version = Int(header & 0x0f)
    version > 1 && _mo_malformed("vertex buffer", -1)
    tail = vs + (version == 0 ? 0 : vs ÷ 4)
    tail_pad = max(tail, version == 0 ? 32 : 24)       # kTailMinSizeV0 / kTailMinSizeV1
    n - 1 < tail_pad && _mo_malformed("vertex buffer", -2)
    bs = _mo_vertex_block_size(vs)
    # Every block reads at least one header byte per vertex byte (v0) or its
    # control bytes (v1), and a valid stream ends exactly tail_pad bytes before
    # its end; a shorter stream would fail, so it is refused before the output
    # is allocated (the output is then at most 1024 times the input).
    min_block = version == 0 ? vs : vs ÷ 4
    cld(count, bs) > (n - 1 - tail_pad) ÷ min_block && _mo_malformed("vertex buffer", -2)
    out = Vector{UInt8}(undef, count * vs)
    tail_at = n - tail                                  # 0-based offset of the tail
    last = Vector{UInt8}(undef, vs)
    copyto!(last, 1, src, tail_at + 1, vs)
    buf = zeros(UInt8, 4 * 256)
    p = 2
    off = 0
    while off < count
        bc = min(bs, count - off)
        vca = (bc + 15) & ~15
        csize = version == 0 ? 0 : vs ÷ 4
        n - p + 1 < csize && _mo_malformed("vertex buffer", -2)
        cpos = p
        p += csize
        for k in 0:4:(vs - 1)
            cbyte = version == 0 ? 0x00 : src[cpos + k ÷ 4]
            for j in 0:3
                ctrl = Int((cbyte >> (2 * j)) & 0x03)
                if ctrl == 3                             # literal bytes
                    n - p + 1 < vca && _mo_malformed("vertex buffer", -2)
                    copyto!(buf, j * vca + 1, src, p, bc)
                    p += bc
                elseif ctrl == 2                         # all zero
                    for i in 1:bc
                        buf[j * vca + i] = 0x00
                    end
                else
                    p = _mo_decode_bytes!(buf, j * vca, src, p, n, vca, version, ctrl)
                end
            end
            channel = version == 0 ? 0x00 : src[tail_at + vs + 1 + k ÷ 4]
            mode = channel & 0x03
            if mode == 0                                 # byte deltas, zigzag
                for j in 0:3
                    pv = last[k + j + 1]
                    for i in 0:(bc - 1)
                        d = buf[j * vca + i + 1]
                        pv = ((0x00 - (d & 0x01)) ⊻ (d >> 1)) + pv
                        out[(off + i) * vs + k + j + 1] = pv
                    end
                end
            elseif mode == 1                             # 16-bit deltas, zigzag
                for jj in (0, 2)
                    pv = UInt16(last[k + jj + 1]) | (UInt16(last[k + jj + 2]) << 8)
                    for i in 0:(bc - 1)
                        d = UInt16(buf[jj * vca + i + 1]) | (UInt16(buf[(jj + 1) * vca + i + 1]) << 8)
                        pv = ((0x0000 - (d & 0x0001)) ⊻ (d >> 1)) + pv
                        o = (off + i) * vs + k + jj + 1
                        out[o] = pv % UInt8
                        out[o + 1] = (pv >> 8) % UInt8
                    end
                end
            elseif mode == 2                             # 32-bit xor with rotation
                rot = (32 - Int(channel >> 4)) & 31
                pv = UInt32(last[k + 1]) | (UInt32(last[k + 2]) << 8) |
                     (UInt32(last[k + 3]) << 16) | (UInt32(last[k + 4]) << 24)
                for i in 0:(bc - 1)
                    d = UInt32(buf[i + 1]) | (UInt32(buf[vca + i + 1]) << 8) |
                        (UInt32(buf[2 * vca + i + 1]) << 16) | (UInt32(buf[3 * vca + i + 1]) << 24)
                    pv = bitrotate(d, rot) ⊻ pv
                    o = (off + i) * vs + k
                    out[o + 1] = pv % UInt8
                    out[o + 2] = (pv >> 8) % UInt8
                    out[o + 3] = (pv >> 16) % UInt8
                    out[o + 4] = (pv >> 24) % UInt8
                end
            else
                _mo_malformed("vertex buffer", -2)       # invalid channel type
            end
        end
        copyto!(last, 1, out, (off + bc - 1) * vs + 1, vs)
        off += bc
    end
    n - p + 1 == tail_pad || _mo_malformed("vertex buffer", -3)
    return out
end

# ---------------------------- index codec ----------------------------

# indexcodec.cpp decodeVByte: up to five 7-bit groups; the caller guarantees
# five readable bytes.
@inline function _mo_vbyte(src, p::Int)
    lead = src[p]
    p += 1
    lead < 0x80 && return UInt32(lead), p
    result = UInt32(lead & 0x7f)
    shift = 7
    for _ in 1:4
        group = src[p]
        p += 1
        result |= UInt32(group & 0x7f) << shift
        shift += 7
        group < 0x80 && break
    end
    return result, p
end

@inline function _mo_decode_index(src, p::Int, last::UInt32)
    v, p = _mo_vbyte(src, p)
    return last + ((v >> 1) ⊻ (UInt32(0) - (v & 0x00000001))), p
end

@inline function _mo_put_index!(out::Vector{UInt8}, i::Int, isz::Int, v::UInt32)
    o = i * isz
    out[o + 1] = v % UInt8
    out[o + 2] = (v >> 8) % UInt8
    if isz == 4
        out[o + 3] = (v >> 16) % UInt8
        out[o + 4] = (v >> 24) % UInt8
    end
    return nothing
end

function _mo_check_index_size(isz::Int)
    isz == 2 || isz == 4 || _image_format_error("meshopt: index size must be 2 or 4, got $isz")
    return nothing
end

function _mo_decode_index_buffer(src::AbstractVector{UInt8}, count::Int, isz::Int)
    Base.require_one_based_indexing(src)
    count % 3 == 0 || _image_format_error("meshopt: index count must be a multiple of 3, got $count")
    _mo_check_index_size(isz)
    n = length(src)
    # header, one code byte per triangle and the 16-byte codeaux table
    n < 1 + count ÷ 3 + 16 && _mo_malformed("index buffer", -2)
    src[1] & 0xf0 == 0xe0 || _mo_malformed("index buffer", -1)
    version = Int(src[1] & 0x0f)
    version > 1 && _mo_malformed("index buffer", -1)
    edges = fill(0xffffffff, 32)            # 16 edges (a, b)
    fifo = fill(0xffffffff, 16)
    eoff = 0
    voff = 0
    next = UInt32(0)
    last = UInt32(0)
    fecmax = version >= 1 ? 13 : 15
    code = 2
    data = 2 + count ÷ 3
    safe_end = n - 15                       # index of the codeaux table
    out = Vector{UInt8}(undef, count * isz)
    for t in 0:(count ÷ 3 - 1)
        # a triangle reads at most 16 data bytes; the table pads the end
        data > safe_end && _mo_malformed("index buffer", -2)
        codetri = src[code]
        code += 1
        if codetri < 0xf0
            fe = Int(codetri >> 4)
            e = (eoff - 1 - fe) & 15
            a = edges[2e + 1]
            b = edges[2e + 2]
            fec = Int(codetri & 0x0f)
            if fec < fecmax
                cf = fifo[((voff - 1 - fec) & 15) + 1]
                c = fec == 0 ? next : cf
                next += UInt32(fec == 0)
                fifo[voff + 1] = c
                voff = (voff + Int(fec == 0)) & 15
            else
                if fec != 15
                    c = last + (fec == 13 ? 0xffffffff : 0x00000001)   # fec - (fec ^ 3)
                else
                    c, data = _mo_decode_index(src, data, last)
                end
                last = c
                fifo[voff + 1] = c
                voff = (voff + 1) & 15
            end
            edges[2eoff + 1] = c; edges[2eoff + 2] = b; eoff = (eoff + 1) & 15
            edges[2eoff + 1] = a; edges[2eoff + 2] = c; eoff = (eoff + 1) & 15
        else
            if codetri < 0xfe
                codeaux = src[safe_end + Int(codetri & 0x0f)]
                feb = Int(codeaux >> 4)
                fec = Int(codeaux & 0x0f)
                a = next
                next += 0x00000001
                bf = fifo[((voff - feb) & 15) + 1]
                b = feb == 0 ? next : bf
                next += UInt32(feb == 0)
                cf = fifo[((voff - fec) & 15) + 1]
                c = fec == 0 ? next : cf
                next += UInt32(fec == 0)
                pushb = feb == 0
                pushc = fec == 0
            else
                codeaux = src[data]
                data += 1
                fea = codetri == 0xfe ? 0 : 15
                feb = Int(codeaux >> 4)
                fec = Int(codeaux & 0x0f)
                codeaux == 0x00 && (next = UInt32(0))           # reset
                a = UInt32(0)
                if fea == 0
                    a = next
                    next += 0x00000001
                end
                if feb == 0
                    b = next
                    next += 0x00000001
                else
                    b = fifo[((voff - feb) & 15) + 1]
                end
                if fec == 0
                    c = next
                    next += 0x00000001
                else
                    c = fifo[((voff - fec) & 15) + 1]
                end
                if fea == 15
                    a, data = _mo_decode_index(src, data, last)
                    last = a
                end
                if feb == 15
                    b, data = _mo_decode_index(src, data, last)
                    last = b
                end
                if fec == 15
                    c, data = _mo_decode_index(src, data, last)
                    last = c
                end
                pushb = feb == 0 || feb == 15
                pushc = fec == 0 || fec == 15
            end
            fifo[voff + 1] = a; voff = (voff + 1) & 15
            fifo[voff + 1] = b; voff = (voff + Int(pushb)) & 15
            fifo[voff + 1] = c; voff = (voff + Int(pushc)) & 15
            edges[2eoff + 1] = b; edges[2eoff + 2] = a; eoff = (eoff + 1) & 15
            edges[2eoff + 1] = c; edges[2eoff + 2] = b; eoff = (eoff + 1) & 15
            edges[2eoff + 1] = a; edges[2eoff + 2] = c; eoff = (eoff + 1) & 15
        end
        _mo_put_index!(out, 3t, isz, a)
        _mo_put_index!(out, 3t + 1, isz, b)
        _mo_put_index!(out, 3t + 2, isz, c)
    end
    data == safe_end || _mo_malformed("index buffer", -3)
    return out
end

function _mo_decode_index_sequence(src::AbstractVector{UInt8}, count::Int, isz::Int)
    Base.require_one_based_indexing(src)
    _mo_check_index_size(isz)
    n = length(src)
    # header, one byte per index and a 4-byte tail
    count > n - 5 && _mo_malformed("index sequence", -2)   # n < 1 + count + 4, without overflow
    src[1] & 0xf0 == 0xd0 || _mo_malformed("index sequence", -1)
    src[1] & 0x0f > 0x01 && _mo_malformed("index sequence", -1)
    safe_end = n - 3                         # index of the tail
    last0 = UInt32(0)
    last1 = UInt32(0)
    out = Vector{UInt8}(undef, count * isz)
    data = 2
    for i in 0:(count - 1)
        data >= safe_end && _mo_malformed("index sequence", -2)
        v, data = _mo_vbyte(src, data)
        current = v & 0x00000001
        v >>= 1
        d = (v >> 1) ⊻ (UInt32(0) - (v & 0x00000001))
        if current == 0
            last0 += d
            _mo_put_index!(out, i, isz, last0)
        else
            last1 += d
            _mo_put_index!(out, i, isz, last1)
        end
    end
    data == safe_end || _mo_malformed("index sequence", -3)
    return out
end

# ------------------------------ filters ------------------------------
# vertexfilter.cpp SIMD_WASM kernels, one element at a time.

@inline function _mo_oct_core(x::Float32, y::Float32, zf::Float32, one::Float32)
    z = zf - (abs(x) + abs(y))
    t = signbit(z) ? z : 0.0f0                   # i32x4_min(z, 0)
    x += signbit(x) ? -t : t
    y += signbit(y) ? -t : t
    s = one / sqrt(x * x + (y * y + z * z))
    return _mo_snap(x * s), _mo_snap(y * s), _mo_snap(z * s)
end

function _mo_filter_oct!(b::Vector{UInt8}, count::Int, stride::Int)
    for i in 0:(count - 1)
        o = i * stride + 1
        if stride == 4
            xr, yr, zr = _mo_oct_core(Float32(reinterpret(Int8, b[o])), Float32(reinterpret(Int8, b[o + 1])),
                                      Float32(reinterpret(Int8, b[o + 2])), 127.0f0)
            b[o] = xr % UInt8
            b[o + 1] = yr % UInt8
            b[o + 2] = zr % UInt8
        else
            xr, yr, zr = _mo_oct_core(Float32(_mo_i16(b, o)), Float32(_mo_i16(b, o + 2)),
                                      Float32(_mo_u16(b, o + 4) & 0x7fff), 32767.0f0)
            _mo_put16!(b, o, xr)
            _mo_put16!(b, o + 2, yr)
            _mo_put16!(b, o + 4, zr)
        end
    end
    return b
end

function _mo_filter_quat!(b::Vector{UInt8}, count::Int)
    for i in 0:(count - 1)
        o = 8i + 1
        x = Float32(_mo_i16(b, o))
        y = Float32(_mo_i16(b, o + 2))
        z = Float32(_mo_i16(b, o + 4))
        cf = Int32(_mo_i16(b, o + 6))
        s = Float32(cf | Int32(3))
        ws = s * s
        ww = (ws + ws) - (x * x + (y * y + z * z))
        w = sqrt(signbit(ww) ? 0.0f0 : ww)        # i32x4_max(ww, 0)
        ss = _MO_QUAT_SCALE / s
        qc = Int(cf & Int32(3))
        # lanes w, x, y, z rotated left by qc (rotateleft64 by cf << 4)
        _mo_put16!(b, o + 2 * (qc & 3), _mo_snap(w * ss))
        _mo_put16!(b, o + 2 * ((qc + 1) & 3), _mo_snap(x * ss))
        _mo_put16!(b, o + 2 * ((qc + 2) & 3), _mo_snap(y * ss))
        _mo_put16!(b, o + 2 * ((qc + 3) & 3), _mo_snap(z * ss))
    end
    return b
end

function _mo_filter_exp!(b::Vector{UInt8}, nwords::Int)
    for i in 0:(nwords - 1)
        o = 4i + 1
        v = UInt32(b[o]) | (UInt32(b[o + 1]) << 8) | (UInt32(b[o + 2]) << 16) | (UInt32(b[o + 3]) << 24)
        e = reinterpret(Int32, v) >> 24
        m = reinterpret(Int32, v << 8) >> 8
        r = reinterpret(Float32, reinterpret(UInt32, e + Int32(127)) << 23) * Float32(m)
        # -Inf * 0 (exponent -128, mantissa 0) gives NaN; its bits depend on
        # the CPU under WebAssembly, so the positive quiet NaN is written.
        bits = isnan(r) ? 0x7fc00000 : reinterpret(UInt32, r)
        b[o] = bits % UInt8
        b[o + 1] = (bits >> 8) % UInt8
        b[o + 2] = (bits >> 16) % UInt8
        b[o + 3] = (bits >> 24) % UInt8
    end
    return b
end

function _mo_filter_color!(b::Vector{UInt8}, count::Int, stride::Int)
    for i in 0:(count - 1)
        o = i * stride + 1
        if stride == 4
            yv = Int32(b[o])
            co = Int32(reinterpret(Int8, b[o + 1]))
            cg = Int32(reinterpret(Int8, b[o + 2]))
            af = Int32(b[o + 3])
            as = af | (af >> 1)
            as |= as >> 2
            as |= as >> 4
            scale = 255.0f0
        else
            yv = Int32(_mo_u16(b, o))
            co = Int32(_mo_i16(b, o + 2))
            cg = Int32(_mo_i16(b, o + 4))
            af = Int32(_mo_u16(b, o + 6))
            as = af | (af >> 1)
            as |= as >> 2
            as |= as >> 4
            as |= as >> 8
            scale = 65535.0f0
        end
        af = ((af << 1) & as) | (af & Int32(1))
        ss = scale / Float32(as)
        rr = _mo_snap(Float32(yv + (co - cg)) * ss)
        gr = _mo_snap(Float32(yv + cg) * ss)
        br = _mo_snap(Float32(yv - (co + cg)) * ss)
        ar = _mo_snap(Float32(af) * ss)
        if stride == 4
            b[o] = rr % UInt8
            b[o + 1] = gr % UInt8
            b[o + 2] = br % UInt8
            b[o + 3] = ar % UInt8
        else
            _mo_put16!(b, o, rr)
            _mo_put16!(b, o + 2, gr)
            _mo_put16!(b, o + 4, br)
            _mo_put16!(b, o + 6, ar)
        end
    end
    return b
end

function _mo_apply_filter!(out::Vector{UInt8}, count::Int, size::Int, filter::Symbol)
    if filter === :none
        return out
    elseif filter === :octahedral
        size == 4 || size == 8 ||
            _image_format_error("meshopt: the octahedral filter needs an element size of 4 or 8, got $size")
        return _mo_filter_oct!(out, count, size)
    elseif filter === :quaternion
        size == 8 || _image_format_error("meshopt: the quaternion filter needs an element size of 8, got $size")
        return _mo_filter_quat!(out, count)
    elseif filter === :exponential
        size % 4 == 0 ||
            _image_format_error("meshopt: the exponential filter needs an element size divisible by 4, got $size")
        return _mo_filter_exp!(out, count * (size ÷ 4))
    elseif filter === :color
        size == 4 || size == 8 ||
            _image_format_error("meshopt: the color filter needs an element size of 4 or 8, got $size")
        return _mo_filter_color!(out, count, size)
    end
    _image_format_error("meshopt: unknown filter :$filter; expected one of $(join(_MO_FILTERS, ", "))")
end

"""
    meshopt_decode_vertex_buffer(source, count, size; filter=:none) -> Vector{UInt8}

Decode a meshoptimizer vertex buffer stream (`meshopt_encodeVertexBuffer`,
format version 0 or 1, header byte `0xa0`/`0xa1`) into `count` vertices of
`size` bytes each and return the `count * size` decoded bytes. This is
`MeshoptDecoder.decodeVertexBuffer(target, count, size, source, filter)` of
three.js r186 `examples/jsm/libs/meshopt_decoder.module.js` (meshoptimizer 1.1)
and gives the same bytes as its WebAssembly decoder.

`size` must be a multiple of 4 no larger than 256. `filter` post-processes the
decoded elements as the decoder module's filters do:

- `:none` — no filter.
- `:octahedral` — octahedral unit vectors to signed normalized `x, y, z`
  (8-bit components for `size == 4`, 16-bit for `size == 8`; the fourth
  component is kept).
- `:quaternion` — packed quaternions to four signed 16-bit components
  (`size == 8`).
- `:exponential` — 24-bit mantissa / 8-bit exponent words to `Float32`
  (`size` divisible by 4).
- `:color` — YCoCg colours with alpha to RGBA (8-bit for `size == 4`,
  16-bit for `size == 8`).

The filters reproduce the WebAssembly SIMD kernels the module runs wherever
WebAssembly SIMD is available (rounding half to even). An exponent of `-128`
with a zero mantissa decodes to the quiet NaN `0x7fc00000`.

A malformed or truncated stream, a size or filter outside these rules, or a
stream too short for `count` raises an `ArgumentError`; the output is only
allocated for streams long enough to describe it.
"""
function meshopt_decode_vertex_buffer(source::AbstractVector{UInt8}, count::Integer, size::Integer;
                                      filter::Symbol=:none)
    c, s = _mo_check_counts(count, size)
    filter in _MO_FILTERS ||
        _image_format_error("meshopt: unknown filter :$filter; expected one of $(join(_MO_FILTERS, ", "))")
    out = _mo_decode_vertex_buffer(source, c, s)
    return _mo_apply_filter!(out, c, s, filter)
end

"""
    meshopt_decode_index_buffer(source, count, size) -> Vector{UInt8}

Decode a meshoptimizer triangle index buffer stream (`meshopt_encodeIndexBuffer`,
version 0 or 1, header byte `0xe0`/`0xe1`) into `count` indices of `size`
bytes (2 or 4, little-endian) and return the `count * size` bytes. `count`
must be a multiple of 3. This is `MeshoptDecoder.decodeIndexBuffer` of three.js
r186 `examples/jsm/libs/meshopt_decoder.module.js` and gives the same bytes as
its WebAssembly decoder. Malformed or truncated streams raise an
`ArgumentError`; a stream must hold at least `17 + count ÷ 3` bytes.
"""
function meshopt_decode_index_buffer(source::AbstractVector{UInt8}, count::Integer, size::Integer)
    c, s = _mo_check_counts(count, size)
    return _mo_decode_index_buffer(source, c, s)
end

"""
    meshopt_decode_index_sequence(source, count, size) -> Vector{UInt8}

Decode a meshoptimizer index sequence stream (`meshopt_encodeIndexSequence`,
header byte `0xd0`/`0xd1`) into `count` indices of `size` bytes (2 or 4,
little-endian) and return the `count * size` bytes. This is
`MeshoptDecoder.decodeIndexSequence` of three.js r186
`examples/jsm/libs/meshopt_decoder.module.js` and gives the same bytes as its
WebAssembly decoder. Malformed or truncated streams raise an `ArgumentError`;
a stream must hold at least `5 + count` bytes.
"""
function meshopt_decode_index_sequence(source::AbstractVector{UInt8}, count::Integer, size::Integer)
    c, s = _mo_check_counts(count, size)
    return _mo_decode_index_sequence(source, c, s)
end

const _MO_GLTF_FILTERS = Dict("NONE" => :none, "OCTAHEDRAL" => :octahedral, "QUATERNION" => :quaternion,
                              "EXPONENTIAL" => :exponential, "COLOR" => :color)

"""
    meshopt_decode_gltf_buffer(source, count, stride, mode, filter="NONE") -> Vector{UInt8}

Decode the compressed data of a glTF `EXT_meshopt_compression` or
`KHR_meshopt_compression` buffer view: `mode` is `"ATTRIBUTES"` (vertex
codec, see [`meshopt_decode_vertex_buffer`](@ref)), `"TRIANGLES"`
([`meshopt_decode_index_buffer`](@ref)) or `"INDICES"`
([`meshopt_decode_index_sequence`](@ref)), and `filter` is `"NONE"`,
`"OCTAHEDRAL"`, `"QUATERNION"`, `"EXPONENTIAL"` or `"COLOR"`. Returns the
`count * stride` decoded bytes, as `MeshoptDecoder.decodeGltfBuffer` of three.js
r186 does.

The KHR_meshopt_compression constraints are enforced with an `ArgumentError`:
`"ATTRIBUTES"` needs a stride divisible by 4 from 4 to 256, `"TRIANGLES"` and
`"INDICES"` a stride of 2 or 4 and no filter, `"TRIANGLES"` a count divisible
by 3, and each filter its strides. Unknown modes and filters are also an
`ArgumentError` (the three.js decoder module ignores an unknown filter name).
"""
function meshopt_decode_gltf_buffer(source::AbstractVector{UInt8}, count::Integer, stride::Integer,
                                    mode::AbstractString, filter::AbstractString="NONE")
    f = get(_MO_GLTF_FILTERS, filter, nothing)
    f === nothing && _image_format_error("meshopt: unknown glTF filter \"$filter\"")
    if mode == "ATTRIBUTES"
        return meshopt_decode_vertex_buffer(source, count, stride; filter=f)
    end
    mode == "TRIANGLES" || mode == "INDICES" || _image_format_error("meshopt: unknown glTF mode \"$mode\"")
    f === :none || _image_format_error("meshopt: glTF mode $mode does not take filter $filter")
    return mode == "TRIANGLES" ? meshopt_decode_index_buffer(source, count, stride) :
           meshopt_decode_index_sequence(source, count, stride)
end

# ----------------------- glTF buffer view hook -----------------------
# three.js r186 GLTFLoader.js: GLTFMeshoptCompression (lines 1597-1675) decodes
# a buffer view carrying either extension from extensionDef.buffer at
# byteOffset/byteLength with decodeGltfBufferAsync(count, byteStride, source,
# mode, filter) and uses the count * byteStride decoded bytes as the whole
# buffer view. The EXT plugin is registered first (GLTFLoader.js:236-246) and
# parser._invokeOne takes the first plugin that returns a result, so EXT wins
# when a view carries both. Buffers marked `fallback` are only referenced by
# compressed views and are never read (KHR_meshopt_compression README,
# "Fallback buffers"): Diff3D always has the decoder, so their bytes are not
# loaded and a plain buffer view into one fails its bounds check.

const _GLTF_MESHOPT_EXTENSIONS = ("EXT_meshopt_compression", "KHR_meshopt_compression")

function _gltf_meshopt_extension(def)
    def isa AbstractDict || return nothing
    exts = get(def, "extensions", nothing)
    exts isa AbstractDict || return nothing
    for name in _GLTF_MESHOPT_EXTENSIONS
        haskey(exts, name) && return name => exts[name]
    end
    return nothing
end

function _gltf_meshopt_fallback(buf)
    buf isa AbstractDict || return false
    exts = get(buf, "extensions", nothing)
    exts isa AbstractDict || return false
    for name in _GLTF_MESHOPT_EXTENSIONS
        ext = get(exts, name, nothing)
        ext isa AbstractDict && get(ext, "fallback", false) === true && return true
    end
    return false
end

function _gltf_meshopt_int(def, key::String, label::String; default=nothing)
    raw = get(def, key, default)
    raw === nothing && _image_format_error("$label requires $key")
    return _as_argument_error(() -> _gltf_checked_nonnegative_integer(raw, "$label $key"), "glTF")
end

# Decode every compressed buffer view, append the decoded bytes as new
# buffers and point the views at them (byteOffset 0, byteLength count *
# byteStride, the view's own byteStride kept). Returns `buffers` unchanged
# when no view is compressed.
function _gltf_meshopt_buffers(gltf, buffers::AbstractVector)
    views = get(gltf, "bufferViews", nothing)
    views isa AbstractVector || return buffers
    out = nothing
    for i in eachindex(views)
        found = _gltf_meshopt_extension(views[i])
        found === nothing && continue
        name, def = found
        label = "glTF bufferViews[$(i - 1)] $name"
        def isa AbstractDict || _image_format_error("$label must be an object")
        index = _gltf_meshopt_int(def, "buffer", label)
        index < length(buffers) || _image_format_error("$label buffer $index out of bounds")
        offset = _gltf_meshopt_int(def, "byteOffset", label; default=0)
        len = _gltf_meshopt_int(def, "byteLength", label)
        stride = _gltf_meshopt_int(def, "byteStride", label)
        count = _gltf_meshopt_int(def, "count", label)
        mode = get(def, "mode", nothing)
        mode isa AbstractString || _image_format_error("$label requires a string mode")
        filter = get(def, "filter", "NONE")
        filter isa AbstractString || _image_format_error("$label filter must be a string")
        buf = buffers[index + 1]
        offset <= length(buf) && len <= length(buf) - offset ||
            _image_format_error("$label byteLength $len at byteOffset $offset exceeds buffer $index " *
                                "length $(length(buf))")
        decoded = meshopt_decode_gltf_buffer(view(buf, (offset + 1):(offset + len)), count, stride,
                                             String(mode), String(filter))
        out === nothing && (out = AbstractVector{UInt8}[b for b in buffers])
        push!(out, decoded)
        bv = Dict{String,Any}(views[i])
        exts = Dict{String,Any}(bv["extensions"])
        for ext in _GLTF_MESHOPT_EXTENSIONS
            delete!(exts, ext)
        end
        bv["extensions"] = exts
        bv["buffer"] = length(out) - 1
        bv["byteOffset"] = 0
        bv["byteLength"] = length(decoded)
        views[i] = bv
    end
    return out === nothing ? buffers : out
end

# ============================== KTX v1 ==============================
# three.js r186 examples/jsm/loaders/KTXLoader.js (KhronosTextureContainer)
# reads the 64-byte header and returns each level's bytes for
# gl.compressedTexImage2D. The port parses the same container (KTX 1.1
# specification: header, key/value data, then per level a UInt32 imageSize and
# the image data with 4-byte mip padding) and decodes the base level of the
# uncompressed GL formats; GPU-compressed payloads raise an ArgumentError
# naming their glInternalFormat. Big-endian files (endianness 0x01020304) are
# byte-swapped as the specification requires; KTXLoader.js reads imageSize in
# little-endian order whatever the file's endianness.

const _KTX1_IDENTIFIER = (0xab, 0x4b, 0x54, 0x58, 0x20, 0x31, 0x31, 0xbb, 0x0d, 0x0a, 0x1a, 0x0a)

# glFormat -> (channels read, output channels, component order); LUMINANCE,
# LUMINANCE_ALPHA and ALPHA expand to RGB / RGBA as three.js formats do.
const _KTX1_FORMATS = Dict{UInt32,Tuple{String,Int}}(
    0x1903 => ("GL_RED", 1), 0x8227 => ("GL_RG", 2), 0x1907 => ("GL_RGB", 3), 0x1908 => ("GL_RGBA", 4),
    0x80e0 => ("GL_BGR", 3), 0x80e1 => ("GL_BGRA", 4), 0x1909 => ("GL_LUMINANCE", 1),
    0x190a => ("GL_LUMINANCE_ALPHA", 2), 0x1906 => ("GL_ALPHA", 1))

# glType -> (name, bytes per component; 0 for packed 16-bit pixels)
const _KTX1_TYPES = Dict{UInt32,Tuple{String,Int}}(
    0x1401 => ("GL_UNSIGNED_BYTE", 1), 0x1403 => ("GL_UNSIGNED_SHORT", 2), 0x140b => ("GL_HALF_FLOAT", 2),
    0x8d61 => ("GL_HALF_FLOAT_OES", 2), 0x1406 => ("GL_FLOAT", 4), 0x8363 => ("GL_UNSIGNED_SHORT_5_6_5", 0),
    0x8033 => ("GL_UNSIGNED_SHORT_4_4_4_4", 0), 0x8034 => ("GL_UNSIGNED_SHORT_5_5_5_1", 0))

const _KTX1_COMPRESSED_NAMES = Dict{UInt32,String}(
    0x83f0 => "GL_COMPRESSED_RGB_S3TC_DXT1_EXT", 0x83f1 => "GL_COMPRESSED_RGBA_S3TC_DXT1_EXT",
    0x83f2 => "GL_COMPRESSED_RGBA_S3TC_DXT3_EXT", 0x83f3 => "GL_COMPRESSED_RGBA_S3TC_DXT5_EXT",
    0x8c4c => "GL_COMPRESSED_SRGB_S3TC_DXT1_EXT", 0x8c4d => "GL_COMPRESSED_SRGB_ALPHA_S3TC_DXT1_EXT",
    0x8c4e => "GL_COMPRESSED_SRGB_ALPHA_S3TC_DXT3_EXT", 0x8c4f => "GL_COMPRESSED_SRGB_ALPHA_S3TC_DXT5_EXT",
    0x8d64 => "GL_ETC1_RGB8_OES", 0x9274 => "GL_COMPRESSED_RGB8_ETC2", 0x9275 => "GL_COMPRESSED_SRGB8_ETC2",
    0x9276 => "GL_COMPRESSED_RGB8_PUNCHTHROUGH_ALPHA1_ETC2",
    0x9277 => "GL_COMPRESSED_SRGB8_PUNCHTHROUGH_ALPHA1_ETC2", 0x9278 => "GL_COMPRESSED_RGBA8_ETC2_EAC",
    0x9279 => "GL_COMPRESSED_SRGB8_ALPHA8_ETC2_EAC", 0x9270 => "GL_COMPRESSED_R11_EAC",
    0x9271 => "GL_COMPRESSED_SIGNED_R11_EAC", 0x9272 => "GL_COMPRESSED_RG11_EAC",
    0x9273 => "GL_COMPRESSED_SIGNED_RG11_EAC", 0x8c00 => "GL_COMPRESSED_RGB_PVRTC_4BPPV1_IMG",
    0x8c01 => "GL_COMPRESSED_RGB_PVRTC_2BPPV1_IMG", 0x8c02 => "GL_COMPRESSED_RGBA_PVRTC_4BPPV1_IMG",
    0x8c03 => "GL_COMPRESSED_RGBA_PVRTC_2BPPV1_IMG", 0x8e8c => "GL_COMPRESSED_RGBA_BPTC_UNORM",
    0x8e8d => "GL_COMPRESSED_SRGB_ALPHA_BPTC_UNORM", 0x8e8e => "GL_COMPRESSED_RGB_BPTC_SIGNED_FLOAT",
    0x8e8f => "GL_COMPRESSED_RGB_BPTC_UNSIGNED_FLOAT", 0x8dbb => "GL_COMPRESSED_RED_RGTC1",
    0x8dbc => "GL_COMPRESSED_SIGNED_RED_RGTC1", 0x8dbd => "GL_COMPRESSED_RED_GREEN_RGTC2",
    0x8dbe => "GL_COMPRESSED_SIGNED_RED_GREEN_RGTC2", 0x8c92 => "GL_ATC_RGB_AMD", 0x8c93 => "GL_ATC_RGBA_EXPLICIT_ALPHA_AMD",
    0x87ee => "GL_ATC_RGBA_INTERPOLATED_ALPHA_AMD")

function _ktx1_compressed_name(f::UInt32)
    name = get(_KTX1_COMPRESSED_NAMES, f, nothing)
    name !== nothing && return name
    0x93b0 <= f <= 0x93bd && return "GL_COMPRESSED_RGBA_ASTC_$(("4x4", "5x4", "5x5", "6x5", "6x6", "8x5", "8x6",
        "8x8", "10x5", "10x6", "10x8", "10x10", "12x10", "12x12")[f - 0x93b0 + 1])_KHR"
    0x93d0 <= f <= 0x93dd && return "GL_COMPRESSED_SRGB8_ALPHA8_ASTC_$(("4x4", "5x4", "5x5", "6x5", "6x6", "8x5",
        "8x6", "8x8", "10x5", "10x6", "10x8", "10x10", "12x10", "12x12")[f - 0x93d0 + 1])_KHR"
    return "glInternalFormat 0x$(string(f; base=16, pad=4))"
end

struct _Ktx1Info
    little::Bool
    gl_type::UInt32
    type_size::Int
    gl_format::UInt32
    internal_format::UInt32
    width::Int
    height::Int
    levels::Int        # numberOfMipmapLevels as stored (0 = generate at runtime)
    data_pos::Int      # 1-based index of level 0's imageSize field
end

function _ktx1_header(bytes::AbstractVector{UInt8})
    n = length(bytes)
    n >= 64 || _image_format_error("KTX: file is shorter than the 64-byte header")
    all(bytes[i] == _KTX1_IDENTIFIER[i] for i in 1:12) ||
        _image_format_error("KTX: missing the KTX 11 identifier")
    endian = UInt32(bytes[13]) | UInt32(bytes[14]) << 8 | UInt32(bytes[15]) << 16 | UInt32(bytes[16]) << 24
    endian == 0x04030201 || endian == 0x01020304 ||
        _image_format_error("KTX: invalid endianness field 0x$(string(endian; base=16, pad=8))")
    little = endian == 0x04030201
    rd(i) = little ? UInt32(bytes[i]) | UInt32(bytes[i + 1]) << 8 | UInt32(bytes[i + 2]) << 16 | UInt32(bytes[i + 3]) << 24 :
                     UInt32(bytes[i + 3]) | UInt32(bytes[i + 2]) << 8 | UInt32(bytes[i + 1]) << 16 | UInt32(bytes[i]) << 24
    h = [rd(13 + 4k) for k in 1:12]           # glType ... bytesOfKeyValueData
    gl_type, type_size, gl_format, internal = h[1], Int(h[2]), h[3], h[4]
    width, height, depth, arrays, faces, levels, kv = Int.(h[6:12])
    if gl_type == 0 || gl_format == 0
        name = _ktx1_compressed_name(internal)
        startswith(name, "GL") && (name *= " (glInternalFormat 0x$(string(internal; base=16, pad=4)))")
        _image_format_error("KTX: $name is a GPU-compressed format; " *
                            "Diff3D samples textures on the CPU and decodes only uncompressed KTX data")
    end
    height == 0 && _image_format_error("KTX: 1D textures (pixelHeight 0) are not supported")
    depth == 0 || _image_format_error("KTX: 3D textures (pixelDepth $depth) are not supported")
    arrays == 0 || _image_format_error("KTX: texture arrays ($arrays elements) are not supported")
    faces == 1 || _image_format_error("KTX: $faces faces; only 2D textures (1 face) are supported")
    width > 0 || _image_format_error("KTX: pixelWidth is 0")
    kv <= n - 64 || _image_format_error("KTX: key/value data of $kv bytes runs past the end of the file")
    kv % 4 == 0 || _image_format_error("KTX: bytesOfKeyValueData $kv is not a multiple of 4")
    return _Ktx1Info(little, gl_type, type_size, gl_format, internal, width, height, levels, 65 + kv)
end

# Header and the bytes of level 0 (face 0): (info, first index, imageSize).
function _ktx1_level0(bytes::AbstractVector{UInt8})
    Base.require_one_based_indexing(bytes)
    info = _ktx1_header(bytes)
    p = info.data_pos
    length(bytes) - p + 1 >= 4 || _image_format_error("KTX: level 0 imageSize runs past the end of the file")
    b = bytes
    image_size = info.little ? Int(b[p]) | Int(b[p + 1]) << 8 | Int(b[p + 2]) << 16 | Int(b[p + 3]) << 24 :
                               Int(b[p + 3]) | Int(b[p + 2]) << 8 | Int(b[p + 1]) << 16 | Int(b[p]) << 24
    image_size <= length(bytes) - p - 3 ||
        _image_format_error("KTX: level 0 data ($image_size bytes) runs past the end of the file")
    return info, p + 4, image_size
end

function _decode_ktx1(bytes::AbstractVector{UInt8})
    info, p, image_size = _ktx1_level0(bytes)
    tname, csize = get(_KTX1_TYPES, info.gl_type, ("", -1))
    csize < 0 && _image_format_error("KTX: unsupported glType 0x$(string(info.gl_type; base=16, pad=4))")
    fname, nread = get(_KTX1_FORMATS, info.gl_format, ("", 0))
    nread == 0 && _image_format_error("KTX: unsupported glFormat 0x$(string(info.gl_format; base=16, pad=4))")
    packed = csize == 0
    if packed
        expected = info.gl_type == 0x8363 ? 0x1907 : 0x1908
        info.gl_format == expected ||
            _image_format_error("KTX: $tname needs glFormat $(expected == 0x1907 ? "GL_RGB" : "GL_RGBA"), got $fname")
        info.type_size == 2 || _image_format_error("KTX: glTypeSize $(info.type_size) for $tname must be 2")
    else
        info.type_size == csize ||
            _image_format_error("KTX: glTypeSize $(info.type_size) does not match $tname ($csize bytes)")
    end
    w, h = info.width, info.height
    pixel = packed ? 2 : nread * csize
    row = _image_checked_mul(w, pixel, "KTX row size")
    row_padded = row + (3 - (row + 3) % 4)                       # GL_UNPACK_ALIGNMENT 4
    need = _image_checked_mul(row_padded, h, "KTX image size")
    image_size >= need ||
        _image_format_error("KTX: level 0 imageSize $image_size is smaller than $w x $h $fname/$tname ($need bytes)")
    b = bytes
    nout = info.gl_format in (0x1909, 0x1906) ? (info.gl_format == 0x1909 ? 3 : 4) :
           info.gl_format == 0x190a ? 4 : nread
    img = Array{Float64,3}(undef, h, w, nout)
    swap = !info.little
    @inline u16(i) = swap ? UInt16(b[i]) << 8 | UInt16(b[i + 1]) : UInt16(b[i]) | UInt16(b[i + 1]) << 8
    @inline u32(i) = swap ? UInt32(b[i]) << 24 | UInt32(b[i + 1]) << 16 | UInt32(b[i + 2]) << 8 | UInt32(b[i + 3]) :
                            UInt32(b[i]) | UInt32(b[i + 1]) << 8 | UInt32(b[i + 2]) << 16 | UInt32(b[i + 3]) << 24
    comp = zeros(Float64, 4)
    for x in 1:w, y in 1:h                                       # column-major output
        o = p + (y - 1) * row_padded + (x - 1) * pixel
        if packed
            v = u16(o)
            if info.gl_type == 0x8363                             # R5 G6 B5, red in the top bits
                comp[1] = (v >> 11) / 31; comp[2] = ((v >> 5) & 0x3f) / 63; comp[3] = (v & 0x1f) / 31
            elseif info.gl_type == 0x8033                         # R4 G4 B4 A4
                comp[1] = (v >> 12) / 15; comp[2] = ((v >> 8) & 0xf) / 15
                comp[3] = ((v >> 4) & 0xf) / 15; comp[4] = (v & 0xf) / 15
            else                                                  # R5 G5 B5 A1
                comp[1] = (v >> 11) / 31; comp[2] = ((v >> 6) & 0x1f) / 31
                comp[3] = ((v >> 1) & 0x1f) / 31; comp[4] = Float64(v & 0x1)
            end
        else
            for c in 1:nread
                i = o + (c - 1) * csize
                comp[c] = csize == 1 ? b[i] / 255 :
                          info.gl_type == 0x1403 ? u16(i) / 65535 :
                          csize == 2 ? Float64(_half_to_float(u16(i))) : Float64(reinterpret(Float32, u32(i)))
            end
        end
        f = info.gl_format
        if f == 0x80e0 || f == 0x80e1                             # BGR(A)
            img[y, x, 1] = comp[3]; img[y, x, 2] = comp[2]; img[y, x, 3] = comp[1]
            f == 0x80e1 && (img[y, x, 4] = comp[4])
        elseif f == 0x1909                                        # luminance
            img[y, x, 1] = img[y, x, 2] = img[y, x, 3] = comp[1]
        elseif f == 0x190a                                        # luminance, alpha
            img[y, x, 1] = img[y, x, 2] = img[y, x, 3] = comp[1]; img[y, x, 4] = comp[2]
        elseif f == 0x1906                                        # alpha
            img[y, x, 1] = img[y, x, 2] = img[y, x, 3] = 0.0; img[y, x, 4] = comp[1]
        else
            for c in 1:nout
                img[y, x, c] = comp[c]
            end
        end
    end
    return img, info.levels
end

"""
    load_ktx(path) -> Array{Float64,3}

Decode the base level of a KTX 1 (`.ktx`) texture into an `H×W×C` array, row
1 being the first row stored in the file. three.js r186 `KTXLoader` parses the
same container and hands each level to the GPU as compressed data; Diff3D
samples textures on the CPU, so it decodes the uncompressed GL formats
instead:

- `glType` `GL_UNSIGNED_BYTE` and `GL_UNSIGNED_SHORT` (normalized to `[0, 1]`),
  `GL_HALF_FLOAT` / `GL_HALF_FLOAT_OES` and `GL_FLOAT` (values as stored), with
  `glFormat` `GL_RED` (1 channel), `GL_RG` (2), `GL_RGB` / `GL_BGR` (3) and
  `GL_RGBA` / `GL_BGRA` (4); `GL_LUMINANCE` gives RGB `(L, L, L)`,
  `GL_LUMINANCE_ALPHA` RGBA `(L, L, L, A)` and `GL_ALPHA` RGBA `(0, 0, 0, A)`;
- the packed `GL_UNSIGNED_SHORT_5_6_5` (`GL_RGB`), `GL_UNSIGNED_SHORT_4_4_4_4`
  and `GL_UNSIGNED_SHORT_5_5_5_1` (`GL_RGBA`) types.

Rows are read with the 4-byte alignment the KTX 1.1 specification requires,
and big-endian files are byte-swapped. Mipmap levels after the first are
ignored and the `KTXorientation` key is not applied (three.js applies neither).

GPU-compressed payloads (`glType` 0: S3TC, ETC, ASTC, PVRTC, BPTC, RGTC, ...)
raise an `ArgumentError` naming the `glInternalFormat`, as do cube maps,
arrays, 1D and 3D textures, other formats, and malformed or truncated files.
"""
load_ktx(path::AbstractString) = _decode_ktx1(read(path))[1]

"""
    KTXLoader(path; kwargs...) -> Texture

Load an uncompressed KTX 1 file (see [`load_ktx`](@ref)) as a
[`Texture`](@ref) with the settings of the `CompressedTexture` three.js r186
`KTXLoader` returns: rows reversed (three.js uploads the data without
`flipY`, so UV `v = 0` samples the first stored row), clamp-to-edge wrapping,
`LinearFilter` magnification, minification `LinearFilter` when the header's
numberOfMipmapLevels is 1 and `LinearMipmapLinearFilter` otherwise
(src/loaders/CompressedTextureLoader.js:133-137), and colour values used as
stored (`colorspace=:linear`; three.js leaves `NoColorSpace`). Keywords are
passed to `Texture` and override these.
"""
function KTXLoader(path::AbstractString; kwargs...)
    img, levels = _decode_ktx1(read(path))
    defaults = (wrap_s=:clamp, wrap_t=:clamp, mag_filter=:linear,
                min_filter=levels == 1 ? :linear : :linear_mipmap_linear, colorspace=:linear)
    return Texture(reverse(img; dims=1); merge(defaults, values(kwargs))...)
end
