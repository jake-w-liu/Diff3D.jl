using Test, Diff3D, Base64, SHA

# Image-format loaders ported from three.js r186: TIFF (TIFFLoader.js over
# UTIF, examples/jsm/libs/utif.module.js), cube textures
# (CubeTextureLoader.js, HDRCubeTextureLoader.js) and Ultra HDR
# (UltraHDRLoader.js).
#
# ============================== TIFF ==============================
# Oracle: three.js r186 examples/jsm/loaders/TIFFLoader.js run under Node 26
# on the bytes the generators below produce. Fixtures are built here; the
# CCITT and JPEG strip payloads (base64) were written by libtiff 4 `tiffcp`
# from the uncompressed images these generators make, as noted at each.

# Deterministic pseudo-random bytes (xorshift32) for image content.
function _tf_rand_bytes(n::Integer, seed::UInt32)
    s = seed
    out = Vector{UInt8}(undef, n)
    for i in 1:n
        s ⊻= s << 13; s ⊻= s >> 17; s ⊻= s << 5
        out[i] = UInt8(s >> 24)
    end
    return out
end

# Smooth test image: `n` samples per pixel, `nbytes` bytes per sample,
# little-endian sample bytes, rows top first.
function _tf_image(w::Int, h::Int, n::Int; nbytes::Int=1, seed::UInt32=0x9e3779b9)
    noise = _tf_rand_bytes(w * h * n, seed)
    out = UInt8[]
    for y in 0:(h - 1), x in 0:(w - 1), c in 0:(n - 1)
        v = (37 * x + 53 * y + 91 * c + (noise[(y * w + x) * n + c + 1] >> 4)) % 256
        if nbytes == 1
            push!(out, UInt8(v))
        else
            v16 = (v << 8) | ((x * 7 + c) % 256)
            push!(out, UInt8(v16 & 0xff), UInt8(v16 >> 8))
        end
    end
    return out
end

_tf_put16!(io, le, v) = le ? append!(io, (UInt8(v & 0xff), UInt8((v >> 8) & 0xff))) :
                              append!(io, (UInt8((v >> 8) & 0xff), UInt8(v & 0xff)))
_tf_put32!(io, le, v) = le ? append!(io, (UInt8(v & 0xff), UInt8((v >> 8) & 0xff), UInt8((v >> 16) & 0xff), UInt8((v >> 24) & 0xff))) :
                              append!(io, (UInt8((v >> 24) & 0xff), UInt8((v >> 16) & 0xff), UInt8((v >> 8) & 0xff), UInt8(v & 0xff)))

# Assemble a classic TIFF: header, then for each page its chunks (strips or
# tiles) and one IFD whose entries are `tags` (tag => (type, values)) plus the
# chunk offsets and byte counts (tags 273/279, or 324/325 when `tiled`).
_tf_tiff(tags::Vector{Pair{Int,Tuple{Int,Vector{Int}}}}, chunks::Vector{Vector{UInt8}};
         le::Bool=true, tiled::Bool=false) = _tf_tiff_pages([(tags, chunks)]; le=le, tiled=tiled)

function _tf_tiff_pages(pages; le::Bool=true, tiled::Bool=false)
    io = UInt8[]
    append!(io, le ? b"II" : b"MM")
    _tf_put16!(io, le, 42)
    link = 4                                       # where the next IFD offset goes
    _tf_put32!(io, le, 0)
    sizes = Dict(1 => 1, 2 => 1, 3 => 2, 4 => 4, 6 => 1, 7 => 1, 8 => 2, 9 => 4)
    for (tags, chunks) in pages
        offsets = Int[]
        for c in chunks
            push!(offsets, length(io))
            append!(io, c)
            isodd(length(io)) && push!(io, 0x00)
        end
        all_tags = copy(tags)
        push!(all_tags, (tiled ? 324 : 273) => (4, offsets))
        push!(all_tags, (tiled ? 325 : 279) => (4, [length(c) for c in chunks]))
        sort!(all_tags; by=first)
        ifd = length(io)
        patch = UInt8[]; _tf_put32!(patch, le, ifd)
        io[(link + 1):(link + 4)] = patch
        extra_at = ifd + 2 + 12 * length(all_tags) + 4
        extra = UInt8[]
        _tf_put16!(io, le, length(all_tags))
        for (tag, (typ, vals)) in all_tags
            _tf_put16!(io, le, tag); _tf_put16!(io, le, typ); _tf_put32!(io, le, length(vals))
            payload = UInt8[]
            for v in vals
                sz = sizes[typ]
                sz == 1 ? push!(payload, UInt8(v & 0xff)) : sz == 2 ? _tf_put16!(payload, le, v) :
                    _tf_put32!(payload, le, v)
            end
            if length(payload) <= 4
                append!(io, payload); append!(io, zeros(UInt8, 4 - length(payload)))
            else
                _tf_put32!(io, le, extra_at + length(extra))
                append!(extra, payload)
                isodd(length(extra)) && push!(extra, 0x00)
            end
        end
        link = length(io)
        _tf_put32!(io, le, 0)
        append!(io, extra)
    end
    return io
end

# Baseline tag set for a strip image.
function _tf_basic_tags(w, h, bps::Vector{Int}, photometric, compression; rps=h, extra=Pair{Int,Tuple{Int,Vector{Int}}}[])
    tags = Pair{Int,Tuple{Int,Vector{Int}}}[
        256 => (4, [w]), 257 => (4, [h]), 258 => (3, bps), 259 => (3, [compression]),
        262 => (3, [photometric]), 277 => (3, [length(bps)]), 278 => (4, [rps])]
    append!(tags, extra)
    return tags
end

# PackBits encoder (TIFF 6.0 section 9): runs of 2+ equal bytes as repeats.
function _tf_packbits(data::Vector{UInt8})
    out = UInt8[]
    i = 1
    n = length(data)
    while i <= n
        j = i
        while j < n && data[j + 1] == data[i] && j - i < 127
            j += 1
        end
        if j > i
            push!(out, UInt8(257 - (j - i + 1)), data[i])
            i = j + 1
        else
            k = i
            while k < n && k - i < 127 && !(k + 1 < n && data[k + 1] == data[k + 2])
                k += 1
            end
            push!(out, UInt8(k - i))
            append!(out, data[i:k])
            i = k + 1
        end
    end
    return out
end

# TIFF LZW encoder (TIFF 6.0 section 13): MSB-first codes, Clear first, the
# code width grows one code early, the table resets before code 4094.
function _tf_lzw(data::Vector{UInt8})
    out = UInt8[]
    acc = UInt64(0); nacc = 0
    width = 9
    put(code) = begin
        acc = (acc << width) | UInt64(code); nacc += width
        while nacc >= 8
            push!(out, UInt8((acc >> (nacc - 8)) & 0xff)); nacc -= 8
        end
    end
    table = Dict{Vector{UInt8},Int}()
    next = 258
    put(256)
    w = UInt8[]
    for b in data
        wb = vcat(w, b)
        if length(wb) == 1 || haskey(table, wb)
            w = wb
        else
            put(length(w) == 1 ? Int(w[1]) : table[w])
            table[wb] = next
            next += 1
            if next == (1 << width) && width < 12
                width += 1
            end
            if next == 4094
                put(256); empty!(table); next = 258; width = 9
            end
            w = UInt8[b]
        end
    end
    isempty(w) || put(length(w) == 1 ? Int(w[1]) : table[w])
    put(257)
    nacc > 0 && push!(out, UInt8((acc << (8 - nacc)) & 0xff))
    return out
end

# Horizontal differencing (Predictor 2) of rows of `n` samples per pixel.
function _tf_predict(data::Vector{UInt8}, w::Int, h::Int, n::Int, nbytes::Int; le::Bool=true)
    out = copy(data)
    stride = n * nbytes
    rowlen = w * stride
    for y in 0:(h - 1), x in (w - 1):-1:1, c in 0:(n - 1)
        p = y * rowlen + x * stride + c * nbytes + 1
        q = p - stride
        if nbytes == 1
            out[p] = data[p] - data[q]
        else
            cur = le ? UInt16(data[p]) | (UInt16(data[p + 1]) << 8) : (UInt16(data[p]) << 8) | UInt16(data[p + 1])
            prv = le ? UInt16(data[q]) | (UInt16(data[q + 1]) << 8) : (UInt16(data[q]) << 8) | UInt16(data[q + 1])
            d = cur - prv
            out[p], out[p + 1] = le ? (UInt8(d & 0xff), UInt8(d >> 8)) : (UInt8(d >> 8), UInt8(d & 0xff))
        end
    end
    return out
end

# Floating-point predictor (Predictor 3) of a row of 32-bit samples stored in
# the file byte order: byte planes most significant first, then byte-wise
# differencing with a stride of `n` bytes.
function _tf_float_predict(data::Vector{UInt8}, w::Int, h::Int, n::Int; le::Bool=true)
    out = similar(data)
    wc = w * n
    rowlen = 4 * wc
    for y in 0:(h - 1)
        r0 = y * rowlen
        row = Vector{UInt8}(undef, rowlen)
        for k in 0:(wc - 1), b in 0:3                  # b = 0: most significant
            row[b * wc + k + 1] = data[r0 + 4k + (le ? 3 - b : b) + 1]
        end
        for i in rowlen:-1:(n + 1)
            row[i] -= row[i - n]
        end
        out[(r0 + 1):(r0 + rowlen)] = row
    end
    return out
end

# Swap 16-bit (or 32-bit) little-endian sample bytes to big-endian.
function _tf_swap(data::Vector{UInt8}, nbytes::Int)
    out = copy(data)
    for i in 1:nbytes:length(data)
        out[i:(i + nbytes - 1)] = reverse(data[i:(i + nbytes - 1)])
    end
    return out
end

# Split image bytes into strips of `rps` rows of `rowlen` bytes.
_tf_strips(data, rowlen, h, rps) =
    [data[(y * rowlen + 1):(min(h, y + rps) * rowlen)] for y in 0:rps:(h - 1)]

# Tiles of tw x th pixels of `pbytes` bytes, zero padded at the edges.
function _tf_tiles(data, w, h, pbytes, tw, th)
    tiles = Vector{UInt8}[]
    for ty in 0:th:(h - 1), tx in 0:tw:(w - 1)
        t = zeros(UInt8, tw * th * pbytes)
        for y in 0:(th - 1), x in 0:(tw - 1)
            (ty + y < h && tx + x < w) || continue
            src = ((ty + y) * w + tx + x) * pbytes
            t[(y * tw + x) * pbytes .+ (1:pbytes)] = data[src .+ (1:pbytes)]
        end
        push!(tiles, t)
    end
    return tiles
end

_tf_float_bytes(vals::Vector{Float32}) = collect(reinterpret(UInt8, htol.(vals)))

# Smooth RGB image for lossy (JPEG) cases.
_tf_smooth(w, h) = UInt8[round(Int, 127.5 + 100 * sin(0.21 * x + 0.13 * y + 1.7 * c) * cos(0.09 * (x - y) + c))
                         for y in 0:(h - 1) for x in 0:(w - 1) for c in 0:2]
const _TF = Pair{Int,Tuple{Int,Vector{Int}}}

const _TF_CCITT = [
    ("ccitt_g3_1d", 3, nothing, 19, ["ABNY8ePHuABNUePHj0wAaR5xjx44APxwz/HwAcjgoiPDgAxHEusQ9AAI8cS6ZUsABNc85xHL7wAT0G8eHO6gAM7BT0G8dAA9eR7BTwANxzncM84ALxxcvI9YAJrHnGPeOlwAJqj3BspTABpHBikcAH49Yh4+ADkePHjw4AMR48ePQA=="]),
    ("ccitt_g3_2d", 3, 1, 19, ["ABmsePHj3AAoQQQQQQQQUAHSPOMePHABBBBCLCCCgA8jgoiPDgAgggiJZrEIIKADHjiXTKlgAJBBGdBBYQUAGeg3jw53UABBBRCCCwglAB9eR7BTwAIIJwgkEEFABvHFy8j1gAgggjOGEEEggoAM1R7g2UpgAhCCDCCCgA/j1iHj4AIIIIInggglABxHjx49AA=="]),
    ("ccitt_g4", 4, nothing, 7, ["JrE8TxPE9hBBBBBBBBRCCCCLjCCCChBBCLCCChBBBhBBKEEERLNYhBBQgggggg0EFABABA==",
                                 "Jrk8XMxE5H6IQSQQQRh2EFCCiEEFhBKEFCCCiEFCCcIJBBBQggmEEgggoQQRnDCCCQQUAEAE",
                                 "JqiePBsNKIQQYQQUIII1ggggoQQQRPBBBKEEEEEEEEEFABAB"])]

