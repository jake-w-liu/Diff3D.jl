using Test, Diff3D, Base64, SHA

# Image-format loaders ported from three.js r186: TIFF (TIFFLoader.js over
# UTIF, examples/jsm/libs/utif.module.js), cube textures
# (CubeTextureLoader.js, HDRCubeTextureLoader.js), Ultra HDR
# (UltraHDRLoader.js) and the meshopt decoders
# (examples/jsm/libs/meshopt_decoder.module.js, GLTFLoader.js
# GLTFMeshoptCompression) and KTX 1 (KTXLoader.js).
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

@testset "TIFF honors low-bit-first strips" begin
    w, h, rps = 19, 11, 4
    bilevel = _tf_bilevel(w, h)
    rowlen = cld(w, 8)
    raw = _tf_strips(_tf_pack_bits(bilevel), rowlen, h, rps)
    pack_rows(strip) = vcat(_tf_packbits.(_tf_strips(strip, rowlen, length(strip) ÷ rowlen, 1))...)
    fill_lsb = _TF[266 => (3, [2])]
    mktempdir() do dir
        path = joinpath(dir, "low-bit-first.tif")
        for (compression, encode) in ((1, identity), (5, _tf_lzw), (8, Diff3D._zlib_deflate),
                                      (32946, Diff3D._zlib_deflate), (32773, pack_rows))
            chunks = [bitreverse.(encode(strip)) for strip in raw]
            tags = _tf_basic_tags(w, h, [1], 0, compression; rps=rps, extra=fill_lsb)
            write(path, _tf_tiff(tags, chunks))
            img = Diff3D.load_tiff(path)
            @test img[:, :, 1] == 1 .- bilevel
            @test all(==(1.0), img[:, :, 4])
        end

        for (_, compression, t4, rows, payloads) in _TF_CCITT
            tags = _tf_basic_tags(61, 19, [1], 0, compression; rps=rows, extra=fill_lsb)
            t4 === nothing || push!(tags, 292 => (4, [t4]))
            write(path, _tf_tiff(tags, [bitreverse.(base64decode(data)) for data in payloads]))
            @test Diff3D.load_tiff(path)[:, :, 1] == 1 .- _tf_bilevel(61, 19)
        end

        # ThunderScan code 11xxxxxx stores a literal four-bit sample.
        samples = [(x + 3y) % 16 for y in 0:2, x in 0:15]
        thunder = [UInt8(0xc0 | samples[y, x]) for y in axes(samples, 1) for x in axes(samples, 2)]
        tags = _tf_basic_tags(16, 3, [4], 0, 32809; extra=fill_lsb)
        write(path, _tf_tiff(tags, [bitreverse.(thunder)]))
        @test Diff3D.load_tiff(path)[:, :, 1] == (15 .- samples) ./ 15

        # JPEG strip bytes retain the JPEG bit order regardless of FillOrder.
        jpeg = [base64decode(_TF_JPEG_PROG)]
        tags = _tf_basic_tags(16, 12, [8, 8, 8], 2, 7)
        write(path, _tf_tiff(tags, jpeg))
        expected = Diff3D.load_tiff(path)
        append!(tags, fill_lsb)
        write(path, _tf_tiff(tags, jpeg))
        @test Diff3D.load_tiff(path) == expected

        tags = _tf_basic_tags(w, h, [1], 0, 1; rps=rps, extra=_TF[266 => (3, [3])])
        write(path, _tf_tiff(tags, raw))
        @test_throws "TIFF FillOrder 3 is invalid" Diff3D.load_tiff(path)
    end
end

@testset "TIFF ThunderScan scanline and strip boundaries" begin
    w, h, rps = 17, 5, 2
    samples = [(x + 3y) % 16 for y in 0:(h - 1), x in 0:(w - 1)]
    samples[:, 1] .= 0
    samples[:, 2] .= 15
    # Each row starts with one repeat of the reset predictor and a -1 delta.
    row_codes = [UInt8[0x01, 0x7a, (0xc0 .| samples[y, 3:end])...] for y in 1:h]
    strips = [vcat(row_codes[y:min(y + rps - 1, h)]...) for y in 1:rps:h]

    tile_w, tile_h = 16, 16
    tiles = [0xc0 .| chunk for chunk in
             _tf_tiles(UInt8[samples[y, x] for y in 1:h for x in 1:w], w, h, 1, tile_w, tile_h)]
    mktempdir() do dir
        path = joinpath(dir, "thunder.tif")
        for fill_order in (1, 2)
            encode(chunks) = fill_order == 2 ? [bitreverse.(chunk) for chunk in chunks] : chunks
            fill_tag = _TF[266 => (3, [fill_order])]
            tags = _tf_basic_tags(w, h, [4], 0, 32809; rps=rps, extra=fill_tag)
            write(path, _tf_tiff(tags, encode(strips)))
            @test Diff3D.load_tiff(path)[:, :, 1] == (15 .- samples) ./ 15

            tiles_tags = vcat(tags, _TF[322 => (4, [tile_w]), 323 => (4, [tile_h])])
            write(path, _tf_tiff(tiles_tags, encode(tiles); tiled=true))
            @test Diff3D.load_tiff(path)[:, :, 1] == (15 .- samples) ./ 15

            # The first strip's oversized repeat cannot contaminate the next
            # strip even when it is accepted for compatibility with UTIF.
            tags = _tf_basic_tags(w, 2, [4], 0, 32809; rps=1, extra=fill_tag)
            write(path, _tf_tiff(tags, encode([UInt8[0xc1, 0x3f], UInt8[0xc2, w - 1]])))
            @test Diff3D.load_tiff(path)[:, :, 1] == [fill(14 / 15, 1, w); fill(13 / 15, 1, w)]
        end
    end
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

# Reviewer additions. UTIF guesses the byte order of 32-bit RGB floats: it
# reads the words little-endian and byte-swaps all of them when one is
# negative (utif.module.js:1348-1350), and reads greyscale floats
# little-endian (:1325); TIFF 6.0 (section 2, "Byte Order") puts every
# multi-byte sample in the file's byte order, which load_tiff follows.
@testset "TIFF 32-bit floats are read in the file's byte order (reviewer)" begin
    w, h = 23, 17
    fr = Float32[(x + 2y + c) / 40 for y in 0:(h - 1) for x in 0:(w - 1) for c in 0:2]
    ft = _TF[339 => (3, [3, 3, 3])]
    le = _tiff_rgba(_tf_tiff(_tf_basic_tags(w, h, [32, 32, 32], 2, 1; extra=ft), [_tf_float_bytes(fr)]))[3]
    # a negative sample in a little-endian file is clamped to 0 (UTIF swaps every word)
    fneg = copy(fr); fneg[5] = -0.25f0
    neg = _tiff_rgba(_tf_tiff(_tf_basic_tags(w, h, [32, 32, 32], 2, 32773; extra=ft), [_tf_packbits(_tf_float_bytes(fneg))]))[3]
    @test neg[6] == 0x00 && neg[[1:5; 7:end]] == le[[1:5; 7:end]]
    @test bytes2hex(sha256(neg)) != "9bc352cbd975b0e48b84b743dadde12070f313fce9d45b7cdff40fcaac576a46"   # UTIF's output
    # big-endian dyadic values: no word reads as negative little-endian, so UTIF does not swap
    fd = Float32[((x + y + c) % 4) / 4 for y in 0:(h - 1) for x in 0:(w - 1) for c in 0:2]
    dle = _tiff_rgba(_tf_tiff(_tf_basic_tags(w, h, [32, 32, 32], 2, 1; extra=ft), [_tf_float_bytes(fd)]))[3]
    dbe = _tiff_rgba(_tf_tiff(_tf_basic_tags(w, h, [32, 32, 32], 2, 1; extra=ft), [_tf_swap(_tf_float_bytes(fd), 4)]; le=false))[3]
    @test dbe == dle
    @test dle[1:4] == UInt8[0, 137, 188, 255]        # sRGB(0), sRGB(0.25) = 0.537, sRGB(0.5) = 0.735, times 255
    # big-endian greyscale floats (UTIF reads them little-endian)
    fg = Float32[(x - y) / 20 for y in 0:(h - 1) for x in 0:(w - 1)]
    gt = _TF[339 => (3, [3])]
    gle = _tiff_rgba(_tf_tiff(_tf_basic_tags(w, h, [32], 1, 1; extra=gt), [_tf_float_bytes(fg)]))[3]
    gbe = _tiff_rgba(_tf_tiff(_tf_basic_tags(w, h, [32], 1, 1; extra=gt), [_tf_swap(_tf_float_bytes(fg), 4)]; le=false))[3]
    @test gbe == gle
    @test bytes2hex(sha256(gle)) == "07a6dca18cf8896bb86bb717c2c623abfee1f8bee1893c31cdb22e80b5e15e32"   # UTIF, LE file
end

@testset "TIFF decode size is bounded by the file size (reviewer)" begin
    # A 1-bit image of n×n pixels takes 36 n^2 bytes of output; a few file
    # bytes must not claim one beyond the documented ratio + 2^20 pixels.
    for (n, cmpr, strip) in ((4000, 32773, UInt8[0x81, 0xff]), (4000, 4, UInt8[0x80]), (11500, 32773, UInt8[0x81, 0xff]))
        bytes = _tf_tiff(_tf_basic_tags(n, n, [1], 1, cmpr), [strip])
        @test length(bytes) < 200
        @test_throws "implausibly large" _tiff_rgba(bytes)
    end
    # 1000x1000 1-bit (125000 packed bytes) fits in the 2^20-pixel slack
    small = _tf_tiff(_tf_basic_tags(1000, 1000, [1], 1, 32773), [UInt8[0x81, 0xff]])
    w, h, rgba = _tiff_rgba(small)
    @test (w, h) == (1000, 1000) && rgba[1:4] == UInt8[255, 255, 255, 255]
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
    # 32-bit integer RGB, which UTIF reads as floats (utif.module.js:1347)
    bad(_tf_tiff(_tf_basic_tags(w, h, [32, 32, 32], 2, 1), [zeros(UInt8, 12w * h)]))
    # the IFD chain after the first IFD is not followed, so a loop is harmless
    ifd = Int(base[5]) | Int(base[6]) << 8
    cnt = Int(base[ifd + 1]) | Int(base[ifd + 2]) << 8
    looped = _tf_patch(base, ifd + 2 + 12cnt + 1, _tf_u32le(ifd))
    @test _tiff_rgba(looped)[3] == _tiff_rgba(base)[3]
    # fixed-seed mutation fuzz: only ArgumentError
    seeds = [cases[k] for k in ("rgb8_lzw", "rgb8_deflate", "rgb8_packbits", "ccitt_g4", "ccitt_g3_2d",
                                "rgb8_tiles_lzw_pred", "pal4", "thunder", "ycbcr21", "rgbaf32_be")]
    push!(seeds, Dict(_tf_jpeg_cases())["jpeg_ycbcr_tables"])
    state = UInt32(0x2545f491)
    nextr() = (state ⊻= state << 13; state ⊻= state >> 17; state ⊻= state << 5; Int(state))
    failures = String[]
    for k in 1:150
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
    for k in 1:60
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
    @test Diff3D._uhdr_js_parse_float.(["  1.5e3xyz", ".5", "5e", "1.e2", "+.5e-1q", "  7", "0x10"]) ==
          [1500, 0.5, 5, 100, 0.05, 7, 0]
    @test all(isnan, Diff3D._uhdr_js_parse_float.(["e5", ".", ""])) && Diff3D._uhdr_js_parse_float("-Infinityx") == -Inf
    @test Diff3D._uhdr_js_number.(["0x10", " 1. ", "", "-.5e1", "0b101", " \t3e2\n", "+7"]) == [16, 1, 0, -5, 5, 300, 7]
    @test all(isnan, Diff3D._uhdr_js_number.(["1e", ".", "-0x10", "1_0"])) && Diff3D._uhdr_js_number("Infinity") == Inf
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

