# --------------------------------------------------------------------------
# three.js r186 utility addons (examples/jsm/math, utils, curves) that have
# no counterpart elsewhere in Diff3D.
# --------------------------------------------------------------------------

# ========================== math/Lut.js ==========================

# Lut.js:308-315 ColorMapKeywords: (threshold, 0xRRGGBB) stops.
const _LUT_COLORMAPS = Dict{String,Vector{Tuple{Float64,Int}}}(
    "rainbow" => [(0.0, 0x0000FF), (0.2, 0x00FFFF), (0.5, 0x00FF00), (0.8, 0xFFFF00),
                  (1.0, 0xFF0000)],
    "cooltowarm" => [(0.0, 0x3C4EC2), (0.2, 0x9BBCFF), (0.5, 0xDCDCDC), (0.8, 0xF6A385),
                     (1.0, 0xB40426)],
    "blackbody" => [(0.0, 0x000000), (0.2, 0x780000), (0.5, 0xE63200), (0.8, 0xFFFF00),
                    (1.0, 0xFFFFFF)],
    "grayscale" => [(0.0, 0x000000), (0.2, 0x404040), (0.5, 0x7F7F80), (0.8, 0xBFBFBF),
                    (1.0, 0xFFFFFF)],
)
const _LUT_COLORMAPS_LOCK = ReentrantLock()

"""
    Lut(colormap="rainbow", count=32)

Color lookup table (three.js addon `Lut`, `examples/jsm/math/Lut.js`) that maps
data values in `[min_v, max_v]` to the colors of a color map sampled at
`count + 1` evenly spaced positions.

The built-in color maps are `"rainbow"`, `"cooltowarm"`, `"blackbody"` and
`"grayscale"`; [`lut_add_colormap!`](@ref) registers more. An unknown name
selects `"rainbow"`, as three.js does. As in three.js, the first and last
table entries are the end stops decoded from sRGB to the linear working space
while the entries in between interpolate the raw stop bytes divided by 255.

Fields: `lut` (the sampled `Color3{Float64}` table), `map` (the selected
`(threshold, hex)` stops), `n` (`count`), `min_v` (default 0) and `max_v`
(default 1). Use [`lut_get_color`](@ref) to look a value up and
[`lut_image`](@ref) for the legend image three.js draws into a canvas.
"""
mutable struct Lut
    lut::Vector{Color3{Float64}}
    map::Vector{Tuple{Float64,Int}}
    n::Int
    min_v::Float64
    max_v::Float64
end

function Lut(colormap::AbstractString="rainbow", count::Integer=32)
    lut = Lut(Color3{Float64}[], Tuple{Float64,Int}[], 0, 0.0, 1.0)
    return lut_set_colormap!(lut, colormap, count)
end

function Base.copy!(dst::Lut, src::Lut)
    # Lut.js:188-198 copy shares the table; Diff3D copies it so the two
    # lookup tables stay independent.
    dst.lut = copy(src.lut)
    dst.map = copy(src.map)
    dst.n = src.n
    dst.min_v = src.min_v
    dst.max_v = src.max_v
    return dst
end
Base.copy(src::Lut) = copy!(Lut(Color3{Float64}[], Tuple{Float64,Int}[], 0, 0.0, 1.0), src)

"""
    lut_set_min!(lut, min) -> lut

Set the smallest data value the lookup table represents (three.js
`Lut.setMin`).
"""
lut_set_min!(lut::Lut, min::Real) = (lut.min_v = Float64(min); lut)

"""
    lut_set_max!(lut, max) -> lut

Set the largest data value the lookup table represents (three.js
`Lut.setMax`).
"""
lut_set_max!(lut::Lut, max::Real) = (lut.max_v = Float64(max); lut)

# Color.setHex( hex, LinearSRGBColorSpace ): the raw bytes divided by 255.
@inline function _lut_linear_hex(hex::Int)
    return Color3(((hex >> 16) & 0xff) / 255, ((hex >> 8) & 0xff) / 255, (hex & 0xff) / 255)
end

# Color.lerpColors: c1 + (c2 - c1) * alpha per channel.
@inline _lut_lerp(a::Color3, b::Color3, t) =
    Color3(a.r + (b.r - a.r) * t, a.g + (b.g - a.g) * t, a.b + (b.b - a.b) * t)

"""
    lut_set_colormap!(lut, colormap, count=32) -> lut

Select the color map named `colormap` (falling back to `"rainbow"` for an
unknown name) and resample the table with `count` colors (three.js
`Lut.setColorMap`). `count` must be non-negative and the map must have at
least one stop; otherwise an `ArgumentError` is raised. A sample that falls
inside no stop interval adds no entry, and one inside two overlapping
intervals adds two, as in three.js.
"""
function lut_set_colormap!(lut::Lut, colormap::AbstractString, count::Integer=32)
    count >= 0 || throw(ArgumentError("Lut count must be non-negative, got $count"))
    stops = lock(_LUT_COLORMAPS_LOCK) do
        copy(get(_LUT_COLORMAPS, String(colormap), _LUT_COLORMAPS["rainbow"]))
    end
    isempty(stops) && throw(ArgumentError("Lut color map \"$colormap\" has no stops"))
    n = Int(count)
    lut.map = stops
    lut.n = n
    table = Color3{Float64}[]
    sizehint!(table, n + 1)
    step = 1.0 / n
    # Lut.js:146 `new Color( hex )` decodes the end stops from sRGB.
    push!(table, color_from_hex(stops[1][2]))
    for i in 1:(n - 1)
        alpha = i * step
        for j in 1:(length(stops) - 1)
            lo, hi = stops[j][1], stops[j + 1][1]
            if alpha > lo && alpha <= hi
                push!(table, _lut_lerp(_lut_linear_hex(stops[j][2]),
                                       _lut_linear_hex(stops[j + 1][2]),
                                       (alpha - lo) / (hi - lo)))
            end
        end
    end
    push!(table, color_from_hex(stops[end][2]))
    lut.lut = table
    return lut
