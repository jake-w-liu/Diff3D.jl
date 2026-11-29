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

# Methods of the exported `dot`, `cross`, `norm`, `normalize`, `distance` and
# `lerp`, whose generic docstrings live in docs.jl (a method docstring here
# would replace them). three.js Vector4.dot, Vector2.cross (the scalar
# a.x*b.y - a.y*b.x), Vector2/Vector4 length, normalize, distanceTo and lerp.
dot(a::Vec4, b::Vec4) = a.x * b.x + a.y * b.y + a.z * b.z + a.w * b.w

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
            return $V($((:(_attribute_read(attribute, base + $k)) for k in 1:N)...))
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
read the next item's components there, which raises `ArgumentError` here. A
`normalized` integer attribute is decoded to `Float64` as three.js `getX`
decodes it (see [`denormalize_component`](@ref)).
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

# ========================== Matrix3 ==========================
# three.js src/math/Matrix3.js members not in math.jl.

"""
    mat3_from_array(values, offset=0) -> Mat3
    mat4_from_array(values, offset=0) -> Mat4

Matrix whose column-major elements are the 9 or 16 values starting `offset`
elements after the first index of `values` (three.js `Matrix3.fromArray`,
`Matrix4.fromArray`). Reading past the end raises `BoundsError`.
"""
function mat3_from_array(values::AbstractVector{<:Real}, offset::Integer=0)
    offset >= 0 || throw(ArgumentError("mat3_from_array offset must be non-negative"))
    base = firstindex(values) + offset
    checkbounds(values, base:(base + 8))
    return Mat3(promote(ntuple(i -> values[base + i - 1], Val(9))...))
end
@doc (@doc mat3_from_array)
function mat4_from_array(values::AbstractVector{<:Real}, offset::Integer=0)
    offset >= 0 || throw(ArgumentError("mat4_from_array offset must be non-negative"))
    base = firstindex(values) + offset
    checkbounds(values, base:(base + 15))
    return Mat4(promote(ntuple(i -> values[base + i - 1], Val(16))...))
end

"""
    mat3_to_array(m) -> Vector
    mat4_to_array(m) -> Vector
    mat3_to_array!(dest, m, offset=0) -> dest
    mat4_to_array!(dest, m, offset=0) -> dest

Column-major elements of `m` as a new vector, or written into `dest` starting
`offset` elements after its first index (three.js `Matrix3.toArray`,
`Matrix4.toArray`).
"""
mat3_to_array(m::Mat3) = collect(m.e)
@doc (@doc mat3_to_array) mat4_to_array(m::Mat4) = collect(m.e)
function _matrix_to_array!(dest::AbstractVector, elements::Tuple, offset::Integer, name)
    offset >= 0 || throw(ArgumentError("$name offset must be non-negative"))
    base = firstindex(dest) + offset
    checkbounds(dest, base:(base + length(elements) - 1))
    for i in eachindex(elements)
        dest[base + i - 1] = elements[i]
    end
    return dest
end
@doc (@doc mat3_to_array)
mat3_to_array!(dest::AbstractVector, m::Mat3, offset::Integer=0) =
    _matrix_to_array!(dest, m.e, offset, "mat3_to_array!")
@doc (@doc mat3_to_array)
mat4_to_array!(dest::AbstractVector, m::Mat4, offset::Integer=0) =
    _matrix_to_array!(dest, m.e, offset, "mat4_to_array!")

"""
    mat3_transpose_into_array!(dest, m, offset=0) -> dest

Write the transpose of `m` column by column into `dest` (three.js
`Matrix3.transposeIntoArray`, which takes no offset; `offset` counts skipped
elements).
"""
mat3_transpose_into_array!(dest::AbstractVector, m::Mat3, offset::Integer=0) =
    _matrix_to_array!(dest, mat3_transpose(m).e, offset, "mat3_transpose_into_array!")

"""
    mat3_equals(a, b)
    mat4_equals(a, b)

Whether every element compares equal with `==` (three.js `Matrix3.equals`,
`Matrix4.equals`, which use `!==`: `0.0` equals `-0.0` and NaN equals
nothing).
"""
mat3_equals(a::Mat3, b::Mat3) = all(i -> a.e[i] == b.e[i], 1:9)
@doc (@doc mat3_equals) mat4_equals(a::Mat4, b::Mat4) = all(i -> a.e[i] == b.e[i], 1:16)

"""
    mat3_extract_basis(m) -> (x_axis, y_axis, z_axis)

The three columns of `m` (three.js `Matrix3.extractBasis`).
"""
mat3_extract_basis(m::Mat3) = (mat3_get_column(m, 1), mat3_get_column(m, 2),
                               mat3_get_column(m, 3))

"""
    mat3_multiply_scalar(m, s)
    mat4_multiply_scalar(m, s)

Every element of `m` multiplied by `s` (three.js `Matrix3.multiplyScalar`,
`Matrix4.multiplyScalar`).
"""
mat3_multiply_scalar(m::Mat3, s::Real) = Mat3(map(x -> x * s, m.e))
@doc (@doc mat3_multiply_scalar) mat4_multiply_scalar(m::Mat4, s::Real) = Mat4(map(x -> x * s, m.e))

@inline _float_type(a, b) = float(promote_type(typeof(a), typeof(b)))

"""
    mat3_translation(tx, ty) / mat3_translation(v::Vec2)
    mat3_rotation(theta)
    mat3_scaling(sx, sy)

2D homogeneous translation, counter-clockwise rotation by `theta` radians, and
scale matrices (three.js `Matrix3.makeTranslation`, `makeRotation`,
`makeScale`). Integer arguments give `Float64` matrices; floating-point types
are kept.
"""
function mat3_translation(tx::Real, ty::Real)
    T = _float_type(tx, ty)
    o, l = zero(T), one(T)
    return Mat3{T}((l, o, o, o, l, o, convert(T, tx), convert(T, ty), l))
end
mat3_translation(v::Vec2) = mat3_translation(v.x, v.y)
@doc (@doc mat3_translation)
function mat3_rotation(theta::Real)
    c, s = cos(theta), sin(theta)
    o, l = zero(c), one(c)
    return Mat3((c, s, o, -s, c, o, o, o, l))
end
@doc (@doc mat3_translation)
function mat3_scaling(sx::Real, sy::Real)
    T = _float_type(sx, sy)
    o, l = zero(T), one(T)
    return Mat3{T}((convert(T, sx), o, o, o, convert(T, sy), o, o, o, l))
end

"""
    mat3_scale(m, sx, sy)
    mat3_rotate(m, theta)
    mat3_translate(m, tx, ty)

`m` premultiplied by [`mat3_scaling`](@ref)`(sx, sy)`, by
[`mat3_rotation`](@ref)`(-theta)`, or by [`mat3_translation`](@ref)`(tx, ty)`
(three.js `Matrix3.scale`, `rotate` and `translate`, deprecated in three.js
r185 in favour of the `make*` builders).
"""
mat3_scale(m::Mat3, sx::Real, sy::Real) = mat3_scaling(sx, sy) * m
@doc (@doc mat3_scale) mat3_rotate(m::Mat3, theta::Real) = mat3_rotation(-theta) * m
@doc (@doc mat3_scale) mat3_translate(m::Mat3, tx::Real, ty::Real) = mat3_translation(tx, ty) * m

# ========================== Matrix4 ==========================

"""
    mat4_from_mat3(m::Mat3) -> Mat4

Affine matrix with `m` as its upper-left block and an identity remainder
(three.js `Matrix4.setFromMatrix3`).
"""
function mat4_from_mat3(m::Mat3)
    e = m.e
    o, l = zero(e[1]), one(e[1])
    return Mat4((e[1], e[2], e[3], o, e[4], e[5], e[6], o, e[7], e[8], e[9], o, o, o, o, l))
end

"""
    mat4_determinant_affine(m)

Determinant of the upper-left 3×3 block of `m` (three.js
`Matrix4.determinantAffine`).
"""
mat4_determinant_affine(m::Mat4) = _mat4_determinant_affine(m)

"""
    mat4_look_at_rotation(eye, target, up) -> Mat4

Rotation whose columns are the basis of a camera at `eye` looking towards
`target` with `up` (three.js `Matrix4.lookAt` applied to an identity matrix:
no translation). [`mat4_look_at`](@ref) returns its inverse with the
translation, the view matrix.
"""
function mat4_look_at_rotation(eye::Vec3, target::Vec3, up::Vec3)
    view = mat4_look_at(eye, target, up).e
    o, l = zero(view[1]), one(view[1])
    return Mat4((view[1], view[5], view[9], o, view[2], view[6], view[10], o,
                 view[3], view[7], view[11], o, o, o, o, l))
end

@noinline _throw_coordinate_system(name, value) =
    throw(ArgumentError("$name coordinate_system must be :webgl or :webgpu, got $(repr(value))"))

"""
    mat4_make_perspective(left, right, top, bottom, near, far;
                          coordinate_system=:webgl, reversed_depth=false) -> Mat4

Off-axis perspective projection of the frustum through the near-plane
rectangle `left`..`right`, `bottom`..`top` (three.js
`Matrix4.makePerspective`, with its argument order). `coordinate_system` is
`:webgl` (clip depth `[-1, 1]`) or `:webgpu` (`[0, 1]`); `reversed_depth=true`
maps `near` to 1 and `far` to 0. As in three.js the bounds are not validated:
degenerate bounds give infinite or NaN entries. [`mat4_perspective`](@ref)
builds the symmetric projection from a field of view.
"""
function mat4_make_perspective(left::Real, right::Real, top::Real, bottom::Real,
                               near::Real, far::Real; coordinate_system::Symbol=:webgl,
                               reversed_depth::Bool=false)
    coordinate_system === :webgl || coordinate_system === :webgpu ||
        _throw_coordinate_system("mat4_make_perspective", coordinate_system)
    x = 2 * near / (right - left)
    y = 2 * near / (top - bottom)
    a = (right + left) / (right - left)
    b = (top + bottom) / (top - bottom)
    if reversed_depth
        c = near / (far - near)
        d = (far * near) / (far - near)
    elseif coordinate_system === :webgl
        c = -(far + near) / (far - near)
        d = (-2 * far * near) / (far - near)
    else
        c = -far / (far - near)
        d = (-far * near) / (far - near)
    end
    x, y, a, b, c, d = promote(x, y, a, b, c, d)
    o = zero(x)
    return Mat4((x, o, o, o, o, y, o, o, a, b, c, -one(x), o, o, d, o))
end

# ========================== Quaternion ==========================

"""
    quat_length_squared(q)
    quat_length(q)

Squared length and length of `q` as a 4-vector (three.js
`Quaternion.lengthSq`, `Quaternion.length`).
"""
quat_length_squared(q::Quaternion) = q.x * q.x + q.y * q.y + q.z * q.z + q.w * q.w
@doc (@doc quat_length_squared) quat_length(q::Quaternion) = _norm4(q.x, q.y, q.z, q.w)

"""
    quat_equals(a, b)

Whether the components compare equal with `==` (three.js `Quaternion.equals`).
"""
quat_equals(a::Quaternion, b::Quaternion) =
    a.x == b.x && a.y == b.y && a.z == b.z && a.w == b.w

"""
    quat_from_array(values, offset=0) -> Quaternion
    quat_to_array(q) -> Vector
    quat_to_array!(dest, q, offset=0) -> dest
    quat_from_buffer_attribute(attribute, index) -> Quaternion

Array and `BufferAttribute` conversions in `x, y, z, w` order with the
conventions of [`vec4_from_array`](@ref) (three.js `Quaternion.fromArray`,
`toArray`, `toJSON` and `fromBufferAttribute`).
"""
function quat_from_array(values::AbstractVector{<:Real}, offset::Integer=0)
    v = vec4_from_array(values, offset)
    return Quaternion(v.x, v.y, v.z, v.w)
