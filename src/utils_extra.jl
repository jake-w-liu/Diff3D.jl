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

# ========================== math/SimplexNoise.js ==========================

# SimplexNoise.js:19-30 gradient tables.
const _SIMPLEX_GRAD3 = ((1, 1, 0), (-1, 1, 0), (1, -1, 0), (-1, -1, 0),
                        (1, 0, 1), (-1, 0, 1), (1, 0, -1), (-1, 0, -1),
                        (0, 1, 1), (0, -1, 1), (0, 1, -1), (0, -1, -1))
const _SIMPLEX_GRAD4 = ((0, 1, 1, 1), (0, 1, 1, -1), (0, 1, -1, 1), (0, 1, -1, -1),
                        (0, -1, 1, 1), (0, -1, 1, -1), (0, -1, -1, 1), (0, -1, -1, -1),
                        (1, 0, 1, 1), (1, 0, 1, -1), (1, 0, -1, 1), (1, 0, -1, -1),
                        (-1, 0, 1, 1), (-1, 0, 1, -1), (-1, 0, -1, 1), (-1, 0, -1, -1),
                        (1, 1, 0, 1), (1, 1, 0, -1), (1, -1, 0, 1), (1, -1, 0, -1),
                        (-1, 1, 0, 1), (-1, 1, 0, -1), (-1, -1, 0, 1), (-1, -1, 0, -1),
                        (1, 1, 1, 0), (1, 1, -1, 0), (1, -1, 1, 0), (1, -1, -1, 0),
                        (-1, 1, 1, 0), (-1, 1, -1, 0), (-1, -1, 1, 0), (-1, -1, -1, 0))
# SimplexNoise.js:51-59 4D traversal table, indexed by the comparison bits.
const _SIMPLEX_TABLE4 = (
    (0, 1, 2, 3), (0, 1, 3, 2), (0, 0, 0, 0), (0, 2, 3, 1), (0, 0, 0, 0), (0, 0, 0, 0), (0, 0, 0, 0), (1, 2, 3, 0),
    (0, 2, 1, 3), (0, 0, 0, 0), (0, 3, 1, 2), (0, 3, 2, 1), (0, 0, 0, 0), (0, 0, 0, 0), (0, 0, 0, 0), (1, 3, 2, 0),
    (0, 0, 0, 0), (0, 0, 0, 0), (0, 0, 0, 0), (0, 0, 0, 0), (0, 0, 0, 0), (0, 0, 0, 0), (0, 0, 0, 0), (0, 0, 0, 0),
    (1, 2, 0, 3), (0, 0, 0, 0), (1, 3, 0, 2), (0, 0, 0, 0), (0, 0, 0, 0), (0, 0, 0, 0), (2, 3, 0, 1), (2, 3, 1, 0),
    (1, 0, 2, 3), (1, 0, 3, 2), (0, 0, 0, 0), (0, 0, 0, 0), (0, 0, 0, 0), (2, 0, 3, 1), (0, 0, 0, 0), (2, 1, 3, 0),
    (0, 0, 0, 0), (0, 0, 0, 0), (0, 0, 0, 0), (0, 0, 0, 0), (0, 0, 0, 0), (0, 0, 0, 0), (0, 0, 0, 0), (0, 0, 0, 0),
    (2, 0, 1, 3), (0, 0, 0, 0), (0, 0, 0, 0), (0, 0, 0, 0), (3, 0, 1, 2), (3, 0, 2, 1), (0, 0, 0, 0), (3, 1, 2, 0),
    (2, 1, 0, 3), (0, 0, 0, 0), (0, 0, 0, 0), (0, 0, 0, 0), (3, 1, 0, 2), (0, 0, 0, 0), (3, 2, 0, 1), (3, 2, 1, 0))

"""
    SimplexNoise(; random=rand)

Simplex noise generator (three.js addon `SimplexNoise`,
`examples/jsm/math/SimplexNoise.js`, after Gustavson 2005). The constructor
draws its 256-entry permutation table as `floor(random() * 256)`, calling
`random()` exactly 256 times in order, so a `random` that replays the values
three.js's `r.random()` returns yields the same table and bit-identical noise.
`random()` must return a real number in `[0, 1)`; any other value raises
`ArgumentError`.

Evaluate it with [`simplex_noise`](@ref). The field `perm` holds the doubled
permutation table (512 entries, values 0-255).
"""
struct SimplexNoise
    perm::Vector{Int}