# Bilevel test pattern: an ellipse ring and diagonal stripes (1 = black).
_tf_bilevel(w, h) = [Int(abs((x - w ÷ 2)^2 + 4 * (y - h ÷ 2)^2 - 150) < 60 || (x + 2y) % 13 < 3)
                     for y in 0:(h - 1), x in 0:(w - 1)]

# Pack a 0/1 matrix to MSB-first rows (1 = set bit).
function _tf_pack_bits(m::Matrix{Int})
    h, w = size(m)
    rowlen = cld(w, 8)
    out = zeros(UInt8, rowlen * h)
    for y in 1:h, x in 1:w
        m[y, x] == 1 && (out[(y - 1) * rowlen + (x - 1) ÷ 8 + 1] |= 0x80 >> ((x - 1) % 8))
    end
    return out
end

function _tf_cases()
    cases = Pair{String,Vector{UInt8}}[]
    w, h = 23, 17
    rgb = _tf_image(w, h, 3)
    rgba = _tf_image(w, h, 4; seed=0x01234567)
    ga = _tf_image(w, h, 2; seed=0x0badf00d)
    g8 = _tf_image(w, h, 1; seed=0x13572468)
    rgb16 = _tf_image(w, h, 3; nbytes=2)
    rgba16 = _tf_image(w, h, 4; nbytes=2, seed=0x2468ace0)
    g16 = _tf_image(w, h, 1; nbytes=2, seed=0x00c0ffee)
    # 8-bit RGB: none (single strip, LE and BE), 5-row strips with each compression
    push!(cases, "rgb8_none" => _tf_tiff(_tf_basic_tags(w, h, [8, 8, 8], 2, 1), [rgb]))
    push!(cases, "rgb8_none_be" => _tf_tiff(_tf_basic_tags(w, h, [8, 8, 8], 2, 1), [rgb]; le=false))
    s5 = _tf_strips(rgb, 3w, h, 5)
    push!(cases, "rgb8_packbits" => _tf_tiff(_tf_basic_tags(w, h, [8, 8, 8], 2, 32773; rps=5), _tf_packbits.(s5)))
    push!(cases, "rgb8_lzw" => _tf_tiff(_tf_basic_tags(w, h, [8, 8, 8], 2, 5; rps=5), _tf_lzw.(s5)))
    push!(cases, "rgb8_deflate" => _tf_tiff(_tf_basic_tags(w, h, [8, 8, 8], 2, 8; rps=5), Diff3D._zlib_deflate.(s5)))
    push!(cases, "rgb8_deflate32946_be" => _tf_tiff(_tf_basic_tags(w, h, [8, 8, 8], 2, 32946; rps=5), Diff3D._zlib_deflate.(s5); le=false))
    p5 = _tf_strips(_tf_predict(rgb, w, h, 3, 1), 3w, h, 5)
    push!(cases, "rgb8_lzw_pred" => _tf_tiff(_tf_basic_tags(w, h, [8, 8, 8], 2, 5; rps=5, extra=_TF[317 => (3, [2])]), _tf_lzw.(p5)))
    # RGBA (unassociated and associated alpha), grey + alpha, 16-bit
    push!(cases, "rgba8_lzw_pred" => _tf_tiff(_tf_basic_tags(w, h, [8, 8, 8, 8], 2, 5; extra=_TF[317 => (3, [2]), 338 => (3, [2])]),
                                            [_tf_lzw(_tf_predict(rgba, w, h, 4, 1))]))
    push!(cases, "rgba8_assoc_packbits" => _tf_tiff(_tf_basic_tags(w, h, [8, 8, 8, 8], 2, 32773; extra=_TF[338 => (3, [1])]), [_tf_packbits(rgba)]))
    push!(cases, "graya8_lzw" => _tf_tiff(_tf_basic_tags(w, h, [8, 8], 1, 5; extra=_TF[338 => (3, [2])]), [_tf_lzw(ga)]))
    push!(cases, "rgb16_deflate_pred" => _tf_tiff(_tf_basic_tags(w, h, [16, 16, 16], 2, 8; rps=4, extra=_TF[317 => (3, [2])]),
                                                Diff3D._zlib_deflate.(_tf_strips(_tf_predict(rgb16, w, h, 3, 2), 6w, h, 4))))
    push!(cases, "rgb16_lzw_pred_be" => _tf_tiff(_tf_basic_tags(w, h, [16, 16, 16], 2, 5; extra=_TF[317 => (3, [2])]),
                                               [_tf_lzw(_tf_predict(_tf_swap(rgb16, 2), w, h, 3, 2; le=false))]; le=false))
    push!(cases, "rgba16_none_be" => _tf_tiff(_tf_basic_tags(w, h, [16, 16, 16, 16], 2, 1; extra=_TF[338 => (3, [2])]),
                                            [_tf_swap(rgba16, 2)]; le=false))
    # greyscale: white-is-zero and black-is-zero, all depths
    for (bits, intp) in ((1, 0), (2, 0), (4, 0), (8, 0), (1, 1), (2, 1), (4, 1), (8, 1))
        rowlen = cld(w * bits, 8)
        data = _tf_rand_bytes(rowlen * h, UInt32(0x1000 + 16bits + intp))
        push!(cases, "gray$(bits)_$(intp == 0 ? "wiz" : "biz")" =>
                     _tf_tiff(_tf_basic_tags(w, h, [bits], intp, 32773; rps=3), _tf_packbits.(_tf_strips(data, rowlen, h, 3))))
    end
    push!(cases, "gray16_biz_lzw_pred" => _tf_tiff(_tf_basic_tags(w, h, [16], 1, 5; extra=_TF[317 => (3, [2])]), [_tf_lzw(_tf_predict(g16, w, h, 1, 2))]))
    push!(cases, "gray16_wiz_be" => _tf_tiff(_tf_basic_tags(w, h, [16], 0, 1), [_tf_swap(g16, 2)]; le=false))
    push!(cases, "gray8_deflate_pred" => _tf_tiff(_tf_basic_tags(w, h, [8], 1, 8; extra=_TF[317 => (3, [2])]), [Diff3D._zlib_deflate(_tf_predict(g8, w, h, 1, 1))]))
    # palette 1/2/4/8 bits, 8-bit with alpha
    for bits in (1, 2, 4, 8)
        rowlen = cld(w * bits, 8)
        data = _tf_rand_bytes(rowlen * h, UInt32(0x2000 + bits))
        cmap = [(37 * k * 257 + 11 * c * 4099) % 65536 for c in 0:2 for k in 0:((1 << bits) - 1)]
        push!(cases, "pal$bits" => _tf_tiff(_tf_basic_tags(w, h, [bits], 3, 5; extra=_TF[320 => (3, cmap)]), [_tf_lzw(data)]))
    end
    cmap8 = [(k * 251 + c * 7919) % 65536 for c in 0:2 for k in 0:255]
    push!(cases, "pal8_alpha" => _tf_tiff(_tf_basic_tags(w, h, [8, 8], 3, 1; extra=_TF[320 => (3, cmap8), 338 => (3, [2])]), [ga]))
    # CMYK with 4 and 5 samples
    push!(cases, "cmyk4" => _tf_tiff(_tf_basic_tags(w, h, [8, 8, 8, 8], 5, 5), [_tf_lzw(rgba)]))
    cmyka = _tf_image(w, h, 5; seed=0x55aa55aa)
    push!(cases, "cmyk5" => _tf_tiff(_tf_basic_tags(w, h, [8, 8, 8, 8, 8], 5, 1; extra=_TF[338 => (3, [2])]), [cmyka]))
    # 2x1 subsampled YCbCr: per 2 pixels Y0 Y1 Cb Cr
    wy = 22
    ycc = _tf_rand_bytes(2 * wy * h, 0x00000ccc)
    push!(cases, "ycbcr21" => _tf_tiff(_tf_basic_tags(wy, h, [8, 8, 8], 6, 1; rps=4, extra=_TF[530 => (3, [2, 1])]),
                                     _tf_strips(ycc, 2wy, h, 4)))
    # 32-bit floats: RGB LE, RGBA BE, RGB with a negative value, grey
    fr = Float32[(x + 2y + c) / 40 for y in 0:(h - 1) for x in 0:(w - 1) for c in 0:2]
    fra = Float32[mod(0.37f0 * x + 0.21f0 * y + 0.5f0 * c, 1.3f0) for y in 0:(h - 1) for x in 0:(w - 1) for c in 0:3]
    fneg = copy(fr); fneg[5] = -0.25f0
    fg = Float32[(x - y) / 20 for y in 0:(h - 1) for x in 0:(w - 1)]
    ft = _TF[339 => (3, [3, 3, 3])]
    push!(cases, "rgbf32" => _tf_tiff(_tf_basic_tags(w, h, [32, 32, 32], 2, 1; extra=ft), [_tf_float_bytes(fr)]))
    push!(cases, "rgbaf32_be" => _tf_tiff(_tf_basic_tags(w, h, [32, 32, 32, 32], 2, 1; extra=_TF[339 => (3, [3, 3, 3, 3]), 338 => (3, [2])]),
                                        [_tf_swap(_tf_float_bytes(fra), 4)]; le=false))
    push!(cases, "rgbf32_negative" => _tf_tiff(_tf_basic_tags(w, h, [32, 32, 32], 2, 32773; extra=ft), [_tf_packbits(_tf_float_bytes(fneg))]))
    push!(cases, "grayf32" => _tf_tiff(_tf_basic_tags(w, h, [32], 1, 1; extra=_TF[339 => (3, [3])]), [_tf_float_bytes(fg)]))
    # tiles: 16x16 with partial edge tiles
    tl = _tf_tiles(rgb, w, h, 3, 16, 16)
    ttags(c; extra=_TF[]) = vcat(_TF[256 => (4, [w]), 257 => (4, [h]), 258 => (3, [8, 8, 8]), 259 => (3, [c]),
                                     262 => (3, [2]), 277 => (3, [3]), 322 => (3, [16]), 323 => (3, [16])], extra)
    push!(cases, "rgb8_tiles_none" => _tf_tiff(ttags(1), tl; tiled=true))
    push!(cases, "rgb8_tiles_lzw_pred" => _tf_tiff(ttags(5; extra=_TF[317 => (3, [2])]),
                                                 [_tf_lzw(_tf_predict(t, 16, 16, 3, 1)) for t in tl]; tiled=true))
    push!(cases, "rgb8_tiles_deflate_be" => _tf_tiff(ttags(8), Diff3D._zlib_deflate.(tl); tiled=true, le=false))
    tl16 = _tf_tiles(g16, w, h, 2, 16, 16)
    push!(cases, "gray16_tiles_be" => _tf_tiff(vcat(_TF[256 => (4, [w]), 257 => (4, [h]), 258 => (3, [16]), 259 => (3, [32773]),
                                                       262 => (3, [1]), 277 => (3, [1]), 322 => (3, [16]), 323 => (3, [16])]),
                                                 [_tf_packbits(_tf_swap(t, 2)) for t in tl16]; tiled=true, le=false))
    # ThunderScan 4-bit (white-is-zero): set 5, repeat 3, +1 +2, +1 (skip) -1, set 15, deltas -3 -1
    thunder = UInt8[0xc5, 0x03, 0x8a, 0x5b, 0xcf, 0xaf, 0x83, 0x3f, 0xc0, 0x10]
    push!(cases, "thunder" => _tf_tiff(_tf_basic_tags(16, 6, [4], 0, 32809), [repeat(thunder, 6)]))
    # multi-page: the first IFD is used
    rgb2 = _tf_image(7, 5, 3; seed=0x77777777)
    push!(cases, "multipage" => _tf_tiff_pages([(_tf_basic_tags(w, h, [8, 8, 8], 2, 1), [rgb]),
                                                (_tf_basic_tags(7, 5, [8, 8, 8], 2, 1), [rgb2])]))
    # CCITT strips written by libtiff 4 tiffcp (-c g3, -c g3:2d, -c g4 -r 7) from
    # the uncompressed bilevel pattern _tf_bilevel(61, 19), white-is-zero
    bw, bh = 61, 19
    for (name, c, t4, rps, strips) in _TF_CCITT
        push!(cases, name => _tf_tiff(_tf_basic_tags(bw, bh, [1], 0, c; rps=rps, extra=t4 === nothing ? _TF[] : _TF[292 => (4, [t4])]),
                                      base64decode.(strips)))
    end
    # CCITT modified Huffman (2), coded by hand from the T.4 run-length tables:
    # W8 B4 W4 | W0 B16 | W16, each row padded to a byte
    push!(cases, "ccitt_mh" => _tf_tiff(_tf_basic_tags(16, 3, [1], 0, 2), [UInt8[0x9b, 0xb0, 0x35, 0x05, 0xc0, 0xa8]]))
    return cases
end