end
@doc (@doc quat_from_array) quat_to_array(q::Quaternion) = [q.x, q.y, q.z, q.w]
@doc (@doc quat_from_array)
quat_to_array!(dest::AbstractVector, q::Quaternion, offset::Integer=0) =
    vec4_to_array!(dest, Vec4(q.x, q.y, q.z, q.w), offset)
@doc (@doc quat_from_array)
function quat_from_buffer_attribute(attribute::BufferAttribute, index::Integer)
    v = vec4_from_buffer_attribute(attribute, index)
    return Quaternion(v.x, v.y, v.z, v.w)
end

"""
    quat_multiply_flat!(dst, dst_offset, src0, src_offset0, src1, src_offset1) -> dst

Product of the quaternions stored at `src0` and `src1` (four consecutive
`x, y, z, w` elements after the given offsets) written into `dst` (three.js
`Quaternion.multiplyQuaternionsFlat`). Offsets count skipped elements, as in
three.js.
"""
function quat_multiply_flat!(dst::AbstractVector, dst_offset::Integer,
                             src0::AbstractVector, src_offset0::Integer,
                             src1::AbstractVector, src_offset1::Integer)
    a = vec4_from_array(src0, src_offset0)
    b = vec4_from_array(src1, src_offset1)
    x0, y0, z0, w0 = a.x, a.y, a.z, a.w
    x1, y1, z1, w1 = b.x, b.y, b.z, b.w
    # three.js's term order (Quaternion.js multiplyQuaternionsFlat).
    return vec4_to_array!(dst, Vec4(x0 * w1 + w0 * x1 + y0 * z1 - z0 * y1,
                                    y0 * w1 + w0 * y1 + z0 * x1 - x0 * z1,
                                    z0 * w1 + w0 * z1 + x0 * y1 - y0 * x1,
                                    w0 * w1 - x0 * x1 - y0 * y1 - z0 * z1), dst_offset)
end

"""
    quat_slerp_flat!(dst, dst_offset, src0, src_offset0, src1, src_offset1, t) -> dst

Spherical interpolation from the quaternion at `src0` to the one at `src1`,
written into `dst` (three.js `Quaternion.slerpFlat`): identical inputs are
copied, the shorter arc is taken, and a dot product of at least 0.9995 uses a
normalized linear interpolation. Offsets count skipped elements.
"""
function quat_slerp_flat!(dst::AbstractVector, dst_offset::Integer,
                          src0::AbstractVector, src_offset0::Integer,
                          src1::AbstractVector, src_offset1::Integer, t::Real)
    a = vec4_from_array(src0, src_offset0)
    b = vec4_from_array(src1, src_offset1)
    x0, y0, z0, w0 = a.x, a.y, a.z, a.w
    x1, y1, z1, w1 = b.x, b.y, b.z, b.w
    if w0 != w1 || x0 != x1 || y0 != y1 || z0 != z1
        d = x0 * x1 + y0 * y1 + z0 * z1 + w0 * w1
        if d < 0
            x1, y1, z1, w1, d = -x1, -y1, -z1, -w1, -d
        end
        s = 1 - t
        if d < 0.9995
            theta = acos(d)
            sine = sin(theta)
            s = sin(s * theta) / sine
            t = sin(t * theta) / sine
            x0, y0, z0, w0 = x0 * s + x1 * t, y0 * s + y1 * t, z0 * s + z1 * t, w0 * s + w1 * t
        else
            x0, y0, z0, w0 = x0 * s + x1 * t, y0 * s + y1 * t, z0 * s + z1 * t, w0 * s + w1 * t
            f = 1 / sqrt(x0 * x0 + y0 * y0 + z0 * z0 + w0 * w0)
            x0, y0, z0, w0 = x0 * f, y0 * f, z0 * f, w0 * f
        end
    end
    return vec4_to_array!(dst, Vec4(x0, y0, z0, w0), dst_offset)
end

# ========================== Euler ==========================

"""
    euler_reorder(e::Euler, order::Symbol) -> Euler

The same rotation as `e` expressed in intrinsic `order` (three.js
`Euler.reorder`, through a quaternion; see [`euler_from_quaternion`](@ref) for
the gimbal-lock band).
"""
euler_reorder(e::Euler, order::Symbol) =
    euler_from_quaternion(quat_from_euler(e.x, e.y, e.z; order=e.order), order)

"""
    euler_equals(a, b)

Whether the angles compare equal with `==` and the orders match (three.js
`Euler.equals`).
"""
euler_equals(a::Euler, b::Euler) =
    a.x == b.x && a.y == b.y && a.z == b.z && a.order === b.order

const _EULER_ORDERS = (:XYZ, :YXZ, :ZXY, :ZYX, :YZX, :XZY)

"""
    euler_from_array(values) -> Euler
    euler_to_array(e) -> (x, y, z, order)

`Euler` from `(x, y, z)` or `(x, y, z, order)`, given as a tuple or vector
whose optional fourth element is an order `Symbol` (default `:XYZ`), and back
(three.js `Euler.fromArray`, `Euler.toArray`). An unknown order raises
`ArgumentError`.
"""
function euler_from_array(values::Union{Tuple,AbstractVector})
    n = length(values)
    3 <= n <= 4 || throw(ArgumentError("euler_from_array needs 3 or 4 elements, got $n"))
    first = firstindex(values)
    order = n == 4 ? values[first + 3] : :XYZ
    order isa Symbol && order in _EULER_ORDERS ||
        throw(ArgumentError("euler_from_array order must be one of $(_EULER_ORDERS), got $(repr(order))"))
    return Euler(values[first], values[first + 1], values[first + 2], order)
end
@doc (@doc euler_from_array) euler_to_array(e::Euler) = (e.x, e.y, e.z, e.order)

# ========================== Line3 ==========================

# Vector3.dot as three.js evaluates it, for formulas that branch on its value.
@inline _js_dot3(a::Vec3, b::Vec3) = a.x * b.x + a.y * b.y + a.z * b.z

"""
    line3_length_squared(line)

Squared length of the segment (three.js `Line3.distanceSq`;
[`line3_length`](@ref) is `Line3.distance`).
"""
line3_length_squared(l::Line3) = vec3_distance_squared(l.start, l.finish)

"""
    line3_equals(a, b)

Whether both endpoints compare equal with `==` (three.js `Line3.equals`).
"""
line3_equals(a::Line3, b::Line3) =
    vec3_equals(a.start, b.start) && vec3_equals(a.finish, b.finish)

"""
    line3_apply_matrix4(line, m)

Both endpoints transformed by `m` with [`mat4_transform_point`](@ref)
(three.js `Line3.applyMatrix4`).
"""
line3_apply_matrix4(l::Line3, m::Mat4) =
    Line3(mat4_transform_point(m, l.start), mat4_transform_point(m, l.finish))

"""
    line3_distance_sq_to_line3(a, b) -> (distance_sq, point_on_a, point_on_b)

Squared distance between the segments `a` and `b` and their closest points
(three.js `Line3.distanceSqToLine3`, after Ericson's Real-Time Collision
Detection 5.1.9, with its `1e-16` degenerate-segment threshold and the start
of `a` as the choice for parallel segments).

When both segments are points (squared lengths at most `1e-16`) the closest
points are `a.start` and `b.start`. three.js returns the same distance but
leaves `a.start - b.start` in its first closest-point target (Line3.js
`c1.copy(p1); c2.copy(p2); c1.sub(c2)`), which is not a point of `a`.
"""
function line3_distance_sq_to_line3(l1::Line3, l2::Line3)
    epsilon = 1e-8 * 1e-8
    p1, p2, q1, q2 = l1.start, l2.start, l1.finish, l2.finish
    d1 = q1 - p1
    d2 = q2 - p2
    r = p1 - p2
    a = _js_dot3(d1, d1)
    e = _js_dot3(d2, d2)
    f = _js_dot3(d2, r)
    if a <= epsilon && e <= epsilon
        offset = p1 - p2
        return _js_dot3(offset, offset), p1 + _zero_vec3(p2), p2 + _zero_vec3(p1)
    end
    if a <= epsilon
        t = _js_clamp(f / e, 0, 1)
        s = zero(t)
    else
        c = _js_dot3(d1, r)
        if e <= epsilon
            s = _js_clamp(-c / a, 0, 1)
            t = zero(s)
        else
            b = _js_dot3(d1, d2)
            denom = a * e - b * b
            s = denom != 0 ? _js_clamp((b * f - c * e) / denom, 0, 1) : zero(f / e)
            t = (b * s + f) / e
            if t < 0
                t = zero(t)
                s = _js_clamp(-c / a, 0, 1)
            elseif t > 1
                t = one(t)
                s = _js_clamp((b - c) / a, 0, 1)
            end
        end
    end
    c1 = p1 + d1 * s
    c2 = p2 + d2 * t
    return vec3_distance_squared(c1, c2), c1, c2
end

# ========================== Plane ==========================

"""
    plane_negate(plane)

The same plane facing the other way: normal and constant negated (three.js
`Plane.negate`).
"""
plane_negate(p::Plane) = Plane(-p.normal, p.constant * -1)

"""
    plane_distance_to_sphere(plane, sphere)

Signed distance from `plane` to the surface of `sphere` (three.js
`Plane.distanceToSphere`).
"""
plane_distance_to_sphere(p::Plane, s::BoundingSphere) =
    plane_distance_to_point(p, s.center) - s.radius

"""
    plane_translate(plane, offset)

`plane` moved by `offset` (three.js `Plane.translate`: the constant decreases
by `dot(offset, normal)`).
"""
plane_translate(p::Plane, offset::Vec3) = Plane(p.normal, p.constant - _js_dot3(offset, p.normal))

"""
    plane_equals(a, b)

Whether normals and constants compare equal with `==` (three.js
`Plane.equals`).
"""
plane_equals(a::Plane, b::Plane) = vec3_equals(a.normal, b.normal) && a.constant == b.constant

# ========================== Sphere ==========================

"""
    sphere_from_points(points[, center]) -> BoundingSphere

Sphere around `center` (by default the center of the points' bounding box)
whose radius reaches the farthest point (three.js `Sphere.setFromPoints`); no
points give radius 0.
"""
function sphere_from_points(points, center::Vec3)
    max_radius_sq = zero(center.x * center.x)
    for point in points
        max_radius_sq = max(max_radius_sq, vec3_distance_squared(center, point))
    end
    return BoundingSphere(center, sqrt(max_radius_sq))
end
sphere_from_points(points) = sphere_from_points(points, box3_center(box3_from_points(points)))

"""
    sphere_make_empty() -> BoundingSphere{Float64}

The empty sphere: center at the origin and radius `-1` (three.js
`Sphere.makeEmpty`); [`sphere_is_empty`](@ref) is `true` for it.
"""
sphere_make_empty() = BoundingSphere(Vec3(0.0, 0.0, 0.0), -1.0)

"""
    sphere_translate(sphere, offset)

`sphere` with its center moved by `offset` (three.js `Sphere.translate`).
"""
sphere_translate(s::BoundingSphere, offset::Vec3) = BoundingSphere(s.center + offset, s.radius)