# Reviewer: Chromium's drawImage (chrome-headless-shell 1243, 2D canvas with
# willReadFrequently and colorSpace "srgb", as UltraHDRLoader.js:641-668) of
# LCG noise images, SHA-256 of the RGB samples in row order.
function _uh_lcg_image(w, h)
    seed = UInt32(w * 7919 + h)
    img = zeros(UInt8, h, w, 3)
    for i in 0:(w * h * 4 - 1)
        i & 3 == 3 && continue
        seed = seed * UInt32(1103515245) + UInt32(12345)
        img[(i >> 2) ÷ w + 1, (i >> 2) % w + 1, (i & 3) + 1] = UInt8(seed >> 24)
    end
    return img
end
@testset "Ultra HDR gain map resampling matches Chromium on aspect-preserving sizes (reviewer)" begin
    for (w, h, W, H, sha) in ((256, 192, 100, 75, "63554c7ade55e8c0e2cf359b1494f92b920d207719ae6156013236e108acec8e"),
                              (300, 200, 1203, 802, "44c1c661e427b7114617c8d8cf9f40139cefcf0df83a98df8e8a949d5035e209"),
                              (64, 48, 192, 144, "9d3839a59cee20ae553062ffd9d076494a97ca5749b0335e4495548a14bc4f7d"))
        r = Diff3D._uhdr_resample(_uh_lcg_image(w, h), H, W)
        @test bytes2hex(sha256(vec(permutedims(r, (3, 2, 1))))) == sha
    end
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
    for k in 1:80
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

# ============================== meshopt ==============================
# Oracle: the meshoptimizer 1.1 WebAssembly decoder three.js r186 ships in
# examples/jsm/libs/meshopt_decoder.module.js (SIMD build, which Node 26
# selects), run under Node 26 on the streams the generators below write.
# three.js vendors no encoder, so the generators follow the format of
# meshoptimizer src/vertexcodec.cpp and src/indexcodec.cpp; the vertex
# generator picks control modes and bit widths at random among the valid
# ones. Hashes are SHA-256 of the decoded bytes (decodeVertexBuffer /
# decodeIndexBuffer / decodeIndexSequence `target`). The glTF scene was also
# loaded with three.js GLTFLoader + MeshoptDecoder (Node 26, with a stub
# ProgressEvent global, which Node lacks).

# Stream generators written from the meshoptimizer 1.1 format
# (vertexcodec.cpp encodeVertexBlock/encodeBytes, indexcodec.cpp
# meshopt_encodeIndexBuffer/meshopt_encodeIndexSequence). The vertex encoder
# picks the control mode and group bit width of every byte at random among
# the valid ones, so all decoder paths are reached.

mutable struct _MoRng
    s::UInt32
end
_mo_rand!(r::_MoRng) = (s = r.s; s ⊻= s << 13; s ⊻= s >> 17; s ⊻= s << 5; r.s = s; Int(s))
_mo_bytes!(r::_MoRng, n) = UInt8[_mo_rand!(r) & 0xff for _ in 1:n]

_mo_zz8(d::UInt8) = (d << 1) ⊻ (0x00 - (d >> 7))
_mo_zz16(d::UInt16) = (d << 1) ⊻ (0x0000 - (d >> 15))

function _mo_enc_group!(out, g::AbstractVector{UInt8}, bits::Int)
    bits == 0 && return out
    bits == 8 && return append!(out, g)
    sentinel = UInt8((1 << bits) - 1)
    per = 8 ÷ bits
    for i in 0:per:15
        byte = 0x00
        for k in 0:(per - 1)
            byte = (byte << bits) | min(g[i + k + 1], sentinel)
        end
        bits == 1 && (byte = bitreverse(byte))
        push!(out, byte)
    end
    for v in g
        v >= sentinel && push!(out, v)
    end
    return out
end

# vdata: count * vs bytes. channels: v1 channel byte per 4-byte group
# (0 bytes, 1 shorts, 2 | rot << 4 xor). noise: random bytes in the padding
# lanes of the last group of each block (the decoder ignores them).
function _mo_enc_vertex(vdata::Vector{UInt8}, vs::Int, version::Int, rng::_MoRng;
                        channels=zeros(UInt8, vs ÷ 4), base=nothing, noise::Bool=false)
    count = length(vdata) ÷ vs
    base = base === nothing ? (count > 0 ? vdata[1:vs] : zeros(UInt8, vs)) : base
    out = UInt8[0xa0 | version]
    last = copy(base)
    bs = min((8192 ÷ vs) & ~15, 256)
    bitsv = version == 0 ? (0, 2, 4, 8) : (0, 1, 2, 4, 8)
    off = 0
    while off < count
        bc = min(bs, count - off)
        vca = (bc + 15) & ~15
        cpos = length(out)
        version == 1 && append!(out, zeros(UInt8, vs ÷ 4))
        deltas = zeros(UInt8, vca, vs)
        for k in 0:4:(vs - 1)
            ch = version == 0 ? 0x00 : channels[k ÷ 4 + 1]
            for i in 0:(bc - 1)
                cur = vdata[(off + i) * vs + k + 1:(off + i) * vs + k + 4]
                prev = i == 0 ? last[k + 1:k + 4] : vdata[(off + i - 1) * vs + k + 1:(off + i - 1) * vs + k + 4]
                if ch & 3 == 0
                    deltas[i + 1, k + 1:k + 4] = _mo_zz8.(cur .- prev)
                elseif ch & 3 == 1
                    for h in (0, 2)
                        d = _mo_zz16((UInt16(cur[h + 1]) | UInt16(cur[h + 2]) << 8) -
                                     (UInt16(prev[h + 1]) | UInt16(prev[h + 2]) << 8))
                        deltas[i + 1, k + h + 1] = d % UInt8
                        deltas[i + 1, k + h + 2] = (d >> 8) % UInt8
                    end
                else
                    w(b) = UInt32(b[1]) | UInt32(b[2]) << 8 | UInt32(b[3]) << 16 | UInt32(b[4]) << 24
                    d = bitrotate(w(cur) ⊻ w(prev), Int(ch >> 4))
                    deltas[i + 1, k + 1:k + 4] = [(d >> (8j)) % UInt8 for j in 0:3]
                end
            end
        end
        for k in 0:(vs - 1)
            col = deltas[:, k + 1]
            noise && bc < vca && (col[bc + 1:vca] = _mo_bytes!(rng, vca - bc))
            allzero = all(iszero, col[1:bc])
            ctrl = 0
            if version == 1
                ctrl = allzero && _mo_rand!(rng) % 3 == 0 ? 2 : _mo_rand!(rng) % 4
                ctrl == 2 && !allzero && (ctrl = 3)
                out[cpos + k ÷ 4 + 1] |= UInt8(ctrl << (2 * (k % 4)))
            end
            if ctrl == 3
                append!(out, col[1:bc])
            elseif ctrl != 2
                groups = vca ÷ 16
                hpos = length(out)
                append!(out, zeros(UInt8, (groups + 3) ÷ 4))
                for g in 0:(groups - 1)
                    grp = col[16g + 1:16g + 16]
                    choices = [bk for bk in 0:3 if bitsv[ctrl + bk + 1] != 0 || all(iszero, grp)]
                    bk = choices[_mo_rand!(rng) % length(choices) + 1]
                    out[hpos + g ÷ 4 + 1] |= UInt8(bk << (2 * (g % 4)))
                    _mo_enc_group!(out, grp, bitsv[ctrl + bk + 1])
                end
            end
        end
        last = vdata[(off + bc - 1) * vs + 1:(off + bc) * vs]
        off += bc
    end
    tail = vs + (version == 0 ? 0 : vs ÷ 4)
    append!(out, zeros(UInt8, max(tail, version == 0 ? 32 : 24) - tail))
    append!(out, base)
    version == 1 && append!(out, channels)
    return out
end

function _mo_vbyte_enc!(out, v::UInt32)
    while true
        push!(out, UInt8(v & 0x7f) | (v > 0x7f ? 0x80 : 0x00))
        v >>= 7
        v == 0 && return out
    end
end
_mo_enc_index!(out, index::UInt32, last::UInt32) =
    (d = index - last; _mo_vbyte_enc!(out, (d << 1) ⊻ reinterpret(UInt32, reinterpret(Int32, d) >> 31)))

const _MO_CODEAUX = UInt8[0x00, 0x76, 0x87, 0x56, 0x67, 0x78, 0xa9, 0x86, 0x65, 0x89, 0x68, 0x98, 0x01, 0x69, 0x00, 0x00]

# meshopt_encodeIndexBuffer with the encoder version as a parameter.
function _mo_enc_index_buffer(indices::Vector{UInt32}, version::Int)
    edges = fill(0xffffffff, 16, 2)
    fifo = fill(0xffffffff, 16)
    eoff = 0; voff = 0; next = UInt32(0); last = UInt32(0)
    ntri = length(indices) ÷ 3
    code = UInt8[]; data = UInt8[]
    fecmax = version >= 1 ? 13 : 15
    rotations = (0, 1, 2, 0, 1)
    getv(v) = (for i in 0:15; fifo[((voff - 1 - i) & 15) + 1] == v && return i; end; -1)
    pushv!(v, cond=true) = (fifo[voff + 1] = v; voff = (voff + Int(cond)) & 15)
    pushe!(a, b) = (edges[eoff + 1, 1] = a; edges[eoff + 1, 2] = b; eoff = (eoff + 1) & 15)
    for t in 0:(ntri - 1)
        tri = indices[3t + 1:3t + 3]
        fer = -1
        for i in 0:15
            e = ((eoff - 1 - i) & 15) + 1
            e0, e1 = edges[e, 1], edges[e, 2]
            if e0 == tri[1] && e1 == tri[2]
                fer = i << 2; break
            elseif e0 == tri[2] && e1 == tri[3]
                fer = (i << 2) | 1; break
            elseif e0 == tri[3] && e1 == tri[1]
                fer = (i << 2) | 2; break
            end
        end
        if fer >= 0 && (fer >> 2) < 15
            r = fer & 3
            a, b, c = tri[rotations[r + 1] + 1], tri[rotations[r + 2] + 1], tri[rotations[r + 3] + 1]
            fe = fer >> 2
            fc = getv(c)
            fec = (fc >= 1 && fc < fecmax) ? fc : (c == next ? (next += 0x00000001; 0) : 15)
            if fec == 15 && version >= 1
                if c + 0x00000001 == last
                    fec = 13; last = c
                end
                if c == last + 0x00000001
                    fec = 14; last = c
                end
            end
            push!(code, UInt8((fe << 4) | fec))
            fec == 15 && (_mo_enc_index!(data, c, last); last = c)
            (fec == 0 || fec >= fecmax) && pushv!(c)
            pushe!(c, b); pushe!(a, c)
        else
            rot = tri[2] == next ? 1 : (tri[3] == next ? 2 : 0)
            a, b, c = tri[rotations[rot + 1] + 1], tri[rotations[rot + 2] + 1], tri[rotations[rot + 3] + 1]
            reset = false
            if a == 0 && b == 1 && c == 2 && next > 0 && version >= 1
                reset = true; next = UInt32(0); fill!(fifo, 0xffffffff)
            end
            fb = getv(b); fc = getv(c)
            fea = a == next ? (next += 0x00000001; 0) : 15
            feb = (fb >= 0 && fb < 14) ? fb + 1 : (b == next ? (next += 0x00000001; 0) : 15)
            fec = (fc >= 0 && fc < 14) ? fc + 1 : (c == next ? (next += 0x00000001; 0) : 15)
            codeaux = UInt8((feb << 4) | fec)
            ci = findfirst(==(codeaux), _MO_CODEAUX)
            ci = ci === nothing ? -1 : ci - 1
            if fea == 0 && ci >= 0 && ci < 14 && !reset
                push!(code, UInt8((15 << 4) | ci))
            else
                push!(code, UInt8((15 << 4) | 14 | fea)); push!(data, codeaux)
            end
            fea == 15 && (_mo_enc_index!(data, a, last); last = a)
            feb == 15 && (_mo_enc_index!(data, b, last); last = b)
            fec == 15 && (_mo_enc_index!(data, c, last); last = c)
            (fea == 0 || fea == 15) && pushv!(a)
            (feb == 0 || feb == 15) && pushv!(b)
            (fec == 0 || fec == 15) && pushv!(c)
            pushe!(b, a); pushe!(c, b); pushe!(a, c)
        end
    end
    return vcat(UInt8[0xe0 | version], code, data, _MO_CODEAUX)