# JPEG-in-TIFF: libtiff 4 tiffcp -c jpeg:90 -r 16 of the uncompressed 23x17
# _tf_smooth image (YCbCr, 2x2 subsampling, JPEGTables), and the 16x12 progressive
# 1x1-sampled "prog" stream of test/jpeg_decoder.jl as a single RGB strip.
const _TF_JPEG_TABLES = "/9j/2wBDAAMCAgMCAgMDAwMEAwMEBQgFBQQEBQoHBwYIDAoMDAsKCwsNDhIQDQ4RDgsLEBYQERMUFRUVDA8XGBYUGBIUFRT/2wBDAQMEBAUEBQkFBQkUDQsNFBQUFBQUFBQUFBQUFBQUFBQUFBQUFBQUFBQUFBQUFBQUFBQUFBQUFBQUFBQUFBQUFBT/xAAfAAABBQEBAQEBAQAAAAAAAAAAAQIDBAUGBwgJCgv/xAC1EAACAQMDAgQDBQUEBAAAAX0BAgMABBEFEiExQQYTUWEHInEUMoGRoQgjQrHBFVLR8CQzYnKCCQoWFxgZGiUmJygpKjQ1Njc4OTpDREVGR0hJSlNUVVZXWFlaY2RlZmdoaWpzdHV2d3h5eoOEhYaHiImKkpOUlZaXmJmaoqOkpaanqKmqsrO0tba3uLm6wsPExcbHyMnK0tPU1dbX2Nna4eLj5OXm5+jp6vHy8/T19vf4+fr/xAAfAQADAQEBAQEBAQEBAAAAAAAAAQIDBAUGBwgJCgv/xAC1EQACAQIEBAMEBwUEBAABAncAAQIDEQQFITEGEkFRB2FxEyIygQgUQpGhscEJIzNS8BVictEKFiQ04SXxFxgZGiYnKCkqNTY3ODk6Q0RFRkdISUpTVFVWV1hZWmNkZWZnaGlqc3R1dnd4eXqCg4SFhoeIiYqSk5SVlpeYmZqio6Slpqeoqaqys7S1tre4ubrCw8TFxsfIycrS09TV1tfY2dri4+Tl5ufo6ery8/T19vf4+fr/2Q=="
const _TF_JPEG_STRIPS = ["/9j/wAARCAAQABcDASIAAhEBAxEB/9oADAMBAAIRAxEAPwD1rxDqVnpSkAqCK4a++JEVsWCOPzryfx58TpLqd1SQ9exrkNO1C81aXgsQaUqGKrZIubqj63i36tlOS06XWx6P4t+JM1wMJIevrRWBb+DLm+QFlJor5/KeGITwqlLdtnhZBj19Qhyo/9k=",
                         "/9j/wAARCAABABcDASIAAhEBAxEB/9oADAMBAAIRAxEAPwD551v/AI/G+tdn4D+8lFFfZ1f+RFD0NvE7/cqZ7fo/+oX6UUUV4+Vf7qji4b/5FlM//9k="]
const _TF_JPEG_PROG = "/9j/4AAQSkZJRgABAQAAAQABAAD/2wBDAAMCAgMCAgMDAwMEAwMEBQgFBQQEBQoHBwYIDAoMDAsKCwsNDhIQDQ4RDgsLEBYQERMUFRUVDA8XGBYUGBIUFRT/2wBDAQMEBAUEBQkFBQkUDQsNFBQUFBQUFBQUFBQUFBQUFBQUFBQUFBQUFBQUFBQUFBQUFBQUFBQUFBQUFBQUFBQUFBT/wgARCAAMABADAREAAhEBAxEB/8QAFgABAQEAAAAAAAAAAAAAAAAABQAG/8QAFwEBAQEBAAAAAAAAAAAAAAAABwYECP/aAAwDAQACEAMQAAABpW5HSjrH5+hR0o6//8QAGRAAAgMBAAAAAAAAAAAAAAAAAQQCBRIT/9oACAEBAAEFAl7KHNmyhtcnkyTv/8QAGREAAgMBAAAAAAAAAAAAAAAAAAIBBRME/9oACAEDAQE/AeevbEta9tDnWMS1WND/xAAZEQADAAMAAAAAAAAAAAAAAAAAAgUEERL/2gAIAQIBAT8Bx5zdE2c2jHReiai6P//EABYQAQEBAAAAAAAAAAAAAAAAADEAEP/aAAgBAQAGPwJxm//EABkQAAMAAwAAAAAAAAAAAAAAAAAxQQFRkf/aAAgBAQABPyGaRVwXC2VHT//aAAwDAQACAAMAAAAQIo//xAAXEQADAQAAAAAAAAAAAAAAAAAAEUEh/9oACAEDAQE/EI8H+EeD/D//xAAWEQADAAAAAAAAAAAAAAAAAAAAESH/2gAIAQIBAT8QQQQwSQSw/8QAGBABAAMBAAAAAAAAAAAAAAAAABFRcaH/2gAIAQEAAT8QgehsVogmyn//2Q=="

function _tf_jpeg_cases()
    tables = base64decode(_TF_JPEG_TABLES)
    jt = _TF[256 => (4, [23]), 257 => (4, [17]), 258 => (3, [8, 8, 8]), 259 => (3, [7]), 262 => (3, [6]),
             277 => (3, [3]), 278 => (4, [16]), 347 => (7, Int.(tables)), 530 => (3, [2, 2])]
    prog = _TF[256 => (4, [16]), 257 => (4, [12]), 258 => (3, [8, 8, 8]), 259 => (3, [7]), 262 => (3, [2]),
               277 => (3, [3]), 278 => (4, [12])]
    return ["jpeg_ycbcr_tables" => _tf_tiff(jt, base64decode.(_TF_JPEG_STRIPS)),
            "jpeg_prog_rgb" => _tf_tiff(prog, [base64decode(_TF_JPEG_PROG)])]
end

# SHA-256 of the RGBA8 bytes three.js r186 TIFFLoader.parse returns
# (UTIF.decode + decodeImage + toRGBA8, examples/jsm/loaders/TIFFLoader.js:44-46)
# for each generated case, from Node 26 on the same bytes (window = {} as in a
# browser). Cases that hash alike decode to the same pixels.
const _TIFF_UTIF_SHA256 = Dict(
    "rgb8_none" => "1bc6a016f12d3f0d456f0fdc9b971146436da36aee46d9f9a623192c8731de0b",
    "rgb8_none_be" => "1bc6a016f12d3f0d456f0fdc9b971146436da36aee46d9f9a623192c8731de0b",
    "rgb8_packbits" => "1bc6a016f12d3f0d456f0fdc9b971146436da36aee46d9f9a623192c8731de0b",
    "rgb8_lzw" => "1bc6a016f12d3f0d456f0fdc9b971146436da36aee46d9f9a623192c8731de0b",
    "rgb8_deflate" => "1bc6a016f12d3f0d456f0fdc9b971146436da36aee46d9f9a623192c8731de0b",
    "rgb8_deflate32946_be" => "1bc6a016f12d3f0d456f0fdc9b971146436da36aee46d9f9a623192c8731de0b",
    "rgb8_lzw_pred" => "1bc6a016f12d3f0d456f0fdc9b971146436da36aee46d9f9a623192c8731de0b",
    "rgba8_lzw_pred" => "4d41f931a11ad351a85c8a26b58f5ede4cb06b8e2cef198718226cfef9991d52",
    "rgba8_assoc_packbits" => "4d41f931a11ad351a85c8a26b58f5ede4cb06b8e2cef198718226cfef9991d52",
    "graya8_lzw" => "772be9aac939cd1df88225951639bf94f52b59c0b3d64c4e88c61e3105920e85",
    "rgb16_deflate_pred" => "1bc6a016f12d3f0d456f0fdc9b971146436da36aee46d9f9a623192c8731de0b",
    "rgb16_lzw_pred_be" => "1bc6a016f12d3f0d456f0fdc9b971146436da36aee46d9f9a623192c8731de0b",
    "rgba16_none_be" => "a14486df7306db75c3a0ed15a049261a7301ce25f2f5423239228c697d723ba4",
    "gray1_wiz" => "201df7586fe125ff0319e760042f4eb9aeef82e2830d16fcf0a4db57bd651f32",
    "gray4_wiz" => "0aa0e622ec842ba90edf5d920bf9d4bef484db779b4153eb143ef85457600f92",
    "gray8_wiz" => "6b960b45fc9089c656eafc88b764278d5990aa43d066cc9bfef5312a9f5043ef",
    "gray1_biz" => "89fa20bf1f5e67800b51175c8d8c50f805872b30232451f364a3f111e1d71da0",
    "gray2_biz" => "1a25e80068017eb53002f78df407422d1da4ce8064058bab1551b1fafb2454ec",
    "gray8_biz" => "fcc62d59732d740eeb011a0001230cfa1fb33416306b66c651c649c8d9d5b419",
    "gray16_biz_lzw_pred" => "4a535261c7be6abc3f184d097f0666a4bb9a149887318b6a97d3cd70540271dc",
    "gray16_wiz_be" => "ce37898fe677bd213a9999b50c65275ddb29970a3e19650b84317e670d29caae",
    "gray8_deflate_pred" => "58773c4e9280fb9bbe45b5362edd59a596ee16c742d1f17acfa30c1d4053bdfd",
    "pal1" => "5a3bc0465c66c5d07ae835c5bd69322cfc26b1bab1ea38e4627ca46b9e4c1b6f",
    "pal2" => "e01739ca3957be0c56477920b7367c2bdbf067605ba5bf0c468310dec6147fa7",
    "pal4" => "63ddbd77519575eb7406d6e38c7d3479860ba91d0766c29abd73bd1607cc0629",
    "pal8" => "a75224490eea65a776c5c1695585aa278528573e0202eabac397996f6d64041c",
    "pal8_alpha" => "d34ac44abce0388db5316a45d6e3a88bb4397aa4f0e02cc3d01fb125e0e64945",
    "cmyk4" => "96477305e00ef41de6690c3bbcc06059e92cf77c2198225eb5c39af1aa96935d",
    "cmyk5" => "718b9a90b3c078dfd5e6f94d571f612c193d24f20885280ed5e8555acef7b766",
    "ycbcr21" => "5b191f7b2175cbf460a0847e7f9415af21b11f666a6a09ff9a29ce0b3ed1d1d9",
    "rgbf32" => "8e9c6995bfa851db6b27796e654ec800d25815b622c4a803b875cc45906edffc",
    "rgbaf32_be" => "7d63906346496f7ee188ff3c039623b0c1788620f23670356ab2229b4f14093c",
    "rgbf32_negative" => "9bc352cbd975b0e48b84b743dadde12070f313fce9d45b7cdff40fcaac576a46",
    "grayf32" => "07a6dca18cf8896bb86bb717c2c623abfee1f8bee1893c31cdb22e80b5e15e32",
    "rgb8_tiles_none" => "1bc6a016f12d3f0d456f0fdc9b971146436da36aee46d9f9a623192c8731de0b",
    "rgb8_tiles_lzw_pred" => "1bc6a016f12d3f0d456f0fdc9b971146436da36aee46d9f9a623192c8731de0b",
    "rgb8_tiles_deflate_be" => "1bc6a016f12d3f0d456f0fdc9b971146436da36aee46d9f9a623192c8731de0b",
    "gray16_tiles_be" => "4a535261c7be6abc3f184d097f0666a4bb9a149887318b6a97d3cd70540271dc",
    "thunder" => "62cf946aaedd1e90231e3caa7722362013751befacf791be8c43955c677e4b9d",
    "multipage" => "1bc6a016f12d3f0d456f0fdc9b971146436da36aee46d9f9a623192c8731de0b",
    "ccitt_g3_1d" => "c6bb4bd5868705fa959610cffd61117dee326b795330e53cf6440ea953a8c5e9",
    "ccitt_g3_2d" => "c6bb4bd5868705fa959610cffd61117dee326b795330e53cf6440ea953a8c5e9",
    "ccitt_g4" => "c6bb4bd5868705fa959610cffd61117dee326b795330e53cf6440ea953a8c5e9",
    "ccitt_mh" => "e77866afcca70ac320754b4b3cd5a6104cd3d1a545c3835258084c55834181de",
)

# UTIF leaves these all zero (transparent black): toRGBA8 has no branch for
# 2-bit white-is-zero or 4-bit black-is-zero (utif.module.js:1316-1338).
const _TIFF_UTIF_BLANK_SHA256 = "dd0a8ab83ad0ac36cb27968e73c3b8c87f5d3080854b214a74b53c152f534036"

_tiff_rgba(bytes) = Diff3D._tiff_decode_rgba8(bytes)