end

function SimplexNoise(; random=rand)
    p = Vector{Int}(undef, 256)
    for i in 1:256
        r = random()
        r isa Real || throw(ArgumentError("SimplexNoise random() must return a real number, got $(typeof(r))"))
        r = Float64(r)
        0.0 <= r < 1.0 || throw(ArgumentError("SimplexNoise random() must return a value in [0, 1), got $r"))
        p[i] = Int(floor(r * 256))
    end
    perm = Vector{Int}(undef, 512)
    for i in 0:511
        perm[i + 1] = p[(i & 255) + 1]
    end
    return SimplexNoise(perm)
end

# JavaScript `i & 255` for the finite integer-valued double `i`: ToInt32 keeps
# the integer modulo 2^32, so the low byte is `i mod 256`.
@inline _simplex_wrap(i::Float64) = Int(mod(i, 256.0))

@noinline _throw_simplex_nonfinite() =
    throw(ArgumentError("simplex_noise needs finite coordinates (three.js returns NaN)"))

@inline _simplex_perm(noise::SimplexNoise, index::Int) = @inbounds noise.perm[index + 1]

# One corner's contribution: `t < 0 ? 0 : t^4 * dot` with three.js's `t *= t`.
@inline _simplex_corner(t, d) = t < 0 ? zero(t) : (t2 = t * t; t2 * t2 * d)

"""
    simplex_noise(noise::SimplexNoise, x, y) -> Real
    simplex_noise(noise::SimplexNoise, x, y, z) -> Real
    simplex_noise(noise::SimplexNoise, x, y, z, w) -> Real

Simplex noise at a 2D, 3D or 4D point (three.js `SimplexNoise.noise`,
`noise3d` and `noise4d`), in about `[-1, 1]`. The arithmetic follows three.js
operation by operation, so `Float64` results are bit-identical for the same
permutation table. Coordinates may be `ForwardDiff.Dual` or `ADVar`; the cell
and simplex selection use their primal values, so the derivative is that of
the smooth polynomial inside the selected simplex. A non-finite coordinate
raises `ArgumentError` (three.js returns NaN).
"""
function simplex_noise(noise::SimplexNoise, xin::Real, yin::Real)
    (isfinite(_primal_value(xin)) && isfinite(_primal_value(yin))) || _throw_simplex_nonfinite()
    xin, yin = promote(xin, yin)
    F2 = 0.5 * (sqrt(3.0) - 1.0)
    s = (xin + yin) * F2
    i = floor(Float64(_primal_value(xin + s)))
    j = floor(Float64(_primal_value(yin + s)))
    G2 = (3.0 - sqrt(3.0)) / 6.0
    t = (i + j) * G2
    X0 = i - t
    Y0 = j - t
    x0 = xin - X0
    y0 = yin - Y0
    i1, j1 = x0 > y0 ? (1, 0) : (0, 1)
    x1 = x0 - i1 + G2
    y1 = y0 - j1 + G2
    x2 = x0 - 1.0 + 2.0 * G2
    y2 = y0 - 1.0 + 2.0 * G2
    ii = _simplex_wrap(i)
    jj = _simplex_wrap(j)
    gi0 = _simplex_perm(noise, ii + _simplex_perm(noise, jj)) % 12
    gi1 = _simplex_perm(noise, ii + i1 + _simplex_perm(noise, jj + j1)) % 12
    gi2 = _simplex_perm(noise, ii + 1 + _simplex_perm(noise, jj + 1)) % 12
    g0 = _SIMPLEX_GRAD3[gi0 + 1]
    g1 = _SIMPLEX_GRAD3[gi1 + 1]
    g2 = _SIMPLEX_GRAD3[gi2 + 1]
    n0 = _simplex_corner(0.5 - x0 * x0 - y0 * y0, g0[1] * x0 + g0[2] * y0)
    n1 = _simplex_corner(0.5 - x1 * x1 - y1 * y1, g1[1] * x1 + g1[2] * y1)
    n2 = _simplex_corner(0.5 - x2 * x2 - y2 * y2, g2[1] * x2 + g2[2] * y2)
    return 70.0 * (n0 + n1 + n2)
end

