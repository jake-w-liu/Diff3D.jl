# --------------------------------------------------------------------------
# three.js r186 math parity: the members of src/math/*.js (and the math
# helpers of src/extras and examples/jsm/math) that math.jl does not cover.
# Same conventions as math.jl: immutable values, functions return new values
# where three.js mutates `this`, generic over Real so ForwardDiff.Dual and the
# reverse-mode ADVar flow through, and a three.js `null` result is `nothing`.
# --------------------------------------------------------------------------

# JavaScript Math.acos and Math.sqrt return NaN outside their domain where
# Julia raises DomainError; the three.js formulas reproduced below rely on it.
@inline _js_acos(x) = abs(x) <= one(x) ? acos(x) : oftype(x / one(x), NaN)
@inline _js_sqrt(x) = x >= zero(x) ? sqrt(x) : oftype(x / one(x), NaN)

# three.js MathUtils.clamp(value, min, max) = Math.max(min, Math.min(max, value)),
# which differs from Base.clamp when min > max.
@inline _js_clamp(value, lo, hi) = max(lo, min(hi, value))

# ========================== Vector2 / Vector3 / Vector4 ==========================
# three.js src/math/Vector2.js, Vector3.js and Vector4.js.

Base.:-(a::Vec2) = Vec2(-a.x, -a.y)
Base.:/(a::Vec2, s::Real) = Vec2(a.x / s, a.y / s)
Base.:-(a::Vec4) = Vec4(-a.x, -a.y, -a.z, -a.w)
Base.:*(s::Real, a::Vec4) = a * s
Base.:/(a::Vec4, s::Real) = Vec4(a.x / s, a.y / s, a.z / s, a.w / s)

"""
    dot(a::Vec4, b::Vec4)

Dot product `a.x*b.x + a.y*b.y + a.z*b.z + a.w*b.w` (three.js `Vector4.dot`).
"""
dot(a::Vec4, b::Vec4) = a.x * b.x + a.y * b.y + a.z * b.z + a.w * b.w

"""
    cross(a::Vec2, b::Vec2)

Scalar 2D cross product `a.x*b.y - a.y*b.x` (three.js `Vector2.cross`).
"""
cross(a::Vec2, b::Vec2) = a.x * b.y - a.y * b.x

norm(a::Vec2) = hypot(a.x, a.y)
norm(a::Vec4) = _norm4(a.x, a.y, a.z, a.w)
distance(a::Vec2, b::Vec2) = norm(a - b)

function normalize(a::Vec2)
    l = norm(a)
    # three.js divides by `length || 1`, so the zero vector stays zero.
    iszero(_primal_value(l)) && (z = zero(a.x) / one(l); return Vec2(z, z))
    !_normal_length_needs_scaling(l) && return a / l
    # As for Vec3: rescale when the length overflows or rounds to a subnormal.
    scale = max(abs(a.x), abs(a.y))
    isfinite(scale) || return a / l
    scaled = a / scale
    return scaled / hypot(scaled.x, scaled.y)
end

function normalize(a::Vec4)
    # hypot of four zero Duals has a NaN derivative (see quat_normalize), so
    # test the component primals instead of the length.
    if iszero(_primal_value(a.x)) && iszero(_primal_value(a.y)) &&
       iszero(_primal_value(a.z)) && iszero(_primal_value(a.w))
        z = zero(a.x) / one(a.x)
        return Vec4(z, z, z, z)
    end
    l = norm(a)
    !_normal_length_needs_scaling(l) && return a / l
    scale = max(max(abs(a.x), abs(a.y)), max(abs(a.z), abs(a.w)))
    isfinite(scale) || return a / l
    scaled = a / scale
    return scaled / norm(scaled)
end

lerp(a::Vec2, b::Vec2, t::Real) = Vec2(_stable_lerp(a.x, b.x, t), _stable_lerp(a.y, b.y, t))
lerp(a::Vec4, b::Vec4, t::Real) = Vec4(
    _stable_lerp(a.x, b.x, t), _stable_lerp(a.y, b.y, t),
    _stable_lerp(a.z, b.z, t), _stable_lerp(a.w, b.w, t))