"""
    sphere_equals(a, b)

Whether centers and radii compare equal with `==` (three.js `Sphere.equals`).
"""
sphere_equals(a::BoundingSphere, b::BoundingSphere) =
    vec3_equals(a.center, b.center) && a.radius == b.radius

# ========================== JSON forms ==========================

"""
    box3_to_json(box) -> Dict{String,Any}
    box3_from_json(json::AbstractDict) -> Box3
    sphere_to_json(sphere) -> Dict{String,Any}
    sphere_from_json(json::AbstractDict) -> BoundingSphere
    plane_to_json(plane) -> Dict{String,Any}
    plane_from_json(json::AbstractDict) -> Plane

The JSON objects of three.js `Box3.toJSON` (`"min"`, `"max"` arrays),
`Sphere.toJSON` (`"radius"`, `"center"`) and `Plane.toJSON` (`"normal"`,
`"constant"`), and the values `fromJSON` reads back from them. A missing key
raises `KeyError`.
"""
box3_to_json(b::Box3) = Dict{String,Any}("min" => vec3_to_array(b.min), "max" => vec3_to_array(b.max))
@doc (@doc box3_to_json)
box3_from_json(json::AbstractDict) = Box3(vec3_from_array(json["min"]), vec3_from_array(json["max"]))
@doc (@doc box3_to_json)
sphere_to_json(s::BoundingSphere) =
    Dict{String,Any}("radius" => s.radius, "center" => vec3_to_array(s.center))
@doc (@doc box3_to_json)
sphere_from_json(json::AbstractDict) =
    BoundingSphere(vec3_from_array(json["center"]), json["radius"])
@doc (@doc box3_to_json)
plane_to_json(p::Plane) = Dict{String,Any}("normal" => vec3_to_array(p.normal), "constant" => p.constant)
@doc (@doc box3_to_json)
plane_from_json(json::AbstractDict) = Plane(vec3_from_array(json["normal"]), json["constant"])

# ========================== Spherical ==========================

"""
    spherical_make_safe(s::Spherical)

`s` with `phi` clamped to `[1e-6, π - 1e-6]`, away from the poles (three.js
`Spherical.makeSafe`).
"""
function spherical_make_safe(s::Spherical)
    # three.js EPS = 0.000001; the bounds take phi's floating-point type so a
    # Float32 Spherical stays Float32 (Float64 bounds are the three.js values).
    F = float(typeof(s.phi))
    eps = 0.000001
    return Spherical(s.radius, _js_clamp(s.phi, convert(F, eps), convert(F, π - eps)), s.theta)
end

# ========================== Triangle ==========================

"""
    triangle_from_points_and_indices(points, i0, i1, i2) -> Triangle

Triangle of `points[i0]`, `points[i1]` and `points[i2]` (three.js
`Triangle.setFromPointsAndIndices`, with Julia indices).
"""
triangle_from_points_and_indices(points::AbstractVector{<:Vec3}, i0::Integer, i1::Integer,
                                 i2::Integer) = Triangle(points[i0], points[i1], points[i2])

"""
    triangle_from_attribute_and_indices(attribute, i0, i1, i2) -> Triangle

Triangle of items `i0`, `i1`, `i2` (1-based) of a `BufferAttribute` with at
least three components (three.js `Triangle.setFromAttributeAndIndices`).
"""
triangle_from_attribute_and_indices(attribute::BufferAttribute, i0::Integer, i1::Integer,
                                    i2::Integer) =
    Triangle(vec3_from_buffer_attribute(attribute, i0), vec3_from_buffer_attribute(attribute, i1),
             vec3_from_buffer_attribute(attribute, i2))

@inline _attribute_vector(::Type{Vec2}, attribute, index) = vec2_from_buffer_attribute(attribute, index)
@inline _attribute_vector(::Type{Vec3}, attribute, index) = vec3_from_buffer_attribute(attribute, index)
@inline _attribute_vector(::Type{Vec4}, attribute, index) = vec4_from_buffer_attribute(attribute, index)

"""
    triangle_interpolated_attribute(attribute, i1, i2, i3, barycoord::Vec3, V=Vec3)

Items `i1`, `i2`, `i3` (1-based) of a `BufferAttribute`, read as vectors of
type `V` (`Vec2`, `Vec3` or `Vec4`; the item size must be at least their
length) and weighted by the components of `barycoord` (three.js
`Triangle.getInterpolatedAttribute`, whose `target` type selects `V`).
"""
function triangle_interpolated_attribute(attribute::BufferAttribute, i1::Integer, i2::Integer,
                                         i3::Integer, barycoord::Vec3,
                                         ::Type{V}=Vec3) where {V<:Union{Vec2,Vec3,Vec4}}
    v1 = _attribute_vector(V, attribute, i1)
    v2 = _attribute_vector(V, attribute, i2)
    v3 = _attribute_vector(V, attribute, i3)
    # target.setScalar(0) followed by three addScaledVector calls, in order.
    z = zero(v1.x * barycoord.x)
    origin = V === Vec2 ? Vec2(z, z) : V === Vec3 ? Vec3(z, z, z) : Vec4(z, z, z, z)
    return ((origin + v1 * barycoord.x) + v2 * barycoord.y) + v3 * barycoord.z
end

"""
    triangle_equals(a, b)

Whether all three vertices compare equal with `==` (three.js
`Triangle.equals`).
"""
triangle_equals(a::Triangle, b::Triangle) =
    vec3_equals(a.a, b.a) && vec3_equals(a.b, b.b) && vec3_equals(a.c, b.c)

# ========================== Color ==========================

"""
    color_add_scalar(c, s)

`c` with `s` added to every channel (three.js `Color.addScalar`). Adding,
multiplying and scaling colors are `a + b`, `a * b` and `c * s`.
"""
color_add_scalar(c::Color3, s::Real) = Color3(c.r + s, c.g + s, c.b + s)

"""
    color_sub(a, b)

`a - b` per channel, clamped below at zero (three.js `Color.sub`, which uses
`Math.max(0, a - b)`).
"""
color_sub(a::Color3, b::Color3) =
    Color3(max(zero(a.r), a.r - b.r), max(zero(a.g), a.g - b.g), max(zero(a.b), a.b - b.b))

"""
    color_apply_matrix3(c, m::Mat3)

`m * (r, g, b)` (three.js `Color.applyMatrix3`).
"""
function color_apply_matrix3(c::Color3, m::Mat3)
    v = mat3_transform_vec3(m, Vec3(c.r, c.g, c.b))
    return Color3(v.x, v.y, v.z)
end

"""
    color_from_array(values, offset=0) -> Color3
    color_to_array(c) -> Vector
    color_to_array!(dest, c, offset=0) -> dest
    color_from_buffer_attribute(attribute, index) -> Color3

Array and `BufferAttribute` conversions of the working-space `r, g, b`
channels with the conventions of [`vec3_from_array`](@ref) (three.js
`Color.fromArray`, `toArray`, `fromBufferAttribute`). three.js `Color.toJSON`
is [`color_hex`](@ref).
"""
function color_from_array(values::AbstractVector{<:Real}, offset::Integer=0)
    v = vec3_from_array(values, offset)
    return Color3(v.x, v.y, v.z)
end
@doc (@doc color_from_array) color_to_array(c::Color3) = [c.r, c.g, c.b]
@doc (@doc color_from_array)
color_to_array!(dest::AbstractVector, c::Color3, offset::Integer=0) =
    vec3_to_array!(dest, Vec3(c.r, c.g, c.b), offset)
@doc (@doc color_from_array)
function color_from_buffer_attribute(attribute::BufferAttribute, index::Integer)
    v = vec3_from_buffer_attribute(attribute, index)
    return Color3(v.x, v.y, v.z)
end

# ========================== Layers ==========================

"""
    layers_is_enabled(layers::Layers, channel::Integer) -> Bool

Whether `channel` (0 to 31) is enabled in `layers` (three.js
`Layers.isEnabled`; as with JavaScript's shift, the channel is taken modulo
32).
"""
function layers_is_enabled(layers, channel::Integer)
    # `Layers` is defined after this file (objects.jl), so the argument type is
    # checked here instead of in the signature.
    layers isa Layers || throw(MethodError(layers_is_enabled, (layers, channel)))
    return (layers.mask & (UInt32(1) << (channel & 31))) != 0
end

# ========================== MathUtils ==========================

"""
    DEG2RAD
    RAD2DEG

`π / 180` and `180 / π` as `Float64` (three.js `MathUtils.DEG2RAD` and
`MathUtils.RAD2DEG`); [`deg_to_rad`](@ref) and [`rad_to_deg`](@ref) convert in
the argument's own type.
"""
const DEG2RAD = π / 180
@doc (@doc DEG2RAD) const RAD2DEG = 180 / π

# three.js MathUtils.lerp, (1 - t) * x + t * y, as a method of the exported
# `lerp` (documented in docs.jl).
lerp(x::Real, y::Real, t::Real) = (1 - t) * x + t * y

# ========================== Ray ==========================

"""
    ray_look_at(ray, point)

`ray` with its direction pointing from the origin to `point`, normalized
(three.js `Ray.lookAt`).
"""
ray_look_at(ray::Ray, point::Vec3) = Ray(ray.origin, normalize(point - ray.origin))

"""
    ray_recast(ray, t)

`ray` with its origin moved to `ray_at(ray, t)` (three.js `Ray.recast`).
"""
ray_recast(ray::Ray, t::Real) = Ray(ray_at(ray, t), ray.direction)

"""
    ray_equals(a, b)

Whether origins and directions compare equal with `==` (three.js
`Ray.equals`).
"""
ray_equals(a::Ray, b::Ray) =
    vec3_equals(a.origin, b.origin) && vec3_equals(a.direction, b.direction)

"""
    ray_intersect_triangle(ray, a, b, c, backface_culling=false) -> Vec3 or nothing

Point where `ray` crosses the triangle `a`, `b`, `c`, or `nothing` (three.js
r186 `Ray.intersectTriangle`, the watertight test of Woop, Benthin and Wald,
reproduced branch for branch). With `backface_culling`, only a triangle whose
counter-clockwise front faces the ray is hit. Unlike
[`ray_triangle_intersect`](@ref), the raycaster's validated primitive that
returns a distance with a tolerance, this returns the point and has no
tolerance.
"""
function ray_intersect_triangle(ray::Ray, a::Vec3, b::Vec3, c::Vec3,
                                backface_culling::Bool=false)
    origin, direction = ray.origin, ray.direction
    dx, dy, dz = direction.x, direction.y, direction.z
    aox, aoy, aoz = a.x - origin.x, a.y - origin.y, a.z - origin.z
    box, boy, boz = b.x - origin.x, b.y - origin.y, b.z - origin.z
    cox, coy, coz = c.x - origin.x, c.y - origin.y, c.z - origin.z
    adx, ady, adz = abs(dx), abs(dy), abs(dz)
    # Permute so the dominant direction axis becomes k_z, keeping handedness.
    if adx >= ady && adx >= adz
        dkz, akz, bkz, ckz = dx, aox, box, cox
        dkx, dky, akx, aky, bkx, bky, ckx, cky = dx >= 0 ?
            (dy, dz, aoy, aoz, boy, boz, coy, coz) :
            (dz, dy, aoz, aoy, boz, boy, coz, coy)
    elseif ady >= adz
        dkz, akz, bkz, ckz = dy, aoy, boy, coy
        dkx, dky, akx, aky, bkx, bky, ckx, cky = dy >= 0 ?
            (dz, dx, aoz, aox, boz, box, coz, cox) :
            (dx, dz, aox, aoz, box, boz, cox, coz)
    else
        dkz, akz, bkz, ckz = dz, aoz, boz, coz
        dkx, dky, akx, aky, bkx, bky, ckx, cky = dz >= 0 ?
            (dx, dy, aox, aoy, box, boy, cox, coy) :
            (dy, dx, aoy, aox, boy, box, coy, cox)
    end
    dkz == 0 && return nothing
    sx, sy, sz = dkx / dkz, dky / dkz, 1 / dkz
    ax, ay = akx - sx * akz, aky - sy * akz
    bx, by = bkx - sx * bkz, bky - sy * bkz
    cx, cy = ckx - sx * ckz, cky - sy * ckz
    u = cx * by - cy * bx
    v = ax * cy - ay * cx
    w = bx * ay - by * ax
    if backface_culling
        (u < 0 || v < 0 || w < 0) && return nothing
    else
        ((u < 0 || v < 0 || w < 0) && (u > 0 || v > 0 || w > 0)) && return nothing
    end
    det = u + v + w
    det == 0 && return nothing
    t_scaled = sz * (u * akz + v * bkz + w * ckz)
    (det > 0 ? t_scaled < 0 : t_scaled > 0) && return nothing
    return ray_at(ray, t_scaled / det)