end

function _mo_enc_index_sequence(indices::Vector{UInt32})
    out = UInt8[0xd1]
    last = UInt32[0, 0]; current = 0
    for index in indices
        cd = reinterpret(Int32, index - last[current + 1])
        current ⊻= Int(abs(Int64(cd)) >= 30)
        d = index - last[current + 1]
        v = (d << 1) ⊻ reinterpret(UInt32, reinterpret(Int32, d) >> 31)
        _mo_vbyte_enc!(out, (v << 1) | UInt32(current))
        last[current + 1] = index
    end
    return append!(out, zeros(UInt8, 4))
end

_mo_index_bytes(ix::Vector{UInt32}, isz::Int) =
    isz == 4 ? collect(reinterpret(UInt8, ix)) : collect(reinterpret(UInt8, UInt16.(ix .& 0xffff)))

# The index codec may rotate a triangle (a, b, c) -> (b, c, a) or (c, a, b).
function _mo_same_triangles(got::Vector{UInt8}, want::Vector{UInt8}, isz::Int)
    length(got) == length(want) || return false
    ix(b) = isz == 4 ? reinterpret(UInt32, b) : reinterpret(UInt16, b)
    g, w = ix(got), ix(want)
    for t in 0:3:(length(g) - 1)
        a = (g[t + 1], g[t + 2], g[t + 3])
        a in ((w[t + 1], w[t + 2], w[t + 3]), (w[t + 2], w[t + 3], w[t + 1]), (w[t + 3], w[t + 1], w[t + 2])) ||
            return false
    end
    return true
end

# Cases: (name, kind, count, size, filter, stream, roundtrip) where kind is
# :vertex, :index or :sequence and roundtrip the bytes the stream encodes
# (nothing for filtered cases).
function _mo_smooth(rng::_MoRng, count::Int, vs::Int, amp::Int)
    v = zeros(UInt8, count * vs)
    acc = _mo_bytes!(rng, vs)
    for i in 0:(count - 1), k in 1:vs
        acc[k] += UInt8(mod(_mo_rand!(rng) % (2amp + 1) - amp, 256))
        v[i * vs + k] = acc[k]
    end
    return v
end

function _mo_cases()
    rng = _MoRng(0x9e3779b9)
    cases = Any[]
    # vertex codec: sizes, counts across block boundaries, channels and data
    for (vs, count, version, chans, kind) in (
            (4, 0, 0, 0, :rand), (4, 1, 0, 0, :rand), (4, 17, 0, 0, :smooth), (8, 300, 0, 0, :smooth),
            (12, 257, 0, 0, :rand), (16, 1000, 0, 0, :smooth), (36, 230, 0, 0, :smooth), (256, 70, 0, 0, :smooth),
            (4, 0, 1, 0, :rand), (4, 1, 1, 0, :rand), (4, 600, 1, 0, :smooth), (8, 513, 1, 1, :smooth),
            (12, 255, 1, 2, :smooth), (16, 700, 1, 3, :mixed), (20, 129, 1, 3, :zero), (64, 300, 1, 3, :smooth),
            (256, 65, 1, 3, :mixed), (32, 16, 1, 3, :rand), (8, 1500, 1, 3, :smooth))
        data = kind === :rand ? _mo_bytes!(rng, count * vs) :
               kind === :zero ? repeat(_mo_bytes!(rng, vs), count) :
               kind === :mixed ? (v = _mo_smooth(rng, count, vs, 3); v[1:2:end] .= 0x00; v) :
               _mo_smooth(rng, count, vs, kind === :smooth ? 2 : 40)
        channels = UInt8[chans == 3 ? UInt8[0, 1, 2 | ((_mo_rand!(rng) % 16) << 4)][_mo_rand!(rng) % 3 + 1] :
                         chans == 2 ? UInt8(2 | (_mo_rand!(rng) % 16) << 4) : UInt8(chans) for _ in 1:(vs ÷ 4)]
        noise = count % 2 == 1
        s = _mo_enc_vertex(data, vs, version, rng; channels=channels, noise=noise)
        push!(cases, ("v$(version)_$(vs)x$(count)_$(kind)_c$(chans)", :vertex, count, vs, :none, s, data))
    end
    # arbitrary channel bytes (rotation bits, ignored bits 2-3) and a base vertex unlike the first
    data = _mo_smooth(rng, 100, 16, 5)
    s = _mo_enc_vertex(data, 16, 1, rng; channels=UInt8[0xf2, 0x0c, 0x5d, 0x72], base=_mo_bytes!(rng, 16), noise=true)
    push!(cases, ("v1_channel_bits", :vertex, 100, 16, :none, s, data))
    # filters on random element bytes and on chosen edge values
    for (filter, size) in ((:octahedral, 4), (:octahedral, 8), (:quaternion, 8), (:exponential, 4),
                           (:exponential, 12), (:color, 4), (:color, 8))
        for (kind, count) in ((:rand, 403), (:edge, 0))
            data = if kind === :rand
                _mo_bytes!(rng, count * size)
            elseif filter === :octahedral && size == 4
                UInt8[0, 0, 0, 5, 127, 0, 127, 1, 0x81, 0x81, 127, 0, 0, 0, 0x80, 9, 0x40, 0xc0, 0x3f, 0, 1, 0, 0, 0]
            elseif filter === :octahedral
                reinterpret(UInt8, Int16[0, 0, 0, 7, 32767, 0, 32767, 1, -32767, -32767, 32767, 2,
                                         0, 0, -32768, 3, 100, -200, -1, 4, 32767, 32767, 32767, -1]) |> collect
            elseif filter === :quaternion
                reinterpret(UInt8, Int16[0, 0, 0, 0, 32767, 32767, 32767, 3, -32768, 1, 2, -1, 5, 6, 7, 1022,
                                         100, 200, 300, 0x3ff1, 1, 1, 1, -32766, 0, 0, 0, 0x7ffe]) |> collect
            elseif filter === :exponential
                reinterpret(UInt8, UInt32[0x80000000, 0x80000001, 0x80ffffff, 0x00000000, 0x7f7fffff, 0x7f800000,
                                          0x81000001, 0xff000003, 0xe9800000, 0x16123456, 0x00ffffff,
                                          0x82000001]) |> collect
            elseif size == 4
                UInt8[0, 0, 0, 0, 255, 127, 127, 255, 0, 0x80, 0x80, 1, 200, 3, 0xfd, 0x7f, 17, 0, 0, 0x80, 255, 0x80, 0x7f, 64]
            else
                reinterpret(UInt8, UInt16[0, 0, 0, 0, 65535, 32767, 32767, 65535, 0, 0x8000, 0x8000, 1,
                                          40000, 300, 0xfed4, 0x7fff, 1, 0, 0, 0x8000, 65535, 0x8000, 0x7fff, 3]) |> collect
            end
            count = length(data) ÷ size
            s = _mo_enc_vertex(data, size, 1, rng; channels=zeros(UInt8, size ÷ 4))
            push!(cases, ("f_$(filter)_$(size)_$(kind)", :vertex, count, size, filter, s, nothing))
        end
    end
    # index buffers: a grid in strip order, a shuffled mesh with reuse, resets, large indices
    grid = UInt32[]
    for y in 0:9, x in 0:9
        i = UInt32(y * 11 + x)
        append!(grid, (i, i + 11, i + 1, i + 1, i + 11, i + 12))
    end
    shuffled = UInt32[]
    for _ in 1:400
        append!(shuffled, UInt32.((_mo_rand!(rng) % 60, _mo_rand!(rng) % 60, _mo_rand!(rng) % 60)))
    end
    resets = UInt32[0, 1, 2, 2, 1, 3, 0, 1, 2, 5, 6, 7, 0, 1, 2, 7, 6, 8, 9, 10, 11, 0, 1, 2]
    big = UInt32[]
    for _ in 1:150
        b = UInt32(_mo_rand!(rng)) & 0xfffffff0
        append!(big, (b, b + 0x00000001, b + 0x00000003, b + 0x00000003, b + 0x00000001, b + 0x00000005))
    end
    wrap = UInt32[0xffffffff, 0, 1, 1, 0, 0xfffffffe, 0x7fffffff, 0x80000000, 3]
    strip = UInt32[]
    for i in 0:200
        append!(strip, isodd(i) ? (UInt32(i), UInt32(i + 2), UInt32(i + 1)) : (UInt32(i), UInt32(i + 1), UInt32(i + 2)))
    end
    for (name, ix) in (("grid", grid), ("shuffled", shuffled), ("resets", resets), ("big", big),
                       ("wrap", wrap), ("strip", strip), ("empty", UInt32[]))
        for version in (0, 1), isz in (2, 4)
            s = _mo_enc_index_buffer(ix, version)
            push!(cases, ("ib$(version)_$(name)_$(isz)", :index, length(ix), isz, :none, s, _mo_index_bytes(ix, isz)))
        end
    end
    # index sequences: both baselines, large jumps, wraparound
    seqs = (("lines", UInt32[i ÷ 2 + i % 2 for i in 0:500]),
            ("jumps", UInt32[isodd(i) ? 100000 + i : i for i in 0:300]),
            ("random", UInt32[UInt32(_mo_rand!(rng)) for _ in 1:200]),
            ("wrap", UInt32[0xffffffff, 0, 0x80000000, 0x7fffffff, 1, 0xfffffff0]),
            ("empty", UInt32[]))
    for (name, ix) in seqs, isz in (2, 4)
        # deltas of 2^30 or more lose their top bit in the format (v << 1 | baseline)
        exact = isz == 2 || name in ("lines", "jumps", "empty")
        push!(cases, ("seq_$(name)_$(isz)", :sequence, length(ix), isz, :none, _mo_enc_index_sequence(ix),
                      exact ? _mo_index_bytes(ix, isz) : nothing))
    end
    return cases
end

# Fixed-seed mutations of the valid streams above, decoded by both decoders.
function _mo_mutations(cases, n::Int)
    rng = _MoRng(0x85ebca6b)
    out = Any[]
    for k in 1:n
        name, kind, count, size, filter, s, _ = cases[_mo_rand!(rng) % length(cases) + 1]
        b = copy(s)
        isempty(b) && continue
        for _ in 1:(1 + _mo_rand!(rng) % 3)
            isempty(b) && break
            p = _mo_rand!(rng) % length(b) + 1
            r = _mo_rand!(rng) % 6
            r == 0 ? (b[p] = UInt8(_mo_rand!(rng) & 0xff)) : r == 1 ? (b[p] ⊻= UInt8(1 << (_mo_rand!(rng) % 8))) :
            r == 2 ? (b[p] = 0xff) : r == 3 ? (b[p] = 0x00) : r == 4 ? (b = b[1:p - 1]) : insert!(b, p, UInt8(_mo_rand!(rng) & 0xff))
        end
        push!(out, ("m$(k)_$name", kind, count, size, filter, b, nothing))
    end
    return out
end

# A glTF scene whose vertex, index and animation data are meshopt-compressed:
# buffer 0 holds the streams, buffer 1 is the uri-less fallback buffer.
_mo_json(x::AbstractString) = "\"" * x * "\""
_mo_json(x::Bool) = x ? "true" : "false"
_mo_json(x::Integer) = string(x)
_mo_json(x::AbstractFloat) = string(Float64(x))
_mo_json(x::AbstractVector) = "[" * join(map(_mo_json, x), ",") * "]"
_mo_json(x::AbstractDict) = "{" * join([_mo_json(String(k)) * ":" * _mo_json(v) for (k, v) in sort!(collect(x); by=first)], ",") * "}"