function simplex_noise(noise::SimplexNoise, xin::Real, yin::Real, zin::Real)
    (isfinite(_primal_value(xin)) && isfinite(_primal_value(yin)) &&
     isfinite(_primal_value(zin))) || _throw_simplex_nonfinite()
    xin, yin, zin = promote(xin, yin, zin)
    F3 = 1.0 / 3.0
    s = (xin + yin + zin) * F3
    i = floor(Float64(_primal_value(xin + s)))
    j = floor(Float64(_primal_value(yin + s)))
    k = floor(Float64(_primal_value(zin + s)))
    G3 = 1.0 / 6.0
    t = (i + j + k) * G3
    X0 = i - t
    Y0 = j - t
    Z0 = k - t
    x0 = xin - X0
    y0 = yin - Y0
    z0 = zin - Z0
    # SimplexNoise.js:189-229 simplex selection.
    if x0 >= y0
        if y0 >= z0
            i1, j1, k1, i2, j2, k2 = 1, 0, 0, 1, 1, 0
        elseif x0 >= z0
            i1, j1, k1, i2, j2, k2 = 1, 0, 0, 1, 0, 1
        else
            i1, j1, k1, i2, j2, k2 = 0, 0, 1, 1, 0, 1
        end
    else
        if y0 < z0
            i1, j1, k1, i2, j2, k2 = 0, 0, 1, 0, 1, 1
        elseif x0 < z0
            i1, j1, k1, i2, j2, k2 = 0, 1, 0, 0, 1, 1
        else
            i1, j1, k1, i2, j2, k2 = 0, 1, 0, 1, 1, 0
        end
    end
    x1 = x0 - i1 + G3
    y1 = y0 - j1 + G3
    z1 = z0 - k1 + G3
    x2 = x0 - i2 + 2.0 * G3
    y2 = y0 - j2 + 2.0 * G3
    z2 = z0 - k2 + 2.0 * G3
    x3 = x0 - 1.0 + 3.0 * G3
    y3 = y0 - 1.0 + 3.0 * G3
    z3 = z0 - 1.0 + 3.0 * G3
    ii = _simplex_wrap(i)
    jj = _simplex_wrap(j)
    kk = _simplex_wrap(k)
    gi0 = _simplex_perm(noise, ii + _simplex_perm(noise, jj + _simplex_perm(noise, kk))) % 12
    gi1 = _simplex_perm(noise, ii + i1 + _simplex_perm(noise, jj + j1 + _simplex_perm(noise, kk + k1))) % 12
    gi2 = _simplex_perm(noise, ii + i2 + _simplex_perm(noise, jj + j2 + _simplex_perm(noise, kk + k2))) % 12
    gi3 = _simplex_perm(noise, ii + 1 + _simplex_perm(noise, jj + 1 + _simplex_perm(noise, kk + 1))) % 12
    g0 = _SIMPLEX_GRAD3[gi0 + 1]
    g1 = _SIMPLEX_GRAD3[gi1 + 1]
    g2 = _SIMPLEX_GRAD3[gi2 + 1]
    g3 = _SIMPLEX_GRAD3[gi3 + 1]
    n0 = _simplex_corner(0.6 - x0 * x0 - y0 * y0 - z0 * z0, g0[1] * x0 + g0[2] * y0 + g0[3] * z0)
    n1 = _simplex_corner(0.6 - x1 * x1 - y1 * y1 - z1 * z1, g1[1] * x1 + g1[2] * y1 + g1[3] * z1)
    n2 = _simplex_corner(0.6 - x2 * x2 - y2 * y2 - z2 * z2, g2[1] * x2 + g2[2] * y2 + g2[3] * z2)
    n3 = _simplex_corner(0.6 - x3 * x3 - y3 * y3 - z3 * z3, g3[1] * x3 + g3[2] * y3 + g3[3] * z3)
    return 32.0 * (n0 + n1 + n2 + n3)
end

@inline _simplex_dot4(g, a, b, c, d) = g[1] * a + g[2] * b + g[3] * c + g[4] * d

@inline function _simplex_hash4(noise::SimplexNoise, ii, jj, kk, ll, a, b, c, d)
    p(index) = _simplex_perm(noise, index)
    return p(ii + a + p(jj + b + p(kk + c + p(ll + d)))) % 32
end