end

# ========================== SphericalHarmonics3 ==========================
# three.js src/math/SphericalHarmonics3.js.

"""
    SphericalHarmonics3(coefficients)
    SphericalHarmonics3()
    SphericalHarmonics3(probe::LightProbe)

Second-order spherical harmonics: nine coefficients, each a `Vec3` or a
`Color3`, in three.js order L00, L1-1, L10, L11, L2-2, L2-1, L20, L21, L22
(three.js `SphericalHarmonics3`). `coefficients` is a tuple or vector of nine
values of one kind; their element types are promoted. `SphericalHarmonics3()`
is nine zero `Vec3{Float64}` (three.js `new SphericalHarmonics3()` and
`zero`), and `zero(sh)` zeros any value. `SphericalHarmonics3(probe)` returns
the `sh` coefficients a [`LightProbe`](@ref) stores, as `Color3{Float64}`.
`SphericalHarmonics3{C}(sh)` converts the coefficients to kind `C` (for example
`Color3{Float64}` from `Vec3`). `sh[i]` is coefficient `i` (1-based).

The value is immutable: the three.js methods that change `this` return a new
value here ([`sh3_add`](@ref), [`sh3_add_scaled`](@ref), [`sh3_scale`](@ref),
[`sh3_lerp`](@ref)); [`sh3_at`](@ref), [`sh3_irradiance_at`](@ref),
[`sh3_basis_at`](@ref), [`sh3_equals`](@ref), [`sh3_from_array`](@ref) and
[`sh3_to_array`](@ref) cover the rest.
"""
struct SphericalHarmonics3{C<:Union{Vec3,Color3}}
    coefficients::NTuple{9,C}
end

@inline _sh3_parts(c::Vec3) = (c.x, c.y, c.z)
@inline _sh3_parts(c::Color3) = (c.r, c.g, c.b)
@inline _sh3_rebuild(::Vec3, x, y, z) = Vec3(x, y, z)
@inline _sh3_rebuild(::Color3, r, g, b) = Color3(r, g, b)
@inline _sh3_convert(::Type{V}, c) where {V<:Vec3} = V(_sh3_parts(c)...)
@inline _sh3_convert(::Type{C}, c) where {C<:Color3} = C(_sh3_parts(c)...)

function SphericalHarmonics3(coefficients::Union{Tuple,AbstractVector})
    length(coefficients) == 9 || throw(ArgumentError(
        "SphericalHarmonics3 needs nine coefficients, got $(length(coefficients))"))
    values = ntuple(i -> coefficients[firstindex(coefficients) + i - 1], Val(9))
    if all(c -> c isa Vec3, values)
        T = promote_type(map(c -> typeof(c.x), values)...)
        return SphericalHarmonics3(map(c -> _sh3_convert(Vec3{T}, c), values))
    elseif all(c -> c isa Color3, values)
        T = promote_type(map(c -> typeof(c.r), values)...)
        return SphericalHarmonics3(map(c -> _sh3_convert(Color3{T}, c), values))
    end
    throw(ArgumentError(
        "SphericalHarmonics3 coefficients must be nine Vec3 or nine Color3 values"))
end
SphericalHarmonics3() = SphericalHarmonics3(ntuple(_ -> Vec3(0.0, 0.0, 0.0), Val(9)))
SphericalHarmonics3{C}(sh::SphericalHarmonics3) where {C<:Union{Vec3,Color3}} =
    SphericalHarmonics3(map(c -> _sh3_convert(C, c), sh.coefficients))
SphericalHarmonics3(probe::LightProbe) = SphericalHarmonics3(probe.sh)

Base.zero(sh::SphericalHarmonics3) = SphericalHarmonics3(map(
    c -> _sh3_rebuild(c, map(zero, _sh3_parts(c))...), sh.coefficients))
Base.getindex(sh::SphericalHarmonics3, i::Integer) = sh.coefficients[i]

# Per-coefficient `a + b * s`, the order of Vector3/Color addScaledVector
# (`this.x += v.x * s`).
@inline function _sh3_add_scaled(a, b, s)
    pa, pb = _sh3_parts(a), _sh3_parts(b)
    return _sh3_rebuild(a, pa[1] + pb[1] * s, pa[2] + pb[2] * s, pa[3] + pb[3] * s)
end
@inline function _sh3_add(a, b)
    pa, pb = _sh3_parts(a), _sh3_parts(b)
    return _sh3_rebuild(a, pa[1] + pb[1], pa[2] + pb[2], pa[3] + pb[3])
end
@inline function _sh3_scaled(a, s)
    pa = _sh3_parts(a)
    return _sh3_rebuild(a, pa[1] * s, pa[2] * s, pa[3] * s)
end
# Vector3.lerp / Color.lerp: this.x += (v.x - this.x) * alpha.
@inline function _sh3_lerp(a, b, alpha)
    pa, pb = _sh3_parts(a), _sh3_parts(b)
    return _sh3_rebuild(a, pa[1] + (pb[1] - pa[1]) * alpha, pa[2] + (pb[2] - pa[2]) * alpha,
                        pa[3] + (pb[3] - pa[3]) * alpha)
end
@inline _sh3_float(sh::SphericalHarmonics3, normal::Vec3) =
    float(promote_type(typeof(_sh3_parts(sh.coefficients[1])[1]), typeof(normal.x)))

"""
    sh3_at(sh, normal) -> coefficient kind

Radiance of `sh` in the direction `normal`, assumed unit length (three.js
`SphericalHarmonics3.getAt`): the coefficients weighted by
[`sh3_basis_at`](@ref)`(normal)`, accumulated in three.js's order. The result
is a `Vec3` or `Color3` like the coefficients.
"""
function sh3_at(sh::SphericalHarmonics3, normal::Vec3)
    F = _sh3_float(sh, normal)
    x, y, z = normal.x, normal.y, normal.z
    c = sh.coefficients
    # SphericalHarmonics3.js getAt: band 0, then bands 1 and 2 by addScaledVector.
    t = _sh3_scaled(c[1], convert(F, 0.282095))
    t = _sh3_add_scaled(t, c[2], convert(F, 0.488603) * y)
    t = _sh3_add_scaled(t, c[3], convert(F, 0.488603) * z)
    t = _sh3_add_scaled(t, c[4], convert(F, 0.488603) * x)
    t = _sh3_add_scaled(t, c[5], convert(F, 1.092548) * (x * y))
    t = _sh3_add_scaled(t, c[6], convert(F, 1.092548) * (y * z))
    t = _sh3_add_scaled(t, c[7], convert(F, 0.315392) * (convert(F, 3.0) * z * z - one(F)))
    t = _sh3_add_scaled(t, c[8], convert(F, 1.092548) * (x * z))
    t = _sh3_add_scaled(t, c[9], convert(F, 0.546274) * (x * x - y * y))
    return t
end

"""
    sh3_irradiance_at(sh, normal) -> coefficient kind

Irradiance (radiance convolved with the cosine lobe) of `sh` for a surface with
unit normal `normal` (three.js `SphericalHarmonics3.getIrradianceAt`, the same
weights as `shGetIrradianceAt` in lights_pars_begin.glsl.js). For a
[`LightProbe`](@ref) built from `sh` it is the term the probe adds before
`intensity`.
"""
function sh3_irradiance_at(sh::SphericalHarmonics3, normal::Vec3)
    F = _sh3_float(sh, normal)
    x, y, z = normal.x, normal.y, normal.z
    c = sh.coefficients
    # SphericalHarmonics3.js getIrradianceAt; doubling a constant is exact.
    t = _sh3_scaled(c[1], convert(F, 0.886227))
    t = _sh3_add_scaled(t, c[2], convert(F, 2.0 * 0.511664) * y)
    t = _sh3_add_scaled(t, c[3], convert(F, 2.0 * 0.511664) * z)
    t = _sh3_add_scaled(t, c[4], convert(F, 2.0 * 0.511664) * x)
    t = _sh3_add_scaled(t, c[5], convert(F, 2.0 * 0.429043) * x * y)
    t = _sh3_add_scaled(t, c[6], convert(F, 2.0 * 0.429043) * y * z)
    t = _sh3_add_scaled(t, c[7], convert(F, 0.743125) * z * z - convert(F, 0.247708))
    t = _sh3_add_scaled(t, c[8], convert(F, 2.0 * 0.429043) * x * z)
    t = _sh3_add_scaled(t, c[9], convert(F, 0.429043) * (x * x - y * y))
    return t
end

"""
    sh3_basis_at(normal) -> NTuple{9}

The nine real spherical-harmonic basis values at the unit direction `normal`
(three.js static `SphericalHarmonics3.getBasisAt`, which fills an array).
"""
function sh3_basis_at(normal::Vec3)
    F = float(typeof(normal.x))
    x, y, z = normal.x, normal.y, normal.z
    return (convert(F, 0.282095),
            convert(F, 0.488603) * y, convert(F, 0.488603) * z, convert(F, 0.488603) * x,
            convert(F, 1.092548) * x * y, convert(F, 1.092548) * y * z,
            convert(F, 0.315392) * (convert(F, 3.0) * z * z - one(F)),
            convert(F, 1.092548) * x * z, convert(F, 0.546274) * (x * x - y * y))
end

"""
    sh3_add(a, b) -> SphericalHarmonics3
    sh3_add_scaled(a, b, s) -> SphericalHarmonics3
    sh3_scale(sh, s) -> SphericalHarmonics3
    sh3_lerp(a, b, alpha) -> SphericalHarmonics3

Coefficient-wise `a + b`, `a + b * s`, `sh * s` and `a + (b - a) * alpha`
(three.js `SphericalHarmonics3.add`, `addScaledSH`, `scale`, `lerp`, in the
same operation order). The result keeps the coefficient kind of the first
argument.
"""
sh3_add(a::SphericalHarmonics3, b::SphericalHarmonics3) =
    SphericalHarmonics3(map(_sh3_add, a.coefficients, b.coefficients))
@doc (@doc sh3_add)
sh3_add_scaled(a::SphericalHarmonics3, b::SphericalHarmonics3, s::Real) =
    SphericalHarmonics3(map((p, q) -> _sh3_add_scaled(p, q, s), a.coefficients, b.coefficients))
@doc (@doc sh3_add)
sh3_scale(sh::SphericalHarmonics3, s::Real) =
    SphericalHarmonics3(map(p -> _sh3_scaled(p, s), sh.coefficients))