# A file name in a fresh temporary directory holding `bytes`.
function _tf_write_temp(bytes)
    path = joinpath(mktempdir(), "case.tif")
    write(path, bytes)
    return path
end

@testset "TIFF decodes as three.js TIFFLoader (UTIF) byte for byte" begin
    cases = Dict(_tf_cases())
    for (name, sha) in _TIFF_UTIF_SHA256
        w, h, rgba = _tiff_rgba(cases[name])
        @test (name, bytes2hex(sha256(rgba))) == (name, sha)
        @test length(rgba) == 4 * w * h
    end
    # Spot values from the formulas of UTIF.toRGBA8 (utif.module.js:1300-1460).
    w, h, rgb = _tiff_rgba(cases["rgb8_none"])
    src = _tf_image(23, 17, 3)
    @test (w, h) == (23, 17)
    @test rgb[1:4] == [src[1:3]; 0xff]
    # 16-bit samples keep their high byte (data[ti + 1] of little-endian words)
    _, _, r16 = _tiff_rgba(cases["rgb16_deflate_pred"])
    @test r16 == rgb
    # CMYK: (255 - c) * ((255 - k) / 255) + 0.5 truncated; the last pixel of
    # 4-sample CMYK reads data[si + 4] past the buffer, so its alpha is 0
    _, _, cmyk = _tiff_rgba(cases["cmyk4"])
    s = _tf_image(23, 17, 4; seed=0x01234567)
    K = (255 - Int(s[4])) * (1 / 255)
    @test cmyk[1:4] == UInt8[trunc((255 - s[1]) * K + 0.5), trunc((255 - s[2]) * K + 0.5),
                             trunc((255 - s[3]) * K + 0.5), 255]
    @test cmyk[end] == 0x00 && all(==(0xff), cmyk[4:4:(end - 4)])
    # 8-bit grey + alpha: the alpha sample is dropped (utif.module.js:1332)
    _, _, ga = _tiff_rgba(cases["graya8_lzw"])
    gsrc = _tf_image(23, 17, 2; seed=0x0badf00d)
    @test ga[1:8] == UInt8[gsrc[1], gsrc[1], gsrc[1], 255, gsrc[3], gsrc[3], gsrc[3], 255]
    # 32-bit grey floats: ~~(0.5 + 255 v) stored modulo 256, no encoding
    _, _, gf = _tiff_rgba(cases["grayf32"])
    @test gf[4 * 22 + 1] == UInt8(trunc(0.5 + 255 * Float64(22.0f0 / 20)) % 256)   # v = 1.1 wraps
    @test gf[4 * 23 * 16 + 1] == 0x35                           # v = -0.8: ~~(-203.5) = -203 = 53 mod 256
    # The first IFD of a multi-page file is decoded (TIFFLoader.js:44 ifds[0])
    @test _tiff_rgba(cases["multipage"])[1:2] == (23, 17)
    # CCITT G3 1-D, G3 2-D and G4 strips decode to the uncompressed pattern
    ref = _tf_bilevel(61, 19)
    for name in ("ccitt_g3_1d", "ccitt_g3_2d", "ccitt_g4")
        img = Diff3D.load_tiff(_tf_write_temp(cases[name]))
        @test (img[:, :, 1] .== 0) == (ref .== 1)
    end
    # Modified Huffman rows W8 B4 W4 | W0 B16 | W16 (white-is-zero)
    mh = Diff3D.load_tiff(_tf_write_temp(cases["ccitt_mh"]))
    @test mh[:, :, 1] == [ones(1, 8) zeros(1, 4) ones(1, 4); zeros(1, 16); ones(1, 16)]
end

@testset "load_tiff and TIFFLoader return Diff3D textures" begin
    cases = Dict(_tf_cases())
    path = _tf_write_temp(cases["rgba8_lzw_pred"])
    img = Diff3D.load_tiff(path)
    w, h, rgba = _tiff_rgba(cases["rgba8_lzw_pred"])
    @test size(img) == (17, 23, 4)
    @test img[1, 1, :] == rgba[1:4] ./ 255
    @test img[17, 23, :] == rgba[(end - 3):end] ./ 255          # row 1 is the top row (flipY)
    tex = Diff3D.TIFFLoader(path)
    @test tex isa Texture && tex.data == img
    @test tex.min_filter == :linear_mipmap_linear && tex.mag_filter == :linear   # TIFFLoader.js:52-53
    @test tex.wrap_s == :clamp && tex.wrap_t == :clamp               # DataTextureLoader.js:127-128
    @test tex.colorspace == :srgb                                    # TIFFLoader.js:15 doc example
    @test Diff3D.TIFFLoader(path; min_filter=:nearest, colorspace=:linear).min_filter == :nearest
end

@testset "TIFF decoding beyond three.js" begin
    cases = Dict(_tf_cases())
    w, h = 23, 17
    # 2-bit white-is-zero and 4-bit black-is-zero: UTIF returns all zeros
    # (_TIFF_UTIF_BLANK_SHA256); Diff3D scales like the other depths.
    for (name, bits, intp, scale) in (("gray2_wiz", 2, 0, 85), ("gray4_biz", 4, 1, 17))
        _, _, rgba = _tiff_rgba(cases[name])
        @test bytes2hex(sha256(rgba)) != _TIFF_UTIF_BLANK_SHA256
        data = _tf_rand_bytes(cld(w * bits, 8) * h, UInt32(0x1000 + 16bits + intp))
        px = Int(data[1] >> (8 - bits))
        @test rgba[1:4] == UInt8[fill(intp == 0 ? ((1 << bits) - 1 - px) * scale : px * scale, 3); 255]
    end
    # PlanarConfiguration 2 (UTIF calls an undefined `log` and throws,
    # utif.module.js:97) decodes like the chunky image.
    rgb = _tf_image(w, h, 3)
    planes = [rgb[c:3:end] for c in 1:3]
    sep = _tf_tiff(_tf_basic_tags(w, h, [8, 8, 8], 2, 5; rps=6, extra=_TF[284 => (3, [2]), 317 => (3, [2])]),
                   vcat([_tf_lzw.(_tf_strips(_tf_predict(p, w, h, 1, 1), w, h, 6)) for p in planes]...))
    @test _tiff_rgba(sep)[3] == _tiff_rgba(cases["rgb8_none"])[3]
    rgb16 = _tf_image(w, h, 3; nbytes=2)
    planes16 = [vcat([rgb16[(6i + 2c - 1):(6i + 2c)] for i in 0:(w * h - 1)]...) for c in 1:3]
    sep16 = _tf_tiff(_tf_basic_tags(w, h, [16, 16, 16], 2, 1; extra=_TF[284 => (3, [2])]),
                     [_tf_swap(p, 2) for p in planes16]; le=false)
    @test _tiff_rgba(sep16)[3] == _tiff_rgba(cases["rgb8_none"])[3]
    # Floating-point predictor (Predictor 3), which UTIF ignores
    fr = Float32[(x + 2y + c) / 40 for y in 0:(h - 1) for x in 0:(w - 1) for c in 0:2]
    ft = _TF[339 => (3, [3, 3, 3]), 317 => (3, [3])]
    for le in (true, false)
        raw = _tf_float_bytes(fr)
        le || (raw = _tf_swap(raw, 4))
        fp = _tf_tiff(_tf_basic_tags(w, h, [32, 32, 32], 2, 8; extra=ft),
                      [Diff3D._zlib_deflate(_tf_float_predict(raw, w, h, 3; le=le))]; le=le)
        @test _tiff_rgba(fp)[3] == _tiff_rgba(cases["rgbf32"])[3]
    end
    # Deflate strips are inflated completely. UTIF._inflateRaw sizes its output
    # to 8x the input and doubles it at most once per block (H.H.W,
    # utif.module.js:1581), so three.js zero-fills the end of a strip that
    # inflates to more than 16x its size; this strip inflates 391 x 3 zero
    # bytes from a few dozen.
    flat = zeros(UInt8, 3w * h)
    z = Diff3D._zlib_deflate(flat)
    @test 16 * (length(z) - 6) < length(flat)
    _, _, rz = _tiff_rgba(_tf_tiff(_tf_basic_tags(w, h, [8, 8, 8], 2, 8), [z]))
    @test rz == repeat(UInt8[0, 0, 0, 255], w * h)
    # A tag of a type UTIF cannot read (SBYTE) makes it throw; it is ignored.
    sb = _tf_tiff(vcat(_TF[254 => (6, [0])], _tf_basic_tags(w, h, [8, 8, 8], 2, 1)), [rgb])
    @test _tiff_rgba(sb)[3] == _tiff_rgba(cases["rgb8_none"])[3]
end

@testset "TIFF JPEG strips use Diff3D's JPEG decoder" begin
    jc = Dict(_tf_jpeg_cases())
    # With JPEGTables: the joined stream (tables without EOI, strip without SOI,
    # utif.module.js:705-725) decoded by Diff3D's libjpeg-turbo decoder.
    w, h, rgba = _tiff_rgba(jc["jpeg_ycbcr_tables"])
    @test (w, h) == (23, 17)
    tables = base64decode(_TF_JPEG_TABLES)
    s1, s2 = base64decode.(_TF_JPEG_STRIPS)
    j1 = Diff3D._jpeg_decode_rgb8(vcat(tables[1:(end - 2)], s1[3:end]))
    j2 = Diff3D._jpeg_decode_rgb8(vcat(tables[1:(end - 2)], s2[3:end]))
    expect = vcat([vcat(j1[y, x, :], 0xff) for y in 1:16 for x in 1:23]...,
                  [vcat(j2[1, x, :], 0xff) for x in 1:23]...)
    @test rgba == expect
    # UTIF's own (pdf.js) decoder replicates subsampled chroma instead of
    # interpolating it: on the middle row (UTIF values below) the two differ by
    # at most 14, and over the image by 3.66 on average (Node measurement);
    # the RGB sums are 139005 (UTIF) and 138854.
    utif_mid = [206, 157, 101, 199, 150, 94, 219, 120, 123, 212, 113, 116, 222, 89, 144, 214, 81, 136, 197,
                76, 143, 194, 73, 140, 157, 81, 128, 155, 79, 126, 118, 96, 109, 116, 94, 107, 81, 116, 78,
                81, 116, 78, 56, 131, 49, 55, 130, 48, 51, 130, 41, 51, 130, 41, 71, 117, 42, 69, 115, 40,
                94, 91, 72, 91, 88, 69, 107, 72, 104]
    mid = [Int(rgba[4 * (8 * 23 + x) + c]) for x in 0:22 for c in 1:3]
    @test maximum(abs.(mid .- utif_mid)) == 14
    @test sum(Int(rgba[4i + c]) for i in 0:(w * h - 1) for c in 1:3) == 138854
    # 1x1-sampled progressive JPEG, no tables: within 2 of UTIF everywhere
    # (Node measurement); middle row of UTIF's output below.
    w, h, rgba = _tiff_rgba(jc["jpeg_prog_rgb"])
    prog = Diff3D._jpeg_decode_rgb8(base64decode(_TF_JPEG_PROG))
    @test rgba == vcat([vcat(prog[y, x, :], 0xff) for y in 1:12 for x in 1:16]...)
    utif_mid = [142, 64, 51, 169, 63, 63, 195, 63, 76, 207, 64, 82, 217, 64, 92, 224, 63, 104, 215, 64, 115,
                198, 65, 120, 176, 65, 134, 156, 64, 141, 127, 64, 153, 101, 65, 163, 81, 65, 174, 68, 63,
                183, 64, 63, 193, 63, 65, 202]
    mid = [Int(rgba[4 * (6 * 16 + x) + c]) for x in 0:15 for c in 1:3]
    @test maximum(abs.(mid .- utif_mid)) <= 2
end

function _tf_decode_allocations(bytes)
    Diff3D._tiff_decode_rgba8(bytes)
    return @allocated Diff3D._tiff_decode_rgba8(bytes)
end

@testset "TIFF decoding allocates per image, not per pixel" begin
    # Bound: the RGBA8 output, the decoded sample buffer (times 5 for Deflate,
    # whose inflater returns a vector per strip), the 4096-entry LZW table and
    # 64 KiB of fixed overhead. One heap object per pixel (>= 16 bytes) would
    # exceed it by more than 2x at 256x256.
    for n in (64, 256)
        rgb = _tf_image(n, n, 3)
        st = _tf_strips(rgb, 3n, n, 16)
        pst = _tf_strips(_tf_predict(rgb, n, n, 3, 1), 3n, n, 16)
        raw = 3n^2
        for (name, bytes, decoded) in
            (("none", _tf_tiff(_tf_basic_tags(n, n, [8, 8, 8], 2, 1; rps=16), st), raw),
             ("packbits", _tf_tiff(_tf_basic_tags(n, n, [8, 8, 8], 2, 32773; rps=16), _tf_packbits.(st)), raw),
             ("lzw", _tf_tiff(_tf_basic_tags(n, n, [8, 8, 8], 2, 5; rps=16, extra=_TF[317 => (3, [2])]),
                              _tf_lzw.(pst)), raw + 4096 * 18),
             ("deflate", _tf_tiff(_tf_basic_tags(n, n, [8, 8, 8], 2, 8; rps=16), Diff3D._zlib_deflate.(st)), 5raw),
             ("bilevel", _tf_tiff(_tf_basic_tags(n, n, [1], 0, 1), [_tf_pack_bits(_tf_bilevel(n, n))]), n^2 ÷ 8))
            @test (name, n, _tf_decode_allocations(bytes) <= 4n^2 + decoded + 65536) == (name, n, true)
        end
    end
