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
`Lut.setColorMap`). `count` must be non-negative and at most 6,000,000 (the
package's buffer safety limit) and the map must have at least one stop;
otherwise an `ArgumentError` is raised. A sample that falls
inside no stop interval adds no entry, and one inside two overlapping
intervals adds two, as in three.js.
"""
function lut_set_colormap!(lut::Lut, colormap::AbstractString, count::Integer=32)
    count >= 0 || throw(ArgumentError("Lut count must be non-negative, got $count"))
    count <= _GEOMETRY_MAX_BUFFER_ELEMENTS ||
        throw(ArgumentError("Lut count $count is above the $_GEOMETRY_MAX_BUFFER_ELEMENTS-color safety limit"))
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
        (hex isa Integer && typemin(Int) <= hex <= typemax(Int)) ||
            throw(ArgumentError("Lut color map colors are 0xRRGGBB integers"))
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
    n <= _GEOMETRY_MAX_BUFFER_ELEMENTS ||
        throw(ArgumentError("lut_image: $n rows are above the $_GEOMETRY_MAX_BUFFER_ELEMENTS-row safety limit"))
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
permutation table (512 entries, values 0-255); `SimplexNoise(perm)` builds a
generator from such a table and raises `ArgumentError` for any other. The
generator only reads the table, so one instance may be shared between threads.
"""
struct SimplexNoise
    perm::Vector{Int}
    function SimplexNoise(perm::AbstractVector{<:Integer})
        (length(perm) == 512 && all(p -> 0 <= p <= 255, perm)) ||
            throw(ArgumentError("SimplexNoise perm must hold 512 entries in 0:255"))
        return new(Vector{Int}(perm))
    end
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

# Checked: `perm` is a public mutable vector, so a caller can change its
# entries or length after construction.
@noinline _throw_simplex_perm() = throw(ArgumentError(
    "SimplexNoise perm was changed and no longer holds 512 entries in 0:255"))
@inline function _simplex_perm(noise::SimplexNoise, index::Int)
    perm = noise.perm
    checkbounds(Bool, perm, index + 1) || _throw_simplex_perm()
    return @inbounds perm[index + 1]
end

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

# ========================== math/MeshSurfaceSampler.js ==========================

"""
    MeshSurfaceSampler(mesh_or_geometry; weight_attribute=nothing, random=rand)

Weighted random sampler of points on the surface of a triangle mesh (three.js
addon `MeshSurfaceSampler`, `examples/jsm/math/MeshSurfaceSampler.js`). It
reads the geometry of a `Mesh` (in its local space, as three.js does) or a
`BufferGeometry`: the faces are the `n_faces` index triples, or consecutive
vertex triples when the geometry has no indices. Like three.js, the sampler
keeps the position, normal, UV, color and index arrays it finds at
construction.

Call [`sampler_build!`](@ref) before [`sampler_sample`](@ref). `random` is the
random source (three.js `setRandomGenerator`): a zero-argument function
returning numbers in `[0, 1)`, called once to pick the face and twice for the
barycentric coordinates of every sample, in that order. `weight_attribute`
(three.js `setWeightAttribute`) names a vertex attribute — `:position`,
`:normal`, `:uv` or a named attribute such as `:color` — whose first component
summed over a face's corners scales that face's area. As in three.js, a name
the geometry lacks samples by area.

As in three.js, the per-face weights and the cumulative distribution are
stored in `Float32`, so the face chosen for a given random number is the face
three.js chooses.
"""
mutable struct MeshSurfaceSampler{F,C<:Union{Nothing,AbstractVector}}
    geometry::BufferGeometry
    random::F
    positions::Vector{Float64}
    normals::Vector{Float64}
    uvs::Vector{Float64}
    colors::C
    color_item_size::Int
    indices::Vector{Int}
    indexed::Bool
    face_count::Int
    weight_attribute::Union{Nothing,Symbol}
    distribution::Vector{Float32}
end

function _sampler_face_count(geo::BufferGeometry)
    _validate_triangle_geometry_indices(geo, "MeshSurfaceSampler")
    isempty(geo.indices) || return geo.n_faces
    # MeshSurfaceSampler.js:100-101: `new Float32Array( count / 3 )` throws a
    # RangeError when the vertex count is not a multiple of three.
    rem(geo.n_vertices, 3) == 0 ||
        throw(ArgumentError("MeshSurfaceSampler: an unindexed geometry needs a multiple of three vertices, got $(geo.n_vertices)"))
    return geo.n_vertices ÷ 3
end

# The weight attribute's data and item size, or `nothing` when the geometry
# lacks it (three.js `geometry.getAttribute( name )` returns undefined).
function _sampler_weight_data(geo::BufferGeometry, name::Symbol)
    name === :position && return geo.positions, 3
    name === :normal && return isempty(geo.normals) ? nothing : (geo.normals, 3)
    name === :uv && return isempty(geo.uvs) ? nothing : (geo.uvs, 2)
    haskey(geo.attributes, name) || return nothing
    attr = geo.attributes[name]
    return attr.data, attr.item_size
end

function MeshSurfaceSampler(geometry::BufferGeometry; weight_attribute=nothing, random=rand)
    faces = _sampler_face_count(geometry)
    n = geometry.n_vertices
    isempty(geometry.normals) ||
        _vertex_attribute_cover(geometry.normals, 3, n, "MeshSurfaceSampler", "normals")
    isempty(geometry.uvs) ||
        _vertex_attribute_cover(geometry.uvs, 2, n, "MeshSurfaceSampler", "uvs")
    colors = nothing
    color_item_size = 0
    if haskey(geometry.attributes, :color)
        attr = geometry.attributes[:color]
        attr.item_size >= 3 ||
            throw(ArgumentError("MeshSurfaceSampler: the color attribute needs at least three components"))
        _vertex_attribute_cover(attr.data, attr.item_size, n, "MeshSurfaceSampler", "colors")
        colors = attr.data
        color_item_size = attr.item_size
    end
    sampler = MeshSurfaceSampler(geometry, random, geometry.positions, geometry.normals,
                                 geometry.uvs, colors, color_item_size, geometry.indices,
                                 !isempty(geometry.indices), faces, nothing, Float32[])
    weight_attribute === nothing || sampler_set_weight_attribute!(sampler, weight_attribute)
    return sampler
end

function MeshSurfaceSampler(mesh::Mesh; kwargs...)
    geometry = mesh.geometry
    geometry isa BufferGeometry ||
        throw(ArgumentError("MeshSurfaceSampler needs a mesh with a BufferGeometry"))
    return MeshSurfaceSampler(geometry; kwargs...)
end

"""
    sampler_set_weight_attribute!(sampler, name) -> sampler

Weight faces by the first component of the vertex attribute `name` (three.js
`MeshSurfaceSampler.setWeightAttribute`); `nothing` restores sampling by area.
Takes effect at the next [`sampler_build!`](@ref). As in three.js, which
looks the attribute up here and gets `undefined`, a name the geometry lacks
(including `:normal` or `:uv` on a geometry without normals or UVs) selects
sampling by area and `sampler.weight_attribute` becomes `nothing`. An
attribute that does not cover every vertex raises `ArgumentError`.
"""
function sampler_set_weight_attribute!(sampler::MeshSurfaceSampler, name::Union{Nothing,Symbol})
    if name !== nothing
        found = _sampler_weight_data(sampler.geometry, name)
        if found === nothing
            name = nothing
        else
            data, item_size = found
            _vertex_attribute_cover(data, item_size, sampler.geometry.n_vertices,
                                    "MeshSurfaceSampler", "weight attribute :$name")
        end
    end
    sampler.weight_attribute = name
    return sampler
end

# The sampler reads arrays it captured at construction, which the caller may
# have resized since. These accessors are checked unless the caller is inside
# an `@inbounds` block, which only `_sampler_fill_weights!` is, after
# `_sampler_vertex_bound` has validated every index it reads.
Base.@propagate_inbounds function _sampler_corners(sampler::MeshSurfaceSampler, face::Int)
    if sampler.indexed
        base = 3face
        return sampler.indices[base + 1], sampler.indices[base + 2], sampler.indices[base + 3]
    end
    return 3face + 1, 3face + 2, 3face + 3
end

Base.@propagate_inbounds function _sampler_vec3(data::AbstractVector, item_size::Int, vertex::Int)
    base = (vertex - 1) * item_size
    return Float64(data[base + 1]), Float64(data[base + 2]), Float64(data[base + 3])
end

@noinline _throw_sampler_stale(label::String) = throw(ArgumentError(
    "MeshSurfaceSampler: the $label no longer cover the faces; construct a new sampler " *
    "after changing the geometry"))

# The number of vertices the faces reference, after checking that every array
# the sampler captured still covers them (the caller may have changed the
# geometry's arrays in place since the sampler was constructed).
function _sampler_vertex_bound(sampler::MeshSurfaceSampler)
    faces = sampler.face_count
    if sampler.indexed
        indices = sampler.indices
        length(indices) >= 3faces || _throw_sampler_stale("indices")
        low, bound = typemax(Int), 0
        # Branch-free so the loop vectorizes; the range was checked above.
        @inbounds for k in 1:3faces
            index = indices[k]
            low = min(low, index)
            bound = max(bound, index)
        end
        faces == 0 || low >= 1 || _throw_sampler_stale("indices")
    else
        bound = 3faces
    end
    length(sampler.positions) >= 3bound || _throw_sampler_stale("positions")
    isempty(sampler.normals) || length(sampler.normals) >= 3bound || _throw_sampler_stale("normals")
    isempty(sampler.uvs) || length(sampler.uvs) >= 2bound || _throw_sampler_stale("uvs")
    sampler.colors === nothing || length(sampler.colors) >= sampler.color_item_size * bound ||
        _throw_sampler_stale("colors")
    return bound
end

# The per-sample form of `_sampler_vertex_bound` for one face's corners.
@inline function _sampler_check_corners(sampler::MeshSurfaceSampler, i0::Int, i1::Int, i2::Int)
    min(i0, i1, i2) >= 1 || _throw_sampler_stale("indices")
    bound = max(i0, i1, i2)
    length(sampler.positions) >= 3bound || _throw_sampler_stale("positions")
    isempty(sampler.normals) || length(sampler.normals) >= 3bound || _throw_sampler_stale("normals")
    isempty(sampler.uvs) || length(sampler.uvs) >= 2bound || _throw_sampler_stale("uvs")
    sampler.colors === nothing || length(sampler.colors) >= sampler.color_item_size * bound ||
        _throw_sampler_stale("colors")
    return nothing
end

# Triangle.getArea: |(c - b) × (a - b)| * 0.5 (Triangle.js:321-327).
@inline function _sampler_area(a, b, c)
    v0x, v0y, v0z = c[1] - b[1], c[2] - b[2], c[3] - b[3]
    v1x, v1y, v1z = a[1] - b[1], a[2] - b[2], a[3] - b[3]
    x = v0y * v1z - v0z * v1y
    y = v0z * v1x - v0x * v1z
    z = v0x * v1y - v0y * v1x
    return sqrt(x * x + y * y + z * z) * 0.5
end

function _sampler_fill_weights!(distribution::Vector{Float32}, sampler::MeshSurfaceSampler,
                                weights, weight_size::Int)
    positions = sampler.positions
    cumulative = 0.0
    @inbounds for face in 0:(sampler.face_count - 1)
        i0, i1, i2 = _sampler_corners(sampler, face)
        weight = 1.0
        if weights !== nothing
            weight = Float64(weights[(i0 - 1) * weight_size + 1]) +
                     Float64(weights[(i1 - 1) * weight_size + 1]) +
                     Float64(weights[(i2 - 1) * weight_size + 1])
        end
        weight *= _sampler_area(_sampler_vec3(positions, 3, i0), _sampler_vec3(positions, 3, i1),
                                _sampler_vec3(positions, 3, i2))
        isnan(weight) &&
            throw(ArgumentError("MeshSurfaceSampler: face $(face + 1) has a NaN weight"))
        # MeshSurfaceSampler.js:101-149: Float32Array face weights, a Float64
        # running total, and a Float32Array cumulative distribution.
        cumulative += Float64(Float32(weight))
        distribution[face + 1] = Float32(cumulative)
    end
    return distribution
end

"""
    sampler_build!(sampler) -> sampler

Compute the cumulative face-weight distribution (three.js
`MeshSurfaceSampler.build`): each face's weight is its area times, with a
weight attribute, the sum of that attribute's first component over its three
corners. A face whose weight is NaN raises `ArgumentError`, as do arrays of
the geometry that were shrunk in place since the sampler was constructed.
"""
function sampler_build!(sampler::MeshSurfaceSampler)
    bound = _sampler_vertex_bound(sampler)
    distribution = Vector{Float32}(undef, sampler.face_count)
    name = sampler.weight_attribute
    found = name === nothing ? nothing : _sampler_weight_data(sampler.geometry, name)
    if found === nothing
        # No weight attribute, or one removed from the geometry since it was set.
        _sampler_fill_weights!(distribution, sampler, nothing, 0)
    else
        data, item_size = found
        _vertex_attribute_cover(data, item_size, bound, "MeshSurfaceSampler",
                                "weight attribute :$name")
        _sampler_fill_weights!(distribution, sampler, data, item_size)
    end
    sampler.distribution = distribution
    return sampler
end

# MeshSurfaceSampler.js:196-228, with 0-based `start`, `end` and `mid`.
@inline function _sampler_binary_search(dist::Vector{Float32}, x::Float64)
    lo = 0
    hi = length(dist) - 1
    @inbounds while lo <= hi
        mid = (lo + hi + 1) >> 1  # Math.ceil( ( start + end ) / 2 ) for start + end >= -1
        if mid == 0 || (dist[mid] <= x && dist[mid + 1] > x)
            return mid
        elseif x < dist[mid + 1]
            hi = mid - 1
        else
            lo = mid + 1
        end
    end
    return -1
end

# Vector3.set( 0, 0, 0 ).addScaledVector( a, u ).addScaledVector( b, v )
# .addScaledVector( c, w ), in that order.
@inline _sampler_interpolate(p, q, r, u, v, w) =
    Vec3(0.0 + p[1] * u + q[1] * v + r[1] * w,
         0.0 + p[2] * u + q[2] * v + r[2] * w,
         0.0 + p[3] * u + q[3] * v + r[3] * w)

@noinline _throw_sampler_random(r) = throw(ArgumentError(
    "MeshSurfaceSampler random() must return a real number, got $(typeof(r))"))

@inline function _sampler_random(sampler::MeshSurfaceSampler)
    r = sampler.random()
    r isa Real || _throw_sampler_random(r)
    return Float64(r)
end

@noinline _throw_sampler_no_face() = throw(ArgumentError(
    "sampler_sample found no face: the total weight is zero, negative or not finite " *
    "(three.js returns NaN), or the sampler has no faces or was not built"))

"""
    sampler_sample(sampler; color=Color3(1.0, 1.0, 1.0), uv=Vec2(0.0, 0.0))
        -> (position::Vec3{Float64}, normal::Vec3{Float64}, color::Color3{Float64}, uv::Vec2{Float64})

Draw one weighted random point on the surface (three.js
`MeshSurfaceSampler.sample`). The face is found by three.js's binary search
over the cumulative distribution with `random() * total`; then `u, v` are
drawn and reflected when `u + v > 1`, and the point is
`u * a + v * b + (1 - (u + v)) * c`. The normal interpolates the vertex
normals and is normalized; without vertex normals it is the face normal.
`color` and `uv` interpolate the `:color` attribute and the UVs; when the
geometry lacks them the given defaults are returned unchanged, as three.js
leaves its targets untouched. Sampling an unbuilt sampler, a geometry without
faces, or a distribution with zero, negative or non-finite total weight
raises `ArgumentError` where three.js produces NaN, as does a `random()` that
returns something other than a real number.
"""
function sampler_sample(sampler::MeshSurfaceSampler; color::Color3=Color3(1.0, 1.0, 1.0),
                        uv::Vec2=Vec2(0.0, 0.0))
    dist = sampler.distribution
    total = isempty(dist) ? NaN : Float64(@inbounds dist[end])
    face = _sampler_binary_search(dist, _sampler_random(sampler) * total)
    face < 0 && _throw_sampler_no_face()
    u0 = _sampler_random(sampler)
    v0 = _sampler_random(sampler)
    u, v = u0 + v0 > 1 ? (1 - u0, 1 - v0) : (u0, v0)
    w = 1 - (u + v)
    sampler.indexed && length(sampler.indices) < 3face + 3 && _throw_sampler_stale("indices")
    i0, i1, i2 = _sampler_corners(sampler, face)
    _sampler_check_corners(sampler, i0, i1, i2)
    a = _sampler_vec3(sampler.positions, 3, i0)
    b = _sampler_vec3(sampler.positions, 3, i1)
    c = _sampler_vec3(sampler.positions, 3, i2)
    interpolate(p, q, r) = _sampler_interpolate(p, q, r, u, v, w)
    position = interpolate(a, b, c)
    if isempty(sampler.normals)
        # Triangle.getNormal (Triangle.js:66-80).
        tx, ty, tz = c[1] - b[1], c[2] - b[2], c[3] - b[3]
        sx, sy, sz = a[1] - b[1], a[2] - b[2], a[3] - b[3]
        nx = ty * sz - tz * sy
        ny = tz * sx - tx * sz
        nz = tx * sy - ty * sx
        length_sq = nx * nx + ny * ny + nz * nz
        if length_sq > 0
            inverse = 1 / sqrt(length_sq)
            normal = Vec3(nx * inverse, ny * inverse, nz * inverse)
        else
            normal = Vec3(0.0, 0.0, 0.0)
        end
    else
        raw = interpolate(_sampler_vec3(sampler.normals, 3, i0), _sampler_vec3(sampler.normals, 3, i1),
                          _sampler_vec3(sampler.normals, 3, i2))
        # Vector3.normalize: multiplyScalar( 1 / ( length() || 1 ) ).
        len = sqrt(raw.x * raw.x + raw.y * raw.y + raw.z * raw.z)
        inverse = 1 / (iszero(len) || isnan(len) ? 1.0 : len)
        normal = Vec3(raw.x * inverse, raw.y * inverse, raw.z * inverse)
    end
    colors = sampler.colors
    out_color = Color3{Float64}(Float64(color.r), Float64(color.g), Float64(color.b))
    if colors !== nothing
        k = sampler.color_item_size
        rgb = interpolate(_sampler_vec3(colors, k, i0), _sampler_vec3(colors, k, i1),
                          _sampler_vec3(colors, k, i2))
        out_color = Color3(rgb.x, rgb.y, rgb.z)
    end
    out_uv = Vec2{Float64}(Float64(uv.x), Float64(uv.y))
    if !isempty(sampler.uvs)
        uvs = sampler.uvs
        ua, va = uvs[2i0 - 1], uvs[2i0]
        ub, vb = uvs[2i1 - 1], uvs[2i1]
        uc, vc = uvs[2i2 - 1], uvs[2i2]
        out_uv = Vec2(0.0 + ua * u + ub * v + uc * w, 0.0 + va * u + vb * v + vc * w)
    end
    return (position=position, normal=normal, color=out_color, uv=out_uv)
end

# ========================== utils/BufferGeometryUtils.js ==========================

"""
    merge_attributes(attributes) -> BufferAttribute

Concatenate the data of several attributes into one (three.js
`BufferGeometryUtils.mergeAttributes`). Every attribute must have the same
`item_size`, element type and `normalized` flag, which the result keeps;
where three.js logs an error and returns `null` (or throws, for an empty
list), this raises `ArgumentError`.
"""
function merge_attributes(attributes::AbstractVector{<:BufferAttribute})
    isempty(attributes) && throw(ArgumentError("merge_attributes needs at least one attribute"))
    first_attr = first(attributes)
    T = eltype(first_attr.data)
    item_size = first_attr.item_size
    total = 0
    for attr in attributes
        eltype(attr.data) === T ||
            throw(ArgumentError("merge_attributes: element types differ ($T and $(eltype(attr.data)))"))
        attr.item_size == item_size ||
            throw(ArgumentError("merge_attributes: item sizes differ ($item_size and $(attr.item_size))"))
        attr.normalized == first_attr.normalized ||
            throw(ArgumentError("merge_attributes: normalized flags differ"))
        total = _geometry_checked_add(total, length(attr.data), "merge_attributes length")
    end
    data = Vector{T}(undef, total)
    offset = 1
    for attr in attributes
        copyto!(data, offset, attr.data, 1, length(attr.data))
        offset += length(attr.data)
    end
    return BufferAttribute(data, item_size, first_attr.normalized)
end

"""
    interleave_attributes(attributes) -> (array, stride, offsets, item_sizes)

Interleave attributes into one packed buffer (three.js
`BufferGeometryUtils.interleaveAttributes`). Diff3D geometries store each
attribute in its own array and have no interleaved attribute type, so the
result is the packed representation three.js's `InterleavedBuffer` holds:
`array` (element type of the inputs), the `stride` (sum of the item sizes),
and for attribute `j` its 0-based `offsets[j]` within a stride and
`item_sizes[j]`. Component `k` of vertex `i` of attribute `j` is
`array[(i - 1) * stride + offsets[j] + k]`. Convert back with
[`deinterleave_attribute`](@ref) or [`deinterleave_geometry!`](@ref).

All attributes must have the same element type, the same vertex count and at
most four components (three.js copies through `getX`..`getW`); an empty list
or any other mismatch raises `ArgumentError`. The packed buffer has no
`normalized` flag, so a normalized attribute also raises `ArgumentError`.
"""
function interleave_attributes(attributes::AbstractVector{<:BufferAttribute})
    isempty(attributes) && throw(ArgumentError("interleave_attributes needs at least one attribute"))
    T = eltype(first(attributes).data)
    count = -1
    stride = 0
    for attr in attributes
        eltype(attr.data) === T ||
            throw(ArgumentError("interleave_attributes: element types differ ($T and $(eltype(attr.data)))"))
        attr.normalized &&
            throw(ArgumentError("interleave_attributes cannot pack a normalized attribute"))
        1 <= attr.item_size <= 4 ||
            throw(ArgumentError("interleave_attributes supports 1 to 4 components, got $(attr.item_size)"))
        rem(length(attr.data), attr.item_size) == 0 ||
            throw(ArgumentError("interleave_attributes: attribute data length must be a multiple of its item size"))
        n = length(attr.data) ÷ attr.item_size
        count < 0 && (count = n)
        n == count ||
            throw(ArgumentError("interleave_attributes: vertex counts differ ($count and $n)"))
        stride += attr.item_size
    end
    array = Vector{T}(undef, _geometry_checked_mul(count, stride, "interleave_attributes length"))
    offsets = Vector{Int}(undef, length(attributes))
    item_sizes = Vector{Int}(undef, length(attributes))
    offset = 0
    for (j, attr) in enumerate(attributes)
        k = attr.item_size
        offsets[j] = offset
        item_sizes[j] = k
        src = attr.data
        @inbounds for i in 0:(count - 1), c in 1:k
            array[i * stride + offset + c] = src[i * k + c]
        end
        offset += k
    end
    return (array=array, stride=stride, offsets=offsets, item_sizes=item_sizes)
end

"""
    deinterleave_attribute(array, stride, offset, item_size) -> BufferAttribute
    deinterleave_attribute(packed, j) -> BufferAttribute

Copy one attribute out of a packed interleaved buffer (three.js
`BufferGeometryUtils.deinterleaveAttribute`): vertex `i` takes the
`item_size` elements starting after `array[(i - 1) * stride + offset]`
(`offset` is 0-based). The second form reads attribute `j` of the result of
[`interleave_attributes`](@ref). `length(array)` must be a multiple of
`stride` and the attribute must fit inside a stride; otherwise
`ArgumentError`.
"""
function deinterleave_attribute(array::AbstractVector, stride::Integer, offset::Integer,
                                item_size::Integer)
    Base.require_one_based_indexing(array)
    stride >= 1 || throw(ArgumentError("deinterleave_attribute stride must be positive"))
    1 <= item_size <= 4 ||
        throw(ArgumentError("deinterleave_attribute supports 1 to 4 components, got $item_size"))
    # Compared as `offset <= stride - item_size` so a huge offset cannot overflow.
    0 <= offset <= stride - item_size ||
        throw(ArgumentError("deinterleave_attribute: offset $offset and item size $item_size do not fit a stride of $stride"))
    rem(length(array), stride) == 0 ||
        throw(ArgumentError("deinterleave_attribute: the array length is not a multiple of the stride"))
    count = Int(length(array) ÷ stride)
    k = Int(item_size)
    count == 0 && return BufferAttribute(Vector{eltype(array)}(undef, 0), k)
    # With a vertex, stride and offset are at most length(array): Int is exact.
    s = Int(stride)
    o = Int(offset)
    data = Vector{eltype(array)}(undef, count * k)
    @inbounds for i in 0:(count - 1), c in 1:k
        data[i * k + c] = array[i * s + o + c]
    end
    return BufferAttribute(data, k)
end

# The fields of a packed buffer from `interleave_attributes`, checked.
function _packed_fields(packed::NamedTuple, context::String)
    all(name -> haskey(packed, name), (:array, :stride, :offsets, :item_sizes)) ||
        throw(ArgumentError("$context needs the (array, stride, offsets, item_sizes) result of interleave_attributes"))
    (packed.array isa AbstractVector && packed.stride isa Integer &&
     packed.offsets isa AbstractVector{<:Integer} && packed.item_sizes isa AbstractVector{<:Integer} &&
     length(packed.offsets) == length(packed.item_sizes)) ||
        throw(ArgumentError("$context: malformed packed buffer"))
    return packed.array, packed.stride, packed.offsets, packed.item_sizes
end

function deinterleave_attribute(packed::NamedTuple, j::Integer)
    array, stride, offsets, item_sizes = _packed_fields(packed, "deinterleave_attribute")
    1 <= j <= length(offsets) ||
        throw(ArgumentError("deinterleave_attribute: the buffer has $(length(offsets)) attributes, not $j"))
    return deinterleave_attribute(array, stride, offsets[j], item_sizes[j])
end

"""
    deinterleave_geometry!(geometry, packed, names) -> geometry

Give `geometry` separate attributes from a packed interleaved buffer (three.js
`BufferGeometryUtils.deinterleaveGeometry`, which replaces a geometry's
interleaved attributes with plain ones). `packed` is the result of
[`interleave_attributes`](@ref) and `names[j]` the attribute that its
attribute `j` becomes: `:position` and `:normal` (3 components) and `:uv`
(2 components) set those arrays as `Float64`, and any other name sets a
named attribute. A geometry without vertices takes its vertex count from the
buffer; otherwise the buffer must have `n_vertices` vertices. Mismatched
names, counts or item sizes raise `ArgumentError` before anything changes.
"""
function deinterleave_geometry!(geometry::BufferGeometry, packed::NamedTuple,
                                names::AbstractVector{Symbol})
    _, _, offsets, _ = _packed_fields(packed, "deinterleave_geometry!")
    length(names) == length(offsets) ||
        throw(ArgumentError("deinterleave_geometry!: $(length(names)) names for $(length(offsets)) attributes"))
    allunique(names) || throw(ArgumentError("deinterleave_geometry!: attribute names must be distinct"))
    attrs = [deinterleave_attribute(packed, j) for j in eachindex(names)]
    count = isempty(attrs) ? 0 : length(first(attrs).data) ÷ first(attrs).item_size
    vertex_count = geometry.n_vertices
    if vertex_count == 0 && :position in names
        vertex_count = count
    end
    count == vertex_count ||
        throw(ArgumentError("deinterleave_geometry!: the buffer has $count vertices, the geometry $vertex_count"))
    for (name, attr) in zip(names, attrs)
        expected = name === :position || name === :normal ? 3 : name === :uv ? 2 : attr.item_size
        attr.item_size == expected ||
            throw(ArgumentError("deinterleave_geometry!: :$name needs $expected components, got $(attr.item_size)"))
    end
    for (name, attr) in zip(names, attrs)
        if name === :position
            geometry.positions = Vector{Float64}(attr.data)
        elseif name === :normal
            geometry.normals = Vector{Float64}(attr.data)
        elseif name === :uv
            geometry.uvs = Vector{Float64}(attr.data)
        else
            geometry.attributes[name] = attr
        end
    end
    geometry.n_vertices = vertex_count
    return geometry
end

# ========================== utils/GeometryUtils.js ==========================

function _curve_point_limit(count::Integer, label::String)
    count <= _GEOMETRY_MAX_BUFFER_ELEMENTS ÷ 3 ||
        throw(ArgumentError("$label would generate $count points, above the $(_GEOMETRY_MAX_BUFFER_ELEMENTS ÷ 3)-point safety limit"))
    return nothing
end

function _hilbert2d!(out::Vector{Vec3{Float64}}, center::Vec3{Float64}, size::Float64,
                     iterations::Int, v0::Int, v1::Int, v2::Int, v3::Int)
    half = size / 2
    corners = (Vec3(center.x - half, center.y, center.z - half),
               Vec3(center.x - half, center.y, center.z + half),
               Vec3(center.x + half, center.y, center.z + half),
               Vec3(center.x + half, center.y, center.z - half))
    vec = (corners[v0 + 1], corners[v1 + 1], corners[v2 + 1], corners[v3 + 1])
    iterations -= 1
    if 0 <= iterations
        _hilbert2d!(out, vec[1], half, iterations, v0, v3, v2, v1)
        _hilbert2d!(out, vec[2], half, iterations, v0, v1, v2, v3)
        _hilbert2d!(out, vec[3], half, iterations, v0, v1, v2, v3)
        _hilbert2d!(out, vec[4], half, iterations, v2, v1, v0, v3)
    else
        append!(out, vec)
    end
    return out
end

function _corner_indices(indices, n::Int, label::String)
    length(indices) == n || throw(ArgumentError("$label takes $n corner indices"))
    all(v -> v isa Integer && 0 <= v < n, indices) ||
        throw(ArgumentError("$label corner indices must be integers in 0:$(n - 1)"))
    return Int.(Tuple(indices))
end

"""
    hilbert2d(center=Vec3(0.0, 0.0, 0.0), size=10, iterations=1, corners=(0, 1, 2, 3))
        -> Vector{Vec3{Float64}}

Points of a 2D Hilbert curve in the XZ plane (three.js
`GeometryUtils.hilbert2D`): `4^(iterations + 1)` points for `iterations >= 0`
(4 for a negative count), of total width `size`, centred on `center`.
`corners` are three.js's `v0`-`v3`, the 0-based order of the corners
(-X-Z, -X+Z, +X+Z, +X-Z). Non-finite input, points that overflow, and
output above the geometry safety limit raise `ArgumentError`.
"""
function hilbert2d(center::Vec3=Vec3(0.0, 0.0, 0.0), size::Real=10, iterations::Integer=1,
                   corners=(0, 1, 2, 3))
    v = _corner_indices(corners, 4, "hilbert2d")
    c = Vec3(_geometry_finite_float(center.x, "hilbert2d center"),
             _geometry_finite_float(center.y, "hilbert2d center"),
             _geometry_finite_float(center.z, "hilbert2d center"))
    s = _geometry_finite_float(size, "hilbert2d size")
    # Clamped so every integer type converts and `iterations - 1` cannot wrap;
    # counts this large fail the safety limit below either way.
    it = Int(clamp(iterations, -1, 31))
    levels = max(it, 0)
    _curve_point_limit(levels >= 30 ? typemax(Int) : 4^(levels + 1), "hilbert2d")
    out = Vec3{Float64}[]
    sizehint!(out, 4^(levels + 1))
    return _curve_points_finite(_hilbert2d!(out, c, s, it, v...), "hilbert2d")
end

function _curve_points_finite(points::Vector{Vec3{Float64}}, label::String)
    all(p -> isfinite(p.x) && isfinite(p.y) && isfinite(p.z), points) ||
        throw(ArgumentError("$label points overflow Float64; reduce the size or move the center"))
    return points
end

function _hilbert3d!(out::Vector{Vec3{Float64}}, center::Vec3{Float64}, size::Float64,
                     iterations::Int, v::NTuple{8,Int})
    half = size / 2
    x, y, z = center.x, center.y, center.z
    corners = (Vec3(x - half, y + half, z - half), Vec3(x - half, y + half, z + half),
               Vec3(x - half, y - half, z + half), Vec3(x - half, y - half, z - half),
               Vec3(x + half, y - half, z - half), Vec3(x + half, y - half, z + half),
               Vec3(x + half, y + half, z + half), Vec3(x + half, y + half, z - half))
    vec = ntuple(k -> corners[v[k] + 1], 8)
    iterations -= 1
    if iterations >= 0
        v0, v1, v2, v3, v4, v5, v6, v7 = v
        # GeometryUtils.js:105-114 corner orders of the eight sub-cubes.
        _hilbert3d!(out, vec[1], half, iterations, (v0, v3, v4, v7, v6, v5, v2, v1))
        _hilbert3d!(out, vec[2], half, iterations, (v0, v7, v6, v1, v2, v5, v4, v3))
        _hilbert3d!(out, vec[3], half, iterations, (v0, v7, v6, v1, v2, v5, v4, v3))
        _hilbert3d!(out, vec[4], half, iterations, (v2, v3, v0, v1, v6, v7, v4, v5))
        _hilbert3d!(out, vec[5], half, iterations, (v2, v3, v0, v1, v6, v7, v4, v5))
        _hilbert3d!(out, vec[6], half, iterations, (v4, v3, v2, v5, v6, v1, v0, v7))
        _hilbert3d!(out, vec[7], half, iterations, (v4, v3, v2, v5, v6, v1, v0, v7))
        _hilbert3d!(out, vec[8], half, iterations, (v6, v5, v2, v1, v0, v3, v4, v7))
    else
        append!(out, vec)
    end
    return out
end

"""
    hilbert3d(center=Vec3(0.0, 0.0, 0.0), size=10, iterations=1, corners=(0, 1, ..., 7))
        -> Vector{Vec3{Float64}}

Points of a 3D Hilbert curve (three.js `GeometryUtils.hilbert3D`):
`8^(iterations + 1)` points for `iterations >= 0` (8 for a negative count) in
a cube of edge `size` centred on `center`. `corners` are three.js's
`v0`-`v7`, the 0-based order of the cube corners (-X+Y-Z, -X+Y+Z, -X-Y+Z,
-X-Y-Z, +X-Y-Z, +X-Y+Z, +X+Y+Z, +X+Y-Z). Non-finite input, points that
overflow, and output above the geometry safety limit raise `ArgumentError`.
"""
function hilbert3d(center::Vec3=Vec3(0.0, 0.0, 0.0), size::Real=10, iterations::Integer=1,
                   corners=(0, 1, 2, 3, 4, 5, 6, 7))
    v = _corner_indices(corners, 8, "hilbert3d")
    c = Vec3(_geometry_finite_float(center.x, "hilbert3d center"),
             _geometry_finite_float(center.y, "hilbert3d center"),
             _geometry_finite_float(center.z, "hilbert3d center"))
    s = _geometry_finite_float(size, "hilbert3d size")
    it = Int(clamp(iterations, -1, 21))  # see hilbert2d
    levels = max(it, 0)
    _curve_point_limit(levels >= 20 ? typemax(Int) : 8^(levels + 1), "hilbert3d")
    out = Vec3{Float64}[]
    sizehint!(out, 8^(levels + 1))
    return _curve_points_finite(_hilbert3d!(out, c, s, it, v), "hilbert3d")
end

# GeometryUtils.js:201-208, the L-system expanded four times.
const _GOSPER_FRACTAL = let input = "A"
    rules = Dict('A' => "A+BF++BF-FA--FAFA-BF+", 'B' => "-FA+BFBF++BF+FA--FA-B")
    for _ in 1:4
        input = join(get(rules, ch, string(ch)) for ch in input)
    end
    input
end

"""
    gosper(size=1) -> Vector{Vec3{Float64}}

Points of a Gosper island curve in the XY plane (three.js
`GeometryUtils.gosper`, which returns them as a flat `[x, y, z, ...]`
array): the L-system `A -> A+BF++BF-FA--FAFA-BF+`, `B -> -FA+BFBF++BF+FA--FA-B`
expanded four times from `A` and traced from the origin with turns of 60°,
each `F` stepping `size * (cos(angle), -sin(angle))`. A non-finite `size`,
or one so large that the points overflow, raises `ArgumentError`.
"""
function gosper(size::Real=1)
    s = _geometry_finite_float(size, "gosper size")
    step_angle = π / 3
    x = 0.0
    y = 0.0
    angle = 0.0
    points = [Vec3(0.0, 0.0, 0.0)]
    for ch in _GOSPER_FRACTAL
        if ch == '+'
            angle += step_angle
        elseif ch == '-'
            angle -= step_angle
        elseif ch == 'F'
            x += s * cos(angle)
            y += -s * sin(angle)
            push!(points, Vec3(x, y, 0.0))
        end
    end
    return _curve_points_finite(points, "gosper")
end

# ========================== utils/SortUtils.js ==========================

# JavaScript `value >>> 0` (ToUint32) of a sort key.
@inline _js_uint32(x::Unsigned) = x % UInt32
@inline _js_uint32(x::Signed) = x % UInt32
@inline function _js_uint32(x::Real)
    f = Float64(x)
    isfinite(f) || return UInt32(0)
    return UInt32(mod(trunc(f), 4294967296.0))
end
@inline _js_uint32(x) = throw(ArgumentError("radix_sort! keys must be real numbers, got $(typeof(x))"))

# SortUtils.js:113-142.
function _radix_insertion!(arr, aux, get::G, reversed::Bool, depth::Int, start::Int, len::Int) where {G}
    a, b = iseven(depth) ? (arr, aux) : (aux, arr)
    @inbounds for j in (start + 1):(start + len - 1)
        p = a[j + 1]
        t = _js_uint32(get(p))
        i = j
        while i > start
            k = _js_uint32(get(a[i]))
            if reversed ? k < t : k > t
                a[i + 1] = a[i]
                i -= 1
            else
                break
            end
        end
        a[i + 1] = p
    end
    if isodd(depth)
        @inbounds for i in start:(start + len - 1)
            b[i + 1] = a[i + 1]
        end
    end
    return nothing
end

# SortUtils.js:144-171, with bins[:, d + 1] the three.js `bins[ d ]`.
function _radix_block!(arr, aux, get::G, reversed::Bool, bins::Matrix{UInt32}, depth::Int,
                       start::Int, len::Int) where {G}
    a, b = iseven(depth) ? (arr, aux) : (aux, arr)
    shift = (3 - depth) << 3
    stop = start + len
    cache = depth + 1
    bin = depth + 2
    @inbounds begin
        for j in 1:256
            bins[j, bin] = 0
        end
        for j in start:(stop - 1)
            k = (_js_uint32(get(a[j + 1])) >> shift) & 0xff
            bins[k + 1, bin] += 1
        end
        if reversed
            for j in 255:-1:1
                bins[j, bin] += bins[j + 1, bin]
            end
        else
            for j in 2:256
                bins[j, bin] += bins[j - 1, bin]
            end
        end
        for j in 1:256
            bins[j, cache] = bins[j, bin]
        end
        for j in (stop - 1):-1:start
            k = (_js_uint32(get(a[j + 1])) >> shift) & 0xff
            bins[k + 1, bin] -= 1
            b[start + Int(bins[k + 1, bin]) + 1] = a[j + 1]
        end
    end
    depth == 3 && return nothing
    prev = 0
    for j in (reversed ? (255:-1:0) : (0:255))
        cur = Int(@inbounds bins[j + 1, cache])
        diff = cur - prev
        if diff != 0
            if diff > 32
                _radix_block!(arr, aux, get, reversed, bins, depth + 1, start + prev, diff)
            else
                _radix_insertion!(arr, aux, get, reversed, depth + 1, start + prev, diff)
            end
            prev = cur
        end
    end
    return nothing
end

"""
    radix_sort!(array; aux=nothing, get=identity, reversed=false) -> array

Sort `array` in place by the unsigned 32-bit keys `get(element)` with
three.js's hybrid radix sort (`SortUtils.radixSort`): four 8-bit passes from
the most significant byte, with insertion sort for buckets of at most 32
elements. The sort is stable, so elements with equal keys keep their order,
and the result is the order three.js produces. `reversed=true` sorts by
descending key. Keys are converted as JavaScript's `key >>> 0` does
(integers modulo 2^32, other reals truncated first, NaN and infinities to 0).
`aux` is a scratch vector of at least `length(array)` elements whose element
type can hold the array's elements unchanged (three.js `options.aux`); by
default one is allocated. The array and `aux` must use 1-based indexing and
must not share memory; otherwise `ArgumentError`.
"""
function radix_sort!(array::AbstractVector; aux=nothing, get=identity, reversed::Bool=false)
    Base.require_one_based_indexing(array)
    n = length(array)
    buffer = aux === nothing ? similar(array, n) : aux
    buffer isa AbstractVector ||
        throw(ArgumentError("radix_sort! aux must be a vector"))
    Base.require_one_based_indexing(buffer)
    length(buffer) >= n ||
        throw(ArgumentError("radix_sort! aux has $(length(buffer)) elements for $n"))
    # Elements pass through `aux` and back, so it must hold them unchanged.
    eltype(array) <: eltype(buffer) ||
        throw(ArgumentError("radix_sort! aux element type $(eltype(buffer)) cannot hold $(eltype(array)) elements"))
    (buffer === array || Base.mightalias(array, buffer)) &&
        throw(ArgumentError("radix_sort! aux must not share memory with the array"))
    bins = zeros(UInt32, 256, 5)
    _radix_block!(array, buffer, get, reversed, bins, 0, 0, n)
    return array
end

# ========================== utils/CameraUtils.js ==========================

# Vector3.normalize: divideScalar( length() || 1 ).
@inline function _threejs_normalize(v::Vec3{Float64})
    len = sqrt(v.x * v.x + v.y * v.y + v.z * v.z)
    inverse = 1 / (iszero(len) || isnan(len) ? 1.0 : len)
    return Vec3(v.x * inverse, v.y * inverse, v.z * inverse)
end

"""
    frame_corners!(camera::PerspectiveCamera, bottom_left, bottom_right, top_left;
                   estimate_view_frustum=false) -> camera

Orient `camera` and give it the off-axis projection that exactly frames the
rectangle with the given corners, seen from `camera.position` (three.js
`CameraUtils.frameCorners`). The rotation (three.js's
`setFromUnitVectors` construction) is stored in `camera.rotation` and the
camera becomes `rotation_driven`. three.js writes the projection matrix
directly; Diff3D computes projections from the camera's parameters, so the
same frustum (left, right, bottom and top at the near plane from three.js's
formulas) is encoded as a view offset over the camera's field of view and
aspect (`camera.view`, see [`set_view_offset!`](@ref)), and
`projection_matrix(camera)` reproduces three.js's matrix up to rounding.
With `estimate_view_frustum=true` the field of view is first set to
three.js's conservative estimate, converted to radians. As in three.js the
position and corners are used in the camera's parent space.

The browser export rejects cameras with a view offset, so a framed camera
renders with the CPU renderers only. The eye must lie in front of the
rectangle (three.js would produce a mirrored frustum otherwise) and the
corners must span a rectangle; otherwise `ArgumentError`.
"""
function frame_corners!(camera::PerspectiveCamera, bottom_left::Vec3, bottom_right::Vec3,
                        top_left::Vec3; estimate_view_frustum::Bool=false)
    pa = Vec3{Float64}(bottom_left.x, bottom_left.y, bottom_left.z)
    pb = Vec3{Float64}(bottom_right.x, bottom_right.y, bottom_right.z)
    pc = Vec3{Float64}(top_left.x, top_left.y, top_left.z)
    all(isfinite, (pa.x, pa.y, pa.z, pb.x, pb.y, pb.z, pc.x, pc.y, pc.z)) ||
        throw(ArgumentError("frame_corners! needs finite corners"))
    pe = camera.position
    n = camera.near
    f = camera.far
    # CameraUtils.js:41-53.
    vr = _threejs_normalize(pb - pa)
    vu = _threejs_normalize(pc - pa)
    vn = _threejs_normalize(cross(vr, vu))
    va = pa - pe
    vb = pb - pe
    vc = pc - pe
    d = -dot(va, vn)
    l = dot(vr, va) * n / d
    r = dot(vr, vb) * n / d
    b = dot(vu, va) * n / d
    t = dot(vu, vc) * n / d
    (isfinite(d) && d > 0) ||
        throw(ArgumentError("frame_corners! needs the camera in front of the rectangle (distance $d)"))
    (isfinite(l) && isfinite(r) && isfinite(b) && isfinite(t) && r > l && t > b) ||
        throw(ArgumentError("frame_corners! needs corners that span a rectangle"))
    # CameraUtils.js:56-57.
    q_up = quat_from_unit_vectors(Vec3(0.0, 1.0, 0.0), vu)
    q = quat_multiply(quat_from_unit_vectors(quat_rotate_vector(q_up, Vec3(0.0, 0.0, 1.0)), vn), q_up)
    fov = camera.fov
    if estimate_view_frustum
        # CameraUtils.js:73-76, in radians.
        fov = atan((norm(pb - pa) + norm(pc - pa)) / norm(va)) / min(1.0, camera.aspect)
        (isfinite(fov) && 0 < fov < π) ||
            throw(ArgumentError("frame_corners! estimated field of view $fov is not in (0, π)"))
    end
    # projection_matrix's off-axis frustum (cameras.jl, PerspectiveCamera.js
    # updateProjectionMatrix) solved for the view window giving l, r, b, t.
    zoom = camera.zoom
    aspect = camera.aspect
    top0 = n * tan(0.5 * fov) / zoom
    height0 = 2 * top0
    width0 = aspect * height0
    left0 = -0.5 * width0
    skew = camera.film_offset
    skew_shift = iszero(skew) ? 0.0 :
                 n * skew / (camera.film_gauge * min(aspect, 1.0))
    full_width = aspect
    full_height = 1.0
    view = _camera_view(:PerspectiveCamera, full_width, full_height,
                        (l - skew_shift - left0) * full_width / width0,
                        (top0 - t) * full_height / height0,
                        (r - l) * full_width / width0,
                        (t - b) * full_height / height0)
    camera.fov = fov
    camera.view = view
    camera.rotation = euler_from_quaternion(q, camera.rotation.order)
    camera.rotation_driven = true
    return camera
end

# ========================== utils/SceneUtils.js ==========================

struct _ObjectTraversal{V}
    root::AbstractObject3D
end

"""
    traverse_generator(object)
    traverse_visible_generator(object)
    traverse_ancestors_generator(object)

Lazy iterators over a scene graph (three.js `SceneUtils.traverseGenerator`,
`traverseVisibleGenerator` and `traverseAncestorsGenerator`):
`traverse_generator` yields `object` and then its descendants depth first in
child order, as [`traverse`](@ref) visits them; `traverse_visible_generator`
does the same but skips every invisible node with its subtree; and
`traverse_ancestors_generator` yields the parent of `object`, its parent, and
so on to the root. As with the three.js generators, a node's children are read
when the iteration moves past that node, so the loop body may change them.
"""
traverse_generator(object::AbstractObject3D) = _ObjectTraversal{false}(object)
@doc (@doc traverse_generator)
traverse_visible_generator(object::AbstractObject3D) = _ObjectTraversal{true}(object)

Base.IteratorSize(::Type{<:_ObjectTraversal}) = Base.SizeUnknown()
Base.eltype(::Type{<:_ObjectTraversal}) = AbstractObject3D

# State: pending (node, expand) entries; `expand` pushes the node's children.
function Base.iterate(it::_ObjectTraversal{V},
                      stack::Vector{Tuple{AbstractObject3D,Bool}}=
                          Tuple{AbstractObject3D,Bool}[(it.root, false)]) where {V}
    while !isempty(stack)
        node, expand = pop!(stack)
        if expand
            children = get_children(node)
            for i in length(children):-1:1
                push!(stack, (children[i], false))
            end
            continue
        end
        V && !is_visible(node) && continue
        push!(stack, (node, true))
        return node, stack
    end
    return nothing
end

struct _AncestorTraversal
    object::AbstractObject3D
end

@doc (@doc traverse_generator)
traverse_ancestors_generator(object::AbstractObject3D) = _AncestorTraversal(object)

Base.IteratorSize(::Type{_AncestorTraversal}) = Base.SizeUnknown()
Base.eltype(::Type{_AncestorTraversal}) = AbstractObject3D

function Base.iterate(it::_AncestorTraversal, node::AbstractObject3D=it.object)
    parent = get_parent(node)
    parent === nothing && return nothing
    return parent, parent
end

# Object3D.copy (Object3D.js:1605-1652) into a Group: the transform, name,
# visibility, render order, layers, `up`, `pivot`, user data and animations
# (the group keeps its uuid); then a clone of each child.
function _group_copy_object!(group::Group, source::AbstractObject3D)
    group.name = source.name
    group.position = get_position(source)
    group.rotation = get_rotation(source)
    group.scale = get_scale(source)
    group.visible = is_visible(source)
    hasproperty(source, :render_order) && (group.render_order = source.render_order)
    _copy_object_layers!(group, source)
    _copy_object3d_state!(group, source)
    _copy_object_children!(group, source, true)
    return group
end

@inline function _euler_from_matrix_rotation(q::Quaternion)
    # Object3D.quaternion -> rotation (Euler.setFromQuaternion, order XYZ).
    return euler_from_quaternion(q, :XYZ)
end

"""
    create_meshes_from_instanced_mesh(instanced::InstancedMesh) -> Group

A `Group` with one `Mesh` per instance (three.js
`SceneUtils.createMeshesFromInstancedMesh`): each mesh shares the geometry
and material and takes the decomposed instance matrix as its position,
rotation and scale. As in three.js, the group then copies the instanced
mesh's own transform, name, visibility, render order, layers, `up`, `pivot`,
user data and animations and receives a clone of each of its children;
instance colors are not carried over.
"""
function create_meshes_from_instanced_mesh(instanced::InstancedMesh)
    _validate_instanced_mesh(instanced, "create_meshes_from_instanced_mesh")
    group = Group()
    for matrix in instanced.instance_matrices
        mesh = Mesh(instanced.geometry, instanced.material)
        position, quaternion, scale = mat4_decompose(matrix)
        mesh.position = position
        mesh.rotation = _euler_from_matrix_rotation(quaternion)
        mesh.scale = scale
        add!(group, mesh)
    end
    return _group_copy_object!(group, instanced)
end

const _MORPH_ATTRIBUTE_PREFIXES = ("morphPosition", "morphNormal", "morphTangent")

"""
    create_meshes_from_multi_material_mesh(mesh::Mesh) -> Group

Split a mesh whose `material` is a vector into one `Mesh` per draw group
(three.js `SceneUtils.createMeshesFromMultiMaterialMesh`). As in three.js the
mesh's geometry is first reordered in place by [`merge_groups!`](@ref); each
merged group then becomes an unindexed geometry holding its corners'
positions, normals, UVs and named vertex attributes (morph targets are not
carried, as three.js copies only `geometry.attributes`), drawn with
`mesh.material[material_index + 1]`. The group copies the mesh's transform,
name, visibility, render order, layers, `up`, `pivot`, user data and
animations and a clone of each child. A mesh
with a single material is returned unchanged, as three.js does. A group whose
material index has no material gets a new `MeshBasicMaterial()`, as three.js
`new Mesh( geometry, undefined )` falls back to its default material.
"""
function create_meshes_from_multi_material_mesh(mesh::Mesh)
    materials = mesh.material
    materials isa AbstractVector || return mesh
    geometry = mesh.geometry
    geometry isa BufferGeometry ||
        throw(ArgumentError("create_meshes_from_multi_material_mesh needs a BufferGeometry"))
    # SceneUtils.js:71-76: Group.copy( mesh ) (children clones first), then mergeGroups.
    object = _group_copy_object!(Group(), mesh)
    merge_groups!(geometry)
    n = geometry.n_vertices
    isempty(geometry.normals) ||
        _vertex_attribute_cover(geometry.normals, 3, n, "create_meshes_from_multi_material_mesh", "normals")
    isempty(geometry.uvs) ||
        _vertex_attribute_cover(geometry.uvs, 2, n, "create_meshes_from_multi_material_mesh", "uvs")
    names = [name for name in keys(geometry.attributes)
             if !any(prefix -> startswith(String(name), prefix), _MORPH_ATTRIBUTE_PREFIXES)]
    for name in names
        attr = geometry.attributes[name]
        _vertex_attribute_cover(attr.data, attr.item_size, n,
                                "create_meshes_from_multi_material_mesh", "attribute $name")
    end
    for (start, count, material_index) in geometry.groups
        entries = view(geometry.indices, (3 * (start - 1) + 1):(3 * (start - 1 + count)))
        m = length(entries)
        attributes = Dict{Symbol,BufferAttribute}()
        for name in names
            attr = geometry.attributes[name]
            attributes[name] = BufferAttribute(_gather_vertex_data(attr.data, attr.item_size, entries),
                                               attr.item_size)
        end
        part = BufferGeometry(_gather_vertex_data(geometry.positions, 3, entries),
                              isempty(geometry.normals) ? Float64[] :
                                  _gather_vertex_data(geometry.normals, 3, entries),
                              isempty(geometry.uvs) ? Float64[] :
                                  _gather_vertex_data(geometry.uvs, 2, entries),
                              collect(1:m), m, count, attributes)
        material = checkbounds(Bool, materials, material_index + 1) ?
                   materials[material_index + 1] : MeshBasicMaterial()
        add!(object, Mesh(part, material))
    end
    return object
end

"""
    create_multi_material_object(geometry, materials) -> Group

A `Group` with one `Mesh` per material, all sharing `geometry` (three.js
`SceneUtils.createMultiMaterialObject`).
"""
function create_multi_material_object(geometry, materials::AbstractVector)
    group = Group()
    for material in materials
        add!(group, Mesh(geometry, material))
    end
    return group
end

# Sprite.js:32-46: the shared quad's four corner positions.
const _SPRITE_QUAD = (Vec3(-0.5, -0.5, 0.0), Vec3(0.5, -0.5, 0.0), Vec3(0.5, 0.5, 0.0),
                      Vec3(-0.5, 0.5, 0.0))

_reduce_object_vertices(f, value, ::AbstractObject3D) = value

function _reduce_object_vertices(f, value, sprite::Sprite)
    world = compute_world_matrix(sprite)
    for corner in _SPRITE_QUAD
        value = f(value, mat4_transform_point(world, corner))
    end
    return value
end

function _reduce_object_vertices(f, value,
                                 object::Union{LineObject,LineSegments,LineLoop,PointsObject})
    geometry = object.geometry
    geometry isa BufferGeometry || return value
    _validate_geometry_vertices(geometry, "reduce_vertices")
    world = compute_world_matrix(object)
    p = geometry.positions
    for v in 1:geometry.n_vertices
        value = f(value, mat4_transform_point(world, Vec3(p[3v - 2], p[3v - 1], p[3v])))
    end
    return value
end

# Mesh.getVertexPosition (Mesh.js:154-194): morph targets, then skinning;
# a skinned vertex stays in the mesh's bind space (no world matrix).
function _reduce_object_vertices(f, value, object::Union{Mesh,InstancedMesh,SkinnedMesh})
    geometry = object.geometry
    geometry isa BufferGeometry || return value
    _validate_geometry_vertices(geometry, "reduce_vertices")
    influences = hasproperty(object, :morph_target_influences) ?
                 object.morph_target_influences : Float64[]
    _validate_morph_influences(influences)
    _validate_morph_position_targets(geometry, influences)
    skin = object isa SkinnedMesh ? _morphed_skin_palette(object) : nothing
    world = object isa SkinnedMesh ? Mat4() : compute_world_matrix(object)
    for v in 1:geometry.n_vertices
        p = _morphed_vertex(geometry.positions, geometry, influences, _morph_position_symbol, v)
        if skin === nothing
            p = mat4_transform_point(world, p)
        else
            p = _morphed_bone_transform(object, skin, v, p)
        end
        value = f(value, p)
    end
    return value
end

"""
    reduce_vertices(object, f, initial)

Fold `f(value, vertex)` over the vertices of every visible object with a
geometry in the subtree of `object` (three.js `SceneUtils.reduceVertices`),
starting from `initial`, and return the result. Vertices of meshes include
their morph targets and are in world space; the vertices of a `SkinnedMesh`
are skinned in its bind space and, as in three.js, not transformed by its
world matrix. Lines, points and sprites (whose quad is three.js's shared
sprite geometry) contribute their world-space positions.
"""
function reduce_vertices(object::AbstractObject3D, f, initial)
    value = initial
    for node in traverse_visible_generator(object)
        value = _reduce_object_vertices(f, value, node)
    end
    return value
end

# A comparator result as Array.prototype.sort reads it (a number; NaN acts
# as 0 because `NaN < 0` is false).
@inline _instance_order(x::Real) = x
@noinline _instance_order(x) = throw(ArgumentError(
    "sort_instanced_mesh! compare must return a real number, got $(typeof(x))"))

"""
    sort_instanced_mesh!(instanced::InstancedMesh, compare) -> instanced

Reorder the instances (three.js `SceneUtils.sortInstancedMesh`): the
instance indices `1:count` are sorted stably with the comparator
`compare(a, b)`, which returns a negative number when instance `a` comes
first, zero for a tie and a positive number otherwise (as for JavaScript's
`Array.prototype.sort`, which is stable), and the instance matrices and
colors are permuted to that order. A `compare` result that is not a real
number raises `ArgumentError`.
"""
function sort_instanced_mesh!(instanced::InstancedMesh, compare)
    _validate_instanced_mesh(instanced, "sort_instanced_mesh!")
    count = instanced_count(instanced)
    tokens = collect(1:count)
    sort!(tokens; lt=(a, b) -> _instance_order(compare(a, b)) < 0, alg=MergeSort)
    instanced.instance_matrices = instanced.instance_matrices[tokens]
    # An instanced mesh without colors (three.js instanceColor null) keeps none.
    isempty(instanced.instance_colors) ||
        (instanced.instance_colors = instanced.instance_colors[tokens])
    return instanced
end

# ========================== utils/SkeletonUtils.js ==========================

# Skeleton.pose (src/objects/Skeleton.js:150-185): every bone's world matrix
# becomes the inverse of its bind inverse, then each local transform is
# re-derived against its parent bone (or taken as the world matrix).
function _skeleton_pose!(skeleton::Skeleton)
    _validate_skeleton(skeleton, "retarget!", "bind_inverses")
    bones = skeleton.bones
    worlds = IdDict{AbstractObject3D,Mat4{Float64}}()
    for (bone, inverse) in zip(bones, skeleton.bind_inverses)
        worlds[bone] = mat4_inverse(inverse)
    end
    for bone in bones
        parent = get_parent(bone)
        local_matrix = if parent isa Bone
            parent_world = get(() -> compute_world_matrix(parent), worlds, parent)
            mat4_inverse(parent_world) * worlds[bone]
        else
            worlds[bone]
        end
        _set_bone_from_matrix!(bone, local_matrix)
    end
    return skeleton
end

# Matrix4.decompose into the bone's position, rotation and scale; returns the
# decomposed quaternion, which three.js keeps as bone.quaternion.
function _set_bone_from_matrix!(bone::Bone, matrix::Mat4)
    position, quaternion, scale = mat4_decompose(matrix)
    bone.position = position
    bone.rotation = _transform_quaternion_to_euler(quaternion, bone.rotation.order)
    bone.scale = scale
    return quaternion
end

# A node's matrixWorld while three.js's retarget holds `frame`'s world matrix
# at the identity (preserveBoneMatrix): the product of the local matrices
# below `frame` when the node descends from it, else its world matrix.
function _retarget_world(node::AbstractObject3D, frame)
    frame === nothing && return compute_world_matrix(node)
    ancestor = node
    while ancestor !== nothing && ancestor !== frame
        ancestor = get_parent(ancestor)
    end
    ancestor === nothing && return compute_world_matrix(node)
    return _frame_world(node, frame)
end

_frame_world(node::AbstractObject3D, frame::AbstractObject3D) =
    node === frame ? Mat4() : _frame_world(get_parent(node), frame) * compute_local_matrix(node)

_skeleton_bones(skeleton::Skeleton) = skeleton.bones
function _skeleton_bones(object::AbstractObject3D)
    skeleton = hasproperty(object, :skeleton) ? getproperty(object, :skeleton) : nothing
    skeleton isa Skeleton ||
        throw(ArgumentError("SkeletonUtils needs a Skeleton or an object with a skeleton, got $(typeof(object))"))
    return skeleton.bones
end

# getBoneName (SkeletonUtils.js:17-27): the mapped source name, or nothing.
function _retarget_bone_name(bone::Bone, names, get_bone_name)
    name = get_bone_name === nothing ? get(names, bone.name, nothing) : get_bone_name(bone)
    name === nothing && return nothing
    name isa AbstractString ||
        throw(ArgumentError("retarget bone names must be strings, got $(typeof(name))"))
    return String(name)
end

# `getBoneName( bone, options ) || bone.name`: JavaScript's || also replaces "".
_retarget_name_or_own(name, bone::Bone) = name === nothing || isempty(name) ? bone.name : name

function _bone_by_name(name, bones)
    name === nothing && return nothing
    for bone in bones
        bone.name == name && return bone
    end
    return nothing
end

@inline _mat4_set_translation(m::Mat4{Float64}, x, y, z) =
    Mat4(ntuple(i -> i == 13 ? Float64(x) : i == 14 ? Float64(y) : i == 15 ? Float64(z) : m.e[i], 16))

# The body of retarget (SkeletonUtils.js:39-212); returns the quaternion
# each target bone was decomposed into.
function _retarget!(target, source, names, get_bone_name, preserve_bone_matrix::Bool,
                    preserve_bone_positions::Bool, use_target_matrix::Bool, hip::String,
                    hip_influence::Vec3, scale::Float64, local_offsets, hip_position)
    source_bones = _skeleton_bones(source)
    bones = _skeleton_bones(target)
    target_object = target isa AbstractObject3D
    if target_object
        _skeleton_pose!(target.skeleton)
    else
        use_target_matrix = true
        preserve_bone_matrix = false
    end
    positions = preserve_bone_positions ? [bone.position for bone in bones] : Vec3{Float64}[]
    frame = preserve_bone_matrix ? target : nothing
    # target.matrixWorld: the identity while preserved, else its world matrix.
    target_world_inverse = !target_object || preserve_bone_matrix ? Mat4() :
                           mat4_inverse(compute_world_matrix(target))
    quaternions = Vector{Quaternion{Float64}}(undef, length(bones))
    for (i, bone) in enumerate(bones)
        name = _retarget_bone_name(bone, names, get_bone_name)
        bone_to = _bone_by_name(name, source_bones)
        global_matrix = _retarget_world(bone, frame)
        if bone_to !== nothing
            source_world = compute_world_matrix(bone_to)
            relative = use_target_matrix ? source_world : target_world_inverse * source_world
            e = relative.e
            sx = sqrt(e[1] * e[1] + e[2] * e[2] + e[3] * e[3])
            sy = sqrt(e[5] * e[5] + e[6] * e[6] + e[7] * e[7])
            sz = sqrt(e[9] * e[9] + e[10] * e[10] + e[11] * e[11])
            (sx > 0 && sy > 0 && sz > 0) ||
                throw(ArgumentError("retarget!: source bone $(repr(bone_to.name)) has a zero scale"))
            ix, iy, iz = 1 / sx, 1 / sy, 1 / sz
            relative = Mat4((e[1] * ix, e[2] * ix, e[3] * ix, e[4] * ix,
                             e[5] * iy, e[6] * iy, e[7] * iy, e[8] * iy,
                             e[9] * iz, e[10] * iz, e[11] * iz, e[12] * iz,
                             e[13], e[14], e[15], e[16]))
            global_matrix = mat4_rotation_from_quaternion(quat_from_rotation_matrix(relative))
            if target_object && local_offsets !== nothing
                offset = get(local_offsets, bone.name, nothing)
                offset === nothing || (global_matrix = global_matrix * offset)
            end
            global_matrix = _mat4_set_translation(global_matrix, relative.e[13], relative.e[14],
                                                  relative.e[15])
        end
        if name !== nothing && name == hip
            g = global_matrix.e
            x = g[13] * (scale * hip_influence.x)
            y = g[14] * (scale * hip_influence.y)
            z = g[15] * (scale * hip_influence.z)
            if hip_position !== nothing
                x += hip_position.x * scale
                y += hip_position.y * scale
                z += hip_position.z * scale
            end
            global_matrix = _mat4_set_translation(global_matrix, x, y, z)
        end
        parent = get_parent(bone)
        local_matrix = parent === nothing ? global_matrix :
                       mat4_inverse(_retarget_world(parent, frame)) * global_matrix
        quaternions[i] = _set_bone_from_matrix!(bone, local_matrix)
    end
    if preserve_bone_positions
        for (i, bone) in enumerate(bones)
            _retarget_name_or_own(_retarget_bone_name(bone, names, get_bone_name), bone) == hip ||
                (bone.position = positions[i])
        end
    end
    return quaternions
end

function _retarget_options(names, hip, hip_influence, scale, local_offsets, hip_position)
    names isa AbstractDict ||
        throw(ArgumentError("retarget names must map target bone names to source bone names"))
    s = Float64(scale)
    isfinite(s) || throw(ArgumentError("retarget scale must be finite"))
    influence = Vec3{Float64}(hip_influence.x, hip_influence.y, hip_influence.z)
    all(isfinite, (influence.x, influence.y, influence.z)) ||
        throw(ArgumentError("retarget hip_influence must be finite"))
    if hip_position !== nothing
        all(isfinite, (hip_position.x, hip_position.y, hip_position.z)) ||
            throw(ArgumentError("retarget hip_position must be finite"))
    end
    return String(hip), influence, s
end

"""
    retarget!(target, source; names=Dict{String,String}(), get_bone_name=nothing,
              preserve_bone_matrix=true, preserve_bone_positions=true,
              use_target_matrix=false, hip="hip", hip_influence=Vec3(1, 1, 1),
              scale=1, local_offsets=nothing, hip_position=nothing) -> target

Pose the bones of `target` like the bones of `source` (three.js
`SkeletonUtils.retarget`). `target` and `source` are a `Skeleton` or an
object with one (a `SkinnedMesh`). A target object is first reset to its
bind pose (three.js `Skeleton.pose`); then every target bone whose mapped
name matches a source bone takes that bone's world rotation (and, before the
positions are restored, its world position) and its local transform is
re-derived against its parent. `names` maps a target bone's name to the
source bone's name, or `get_bone_name(bone)` returns it (`nothing` for no
match). As in three.js, a bone that is not mapped is not matched even if a
source bone has its name. The hip bone's position is scaled by
`scale .* hip_influence` and offset by `hip_position * scale`; with
`preserve_bone_positions` every other bone gets its bind-pose position back.
`local_offsets` maps target bone names to matrices multiplied onto the
retargeted rotation. With `preserve_bone_matrix` the bones' world matrices
are measured with the target object's own world transform taken as the
identity, as three.js does; a `Skeleton` target always uses the source
world matrices directly. World matrices are always up to date in Diff3D,
where three.js reads the caches left by the last `updateMatrixWorld`.
A source bone with a zero scale raises `ArgumentError` (three.js produces
NaN).

Deviation: when a source bone's world matrix is sheared (a rotated bone below
a non-uniformly scaled one), three.js extracts a non-unit quaternion from it
and keeps that in the target bone's `quaternion`, which then also scales the
bone. Diff3D bones store Euler angles, so the target bone gets the normalized
rotation, and bones below it are posed from that normalized rotation; the bone
states otherwise agree with three.js to rounding.
"""
function retarget!(target::Union{Skeleton,AbstractObject3D}, source::Union{Skeleton,AbstractObject3D};
                   names::AbstractDict=Dict{String,String}(), get_bone_name=nothing,
                   preserve_bone_matrix::Bool=true, preserve_bone_positions::Bool=true,
                   use_target_matrix::Bool=false, hip::AbstractString="hip",
                   hip_influence::Vec3=Vec3(1.0, 1.0, 1.0), scale::Real=1.0,
                   local_offsets::Union{Nothing,AbstractDict}=nothing,
                   hip_position::Union{Nothing,Vec3}=nothing)
    hip_name, influence, s = _retarget_options(names, hip, hip_influence, scale,
                                               local_offsets, hip_position)
    _retarget!(target, source, names, get_bone_name, preserve_bone_matrix,
               preserve_bone_positions, use_target_matrix, hip_name, influence, s,
               local_offsets, hip_position)
    return target
end

"""
    retarget_clip(target, source, clip; fps=nothing, trim=nothing,
                  use_first_frame_position=false, kwargs...) -> AnimationClip

Bake `clip`, which animates the bones of `source` (a `Skeleton` or an object
with one), into a clip for the bones of `target`, an object with a skeleton
(three.js `SkeletonUtils.retargetClip`). The clip is played from its start (or
from `trim[1]` seconds) with three.js's default action settings and sampled
at `fps` frames per second (default: the most keyframes of any track divided
by the clip duration); at each frame [`retarget!`](@ref) runs with the
remaining keywords and the target bones' quaternions are recorded, plus the
position of the bone mapped to `hip` (relative to its first-frame position
with `use_first_frame_position`). The new clip has the name of `clip`, a
`QuaternionKeyframeTrack` on `:quaternion` for every target bone that has a
source bone with the same mapped name (or its own name), a `KeyframeTrack`
on `:position` before it for the hip bone, keyframe times `frame * delta`,
and the duration of its last keyframe. The source bones get their original
transforms back afterwards and the target is left in the last frame's pose,
as in three.js. three.js stores the times and values in `Float32Array`s;
Diff3D keeps them in `Float64`. A clip that would sample a single frame has
`NaN` times in three.js and raises `ArgumentError`, as does a non-finite or
non-positive `fps`.
"""
function retarget_clip(target::AbstractObject3D, source::Union{Skeleton,AbstractObject3D},
                       clip::AnimationClip; fps::Union{Nothing,Real}=nothing,
                       trim=nothing, use_first_frame_position::Bool=false,
                       names::AbstractDict=Dict{String,String}(), get_bone_name=nothing,
                       preserve_bone_matrix::Bool=true, preserve_bone_positions::Bool=true,
                       use_target_matrix::Bool=false, hip::AbstractString="hip",
                       hip_influence::Vec3=Vec3(1.0, 1.0, 1.0), scale::Real=1.0,
                       local_offsets::Union{Nothing,AbstractDict}=nothing,
                       hip_position::Union{Nothing,Vec3}=nothing)
    hip_name, influence, s = _retarget_options(names, hip, hip_influence, scale,
                                               local_offsets, hip_position)
    bones = _skeleton_bones(target)
    source_bones = _skeleton_bones(source)
    rate = if fps === nothing
        frames = 0
        for track in clip.tracks
            frames = max(frames, length(track.times))
        end
        frames / clip.duration
    else
        Float64(fps)
    end
    (isfinite(rate) && rate > 0) ||
        throw(ArgumentError("retarget_clip needs a finite positive fps, got $rate"))
    # SkeletonUtils.js:240-268.
    num_frames = _js_round(clip.duration * (rate / 1000) * 1000)
    num_frames == 1 &&
        throw(ArgumentError("retarget_clip would sample a single frame (three.js gives NaN times)"))
    # The same bound as geometry buffers keeps the per-bone keyframe arrays finite.
    num_frames <= _GEOMETRY_MAX_BUFFER_ELEMENTS ||
        throw(ArgumentError("retarget_clip would sample $num_frames frames"))
    delta = clip.duration / (num_frames - 1)
    start_time = 0.0
    last_frame = num_frames
    if trim !== nothing
        length(trim) == 2 || throw(ArgumentError("retarget_clip trim must hold a start and an end time"))
        t0, t1 = Float64(trim[1]), Float64(trim[2])
        (isfinite(t0) && isfinite(t1)) || throw(ArgumentError("retarget_clip trim times must be finite"))
        start_frame = _js_round(t0 * rate)
        last_frame = min(_js_round(t1 * rate), num_frames) - start_frame
        start_time = t0
    end
    # A trim start far before the clip makes three.js loop over that many
    # frames; the buffer safety limit bounds the per-bone keyframe arrays.
    last_frame <= _GEOMETRY_MAX_BUFFER_ELEMENTS ||
        throw(ArgumentError("retarget_clip would sample $last_frame frames"))
    frames = last_frame <= 0 ? 0 : Int(last_frame)
    mixer = AnimationMixer(clip; loop=:repeat, repetitions=-1, clamp_when_finished=false,
                           time_scale=1.0)
    matched = [_bone_by_name(_retarget_name_or_own(_retarget_bone_name(bone, names, get_bone_name), bone),
                             source_bones) !== nothing for bone in bones]
    is_hip = [matched[j] &&
              _retarget_name_or_own(_retarget_bone_name(bones[j], names, get_bone_name), bones[j]) == hip_name
              for j in eachindex(bones)]
    times = Vector{Float64}(undef, frames)
    rotations = [matched[j] ? Vector{Quaternion{Float64}}(undef, frames) : Quaternion{Float64}[]
                 for j in eachindex(bones)]
    positions = [is_hip[j] ? Vector{Vec3{Float64}}(undef, frames) : Vec3{Float64}[]
                 for j in eachindex(bones)]
    offsets = Vector{Vec3{Float64}}(undef, length(bones))
    try
        mixer_update!(mixer, start_time)
        for frame in 0:(frames - 1)
            times[frame + 1] = frame * delta
            quaternions = _retarget!(target, source, names, get_bone_name, preserve_bone_matrix,
                                     preserve_bone_positions, use_target_matrix, hip_name,
                                     influence, s, local_offsets, hip_position)
            for (j, bone) in enumerate(bones)
                matched[j] || continue
                if is_hip[j]
                    if use_first_frame_position
                        frame == 0 && (offsets[j] = bone.position)
                        bone.position = bone.position - offsets[j]
                    end
                    positions[j][frame + 1] = bone.position
                end
                rotations[j][frame + 1] = quaternions[j]
            end
            # SkeletonUtils.js:336-346: stay below the clip duration at the end.
            mixer_update!(mixer, frame == frames - 2 ? delta - 0.0000001 : delta)
        end
    finally
        mixer_stop!(mixer)
    end
    tracks = AbstractKeyframeTrack[]
    if frames > 0
        for (j, bone) in enumerate(bones)
            matched[j] || continue
            is_hip[j] && push!(tracks, KeyframeTrack(bone, :position, copy(times), positions[j];
                                                     interpolation=:linear))
            push!(tracks, QuaternionKeyframeTrack(bone, :quaternion, copy(times), rotations[j];
                                                  interpolation=:slerp))
        end
    end
    return AnimationClip(clip.name, tracks)
end

"""
    clone_skinned(object) -> AbstractObject3D

Clone `object` and its subtree like [`clone`](@ref), then give every cloned
`SkinnedMesh` its own skeleton made of the cloned bones, bound with the
original bind matrix and bind inverses (three.js `SkeletonUtils.clone`), so
the copy is posed by its own bones. Geometries and materials are shared. The
bones of each skinned mesh must lie in the cloned subtree; otherwise
`ArgumentError` (three.js leaves `undefined` bones).
"""
function clone_skinned(source::AbstractObject3D)
    copied = clone(source)
    lookup = IdDict{AbstractObject3D,AbstractObject3D}()
    meshes = Tuple{SkinnedMesh,SkinnedMesh}[]
    _parallel_traverse!(lookup, meshes, source, copied)
    for (original, mesh) in meshes
        bones = Bone[]
        for bone in original.skeleton.bones
            cloned = get(lookup, bone, nothing)
            cloned isa Bone ||
                throw(ArgumentError("clone_skinned: bone $(repr(bone.name)) of $(repr(original.name)) is not in the cloned subtree"))
            push!(bones, cloned)
        end
        skeleton = Skeleton(bones, copy(original.skeleton.bind_inverses))
        bind_skeleton!(mesh, skeleton, original.bind_matrix)
    end
    return copied
end

function _parallel_traverse!(lookup, meshes, a::AbstractObject3D, b::AbstractObject3D)
    lookup[a] = b
    a isa SkinnedMesh && push!(meshes, (a, b::SkinnedMesh))
    ca, cb = get_children(a), get_children(b)
    length(ca) == length(cb) ||
        throw(ArgumentError("clone_skinned: the clone of $(repr(a.name)) has a different number of children"))
    for i in eachindex(ca)
        _parallel_traverse!(lookup, meshes, ca[i], cb[i])
    end
    return lookup
end

# ========================== curves/CurveExtras.js ==========================

# The CurveExtras classes are 3D `Curve`s defined by a closed-form getPoint,
# so get_point_at, get_tangent, get_points, TubeGeometry and ExtrudeGeometry's
# extrude_path work with them as with the core curves. Each formula keeps
# three.js's operation order; Math.pow is evaluated with a Float64 exponent.

"""
    GrannyKnot()
    HeartCurve(scale=5)
    VivianiCurve(scale=70)
    KnotCurve()
    HelixCurve()
    TrefoilKnot(scale=10)
    TorusKnotCurve(scale=10)
    CinquefoilKnot(scale=10)
    TrefoilPolynomialKnot(scale=10)
    FigureEightPolynomialKnot(scale=1)
    DecoratedTorusKnot4a(scale=40)
    DecoratedTorusKnot4b(scale=40)
    DecoratedTorusKnot5a(scale=40)
    DecoratedTorusKnot5c(scale=40)

The parametric 3D curves of three.js `examples/jsm/curves/CurveExtras.js`,
as [`Curve`](@ref)s: `get_point(curve, t)` evaluates the three.js formula, and
the curves sweep with [`TubeGeometry`](@ref) and serve as an
`ExtrudeGeometry` `extrude_path`. `TorusKnotCurve` is the (3, 4) torus-knot
curve that CurveExtras calls `TorusKnot`; it is renamed so it is not mistaken
for the mesh, [`TorusKnotGeometry`](@ref). `scale` must be finite.

`get_point` also accepts a `ForwardDiff.Dual` or `ADVar` parameter and then
returns the point in that number type, so the curves can be differentiated in
`t`; the other `Curve` functions take plain real parameters.
"""
struct GrannyKnot <: Curve{Vec3{Float64}} end

for (name, default) in ((:HeartCurve, 5.0), (:VivianiCurve, 70.0), (:TrefoilKnot, 10.0),
                        (:TorusKnotCurve, 10.0), (:CinquefoilKnot, 10.0),
                        (:TrefoilPolynomialKnot, 10.0), (:FigureEightPolynomialKnot, 1.0),
                        (:DecoratedTorusKnot4a, 40.0), (:DecoratedTorusKnot4b, 40.0),
                        (:DecoratedTorusKnot5a, 40.0), (:DecoratedTorusKnot5c, 40.0))
    label = "$name scale"
    @eval begin
        struct $name <: Curve{Vec3{Float64}}
            scale::Float64
            $name(scale::Real=$default) = new(_geometry_finite_float(scale, $label))
        end
        _curve_arc_table(c::$name) = get_lengths(c)
        @doc (@doc GrannyKnot) $name
    end
end

struct KnotCurve <: Curve{Vec3{Float64}} end
struct HelixCurve <: Curve{Vec3{Float64}} end
_curve_arc_table(c::Union{GrannyKnot,KnotCurve,HelixCurve}) = get_lengths(c)
@doc (@doc GrannyKnot) KnotCurve
@doc (@doc GrannyKnot) HelixCurve

@inline _scaled_point(x, y, z, s) = Vec3(x * s, y * s, z * s)

# Plain reals take the core curves' validated Float64 path (`_curve_t`); a
# dual number keeps its type so `get_point` can be differentiated in `t`.
@inline function _extras_curve_t(t::Real)
    primal = _primal_value(t)
    primal === t && return _curve_t(t)
    isfinite(primal) || throw(ArgumentError("curve parameter must be finite"))
    return t
end

function get_point(::GrannyKnot, t::Real)
    t = 2 * Float64(π) * _extras_curve_t(t)
    x = -0.22 * cos(t) - 1.28 * sin(t) - 0.44 * cos(3 * t) - 0.78 * sin(3 * t)
    y = -0.1 * cos(2 * t) - 0.27 * sin(2 * t) + 0.38 * cos(4 * t) + 0.46 * sin(4 * t)
    z = 0.7 * cos(3 * t) - 0.4 * sin(3 * t)
    return _scaled_point(x, y, z, 20.0)
end

function get_point(c::HeartCurve, t::Real)
    t = _extras_curve_t(t) * (2 * Float64(π))
    x = 16 * sin(t)^3.0
    y = 13 * cos(t) - 5 * cos(2 * t) - 2 * cos(3 * t) - cos(4 * t)
    return _scaled_point(x, y, 0.0, c.scale)
end

function get_point(c::VivianiCurve, t::Real)
    t = _extras_curve_t(t) * 4 * Float64(π)
    a = c.scale / 2
    return Vec3(a * (1 + cos(t)), a * sin(t), 2 * a * sin(t / 2))
end

function get_point(::KnotCurve, t::Real)
    t = _extras_curve_t(t) * (2 * Float64(π))
    R = 10.0
    s = 50.0
    return Vec3(s * sin(t), cos(t) * (R + s * cos(t)), sin(t) * (R + s * cos(t)))
end

function get_point(::HelixCurve, t::Real)
    t = _extras_curve_t(t)
    a = 30.0  # radius
    b = 150.0 # height
    t2 = 2 * Float64(π) * t * b / 30
    return Vec3(cos(t2) * a, sin(t2) * a, b * t)
end

# TrefoilKnot, TorusKnotCurve (p = 3, q = 4) and CinquefoilKnot (p = 2, q = 5).
@inline function _torus_knot_point(t::Real, p::Int, q::Int, s::Float64)
    t *= Float64(π) * 2
    return _scaled_point((2 + cos(q * t)) * cos(p * t), (2 + cos(q * t)) * sin(p * t),
                         sin(q * t), s)
end
get_point(c::TrefoilKnot, t::Real) = _torus_knot_point(_extras_curve_t(t), 2, 3, c.scale)
get_point(c::TorusKnotCurve, t::Real) = _torus_knot_point(_extras_curve_t(t), 3, 4, c.scale)
get_point(c::CinquefoilKnot, t::Real) = _torus_knot_point(_extras_curve_t(t), 2, 5, c.scale)

function get_point(c::TrefoilPolynomialKnot, t::Real)
    t = _extras_curve_t(t) * 4 - 2
    x = t^3.0 - 3 * t
    y = t^4.0 - 4 * t * t
    z = 1 / 5 * t^5.0 - 2 * t
    return _scaled_point(x, y, z, c.scale)
end

function get_point(c::FigureEightPolynomialKnot, t::Real)
    t = _extras_curve_t(t) * (4.0 - -4.0) + -4.0   # scaleTo( -4, 4, t )
    x = 2 / 5 * t * (t * t - 7) * (t * t - 10)
    y = t^4.0 - 13 * t * t
    z = 1 / 10 * t * (t * t - 4) * (t * t - 9) * (t * t - 12)
    return _scaled_point(x, y, z, c.scale)
end

function get_point(c::DecoratedTorusKnot4a, t::Real)
    t = _extras_curve_t(t) * (2 * Float64(π))
    r = 1 + 0.6 * (cos(5 * t) + 0.75 * cos(10 * t))
    return _scaled_point(cos(2 * t) * r, sin(2 * t) * r, 0.35 * sin(5 * t), c.scale)
end

function get_point(c::DecoratedTorusKnot4b, t::Real)
    fi = _extras_curve_t(t) * Float64(π) * 2
    r = 1 + 0.45 * cos(3 * fi) + 0.4 * cos(9 * fi)
    return _scaled_point(cos(2 * fi) * r, sin(2 * fi) * r, 0.2 * sin(9 * fi), c.scale)
end

function get_point(c::DecoratedTorusKnot5a, t::Real)
    fi = _extras_curve_t(t) * Float64(π) * 2
    r = 1 + 0.3 * cos(5 * fi) + 0.5 * cos(10 * fi)
    return _scaled_point(cos(3 * fi) * r, sin(3 * fi) * r, 0.2 * sin(20 * fi), c.scale)
end

function get_point(c::DecoratedTorusKnot5c, t::Real)
    fi = _extras_curve_t(t) * Float64(π) * 2
    r = 1 + 0.5 * (cos(5 * fi) + 0.4 * cos(20 * fi))
    return _scaled_point(cos(4 * fi) * r, sin(4 * fi) * r, 0.35 * sin(15 * fi), c.scale)
end

# ========================== utils/GeometryCompressionUtils.js ==========================

# Assignment into a JavaScript integer typed array (ToInt8, ToUint8, ToInt16,
# ToUint16): truncate, wrap modulo 2^bits; NaN and ±Inf become 0.
@inline function _js_typed(::Type{T}, x::Float64) where {T<:Union{Int8,UInt8,Int16,UInt16}}
    isfinite(x) || return zero(T)
    U = T === Int8 ? UInt8 : T === Int16 ? UInt16 : T
    return reinterpret(T, U(mod(trunc(x), 2.0^(8 * sizeof(T)))))
end

# parseInt( number ) reads the digits of String( number ): the integer part in
# decimal notation (1e-6 <= |x| < 1e21), else the leading digit of the
# exponent notation that JavaScript prints.
function _js_parse_int(x::Float64)
    ax = abs(x)
    (iszero(ax) || 1e-6 <= ax < 1e21) && return trunc(x)
    digit = Float64(first(string(ax)) - '0')
    return x < 0 ? -digit : digit
end

# Attribute values as three.js holds them in a Float32Array.
function _compression_values(data::AbstractVector, item_size::Int, n_vertices::Int, context::String,
                             label::String)
    n = item_size * n_vertices
    (isempty(data) || n == 0) && throw(ArgumentError("$context: the geometry has no $label"))
    _vertex_attribute_cover(data, item_size, n_vertices, context, label)
    values = [Float64(Float32(data[i])) for i in 1:n]
    all(isfinite, values) || throw(ArgumentError("$context: $label must be finite"))
    return values
end

"""
    PackedNormals

Normals compressed by [`compress_normals`](@ref): `data` holds `item_size`
integers per vertex (`UInt8` triples for `:default`, `Int8` or `Int16` pairs
for `:oct1byte` and `:oct2byte`, `UInt16` pairs for `:angles`), as the
normalized attribute three.js stores; [`decode_normals`](@ref) inverts the
encoding.
"""
struct PackedNormals{T<:Integer}
    data::Vector{T}
    item_size::Int
    method::Symbol
end

# defaultEncode (GeometryCompressionUtils.js:232-261).
@inline _default_encode_1(x::Float64) = _js_typed(UInt8, _js_round((x + 1) * 0.5 * 255))
@inline _default_encode_2(x::Float64) = _js_typed(UInt16, _js_round((x + 1) * 0.5 * 65535))

# octEncodeVec3 (GeometryCompressionUtils.js:311-354).
@inline function _oct_encode_vec3(x0::Float64, y0::Float64, z0::Float64, ceil_x::Bool, ceil_y::Bool,
                                  ::Type{T}, half::Float64) where {T}
    x = x0 / (abs(x0) + abs(y0) + abs(z0))
    y = y0 / (abs(x0) + abs(y0) + abs(z0))
    if z0 < 0
        tempx = (1 - abs(y)) * (x >= 0 ? 1 : -1)
        tempy = (1 - abs(x)) * (y >= 0 ? 1 : -1)
        x = tempx
        y = tempy
        diff = 1 - abs(x) - abs(y)
        if diff > 0
            diff += 0.001
            x += x > 0 ? diff / 2 : -diff / 2
            y += y > 0 ? diff / 2 : -diff / 2
        end
    end
    ex = x * half + (x < 0 ? 1 : 0)
    ey = y * half + (y < 0 ? 1 : 0)
    return (_js_typed(T, ceil_x ? ceil(ex) : floor(ex)), _js_typed(T, ceil_y ? ceil(ey) : floor(ey)))
end

# octDecodeVec2 (GeometryCompressionUtils.js:358-395).
@inline function _oct_decode_vec2(qx::Integer, qy::Integer, one_byte::Bool)
    x = Float64(qx)
    y = Float64(qy)
    if one_byte
        x /= x < 0 ? 127 : 128
        y /= y < 0 ? 127 : 128
    else
        x /= x < 0 ? 32767 : 32768
        y /= y < 0 ? 32767 : 32768
    end
    z = 1 - abs(x) - abs(y)
    if z < 0
        tmpx = x
        x = (1 - abs(y)) * (x >= 0 ? 1 : -1)
        y = (1 - abs(tmpx)) * (y >= 0 ? 1 : -1)
    end
    len = sqrt(x * x + y * y + z * z)
    return (x / len, y / len, z / len)
end

# octEncodeBest (GeometryCompressionUtils.js:272-309): the floor/ceil
# combination whose decoded normal has the largest cosine to the input.
function _oct_encode_best(x::Float64, y::Float64, z::Float64, ::Type{T}) where {T}
    one_byte = T === Int8
    half = one_byte ? 127.5 : 32767.5
    best = _oct_encode_vec3(x, y, z, false, false, T, half)
    d = _oct_decode_vec2(best[1], best[2], one_byte)
    best_cos = x * d[1] + y * d[2] + z * d[3]
    for (cx, cy) in ((true, false), (false, true), (true, true))
        oct = _oct_encode_vec3(x, y, z, cx, cy, T, half)
        d = _oct_decode_vec2(oct[1], oct[2], one_byte)
        current = x * d[1] + y * d[2] + z * d[3]
        if current > best_cos
            best = oct
            best_cos = current
        end
    end
    return best
end

"""
    compress_normals(geometry, method=:default) -> PackedNormals

Quantize the vertex normals of `geometry` (three.js
`GeometryCompressionUtils.compressNormals`), read as three.js holds them in
a `Float32Array`. `method` is `:default` (three bytes,
`round((n + 1) / 2 * 255)` per component), `:oct1byte` or `:oct2byte` (two
`Int8` or `Int16` octahedral coordinates, choosing the floor/ceil rounding
whose decoded normal is closest) or `:angles` (two `UInt16`s for the azimuth
and `z`; three.js's `'DEFAULT'`, `'OCT1Byte'`, `'OCT2Byte'` and `'ANGLES'`).
Integer conversion wraps as JavaScript typed arrays do. three.js replaces
the geometry's normal attribute; Diff3D returns the packed data and leaves
`geometry` unchanged. A geometry without normals, non-finite normals or an
unknown method raise `ArgumentError` (three.js logs an error and then fails
or leaves the normals unpacked).
"""
function compress_normals(geometry::BufferGeometry, method::Symbol=:default)
    method in (:default, :oct1byte, :oct2byte, :angles) ||
        throw(ArgumentError("compress_normals method must be :default, :oct1byte, :oct2byte or :angles, got :$method"))
    _validate_geometry_vertex_count(geometry, "compress_normals")
    values = _compression_values(geometry.normals, 3, geometry.n_vertices, "compress_normals", "normals")
    count = geometry.n_vertices
    if method === :default
        return PackedNormals([_default_encode_1(x) for x in values], 3, method)
    end
    T = method === :oct1byte ? Int8 : method === :oct2byte ? Int16 : UInt16
    data = Vector{T}(undef, 2count)
    for v in 1:count
        x, y, z = values[3v - 2], values[3v - 1], values[3v]
        if method === :angles
            # anglesEncode (GeometryCompressionUtils.js:263-270).
            data[2v - 1] = _js_typed(UInt16, _js_parse_int(0.5 * (1.0 + atan(y, x) / Float64(π)) * 65535))
            data[2v] = _js_typed(UInt16, _js_parse_int(0.5 * (1.0 + z) * 65535))
        else
            data[2v - 1], data[2v] = _oct_encode_best(x, y, z, T)
        end
    end
    return PackedNormals(data, 2, method)
end

"""
    decode_normals(packed::PackedNormals) -> Vector{Float64}

Flat `xyz` normals from [`compress_normals`](@ref) data: `q / 255 * 2 - 1`
per component for `:default`; three.js's own octahedral decoder
(`octDecodeVec2`, unit length) for `:oct1byte` and `:oct2byte`; and for
`:angles` the unit vector with azimuth `(2q₁ / 65535 - 1)π` and
`z = 2q₂ / 65535 - 1`.
"""
function decode_normals(packed::PackedNormals)
    data = packed.data
    method = packed.method
    if method === :default
        (packed.item_size == 3 && eltype(data) === UInt8 && length(data) % 3 == 0) ||
            throw(ArgumentError("decode_normals: :default data must be UInt8 triples"))
        return [Float64(q) / 255 * 2 - 1 for q in data]
    end
    method in (:oct1byte, :oct2byte, :angles) ||
        throw(ArgumentError("decode_normals: unknown method :$method"))
    (packed.item_size == 2 && iseven(length(data))) ||
        throw(ArgumentError("decode_normals: :$method data must be pairs"))
    out = Vector{Float64}(undef, 3 * (length(data) ÷ 2))
    for v in 1:(length(data) ÷ 2)
        a, b = data[2v - 1], data[2v]
        if method === :angles
            phi = (Float64(a) / 65535 * 2 - 1) * Float64(π)
            z = Float64(b) / 65535 * 2 - 1
            s = sqrt(max(0.0, 1 - z * z))
            out[3v - 2], out[3v - 1], out[3v] = s * cos(phi), s * sin(phi), z
        else
            out[3v - 2], out[3v - 1], out[3v] = _oct_decode_vec2(a, b, method === :oct1byte)
        end
    end
    return out
end

"""
    PackedPositions

Positions quantized by [`compress_positions`](@ref): `UInt16` triples and
three.js's decode matrix (`quantizedEncode`) in three.js's element order;
after three.js's transpose it holds the scale `(max - min) / 65535` on the
diagonal and the minimum corner in elements 4, 8 and 12.
"""
struct PackedPositions
    data::Vector{UInt16}
    decode_matrix::Mat4{Float64}
end

"""
    PackedUvs

UVs compressed by [`compress_uvs`](@ref): `UInt16` pairs. With `normalized`
they encode `round((uv + 1) / 2 * 65535)`; otherwise they are quantized over
the UV range and `decode_matrix` is three.js's 3×3 decode matrix
(`quantizedEncodeUV`, three.js element order: scale in elements 1 and 5,
minimum in elements 3 and 6).
"""
struct PackedUvs
    data::Vector{UInt16}
    normalized::Bool
    decode_matrix::Mat3{Float64}
end

# quantizedEncode / quantizedEncodeUV (GeometryCompressionUtils.js:407-527)
# with 2 bytes: per-axis Float32 minimum and maximum and Float32 multiplier.
function _quantized_encode(values::Vector{Float64}, dims::Int)
    # Number.MAX_VALUE stored in a Float32Array is Infinity.
    lo = fill(Inf32, dims)
    hi = fill(-Inf32, dims)
    for i in 1:dims:length(values), k in 1:dims
        lo[k] = Float32(min(Float64(lo[k]), values[i + k - 1]))
        hi[k] = Float32(max(Float64(hi[k]), values[i + k - 1]))
    end
    segments = 65535.0
    scale = [(Float64(hi[k]) - Float64(lo[k])) / segments for k in 1:dims]
    multiplier = [hi[k] != lo[k] ? Float64(Float32(segments / (Float64(hi[k]) - Float64(lo[k])))) : 0.0
                  for k in 1:dims]
    data = Vector{UInt16}(undef, length(values))
    for i in 1:dims:length(values), k in 1:dims
        data[i + k - 1] = _js_typed(UInt16, floor((values[i + k - 1] - Float64(lo[k])) * multiplier[k]))
    end
    return data, Float64.(lo), scale
end

"""
    compress_positions(geometry) -> PackedPositions

Quantize the vertex positions of `geometry` to 16 bits per component over
their bounding box (three.js `GeometryCompressionUtils.compressPositions`),
reading them as three.js holds them in a `Float32Array`; the decode matrix
three.js builds is returned with the data. three.js r186 replaces the
position attribute and drops that matrix; Diff3D leaves `geometry`
unchanged. Decode with [`decode_positions`](@ref). A geometry without
vertices or with non-finite positions raises `ArgumentError`.
"""
function compress_positions(geometry::BufferGeometry)
    _validate_geometry_vertex_count(geometry, "compress_positions")
    values = _compression_values(geometry.positions, 3, geometry.n_vertices, "compress_positions",
                                 "positions")
    data, lo, scale = _quantized_encode(values, 3)
    # Matrix4.scale, elements[12..14] = min, then transpose.
    m = Mat4((scale[1], 0.0, 0.0, lo[1], 0.0, scale[2], 0.0, lo[2],
              0.0, 0.0, scale[3], lo[3], 0.0, 0.0, 0.0, 1.0))
    return PackedPositions(data, m)
end

"""
    decode_positions(packed::PackedPositions) -> Vector{Float64}

Flat `xyz` positions `min + q * (max - min) / 65535` from
[`compress_positions`](@ref) data.
"""
function decode_positions(packed::PackedPositions)
    e = packed.decode_matrix.e
    data = packed.data
    length(data) % 3 == 0 || throw(ArgumentError("decode_positions: data must be triples"))
    scale = (e[1], e[6], e[11])
    offset = (e[4], e[8], e[12])
    return [offset[(i - 1) % 3 + 1] + Float64(data[i]) * scale[(i - 1) % 3 + 1] for i in eachindex(data)]
end

"""
    compress_uvs(geometry) -> PackedUvs

Compress the UVs of `geometry` to 16 bits per component (three.js
`GeometryCompressionUtils.compressUvs`), reading them as three.js holds them
in a `Float32Array`: when every value lies in `[-1, 1]` as
`round((uv + 1) / 2 * 65535)`, otherwise quantized over their range with a
decode matrix. three.js replaces the uv attribute and, in the quantized case,
drops the matrix; Diff3D returns both and leaves `geometry` unchanged.
Decode with [`decode_uvs`](@ref). A geometry without UVs or with non-finite
UVs raises `ArgumentError`.
"""
function compress_uvs(geometry::BufferGeometry)
    _validate_geometry_vertex_count(geometry, "compress_uvs")
    values = _compression_values(geometry.uvs, 2, geometry.n_vertices, "compress_uvs", "uvs")
    lo, hi = extrema(values)
    if lo >= -1.0 && hi <= 1.0
        return PackedUvs([_default_encode_2(x) for x in values], true, Mat3())
    end
    data, low, scale = _quantized_encode(values, 2)
    # Matrix3.makeScale, elements[6..7] = min, then transpose.
    m = Mat3((scale[1], 0.0, low[1], 0.0, scale[2], low[2], 0.0, 0.0, 1.0))
    return PackedUvs(data, false, m)
end

"""
    decode_uvs(packed::PackedUvs) -> Vector{Float64}

Flat UVs from [`compress_uvs`](@ref) data: `q / 65535 * 2 - 1` when
`normalized`, otherwise `min + q * (max - min) / 65535`.
"""
function decode_uvs(packed::PackedUvs)
    data = packed.data
    iseven(length(data)) || throw(ArgumentError("decode_uvs: data must be pairs"))
    packed.normalized && return [Float64(q) / 65535 * 2 - 1 for q in data]
    e = packed.decode_matrix.e
    return [isodd(i) ? e[3] + Float64(data[i]) * e[1] : e[6] + Float64(data[i]) * e[5]
            for i in eachindex(data)]
end

# ========================== utils/ColorUtils.js ==========================

"""
    color_from_kelvin(kelvin) -> Color3{Float64}

Approximate color of a black body at `kelvin` (three.js
`ColorUtils.setKelvin`, Tanner Helland's fit): the temperature is clamped to
`[1000, 40000]`, the sRGB channels are computed by the fit and clamped to
`[0, 255]`, and the color is returned in the linear working space, as
three.js `Color.setRGB(r, g, b, SRGBColorSpace)` stores it. `NaN` raises
`ArgumentError` (three.js produces a `NaN` color).
"""
function color_from_kelvin(kelvin::Real)
    k = Float64(kelvin)
    isnan(k) && throw(ArgumentError("color_from_kelvin: kelvin must not be NaN"))
    temp = max(1000.0, min(40000.0, k)) / 100
    r = temp <= 66 ? 255.0 : 329.698727446 * (temp - 60)^-0.1332047592
    g = temp <= 66 ? 99.4708025861 * log(temp) - 161.1195681661 :
        288.1221695283 * (temp - 60)^-0.0755148492
    b = temp >= 66 ? 255.0 : temp <= 19 ? 0.0 : 138.5177312231 * log(temp - 10) - 305.0447927307
    channel(c) = max(0.0, min(255.0, c)) / 255
    return _color_to_working(Color3(channel(r), channel(g), channel(b)), :srgb)
end