@doc (@doc sh3_add)
sh3_lerp(a::SphericalHarmonics3, b::SphericalHarmonics3, alpha::Real) =
    SphericalHarmonics3(map((p, q) -> _sh3_lerp(p, q, alpha), a.coefficients, b.coefficients))

"""
    sh3_equals(a, b) -> Bool

Whether every coefficient component of `a` equals that of `b` under `==`
(three.js `SphericalHarmonics3.equals`, which compares with `===`: `0.0` equals
`-0.0` and NaN equals nothing). The coefficient kinds may differ.
"""
function sh3_equals(a::SphericalHarmonics3, b::SphericalHarmonics3)
    for i in 1:9
        pa, pb = _sh3_parts(a.coefficients[i]), _sh3_parts(b.coefficients[i])
        (pa[1] == pb[1] && pa[2] == pb[2] && pa[3] == pb[3]) || return false
    end
    return true
end

"""
    sh3_from_array(values, offset=0) -> SphericalHarmonics3
    sh3_to_array(sh) -> Vector
    sh3_to_array!(dest, sh, offset=0) -> dest

Read nine `Vec3` coefficients from the 27 values starting `offset` elements
after the first index of `values`, or write the coefficients' 27 components
in the same layout (three.js `SphericalHarmonics3.fromArray`, `toArray`).
Reading or writing past the end raises `BoundsError`; a negative `offset`
raises `ArgumentError`.
"""
function sh3_from_array(values::AbstractVector{<:Real}, offset::Integer=0)
    offset >= 0 || throw(ArgumentError("sh3_from_array offset must be non-negative"))
    base = firstindex(values) + offset
    checkbounds(values, base:(base + 26))
    flat = promote(ntuple(i -> values[base + i - 1], Val(27))...)
    return SphericalHarmonics3(ntuple(
        i -> Vec3(flat[3i - 2], flat[3i - 1], flat[3i]), Val(9)))
end
@doc (@doc sh3_from_array)
sh3_to_array(sh::SphericalHarmonics3) = sh3_to_array!(
    Vector{typeof(_sh3_parts(sh.coefficients[1])[1])}(undef, 27), sh)
@doc (@doc sh3_from_array)
function sh3_to_array!(dest::AbstractVector, sh::SphericalHarmonics3, offset::Integer=0)
    offset >= 0 || throw(ArgumentError("sh3_to_array! offset must be non-negative"))
    base = firstindex(dest) + offset
    checkbounds(dest, base:(base + 26))
    for i in 1:9
        p = _sh3_parts(sh.coefficients[i])
        dest[base + 3i - 3] = p[1]
        dest[base + 3i - 2] = p[2]
        dest[base + 3i - 1] = p[3]
    end
    return dest
end

# A SphericalHarmonics3 passed as `LightProbe(; sh=...)` is stored as the nine
# Color3{Float64} values the probe already holds; the storage is unchanged.
_validated_light_probe_sh(sh::SphericalHarmonics3) =
    _validated_light_probe_sh(map(c -> _sh3_convert(Color3{Float64}, c), sh.coefficients))

"""
    LightProbe(sh::SphericalHarmonics3; intensity=1.0, name="LightProbe")

Light probe whose `sh` coefficients are those of `sh`, stored as
`Color3{Float64}` (three.js `new LightProbe(sh, intensity)`); its `coeffs` term
is zero. `LightProbe(; sh=...)` also accepts a `SphericalHarmonics3`, and
`SphericalHarmonics3(probe)` reads the coefficients back.
"""
LightProbe(sh::SphericalHarmonics3; intensity=1.0, name="LightProbe") =
    LightProbe(; sh=sh, intensity=intensity, name=name)

# ========================== FrustumArray ==========================
# three.js src/math/FrustumArray.js.

"""
    FrustumArray(camera::ArrayCamera)
    FrustumArray(frustums::AbstractVector{<:Frustum})

The view frustums of the sub-cameras of an [`ArrayCamera`](@ref), one
[`Frustum`](@ref) per camera from `projection_matrix(c) * view_matrix(c)` (the
matrices the renderer uses), in camera order (three.js
`FrustumArray.setFromArrayCamera`). Diff3D cameras use the WebGL clip-space
depth range without reversed depth, which is three.js's default
`coordinateSystem`. The value is a snapshot: rebuild it after moving the
cameras.

`frustum_contains_point`, `frustum_intersects_sphere`, `frustum_intersects_box`,
`frustum_intersects_object` and `frustum_intersects_sprite` accept a
`FrustumArray` and return whether any of its frustums passes the test (three.js
`containsPoint`, `intersectsSphere`, `intersectsBox`, `intersectsObject`,
`intersectsSprite`); an empty array passes none. `fa.frustums` holds the
frustums.
"""
struct FrustumArray{T<:Real}
    frustums::Vector{Frustum{T}}
end
FrustumArray(frustums::AbstractVector{<:Frustum}) = FrustumArray(collect(frustums))
FrustumArray(camera::ArrayCamera) = FrustumArray(Frustum{Float64}[
    frustum_from_matrix(projection_matrix(c) * view_matrix(c)) for c in camera.cameras])

# No method docstrings: they would replace docs.jl's text for these exported
# functions; the FrustumArray docstring documents the methods.
function frustum_contains_point(fa::FrustumArray, point::Vec3)
    for f in fa.frustums
        frustum_contains_point(f, point) && return true
    end
    return false
end
function frustum_intersects_sphere(fa::FrustumArray, sphere::BoundingSphere)
    for f in fa.frustums
        frustum_intersects_sphere(f, sphere) && return true
    end
    return false
end
function frustum_intersects_box(fa::FrustumArray, box::Box3)
    for f in fa.frustums
        frustum_intersects_box(f, box) && return true
    end
    return false
end
# `AbstractObject3D` and `Sprite` checks happen in the per-frustum methods
# (objects.jl, loaded after this file).
function frustum_intersects_object(fa::FrustumArray, object)
    for f in fa.frustums
        frustum_intersects_object(f, object) && return true
    end
    return false
end
function frustum_intersects_sprite(fa::FrustumArray, sprite)
    for f in fa.frustums
        frustum_intersects_sprite(f, sprite) && return true
    end
    return false
end

# ========================== REVISION ==========================

"""
    REVISION

The three.js release whose behaviour this version of Diff3D follows, as the
string three.js exports as `THREE.REVISION` (src/constants.js).
"""
const REVISION = "186"

# ========================== DataUtils half floats ==========================
# three.js src/extras/DataUtils.js: the table-driven conversions of
# http://www.fox-toolkit.org/ftp/fasthalffloatconversion.pdf, built by the same
# loops so the results are bit-identical.

function _half_float_tables()
    base = zeros(UInt32, 512)
    shift = zeros(UInt32, 512)
    for i in 0:255
        e = i - 127
        if e < -27                       # very small number (0, -0)
            b, s = UInt32(0x0000), UInt32(24)
        elseif e < -14                   # small number (denormal)
            b, s = UInt32(0x0400 >> (-e - 14)), UInt32(-e - 1)
        elseif e <= 15                   # normal number
            b, s = UInt32((e + 15) << 10), UInt32(13)
        elseif e < 128                   # large number (Infinity)
            b, s = UInt32(0x7c00), UInt32(24)
        else                             # stay (NaN, Infinity)
            b, s = UInt32(0x7c00), UInt32(13)
        end
        base[i + 1] = b
        base[(i | 0x100) + 1] = b | 0x8000
        shift[i + 1] = s
        shift[(i | 0x100) + 1] = s
    end
    mantissa = zeros(UInt32, 2048)
    exponent = zeros(UInt32, 64)
    offset = zeros(UInt32, 64)
    for i in 1:1023
        m = UInt32(i) << 13               # zero pad mantissa bits
        e = UInt32(0)                     # zero exponent
        while m & 0x00800000 == 0         # normalized
            m <<= 1
            e -= 0x00800000               # decrement exponent (wraps as JS's int32 does)
        end
        m &= ~UInt32(0x00800000)          # clear leading 1 bit
        e += 0x38800000                   # adjust bias
        mantissa[i + 1] = m | e
    end
    for i in 1024:2047
        mantissa[i + 1] = 0x38000000 + (UInt32(i - 1024) << 13)
    end
    for i in 1:30
        exponent[i + 1] = UInt32(i) << 23
    end
    exponent[32] = 0x47800000
    exponent[33] = 0x80000000
    for i in 33:62
        exponent[i + 1] = 0x80000000 + (UInt32(i - 32) << 23)
    end
    exponent[64] = 0xc7800000
    for i in 1:63
        i == 32 || (offset[i + 1] = 1024)
    end
    return base, shift, mantissa, exponent, offset
end
const _HALF_BASE, _HALF_SHIFT, _HALF_MANTISSA, _HALF_EXPONENT, _HALF_OFFSET = _half_float_tables()

"""
    to_half_float(x::Real) -> UInt16

The IEEE binary16 bits three.js `DataUtils.toHalfFloat` produces for `x`: `x`
is clamped to `[-65504, 65504]` (so `±Inf` gives the largest finite half,
`0x7bff`/`0xfbff`, and NaN stays NaN), rounded to `Float32`, and the mantissa
is then truncated, not rounded, to 10 bits. three.js also logs a warning for
`|x| > 65504`; this function does not.
"""
function to_half_float(x::Real)
    v = Float64(x)
    # MathUtils.clamp is max(min, min(max, value)); Julia's min/max propagate
    # NaN as JavaScript's Math.min/Math.max do.
    v = max(-65504.0, min(65504.0, v))
    f = reinterpret(UInt32, Float32(v))
    e = (f >> 23) & 0x1ff
    return @inbounds UInt16(_HALF_BASE[e + 1] + ((f & 0x007fffff) >> _HALF_SHIFT[e + 1]))
end

"""
    from_half_float(h::Integer) -> Float32

The `Float32` whose bits three.js `DataUtils.fromHalfFloat` builds from the
binary16 bits `h` (`0 ≤ h ≤ 0xffff`, else `ArgumentError`). Every finite
half, subnormals included, and both infinities convert exactly; a NaN keeps its
payload and is returned quiet, as the JavaScript number three.js returns is.
"""
function from_half_float(h::Integer)
    0 <= h <= 0xffff || throw(ArgumentError("from_half_float expects 0 ≤ h ≤ 0xffff, got $h"))
    val = UInt32(h)
    m = val >> 10
    bits = @inbounds _HALF_MANTISSA[_HALF_OFFSET[m + 1] + (val & 0x3ff) + 1] + _HALF_EXPONENT[m + 1]
    # three.js returns the Float32 read as a JavaScript double, which quiets a
    # signaling NaN (sets the top mantissa bit) and keeps its payload.
    if bits & 0x7f800000 == 0x7f800000 && bits & 0x007fffff != 0
        bits |= 0x00400000
    end
    return reinterpret(Float32, bits)
end

# ========================== ShapeUtils ==========================
# three.js src/extras/ShapeUtils.js, through the implementation
# ShapeGeometry and ExtrudeGeometry use (geometries_extra.jl).

function _shape_utils_points(points, label::String)
    out = Vector{Vec2{Float64}}(undef, length(points))
    for (k, p) in enumerate(points)
        p isa Vec2 || throw(ArgumentError("$label must be Vec2 values"))
        x, y = Float64(p.x), Float64(p.y)
        isfinite(x) && isfinite(y) || throw(ArgumentError("$label must be finite"))
        out[k] = Vec2(x, y)
    end
    return out
end