function _mo_gltf_doc(; glb::Bool=false)
    rng = _MoRng(0x2545f491)
    n = 50
    bin = UInt8[]
    views = Any[]
    plain = 0                                    # running fallback offset
    function view!(stream, count, stride, mode, filter, ext; target_stride=nothing)
        while length(bin) % 4 != 0
            push!(bin, 0x00)
        end
        e = Dict{String,Any}("buffer" => 0, "byteOffset" => length(bin), "byteLength" => length(stream),
                             "byteStride" => stride, "count" => count, "mode" => mode)
        filter == "NONE" || (e["filter"] = filter)
        append!(bin, stream)
        v = Dict{String,Any}("buffer" => 1, "byteOffset" => plain, "byteLength" => count * stride,
                             "extensions" => Dict{String,Any}(ext => e))
        target_stride === nothing || (v["byteStride"] = target_stride)
        plain += count * stride
        push!(views, v)
        return length(views) - 1
    end
    w32(x::UInt32) = [(x >> (8j)) % UInt8 for j in 0:3]
    # POSITION: exponential filter, 10-bit fraction, v1 codec (KHR)
    pos = UInt8[]
    pvals = Float64[]
    for i in 0:(n - 1)
        for c in (cos(i * 0.4) * (1 + i / 10), sin(i * 0.4) * (1 + i / 10), i / 7 - 3)
            m = round(Int, c * 1024)
            push!(pvals, m / 1024)
            append!(pos, w32((UInt32(m & 0xffffff)) | (UInt32(0xf6) << 24)))
        end
    end
    vpos = view!(_mo_enc_vertex(pos, 12, 1, rng; channels=UInt8[2, 2 | (8 << 4), 1]), n, 12,
                 "ATTRIBUTES", "EXPONENTIAL", "KHR_meshopt_compression"; target_stride=12)
    # NORMAL: octahedral 8-bit, v0 codec (EXT)
    nrm = UInt8[]
    for i in 0:(n - 1)
        x = round(Int, 100 * cos(i * 0.9)); y = round(Int, (127 - abs(x)) * sin(i * 1.3))
        append!(nrm, (x % UInt8, y % UInt8, 0x7f, 0x00))
    end
    vnrm = view!(_mo_enc_vertex(nrm, 4, 0, rng), n, 4, "ATTRIBUTES", "OCTAHEDRAL", "EXT_meshopt_compression";
                 target_stride=4)
    # TEXCOORD_0: unsigned short, no filter (EXT)
    uv = collect(reinterpret(UInt8, UInt16[UInt16((i * 1301 + c * 17) % 65536) for i in 0:(n - 1) for c in 0:1]))
    vuv = view!(_mo_enc_vertex(uv, 4, 0, rng), n, 4, "ATTRIBUTES", "NONE", "EXT_meshopt_compression";
                target_stride=4)
    # COLOR_0: YCoCg colour filter, 8-bit (KHR)
    col = UInt8[]
    for i in 0:(n - 1)
        append!(col, (UInt8(60 + i), UInt8(i * 5 % 128), UInt8((200 - 3i) % 128), 0xff))
    end
    vcol = view!(_mo_enc_vertex(col, 4, 1, rng; channels=UInt8[0]), n, 4, "ATTRIBUTES", "COLOR",
                 "KHR_meshopt_compression"; target_stride=4)
    # indices: TRIANGLES (16-bit) and INDICES (32-bit)
    tris = UInt32[]
    for i in 0:(n - 3)
        append!(tris, isodd(i) ? (i, i + 2, i + 1) : (i, i + 1, i + 2))
    end
    vtri = view!(_mo_enc_index_buffer(tris, 1), length(tris), 2, "TRIANGLES", "NONE", "EXT_meshopt_compression")
    vseq = view!(_mo_enc_index_sequence(reverse(tris)), length(tris), 4, "INDICES", "NONE",
                 "KHR_meshopt_compression")
    # animation: times and quaternion-filtered rotations
    k = 6
    times = reduce(vcat, [w32(reinterpret(UInt32, Float32(t / 4))) for t in 0:(k - 1)])
    vtime = view!(_mo_enc_vertex(times, 4, 1, rng; channels=UInt8[2]), k, 4, "ATTRIBUTES", "NONE",
                  "EXT_meshopt_compression")
    quat = collect(reinterpret(UInt8, Int16[v for t in 0:(k - 1) for v in
                                            (Int16(t * 900 - 2000), Int16(1500 - t * 300), Int16(t * 100), Int16(((t % 4) | (1020 << 2)) % Int16))]))
    vquat = view!(_mo_enc_vertex(quat, 8, 1, rng; channels=UInt8[1, 1]), k, 8, "ATTRIBUTES", "QUATERNION",
                  "KHR_meshopt_compression")
    acc(view, ctype, count, type; normalized=false) =
        (a = Dict{String,Any}("bufferView" => view, "componentType" => ctype, "count" => count, "type" => type);
         normalized && (a["normalized"] = true); a)
    lo = [minimum(pvals[c:3:end]) for c in 1:3]
    hi = [maximum(pvals[c:3:end]) for c in 1:3]
    accessors = Any[
        merge(acc(vpos, 5126, n, "VEC3"), Dict{String,Any}("min" => lo, "max" => hi)),
        acc(vnrm, 5120, n, "VEC3"; normalized=true),
        acc(vuv, 5123, n, "VEC2"; normalized=true),
        acc(vcol, 5121, n, "VEC4"; normalized=true),
        acc(vtri, 5123, length(tris), "SCALAR"),
        acc(vseq, 5125, length(tris), "SCALAR"),
        merge(acc(vtime, 5126, k, "SCALAR"), Dict{String,Any}("min" => [0.0], "max" => [(k - 1) / 4])),
        acc(vquat, 5122, k, "VEC4"; normalized=true)]
    attrs = Dict{String,Any}("POSITION" => 0, "NORMAL" => 1, "TEXCOORD_0" => 2, "COLOR_0" => 3)
    exts = ["EXT_meshopt_compression", "KHR_meshopt_compression", "KHR_mesh_quantization"]
    fallback = Dict{String,Any}("byteLength" => plain, "extensions" => Dict{String,Any}(
        "EXT_meshopt_compression" => Dict{String,Any}("fallback" => true),
        "KHR_meshopt_compression" => Dict{String,Any}("fallback" => true)))
    while length(bin) % 4 != 0
        push!(bin, 0x00)
    end
    main = glb ? Dict{String,Any}("byteLength" => length(bin)) :
           Dict{String,Any}("byteLength" => length(bin),
                            "uri" => "data:application/octet-stream;base64," * base64encode(bin))
    doc = Dict{String,Any}(
        "asset" => Dict{String,Any}("version" => "2.0"), "extensionsUsed" => exts, "extensionsRequired" => exts,
        "scene" => 0, "scenes" => [Dict{String,Any}("nodes" => [0])],
        "nodes" => [Dict{String,Any}("mesh" => 0, "name" => "m")],
        "meshes" => [Dict{String,Any}("primitives" => [Dict{String,Any}("attributes" => attrs, "indices" => 4),
                                                       Dict{String,Any}("attributes" => attrs, "indices" => 5)])],
        "animations" => [Dict{String,Any}("name" => "spin",
            "samplers" => [Dict{String,Any}("input" => 6, "output" => 7)],
            "channels" => [Dict{String,Any}("sampler" => 0, "target" => Dict{String,Any}("node" => 0, "path" => "rotation"))])],
        "accessors" => accessors, "bufferViews" => views, "buffers" => [main, fallback])
    json = _mo_json(doc)
    glb || return Vector{UInt8}(codeunits(json)), bin
    jb = Vector{UInt8}(codeunits(json))
    while length(jb) % 4 != 0
        push!(jb, 0x20)
    end
    u32(x) = [(UInt32(x) >> (8j)) % UInt8 for j in 0:3]
    total = 12 + 8 + length(jb) + 8 + length(bin)
    return vcat(u32(0x46546c67), u32(2), u32(total), u32(length(jb)), u32(0x4e4f534a), jb,
                u32(length(bin)), u32(0x004e4942), bin), bin
end