# Component-wise families, generated for each vector type with its fields.
for (V, P, F) in ((:Vec2, :vec2, (:x, :y)),
                  (:Vec3, :vec3, (:x, :y, :z)),
                  (:Vec4, :vec4, (:x, :y, :z, :w)))
    N = length(F)
    comps(f) = (f(c) for c in F)
    @eval begin
        @inline function Base.getindex(v::$V, i::Integer)
            $(Expr(:block, (:(i == $k && return v.$(F[k])) for k in 1:N)...))
            throw(BoundsError(v, i))
        end
        function Base.setindex(v::$V{T}, value::S, i::Integer) where {T<:Real,S<:Real}
            1 <= i <= $N || throw(BoundsError(v, i))
            R = promote_type(T, S)
            return $V{R}($((:(i == $k ? convert(R, value) : convert(R, v.$(F[k])))
                            for k in 1:N)...))
        end
        $(Symbol(P, :_add_scalar))(v::$V, s::Real) = $V($(comps(c -> :(v.$c + s))...))
        $(Symbol(P, :_sub_scalar))(v::$V, s::Real) = $V($(comps(c -> :(v.$c - s))...))
        $(Symbol(P, :_multiply))(a::$V, b::$V) = $V($(comps(c -> :(a.$c * b.$c))...))
        $(Symbol(P, :_divide))(a::$V, b::$V) = $V($(comps(c -> :(a.$c / b.$c))...))
        $(Symbol(P, :_clamp_scalar))(v::$V, lo::Real, hi::Real) =
            $V($(comps(c -> :(_js_clamp(v.$c, lo, hi)))...))
        $(Symbol(P, :_floor))(v::$V) = $V($(comps(c -> :(floor(v.$c)))...))
        $(Symbol(P, :_ceil))(v::$V) = $V($(comps(c -> :(ceil(v.$c)))...))
        $(Symbol(P, :_round))(v::$V) = $V($(comps(c -> :(round(v.$c, RoundNearestTiesUp)))...))
        $(Symbol(P, :_round_to_zero))(v::$V) = $V($(comps(c -> :(trunc(v.$c)))...))
        $(Symbol(P, :_length_squared))(v::$V) =
            $(foldl((l, r) -> :($l + $r), comps(c -> :(v.$c * v.$c))))
        $(Symbol(P, :_manhattan_length))(v::$V) =
            $(foldl((l, r) -> :($l + $r), comps(c -> :(abs(v.$c)))))
        $(Symbol(P, :_set_length))(v::$V, len::Real) = normalize(v) * len
        $(Symbol(P, :_equals))(a::$V, b::$V) =
            $(foldl((l, r) -> :($l && $r), comps(c -> :(a.$c == b.$c))))
        function $(Symbol(P, :_from_array))(values::AbstractVector{<:Real}, offset::Integer=0)
            offset >= 0 || throw(ArgumentError($(string(P, "_from_array offset must be non-negative"))))
            base = firstindex(values) + offset
            return $V($((:(values[base + $(k - 1)]) for k in 1:N)...))
        end
        $(Symbol(P, :_to_array))(v::$V) = [$(comps(c -> :(v.$c))...)]
        function $(Symbol(P, :_to_array!))(dest::AbstractVector, v::$V, offset::Integer=0)
            offset >= 0 || throw(ArgumentError($(string(P, "_to_array! offset must be non-negative"))))
            base = firstindex(dest) + offset
            checkbounds(dest, base:(base + $(N - 1)))
            $(Expr(:block, (:(dest[base + $(k - 1)] = v.$(F[k])) for k in 1:N)...))
            return dest
        end
        function $(Symbol(P, :_from_buffer_attribute))(attribute::BufferAttribute, index::Integer)
            size = attribute.item_size
            size >= $N || throw(ArgumentError(string($(string(P, "_from_buffer_attribute needs an item size of at least ", N, ", got ")), size)))
            count = length(attribute.data) ÷ size
            1 <= index <= count || throw(BoundsError(attribute.data, (index - 1) * size + 1))
            base = (index - 1) * size
            return $V($((:(attribute.data[base + $k]) for k in 1:N)...))
        end
        $(Symbol(P, :_random))(; random=rand) = $V($((:(random()) for _ in 1:N)...))
    end
end