end

# Replace bytes [p, p + length(v)) of a copy of `b`.
function _tf_patch(b, p, v)
    c = copy(b)
    c[p:(p + length(v) - 1)] = v
    return c
end

# Byte position (1-based) of the value field of `tag` in a little-endian file
# made by _tf_tiff, and of the entry itself.
function _tf_entry(b, tag)
    ifd = Int(b[5]) | Int(b[6]) << 8 | Int(b[7]) << 16 | Int(b[8]) << 24
    cnt = Int(b[ifd + 1]) | Int(b[ifd + 2]) << 8
    for i in 0:(cnt - 1)
        e = ifd + 2 + 12i + 1
        Int(b[e]) | Int(b[e + 1]) << 8 == tag && return e
    end
    error("tag $tag not found")
end
_tf_u32le(v) = UInt8[v & 0xff, (v >> 8) & 0xff, (v >> 16) & 0xff, (v >> 24) & 0xff]

# 9-bit MSB-first LZW codes.
function _tf_codes9(codes)
    bits = vcat([[(c >> (8 - k)) & 1 for k in 0:8] for c in codes]...)
    append!(bits, zeros(Int, (8 - length(bits) % 8) % 8))
    return UInt8[sum(bits[8i + k] << (8 - k) for k in 1:8) for i in 0:(length(bits) ÷ 8 - 1)]
end

@testset "TIFF hostile input raises ArgumentError" begin
    cases = Dict(_tf_cases())
    w, h = 23, 17
    base = cases["rgb8_lzw"]
    bad(b) = @test_throws ArgumentError _tiff_rgba(b)
    # truncated files and headers
    for n in (0, 4, 7, 9, 30, length(base) - 20)
        bad(base[1:n])
    end
    bad(_tf_patch(base, 1, b"XX"))                       # byte-order mark
    bad(_tf_patch(base, 3, UInt8[43, 0]))                # BigTIFF
    bad(_tf_patch(base, 5, _tf_u32le(10^6)))             # IFD offset outside the file
    # strip offsets and counts outside the file
    e = _tf_entry(base, 279)
    vp = Int(base[e + 8]) | Int(base[e + 9]) << 8 | Int(base[e + 10]) << 16
    bad(_tf_patch(base, vp + 1, _tf_u32le(10^7)))
    e = _tf_entry(base, 273)
    vp = Int(base[e + 8]) | Int(base[e + 9]) << 8 | Int(base[e + 10]) << 16
    bad(_tf_patch(base, vp + 1, _tf_u32le(2^31)))
    bad(_tf_patch(base, _tf_entry(base, 273) + 4, _tf_u32le(2^30)))   # value count past the file
    # fewer strips or tiles than the image needs
    rgb = _tf_image(w, h, 3)
    bad(_tf_tiff(_tf_basic_tags(w, h, [8, 8, 8], 2, 1; rps=5), _tf_strips(rgb, 3w, h, 5)[1:2]))
    tl = _tf_tiles(rgb, w, h, 3, 16, 16)
    tt = _TF[256 => (4, [w]), 257 => (4, [h]), 258 => (3, [8, 8, 8]), 259 => (3, [1]), 262 => (3, [2]),
             277 => (3, [3]), 322 => (3, [16]), 323 => (3, [16])]
    bad(_tf_tiff(tt, tl[1:3]; tiled=true))
    bad(_tf_tiff(vcat(tt[1:6], _TF[322 => (3, [0]), 323 => (3, [16])]), tl; tiled=true))
    bad(_tf_tiff(_tf_basic_tags(w, h, [8, 8, 8], 2, 1; rps=0), [rgb]))
    # absurd dimensions and decompression bombs
    for (ww, hh) in ((0, 5), (5, 0), (2^31, 2^31), (65535, 65535))
        bad(_tf_tiff(_tf_basic_tags(ww, hh, [8, 8, 8], 2, 8), [Diff3D._zlib_deflate(zeros(UInt8, 1000))]))
    end
    bad(_tf_tiff(_tf_basic_tags(4096, 4096, [8, 8, 8], 2, 1), [rgb]))
    # a 1 MiB Deflate bomb into a 4-pixel image keeps only what fits (UTIF
    # drops a strip that overflows its buffer, utif.module.js:165)
    bomb = Diff3D._zlib_deflate(zeros(UInt8, 1 << 20))
    @test _tiff_rgba(_tf_tiff(_tf_basic_tags(2, 2, [8, 8, 8], 2, 8), [bomb]))[3] == repeat(UInt8[0, 0, 0, 255], 4)
    # corrupt LZW: a code past the next table entry makes UTIF loop forever
    # (its table entry is undefined); a Clear followed by a non-literal
    bad(_tf_tiff(_tf_basic_tags(8, 1, [8], 1, 5), [_tf_codes9([256, 65, 300, 257])]))
    bad(_tf_tiff(_tf_basic_tags(8, 1, [8], 1, 5), [_tf_codes9([256, 300, 257])]))
    @test _tiff_rgba(_tf_tiff(_tf_basic_tags(2, 1, [8], 1, 5), [_tf_codes9([256, 65, 258, 257])]))[3] ==
          UInt8[65, 65, 65, 255, 65, 65, 65, 255]                            # KwKwK code
    # corrupt Deflate and CCITT data
    bad(_tf_tiff(_tf_basic_tags(w, h, [8, 8, 8], 2, 8), [UInt8[0x78, 0x9c, 0xff, 0xff, 0xff, 0, 0, 0, 0]]))
    bad(_tf_tiff(_tf_basic_tags(8, 2, [1], 0, 4), [UInt8[0x06, 0x00]]))     # VR3 past the width
    bad(_tf_tiff(_tf_basic_tags(8, 2, [1], 0, 2), [UInt8[0x40, 0x00]]))     # white 11 > width 8
    # unsupported variants three.js decodes to scrambled or no pixels, or throws on
    for (bps, intp, cmpr, extra) in (([8, 8, 8], 2, 6, _TF[]), ([8, 8, 8], 2, 34676, _TF[]),
                                     ([8, 8], 0, 32773, _TF[]), ([16, 16], 1, 1, _TF[]),
                                     ([8, 8, 8], 6, 1, _TF[530 => (3, [2, 2])]), ([8, 8, 8], 32803, 1, _TF[]),
                                     ([8, 8, 8], 4, 1, _TF[]), ([12], 1, 1, _TF[]), ([8], 3, 1, _TF[]),
                                     ([8, 8, 8], 2, 1, _TF[317 => (3, [3])]), ([8], 1, 3, _TF[]),
                                     ([8], 1, 7, _TF[]), ([8, 8, 8], 2, 1, _TF[284 => (3, [3])]))
        n = w * h * length(bps) * 2
        bad(_tf_tiff(_tf_basic_tags(w, h, bps, intp, cmpr; extra=extra), [zeros(UInt8, n)]))
    end
    bad(_tf_tiff(_tf_basic_tags(w, h, [32], 1, 1; extra=_TF[339 => (3, [3])]), [zeros(UInt8, 4w * h)]; le=false))
    # the IFD chain after the first IFD is not followed, so a loop is harmless
    ifd = Int(base[5]) | Int(base[6]) << 8
    cnt = Int(base[ifd + 1]) | Int(base[ifd + 2]) << 8
    looped = _tf_patch(base, ifd + 2 + 12cnt + 1, _tf_u32le(ifd))
    @test _tiff_rgba(looped)[3] == _tiff_rgba(base)[3]
    # fixed-seed mutation fuzz: only ArgumentError, bounded time
    seeds = [cases[k] for k in ("rgb8_lzw", "rgb8_deflate", "rgb8_packbits", "ccitt_g4", "ccitt_g3_2d",
                                "rgb8_tiles_lzw_pred", "pal4", "thunder", "ycbcr21", "rgbaf32_be")]
    push!(seeds, Dict(_tf_jpeg_cases())["jpeg_ycbcr_tables"])
    state = UInt32(0x2545f491)
    nextr() = (state ⊻= state << 13; state ⊻= state >> 17; state ⊻= state << 5; Int(state))
    failures = String[]
    t0 = time()
    for k in 1:1500
        b = copy(seeds[k % length(seeds) + 1])
        for _ in 1:(1 + nextr() % 4)
            p = nextr() % length(b) + 1
            r = nextr() % 4
            r == 0 ? (b[p] = UInt8(nextr() & 0xff)) : r == 1 ? (b[p] ⊻= UInt8(1 << (nextr() % 8))) :
            r == 2 ? (b[p] = 0xff) : (b = b[1:max(1, p - 1)])
        end
        try
            _tiff_rgba(b)
        catch err
            err isa ArgumentError || push!(failures, "case $k: $(typeof(err))")
        end
    end
    @test isempty(failures)
    @test time() - t0 < 120
end

# ============================== Cube textures ==============================
# Oracle: three.js r186 CubeTextureLoader (src/loaders/CubeTextureLoader.js)
# and HDRCubeTextureLoader (examples/jsm/loaders/HDRCubeTextureLoader.js) run
# under Node 26 on the files the generators below write, with
# FileLoader.load replaced by a file read and ImageLoader.load by a stub that
# returns the URL, both delivering the six faces in reverse order.

# RGBE pixel bytes (R, G, B, E per pixel, rows top first) from an LCG; the
# exponents cover 0 (three.js: m / 255 * 2^-128), the half-float subnormal
# range, ordinary values and values that exceed the half maximum 65504.
function _hc_pixels(w::Int, h::Int, seed::UInt32)
    exps = UInt8[0, 100, 110, 115, 120, 125, 127, 128, 129, 130, 133, 136, 140, 143, 144, 150]
    s = seed
    out = Vector{UInt8}(undef, 4w * h)
    for i in 0:(w * h - 1)
        for c in 1:3
            s = s * 0x0019660d + 0x3c6ef35f
            out[4i + c] = UInt8(s >> 24)
        end
        s = s * 0x0019660d + 0x3c6ef35f
        out[4i + 4] = exps[(s >> 28) + 1]
        # runs of equal pixels so the RLE encoder emits run packets
        if i % w >= 2 && (i ÷ w) % 3 == 0 && i % w < 9
            out[(4i + 1):(4i + 4)] = out[(4i - 3):4i]
        end
    end
    return out
end

# New-style RLE scanlines (rgbe.c RGBE_WritePixels_RLE): per row the header
# 2, 2, w >> 8, w & 255, then each component as runs (128 + n, value) of
# 3..127 equal bytes or literals (n, bytes...) of up to 128.
function _hc_rle(pix::Vector{UInt8}, w::Int, h::Int)
    out = UInt8[]
    for y in 0:(h - 1)
        append!(out, UInt8[2, 2, w >> 8, w & 0xff])
        for c in 1:4
            comp = [pix[4 * (y * w + x) + c] for x in 0:(w - 1)]
            x = 1
            while x <= w
                r = 1
                while x + r <= w && r < 127 && comp[x + r] == comp[x]
                    r += 1
                end
                if r >= 3
                    append!(out, UInt8[128 + r, comp[x]])
                    x += r
                else
                    lit = x
                    while lit <= w && lit - x < 128 &&
                          !(lit + 2 <= w && comp[lit] == comp[lit + 1] == comp[lit + 2])
                        lit += 1
                    end
                    lit == x && (lit = x + 1)
                    push!(out, UInt8(lit - x))
                    append!(out, comp[x:(lit - 1)])
                    x = lit
                end
            end
        end
    end
    return out
end

function _hc_file(w::Int, h::Int, seed::UInt32; rle::Bool=true, resolution="-Y $h +X $w")
    pix = _hc_pixels(w, h, seed)
    head = Vector{UInt8}("#?RADIANCE\n# Diff3D test face\nFORMAT=32-bit_rle_rgbe\nEXPOSURE=1.0\n\n$resolution\n")
    return vcat(head, rle ? _hc_rle(pix, w, h) : pix)
end