function simplex_noise(noise::SimplexNoise, x::Real, y::Real, z::Real, w::Real)
    (isfinite(_primal_value(x)) && isfinite(_primal_value(y)) &&
     isfinite(_primal_value(z)) && isfinite(_primal_value(w))) || _throw_simplex_nonfinite()
    x, y, z, w = promote(x, y, z, w)
    F4 = (sqrt(5.0) - 1.0) / 4.0
    G4 = (5.0 - sqrt(5.0)) / 20.0
    s = (x + y + z + w) * F4
    i = floor(Float64(_primal_value(x + s)))
    j = floor(Float64(_primal_value(y + s)))
    k = floor(Float64(_primal_value(z + s)))
    l = floor(Float64(_primal_value(w + s)))
    t = (i + j + k + l) * G4
    X0 = i - t
    Y0 = j - t
    Z0 = k - t
    W0 = l - t
    x0 = x - X0
    y0 = y - Y0
    z0 = z - Z0
    w0 = w - W0
    # SimplexNoise.js:343-349 ordering bits.
    c = (x0 > y0 ? 32 : 0) + (x0 > z0 ? 16 : 0) + (y0 > z0 ? 8 : 0) +
        (x0 > w0 ? 4 : 0) + (y0 > w0 ? 2 : 0) + (z0 > w0 ? 1 : 0)
    sc = _SIMPLEX_TABLE4[c + 1]
    i1, j1, k1, l1 = Int(sc[1] >= 3), Int(sc[2] >= 3), Int(sc[3] >= 3), Int(sc[4] >= 3)
    i2, j2, k2, l2 = Int(sc[1] >= 2), Int(sc[2] >= 2), Int(sc[3] >= 2), Int(sc[4] >= 2)
    i3, j3, k3, l3 = Int(sc[1] >= 1), Int(sc[2] >= 1), Int(sc[3] >= 1), Int(sc[4] >= 1)
    x1 = x0 - i1 + G4
    y1 = y0 - j1 + G4
    z1 = z0 - k1 + G4
    w1 = w0 - l1 + G4
    x2 = x0 - i2 + 2.0 * G4
    y2 = y0 - j2 + 2.0 * G4
    z2 = z0 - k2 + 2.0 * G4
    w2 = w0 - l2 + 2.0 * G4
    x3 = x0 - i3 + 3.0 * G4
    y3 = y0 - j3 + 3.0 * G4
    z3 = z0 - k3 + 3.0 * G4
    w3 = w0 - l3 + 3.0 * G4
    x4 = x0 - 1.0 + 4.0 * G4
    y4 = y0 - 1.0 + 4.0 * G4
    z4 = z0 - 1.0 + 4.0 * G4
    w4 = w0 - 1.0 + 4.0 * G4
    ii = _simplex_wrap(i)
    jj = _simplex_wrap(j)
    kk = _simplex_wrap(k)
    ll = _simplex_wrap(l)
    gi0 = _simplex_hash4(noise, ii, jj, kk, ll, 0, 0, 0, 0)
    gi1 = _simplex_hash4(noise, ii, jj, kk, ll, i1, j1, k1, l1)
    gi2 = _simplex_hash4(noise, ii, jj, kk, ll, i2, j2, k2, l2)
    gi3 = _simplex_hash4(noise, ii, jj, kk, ll, i3, j3, k3, l3)
    gi4 = _simplex_hash4(noise, ii, jj, kk, ll, 1, 1, 1, 1)
    n0 = _simplex_corner(0.6 - x0 * x0 - y0 * y0 - z0 * z0 - w0 * w0,
                         _simplex_dot4(_SIMPLEX_GRAD4[gi0 + 1], x0, y0, z0, w0))
    n1 = _simplex_corner(0.6 - x1 * x1 - y1 * y1 - z1 * z1 - w1 * w1,
                         _simplex_dot4(_SIMPLEX_GRAD4[gi1 + 1], x1, y1, z1, w1))
    n2 = _simplex_corner(0.6 - x2 * x2 - y2 * y2 - z2 * z2 - w2 * w2,
                         _simplex_dot4(_SIMPLEX_GRAD4[gi2 + 1], x2, y2, z2, w2))
    n3 = _simplex_corner(0.6 - x3 * x3 - y3 * y3 - z3 * z3 - w3 * w3,
                         _simplex_dot4(_SIMPLEX_GRAD4[gi3 + 1], x3, y3, z3, w3))
    n4 = _simplex_corner(0.6 - x4 * x4 - y4 * y4 - z4 * z4 - w4 * w4,
                         _simplex_dot4(_SIMPLEX_GRAD4[gi4 + 1], x4, y4, z4, w4))
    return 27.0 * (n0 + n1 + n2 + n3 + n4)
end