# Vec3 already has vec3_min, vec3_max, vec3_clamp and vec3_clamp_length.
for (V, P, F) in ((:Vec2, :vec2, (:x, :y)), (:Vec4, :vec4, (:x, :y, :z, :w)))
    comps(f) = (f(c) for c in F)
    @eval begin
        $(Symbol(P, :_min))(a::$V, b::$V) = $V($(comps(c -> :(min(a.$c, b.$c)))...))
        $(Symbol(P, :_max))(a::$V, b::$V) = $V($(comps(c -> :(max(a.$c, b.$c)))...))
        $(Symbol(P, :_clamp))(v::$V, lo::$V, hi::$V) =
            $V($(comps(c -> :(max(lo.$c, min(hi.$c, v.$c))))...))
        function $(Symbol(P, :_clamp_length))(v::$V, min_length::Real, max_length::Real)
            len = norm(v)
            divisor = iszero(_primal_value(len)) ? one(len) : len
            return (v / divisor) * _js_clamp(len, min_length, max_length)
        end
    end
end

"""
    getindex(v::Vec2, i), getindex(v::Vec3, i), getindex(v::Vec4, i)

Component `i` of `v` (1-based: `v[1]` is `x`, `v[4]` is `w`), three.js
`getComponent(i - 1)`. An index out of range raises `BoundsError` (three.js
throws an Error).
"""
Base.getindex(::Vec3, ::Integer)

"""
    Base.setindex(v::Vec2, value, i), Base.setindex(v::Vec3, value, i), Base.setindex(v::Vec4, value, i)

Copy of `v` with component `i` (1-based) replaced by `value`, promoting the
element type (three.js `setComponent(i - 1, value)`, which mutates `v`).
"""
Base.setindex(::Vec3, ::Real, ::Integer)

"""
    vec2_add_scalar(v, s), vec3_add_scalar(v, s), vec4_add_scalar(v, s)
    vec2_sub_scalar(v, s), vec3_sub_scalar(v, s), vec4_sub_scalar(v, s)

`v` with `s` added to or subtracted from every component (three.js
`addScalar`, `subScalar`). Adding and subtracting vectors, scaling by a scalar
and `addScaledVector` are `a + b`, `a - b`, `v * s` and `a + b * s`.
"""
vec3_add_scalar
@doc (@doc vec3_add_scalar) vec2_add_scalar
@doc (@doc vec3_add_scalar) vec4_add_scalar
@doc (@doc vec3_add_scalar) vec2_sub_scalar
@doc (@doc vec3_add_scalar) vec3_sub_scalar
@doc (@doc vec3_add_scalar) vec4_sub_scalar

"""
    vec2_multiply(a, b), vec3_multiply(a, b), vec4_multiply(a, b)
    vec2_divide(a, b), vec3_divide(a, b), vec4_divide(a, b)

Component-wise product and quotient (three.js `multiply`/`multiplyVectors` and
`divide`). Division by a zero component follows IEEE arithmetic, as in
three.js.
"""
vec3_multiply
@doc (@doc vec3_multiply) vec2_multiply
@doc (@doc vec3_multiply) vec4_multiply
@doc (@doc vec3_multiply) vec2_divide
@doc (@doc vec3_multiply) vec3_divide
@doc (@doc vec3_multiply) vec4_divide

"""
    vec2_min(a, b), vec4_min(a, b), vec2_max(a, b), vec4_max(a, b)
    vec2_clamp(v, lo, hi), vec4_clamp(v, lo, hi)

Component-wise minimum, maximum and clamp `max(lo, min(hi, v))` (three.js
`Vector2`/`Vector4` `min`, `max`, `clamp`; see [`vec3_min`](@ref)).
"""
vec2_min
@doc (@doc vec2_min) vec4_min
@doc (@doc vec2_min) vec2_max
@doc (@doc vec2_min) vec4_max
@doc (@doc vec2_min) vec2_clamp
@doc (@doc vec2_min) vec4_clamp