# Six faces written to a temporary directory; returns their paths.
function _hc_faces(w::Int; rle::Bool=true, base::UInt32=0x00c0ffee)
    dir = mktempdir()
    return map(1:6) do i
        path = joinpath(dir, "face$i.hdr")
        write(path, _hc_file(w, w, base + UInt32(i); rle=rle))
        path
    end
end

# The RGBA data of a face as three.js stores it: half-float bits with alpha
# toHalfFloat(1) = 0x3c00, or Float32 with alpha 1 (HDRLoader.js:372-385).
function _hc_three_bytes(data::Array{Float64,3}, half::Bool)
    h, w, _ = size(data)
    io = IOBuffer()
    for y in 1:h, x in 1:w
        for c in 1:3
            half ? write(io, reinterpret(UInt16, Float16(data[y, x, c]))) : write(io, Float32(data[y, x, c]))
        end
        half ? write(io, 0x3c00) : write(io, 1.0f0)
    end
    return take!(io)
end

# SHA-256 of texture.images[i].image.data for the faces _hc_faces(8) and
# _hc_faces(4; rle=false) (first face) write, from Node.
const _HC_THREE_SHA256 = Dict(
    ("rle8", :half) => ["73b9a2034de258c915d77e41fdb3395b8f5ebd634de526f5f92ac1515852a048",
                        "7bfd058ad09093dddbb4a8562085dffb8d338b98beebac6f2b231b11bf3b0d41",
                        "a5978761179c51c4fa1ca2967b43a43bf12a402cdb9632cf308284e3410f5bd0",
                        "ea106ce7df20ca6062ddf523acf33d4b4f49b06273f6ef85b619d5ecaf8f4065",
                        "0c365f3364d76362cc22424c6dc4368a9fbab5d3a15a94e2d2f1fe6d7e3838bd",
                        "b3cf984f7beb22d202c7d762c797de6f051059f1b536cc8afea77c37503a4688"],
    ("rle8", :float) => ["5e2c743128a49806e0fed26adf6a0a5321ceee8b833f05a3cae906b94100609f",
                         "fa85ded50a8346b2a9591de67a18e0be5197bd419d407b6e1d1da35e58e228e9",
                         "e76d3c89c9feebf74c74945e69a2608635c3ad8114d23944bad8c5816ad0a31c",
                         "10864ecd37894fef7e63d49f891acacc4a7c89afa766a15b82c108090bc8deb1",
                         "66b2efb8fa687991fb05700e522cbda1f70b952b3d13ffd2430af5a68c1447c7",
                         "9c739e9bb9f43a70838793709b7ade199068b2ec076a20e923e466b9e00e7b36"],
    ("flat4", :half) => ["9cf21723f4ab4117077c745857d654edb1aa6f2d836237efb27ebe9e63ea4cb4"],
    ("flat4", :float) => ["c4d8dd9d20de880b565bd18eb1ce974ad7ab7b458d565701a51a8470c8329e9b"])

@testset "load_hdr_cube_texture matches three.js HDRCubeTextureLoader" begin
    for (label, paths) in (("rle8", _hc_faces(8)), ("flat4", _hc_faces(4; rle=false)))
        for type in (:half, :float)
            ct = Diff3D.load_hdr_cube_texture(paths; type=type)
            @test ct isa CubeTexture
            for (i, sha) in enumerate(_HC_THREE_SHA256[(label, type)])
                @test bytes2hex(sha256(_hc_three_bytes(ct.faces[i].data, type === :half))) == sha
            end
            face = ct.faces[1]
            # HDRCubeTextureLoader.js:70-90: LinearSRGBColorSpace, LinearFilter
            # for both filters, generateMipmaps = false (Node: 1006, 1006, false)
            @test face.colorspace == :linear && face.min_filter == :linear && face.mag_filter == :linear
            @test isempty(face.mipmaps) && size(face.data, 3) == 3
        end
    end
    # Node spot values, first two pixels of face 1: half bits 14661 16572 14597
    # 15360 | 54 59 32 15360 (toHalfFloat truncates: 0.6588235 -> 0x3945);
    # Float32 0.658823549747467, 2.3686275482177734, 0.6274510025978088 |
    # 3.2761518014012836e-6, ...
    paths = _hc_faces(8)
    h = Diff3D.load_hdr_cube_texture(paths).faces[1].data
    @test reinterpret.(UInt16, Float16.([h[1, 1, 1], h[1, 1, 2], h[1, 1, 3], h[1, 2, 1], h[1, 2, 2], h[1, 2, 3]])) ==
          UInt16[14661, 16572, 14597, 54, 59, 32]
    f = Diff3D.load_hdr_cube_texture(paths; type=:float).faces[1].data
    @test f[1, 1, :] == [0.658823549747467, 2.3686275482177734, 0.6274510025978088]
    @test f[1, 2, 1] == 3.2761518014012836e-6
    # Pixel 16 of face 1 has exponent 0: m / 255 * 2^-128 as Float32
    # (HDRLoader.js:368, not black as in rgbe.c), zero at half precision.
    @test f[2, 8, :] == Float64.(Float32.([0x55, 0x5d, 0xc9] .* (2.0^-128 / 255)))
    @test h[2, 8, :] == zeros(3)
    # Pixel 15 has exponent 150: three.js clamps to 65504 before toHalfFloat
    @test h[2, 7, :] == fill(65504.0, 3)
    @test f[2, 7, 1] == Float64(Float32(0x89 * 2.0^22 / 255))
    # 256/255 of load_rgbe (rgbe.c scale) where the exponent is not 0
    r = Diff3D.load_rgbe(paths[1])
    @test all(isapprox.(f[r .> 0], 256 / 255 .* r[r .> 0]; rtol=1e-7))
    # resolution lines three.js does not read are honoured as load_rgbe does
    dir = mktempdir()
    flipped = [joinpath(dir, "f$i.hdr") for i in 1:6]
    for (i, p) in enumerate(flipped)
        write(p, _hc_file(8, 8, 0x00c0ffee + UInt32(i); resolution="+Y 8 -X 8"))
    end
    @test Diff3D.load_hdr_cube_texture(flipped).faces[1].data == reverse(h; dims=(1, 2))
end

@testset "load_cube_texture matches three.js CubeTextureLoader" begin
    dir = mktempdir()
    paths = [joinpath(dir, "face$i.png") for i in 1:6]
    imgs = [reshape(Float64[(i + x + 2y + c) % 5 / 4 for y in 1:4 for x in 1:4 for c in 1:3], 3, 4, 4) for i in 1:6]
    for i in 1:6
        save_png(paths[i], permutedims(imgs[i], (3, 2, 1)))
    end
    ct = Diff3D.load_cube_texture(paths)
    # Node: images[i] is urls[i] although the faces arrive in reverse order
    # (CubeTextureLoader.js:72 `texture.images[ i ] = image`); colorSpace "srgb"
    # (CubeTextureLoader.js:63).
    for i in 1:6
        @test ct.faces[i].data == Diff3D.load_png(paths[i])
        @test ct.faces[i].colorspace == :srgb
    end
    @test Diff3D.load_cube_texture(paths; colorspace=:linear, filter=:nearest).faces[2].filter == :nearest
    # JPEG faces decode with Diff3D's JPEG decoder
    jpeg = base64decode(_TF_JPEG_PROG)
    jdir = mktempdir()
    jpaths = [joinpath(jdir, "f$i.jpg") for i in 1:6]
    foreach(p -> write(p, jpeg), jpaths)
    @test_throws ArgumentError Diff3D.load_cube_texture(jpaths)   # 16x12 faces are not square
end

@testset "Cube texture loaders reject malformed input with ArgumentError" begin
    paths = _hc_faces(8)
    @test_throws ArgumentError Diff3D.load_hdr_cube_texture(paths[1:5])
    @test_throws ArgumentError Diff3D.load_hdr_cube_texture(paths; type=:byte)   # HDRLoader.js:404 throws too
    dir = mktempdir()
    odd = copy(paths)
    odd[3] = joinpath(dir, "small.hdr"); write(odd[3], _hc_file(4, 4, 0x00000003; rle=false))
    @test_throws ArgumentError Diff3D.load_hdr_cube_texture(odd)                 # faces of two sizes
    odd[3] = joinpath(dir, "wide.hdr"); write(odd[3], _hc_file(16, 8, 0x00000003))
    @test_throws ArgumentError Diff3D.load_hdr_cube_texture(odd)                 # non-square face
    good = _hc_file(8, 8, 0x00c0ffee)
    head = length(good) - length(_hc_rle(_hc_pixels(8, 8, 0x00c0ffee), 8, 8))
    bad = joinpath(dir, "bad.hdr")
    for b in (good[1:(head + 10)], good[1:(end - 1)], vcat(b"#!", good[3:end]),
              replace(good, UInt8('3') => UInt8('4')), vcat(good[1:head], fill(0x02, 4), good[(head + 5):end]),
              Vector{UInt8}("#?RADIANCE\nFORMAT=32-bit_rle_rgbe\n\n-Y 100000 +X 100000\n"),
              Vector{UInt8}("#?RADIANCE\n\n-Y 8 +X 8\n"), Vector{UInt8}("#?RADIANCE\nFORMAT=32-bit_rle_rgbe\n"),
              Vector{UInt8}("#?RADIANCE\nFORMAT=32-bit_rle_xyze\n\n-Y 8 +X 8\n"))
        write(bad, b)
        odd[3] = bad
        @test_throws ArgumentError Diff3D.load_hdr_cube_texture(odd)
    end
    # fixed-seed mutation fuzz of one face
    state = UInt32(0x6d2b79f5)
    nextr() = (state ⊻= state << 13; state ⊻= state >> 17; state ⊻= state << 5; Int(state))
    failures = String[]
    for k in 1:600
        b = copy(good)
        for _ in 1:(1 + nextr() % 3)
            p = nextr() % length(b) + 1
            r = nextr() % 3
            r == 0 ? (b[p] = UInt8(nextr() & 0xff)) : r == 1 ? (b[p] ⊻= UInt8(1 << (nextr() % 8))) :
            (b = b[1:max(1, p - 1)])
        end
        try
            Diff3D._as_argument_error(() -> Diff3D._hdr_cube_face(b, true), "face")
        catch err
            err isa ArgumentError || push!(failures, "case $k: $(typeof(err))")
        end
    end
    @test isempty(failures)
    # LDR faces: not PNG/JPEG, corrupt PNG, wrong count, non-square
    ldir = mktempdir()
    lp = [joinpath(ldir, "f$i.png") for i in 1:6]
    foreach(p -> save_png(p, fill(0.5, 4, 4, 3)), lp)
    @test_throws ArgumentError Diff3D.load_cube_texture(lp[1:3])
    write(lp[4], good)
    @test_throws ArgumentError Diff3D.load_cube_texture(lp)
    save_png(lp[4], fill(0.5, 4, 4, 3))
    png = read(lp[4])
    write(lp[4], png[1:(end - 20)])
    @test_throws ArgumentError Diff3D.load_cube_texture(lp)
    save_png(lp[4], fill(0.5, 4, 5, 3))
    @test_throws ArgumentError Diff3D.load_cube_texture(lp)
end