# SHA-256 of the wasm decoder output for each _mo_cases() stream.
const _MO_WASM_SHA256 = Dict(
    "v0_4x0_rand_c0" => "e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855",
    "v0_4x1_rand_c0" => "c39b44168e0d050c126b49d56d1d3ef2bf4e07a2881e30822510ec97e2b8a169",
    "v0_4x17_smooth_c0" => "edc0d244dfc75b57c20b2d6d691d649d26719a4c59e3404b8d4628d10c35f109",
    "v0_8x300_smooth_c0" => "38311b024ed6102c01dd1f25901ac46d76f3cd4f524e91ab153ded8e972f56d2",
    "v0_12x257_rand_c0" => "d162fd7bd4efeffe8e38a7268053271e7fe1157f0373e52498898c810453387a",
    "v0_16x1000_smooth_c0" => "cbb4354f275ea43c3b73d434e221b8842a39cc41b04021d98b754f0270818fb7",
    "v0_36x230_smooth_c0" => "24b9954de5d8e79f536fdf4a87aa044d17727ead2b90e21b83d1bc319f4faa1c",
    "v0_256x70_smooth_c0" => "491cb129a7a3085ac3df635bafa2bbf6021b7ba43bb03d9857ba2660fd6c3159",
    "v1_4x0_rand_c0" => "e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855",
    "v1_4x1_rand_c0" => "0da10bad86d6755c6318236fd7c53ee587377d3bd7cd8aea323159adf414da49",
    "v1_4x600_smooth_c0" => "43587028cd4c7488051dc6f17e6159d8bdbb76c91f3fe97ce07691b479a85908",
    "v1_8x513_smooth_c1" => "a825f9454ad0395512455e2d0537934f70274dc70bc0b5bae6ad83caa2800f32",
    "v1_12x255_smooth_c2" => "6167700e4472c8486fb4e0ec2ad788fe12de839a0a39009349c3f34e096e5f7f",
    "v1_16x700_mixed_c3" => "83450a9ad34b5b32579a56bc42588a9b1d4a2c6839093a8c2d06954c66795341",
    "v1_20x129_zero_c3" => "7e589ddad4bbc67680e25b7cda8c2e59ac2a5ebaffc891b1de61c83d83737757",
    "v1_64x300_smooth_c3" => "09df256e283ef2fa7705998302ca36c851e22f74af0dbdddcb046077b0ddaf2a",
    "v1_256x65_mixed_c3" => "29cd534c78f4e4e1d8a2b6baf8fcb26d88cb100664ee1b9a9000cd3dab057720",
    "v1_32x16_rand_c3" => "bfc52ae9c103bc9e9caab791fa3ba907bfbb4ea8034bd36c726e02e78488c679",
    "v1_8x1500_smooth_c3" => "14f7f183a72b25bf1e229d8061d36a2a8b52599a2d6e5e563a9a81294879a495",
    "v1_channel_bits" => "3ae46b6a270f3b3bfb172557568c3f84793c9539b8529abc1127ed4eed6be4c7",
    "f_octahedral_4_rand" => "2f69e75c234e0e4d201214dc9cb92c5694f966d34cb77e5e20a3d774299fccd8",
    "f_octahedral_4_edge" => "724bbb9c75c5cd122dfdfec9d3c8301539302de6c612bdb29c684378f42e55cd",
    "f_octahedral_8_rand" => "c00a3955e4cb5947c9a8b16f639ea979fe9059bee7229aa46f0ea044ffc41c67",
    "f_octahedral_8_edge" => "74ad3d73f60bc6ecf343b6604b9039114b6e573ff3538f5bad76e91e1d88de79",
    "f_quaternion_8_rand" => "47f30b10476087502dec68f2c919256f05f934ab2c9e7f09cc8c586ff389f895",
    "f_quaternion_8_edge" => "6c6cb5402081fe96b37965ac6081bb849ccaa4c943a5523e56c81b8697d74538",
    "f_exponential_4_rand" => "90efc198e1a2285dd063d7db1c3411217042c7b4d4a3616b795a74ff40e61383",
    "f_exponential_4_edge" => "691ae5206929eaeb92f4276a798718a27c9e7ac6c61544e9609cd0f758760ded",
    "f_exponential_12_rand" => "ffb215d7adf7f8c77104cd483fe69a0f9eeeda768becb1a925c60b0de2533c78",
    "f_exponential_12_edge" => "691ae5206929eaeb92f4276a798718a27c9e7ac6c61544e9609cd0f758760ded",
    "f_color_4_rand" => "7b00da0cd3c7dfd950cc21d0fcccc0966b4efdce4a1066314ec0bf525c248ecf",
    "f_color_4_edge" => "a975858dad1c3ce4d0f60c86d351f04850840f6c2ae7ee0e034db5dc151aa0d2",
    "f_color_8_rand" => "07bca8ffe6c213e5437330f140480e886d2d89637b1925f1a86fc43d53b14498",
    "f_color_8_edge" => "56a4f2af7a68a1b183745213d3c2c75e2333a4b0e41ae90251c94036fa0c884a",
    "ib0_grid_2" => "10f9139c4898d5beaa6a25feaed1626713abaa4841ba771f6b558b19a6fc7f89",
    "ib0_grid_4" => "cbde35849796fc95dd5ab34d9557081f3178309b1106a5113c938b99a7607600",
    "ib1_grid_2" => "10f9139c4898d5beaa6a25feaed1626713abaa4841ba771f6b558b19a6fc7f89",
    "ib1_grid_4" => "cbde35849796fc95dd5ab34d9557081f3178309b1106a5113c938b99a7607600",
    "ib0_shuffled_2" => "427654df0d05aac5f6314997a08ff7c319c99fac3f4562d6d3cbeb0e4cbb5af2",
    "ib0_shuffled_4" => "fc98a24e14b0ad9bb49bc8d2a7589c4641fe035661190c2eeccbb9b1acc16831",
    "ib1_shuffled_2" => "427654df0d05aac5f6314997a08ff7c319c99fac3f4562d6d3cbeb0e4cbb5af2",
    "ib1_shuffled_4" => "fc98a24e14b0ad9bb49bc8d2a7589c4641fe035661190c2eeccbb9b1acc16831",
    "ib0_resets_2" => "576144f4ed206241d9a7e9e8b1821726d01a6923f04bc2e4984f90c4b91ab987",
    "ib0_resets_4" => "627ee3bea96cbf07b2bcff861239d51c43dd7cdd6d1f63a69460a66757673de6",
    "ib1_resets_2" => "576144f4ed206241d9a7e9e8b1821726d01a6923f04bc2e4984f90c4b91ab987",
    "ib1_resets_4" => "627ee3bea96cbf07b2bcff861239d51c43dd7cdd6d1f63a69460a66757673de6",
    "ib0_big_2" => "d67da7f9653924e654ea2d6d722f915f90306ef02dc398330775bc28afc5cc8d",
    "ib0_big_4" => "958be30972d37be2417ab1dccf762723a4d5b42655166b8aaf13324e225e33e1",
    "ib1_big_2" => "d67da7f9653924e654ea2d6d722f915f90306ef02dc398330775bc28afc5cc8d",
    "ib1_big_4" => "958be30972d37be2417ab1dccf762723a4d5b42655166b8aaf13324e225e33e1",
    "ib0_wrap_2" => "f3de68a6f064bb10dadbbdf4b23dbd19eaaec6b4ac84c422d66593082a15e982",
    "ib0_wrap_4" => "6f6dc1ded8175b61114859c46875860d2a6c1f837300f40253d0f74c29a93894",
    "ib1_wrap_2" => "f3de68a6f064bb10dadbbdf4b23dbd19eaaec6b4ac84c422d66593082a15e982",
    "ib1_wrap_4" => "6f6dc1ded8175b61114859c46875860d2a6c1f837300f40253d0f74c29a93894",
    "ib0_strip_2" => "34d5813ebc899248a9d659e8b55882dab7242c310a27ea39844df66ede88e228",
    "ib0_strip_4" => "9d80b7dc96b89d5dcdbe13d0c202468aefc7d6204b002887993d7b4a9f07269d",
    "ib1_strip_2" => "34d5813ebc899248a9d659e8b55882dab7242c310a27ea39844df66ede88e228",
    "ib1_strip_4" => "9d80b7dc96b89d5dcdbe13d0c202468aefc7d6204b002887993d7b4a9f07269d",
    "ib0_empty_2" => "e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855",
    "ib0_empty_4" => "e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855",
    "ib1_empty_2" => "e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855",
    "ib1_empty_4" => "e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855",
    "seq_lines_2" => "9b1d0e916e68feda1256ba950b564f4d77ee43c2a337d905d18893e2aaf394d3",
    "seq_lines_4" => "a1f536a4983b12e8afae8f1ef03a23b25154a70955393c530e66584cba9439d9",
    "seq_jumps_2" => "8557f65bea72ac65ed97a13bba0aaa664ce782f1b2e05f1216f2007488fae4a6",
    "seq_jumps_4" => "e01fccb65a5b8b600fd121960589a7b303b34df6a5f31a085e6aa7cf7252d246",
    "seq_random_2" => "3029e0bebb0d4bf4caaa629ffa0ced4a9dcbe38be58d4386a32abf9db346ff1d",
    "seq_random_4" => "512ad411215ff6357143ebee925992cbf7510fae081da4aeddc45d4be38b0249",
    "seq_wrap_2" => "8b2376dbd8e0d206e84d728b23ccc5436f2819f8a0bb06028e61c84a51cd80be",
    "seq_wrap_4" => "eeb609f933b1f5dcc7777d261c0d8fa1fd24177d541ae844357348a1b7da1ca1",
    "seq_empty_2" => "e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855",
    "seq_empty_4" => "e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855",
)

_mo_decode(kind, count, size, filter, s) =
    kind === :vertex ? Diff3D.meshopt_decode_vertex_buffer(s, count, size; filter=filter) :
    kind === :index ? Diff3D.meshopt_decode_index_buffer(s, count, size) :
    Diff3D.meshopt_decode_index_sequence(s, count, size)

@testset "meshopt decoders match the three.js wasm decoder" begin
    cases = _mo_cases()
    @test length(cases) == length(_MO_WASM_SHA256) == 72
    for (name, kind, count, size, filter, s, rt) in cases
        out = _mo_decode(kind, count, size, filter, s)
        @test (name, bytes2hex(sha256(out))) == (name, _MO_WASM_SHA256[name])
        # the generator's input comes back (the index codec may rotate a triangle)
        rt === nothing ||
            @test (name, kind === :index ? _mo_same_triangles(out, rt, size) : out == rt) == (name, true)
    end
    # any one-based byte vector is accepted
    name, _, count, size, _, s, rt = cases[12]
    @test Diff3D.meshopt_decode_vertex_buffer(view(vcat(0x00, s), 2:(length(s) + 1)), count, size) == rt
    # MeshoptDecoder.decodeGltfBuffer modes (meshopt_decoder.module.js `decoders`)
    by = Dict(c[1] => c for c in cases)
    @test Diff3D.meshopt_decode_gltf_buffer(by["ib1_grid_2"][6], 600, 2, "TRIANGLES") ==
          Diff3D.meshopt_decode_index_buffer(by["ib1_grid_2"][6], 600, 2)
    @test Diff3D.meshopt_decode_gltf_buffer(by["seq_jumps_4"][6], 301, 4, "INDICES", "NONE") == by["seq_jumps_4"][7]
    q = by["f_quaternion_8_rand"]
    @test Diff3D.meshopt_decode_gltf_buffer(q[6], q[3], 8, "ATTRIBUTES", "QUATERNION") ==
          Diff3D.meshopt_decode_vertex_buffer(q[6], q[3], 8; filter=:quaternion)
end

# Decoded bytes of the f_*_edge cases from the wasm build three.js loads where
# WebAssembly SIMD exists (Node 26). The base (non-SIMD) build rounds with
# +0.5 and truncation and differs in the 16-bit octahedral, quaternion and
# colour elements marked below.
const _MO_EDGE_SIMD = Dict(
    "f_octahedral_4_edge" => "000000057f00000100008100b7b7b709fe02810000a6a600",
    # element 4 has z = 0x8000: the SIMD kernel reads z & 0x7fff = 0 (a zero vector)
    "f_octahedral_8_edge" => "0000000000000700ff7f00000000010000000000018002000000000000000300650036fffe7f0400000000000180ffff",
    "f_quaternion_8_edge" => "ff7f000000000000295829582958000089037ea5fc4a000088009f00fe7f7100a901fb7f8e001b01ffffffff0180ffff00000000ff7f0000",
    "f_exponential_4_edge" => "0000c07f000080ff0000807f000000000000807f000080ff000000000000c03f000080bfb0a29154000080bf00008000",
    "f_exponential_12_edge" => "0000c07f000080ff0000807f000000000000807f000080ff000000000000c03f000080bfb0a29154000080bf00008000",
    "f_color_4_edge" => "00000000ff7e01ff008000ff9e8c92ff1111110000ff0200",
    "f_color_8_edge" => "0000000000000000fffffe7f0100ffff0000007f805fffff313d29368138ffff01000100010000000000d6be002affff")

@testset "meshopt filters follow the wasm SIMD kernels" begin
    by = Dict(c[1] => c for c in _mo_cases())
    for (name, hex) in _MO_EDGE_SIMD
        _, _, count, size, filter, s, _ = by[name]
        @test (name, bytes2hex(Diff3D.meshopt_decode_vertex_buffer(s, count, size; filter=filter))) == (name, hex)
    end
    # vertexfilter.cpp decodeFilterExp: bits(2^e) * float(m) for e = v >> 24 and
    # the sign-extended 24-bit m; e = -128 gives -Inf * m (NaN for m = 0).
    out = reinterpret(Float32, Diff3D.meshopt_decode_vertex_buffer(by["f_exponential_4_edge"][6], 12, 4;
                                                                    filter=:exponential))
    @test out[8] == 1.5f0 && out[9] == -1.0f0 && out[10] == Float32(0x123456) * 2.0f0^22 && out[12] == 2.0f0^-126
    @test isnan(out[1]) && out[2] == -Inf32 && out[3] == Inf32 && out[5] == Inf32 && out[6] == -Inf32
    @test out[7] === 0.0f0
    # octahedral (127, 0, 127) has z = 127 - 127 = 0 and decodes to (127, 0, 0)
    oct = Diff3D.meshopt_decode_vertex_buffer(by["f_octahedral_4_edge"][6], 6, 4; filter=:octahedral)
    @test oct[5:8] == UInt8[127, 0, 0, 1]
end

# SHA-256 of `parser.getDependency('bufferView', i)` for the views of
# _mo_gltf_doc, from three.js r186 GLTFLoader with setMeshoptDecoder
# (GLTFLoader.js:1597-1675) under Node 26; .gltf and .glb give the same bytes.
const _MO_THREE_VIEW_SHA256 = [
    "5fe19049769d9d87b38777cdcb12598530d2753a25f0b6053d7f5483f9cade0a",
    "bd429510f70834e1d38532a603130520cf22645a1193e0fecc8c7c47b53bb8c6",
    "e514d77db4bf716df78d156fbca71bdd09f1faab6957d7a878f10d713b64cf94",
    "2e5f35a38a0e1f5fa6c3e0827736d3a28d0be1ca57b98912f036ea4b7bdde93c",
    "888f71ce5e94531e1166d68049968c0a0bb759562f03ca370991642c02670d42",
    "5bce6144d00654e14a14c2501b63cb209ee02b86b8174307240d7fb7d5404396",
    "b1290cd43eac8e2fa4ad8d45d9f79f8868fc8a6e08c627c33557814743ffdf3e",
    "e2c8f07ee82aba33575c9f0f68527b7bb7e26b6a768113893ac8858abaff1c00"]