"""
    vec2_clamp_scalar(v, lo, hi), vec3_clamp_scalar(v, lo, hi), vec4_clamp_scalar(v, lo, hi)

Every component clamped as three.js `MathUtils.clamp(c, lo, hi)`, i.e.
`max(lo, min(hi, c))` (three.js `clampScalar`). When `lo > hi` the result is
`lo`.
"""
vec3_clamp_scalar
@doc (@doc vec3_clamp_scalar) vec2_clamp_scalar
@doc (@doc vec3_clamp_scalar) vec4_clamp_scalar

"""
    vec2_clamp_length(v, min_length, max_length), vec4_clamp_length(v, min_length, max_length)

`v` rescaled so its length lies in `[min_length, max_length]`; a zero vector
stays zero (three.js `Vector2.clampLength`, `Vector4.clampLength`; see
[`vec3_clamp_length`](@ref)).
"""
vec2_clamp_length
@doc (@doc vec2_clamp_length) vec4_clamp_length

"""
    vec2_floor(v), vec3_floor(v), vec4_floor(v)
    vec2_ceil(v), vec3_ceil(v), vec4_ceil(v)
    vec2_round(v), vec3_round(v), vec4_round(v)
    vec2_round_to_zero(v), vec3_round_to_zero(v), vec4_round_to_zero(v)

Component-wise `floor`, `ceil`, JavaScript `Math.round` (halves round toward
`+Inf`) and `Math.trunc` (three.js `floor`, `ceil`, `round`, `roundToZero`).
Signed zeros are kept as JavaScript keeps them.
"""
vec3_floor
for name in (:vec2_floor, :vec4_floor, :vec2_ceil, :vec3_ceil, :vec4_ceil,
             :vec2_round, :vec3_round, :vec4_round, :vec2_round_to_zero,
             :vec3_round_to_zero, :vec4_round_to_zero)
    @eval @doc (@doc vec3_floor) $name
end

"""
    vec2_length_squared(v), vec3_length_squared(v), vec4_length_squared(v)
    vec2_manhattan_length(v), vec3_manhattan_length(v), vec4_manhattan_length(v)

Squared Euclidean length (three.js `lengthSq`) and sum of absolute components
(`manhattanLength`). The Euclidean length is [`norm`](@ref).
"""
vec3_length_squared
for name in (:vec2_length_squared, :vec4_length_squared, :vec2_manhattan_length,
             :vec3_manhattan_length, :vec4_manhattan_length)
    @eval @doc (@doc vec3_length_squared) $name
end

"""
    vec2_set_length(v, length), vec3_set_length(v, length), vec4_set_length(v, length)

`normalize(v) * length` (three.js `setLength`); the zero vector stays zero.
"""
vec3_set_length
@doc (@doc vec3_set_length) vec2_set_length
@doc (@doc vec3_set_length) vec4_set_length

"""
    vec2_equals(a, b), vec3_equals(a, b), vec4_equals(a, b)

Whether every component compares equal with `==` (three.js `equals`, which
uses `===`: `0.0` equals `-0.0` and NaN equals nothing). Julia's default `==`
on these structs compares bit patterns instead.
"""
vec3_equals
@doc (@doc vec3_equals) vec2_equals
@doc (@doc vec3_equals) vec4_equals

"""
    vec2_from_array(values, offset=0), vec3_from_array(values, offset=0), vec4_from_array(values, offset=0)

Vector of the components `values[begin + offset]`, `values[begin + offset + 1]`,
... (three.js `fromArray(array, offset)`; `offset` counts skipped elements as in
three.js). Reading past the end raises `BoundsError` where three.js reads
`undefined`.
"""
vec3_from_array
@doc (@doc vec3_from_array) vec2_from_array
@doc (@doc vec3_from_array) vec4_from_array

"""
    vec2_to_array(v), vec3_to_array(v), vec4_to_array(v) -> Vector
    vec2_to_array!(dest, v, offset=0), vec3_to_array!(dest, v, offset=0), vec4_to_array!(dest, v, offset=0) -> dest

Components of `v` as a new vector, or written into `dest` starting
`offset` elements after its first index (three.js `toArray(array, offset)`).
"""
vec3_to_array
for name in (:vec2_to_array, :vec4_to_array, :vec2_to_array!, :vec3_to_array!,
             :vec4_to_array!)
    @eval @doc (@doc vec3_to_array) $name
end