# ============================== Ultra HDR ==============================
# Oracle: three.js r186 examples/jsm/loaders/UltraHDRLoader.js `parse` run in
# headless Chromium (chrome-headless-shell 1243, for its DOMParser, which
# Node lacks) on the files the generators below build. createImageBitmap and
# the 2D canvas were stubbed to return the SDR pixels Diff3D decodes and the
# gain map pixels Diff3D decodes and resamples, so the comparison covers the
# marker scan, the MPF and XMP parsing and the gain-map math. The same runs
# without stubs (Chromium's own JPEG decoding and canvas scaling) gave the
# same bytes for every case that completed. The JPEGs below were written by
# ImageMagick 7 (`magick -size WxH xc: -fx ... -strip -quality 90|92`):
# "sdr" 32x24 4:2:0 colour, "gm_small" 8x6 grey, "gm_full" 32x24 grey,
# "gm_rgb" 16x12 4:4:4 colour.
const _UH_JPEG = Dict(
    "sdr" => "/9j/4AAQSkZJRgABAQAAAQABAAD/2wBDAAMCAgMCAgMDAwMEAwMEBQgFBQQEBQoHBwYIDAoMDAsKCwsNDhIQDQ4RDgsLEBYQERMUFRUVDA8XGBYUGBIUFRT/2wBDAQMEBAUEBQkFBQkUDQsNFBQUFBQUFBQUFBQUFBQUFBQUFBQUFBQUFBQUFBQUFBQUFBQUFBQUFBQUFBQUFBQUFBT/wAARCAAYACADASIAAhEBAxEB/8QAGQAAAwADAAAAAAAAAAAAAAAAAAYIBQcJ/8QAJRAAAQIGAQMFAAAAAAAAAAAAAgEDAAQFBgcRIQgScRMxMkFR/8QAFwEAAwEAAAAAAAAAAAAAAAAABQYHCP/EACMRAAEDBAIBBQAAAAAAAAAAAAQBAgUAAwYhBxESCBMUMVH/2gAMAwEAAhEDEQA/AKttWt0iv2yKGrakQRK3ULhqWuSYfKWbQtqvskIlJzZO2fKCw86QoKa5WH/H+ZpO8Z9tp9wT7lROViJ45h0hBX3Gj9q2h/MIUnifsgxrlVmtJU/UDB1RtmdV9poxQV3wkbADLdQslhGXXCBB45WLooOMKVcVC9UGwIiD8iQOp7CbsmUwUq2qa38UjQWMHjZAYgxzdp+1SoXMAA8N+LJIjbjk63St1L4cmaOT6yzaoib12p5ifMaTNXtu4BU+9BE/vzBBDHx/cUyI8b6IuqUB5QjI8kYPJdPai10RxBnwabRmmZl3WhROVjO3Hc9Kv81bUgNS4gggsPAgjEOItN6dSz6iY0eMGstETxTX1X//2Q==",
    "gm_small" => "/9j/4AAQSkZJRgABAQAAAQABAAD/2wBDAAMCAgICAgMCAgIDAwMDBAYEBAQEBAgGBgUGCQgKCgkICQkKDA8MCgsOCwkJDRENDg8QEBEQCgwSExIQEw8QEBD/wAALCAAGAAgBAREA/8QAFAABAAAAAAAAAAAAAAAAAAAAA//EAB8QAAEDBAMBAAAAAAAAAAAAAAMBAgQFBhITBwgRFP/aAAgBAQAAPwBODINE67dfLi5jHBDNl2/Tx/ABwNg3zjlHHi7W5jVQocwlJi9Ha0fj67xF/9k=",
    "gm_full" => "/9j/4AAQSkZJRgABAQAAAQABAAD/2wBDAAMCAgICAgMCAgIDAwMDBAYEBAQEBAgGBgUGCQgKCgkICQkKDA8MCgsOCwkJDRENDg8QEBEQCgwSExIQEw8QEBD/wAALCAAYACABAREA/8QAGwAAAgEFAAAAAAAAAAAAAAAAAwUJAgQGBwj/xAAgEAABAwUBAQEBAAAAAAAAAAABAgMFAAQGBxIRCCFR/9oACAEBAAA/ANl6++mYTVFqiwv320KaHJ6P8q8zn6xx/ZlkuOsrhtSnAU/hrlXPvlyc2leLkLFhxaXD0PAapwP5YndX3iJC+t3EJbIUfQawDfuFZpPSr7sEl8oUo+ce0o0ngOeQswy9MouA2Fgnv2pRtE5zhEFEstTi2AtKQD35RN553g05EPMwi7cuFBA4IpVonWuHZVFsvziGStSQT35Tbc+qcGxqIduIdtgLSkkcgVGTvDZ+a4vKvMQrj4QlRA4Joekdo5tk8szbzTj5bUoA9k1//9k=",
    "gm_rgb" => "/9j/4AAQSkZJRgABAQAAAQABAAD/2wBDAAMCAgICAgMCAgIDAwMDBAYEBAQEBAgGBgUGCQgKCgkICQkKDA8MCgsOCwkJDRENDg8QEBEQCgwSExIQEw8QEBD/2wBDAQMDAwQDBAgEBAgQCwkLEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBD/wAARCAAMABADAREAAhEBAxEB/8QAFAABAAAAAAAAAAAAAAAAAAAACP/EABwQAAEDBQAAAAAAAAAAAAAAAAYAJFEIIzNC0f/EABkBAAIDAQAAAAAAAAAAAAAAAAYIAwUHCf/EAB4RAAEEAQUAAAAAAAAAAAAAAAAEBQYiAgMHMlFh/9oADAMBAAIRAxEAPwA2g9PONjGqgRuPpSxDcDjYQgPTzjYxqixG4+jSRDcDjYQoMEj1tnEcWRI9bPs5PRB6WVsIUHCR62ziOIrR6+fY0kQellbH/9k=",
)

# A JPEG marker segment: FF marker, big-endian length (payload + 2), payload.
_uh_seg(marker::UInt8, payload::AbstractVector{UInt8}) =
    vcat(UInt8[0xff, marker, (length(payload) + 2) >> 8, (length(payload) + 2) & 0xff], payload)
_uh_xmp(xml::AbstractString) = _uh_seg(0xe1, vcat(b"http://ns.adobe.com/xap/1.0/\0", Vector{UInt8}(xml)))
_uh_iso(data::AbstractVector{UInt8}) = _uh_seg(0xe2, vcat(b"urn:iso:std:iso:ts:21496:-1\0", data))
# Segments inserted after the SOI marker of a JPEG.
_uh_insert(jpeg::AbstractVector{UInt8}, segs) = vcat(jpeg[1:2], segs..., jpeg[3:end])

_uh_u32(v, le) = le ? UInt8[v & 0xff, (v >> 8) & 0xff, (v >> 16) & 0xff, (v >> 24) & 0xff] :
                      UInt8[(v >> 24) & 0xff, (v >> 16) & 0xff, (v >> 8) & 0xff, v & 0xff]
_uh_u16(v, le) = le ? UInt8[v & 0xff, v >> 8] : UInt8[v >> 8, v & 0xff]

# The MPF APP2 segment of CIPA DC-007: "MPF\0", a TIFF header, an MP index
# IFD with MPFVersion, NumberOfImages and MPEntry (two 16-byte entries:
# attribute, size, offset relative to the TIFF header, two dependent-image
# numbers).
function _uh_mpf(psize, gsize, grel; le::Bool=true)
    p = UInt8[]
    append!(p, b"MPF\0")
    append!(p, le ? UInt8[0x49, 0x49, 0x2a, 0x00] : UInt8[0x4d, 0x4d, 0x00, 0x2a])
    append!(p, _uh_u32(8, le))
    append!(p, _uh_u16(3, le))
    append!(p, _uh_u16(0xb000, le), _uh_u16(7, le), _uh_u32(4, le), b"0100")
    append!(p, _uh_u16(0xb001, le), _uh_u16(4, le), _uh_u32(1, le), _uh_u32(2, le))
    append!(p, _uh_u16(0xb002, le), _uh_u16(7, le), _uh_u32(32, le), _uh_u32(50, le))
    append!(p, _uh_u32(0, le))
    append!(p, _uh_u32(0x030000, le), _uh_u32(psize, le), _uh_u32(0, le), _uh_u16(0, le), _uh_u16(0, le))
    append!(p, _uh_u32(0, le), _uh_u32(gsize, le), _uh_u32(grel, le), _uh_u16(0, le), _uh_u16(0, le))
    return _uh_seg(0xe2, p)
end

const _UH_PRIMARY_XMP = """<?xpacket begin="" id="W5M0MpCehiHzreSzNTczkc9d"?><x:xmpmeta xmlns:x="adobe:ns:meta/"><rdf:RDF xmlns:rdf="http://www.w3.org/1999/02/22-rdf-syntax-ns#"><rdf:Description xmlns:Container="http://ns.google.com/photos/1.0/container/" xmlns:Item="http://ns.google.com/photos/1.0/container/item/" xmlns:hdrgm="http://ns.adobe.com/hdr-gain-map/1.0/" hdrgm:Version="1.0"><Container:Directory><rdf:Seq><rdf:li rdf:parseType="Resource"><Container:Item Item:Semantic="Primary" Item:Mime="image/jpeg"/></rdf:li><rdf:li rdf:parseType="Resource"><Container:Item Item:Semantic="GainMap" Item:Mime="image/jpeg"/></rdf:li></rdf:Seq></Container:Directory></rdf:Description></rdf:RDF></x:xmpmeta><?xpacket end="w"?>"""

# A gain map XMP packet with the given hdrgm attributes (name => value).
_uh_gain_xmp(attrs) =
    """<?xpacket begin="" id="W5M0MpCehiHzreSzNTczkc9d"?>\n<x:xmpmeta xmlns:x="adobe:ns:meta/" x:xmptk="Diff3D">\n <rdf:RDF xmlns:rdf="http://www.w3.org/1999/02/22-rdf-syntax-ns#">\n  <rdf:Description rdf:about="" xmlns:hdrgm="http://ns.adobe.com/hdr-gain-map/1.0/" """ *
    join(["hdrgm:$k=\"$v\"" for (k, v) in attrs], "\n   ") * "/>\n </rdf:RDF>\n</x:xmpmeta>\n<?xpacket end=\"w\"?>"

# ISO 21496-1 gain map metadata: versions 0/0, flags, headrooms and
# per-channel (min, max, gamma, offset SDR, offset HDR) as fractions; with
# `common` one denominator for all.
function _uh_iso_data(; flags::UInt8=0x00, common=nothing, base=(0, 1), alt=(3, 1),
                      channels=[((0, 1), (2, 1), (1, 1), (1, 64), (1, 64))])
    d = UInt8[0, 0, 0, 0, flags]
    s32(v) = _uh_u32(reinterpret(UInt32, Int32(v)), false)
    u32(v) = _uh_u32(UInt32(v), false)
    if common !== nothing
        append!(d, u32(common), u32(base[1]), u32(alt[1]))
        for (mn, mx, g, os, oh) in channels
            append!(d, s32(mn[1]), s32(mx[1]), u32(g[1]), s32(os[1]), s32(oh[1]))
        end
    else
        append!(d, u32(base[1]), u32(base[2]), u32(alt[1]), u32(alt[2]))
        for (mn, mx, g, os, oh) in channels
            append!(d, s32(mn[1]), u32(mn[2]), s32(mx[1]), u32(mx[2]), u32(g[1]), u32(g[2]),
                    s32(os[1]), u32(os[2]), s32(oh[1]), u32(oh[2]))
        end
    end
    return d
end

# An Ultra HDR file: the SDR JPEG with `primary_segs` (the MPF segment is
# added after them) followed by the gain map JPEG with `gain_segs`.
function _uh_file(sdr::Vector{UInt8}, gain::Vector{UInt8}; primary_segs=[_uh_xmp(_UH_PRIMARY_XMP)],
                  gain_segs=[], le::Bool=true)
    g = _uh_insert(gain, gain_segs)
    mpf_len = length(_uh_mpf(0, 0, 0))
    head = 2 + sum(length, primary_segs; init=0)      # 0-based position of the MPF marker
    psize = length(sdr) + sum(length, primary_segs; init=0) + mpf_len
    mpf = _uh_mpf(psize, length(g), psize - (head + 8); le=le)
    return vcat(_uh_insert(sdr, vcat(primary_segs, [mpf])), g)
end

# Ultra HDR test cases: name => (file bytes, type).
_uh_jpeg(name) = base64decode(_UH_JPEG[name])

const _UH_XMP_A = ["Version" => "1.0", "GainMapMin" => "0", "GainMapMax" => "2.5", "Gamma" => "1",
                   "OffsetSDR" => "0.015625", "OffsetHDR" => "0.015625", "HDRCapacityMin" => "0",
                   "HDRCapacityMax" => "2.5"]
const _UH_XMP_B = ["Version" => "1.0", "GainMapMin" => "-0.5", "GainMapMax" => "3.25", "Gamma" => "2.2",
                   "HDRCapacityMin" => "0.5", "HDRCapacityMax" => "3"]
const _UH_ISO_MULTI = [((-1, 2), (5, 2), (3, 2), (1, 64), (1, 128)),
                       ((0, 1), (7, 4), (1, 1), (1, 32), (0, 1)),
                       ((1, 4), (3, 1), (5, 7), (0, 1), (1, 16))]