end

"""
    lut_add_colormap!(lut, name, stops) -> lut

Register the color map `stops` under `name` (three.js `Lut.addColorMap`).
`stops` is a vector of `(threshold, 0xRRGGBB)` pairs with thresholds in
ascending order from 0 to 1. As in three.js the registry is shared by every
`Lut` in the process; the call does not change `lut`'s current table, so
follow it with [`lut_set_colormap!`](@ref) to use the map. A map without
stops, or a non-finite threshold, raises `ArgumentError`.
"""
function lut_add_colormap!(lut::Lut, name::AbstractString, stops)
    entries = Tuple{Float64,Int}[]
    for stop in stops
        length(stop) == 2 || throw(ArgumentError("Lut color map stops are (threshold, hex) pairs"))
        threshold = Float64(stop[1])
        isfinite(threshold) || throw(ArgumentError("Lut color map thresholds must be finite"))
        hex = stop[2]
        hex isa Integer || throw(ArgumentError("Lut color map colors are 0xRRGGBB integers"))
        push!(entries, (threshold, Int(hex)))
    end
    isempty(entries) && throw(ArgumentError("Lut color map \"$name\" has no stops"))
    lock(_LUT_COLORMAPS_LOCK) do
        _LUT_COLORMAPS[String(name)] = entries
    end
    return lut
end

"""
    lut_get_color(lut, value) -> Color3{Float64}

Color of the data `value` (three.js `Lut.getColor`): `value` is clamped to
`[min_v, max_v]`, rescaled to `[0, 1]` and the table entry
`round(alpha * n)` (halves rounded up) is returned. Where three.js returns
`undefined`, a NaN `value`, `min_v == max_v`, or a table position past the
sampled entries, this raises `ArgumentError`.
"""
function lut_get_color(lut::Lut, value::Real)
    # MathUtils.clamp is Math.max( min, Math.min( max, value ) ).
    alpha = max(lut.min_v, min(lut.max_v, Float64(value)))
    alpha = (alpha - lut.min_v) / (lut.max_v - lut.min_v)
    position = alpha * lut.n
    isfinite(position) ||
        throw(ArgumentError("lut_get_color needs a finite value and min_v != max_v"))
    index = Int(round(position, RoundNearestTiesUp)) + 1
    1 <= index <= length(lut.lut) ||
        throw(ArgumentError("lut_get_color: table position $(index - 1) is outside the $(length(lut.lut)) sampled colors"))
    return lut.lut[index]
end

"""
    lut_image(lut) -> Array{UInt8,3}

The `n×1×4` RGBA legend image that three.js `Lut.createCanvas` /
`Lut.updateCanvas` draws into a 1-pixel-wide, `n`-pixel-high canvas, row 1
at the top (the largest values). Each row is the color map interpolated in
the raw stop bytes and rounded to 8 bits with opaque alpha; rows the
three.js loop does not reach keep the opaque black of an `alpha: false`
canvas. A color map whose first threshold is above a sampled position makes
three.js throw; that raises `ArgumentError`, as does `n == 0` (a zero-height
canvas).
"""
function lut_image(lut::Lut)
    n = lut.n
    n > 0 || throw(ArgumentError("lut_image needs a lookup table with at least one color"))
    stops = lut.map
    data = zeros(UInt8, n, 1, 4)
    @inbounds for row in 1:n
        data[row, 1, 4] = 0xff
    end
    k = 0
    step = 1.0 / n
    byte(x) = UInt8(clamp(round(x * 255, RoundNearestTiesUp), 0, 255))
    i = 1.0
    # Lut.js:273 accumulates `i -= step`; the float drift decides the last row.
    while i >= 0
        for j in length(stops):-1:1
            if i < stops[j][1]
                j == 1 && throw(ArgumentError("lut_image: the color map's first threshold is above $i"))
                if i >= stops[j - 1][1]
                    lo, hi = stops[j - 1][1], stops[j][1]
                    c = _lut_lerp(_lut_linear_hex(stops[j - 1][2]), _lut_linear_hex(stops[j][2]),
                                  (i - lo) / (hi - lo))
                    # ImageData writes past the end of its array are ignored.
                    if k < n
                        data[k + 1, 1, 1] = byte(c.r)
                        data[k + 1, 1, 2] = byte(c.g)
                        data[k + 1, 1, 3] = byte(c.b)
                        data[k + 1, 1, 4] = 0xff
                    end
                    k += 1
                end
            end
        end
        i -= step
    end
    return data
end