"""
    vec2_from_buffer_attribute(attribute, index), vec3_from_buffer_attribute(attribute, index), vec4_from_buffer_attribute(attribute, index)

First two, three or four components of item `index` (1-based) of the
`BufferAttribute` (three.js `fromBufferAttribute(attribute, index - 1)`). The
attribute's `item_size` must be at least the vector's length: three.js would
read the next item's components there, which raises `ArgumentError` here.
"""
vec3_from_buffer_attribute
@doc (@doc vec3_from_buffer_attribute) vec2_from_buffer_attribute
@doc (@doc vec3_from_buffer_attribute) vec4_from_buffer_attribute

"""
    vec2_random(; random=rand), vec3_random(; random=rand), vec4_random(; random=rand)

Vector whose components are successive calls of `random()`, a zero-argument
function returning a number in `[0, 1)` (three.js `random`, which calls
`Math.random()` per component in order).
"""
vec3_random
@doc (@doc vec3_random) vec2_random
@doc (@doc vec3_random) vec4_random

"""
    vec3_random_direction(; random=rand) -> Vec3

Uniformly distributed unit vector (three.js `Vector3.randomDirection`):
`theta = 2π random()`, `u = 2 random() - 1`, then
`(sqrt(1-u²) cos(theta), u, sqrt(1-u²) sin(theta))`.
"""
function vec3_random_direction(; random=rand)
    theta = random() * π * 2
    u = random() * 2 - 1
    c = sqrt(1 - u * u)
    return Vec3(c * cos(theta), u, c * sin(theta))
end

"""
    vec2_distance_squared(a, b)
    vec2_manhattan_distance(a, b)

Squared Euclidean distance and sum of absolute coordinate differences
(three.js `Vector2.distanceToSquared`, `Vector2.manhattanDistanceTo`); the
distance is [`distance`](@ref).
"""
function vec2_distance_squared(a::Vec2, b::Vec2)
    dx, dy = a.x - b.x, a.y - b.y
    return dx * dx + dy * dy
end
@doc (@doc vec2_distance_squared)
vec2_manhattan_distance(a::Vec2, b::Vec2) = abs(a.x - b.x) + abs(a.y - b.y)

"""
    vec2_angle(v)

Angle in radians of `v` from the positive x axis, in `[0, 2π]` (three.js
`Vector2.angle`: `atan2(-y, -x) + π`).
"""
vec2_angle(v::Vec2) = atan(-v.y, -v.x) + π

"""
    vec2_angle_to(a, b)

Angle in radians, in `[0, π]`, between `a` and `b`; `π/2` when either is zero
(three.js `Vector2.angleTo`).
"""
function vec2_angle_to(a::Vec2, b::Vec2)
    denominator = sqrt(vec2_length_squared(a) * vec2_length_squared(b))
    iszero(_primal_value(denominator)) && return acos(zero(denominator / one(denominator)))
    theta = dot(a, b) / denominator
    return acos(_js_clamp(theta, -one(theta), one(theta)))
end

"""
    vec2_rotate_around(v, center, angle)

`v` rotated counter-clockwise by `angle` radians about `center` (three.js
`Vector2.rotateAround`).
"""
function vec2_rotate_around(v::Vec2, center::Vec2, angle::Real)
    c, s = cos(angle), sin(angle)
    x = v.x - center.x
    y = v.y - center.y
    return Vec2(x * c - y * s + center.x, x * s + y * c + center.y)
end

"""
    mat3_transform_vec2(m::Mat3, v::Vec2)

`v` as the point `(x, y, 1)` transformed by `m`, without a perspective divide
(three.js `Vector2.applyMatrix3`).
"""
function mat3_transform_vec2(m::Mat3, v::Vec2)
    e = m.e
    return Vec2(e[1] * v.x + e[4] * v.y + e[7], e[2] * v.x + e[5] * v.y + e[8])
end

"""
    mat3_get_column(m::Mat3, index) -> Vec3

Column `index` (1 to 3) of `m` (three.js `Vector3.setFromMatrix3Column(m,
index - 1)`).
"""
function mat3_get_column(m::Mat3, index::Integer)
    1 <= index <= 3 || throw(ArgumentError("mat3_get_column index must be in 1:3"))
    base = 3 * (index - 1)
    return Vec3(m.e[base + 1], m.e[base + 2], m.e[base + 3])