@testset "glTF EXT_meshopt_compression and KHR_meshopt_compression match three.js" begin
    @test "EXT_meshopt_compression" in Diff3D._GLTF_SUPPORTED_EXTENSIONS
    @test "KHR_meshopt_compression" in Diff3D._GLTF_SUPPORTED_EXTENSIONS
    dir = mktempdir()
    g, _ = _mo_gltf_doc()
    b, _ = _mo_gltf_doc(; glb=true)
    write(joinpath(dir, "scene.gltf"), g)
    write(joinpath(dir, "scene.glb"), b)
    doc = Diff3D._json_parse(String(copy(g)))
    raw = [Diff3D._gltf_read_buffer(x, dir) for x in Diff3D._gltf_document_buffers(doc)]
    @test isempty(raw[2])                                   # the fallback buffer is not read
    bufs = Diff3D._gltf_meshopt_buffers(doc, raw)
    decoded = [bufs[v["buffer"] + 1][(v["byteOffset"] + 1):(v["byteOffset"] + v["byteLength"])]
               for v in doc["bufferViews"]]
    @test bytes2hex.(sha256.(decoded)) == _MO_THREE_VIEW_SHA256
    for asset in (load_gltf_asset(joinpath(dir, "scene.gltf")), load_glb_asset(joinpath(dir, "scene.glb")))
        meshes = only(get_children(asset.scene)).children
        geo = meshes[1].geometry
        # three.js BufferAttribute.getComponent values (Node 26); indices are 1-based here
        @test geo.positions[1:6] == [1, 0, -3, 1.0126953125, 0.4287109375, -2.857421875]
        @test geo.positions == Float64.(reinterpret(Float32, decoded[1]))
        @test geo.indices[1:6] == [0, 1, 2, 2, 1, 3] .+ 1
        @test meshes[2].geometry.indices[1:6] == [48, 49, 47, 48, 47, 46] .+ 1
        @test geo.normals[1:6] == [0.968503937007874, 0, 0.25984251968503935, 0.7007874015748031,
                                   0.7086614173228346, 0.023622047244094488]
        @test geo.uvs[1:4] == [0, 0.00025940337224383917, 0.019851987487602044, 0.020111390859845885]
        @test get_attribute(geo, :color).data[1:8] ==
              [0.9568627450980393, 0.5176470588235295, 0.9568627450980393, 1, 0.9921568627450981,
               0.5098039215686274, 0.9529411764705882, 1]
        track = only(only(asset.animations).tracks)
        @test track.times == [0, 0.25, 0.5, 0.75, 1, 1.25]
        # three.js keeps the quaternion components as read, and so does
        # Diff3D (2.1); three.js's are Float32.
        for (q, t) in zip(track.values[1:2], ([0.9014252424240112, -0.34635457396507263, 0.2597735524177551, 0.0],
                                              [0.01730399578809738, 0.9592882990837097, -0.1904965341091156,
                                               0.20783105492591858]))
            @test Float32.([q.x, q.y, q.z, q.w]) == Float32.(t)
        end
    end
    # Malformed extension objects and streams raise an ArgumentError
    function edited(f)
        d = Diff3D._json_parse(String(copy(g)))
        f(d)
        path = joinpath(dir, "edited.gltf")
        write(path, _mo_json(d))
        return path
    end
    ext(d, i) = first(values(d["bufferViews"][i + 1]["extensions"]))
    for f in (d -> ext(d, 0)["byteLength"] = 10^9, d -> ext(d, 0)["byteOffset"] = 4,
              d -> ext(d, 0)["mode"] = "POINTS", d -> delete!(ext(d, 0), "count"), d -> ext(d, 0)["count"] = -1,
              d -> ext(d, 0)["buffer"] = 7, d -> ext(d, 0)["buffer"] = 1, d -> ext(d, 0)["byteStride"] = 6,
              d -> ext(d, 0)["mode"] = 1, d -> ext(d, 4)["filter"] = "OCTAHEDRAL", d -> ext(d, 0)["filter"] = "SPIRAL",
              d -> ext(d, 0)["count"] = 300, d -> d["bufferViews"][1]["extensions"]["KHR_meshopt_compression"] = 3)
        @test_throws ArgumentError load_gltf(edited(f))
    end
    # a plain buffer view into the fallback buffer has no bytes to read
    @test_throws "exceeds buffer length" load_gltf(edited(d -> delete!(d["bufferViews"][1], "extensions")))
end

function _mo_allocations(f)
    try f() catch end
    return @allocated try f() catch end
end

# Reviewer: random streams of the vertex (v0 and v1), index buffer and index
# sequence formats whose length was found by scanning with the three.js r186
# wasm decoder until it accepted them (scratch mo_gen_oracle.mjs), so they are
# not produced from the port's reading of the format.
@testset "meshopt decoders match the wasm decoder on oracle-accepted streams (reviewer)" begin
    # (kind, count, size, filter, stream, SHA-256 of the three.js r186 wasm decoder output)
    cases = [
        ("index", 3, 4, :none,
         "e0fee31b4256db1d3723cb5ae7d9845912b3a2",
         "a726945aefa97eb220a4cb0ea8dcf9d5bbe181b5414f90ae37dc20fa50af7aa1"),
        ("vertex", 31, 8, :none,
         "a1100155aa10ff101055ffff10aaffaa55ff00115555110010ff01ff0111100011550155aaff55aa00551010ff0055aa005510100155ff01015510111110ff0155ff11551010ff1000aaffaa010011550155ff5555115501aa10aaaa11ffaa11aa00555511aa6d41a60e36ebc79a2f83ac5e9af0263f81bd9d29afba5182",
         "b9935c426dffb8b31d8afbfebe0739e5e2c3637d736b3440959131250ab9d6a7"),
        ("vertex", 31, 8, :octahedral,
         "a1100155aa10ff101055ffff10aaffaa55ff00115555110010ff01ff0111100011550155aaff55aa00551010ff0055aa005510100155ff01015510111110ff0155ff11551010ff1000aaffaa010011550155ff5555115501aa10aaaa11ffaa11aa00555511aa6d41a60e36ebc79a2f83ac5e9af0263f81bd9d29afba5182",
         "02dd2c9dba3b280a9103e2f221042900dfeb7194f2710a71db83d21a07688d72"),
        ("vertex", 31, 8, :quaternion,
         "a1100155aa10ff101055ffff10aaffaa55ff00115555110010ff01ff0111100011550155aaff55aa00551010ff0055aa005510100155ff01015510111110ff0155ff11551010ff1000aaffaa010011550155ff5555115501aa10aaaa11ffaa11aa00555511aa6d41a60e36ebc79a2f83ac5e9af0263f81bd9d29afba5182",
         "d4c4aedee72c21319a690973ef0f27e88a6172e4a92c9507a9d0bc12c3e6947e"),
        ("vertex", 31, 8, :exponential,
         "a1100155aa10ff101055ffff10aaffaa55ff00115555110010ff01ff0111100011550155aaff55aa00551010ff0055aa005510100155ff01015510111110ff0155ff11551010ff1000aaffaa010011550155ff5555115501aa10aaaa11ffaa11aa00555511aa6d41a60e36ebc79a2f83ac5e9af0263f81bd9d29afba5182",
         "b7b55b9d5b5c96bae31b1000ac8650bd1c25024aa6fa4c384d36ed32dd5046c7"),
        ("vertex", 31, 8, :color,
         "a1100155aa10ff101055ffff10aaffaa55ff00115555110010ff01ff0111100011550155aaff55aa00551010ff0055aa005510100155ff01015510111110ff0155ff11551010ff1000aaffaa010011550155ff5555115501aa10aaaa11ffaa11aa00555511aa6d41a60e36ebc79a2f83ac5e9af0263f81bd9d29afba5182",
         "e729b252427f2945ae2556c9532528315809ae769c924dfb6ae2bb87bf14921e"),
        ("vertex", 15, 64, :none,
         "a0000000e297000000000000000c0000a70006000000000000006d002200000043af000000000000eb9ceb00008100cf002700008700000000002200000000004100000000000000000000fb4d6800ce00000000000000e000430000000000cc00ab00f4920022000000dd00006577008e00000200000000ccdba3050000a400007300440070000000000000700000008f9e000000000000000000770014002c720000f1009800180e8ab0d9000015824ccaea0072000026002c19d200001400b8000000007757000f401500000000b3006b00000000000000003b00d8b1007a00000000290000000000d70000950000f8a90094000094dab3860b6978820b6ef91ad5ae2ba3666697f4107e82d54b438080ae2e685441f3e6c2f41c194b5f9d4d6075a4e8ec4ff0e5c30b81249464d8605cdd45847f",
         "bd2ba382363e3f5cb99052e5255e441d8315e8352ecd13665986742a1c503690"),
        ("vertex", 15, 64, :exponential,
         "a0000000e297000000000000000c0000a70006000000000000006d002200000043af000000000000eb9ceb00008100cf002700008700000000002200000000004100000000000000000000fb4d6800ce00000000000000e000430000000000cc00ab00f4920022000000dd00006577008e00000200000000ccdba3050000a400007300440070000000000000700000008f9e000000000000000000770014002c720000f1009800180e8ab0d9000015824ccaea0072000026002c19d200001400b8000000007757000f401500000000b3006b00000000000000003b00d8b1007a00000000290000000000d70000950000f8a90094000094dab3860b6978820b6ef91ad5ae2ba3666697f4107e82d54b438080ae2e685441f3e6c2f41c194b5f9d4d6075a4e8ec4ff0e5c30b81249464d8605cdd45847f",
         "3c2ccc04ee3760d0acf41e0cf8c9b5c6d34f124af32b4af9fc723ff9568886e0"),
        ("vertex", 17, 4, :octahedral,
         "a005030004060600000b0a000c0406080509030c0e050b05040c0507030e00060a01000f0c03050a0b0e010f09050f020d07010609000b0c060d010404060d050f020a090b0f0a09c5dcdb5270511af2069db5e928f86e0aecba59f69fdd0f98babd6a13f93de23d",
         "9b7872020adf06e5e3edd72953b2dc0a92de84610196e11e13ff48ddfb1ce027"),
        ("vertex", 17, 4, :color,
         "a005030004060600000b0a000c0406080509030c0e050b05040c0507030e00060a01000f0c03050a0b0e010f09050f020d07010609000b0c060d010404060d050f020a090b0f0a09c5dcdb5270511af2069db5e928f86e0aecba59f69fdd0f98babd6a13f93de23d",
         "6d119257e957d07a9c20c24db049c37aa1dc886761c50acec925dde10e9a9abd"),
        ("sequence", 73, 2, :none,
         "d00cfb838df7363acd56a2ecf280f771ad979f02e9bd7be9e6bf588eee50c7e65002c7d4c097b4b46c2ab7f73e1e405fddf13ae594296c69a651a4c9dbb07aac32198b788bb59a4980bf3eb69f219eaff1bcf6780a812c3092511b56cfbf064c68af0ae781eee716ae037e94898d63ccc4488a4d267f63d57fb956ce93644cf82ab3eced8e1671f53e271bb07eda7ed2bbdc19673ce1be01fcd22d3548df253d525ceca6",
         "d45110211d5068ebe9115a012ef600320044e4f0fde09d3d813ef6acdef79d85"),
        ("vertex", 15, 8, :quaternion,
         "a0100100ff110000ff015500111100aaff55aa0001aa010001aa11001055ffaa00110111ff001110aaaa01011055551111aa01ffff551111ff11001011ff550101010000ff0011105542e7afdc8d3108f66ad782c022d2b0bfd668ac0c4bc22dd367869e2602d966dd",
         "53771b06be30db83a069cd15d827c6c2bbb2856fb1e66ac475069344d0b3f5af"),
        ("index", 51, 4, :none,
         "e0ddf8feff01fe32fdfa5f7cfdff47cb26890d0201090603080b0f07090708070b0f09020f0f0e050a",
         "23b55fdac72e4e66755d24f529ae7ab9a4b320d884d768b9e9e37a94282d3c60"),
    ]
    for (kind, count, size, filter, hex, sha) in cases
        src = hex2bytes(hex)
        out = kind == "vertex" ? Diff3D.meshopt_decode_vertex_buffer(src, count, size; filter=filter) :
              kind == "index" ? Diff3D.meshopt_decode_index_buffer(src, count, size) :
              Diff3D.meshopt_decode_index_sequence(src, count, size)
        @test (kind, count, size, filter, bytes2hex(sha256(out))) == (kind, count, size, filter, sha)
    end
    # a count near typemax(Int) must not overflow the length check
    @test_throws "code -2" Diff3D.meshopt_decode_index_sequence(UInt8[0xd1, 0, 0, 0, 0], typemax(Int), 2)
end