"""
    shape_utils_area(contour) -> Float64
    shape_utils_is_clockwise(points) -> Bool

Signed area of the closed polygon `contour` (a vector of `Vec2`), positive when
it winds counter-clockwise, and whether it winds clockwise, i.e. has negative
area (three.js `ShapeUtils.area`, `ShapeUtils.isClockWise`). The computation
is in `Float64`; points must be finite.
"""
shape_utils_area(contour::AbstractVector) =
    _shape_utils_area(_shape_utils_points(contour, "shape_utils_area contour"))
@doc (@doc shape_utils_area)
shape_utils_is_clockwise(points::AbstractVector) =
    _shape_utils_is_clockwise(_shape_utils_points(points, "shape_utils_is_clockwise points"))

"""
    shape_utils_triangulate_shape(contour, holes=[]) -> Vector{NTuple{3,Int}}

Triangulate the polygon `contour` with the hole polygons `holes` by Earcut, as
three.js `ShapeUtils.triangulateShape` does (the same triangles in the same
order). A last point equal to the first is dropped from the contour and from
each hole first; three.js removes it from the caller's arrays, here the inputs
are not modified. The faces are one-based indices into the contour followed by
the holes, after those removals. Points must be finite.
"""
function shape_utils_triangulate_shape(contour::AbstractVector,
                                       holes::AbstractVector=Vector{Vec2{Float64}}[])
    outer = _shape_utils_points(contour, "shape_utils_triangulate_shape contour")
    inner = Vector{Vec2{Float64}}[_shape_utils_points(h, "shape_utils_triangulate_shape hole")
                                  for h in holes]
    flat = _shape_utils_triangulate!(outer, inner)
    return NTuple{3,Int}[(flat[k] + 1, flat[k + 1] + 1, flat[k + 2] + 1)
                         for k in 1:3:(length(flat) - 2)]
end

# ========================== TextureUtils ==========================
# three.js src/extras/TextureUtils.js.

_texture_image_aspect(texture::Texture) =
    # three.js: image.width ? width / height : 1 (data is H × W × C).
    size(texture.data, 2) == 0 ? 1.0 : size(texture.data, 2) / size(texture.data, 1)

"""
    texture_contain!(texture, aspect) -> texture
    texture_cover!(texture, aspect) -> texture
    texture_fill!(texture) -> texture

Set `texture.repeat` and `texture.offset` so the image fits inside
(`contain`), covers (`cover`) or stretches over (`fill`) a surface of aspect
ratio `aspect` (width / height), keeping the image centred (three.js
`TextureUtils.contain`, `cover`, `fill`). The image aspect is the data width
over its height. The UV matrix follows on the next update when
`matrix_auto_update` is set, as for any change of these fields.
"""
function texture_contain!(texture::Texture, aspect::Real)
    image_aspect = _texture_image_aspect(texture)
    if image_aspect > aspect
        ry = image_aspect / aspect
        texture.repeat = Vec2(1.0, ry)
        texture.offset = Vec2(0.0, (1 - ry) / 2)
    else
        rx = aspect / image_aspect
        texture.repeat = Vec2(rx, 1.0)
        texture.offset = Vec2((1 - rx) / 2, 0.0)
    end
    return texture
end
@doc (@doc texture_contain!)
function texture_cover!(texture::Texture, aspect::Real)
    image_aspect = _texture_image_aspect(texture)
    if image_aspect > aspect
        rx = aspect / image_aspect
        texture.repeat = Vec2(rx, 1.0)
        texture.offset = Vec2((1 - rx) / 2, 0.0)
    else
        ry = image_aspect / aspect
        texture.repeat = Vec2(1.0, ry)
        texture.offset = Vec2(0.0, (1 - ry) / 2)
    end
    return texture
end
@doc (@doc texture_contain!)
function texture_fill!(texture::Texture)
    texture.repeat = Vec2(1.0, 1.0)
    texture.offset = Vec2(0.0, 0.0)
    return texture
end

# getTextureTypeByteLength: (byteLength, components) per three.js type constant.
const _TEXTURE_TYPE_BYTE_LENGTH = Dict{Symbol,Tuple{Int,Int}}(
    :unsigned_byte => (1, 1), :byte => (1, 1),
    :unsigned_short => (2, 1), :short => (2, 1), :half_float => (2, 1),
    :unsigned_short_4444 => (2, 4), :unsigned_short_5551 => (2, 4),
    :unsigned_int => (4, 1), :int => (4, 1), :float => (4, 1),
    :unsigned_int_5999 => (4, 3), :unsigned_int_101111 => (4, 3))

# Uncompressed formats: channel count per texel (`nothing` for AlphaFormat,
# which three.js sizes as width * height whatever the type).
const _TEXTURE_FORMAT_CHANNELS = Dict{Symbol,Union{Nothing,Int}}(
    :alpha => nothing, :red => 1, :red_integer => 1, :rg => 2, :rg_integer => 2,
    :rgb => 3, :rgba => 4, :rgba_integer => 4)

# Block-compressed formats: (block width, block height, bytes per block, rounding),
# rounding :floor for Math.floor((w + bw - 1) / bw) and :ceil for Math.ceil(w / bw).
const _TEXTURE_FORMAT_BLOCKS = Dict{Symbol,Tuple{Int,Int,Int}}(
    :rgb_s3tc_dxt1 => (4, 4, 8), :rgba_s3tc_dxt1 => (4, 4, 8),
    :rgba_s3tc_dxt3 => (4, 4, 16), :rgba_s3tc_dxt5 => (4, 4, 16),
    :rgb_etc1 => (4, 4, 8), :rgb_etc2 => (4, 4, 8), :r11_eac => (4, 4, 8),
    :signed_r11_eac => (4, 4, 8), :rgba_etc2_eac => (4, 4, 16), :rg11_eac => (4, 4, 16),
    :signed_rg11_eac => (4, 4, 16),
    :rgba_astc_4x4 => (4, 4, 16), :rgba_astc_5x4 => (5, 4, 16), :rgba_astc_5x5 => (5, 5, 16),
    :rgba_astc_6x5 => (6, 5, 16), :rgba_astc_6x6 => (6, 6, 16), :rgba_astc_8x5 => (8, 5, 16),
    :rgba_astc_8x6 => (8, 6, 16), :rgba_astc_8x8 => (8, 8, 16), :rgba_astc_10x5 => (10, 5, 16),
    :rgba_astc_10x6 => (10, 6, 16), :rgba_astc_10x8 => (10, 8, 16),
    :rgba_astc_10x10 => (10, 10, 16), :rgba_astc_12x10 => (12, 10, 16),
    :rgba_astc_12x12 => (12, 12, 16),
    :rgba_bptc => (4, 4, 16), :rgb_bptc_signed => (4, 4, 16), :rgb_bptc_unsigned => (4, 4, 16),
    :red_rgtc1 => (4, 4, 8), :signed_red_rgtc1 => (4, 4, 8),
    :red_green_rgtc2 => (4, 4, 16), :signed_red_green_rgtc2 => (4, 4, 16))

"""
    texture_byte_length(width, height, format::Symbol, type::Symbol) -> Float64

Bytes of one `width × height` image level in `format` and `type` (three.js
`TextureUtils.getByteLength`). The names are the three.js constants in snake
case without their suffix: formats `:alpha`, `:red`, `:red_integer`, `:rg`,
`:rg_integer`, `:rgb`, `:rgba`, `:rgba_integer` and the compressed
`:rgb_s3tc_dxt1`, `:rgba_s3tc_dxt1`, `:rgba_s3tc_dxt3`, `:rgba_s3tc_dxt5`,
`:rgb_pvrtc_2bppv1`, `:rgba_pvrtc_2bppv1`, `:rgb_pvrtc_4bppv1`,
`:rgba_pvrtc_4bppv1`, `:rgb_etc1`, `:rgb_etc2`, `:rgba_etc2_eac`, `:r11_eac`,
`:signed_r11_eac`, `:rg11_eac`, `:signed_rg11_eac`, `:rgba_astc_4x4` to
`:rgba_astc_12x12`, `:rgba_bptc`, `:rgb_bptc_signed`, `:rgb_bptc_unsigned`,
`:red_rgtc1`, `:signed_red_rgtc1`, `:red_green_rgtc2`,
`:signed_red_green_rgtc2`; types `:unsigned_byte`, `:byte`, `:unsigned_short`,
`:short`, `:half_float`, `:unsigned_short_4444`, `:unsigned_short_5551`,
`:unsigned_int`, `:int`, `:float`, `:unsigned_int_5999`,
`:unsigned_int_101111`. As in three.js the type is checked for every format,
and the result is the JavaScript number three.js computes, so packed types
with an uncompressed format can give a fraction. An unknown name raises
`ArgumentError`.
"""
function texture_byte_length(width::Real, height::Real, format::Symbol, type::Symbol)
    type_info = get(_TEXTURE_TYPE_BYTE_LENGTH, type, nothing)
    type_info === nothing && throw(ArgumentError("texture_byte_length: unknown texture type $(repr(type))"))
    byte_length, components = type_info
    w, h = Float64(width), Float64(height)
    if haskey(_TEXTURE_FORMAT_CHANNELS, format)
        channels = _TEXTURE_FORMAT_CHANNELS[format]
        channels === nothing && return w * h
        return ((w * h * channels) / components) * byte_length
    end
    if format === :rgb_pvrtc_2bppv1 || format === :rgba_pvrtc_2bppv1
        return (max(w, 16.0) * max(h, 8.0)) / 4
    elseif format === :rgb_pvrtc_4bppv1 || format === :rgba_pvrtc_4bppv1
        return (max(w, 8.0) * max(h, 8.0)) / 2
    end
    block = get(_TEXTURE_FORMAT_BLOCKS, format, nothing)
    block === nothing && throw(ArgumentError(
        "texture_byte_length: unable to determine the byte length for format $(repr(format))"))
    bw, bh, bytes = block
    # BPTC and RGTC use Math.ceil(w / 4); the rest Math.floor((w + 3) / 4).
    if format in (:rgba_bptc, :rgb_bptc_signed, :rgb_bptc_unsigned, :red_rgtc1,
                  :signed_red_rgtc1, :red_green_rgtc2, :signed_red_green_rgtc2)
        return ceil(w / bw) * ceil(h / bh) * bytes
    end
    return floor((w + (bw - 1)) / bw) * floor((h + (bh - 1)) / bh) * bytes
end

# ========================== ImageUtils ==========================

"""
    image_srgb_to_linear(image::AbstractArray) -> Array

Copy of `image` with every element decoded from sRGB to linear light by
three.js's `SRGBToLinear` (ColorManagement.js, rounded constants), as three.js
`ImageUtils.sRGBToLinear` does for image data: `UInt8` elements become
`floor(SRGBToLinear(v / 255) * 255)`, floating-point elements are converted
directly. Like three.js it converts every channel, alpha included; drop or
restore the alpha channel when that is not wanted. Other element types raise
`ArgumentError`. See [`srgb_to_linear`](@ref) for the exact-constant curve.
"""
function image_srgb_to_linear(image::AbstractArray{UInt8})
    out = similar(image, UInt8)
    for i in eachindex(image, out)
        out[i] = unsafe_trunc(UInt8, floor(_threejs_srgb_to_linear(image[i] / 255) * 255))
    end
    return out
end
function image_srgb_to_linear(image::AbstractArray{T}) where {T<:AbstractFloat}
    out = similar(image, T)
    for i in eachindex(image, out)
        out[i] = _threejs_srgb_to_linear(image[i])
    end
    return out