end

"""
    vec3_apply_normal_matrix(v, m::Mat3)

`normalize(m * v)` (three.js `Vector3.applyNormalMatrix`), for a normal matrix
from [`mat3_normal_matrix`](@ref).
"""
vec3_apply_normal_matrix(v::Vec3, m::Mat3) = normalize(mat3_transform_vec3(m, v))

"""
    vec3_transform_direction(v, m::Mat4)

`v` transformed by the upper-left 3×3 block of `m` and normalized (three.js
`Vector3.transformDirection`). [`mat4_transform_direction`](@ref) is the same
product without the normalization.
"""
vec3_transform_direction(v::Vec3, m::Mat4) = normalize(mat4_transform_direction(m, v))

"""
    vec4_axis_angle_from_quaternion(q) -> Vec4

Rotation axis in `x, y, z` and angle in radians in `w` of the unit quaternion
`q` (three.js `Vector4.setAxisAngleFromQuaternion`). When
`sqrt(1 - q.w²) < 1e-4` the axis is `(1, 0, 0)`. As in JavaScript, `|q.w| > 1`
gives NaN components instead of raising `DomainError`.
"""
function vec4_axis_angle_from_quaternion(q::Quaternion)
    angle = 2 * _js_acos(q.w)
    s = _js_sqrt(1 - q.w * q.w)
    if s < 0.0001
        o, z = one(angle), zero(angle)
        return Vec4(o, z, z, angle)
    end
    return Vec4(q.x / s, q.y / s, q.z / s, angle)
end

"""
    vec4_axis_angle_from_rotation_matrix(m::Mat4) -> Vec4

Rotation axis in `x, y, z` and angle in radians in `w` of the pure rotation in
the upper-left 3×3 block of `m` (three.js
`Vector4.setAxisAngleFromRotationMatrix`), with its tolerances: a nearly
symmetric block gives `(1, 0, 0, 0)` for a near-identity and a 180° rotation
otherwise, using three.js's fixed `0.707106781` components for a degenerate
axis.
"""
function vec4_axis_angle_from_rotation_matrix(m::Mat4)
    te = m.e
    m11, m12, m13 = te[1], te[5], te[9]
    m21, m22, m23 = te[2], te[6], te[10]
    m31, m32, m33 = te[3], te[7], te[11]
    epsilon = 0.01   # three.js margin for rounding errors
    epsilon2 = 0.1   # three.js margin between 0 and 180 degrees
    o = one(m11) / one(m11)
    z = zero(o)
    if abs(m12 - m21) < epsilon && abs(m13 - m31) < epsilon && abs(m23 - m32) < epsilon
        if abs(m12 + m21) < epsilon2 && abs(m13 + m31) < epsilon2 &&
           abs(m23 + m32) < epsilon2 && abs(m11 + m22 + m33 - 3) < epsilon2
            return Vec4(o, z, z, z)
        end
        angle = oftype(o, π)
        xx = (m11 + 1) / 2
        yy = (m22 + 1) / 2
        zz = (m33 + 1) / 2
        xy = (m12 + m21) / 4
        xz = (m13 + m31) / 4
        yz = (m23 + m32) / 4
        # three.js's literal 0.707106781 (not 1/√2) for a degenerate axis.
        h = oftype(o, 0.707106781)
        if xx > yy && xx > zz
            xx < epsilon && return Vec4(z, h, h, angle)
            x = sqrt(xx)
            return Vec4(x, xy / x, xz / x, angle)
        elseif yy > zz
            yy < epsilon && return Vec4(h, z, h, angle)
            y = sqrt(yy)
            return Vec4(xy / y, y, yz / y, angle)
        end
        zz < epsilon && return Vec4(h, h, z, angle)
        zc = sqrt(zz)
        return Vec4(xz / zc, yz / zc, zc, angle)
    end
    s = sqrt((m32 - m23) * (m32 - m23) + (m13 - m31) * (m13 - m31) +
             (m21 - m12) * (m21 - m12))
    abs(s) < 0.001 && (s = one(s))
    return Vec4((m32 - m23) / s, (m13 - m31) / s, (m21 - m12) / s,
                _js_acos((m11 + m22 + m33 - 1) / 2))