function _uh_cases()
    sdr, small, full, rgb = _uh_jpeg("sdr"), _uh_jpeg("gm_small"), _uh_jpeg("gm_full"), _uh_jpeg("gm_rgb")
    xmp(attrs) = [_uh_xmp(_uh_gain_xmp(attrs))]
    iso(; kw...) = [_uh_iso(_uh_iso_data(; kw...))]
    exif = _uh_seg(0xe1, vcat(b"Exif\0\0", b"MM\0*\0\0\0\b\0\0\0\0\0\0"))
    return [
        "xmp_small_half" => (_uh_file(sdr, small; gain_segs=xmp(_UH_XMP_A)), :half),
        "xmp_small_float" => (_uh_file(sdr, small; gain_segs=xmp(_UH_XMP_A)), :float),
        "xmp_gamma_full_be" => (_uh_file(sdr, full; gain_segs=xmp(_UH_XMP_B), le=false), :half),
        "xmp_defaults" => (_uh_file(sdr, full; gain_segs=xmp(["Version" => "1.0"])), :float),
        "xmp_numbers" => (_uh_file(sdr, small; gain_segs=xmp(["Version" => "2.0", "GainMapMax" => " 2.5e0abc",
                                                              "OffsetSDR" => " .0625 ", "Gamma" => "",
                                                              "HDRCapacityMax" => "2.5px", "OffsetHDR" => "-0.03125"])), :float),
        "iso_only" => (_uh_file(sdr, small; gain_segs=iso(; base=(1, 1), alt=(8, 1), channels=[_UH_ISO_MULTI[1]])), :half),
        "xmp_gray_rgb_resample" => (_uh_file(sdr, rgb; gain_segs=xmp(_UH_XMP_B)), :float),
        "xmp_then_iso" => (_uh_file(sdr, small; gain_segs=vcat(xmp(_UH_XMP_B), iso(; base=(1, 1), alt=(8, 1),
                                                                                  channels=[_UH_ISO_MULTI[3]]))), :half),
        "exif_primary" => (_uh_file(sdr, small; primary_segs=[exif, _uh_xmp(_UH_PRIMARY_XMP)], gain_segs=xmp(_UH_XMP_A)), :half),
        "base_hdr" => (_uh_file(sdr, small; gain_segs=xmp(vcat(_UH_XMP_A, ["BaseRenditionIsHDR" => "True"]))), :half),
    ]
end

# SHA-256 of `texData.data` (RGBA, half bits or Float32) from three.js.
const _UH_THREE_SHA256 = Dict(
    "xmp_small_half" => "6c4bd83ae93c89169128d94d079f37a07dd04423dcfcb90a05acdd49bfb254ed",
    "xmp_small_float" => "c39b95b1c07b8d8fab9defaea62354e9fdd6c823fbcc2d396eab0364c5af084b",
    "xmp_gamma_full_be" => "e8659ed6974caef64947816a301108baee33fd47a5a9b4609a98e7e7b8262001",
    "xmp_defaults" => "3e568f71e208ec20cea9b6acda66773c63b96260f4bd176514ce635e9e0e7317",
    "xmp_numbers" => "e0ca2dab066f1520f1ba76fa8b6ef06ce68bfd075a3239f447352e518bde9c4c",
    "xmp_gray_rgb_resample" => "0591811705e8b877e4eb3a1f370b1dbd7dd5f8d8aa117247aa7612f412439d64",
    "xmp_then_iso" => "bc532d248740875b959c65d83217fb456956aeb2fd5b28527e03ffbb4ab50272")

function _uh_write(bytes)
    path = joinpath(mktempdir(), "image.jpg")
    write(path, bytes)
    return path
end

@testset "load_ultrahdr matches three.js UltraHDRLoader" begin
    cases = Dict(_uh_cases())
    for (name, sha) in _UH_THREE_SHA256
        bytes, type = cases[name]
        img = Diff3D.load_ultrahdr(_uh_write(bytes); type=type)
        @test size(img) == (24, 32, 3)
        @test (name, bytes2hex(sha256(_hc_three_bytes(img, type === :half)))) == (name, sha)
    end
    # The formula of UltraHDRLoader.js:682-736 written out for pixels of
    # xmp_gamma_full_be (gamma 2.2, GainMapMin -0.5, GainMapMax 3.25,
    # HDRCapacityMin 0.5, HDRCapacityMax 3, no offsets; gain map at full size).
    sdr = Diff3D._jpeg_decode_rgb8(_uh_jpeg("sdr"))
    gm = Diff3D._jpeg_decode_rgb8(_uh_jpeg("gm_full"))
    w = min(max((log2(1.8^(3 * 0.5)) - 0.5) / (3 - 0.5), 0.0), 1.0)
    img = Diff3D.load_ultrahdr(_uh_write(cases["xmp_gamma_full_be"][1]); type=:float)
    for (y, x, c) in ((1, 1, 1), (12, 17, 2), (24, 32, 3))
        lb = -0.5 + 3.75 * (gm[y, x, c] * 0.00392156862745098)^(1 / 2.2)
        v = sdr[y, x, c] * 2.0^(lb * w)
        lin = v < 10.31475 ? v * 0.000303527 : v < 1024 ? (floor(v) * 0.003717127 + 0.0521327014)^2.4 :
              (v * 0.003717127 + 0.0521327014)^2.4
        @test img[y, x, c] == Float64(Float32(min(lin, 65504)))
    end
    # The texture three.js builds: linear, clamp-to-edge, LinearFilter
    # magnification, LinearMipMapLinearFilter minification (UltraHDRLoader.js:482-497)
    path = _uh_write(cases["xmp_small_half"][1])
    tex = Diff3D.UltraHDRLoader(path)
    @test tex.colorspace == :linear && tex.wrap_s == :clamp && tex.wrap_t == :clamp
    @test tex.min_filter == :linear_mipmap_linear && tex.mag_filter == :linear
    @test tex.data == Diff3D.load_ultrahdr(path)
    @test Diff3D.UltraHDRLoader(path; type=:float).data == Diff3D.load_ultrahdr(path; type=:float)
    # JavaScript number parsing of XMP attributes (values from Node 26)
    @test Diff3D._js_parse_float.(["  1.5e3xyz", ".5", "5e", "1.e2", "+.5e-1q", "  7", "0x10"]) ==
          [1500, 0.5, 5, 100, 0.05, 7, 0]
    @test all(isnan, Diff3D._js_parse_float.(["e5", ".", ""])) && Diff3D._js_parse_float("-Infinityx") == -Inf
    @test Diff3D._js_number.(["0x10", " 1. ", "", "-.5e1", "0b101", " \t3e2\n", "+7"]) == [16, 1, 0, -5, 5, 300, 7]
    @test all(isnan, Diff3D._js_number.(["1e", ".", "-0x10", "1_0"])) && Diff3D._js_number("Infinity") == Inf
end

@testset "Ultra HDR gain map resampling follows Chromium's canvas" begin
    # Chromium's drawImage of gm_small (8x6) onto a 13x7 canvas, red channel
    # in row order (getImageData, chrome-headless-shell 1243)
    chrome = [0, 12, 32, 50, 68, 87, 107, 124, 144, 164, 184, 202, 216, 13, 25, 45, 63, 82, 103, 122, 138, 160,
              178, 192, 214, 231, 28, 38, 56, 78, 98, 117, 135, 151, 173, 193, 210, 230, 244, 42, 53, 72, 92, 113,
              133, 151, 167, 186, 206, 227, 173, 129, 54, 67, 89, 106, 125, 147, 166, 182, 200, 220, 241, 115, 16,
              70, 82, 103, 121, 140, 159, 178, 196, 217, 221, 208, 110, 34, 83, 95, 117, 137, 157, 175, 193, 209,
              231, 169, 21, 28, 46]
    small = Diff3D._jpeg_decode_rgb8(_uh_jpeg("gm_small"))
    r = Diff3D._uhdr_resample(small, 7, 13)
    @test vec(permutedims(Int.(r[:, :, 1]))) == chrome
    @test Diff3D._uhdr_resample(small, 6, 8) === small
end

@testset "Ultra HDR differences from three.js are deliberate" begin
    cases = Dict(_uh_cases())
    # three.js r186 never matches its ISO 21496-1 namespace test
    # (UltraHDRLoader.js:216-222 compares from the length field), so an
    # ISO-only file has no version and both throw (Chromium: "Not a valid
    # UltraHDR image"); an ISO block after the XMP is ignored (xmp_then_iso
    # decodes with _UH_XMP_B, three.js hash above).
    @test_throws ArgumentError Diff3D.load_ultrahdr(_uh_write(cases["iso_only"][1]))
    # An Exif APP1 makes three.js throw "TypeError: Cannot read properties of
    # undefined (reading 'getAttribute')" (it is parsed as XMP); it is ignored.
    @test Diff3D.load_ultrahdr(_uh_write(cases["exif_primary"][1])) ==
          Diff3D.load_ultrahdr(_uh_write(cases["xmp_small_half"][1]))
    # BaseRenditionIsHDR="True": three.js applies the SDR formula anyway (its
    # output hashes as xmp_small_half's); not implemented, so rejected.
    @test_throws ArgumentError Diff3D.load_ultrahdr(_uh_write(cases["base_hdr"][1]))
end

@testset "Ultra HDR hostile input raises ArgumentError" begin
    sdr, small, full = _uh_jpeg("sdr"), _uh_jpeg("gm_small"), _uh_jpeg("gm_full")
    xmp(a) = [_uh_xmp(_uh_gain_xmp(a))]
    good = _uh_file(sdr, small; gain_segs=xmp(_UH_XMP_A))
    @test Diff3D._decode_ultrahdr(good, true) isa Array{Float64,3}
    bad(b) = @test_throws ArgumentError Diff3D._decode_ultrahdr(b, true)
    @test_throws ArgumentError Diff3D.load_ultrahdr(_uh_write(good); type=:byte)
    bad(sdr)                                                   # plain JPEG: no metadata
    bad(UInt8[])
    bad(good[1:20])                                            # APP1 runs past the end
    bad(good[1:(length(good) - 200)])                          # gain map past the end (MPF)
    bad(_uh_file(sdr, small))                                  # no gain map metadata
    bad(vcat(sdr, _uh_insert(small, xmp(_UH_XMP_A))))          # no MPF
    for attrs in (["GainMapMax" => "2"],                       # no Version
                  ["Version" => ""], ["Version" => "1.0", "Gamma" => "0"], ["Version" => "1.0", "Gamma" => "-1"],
                  ["Version" => "1.0", "GainMapMax" => "abc"], ["Version" => "1.0", "OffsetSDR" => "x"],
                  ["Version" => "1.0", "HDRCapacityMin" => "Infinity"],
                  ["Version" => "1.0", "HDRCapacityMin" => "0", "HDRCapacityMax" => "0"])
        bad(_uh_file(sdr, small; gain_segs=xmp(attrs)))
    end
    for xml in ("<x:xmpmeta><rdf:RDF><rdf:Description hdrgm:Version='1.0'></rdf:RDF></x:xmpmeta>",
                "<a><rdf:Description hdrgm:Version=1.0/></a>", "<a b='&bogus;'/>", "no xml here",
                "<a><b/></a><c/>", "<x:xmpmeta><other hdrgm:Version='1.0'/></x:xmpmeta>",
                "<r><rdf:Description hdrgm:Version='1.0'><hdrgm:GainMapMax>2</hdrgm:GainMapMax></rdf:Description></r>")
        bad(_uh_file(sdr, small; gain_segs=[_uh_xmp(xml)]))
    end
    # a gain map that is not a decodable JPEG
    bad(_uh_file(sdr, UInt8[0xff, 0xd8, 0xff, 0xd9]; gain_segs=xmp(_UH_XMP_A)))
    # SDR 32x24 with a 30x24 gain map: aspect mismatch (UltraHDRLoader.js:631)
    g30 = copy(full)
    sof = findfirst(i -> g30[i] == 0xff && g30[i + 1] == 0xc0, 1:(length(g30) - 1))
    g30[sof + 7] = 0x00; g30[sof + 8] = 30                    # SOF0 width 32 -> 30
    @test size(Diff3D._jpeg_decode_rgb8(g30)) == (24, 30, 3)
    bad(_uh_file(sdr, g30; gain_segs=xmp(_UH_XMP_A)))
    # MPF sizes and offsets outside the file (entries at 60/64 and 76/80 of
    # the segment after its marker, UltraHDRLoader.js:273-289)
    mpf = 2 + length(_uh_xmp(_UH_PRIMARY_XMP))                # 0-based MPF marker position
    bad(_tf_patch(good, mpf + 2 + 76 + 1, _tf_u32le(10^6)))
    bad(_tf_patch(good, mpf + 2 + 80 + 1, _tf_u32le(10^6)))
    bad(_tf_patch(good, mpf + 2 + 60 + 1, _tf_u32le(10^6)))
    # fixed-seed mutation fuzz
    state = UInt32(0x1b873593)
    nextr() = (state ⊻= state << 13; state ⊻= state >> 17; state ⊻= state << 5; Int(state))
    failures = String[]
    for k in 1:800
        b = copy(good)
        for _ in 1:(1 + nextr() % 4)
            p = nextr() % length(b) + 1
            r = nextr() % 4
            r == 0 ? (b[p] = UInt8(nextr() & 0xff)) : r == 1 ? (b[p] ⊻= UInt8(1 << (nextr() % 8))) :
            r == 2 ? (b[p] = 0xff) : (b = b[1:max(1, p - 1)])
        end
        try
            Diff3D._decode_ultrahdr(b, k % 2 == 0)
        catch err
            err isa ArgumentError || push!(failures, "case $k: $(typeof(err))")
        end
    end
    @test isempty(failures)
end