@testset "meshopt hostile streams raise ArgumentError" begin
    by = Dict(c[1] => c for c in _mo_cases())
    v1 = by["v1_4x600_smooth_c0"][6]
    v0 = by["v0_16x1000_smooth_c0"][6]
    vb(s, n=600, size=4; kw...) = Diff3D.meshopt_decode_vertex_buffer(s, n, size; kw...)
    @test vb(v1) == by["v1_4x600_smooth_c0"][7]
    # vertexcodec.cpp meshopt_decodeVertexBuffer return codes -1/-2/-3
    for s in (UInt8[], vcat(0xb1, v1[2:end]), vcat(0xa2, v1[2:end]), v1[1:(end - 1)], vcat(v1, 0x00),
              v1[1:30], vcat(0xa1, zeros(UInt8, 23)), (c = copy(v1); c[end] = 0x03; c))
        @test_throws ArgumentError vb(s)
    end
    @test_throws ArgumentError vb(v1, 857)                              # one block more than encoded
    @test_throws ArgumentError vb(v1, -1)
    for size in (0, 6, 260)
        @test_throws ArgumentError vb(v1, 600, size)
    end
    @test_throws ArgumentError vb(v1; filter=:quaternion)               # quaternion needs 8 bytes
    @test_throws ArgumentError vb(v1; filter=:bogus)
    @test_throws ArgumentError vb(by["v0_12x257_rand_c0"][6], 257, 12; filter=:octahedral)
    @test_throws ArgumentError vb(by["v0_12x257_rand_c0"][6], 257, 12; filter=:color)
    # a stream far too short for its count fails before the output is allocated
    tiny = vcat(0xa1, zeros(UInt8, 39))
    for n in (10^12, typemax(Int))
        @test_throws ArgumentError vb(tiny, n, 16)
        @test _mo_allocations(() -> vb(tiny, n, 16)) < 4096
    end
    # index buffers (indexcodec.cpp meshopt_decodeIndexBuffer)
    ib = by["ib1_grid_4"][6]
    ixb(s, n=600, size=4) = Diff3D.meshopt_decode_index_buffer(s, n, size)
    for s in (UInt8[], vcat(0xd1, ib[2:end]), vcat(0xe2, ib[2:end]), ib[1:(end - 1)], vcat(ib, 0x00), ib[1:216])
        @test_throws ArgumentError ixb(s)
    end
    @test_throws ArgumentError ixb(ib, 601)
    @test_throws ArgumentError ixb(ib, 600, 3)
    @test_throws ArgumentError ixb(ib, 3 * 10^12)
    @test _mo_allocations(() -> ixb(ib, 3 * 10^12)) < 4096
    # index sequences (meshopt_decodeIndexSequence)
    sq = by["seq_lines_4"][6]
    sqb(s, n=501, size=4) = Diff3D.meshopt_decode_index_sequence(s, n, size)
    for s in (UInt8[], vcat(0xe1, sq[2:end]), vcat(0xd2, sq[2:end]), sq[1:(end - 1)], vcat(sq, 0x00))
        @test_throws ArgumentError sqb(s)
    end
    @test_throws ArgumentError sqb(sq, 502)
    @test_throws ArgumentError sqb(sq, 501, 1)
    @test_throws ArgumentError sqb(sq, 10^15)
    @test _mo_allocations(() -> sqb(sq, 10^15)) < 4096
    # glTF modes and filters (KHR_meshopt_compression README constraints)
    gb(args...) = Diff3D.meshopt_decode_gltf_buffer(args...)
    @test_throws ArgumentError gb(ib, 600, 4, "STRIP")
    @test_throws ArgumentError gb(ib, 600, 4, "TRIANGLES", "OCTAHEDRAL")
    @test_throws ArgumentError gb(sq, 501, 4, "INDICES", "EXPONENTIAL")
    @test_throws ArgumentError gb(v1, 600, 4, "ATTRIBUTES", "octahedral")
    # decoding allocates the output and fixed scratch, not per element
    @test _mo_allocations(() -> vb(v0, 1000, 16)) <= 16000 + 8192
    @test _mo_allocations(() -> ixb(ib)) <= 2400 + 4096
    # fixed-seed mutations of the streams above; the wasm decoder gave the
    # same result (bytes or failure) for each: 666 decode, 1334 fail
    statuses = String[]
    others = String[]
    for (name, kind, count, size, filter, s, _) in _mo_mutations(_mo_cases(), 2000)
        push!(statuses, try
            bytes2hex(sha256(_mo_decode(kind, count, size, filter, s)))
        catch err
            err isa ArgumentError || push!(others, "$name: $(typeof(err))")
            "error"
        end)
    end
    @test isempty(others)
    @test count(!=("error"), statuses) == 666
    @test bytes2hex(sha256(join(statuses, "\n"))) == "31b62ae80399881450211336753dde95aba0a092c1f3ce4cb974eb5912e4f388"
end

# ============================== KTX 1 ==============================
# Oracle: three.js r186 examples/jsm/loaders/KTXLoader.js `parse` under Node 26
# on the files the generator below writes (KTX 1.1 layout: 64-byte header,
# key/value data, imageSize + rows padded to 4 bytes per level).

# KTX 1.1 files: header, key/value data, then per level imageSize and rows
# padded to 4 bytes, with mip padding. `levels` holds each level's rows
# (unpadded bytes per row) in file byte order.
function _kx_file(; little::Bool=true, gl_type, type_size, gl_format, internal, base, w, h,
                  levels::Vector, nlevels=length(levels), kv=UInt8[], faces=1, depth=0, arrays=0)
    u32(x) = little ? [(UInt32(x) >> (8j)) % UInt8 for j in 0:3] : [(UInt32(x) >> (8j)) % UInt8 for j in 3:-1:0]
    out = UInt8[0xab, 0x4b, 0x54, 0x58, 0x20, 0x31, 0x31, 0xbb, 0x0d, 0x0a, 0x1a, 0x0a]
    append!(out, u32(0x04030201))
    for v in (gl_type, type_size, gl_format, internal, base, w, h, depth, arrays, faces, nlevels, length(kv))
        append!(out, u32(v))
    end
    append!(out, kv)
    for rows in levels
        padded = [vcat(r, zeros(UInt8, 3 - (length(r) + 3) % 4)) for r in rows]
        data = reduce(vcat, padded; init=UInt8[])
        append!(out, u32(length(data)))
        append!(out, data)
        append!(out, zeros(UInt8, 3 - (length(data) + 3) % 4))
    end
    return out
end

# A key/value pair: UInt32 byteSize, key NUL value, padding to 4 bytes.
function _kx_kv(key::String, value::String; little::Bool=true)
    body = vcat(Vector{UInt8}(codeunits(key)), 0x00, Vector{UInt8}(codeunits(value)), 0x00)
    n = length(body)
    sz = little ? [(UInt32(n) >> (8j)) % UInt8 for j in 0:3] : [(UInt32(n) >> (8j)) % UInt8 for j in 3:-1:0]
    return vcat(sz, body, zeros(UInt8, 3 - (n + 3) % 4))
end

# Component values (integers or Float32) of an image, h x w x c, deterministic.
_kx_vals(h, w, c, f) = [f(y, x, k) for y in 1:h, x in 1:w, k in 1:c]

# Rows of h x w x c components of `bytes(v)` bytes each.
_kx_rows(vals, enc) = [reduce(vcat, [enc(vals[y, x, k]) for x in 1:size(vals, 2) for k in 1:size(vals, 3)])
                       for y in 1:size(vals, 1)]
_kx_le(T) = v -> collect(reinterpret(UInt8, [T(v)]))
_kx_be(T) = v -> reverse(collect(reinterpret(UInt8, [T(v)])))

# The cases: (name, bytes, expected H x W x C array or nothing).
function _kx_cases()
    cases = Any[]
    add(name, bytes, img) = push!(cases, (name, bytes, img))
    # RGBA8, key/value data, two levels
    v = _kx_vals(3, 5, 4, (y, x, k) -> (37y + 61x + 89k) % 256)
    add("rgba8", _kx_file(; gl_type=0x1401, type_size=1, gl_format=0x1908, internal=0x8058, base=0x1908, w=5, h=3,
                          levels=[_kx_rows(v, _kx_le(UInt8)), _kx_rows(v[1:1, 1:2, :], _kx_le(UInt8))],
                          kv=vcat(_kx_kv("KTXorientation", "S=r,T=u"), _kx_kv("note", "hi"))), v ./ 255)
    # RGB8: 9-byte rows padded to 12
    v = _kx_vals(2, 3, 3, (y, x, k) -> (53y + 17x * k) % 256)
    add("rgb8", _kx_file(; gl_type=0x1401, type_size=1, gl_format=0x1907, internal=0x8051, base=0x1907, w=3, h=2,
                         levels=[_kx_rows(v, _kx_le(UInt8))]), v ./ 255)
    v = _kx_vals(2, 7, 1, (y, x, k) -> 30y + 20x)
    add("red8", _kx_file(; gl_type=0x1401, type_size=1, gl_format=0x1903, internal=0x8229, base=0x1903, w=7, h=2,
                         levels=[_kx_rows(v, _kx_le(UInt8))]), v ./ 255)
    # RG16 big-endian
    v = _kx_vals(3, 3, 2, (y, x, k) -> (9001y + 3203x + 17k * k) % 65536)
    add("rg16_be", _kx_file(; little=false, gl_type=0x1403, type_size=2, gl_format=0x8227, internal=0x822c,
                            base=0x8227, w=3, h=3, levels=[_kx_rows(v, _kx_be(UInt16))]), v ./ 65535)
    # half RGBA, both byte orders
    hv = _kx_vals(2, 3, 4, (y, x, k) -> Float32((y - 1.5) * 3.25 + x * 0.125 - k * 100))
    hb = map(f -> Diff3D._three_to_half(Float64(f)), hv)
    for (name, little, enc) in (("rgba16f", true, _kx_le(UInt16)), ("rgba16f_be", false, _kx_be(UInt16)))
        add(name, _kx_file(; little=little, gl_type=0x140b, type_size=2, gl_format=0x1908, internal=0x881a,
                           base=0x1908, w=3, h=2, levels=[_kx_rows(hb, enc)]), Float64.(Diff3D._half_to_float.(hb)))
    end
    add("rgba16f_oes", _kx_file(; gl_type=0x8d61, type_size=2, gl_format=0x1908, internal=0x1908, base=0x1908,
                                w=3, h=2, levels=[_kx_rows(hb, _kx_le(UInt16))]), Float64.(Diff3D._half_to_float.(hb)))
    fv = _kx_vals(2, 3, 3, (y, x, k) -> Float32(1e-3 * y - 7.5 * x + 1e6 * (k == 3)))
    add("rgb32f_be", _kx_file(; little=false, gl_type=0x1406, type_size=4, gl_format=0x1907, internal=0x8815,
                              base=0x1907, w=3, h=2, levels=[_kx_rows(fv, _kx_be(Float32))]), Float64.(fv))
    # luminance, luminance-alpha, alpha, BGR(A)
    v = _kx_vals(1, 5, 1, (y, x, k) -> 50x + 3)
    add("lum8", _kx_file(; gl_type=0x1401, type_size=1, gl_format=0x1909, internal=0x1909, base=0x1909, w=5, h=1,
                         levels=[_kx_rows(v, _kx_le(UInt8))]), repeat(v ./ 255, 1, 1, 3))
    v = _kx_vals(2, 3, 2, (y, x, k) -> (40y + 70x + 5k) % 256)
    add("lumalpha8", _kx_file(; gl_type=0x1401, type_size=1, gl_format=0x190a, internal=0x190a, base=0x190a,
                              w=3, h=2, levels=[_kx_rows(v, _kx_le(UInt8))]),
        cat(repeat(v[:, :, 1:1] ./ 255, 1, 1, 3), v[:, :, 2:2] ./ 255; dims=3))
    v = _kx_vals(2, 2, 1, (y, x, k) -> 100y + 25x)
    add("alpha8", _kx_file(; gl_type=0x1401, type_size=1, gl_format=0x1906, internal=0x1906, base=0x1906,
                           w=2, h=2, levels=[_kx_rows(v, _kx_le(UInt8))]), cat(zeros(2, 2, 3), v ./ 255; dims=3))
    v = _kx_vals(2, 2, 4, (y, x, k) -> (60k + 7y + x) % 256)
    add("bgra8", _kx_file(; gl_type=0x1401, type_size=1, gl_format=0x80e1, internal=0x8058, base=0x80e1,
                          w=2, h=2, levels=[_kx_rows(v, _kx_le(UInt8))]), v[:, :, [3, 2, 1, 4]] ./ 255)
    v = _kx_vals(1, 3, 3, (y, x, k) -> 80k + x)
    add("bgr8", _kx_file(; gl_type=0x1401, type_size=1, gl_format=0x80e0, internal=0x8051, base=0x80e0,
                         w=3, h=1, levels=[_kx_rows(v, _kx_le(UInt8))]), v[:, :, [3, 2, 1]] ./ 255)
    # packed 16-bit pixels: red in the most significant bits (OpenGL packed types)
    p565 = _kx_vals(2, 3, 3, (y, x, k) -> k == 2 ? (11y + 13x) % 64 : (7y + 5x * k) % 32)
    w565 = [UInt16(p565[y, x, 1] << 11 | p565[y, x, 2] << 5 | p565[y, x, 3]) for y in 1:2, x in 1:3]
    add("rgb565", _kx_file(; gl_type=0x8363, type_size=2, gl_format=0x1907, internal=0x8d62, base=0x1907, w=3, h=2,
                           levels=[_kx_rows(reshape(w565, 2, 3, 1), _kx_le(UInt16))]),
        cat(p565[:, :, 1:1] ./ 31, p565[:, :, 2:2] ./ 63, p565[:, :, 3:3] ./ 31; dims=3))
    p4 = _kx_vals(2, 2, 4, (y, x, k) -> (3y + 5x + 7k) % 16)
    w4 = [UInt16(p4[y, x, 1] << 12 | p4[y, x, 2] << 8 | p4[y, x, 3] << 4 | p4[y, x, 4]) for y in 1:2, x in 1:2]
    add("rgba4444_be", _kx_file(; little=false, gl_type=0x8033, type_size=2, gl_format=0x1908, internal=0x8056,
                                base=0x1908, w=2, h=2, levels=[_kx_rows(reshape(w4, 2, 2, 1), _kx_be(UInt16))]),
        p4 ./ 15)
    p5 = _kx_vals(1, 3, 4, (y, x, k) -> k == 4 ? x % 2 : (9x + 4k) % 32)
    w5 = [UInt16(p5[1, x, 1] << 11 | p5[1, x, 2] << 6 | p5[1, x, 3] << 1 | p5[1, x, 4]) for _ in 1:1, x in 1:3]
    add("rgba5551", _kx_file(; gl_type=0x8034, type_size=2, gl_format=0x1908, internal=0x8057, base=0x1908,
                             w=3, h=1, levels=[_kx_rows(reshape(w5, 1, 3, 1), _kx_le(UInt16))]),
        cat(p5[:, :, 1:3] ./ 31, Float64.(p5[:, :, 4:4]); dims=3))
    # GPU-compressed payloads (data bytes are opaque)
    for (name, internal, w, h, nbytes) in (("astc8x8", 0x93b7, 16, 8, 32), ("dxt5", 0x83f3, 8, 4, 32),
                                           ("etc1", 0x8d64, 4, 4, 8), ("srgb_astc12x12", 0x93dd, 12, 12, 16))
        add(name, _kx_file(; gl_type=0, type_size=1, gl_format=0, internal=internal, base=0x1908, w=w, h=h,
                           levels=[[UInt8[(i * 37) % 256 for i in 1:nbytes]]]), nothing)
    end
    return cases