end

# ========================== Box2 ==========================
# three.js src/math/Box2.js, with the box3_* names of math.jl.

"""
    Box2(min::Vec2, max::Vec2)
    Box2()

Axis-aligned 2D box (three.js `Box2`). `Box2()` is the empty box with `+Inf`
minimum and `-Inf` maximum (three.js `makeEmpty`). Mixed element types promote.
"""
struct Box2{T<:Real}
    min::Vec2{T}
    max::Vec2{T}
end
Box2() = Box2(Vec2(Inf, Inf), Vec2(-Inf, -Inf))
function Box2(min::Vec2, max::Vec2)
    T = promote_type(typeof(min.x), typeof(max.x))
    return Box2{T}(convert(Vec2{T}, min), convert(Vec2{T}, max))
end

"""
    box2_is_empty(box)

`true` when some `max` component is below the matching `min` component
(three.js `Box2.isEmpty`). `Box2()` is empty.
"""
box2_is_empty(box::Box2) = box.max.x < box.min.x || box.max.y < box.min.y

"""
    box2_expand_by_point(box, p)
    box2_expand_by_vector(box, v)
    box2_expand_by_scalar(box, s)

`box` grown to contain `p`, or grown by `v` per axis or by `s` on every side
(three.js `Box2.expandByPoint`, `expandByVector`, `expandByScalar`). Negative
amounts shrink it.
"""
box2_expand_by_point(box::Box2, p::Vec2) =
    Box2(Vec2(min(box.min.x, p.x), min(box.min.y, p.y)),
         Vec2(max(box.max.x, p.x), max(box.max.y, p.y)))
@doc (@doc box2_expand_by_point)
box2_expand_by_vector(box::Box2, v::Vec2) = Box2(box.min - v, box.max + v)
@doc (@doc box2_expand_by_point)
box2_expand_by_scalar(box::Box2, s::Real) =
    Box2(Vec2(box.min.x + (-s), box.min.y + (-s)), Vec2(box.max.x + s, box.max.y + s))

"""
    box2_from_points(points) -> Box2

Smallest box containing every `Vec2` of `points` (three.js
`Box2.setFromPoints`); an empty collection gives `Box2()`.
"""
function box2_from_points(points)
    box = Box2()
    for point in points
        box = box2_expand_by_point(box, point)
    end
    return box
end

"""
    box2_from_center_and_size(center, size) -> Box2

Box centred on `center` with edge lengths `size` (three.js
`Box2.setFromCenterAndSize`).
"""
function box2_from_center_and_size(center::Vec2, size::Vec2)
    half = size * 0.5
    return Box2(center - half, center + half)
end

"""
    box2_center(box)
    box2_size(box)

Center and extent `max - min` of `box`; the origin and the zero vector for an
empty box (three.js `Box2.getCenter`, `Box2.getSize`). As for
[`box3_center`](@ref), a finite box whose `min + max` overflows still has a
finite center.
"""
function box2_center(box::Box2)
    if box2_is_empty(box)
        z = zero(box.min.x) / 2
        return Vec2(z, z)
    end
    return Vec2(_box3_midpoint(box.min.x, box.max.x), _box3_midpoint(box.min.y, box.max.y))
end
@doc (@doc box2_center)
function box2_size(box::Box2)
    if box2_is_empty(box)
        z = zero(box.min.x)
        return Vec2(z, z)
    end
    return box.max - box.min
end

"""
    box2_contains_point(box, p)
    box2_contains_box(a, b)
    box2_intersects_box(a, b)

Whether `p` lies inside or on `box`, whether `b` lies inside `a`, and whether
`a` and `b` overlap or touch (three.js `Box2.containsPoint`, `containsBox`,
`intersectsBox`; a NaN coordinate makes each test false).
"""
box2_contains_point(box::Box2, p::Vec2) =
    p.x >= box.min.x && p.x <= box.max.x && p.y >= box.min.y && p.y <= box.max.y
@doc (@doc box2_contains_point)
box2_contains_box(a::Box2, b::Box2) =
    a.min.x <= b.min.x && b.max.x <= a.max.x && a.min.y <= b.min.y && b.max.y <= a.max.y