end
image_srgb_to_linear(image::AbstractArray) = throw(ArgumentError(
    "image_srgb_to_linear supports UInt8 and floating-point images, got $(eltype(image))"))

# ========================== ColorManagement ==========================
# three.js src/math/ColorManagement.js and the ColorSpaces addon
# (examples/jsm/math/ColorSpaces.js): a registry of colour spaces and
# conversions between them. Diff3D renders in linear sRGB (`:linear`) always;
# there is deliberately no mutable working-space or `enabled` setting.

"""
    ColorSpaceDefinition(; primaries, white_point, transfer, to_xyz, from_xyz,
                         luminance_coefficients, tone_mapping_mode=:standard,
                         drawing_buffer_color_space=nothing,
                         unpack_color_space=nothing)

One colour space of the [`color_management_define!`](@ref) registry, the fields
of a three.js `ColorManagement.spaces` entry: `primaries` (the xy
chromaticities of red, green and blue, six numbers), `white_point` (xy),
`transfer` (`:linear` or `:srgb`), `to_xyz` and `from_xyz` (`Mat3` between the
space's linear RGB and CIE XYZ), `luminance_coefficients` (three weights),
`tone_mapping_mode` (`outputColorSpaceConfig.toneMappingMode`, `:standard` or
`:extended`), `drawing_buffer_color_space` and `unpack_color_space` (the
`outputColorSpaceConfig` and `workingColorSpaceConfig` names, or `nothing`
for a space without that configuration, i.e. one that is not an output or a
working space).
Values must be finite; anything else raises `ArgumentError`. These are
metadata and conversion data only: no renderer reads them.
"""
struct ColorSpaceDefinition
    primaries::NTuple{6,Float64}
    white_point::NTuple{2,Float64}
    transfer::Symbol
    to_xyz::Mat3{Float64}
    from_xyz::Mat3{Float64}
    luminance_coefficients::NTuple{3,Float64}
    tone_mapping_mode::Symbol
    drawing_buffer_color_space::Union{Nothing,Symbol}
    unpack_color_space::Union{Nothing,Symbol}
end

function _color_space_numbers(values, n::Int, name::String)
    length(values) == n || throw(ArgumentError("ColorSpaceDefinition $name needs $n numbers"))
    out = ntuple(i -> Float64(values[firstindex(values) + i - 1]), n)
    all(isfinite, out) || throw(ArgumentError("ColorSpaceDefinition $name must be finite"))
    return out
end
function _color_space_matrix(m::Mat3, name::String)
    all(isfinite, m.e) || throw(ArgumentError("ColorSpaceDefinition $name must be finite"))
    return convert(Mat3{Float64}, m)
end

function ColorSpaceDefinition(; primaries, white_point, transfer::Symbol, to_xyz::Mat3,
                              from_xyz::Mat3, luminance_coefficients,
                              tone_mapping_mode::Symbol=:standard,
                              drawing_buffer_color_space::Union{Nothing,Symbol}=nothing,
                              unpack_color_space::Union{Nothing,Symbol}=nothing)
    transfer === :linear || transfer === :srgb || throw(ArgumentError(
        "ColorSpaceDefinition transfer must be :linear or :srgb, got $(repr(transfer))"))
    tone_mapping_mode === :standard || tone_mapping_mode === :extended || throw(ArgumentError(
        "ColorSpaceDefinition tone_mapping_mode must be :standard or :extended, got $(repr(tone_mapping_mode))"))
    return ColorSpaceDefinition(_color_space_numbers(primaries, 6, "primaries"),
                                _color_space_numbers(white_point, 2, "white_point"), transfer,
                                _color_space_matrix(to_xyz, "to_xyz"),
                                _color_space_matrix(from_xyz, "from_xyz"),
                                _color_space_numbers(luminance_coefficients, 3,
                                                     "luminance_coefficients"),
                                tone_mapping_mode, drawing_buffer_color_space, unpack_color_space)
end

# Matrix3.set takes rows; Mat3 stores columns.
_mat3_rows(a, b, c, d, e, f, g, h, i) = Mat3((a, d, g, b, e, h, c, f, i))

const _REC709_PRIMARIES = (0.640, 0.330, 0.300, 0.600, 0.150, 0.060)
const _REC709_LUMINANCE = (0.2126, 0.7152, 0.0722)
const _P3_PRIMARIES = (0.680, 0.320, 0.265, 0.690, 0.150, 0.060)
const _P3_LUMINANCE = (0.2289, 0.6917, 0.0793)
const _REC2020_PRIMARIES = (0.708, 0.292, 0.170, 0.797, 0.131, 0.046)
const _REC2020_LUMINANCE = (0.2627, 0.6780, 0.0593)
const _D65 = (0.3127, 0.3290)
const _LINEAR_REC709_TO_XYZ = _mat3_rows(0.4123908, 0.3575843, 0.1804808,
                                         0.2126390, 0.7151687, 0.0721923,
                                         0.0193308, 0.1191948, 0.9505322)
const _XYZ_TO_LINEAR_REC709 = _mat3_rows(3.2409699, -1.5373832, -0.4986108,
                                         -0.9692436, 1.8759675, 0.0415551,
                                         0.0556301, -0.2039770, 1.0569715)
const _LINEAR_DISPLAY_P3_TO_XYZ = _mat3_rows(0.4865709, 0.2656677, 0.1982173,
                                             0.2289746, 0.6917385, 0.0792869,
                                             0.0000000, 0.0451134, 1.0439444)
const _XYZ_TO_LINEAR_DISPLAY_P3 = _mat3_rows(2.4934969, -0.9313836, -0.4027108,
                                             -0.8294890, 1.7626641, 0.0236247,
                                             0.0358458, -0.0761724, 0.9568845)
const _LINEAR_REC2020_TO_XYZ = _mat3_rows(0.6369580, 0.1446169, 0.1688810,
                                          0.2627002, 0.6779981, 0.0593017,
                                          0.0000000, 0.0280727, 1.0609851)
const _XYZ_TO_LINEAR_REC2020 = _mat3_rows(1.7166512, -0.3556708, -0.2533663,
                                          -0.6666844, 1.6164812, 0.0157685,
                                          0.0176399, -0.0427706, 0.9421031)

# three.js ColorManagement's two core spaces and every ColorSpaces addon space,
# under Diff3D's names (`:linear` and `:srgb` are the names Diff3D's colorspace
# arguments already use for LinearSRGBColorSpace and SRGBColorSpace).
function _builtin_color_spaces()
    rec709(transfer; kwargs...) = ColorSpaceDefinition(; primaries=_REC709_PRIMARIES,
        white_point=_D65, transfer=transfer, to_xyz=_LINEAR_REC709_TO_XYZ,
        from_xyz=_XYZ_TO_LINEAR_REC709, luminance_coefficients=_REC709_LUMINANCE, kwargs...)
    p3(transfer; kwargs...) = ColorSpaceDefinition(; primaries=_P3_PRIMARIES,
        white_point=_D65, transfer=transfer, to_xyz=_LINEAR_DISPLAY_P3_TO_XYZ,
        from_xyz=_XYZ_TO_LINEAR_DISPLAY_P3, luminance_coefficients=_P3_LUMINANCE, kwargs...)
    return Dict{Symbol,ColorSpaceDefinition}(
        :linear => rec709(:linear; unpack_color_space=:srgb, drawing_buffer_color_space=:srgb),
        :srgb => rec709(:srgb; drawing_buffer_color_space=:srgb),
        :extended_srgb => rec709(:srgb; drawing_buffer_color_space=:srgb,
                                 tone_mapping_mode=:extended),
        :display_p3 => p3(:srgb; drawing_buffer_color_space=:display_p3),
        :linear_display_p3 => p3(:linear; unpack_color_space=:display_p3,
                                 drawing_buffer_color_space=:display_p3),
        :linear_rec2020 => ColorSpaceDefinition(; primaries=_REC2020_PRIMARIES,
            white_point=_D65, transfer=:linear, to_xyz=_LINEAR_REC2020_TO_XYZ,
            from_xyz=_XYZ_TO_LINEAR_REC2020, luminance_coefficients=_REC2020_LUMINANCE))
end

# Readers load the current Dict without locking; color_management_define!
# replaces it with an extended copy under the lock (copy on write).
const _COLOR_SPACES = Ref(_builtin_color_spaces())
const _COLOR_SPACES_LOCK = ReentrantLock()

@noinline _throw_unknown_color_space(space) = throw(ArgumentError(
    "unknown colour space $(repr(space)); registered: $(join(sort!(collect(keys(_COLOR_SPACES[]))), ", "))"))

# `haskey` then `getindex` rather than `get(..., nothing)`: a Union with this
# non-isbits struct would be boxed on every lookup.
@inline function _color_space(space::Symbol)
    spaces = _COLOR_SPACES[]
    haskey(spaces, space) || _throw_unknown_color_space(space)
    return spaces[space]
end

"""
    color_management_define!(spaces::Pair{Symbol,ColorSpaceDefinition}...) -> Vector{Symbol}
    color_management_define!(spaces::AbstractDict{Symbol,ColorSpaceDefinition})

Add or replace colour spaces in the registry [`color_convert`](@ref) and the
`color_management_*` queries use (three.js `ColorManagement.define`), and
return the registered names. Built in are `:linear` (three.js
`LinearSRGBColorSpace`), `:srgb` (`SRGBColorSpace`) and the ColorSpaces addon's
`:display_p3`, `:linear_display_p3`, `:linear_rec2020` and `:extended_srgb`.
`:none` (`NoColorSpace`) cannot be defined.

The registry only converts colours. Diff3D's working colour space is always
linear sRGB: there is no `ColorManagement.workingColorSpace` or `enabled`
setting, and defining a space changes no rendering, loading or export.
"""
function color_management_define!(spaces::Pair{Symbol,ColorSpaceDefinition}...)
    for (name, _) in spaces
        name === :none && throw(ArgumentError("color_management_define! cannot define :none (NoColorSpace)"))
    end
    lock(_COLOR_SPACES_LOCK) do
        updated = copy(_COLOR_SPACES[])
        for (name, definition) in spaces
            updated[name] = definition
        end
        _COLOR_SPACES[] = updated
    end
    return sort!(collect(keys(_COLOR_SPACES[])))
end
color_management_define!(spaces::AbstractDict{Symbol,ColorSpaceDefinition}) =
    color_management_define!(pairs(spaces)...)

"""
    color_management_definition(space::Symbol) -> ColorSpaceDefinition
    color_management_primaries(space::Symbol) -> NTuple{6,Float64}
    color_management_transfer(space::Symbol) -> Symbol
    color_management_tone_mapping_mode(space::Symbol) -> Symbol
    color_management_luminance_coefficients(space::Symbol=:linear) -> Vec3{Float64}

The registered definition of `space` and its fields (three.js
`ColorManagement.spaces[space]`, `getPrimaries`, `getTransfer`,
`getToneMappingMode`, `getLuminanceCoefficients`). As in three.js,
`color_management_transfer(:none)` is `:linear`, the luminance coefficients
default to the working space, which in Diff3D is always `:linear`, and the
tone-mapping mode of a space with no output configuration
(`drawing_buffer_color_space === nothing`, such as `:linear_rec2020`) is an
error (three.js throws a `TypeError`). An unregistered name raises
`ArgumentError`.
"""
color_management_definition(space::Symbol) = _color_space(space)
@doc (@doc color_management_definition)
color_management_primaries(space::Symbol) = _color_space(space).primaries
@doc (@doc color_management_definition)
color_management_transfer(space::Symbol) =
    space === :none ? :linear : _color_space(space).transfer