end

# three.js r186 KTXLoader.parse(buffer, true) under Node 26: width, height,
# format (glInternalFormat), mipmapCount and the SHA-256 of mipmaps[0].data.
# It warns "only compressed formats currently supported" for every
# uncompressed file but still returns the level bytes; for big-endian files it
# throws RangeError (KTXLoader.js:170 reads imageSize as a native Int32).
const _KX_THREE = Dict(
    "rgba8" => (5, 3, 0x8058, 2, "a255d7f1623bb5d6c798b3c3f3fa68eff3939fb8f1d287c8db33c0851abc96f7"),
    "rgb8" => (3, 2, 0x8051, 1, "11e524548d26a0e9863ca1aa0a629217d2a2b181a08859d803b318a4588db994"),
    "red8" => (7, 2, 0x8229, 1, "35ecc4f6adabb971ed43c04fe990ceb105321022a1b89efdd09dffda99ba13a6"),
    "rgba16f" => (3, 2, 0x881a, 1, "8f18cc8926365f61fd5975cc6091514e388b91cb5741f4f453857a3a2b2bcb2d"),
    "rgba16f_oes" => (3, 2, 0x1908, 1, "8f18cc8926365f61fd5975cc6091514e388b91cb5741f4f453857a3a2b2bcb2d"),
    "lum8" => (5, 1, 0x1909, 1, "3be01eee076c376c3544708e4312d323e5bfb3709a63c332d47976835ac4dac1"),
    "lumalpha8" => (3, 2, 0x190a, 1, "a5f9b09ea2dba4d0ece81f2206dcfd382251b4bb4170dd2dc920cad156a7387d"),
    "alpha8" => (2, 2, 0x1906, 1, "4c47b75c7bebc607eed6c081c02fd0e55d5f251fca1bf5ddcb5771865da8b75f"),
    "bgra8" => (2, 2, 0x8058, 1, "8647e883caea8dff3827ae1ad0cee803a4d9a6ad927d833d1b2e64296e22e608"),
    "bgr8" => (3, 1, 0x8051, 1, "8cdcaf4d58e54e58630ccd1dd2b6ca93cbaff8134639e9443bf3d052b49032ea"),
    "rgb565" => (3, 2, 0x8d62, 1, "c102a7ca381c9a1ea3d63bf5d26c625c234263bde25681166c5269c5633c6566"),
    "rgba5551" => (3, 1, 0x8057, 1, "4425f3ebab7f4cc6797b7e848c2bc50e010c6d5384ed25af392a642325a4f4ff"),
    "astc8x8" => (16, 8, 0x93b7, 1, "307eda21d8dc76ca907587ee2ec8e717862ef8cf9aa365265ec5830a4bcb5486"),
    "dxt5" => (8, 4, 0x83f3, 1, "307eda21d8dc76ca907587ee2ec8e717862ef8cf9aa365265ec5830a4bcb5486"),
    "etc1" => (4, 4, 0x8d64, 1, "a20e1ccfaa3b587867bdccbcfcd1c9171b93d23e561d61f72c8aef8e12561244"),
    "srgb_astc12x12" => (12, 12, 0x93dd, 1, "a1fa5b5ff46ffec6d3482f1d37dd686d4ec06898b0d5b665bee8f5572c8e3ed9"))

_kx_write(bytes) = (path = joinpath(mktempdir(), "t.ktx"); write(path, bytes); path)

@testset "load_ktx reads the KTX container as three.js KTXLoader and decodes uncompressed data" begin
    cases = _kx_cases()
    @test length(cases) == 20
    for (name, bytes, want) in cases
        if want === nothing
            # GPU-compressed: the error names three.js's `format` (glInternalFormat)
            w, h, format, _, _ = _KX_THREE[name]
            label = Diff3D._ktx1_compressed_name(UInt32(format))
            @test_throws "$label (glInternalFormat 0x$(string(format; base=16, pad=4))) is a GPU-compressed format" Diff3D.load_ktx(_kx_write(bytes))
            continue
        end
        img = Diff3D.load_ktx(_kx_write(bytes))
        # values from the generator's components by the OpenGL format rules
        # (unsigned normalized c / (2^b - 1), half and float as stored)
        @test (name, img) == (name, want)
        info, p, n = Diff3D._ktx1_level0(bytes)
        if haskey(_KX_THREE, name)
            w, h, format, count, sha = _KX_THREE[name]
            @test (name, info.width, info.height, info.internal_format, info.levels) == (name, w, h, format, count)
            @test (name, bytes2hex(sha256(bytes[p:(p + n - 1)]))) == (name, sha)
        end
    end
    @test Diff3D._ktx1_compressed_name(0x000093b7) == "GL_COMPRESSED_RGBA_ASTC_8x8_KHR"
    @test Diff3D._ktx1_compressed_name(0x00001234) == "glInternalFormat 0x1234"
    # big-endian files are byte-swapped (KTX 1.1 "endianness"), where three.js fails
    by = Dict(c[1] => c for c in cases)
    @test Diff3D.load_ktx(_kx_write(by["rgba16f_be"][2])) == Diff3D.load_ktx(_kx_write(by["rgba16f"][2]))
    # KTXLoader: the CompressedTexture three.js builds (no flipY, so rows are
    # reversed here; LinearFilter minification for one level,
    # CompressedTextureLoader.js:133-137; clamp-to-edge; NoColorSpace)
    one = Diff3D.KTXLoader(_kx_write(by["rgb8"][2]))
    @test one.data == reverse(by["rgb8"][3]; dims=1)
    @test one.min_filter == :linear && one.mag_filter == :linear && one.wrap_s == :clamp && one.wrap_t == :clamp
    @test one.colorspace == :linear
    two = Diff3D.KTXLoader(_kx_write(by["rgba8"][2]); colorspace=:srgb, wrap_s=:repeat)
    @test two.min_filter == :linear_mipmap_linear && two.colorspace == :srgb && two.wrap_s == :repeat
end

function _kx_allocations(bytes)
    try Diff3D._decode_ktx1(bytes) catch end
    return @allocated try Diff3D._decode_ktx1(bytes) catch end
end

@testset "KTX hostile input raises ArgumentError" begin
    by = Dict(c[1] => c for c in _kx_cases())
    good = by["rgba8"][2]
    bad(b) = @test_throws ArgumentError Diff3D._decode_ktx1(b)
    u32(x) = [(UInt32(x) >> (8j)) % UInt8 for j in 0:3]
    bad(UInt8[])
    bad(good[1:63])                                            # header cut
    bad(_tf_patch(good, 2, [0x4c]))                            # identifier
    bad(_tf_patch(good, 13, u32(0x01020305)))                  # endianness
    bad(good[1:(64 + 40 + 2)])                                 # imageSize cut
    bad(good[1:(end - 30)])                                    # level 0 data cut
    bad(_tf_patch(good, 13 + 4 * 12, u32(10^6)))           # key/value data past the end
    bad(_tf_patch(good, 13 + 4 * 12, u32(6)))              # key/value size not a multiple of 4
    bad(_tf_patch(good, 13 + 4 * 6, u32(60000)))           # width larger than imageSize allows
    bad(_tf_patch(good, 13 + 4 * 7, u32(0)))               # 1D
    bad(_tf_patch(good, 13 + 4 * 8, u32(2)))               # 3D
    bad(_tf_patch(good, 13 + 4 * 9, u32(4)))               # array
    bad(_tf_patch(good, 13 + 4 * 10, u32(6)))              # cube map
    bad(_tf_patch(good, 13 + 4 * 2, u32(2)))               # glTypeSize mismatch
    bad(_tf_patch(good, 13 + 4 * 1, u32(0x1405)))          # GL_UNSIGNED_INT
    bad(_tf_patch(good, 13 + 4 * 3, u32(0x8d99)))          # GL_RGBA_INTEGER
    bad(_tf_patch(by["rgb565"][2], 13 + 4 * 3, u32(0x1908))) # 5_6_5 with GL_RGBA
    # an absurd size is refused before any allocation of that size
    huge = _tf_patch(_tf_patch(good, 13 + 4 * 6, u32(0xffffffff)), 13 + 4 * 7, u32(0xffffffff))
    bad(huge)
    @test _kx_allocations(huge) < 65536
    # fixed-seed mutation fuzz
    state = UInt32(0x27d4eb2f)
    nextr() = (state ⊻= state << 13; state ⊻= state >> 17; state ⊻= state << 5; Int(state))
    seeds = [c[2] for c in values(by)]
    failures = String[]
    for k in 1:150
        b = copy(seeds[nextr() % length(seeds) + 1])
        for _ in 1:(1 + nextr() % 3)
            p = nextr() % length(b) + 1
            r = nextr() % 4
            r == 0 ? (b[p] = UInt8(nextr() & 0xff)) : r == 1 ? (b[p] ⊻= UInt8(1 << (nextr() % 8))) :
            r == 2 ? (b[p] = 0xff) : (b = b[1:max(1, p - 1)])
        end
        try
            Diff3D._decode_ktx1(b)
        catch err
            err isa ArgumentError || push!(failures, "case $k: $(typeof(err))")
        end
    end
    @test isempty(failures)
end