@doc (@doc box2_contains_point)
box2_intersects_box(a::Box2, b::Box2) =
    b.max.x >= a.min.x && b.min.x <= a.max.x && b.max.y >= a.min.y && b.min.y <= a.max.y

"""
    box2_get_parameter(box, p) -> Vec2

`(p - min) ./ (max - min)` (three.js `Box2.getParameter`); an axis of zero
size divides by zero, as in three.js.
"""
box2_get_parameter(box::Box2, p::Vec2) =
    Vec2((p.x - box.min.x) / (box.max.x - box.min.x),
         (p.y - box.min.y) / (box.max.y - box.min.y))

"""
    box2_clamp_point(box, p)
    box2_distance_to_point(box, p)

Closest point of `box` to `p`, and the distance from `p` to `box`, zero inside
(three.js `Box2.clampPoint`, `Box2.distanceToPoint`).
"""
box2_clamp_point(box::Box2, p::Vec2) = vec2_clamp(p, box.min, box.max)
@doc (@doc box2_clamp_point)
box2_distance_to_point(box::Box2, p::Vec2) = distance(box2_clamp_point(box, p), p)

"""
    box2_intersect(a, b)
    box2_union(a, b)

Overlap of `a` and `b`, and the smallest box containing both (three.js
`Box2.intersect`, `Box2.union`). Disjoint boxes intersect in `Box2()`, as
three.js calls `makeEmpty`; integer boxes, which cannot hold infinities,
return the empty overlap itself.
"""
function box2_intersect(a::Box2, b::Box2)
    result = Box2(Vec2(max(a.min.x, b.min.x), max(a.min.y, b.min.y)),
                  Vec2(min(a.max.x, b.max.x), min(a.max.y, b.max.y)))
    box2_is_empty(result) || return result
    result.min.x isa Integer && return result
    inf = oftype(result.min.x, Inf)
    return Box2(Vec2(inf, inf), Vec2(-inf, -inf))
end
@doc (@doc box2_intersect)
box2_union(a::Box2, b::Box2) =
    Box2(Vec2(min(a.min.x, b.min.x), min(a.min.y, b.min.y)),
         Vec2(max(a.max.x, b.max.x), max(a.max.y, b.max.y)))

"""
    box2_translate(box, offset)

`box` moved by `offset` (three.js `Box2.translate`).
"""
box2_translate(box::Box2, offset::Vec2) = Box2(box.min + offset, box.max + offset)

"""
    box2_equals(a, b)

Whether the corners compare equal with `==`, so `0.0` equals `-0.0` (three.js
`Box2.equals`).
"""
box2_equals(a::Box2, b::Box2) = vec2_equals(a.min, b.min) && vec2_equals(a.max, b.max)

# ========================== Matrix2 ==========================
# three.js src/math/Matrix2.js.

"""
    Mat2(e::NTuple{4})
    Mat2()

2×2 matrix with column-major elements `(n11, n21, n12, n22)`, as three.js
`Matrix2.elements` (three.js `set(n11, n12, n21, n22)` takes the same entries
row by row). `Mat2()` is the identity (three.js `identity`).
"""
struct Mat2{T<:Real}
    e::NTuple{4,T}
end
Mat2{T}() where {T<:Real} = Mat2{T}((one(T), zero(T), zero(T), one(T)))
Mat2() = Mat2{Float64}()
@inline Base.convert(::Type{Mat2{T}}, matrix::Mat2{T}) where {T<:Real} = matrix
@inline Base.convert(::Type{Mat2{T}}, matrix::Mat2) where {T<:Real} =
    Mat2{T}(ntuple(i -> convert(T, matrix.e[i]), Val(4)))

"""
    mat2_from_array(values, offset=0) -> Mat2

Matrix whose column-major elements are `values[begin + offset]` to
`values[begin + offset + 3]` (three.js `Matrix2.fromArray(array, offset)`).
"""
function mat2_from_array(values::AbstractVector{<:Real}, offset::Integer=0)
    offset >= 0 || throw(ArgumentError("mat2_from_array offset must be non-negative"))
    base = firstindex(values) + offset
    a, b, c, d = promote(values[base], values[base + 1], values[base + 2], values[base + 3])
    return Mat2((a, b, c, d))
end