@doc (@doc color_management_definition)
function color_management_tone_mapping_mode(space::Symbol)
    definition = _color_space(space)
    definition.drawing_buffer_color_space === nothing && throw(ArgumentError(
        "colour space $(repr(space)) has no output configuration, so no tone-mapping mode"))
    return definition.tone_mapping_mode
end
@doc (@doc color_management_definition)
color_management_luminance_coefficients(space::Symbol=:linear) =
    Vec3(_color_space(space).luminance_coefficients...)

"""
    color_convert(color::Color3, from::Symbol, to::Symbol) -> Color3

`color` converted from colour space `from` to `to` (three.js
`ColorManagement.convert`): decode an sRGB transfer, map through CIE XYZ when
the primaries differ (`from`'s `to_xyz`, then `to`'s `from_xyz`), and encode an
sRGB transfer, with three.js's matrices and its rounded `SRGBToLinear` and
`LinearToSRGB` constants. When `from === to`, or either is `:none`
(`NoColorSpace`), `color` is returned unchanged; an unregistered name raises
`ArgumentError`. Primaries are compared by value, whereas three.js compares
the arrays by identity; the two agree for every built-in space.

three.js `workingToColorSpace(c, s)` and `colorSpaceToWorking(c, s)` are
`color_convert(c, :linear, s)` and `color_convert(c, s, :linear)`: the working
space is always linear sRGB and cannot be changed.
"""
function color_convert(color::Color3, from::Symbol, to::Symbol)
    (from === to || from === :none || to === :none) && return color
    source, target = _color_space(from), _color_space(to)
    c = color
    source.transfer === :srgb && (c = _color_map(_threejs_srgb_to_linear, c))
    if source.primaries != target.primaries
        c = color_apply_matrix3(c, source.to_xyz)
        c = color_apply_matrix3(c, target.from_xyz)
    end
    target.transfer === :srgb && (c = _color_map(_threejs_linear_to_srgb, c))
    return c
end

# ========================== ConvexHull ==========================
# three.js examples/jsm/math/ConvexHull.js, built on the exact-predicate
# quickhull ConvexGeometry uses (`_convex_quickhull`, geometries_extra.jl).

"""
    ConvexHull(points::AbstractVector{<:Vec3})

Convex hull of a 3D point set (three.js `ConvexHull.setFromPoints`; see
[`convex_hull_from_object`](@ref) for `setFromObject`). Fields:

- `points`: the input points as `Vec3{Float64}` (three.js `vertices`, which
  also holds every input point);
- `faces`: outward, counter-clockwise triangles as indices into `points`;
- `normals` and `constants`: each face's unit normal and plane constant
  (three.js `Face.normal`, `Face.constant`, from `Triangle.getNormal` and the
  face midpoint);
- `tolerance`: three.js's `3 * eps(Float64) * (max|x| + max|y| + max|z|)` over
  the extreme coordinates, used by [`convex_hull_contains_point`](@ref).

Fewer than four points give an empty hull, as in three.js. Points must be
finite. Exactly repeated points count once (the first is used; three.js may
keep a later copy). A point on an edge or face of the hull is usually not a
corner, but can be when it was added before the points that bound it (three.js
has the same order dependence). The hull is the exact hull of the points:
beyond-face tests use exact orientation predicates, whereas three.js discards
points within `tolerance` of a face, so a point that far outside a face can be
a vertex here but not in three.js. Four or more points that are all coplanar
raise `ArgumentError` (three.js builds a degenerate hull from them, or for
collinear points throws a `TypeError`). For points in general position the
faces are three.js's, but a face can start at a different corner, so its
normal and constant can differ from three.js's in the last bits and a query
exactly on the boundary (an origin on a face, a ray through an edge or
corner) can be decided the other way.

[`convex_hull_faces`](@ref) and [`convex_hull_vertices`](@ref) return the
faces as triangles and the hull's corner points.
"""
struct ConvexHull
    points::Vector{Vec3{Float64}}
    faces::Vector{NTuple{3,Int}}
    normals::Vector{Vec3{Float64}}
    constants::Vector{Float64}
    tolerance::Float64
end

function ConvexHull(points::AbstractVector{<:Vec3})
    raw = Vector{Vec3{Float64}}(undef, length(points))
    for (k, p) in enumerate(points)
        q = Vec3(Float64(p.x), Float64(p.y), Float64(p.z))
        isfinite(q.x) && isfinite(q.y) && isfinite(q.z) ||
            throw(ArgumentError("ConvexHull points must be finite"))
        raw[k] = q
    end
    length(raw) < 4 && return ConvexHull(raw, NTuple{3,Int}[], Vec3{Float64}[], Float64[], -1.0)
    # ConvexHull._computeExtremes tolerance (three.js uses Number.EPSILON = eps(Float64)).
    xmin, xmax = extrema(p -> p.x, raw)
    ymin, ymax = extrema(p -> p.y, raw)
    zmin, zmax = extrema(p -> p.z, raw)
    tolerance = 3 * eps(Float64) * (max(abs(xmin), abs(xmax)) + max(abs(ymin), abs(ymax)) +
                                    max(abs(zmin), abs(zmax)))
    # The quickhull runs on centred, scaled coordinates (as ConvexGeometry
    # does) on pairwise-distinct points; `original` maps them back.
    center = Vec3(_geometry_midpoint(xmin, xmax), _geometry_midpoint(ymin, ymax),
                  _geometry_midpoint(zmin, zmax))
    scale = max(xmax - center.x, center.x - xmin, ymax - center.y, center.y - ymin,
                zmax - center.z, center.z - zmin)
    coplanar() = throw(ArgumentError("ConvexHull needs four points that are not coplanar"))
    scale > 0.0 || coplanar()
    normalized = Vec3{Float64}[]
    original = Int[]
    seen = Set{Vec3{Float64}}()
    for (k, p) in enumerate(raw)
        # `+ 0.0` maps -0.0 to 0.0, so equal coordinates hash alike.
        q = Vec3((p.x - center.x) / scale + 0.0, (p.y - center.y) / scale + 0.0,
                 (p.z - center.z) / scale + 0.0)
        q in seen && continue
        push!(seen, q)
        push!(normalized, q)
        push!(original, k)
    end
    length(normalized) >= 4 || coplanar()
    hull = try
        _convex_quickhull(normalized)
    catch err
        # The quickhull's only ArgumentError is its "all points coplanar" exit.
        err isa ArgumentError ? coplanar() : rethrow()
    end
    faces = NTuple{3,Int}[]
    normals = Vec3{Float64}[]
    constants = Float64[]
    for (corners, _) in hull
        a, b, c = original[corners[1]], original[corners[2]], original[corners[3]]
        push!(faces, (a, b, c))
        # Face.compute on Face.create(a, b, c): Triangle(tail, head, next head)
        # = (c, a, b); Triangle.getNormal and getMidpoint in three.js's order.
        pa, pb, pc = raw[c], raw[a], raw[b]
        n = cross(pc - pb, pa - pb)
        length_sq = _js_dot3(n, n)
        n = length_sq > 0 ? n * (1 / sqrt(length_sq)) : Vec3(0.0, 0.0, 0.0)
        midpoint = (pa + pb + pc) * (1 / 3)
        push!(normals, n)
        push!(constants, _js_dot3(n, midpoint))
    end
    return ConvexHull(raw, faces, normals, constants, tolerance)
end

"""
    convex_hull_from_object(object) -> ConvexHull

Convex hull of the vertices of `object` and its descendants in world space
(three.js `ConvexHull.setFromObject`): every node with a `BufferGeometry`
contributes its stored positions (no morphing, skinning or instancing, as in
three.js) placed by its world matrix, and a `Sprite` its unit quad corners
(three.js's shared sprite geometry).
"""
function convex_hull_from_object(object::AbstractObject3D)
    points = Vec3{Float64}[]
    _convex_hull_collect!(points, object)
    return ConvexHull(points)
end

function _convex_hull_collect!(points::Vector{Vec3{Float64}}, object::AbstractObject3D)
    if object isa Sprite
        world = compute_world_matrix(object)
        # Sprite.js position attribute: (-0.5, -0.5), (0.5, -0.5), (0.5, 0.5), (-0.5, 0.5), z = 0.
        for (x, y) in ((-0.5, -0.5), (0.5, -0.5), (0.5, 0.5), (-0.5, 0.5))
            push!(points, mat4_transform_point(world, Vec3(x, y, 0.0)))
        end
    elseif hasfield(typeof(object), :geometry) && getfield(object, :geometry) isa BufferGeometry
        geometry = getfield(object, :geometry)
        _validate_geometry_vertices(geometry, "convex_hull_from_object")
        world = compute_world_matrix(object)
        for i in 1:geometry.n_vertices
            push!(points, mat4_transform_point(world, get_vertex(geometry, i)))
        end
    end
    for child in get_children(object)
        _convex_hull_collect!(points, child)
    end
    return points
end

"""
    convex_hull_faces(hull) -> Vector{Triangle{Float64}}
    convex_hull_vertices(hull) -> Vector{Vec3{Float64}}

The hull's faces as outward, counter-clockwise triangles, and the input points
that are corners of a face, in input order (three.js `ConvexHull.faces`, whose
vertices are the edge heads of each face; three.js `vertices` is every input
point, `hull.points` here).
"""
convex_hull_faces(hull::ConvexHull) =
    [Triangle(hull.points[a], hull.points[b], hull.points[c]) for (a, b, c) in hull.faces]
@doc (@doc convex_hull_faces)
function convex_hull_vertices(hull::ConvexHull)
    used = falses(length(hull.points))
    for (a, b, c) in hull.faces
        used[a] = used[b] = used[c] = true
    end
    return hull.points[used]
end

"""
    convex_hull_contains_point(hull, point) -> Bool

Whether `point` is no farther than `hull.tolerance` outside every face plane
(three.js `ConvexHull.containsPoint`); an empty hull contains every point, as
in three.js.
"""
function convex_hull_contains_point(hull::ConvexHull, point::Vec3)
    for f in eachindex(hull.faces)
        _js_dot3(hull.normals[f], point) - hull.constants[f] > hull.tolerance && return false
    end
    return true
end

"""
    convex_hull_intersect_ray(hull, ray) -> Union{Vec3, Nothing}
    convex_hull_intersects_ray(hull, ray) -> Bool

The point where `ray` enters the hull, the point where it leaves when its
origin is inside, or `nothing` when it misses (three.js
`ConvexHull.intersectRay` and `intersectsRay`, the same slab test over the
face planes). For an empty hull three.js returns `ray.at(Infinity)`, and so
does this.
"""
function convex_hull_intersect_ray(hull::ConvexHull, ray::Ray)
    t_near = -Inf
    t_far = Inf
    for f in eachindex(hull.faces)
        normal = hull.normals[f]
        vn = _js_dot3(normal, ray.origin) - hull.constants[f]
        vd = _js_dot3(normal, ray.direction)
        # The ray starts outside this face's plane and points away from it.
        (vn > 0 && vd >= 0) && return nothing
        t = vd != 0 ? -vn / vd : zero(vn / vd)
        t <= 0 && continue
        if vd > 0
            t_far = min(t, t_far)
        else
            t_near = max(t, t_near)
        end
        t_near > t_far && return nothing
    end
    return ray_at(ray, t_near != -Inf ? t_near : t_far)
end
@doc (@doc convex_hull_intersect_ray)
convex_hull_intersects_ray(hull::ConvexHull, ray::Ray) =
    convex_hull_intersect_ray(hull, ray) !== nothing
