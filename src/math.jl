# --------------------------------------------------------------------------
# Math types: Vec2, Vec3, Vec4, Mat3, Mat4, Quaternion, Euler, Color3
# All immutable and parametric for ForwardDiff Dual number compatibility.
# --------------------------------------------------------------------------

# ========================== Vector Types ==========================

struct Vec2{T<:Real}
    x::T
    y::T
end
Vec2(x::Real, y::Real) = Vec2(promote(x, y)...)
Vec2() = Vec2(0.0, 0.0)

struct Vec3{T<:Real}
    x::T
    y::T
    z::T
end
Vec3(x::Real, y::Real, z::Real) = Vec3(promote(x, y, z)...)
Vec3() = Vec3(0.0, 0.0, 0.0)

struct Vec4{T<:Real}
    x::T
    y::T
    z::T
    w::T
end
Vec4(x::Real, y::Real, z::Real, w::Real) = Vec4(promote(x, y, z, w)...)
Vec4() = Vec4(0.0, 0.0, 0.0, 1.0)

Base.convert(::Type{Vec2{T}}, v::Vec2) where {T<:Real} =
    Vec2{T}(convert(T, v.x), convert(T, v.y))
Base.convert(::Type{Vec3{T}}, v::Vec3) where {T<:Real} =
    Vec3{T}(convert(T, v.x), convert(T, v.y), convert(T, v.z))
Base.convert(::Type{Vec4{T}}, v::Vec4) where {T<:Real} =
    Vec4{T}(convert(T, v.x), convert(T, v.y), convert(T, v.z), convert(T, v.w))

@inline _vec3_eltype(::Vec3{T}) where {T} = T
# Fixed arities keep the promoted vector type inferable.
@inline function _promote_vec3s(a::Vec3, b::Vec3)
    T = promote_type(_vec3_eltype(a), _vec3_eltype(b))
    return convert(Vec3{T}, a), convert(Vec3{T}, b)
end
@inline function _promote_vec3s(a::Vec3, b::Vec3, c::Vec3)
    T = promote_type(_vec3_eltype(a), _vec3_eltype(b), _vec3_eltype(c))
    return convert(Vec3{T}, a), convert(Vec3{T}, b), convert(Vec3{T}, c)
end

# Vec3 arithmetic
Base.:+(a::Vec3, b::Vec3) = Vec3(a.x + b.x, a.y + b.y, a.z + b.z)
Base.:-(a::Vec3, b::Vec3) = Vec3(a.x - b.x, a.y - b.y, a.z - b.z)
Base.:-(a::Vec3) = Vec3(-a.x, -a.y, -a.z)
Base.:*(a::Vec3, s::Real) = Vec3(a.x * s, a.y * s, a.z * s)
Base.:*(s::Real, a::Vec3) = a * s
Base.:/(a::Vec3, s::Real) = Vec3(a.x / s, a.y / s, a.z / s)

function dot(a::Vec3, b::Vec3)
    product_x = a.x * b.x
    product_y = a.y * b.y
    product_z = a.z * b.z
    result = product_x + product_y + product_z
    if result isa AbstractFloat &&
       !_float_dot_clearly_accurate(
           result, max(max(abs(product_x), abs(product_y)), abs(product_z)), 3) &&
       isfinite(a.x) && isfinite(a.y) && isfinite(a.z) &&
       isfinite(b.x) && isfinite(b.y) && isfinite(b.z) &&
       _float_dot_needs_fallback(
           result,
           max(max(abs(product_x), abs(product_y)), abs(product_z)),
           (!iszero(a.x) && !iszero(b.x)) ||
           (!iszero(a.y) && !iszero(b.y)) ||
           (!iszero(a.z) && !iszero(b.z)),
           3,
       )
        return _stable_float_dot(a, b)
    end
    return result
end

function cross(a::Vec3, b::Vec3)
    return Vec3(
        _float_product_difference(a.y, b.z, a.z, b.y),
        _float_product_difference(a.z, b.x, a.x, b.z),
        _float_product_difference(a.x, b.y, a.y, b.x),
    )
end
@inline _norm3(x, y, z) = hypot(x, y, z)
@inline _norm4(x, y, z, w) = hypot(x, y, z, w)

norm(a::Vec3) = _norm3(a.x, a.y, a.z)

@inline _normal_length_needs_scaling(length) =
    !isfinite(length) || (length isa Base.IEEEFloat && issubnormal(length))

function normalize(a::Vec3)
    l = norm(a)
    iszero(_primal_value(l)) && (z = zero(a.x) / one(l); return Vec3(z, z, z))
    !_normal_length_needs_scaling(l) && return a / l

    # Scaling preserves direction when the length overflows or its subnormal
    # rounding would lose relative precision before division.
    scale = max(max(abs(a.x), abs(a.y)), abs(a.z))
    isfinite(scale) || return a / l
    scaled = a / scale
    return scaled / _norm3(scaled.x, scaled.y, scaled.z)
end

# Interpolation needs the signed distance even for descending unsigned
# samples and for keys spanning the full range of a machine integer.
@inline _interpolation_delta(a, b) = a - b
@inline function _interpolation_delta(a::Base.BitInteger, b::Base.BitInteger)
    W = widen(signed(promote_type(typeof(a), typeof(b))))
    if W === BigInt
        # Keep machine integer division in Float64. Even at 128 bits,
        # same-type distances fit in the corresponding unsigned type.
        if typeof(a) === typeof(b)
            return a >= b ? Float64(unsigned(a) - unsigned(b)) :
                            -Float64(unsigned(b) - unsigned(a))
        end
        return Float64(W(a) - W(b))
    end
    return W(a) - W(b)
end

@inline function _interpolation_fraction(lo, hi, x)
    num = _interpolation_delta(x, lo)
    den = _interpolation_delta(hi, lo)
    if !isfinite(_primal_value(den)) || !isfinite(_primal_value(num))
        # Halve both differences if a subtraction overflowed. Divide the
        # operands separately only for a difference that did overflow.
        half_num = isfinite(_primal_value(num)) ? num / 2 : x / 2 - lo / 2
        half_den = isfinite(_primal_value(den)) ? den / 2 : hi / 2 - lo / 2
        return oftype(num / den, half_num / half_den)
    end
    return num / den
end

@inline function _stable_lerp(a, b, t)
    # Constant endpoint parameters can return the endpoint exactly. AD
    # parameters must still execute the interpolation so their endpoint
    # derivative is retained.
    constant_parameter =
        t isa AbstractFloat || t isa Integer || t isa Rational
    # Endpoints convert to the interpolated type so integer endpoints with a
    # floating parameter do not return a value-dependent type.
    R = promote_type(typeof(a), typeof(b), typeof(t))
    constant_parameter && iszero(t) && return convert(R, a)
    constant_parameter && t == one(t) && return convert(R, b)
    if a isa Base.BitInteger && b isa Base.BitInteger && t isa Base.IEEEFloat &&
       t == oftype(t, 0.5)
        # Add before conversion so opposite values beyond the floating
        # significand's precision still give their exact midpoint.
        W = widen(signed(promote_type(typeof(a), typeof(b))))
        return convert(R, (W(a) + W(b)) / 2)
    end
    same_sign = (a >= zero(a) && b >= zero(b)) ||
                (a <= zero(a) && b <= zero(b))
    result = if same_sign
        if a isa AbstractFloat && b isa AbstractFloat && constant_parameter
            _stable_float_lerp_fallback(a, b, t)
        elseif a isa Base.BitInteger && b isa Base.BitInteger && !(t isa Integer)
            a + _interpolation_delta(b, a) * t
        else
            a + (b - a) * t
        end
    else
        a * (one(t) - t) + b * t
    end
    if result isa AbstractFloat && !isfinite(result) &&
       isfinite(a) && isfinite(b) && isfinite(t)
        return _stable_float_lerp_fallback(a, b, t)
    end
    return result
end

lerp(a::Vec3, b::Vec3, t::Real) = Vec3(
    _stable_lerp(a.x, b.x, t),
    _stable_lerp(a.y, b.y, t),
    _stable_lerp(a.z, b.z, t),
)
distance(a::Vec3, b::Vec3) = norm(a - b)

# Vec2 arithmetic
Base.:+(a::Vec2, b::Vec2) = Vec2(a.x + b.x, a.y + b.y)
Base.:-(a::Vec2, b::Vec2) = Vec2(a.x - b.x, a.y - b.y)
Base.:*(a::Vec2, s::Real) = Vec2(a.x * s, a.y * s)
Base.:*(s::Real, a::Vec2) = a * s
function dot(a::Vec2, b::Vec2)
    product_x = a.x * b.x
    product_y = a.y * b.y
    result = product_x + product_y
    if result isa AbstractFloat &&
       !_float_dot_clearly_accurate(
           result, max(abs(product_x), abs(product_y)), 2) &&
       isfinite(a.x) && isfinite(a.y) &&
       isfinite(b.x) && isfinite(b.y) &&
       _float_dot_needs_fallback(
           result,
           max(abs(product_x), abs(product_y)),
           (!iszero(a.x) && !iszero(b.x)) ||
           (!iszero(a.y) && !iszero(b.y)),
           2,
       )
        return _stable_float_dot(a, b)
    end
    return result
end

# Vec4 arithmetic
Base.:+(a::Vec4, b::Vec4) = Vec4(a.x + b.x, a.y + b.y, a.z + b.z, a.w + b.w)
Base.:-(a::Vec4, b::Vec4) = Vec4(a.x - b.x, a.y - b.y, a.z - b.z, a.w - b.w)
Base.:*(a::Vec4, s::Real) = Vec4(a.x * s, a.y * s, a.z * s, a.w * s)

# ========================== Color ==========================

struct Color3{T<:Real}
    r::T
    g::T
    b::T
end
Color3(r::Real, g::Real, b::Real) = Color3(promote(r, g, b)...)
Color3() = Color3(1.0, 1.0, 1.0)
Color3(hex::UInt32) = Color3(
    ((hex >> 16) & 0xFF) / 255.0,
    ((hex >> 8)  & 0xFF) / 255.0,
    (hex         & 0xFF) / 255.0
)
Base.convert(::Type{Color3{T}}, c::Color3) where {T<:Real} =
    Color3{T}(convert(T, c.r), convert(T, c.g), convert(T, c.b))

Base.:+(a::Color3, b::Color3) = Color3(a.r + b.r, a.g + b.g, a.b + b.b)
Base.:*(a::Color3, s::Real) = Color3(a.r * s, a.g * s, a.b * s)
Base.:*(s::Real, a::Color3) = a * s
Base.:*(a::Color3, b::Color3) = Color3(a.r * b.r, a.g * b.g, a.b * b.b)
clamp_color(c::Color3) = Color3(clamp(c.r, 0, 1), clamp(c.g, 0, 1), clamp(c.b, 0, 1))

# ========================== Mat4 ==========================
# Column-major storage, matching three.js/OpenGL convention.
# elements[col*4 + row + 1] for 0-based, or indexed 1..16 directly.
# Layout: columns stored contiguously.
#   col 0: [n11, n21, n31, n41]  (indices 1-4)
#   col 1: [n12, n22, n32, n42]  (indices 5-8)
#   col 2: [n13, n23, n33, n43]  (indices 9-12)
#   col 3: [n14, n24, n34, n44]  (indices 13-16)

struct Mat4{T<:Real}
    e::NTuple{16, T}
end

@inline Base.convert(::Type{Mat4{T}}, matrix::Mat4{T}) where {T<:Real} = matrix
@inline Base.convert(::Type{Mat4{T}}, matrix::Mat4) where {T<:Real} =
    Mat4{T}(ntuple(i -> convert(T, matrix.e[i]), Val(16)))
@inline Mat4{T}(matrix::Mat4) where {T<:Real} = convert(Mat4{T}, matrix)

function Mat4{T}() where T
    Mat4{T}((one(T), zero(T), zero(T), zero(T),
             zero(T), one(T), zero(T), zero(T),
             zero(T), zero(T), one(T), zero(T),
             zero(T), zero(T), zero(T), one(T)))
end
Mat4() = Mat4{Float64}()

# Access by (row, col) — 1-based
@inline mat4_get(m::Mat4, row::Int, col::Int) = m.e[(col-1)*4 + row]

@inline function _mat4_linear_column_norm(m::Mat4, col::Int)
    return hypot(
        mat4_get(m, 1, col),
        mat4_get(m, 2, col),
        mat4_get(m, 3, col),
    )
end

@inline function _mat4_linear_max_scale(m::Mat4)
    values = (mat4_get(m, 1, 1), mat4_get(m, 2, 1), mat4_get(m, 3, 1),
              mat4_get(m, 1, 2), mat4_get(m, 2, 2), mat4_get(m, 3, 2),
              mat4_get(m, 1, 3), mat4_get(m, 2, 3), mat4_get(m, 3, 3))
    scale = maximum(abs, values)
    # Test the primal: on a tie ForwardDiff may return the operand that
    # carries nonzero partials, and such a zero-valued Dual is not `iszero`.
    iszero(_primal_value(scale)) && return scale
    isfinite(scale) || return scale
    a11 = values[1] / scale
    a21 = values[2] / scale
    a31 = values[3] / scale
    a12 = values[4] / scale
    a22 = values[5] / scale
    a32 = values[6] / scale
    a13 = values[7] / scale
    a23 = values[8] / scale
    a33 = values[9] / scale
    g11 = a11*a11 + a21*a21 + a31*a31
    g22 = a12*a12 + a22*a22 + a32*a32
    g33 = a13*a13 + a23*a23 + a33*a33
    g12 = a11*a12 + a21*a22 + a31*a32
    g13 = a11*a13 + a21*a23 + a31*a33
    g23 = a12*a13 + a22*a23 + a32*a33
    # λmax(A'A) is bounded by the largest absolute Gershgorin row sum.
    # Unlike the largest column norm, this remains conservative for shear.
    bound_squared = max(g11 + abs(g12) + abs(g13),
                        g22 + abs(g12) + abs(g23),
                        g33 + abs(g13) + abs(g23))
    bound = scale * sqrt(bound_squared)
    return isfinite(bound) ? bound * (1.0 + 16eps(Float64)) : bound
end

function mat4_multiply(a::Mat4, b::Mat4)
    be = b.e
    column1 = Vec4(be[1], be[2], be[3], be[4])
    column2 = Vec4(be[5], be[6], be[7], be[8])
    column3 = Vec4(be[9], be[10], be[11], be[12])
    column4 = Vec4(be[13], be[14], be[15], be[16])
    # Branch-free products first; any entry that is not clearly accurate sends
    # the whole product through the per-entry cancellation checks.
    c1, ok1 = _mat4_transform_vec4_fast(a, column1)
    c2, ok2 = _mat4_transform_vec4_fast(a, column2)
    c3, ok3 = _mat4_transform_vec4_fast(a, column3)
    c4, ok4 = _mat4_transform_vec4_fast(a, column4)
    (ok1 & ok2 & ok3 & ok4) || return _mat4_multiply_checked(a, b)
    T = promote_type(eltype(a.e), eltype(b.e))
    # Build the tuple directly so repeated products remain allocation-free.
    return Mat4{T}((c1.x, c1.y, c1.z, c1.w, c2.x, c2.y, c2.z, c2.w,
                    c3.x, c3.y, c3.z, c3.w, c4.x, c4.y, c4.z, c4.w))
end

@noinline function _mat4_multiply_checked(a::Mat4, b::Mat4)
    T = promote_type(eltype(a.e), eltype(b.e))
    be = b.e
    column1 = Vec4(be[1], be[2], be[3], be[4])
    column2 = Vec4(be[5], be[6], be[7], be[8])
    column3 = Vec4(be[9], be[10], be[11], be[12])
    column4 = Vec4(be[13], be[14], be[15], be[16])
    return Mat4{T}((
        _mat4_row_dot(a, 1, column1),
        _mat4_row_dot(a, 2, column1),
        _mat4_row_dot(a, 3, column1),
        _mat4_row_dot(a, 4, column1),
        _mat4_row_dot(a, 1, column2),
        _mat4_row_dot(a, 2, column2),
        _mat4_row_dot(a, 3, column2),
        _mat4_row_dot(a, 4, column2),
        _mat4_row_dot(a, 1, column3),
        _mat4_row_dot(a, 2, column3),
        _mat4_row_dot(a, 3, column3),
        _mat4_row_dot(a, 4, column3),
        _mat4_row_dot(a, 1, column4),
        _mat4_row_dot(a, 2, column4),
        _mat4_row_dot(a, 3, column4),
        _mat4_row_dot(a, 4, column4),
    ))
end
Base.:*(a::Mat4, b::Mat4) = mat4_multiply(a, b)

function mat4_transform_vec4(m::Mat4, v::Vec4)
    result, accurate = _mat4_transform_vec4_fast(m, v)
    accurate && return result
    return _mat4_transform_vec4_checked(m, v)
end

@noinline function _mat4_transform_vec4_checked(m::Mat4, v::Vec4)
    return Vec4(
        _mat4_row_dot(m, 1, v),
        _mat4_row_dot(m, 2, v),
        _mat4_row_dot(m, 3, v),
        _mat4_row_dot(m, 4, v),
    )
end

# The four row sums of `_mat4_row_dot`, evaluated identically, plus whether
# every float sum passes `_float_dot_clearly_accurate`. When it does,
# `_mat4_row_dot` would return these same sums, so callers can skip its
# per-row checks; otherwise they call it for the exact fallback decision.
@inline function _mat4_transform_vec4_fast(m::Mat4, v::Vec4)
    x, okx = _mat4_row_sum(m, 1, v)
    y, oky = _mat4_row_sum(m, 2, v)
    z, okz = _mat4_row_sum(m, 3, v)
    w, okw = _mat4_row_sum(m, 4, v)
    return Vec4(x, y, z, w), okx & oky & okz & okw
end

@inline function _mat4_row_sum(m::Mat4, row::Int, v::Vec4)
    m1 = mat4_get(m, row, 1)
    m2 = mat4_get(m, row, 2)
    m3 = mat4_get(m, row, 3)
    m4 = mat4_get(m, row, 4)
    product1 = m1 * v.x
    product2 = m2 * v.y
    product3 = m3 * v.z
    product4 = m4 * v.w
    result = product1 + product2 + product3 + product4
    result isa AbstractFloat || return result, true
    largest = max(max(abs(product1), abs(product2)),
                  max(abs(product3), abs(product4)))
    # All-zero products need the fallback only when some factor pair is
    # nonzero (an underflowed product); structural zeros such as the bottom
    # row of an affine matrix are exact.
    structural_zero = iszero(largest) &
        !((!iszero(m1) & !iszero(v.x)) | (!iszero(m2) & !iszero(v.y)) |
          (!iszero(m3) & !iszero(v.z)) | (!iszero(m4) & !iszero(v.w)))
    return result,
           _float_dot_clearly_accurate(result, largest, 4) | structural_zero
end

@inline function _mat4_row_dot(m::Mat4, row::Int, v::Vec4)
    m1 = mat4_get(m, row, 1)
    m2 = mat4_get(m, row, 2)
    m3 = mat4_get(m, row, 3)
    m4 = mat4_get(m, row, 4)
    product1 = m1 * v.x
    product2 = m2 * v.y
    product3 = m3 * v.z
    product4 = m4 * v.w
    result = product1 + product2 + product3 + product4
    if result isa AbstractFloat &&
       !_float_dot_clearly_accurate(
           result, max(max(abs(product1), abs(product2)),
                       max(abs(product3), abs(product4))), 4) &&
       isfinite(m1) && isfinite(m2) &&
       isfinite(m3) && isfinite(m4) &&
       isfinite(v.x) && isfinite(v.y) && isfinite(v.z) && isfinite(v.w) &&
       _float_dot_needs_fallback(
           result,
           max(max(abs(product1), abs(product2)),
               max(abs(product3), abs(product4))),
           (!iszero(m1) && !iszero(v.x)) ||
           (!iszero(m2) && !iszero(v.y)) ||
           (!iszero(m3) && !iszero(v.z)) ||
           (!iszero(m4) && !iszero(v.w)),
           4,
       )
        return _stable_float_mat4_row(m, row, v)
    end
    return result
end

function mat4_transform_point(m::Mat4, p::Vec3)
    v = mat4_transform_vec4(m, Vec4(p.x, p.y, p.z, one(p.x)))
    result = Vec3(v.x / v.w, v.y / v.w, v.z / v.w)
    if result.x isa AbstractFloat &&
       !(isfinite(result.x) && isfinite(result.y) && isfinite(result.z)) &&
       all(isfinite, m.e) &&
       isfinite(p.x) && isfinite(p.y) && isfinite(p.z)
        stable, valid = _stable_float_mat4_transform_point(m, p)
        valid && return stable
    end
    return result
end

function mat4_transform_direction(m::Mat4, d::Vec3)
    return Vec3(
        dot(Vec3(
            mat4_get(m, 1, 1),
            mat4_get(m, 1, 2),
            mat4_get(m, 1, 3)), d),
        dot(Vec3(
            mat4_get(m, 2, 1),
            mat4_get(m, 2, 2),
            mat4_get(m, 2, 3)), d),
        dot(Vec3(
            mat4_get(m, 3, 1),
            mat4_get(m, 3, 2),
            mat4_get(m, 3, 3)), d),
    )
end

function mat4_translation(tx, ty, tz)
    T = promote_type(typeof(tx), typeof(ty), typeof(tz), Float64)
    Mat4{T}((one(T), zero(T), zero(T), zero(T),
             zero(T), one(T), zero(T), zero(T),
             zero(T), zero(T), one(T), zero(T),
             T(tx), T(ty), T(tz), one(T)))
end

function mat4_scaling(sx, sy, sz)
    T = promote_type(typeof(sx), typeof(sy), typeof(sz), Float64)
    Mat4{T}((T(sx), zero(T), zero(T), zero(T),
             zero(T), T(sy), zero(T), zero(T),
             zero(T), zero(T), T(sz), zero(T),
             zero(T), zero(T), zero(T), one(T)))
end

function mat4_rotation_x(θ)
    c, s = cos(θ), sin(θ)
    T = typeof(c)
    Mat4{T}((one(T), zero(T), zero(T), zero(T),
             zero(T), c, s, zero(T),
             zero(T), -s, c, zero(T),
             zero(T), zero(T), zero(T), one(T)))
end

function mat4_rotation_y(θ)
    c, s = cos(θ), sin(θ)
    T = typeof(c)
    Mat4{T}((c, zero(T), -s, zero(T),
             zero(T), one(T), zero(T), zero(T),
             s, zero(T), c, zero(T),
             zero(T), zero(T), zero(T), one(T)))
end

function mat4_rotation_z(θ)
    c, s = cos(θ), sin(θ)
    T = typeof(c)
    Mat4{T}((c, s, zero(T), zero(T),
             -s, c, zero(T), zero(T),
             zero(T), zero(T), one(T), zero(T),
             zero(T), zero(T), zero(T), one(T)))
end

# three.js lookAt uses +z when eye == target. Dividing keeps the floating type
# that normalize(d) returns for integer input.
@inline function _look_at_default_z(d::Vec3)
    zero_component = zero(d.x) / one(d.x)
    return Vec3(zero_component, zero_component, one(d.z) / one(d.z))
end

function mat4_look_at(eye::Vec3, target::Vec3, up::Vec3)
    d = eye - target
    # eye == target looks along +z like three.js lookAt; normalize(0) would
    # return the zero vector and collapse the whole view basis.
    z = if isfinite(d.x) && isfinite(d.y) && isfinite(d.z)
        iszero(_primal_value(d.x)) && iszero(_primal_value(d.y)) && iszero(_primal_value(d.z)) ?
            _look_at_default_z(d) : normalize(d)
    else
        # Finite endpoints with opposite extreme signs can overflow during the
        # subtraction even though their direction is well-defined. Recover it
        # from independently scaled component differences.
        scaled, _, nonzero =
            _difference_direction_and_logscale(target, eye)
        nonzero ? normalize(scaled) :
            _look_at_default_z(d)
    end
    up_direction = normalize(up)
    xc = cross(up_direction, z)
    # three.js Matrix4.lookAt (src/math/Matrix4.js:498-517) perturbs z only
    # when up × z is exactly zero. A tolerance would discard the azimuth of
    # nearly vertical views such as OrbitControls at its 1e-6 polar clamp.
    if iszero(_primal_value(xc.x)) && iszero(_primal_value(xc.y)) &&
       iszero(_primal_value(xc.z))
        # Keep the component type: a Float64 literal would widen Float32 input
        # in this branch only and make the returned matrix type unstable.
        Z = typeof(z.x)
        if abs(up_direction.z) == one(up_direction.z)
            z = normalize(Vec3(convert(Z, z.x + 1e-4), z.y, z.z))
        else
            z = normalize(Vec3(z.x, z.y, convert(Z, z.z + 1e-4)))
        end
        xc = cross(up_direction, z)
    end
    x = normalize(xc)
    y = cross(z, x)
    T = typeof(x.x)
    Mat4{T}((x.x, y.x, z.x, zero(T),
             x.y, y.y, z.y, zero(T),
             x.z, y.z, z.z, zero(T),
             -dot(x, eye), -dot(y, eye), -dot(z, eye), one(T)))
end

@inline function _mat4_divide_product(value, a, b)
    # Divide by the larger factor first. Forming a*b can overflow/underflow,
    # and dividing by a tiny factor first can overflow an intermediate even
    # when value/(a*b) is representable.
    return abs(a) >= abs(b) ? (value / a) / b : (value / b) / a
end

function mat4_perspective(fov, aspect, near, far)
    fov_value, aspect_value = _primal_value(fov), _primal_value(aspect)
    near_value, far_value = _primal_value(near), _primal_value(far)
    isfinite(fov_value) && 0 < fov_value < Float64(pi) ||
        throw(ArgumentError("mat4_perspective fov must be finite and between 0 and pi radians"))
    isfinite(aspect_value) && aspect_value > 0 ||
        throw(ArgumentError("mat4_perspective aspect must be finite and positive"))
    isfinite(near_value) && near_value > 0 ||
        throw(ArgumentError("mat4_perspective near must be finite and positive"))
    !isnan(far_value) || throw(ArgumentError("mat4_perspective far must not be NaN"))
    (isinf(far_value) && far_value > 0) || (isfinite(far_value) && far_value > near_value) ||
        throw(ArgumentError("mat4_perspective far must be finite and greater than near, or +Inf"))
    t = tan(fov / 2)
    T = promote_type(typeof(t), typeof(aspect), typeof(near), typeof(far))
    # far == Inf is a supported config (infinite far clip plane, matching three.js
    # makePerspective); the limit of the depth terms is c=-1, d=-2·near. Without
    # this the Inf/Inf forms below are NaN, poisoning the whole projection.
    if isinf(far)
        c = -one(T)
        d = -2 * near
    else
        ratio = near / far
        denominator = one(ratio) - ratio
        c = -(one(ratio) + ratio) / denominator
        d = -2 * (near / denominator)
    end
    xscale = _mat4_divide_product(one(T), aspect, t)
    yscale = one(T) / t
    (isfinite(xscale) && isfinite(yscale) && isfinite(c) && isfinite(d)) ||
        throw(ArgumentError(
            "mat4_perspective parameters produce unrepresentable coefficients"))
    Mat4{T}((convert(T, xscale), zero(T), zero(T), zero(T),
             zero(T), convert(T, yscale), zero(T), zero(T),
             zero(T), zero(T), convert(T, c), -one(T),
             zero(T), zero(T), convert(T, d), zero(T)))
end

function _mat4_orthographic_axis(lo, hi, label::String)
    scale = max(abs(lo), abs(hi))
    iszero(_primal_value(scale)) && throw(ArgumentError("$label bounds must differ"))
    lo_scaled = lo / scale
    hi_scaled = hi / scale
    span = hi_scaled - lo_scaled
    coefficient = _mat4_divide_product(one(span) + one(span), scale, span)
    offset = -(hi_scaled + lo_scaled) / span
    (isfinite(coefficient) && isfinite(offset)) ||
        throw(ArgumentError("$label bounds produce unrepresentable coefficients"))
    return coefficient, offset
end

"""
    mat4_orthographic(left, right, bottom, top, near, far;
                      coordinate_system=:webgl, reversed_depth=false)

Orthographic projection of the box `left`..`right`, `bottom`..`top`,
`near`..`far` (three.js `Matrix4.makeOrthographic`, which takes `top` before
`bottom`). `coordinate_system` is the clip-space depth range: `:webgl` for
`[-1, 1]` or `:webgpu` for `[0, 1]`; `reversed_depth=true` maps `near` to 1
and `far` to 0, as three.js does for a reversed depth buffer (the same depth
terms for both coordinate systems, as in three.js). The defaults give the
matrix of earlier releases. Bounds must be finite and distinct and the
coefficients representable; otherwise `ArgumentError`, as for an unknown
`coordinate_system`.
"""
function mat4_orthographic(left, right, bottom, top, near, far;
                           coordinate_system::Symbol=:webgl, reversed_depth::Bool=false)
    coordinate_system === :webgl || coordinate_system === :webgpu ||
        throw(ArgumentError("mat4_orthographic coordinate_system must be :webgl or :webgpu, got $(repr(coordinate_system))"))
    isfinite(left) && isfinite(right) ||
        throw(ArgumentError("mat4_orthographic left and right must be finite"))
    isfinite(bottom) && isfinite(top) ||
        throw(ArgumentError("mat4_orthographic bottom and top must be finite"))
    _primal_value(left) != _primal_value(right) || throw(ArgumentError("mat4_orthographic left and right must differ"))
    _primal_value(bottom) != _primal_value(top) || throw(ArgumentError("mat4_orthographic bottom and top must differ"))
    isfinite(near) && isfinite(far) ||
        throw(ArgumentError("mat4_orthographic near and far must be finite"))
    _primal_value(far) != _primal_value(near) || throw(ArgumentError("mat4_orthographic near and far must differ"))
    sx, tx = _mat4_orthographic_axis(
        left, right, "mat4_orthographic left/right")
    sy, ty = _mat4_orthographic_axis(
        bottom, top, "mat4_orthographic bottom/top")
    sz, tz = _mat4_orthographic_axis(
        near, far, "mat4_orthographic near/far")
    # three.js Matrix4.makeOrthographic depth terms (src/math/Matrix4.js):
    # WebGL keeps the scaled form above; WebGPU and reversed depth use
    # three.js's expressions.
    cz, dz = if reversed_depth
        1 / (far - near), far / (far - near)
    elseif coordinate_system === :webgpu
        -1 / (far - near), -near / (far - near)
    else
        -sz, tz
    end
    (isfinite(cz) && isfinite(dz)) ||
        throw(ArgumentError("mat4_orthographic near/far bounds produce unrepresentable coefficients"))
    T = promote_type(typeof(sx), typeof(tx), typeof(sy), typeof(ty),
                     typeof(cz), typeof(dz), Float64)
    Mat4{T}((convert(T, sx), zero(T), zero(T), zero(T),
             zero(T), convert(T, sy), zero(T), zero(T),
             zero(T), zero(T), convert(T, cz), zero(T),
             convert(T, tx), convert(T, ty), convert(T, dz), one(T)))
end

@inline function _mat4_inverse_unscale(value, column_scale, row_scale)
    return _mat4_divide_product(value, column_scale, row_scale)
end

@noinline function _mat4_inverse_precise(m::Mat4{T}) where {T<:AbstractFloat}
    return setprecision(BigFloat, 512) do
        augmented = Matrix{BigFloat}(undef, 4, 8)
        @inbounds for row in 1:4, column in 1:4
            augmented[row, column] = BigFloat(mat4_get(m, row, column))
            augmented[row, column + 4] = row == column ?
                                         one(BigFloat) : zero(BigFloat)
        end
        @inbounds for column in 1:4
            pivot_row = column
            pivot_abs = abs(augmented[column, column])
            for row in (column + 1):4
                candidate = abs(augmented[row, column])
                if candidate > pivot_abs
                    pivot_abs = candidate
                    pivot_row = row
                end
            end
            if iszero(pivot_abs)
                return _mat4_zero_like(zero(T))
            end
            if pivot_row != column
                for slot in 1:8
                    augmented[column, slot], augmented[pivot_row, slot] =
                        augmented[pivot_row, slot], augmented[column, slot]
                end
            end
            pivot = augmented[column, column]
            for slot in 1:8
                augmented[column, slot] /= pivot
            end
            for row in 1:4
                row == column && continue
                factor = augmented[row, column]
                iszero(factor) && continue
                for slot in 1:8
                    augmented[row, slot] -= factor * augmented[column, slot]
                end
            end
        end
        values = ntuple(Val(16)) do index
            row = (index - 1) % 4 + 1
            column = (index - 1) ÷ 4 + 1
            convert(T, augmented[row, column + 4])
        end
        return Mat4{T}(values)
    end
end

# Domain checks and numerical scaling use scalar values, not AD perturbations.
@inline _primal_value(value) = value
@inline _primal_value(value::ForwardDiff.Dual) =
    _primal_value(ForwardDiff.value(value))

@inline function _mat4_zero_like(value)
    # Divide so integer input yields the floating type of the general path.
    z = zero(value) / one(value)
    return Mat4((z, z, z, z,
                 z, z, z, z,
                 z, z, z, z,
                 z, z, z, z))
end

function mat4_inverse(m::Mat4)
    e = m.e
    a00, a10, a20, a30 = e[1], e[2], e[3], e[4]
    a01, a11, a21, a31 = e[5], e[6], e[7], e[8]
    a02, a12, a22, a32 = e[9], e[10], e[11], e[12]
    a03, a13, a23, a33 = e[13], e[14], e[15], e[16]

    # Balance finite matrices by rows and then columns before evaluating the
    # adjugate. The unscaled cofactor formula overflows for large, perfectly
    # invertible transforms (for example scaling(1e308, 1e308, 1e308)) and
    # underflows their small counterparts to a false zero determinant.
    balanced = all(isfinite, e)
    if balanced
        r0 = max(max(abs(_primal_value(a00)),
                     abs(_primal_value(a01))),
                 max(abs(_primal_value(a02)),
                     abs(_primal_value(a03))))
        r1 = max(max(abs(_primal_value(a10)),
                     abs(_primal_value(a11))),
                 max(abs(_primal_value(a12)),
                     abs(_primal_value(a13))))
        r2 = max(max(abs(_primal_value(a20)),
                     abs(_primal_value(a21))),
                 max(abs(_primal_value(a22)),
                     abs(_primal_value(a23))))
        r3 = max(max(abs(_primal_value(a30)),
                     abs(_primal_value(a31))),
                 max(abs(_primal_value(a32)),
                     abs(_primal_value(a33))))
        if iszero(r0) || iszero(r1) || iszero(r2) || iszero(r3)
            return _mat4_zero_like(a00)
        end

        a00 /= r0; a01 /= r0; a02 /= r0; a03 /= r0
        a10 /= r1; a11 /= r1; a12 /= r1; a13 /= r1
        a20 /= r2; a21 /= r2; a22 /= r2; a23 /= r2
        a30 /= r3; a31 /= r3; a32 /= r3; a33 /= r3

        c0 = max(max(abs(_primal_value(a00)),
                     abs(_primal_value(a10))),
                 max(abs(_primal_value(a20)),
                     abs(_primal_value(a30))))
        c1 = max(max(abs(_primal_value(a01)),
                     abs(_primal_value(a11))),
                 max(abs(_primal_value(a21)),
                     abs(_primal_value(a31))))
        c2 = max(max(abs(_primal_value(a02)),
                     abs(_primal_value(a12))),
                 max(abs(_primal_value(a22)),
                     abs(_primal_value(a32))))
        c3 = max(max(abs(_primal_value(a03)),
                     abs(_primal_value(a13))),
                 max(abs(_primal_value(a23)),
                     abs(_primal_value(a33))))
        if iszero(c0) || iszero(c1) || iszero(c2) || iszero(c3)
            return _mat4_zero_like(a00)
        end

        a00 /= c0; a10 /= c0; a20 /= c0; a30 /= c0
        a01 /= c1; a11 /= c1; a21 /= c1; a31 /= c1
        a02 /= c2; a12 /= c2; a22 /= c2; a32 /= c2
        a03 /= c3; a13 /= c3; a23 /= c3; a33 /= c3
    else
        # Preserve ordinary NaN/Inf propagation for non-finite inputs.
        one_e = one(a00)
        r0 = r1 = r2 = r3 = one_e
        c0 = c1 = c2 = c3 = one_e
    end

    b00 = a00*a11 - a01*a10
    b01 = a00*a12 - a02*a10
    b02 = a00*a13 - a03*a10
    b03 = a01*a12 - a02*a11
    b04 = a01*a13 - a03*a11
    b05 = a02*a13 - a03*a12
    b06 = a20*a31 - a21*a30
    b07 = a20*a32 - a22*a30
    b08 = a20*a33 - a23*a30
    b09 = a21*a32 - a22*a31
    b10 = a21*a33 - a23*a31
    b11 = a22*a33 - a23*a32

    det = b00*b11 - b01*b10 + b02*b09 + b03*b08 - b04*b07 + b05*b06
    permanent = abs(b00*b11) + abs(b01*b10) + abs(b02*b09) +
                abs(b03*b08) + abs(b04*b07) + abs(b05*b06)
    if balanced && typeof(det) <: Base.IEEEFloat &&
       (iszero(permanent) ||
        abs(det) <= 256 * eps(typeof(det)) * permanent)
        return _mat4_inverse_precise(m)
    end
    if iszero(_primal_value(det))    # singular matrix: return zero matrix (three.js Matrix4.invert)
        return _mat4_zero_like(a00)
    end
    inv_det = one(det) / det

    i00 = (a11*b11 - a12*b10 + a13*b09)*inv_det
    i10 = (-a10*b11 + a12*b08 - a13*b07)*inv_det
    i20 = (a10*b10 - a11*b08 + a13*b06)*inv_det
    i30 = (-a10*b09 + a11*b07 - a12*b06)*inv_det
    i01 = (-a01*b11 + a02*b10 - a03*b09)*inv_det
    i11 = (a00*b11 - a02*b08 + a03*b07)*inv_det
    i21 = (-a00*b10 + a01*b08 - a03*b06)*inv_det
    i31 = (a00*b09 - a01*b07 + a02*b06)*inv_det
    i02 = (a31*b05 - a32*b04 + a33*b03)*inv_det
    i12 = (-a30*b05 + a32*b02 - a33*b01)*inv_det
    i22 = (a30*b04 - a31*b02 + a33*b00)*inv_det
    i32 = (-a30*b03 + a31*b01 - a32*b00)*inv_det
    i03 = (-a21*b05 + a22*b04 - a23*b03)*inv_det
    i13 = (a20*b05 - a22*b02 + a23*b01)*inv_det
    i23 = (-a20*b04 + a21*b02 - a23*b00)*inv_det
    i33 = (a20*b03 - a21*b01 + a22*b00)*inv_det

    if balanced
        i00 = _mat4_inverse_unscale(i00, c0, r0)
        i10 = _mat4_inverse_unscale(i10, c1, r0)
        i20 = _mat4_inverse_unscale(i20, c2, r0)
        i30 = _mat4_inverse_unscale(i30, c3, r0)
        i01 = _mat4_inverse_unscale(i01, c0, r1)
        i11 = _mat4_inverse_unscale(i11, c1, r1)
        i21 = _mat4_inverse_unscale(i21, c2, r1)
        i31 = _mat4_inverse_unscale(i31, c3, r1)
        i02 = _mat4_inverse_unscale(i02, c0, r2)
        i12 = _mat4_inverse_unscale(i12, c1, r2)
        i22 = _mat4_inverse_unscale(i22, c2, r2)
        i32 = _mat4_inverse_unscale(i32, c3, r2)
        i03 = _mat4_inverse_unscale(i03, c0, r3)
        i13 = _mat4_inverse_unscale(i13, c1, r3)
        i23 = _mat4_inverse_unscale(i23, c2, r3)
        i33 = _mat4_inverse_unscale(i33, c3, r3)
    end

    return Mat4((i00, i10, i20, i30,
                 i01, i11, i21, i31,
                 i02, i12, i22, i32,
                 i03, i13, i23, i33))
end

function mat4_transpose(m::Mat4)
    e = m.e
    Mat4((e[1], e[5], e[9], e[13],
          e[2], e[6], e[10], e[14],
          e[3], e[7], e[11], e[15],
          e[4], e[8], e[12], e[16]))
end

# Normal matrix: transpose of the inverse, so transforming a normal as a
# direction by this matrix keeps it perpendicular under non-uniform scale.
function mat4_normal_matrix(m::Mat4)
    return mat4_transpose(mat4_inverse(m))
end

# Orientation is discrete. Ignore derivatives and divide each column by
# its own positive scale so independent axis scales cannot mask a reflection.
@inline function _mat4_linear_orientation_sign(matrix::Mat4)
    m = matrix.e
    a, d, g = _primal_value(m[1]), _primal_value(m[2]), _primal_value(m[3])
    b, e, h = _primal_value(m[5]), _primal_value(m[6]), _primal_value(m[7])
    c, f, i = _primal_value(m[9]), _primal_value(m[10]), _primal_value(m[11])
    sx = max(abs(a), abs(d), abs(g))
    sy = max(abs(b), abs(e), abs(h))
    sz = max(abs(c), abs(f), abs(i))
    (iszero(min(sx, sy, sz)) || !isfinite(max(sx, sy, sz))) && return 0

    an, dn, gn = a / sx, d / sx, g / sx
    bn, en, hn = b / sy, e / sy, h / sy
    cn, fn, inn = c / sz, f / sz, i / sz
    determinant = an * (en * inn - fn * hn) - bn * (dn * inn - fn * gn) +
                  cn * (dn * hn - en * gn)
    # With entries bounded by one, the six signed products have absolute
    # sum at most six. Allow for the divisions, products and additions.
    if determinant isa AbstractFloat && abs(determinant) > 64 * eps(one(determinant))
        return determinant < 0 ? -1 : 1
    end
    return _exact_linear_orientation_sign(a, b, c, d, e, f, g, h, i)
end

# Cancellation can leave a sign below any fixed working precision. Use
# the original entries, without changing BigFloat precision in other tasks.
@noinline function _exact_linear_orientation_sign(values::Vararg{Real,9})
    a, b, c, d, e, f, g, h, i = map(Rational{BigInt}, values)
    determinant = a * (e * i - f * h) - b * (d * i - f * g) + c * (d * h - e * g)
    return iszero(determinant) ? 0 : determinant < 0 ? -1 : 1
end

# ========================== Mat3 ==========================

struct Mat3{T<:Real}
    e::NTuple{9, T}
end
@inline Base.convert(::Type{Mat3{T}}, matrix::Mat3{T}) where {T<:Real} = matrix
@inline Base.convert(::Type{Mat3{T}}, matrix::Mat3) where {T<:Real} =
    Mat3{T}(ntuple(i -> convert(T, matrix.e[i]), Val(9)))
@inline Mat3{T}(matrix::Mat3) where {T<:Real} = convert(Mat3{T}, matrix)
Mat3() = Mat3{Float64}((1.0,0.0,0.0, 0.0,1.0,0.0, 0.0,0.0,1.0))

# ========================== Quaternion ==========================

struct Quaternion{T<:Real}
    x::T
    y::T
    z::T
    w::T
end
Quaternion() = Quaternion(0.0, 0.0, 0.0, 1.0)
Quaternion(x::Real, y::Real, z::Real, w::Real) = Quaternion(promote(x, y, z, w)...)
Base.convert(::Type{Quaternion{T}}, q::Quaternion) where {T<:Real} =
    Quaternion{T}(convert(T, q.x), convert(T, q.y), convert(T, q.z), convert(T, q.w))

quat_multiply(a::Quaternion, b::Quaternion) = Quaternion(
    a.w*b.x + a.x*b.w + a.y*b.z - a.z*b.y,
    a.w*b.y - a.x*b.z + a.y*b.w + a.z*b.x,
    a.w*b.z + a.x*b.y - a.y*b.x + a.z*b.w,
    a.w*b.w - a.x*b.x - a.y*b.y - a.z*b.z
)

# Euler → quaternion for all six three.js intrinsic orders. Formulas match
# three.js `Quaternion.setFromEuler`; c1/s1 use the half-angle of x, c2/s2 of y,
# c3/s3 of z, regardless of order.
function quat_from_euler(x, y, z; order=:XYZ)
    c1, s1 = cos(x/2), sin(x/2)
    c2, s2 = cos(y/2), sin(y/2)
    c3, s3 = cos(z/2), sin(z/2)
    if order == :XYZ
        Quaternion(s1*c2*c3 + c1*s2*s3,
                   c1*s2*c3 - s1*c2*s3,
                   c1*c2*s3 + s1*s2*c3,
                   c1*c2*c3 - s1*s2*s3)
    elseif order == :YXZ
        Quaternion(s1*c2*c3 + c1*s2*s3,
                   c1*s2*c3 - s1*c2*s3,
                   c1*c2*s3 - s1*s2*c3,
                   c1*c2*c3 + s1*s2*s3)
    elseif order == :ZXY
        Quaternion(s1*c2*c3 - c1*s2*s3,
                   c1*s2*c3 + s1*c2*s3,
                   c1*c2*s3 + s1*s2*c3,
                   c1*c2*c3 - s1*s2*s3)
    elseif order == :ZYX
        Quaternion(s1*c2*c3 - c1*s2*s3,
                   c1*s2*c3 + s1*c2*s3,
                   c1*c2*s3 - s1*s2*c3,
                   c1*c2*c3 + s1*s2*s3)
    elseif order == :YZX
        Quaternion(s1*c2*c3 + c1*s2*s3,
                   c1*s2*c3 + s1*c2*s3,
                   c1*c2*s3 - s1*s2*c3,
                   c1*c2*c3 - s1*s2*s3)
    elseif order == :XZY
        Quaternion(s1*c2*c3 - c1*s2*s3,
                   c1*s2*c3 - s1*c2*s3,
                   c1*c2*s3 + s1*s2*c3,
                   c1*c2*c3 + s1*s2*s3)
    else
        throw(ArgumentError("unknown Euler order :$order"))
    end
end

function quat_to_mat4(q::Quaternion)
    x, y, z, w = q.x, q.y, q.z, q.w
    x2, y2, z2 = x+x, y+y, z+z
    xx, xy, xz = x*x2, x*y2, x*z2
    yy, yz, zz = y*y2, y*z2, z*z2
    wx, wy, wz = w*x2, w*y2, w*z2
    T = typeof(x)
    Mat4{T}((one(T)-yy-zz, xy+wz, xz-wy, zero(T),
             xy-wz, one(T)-xx-zz, yz+wx, zero(T),
             xz+wy, yz-wx, one(T)-xx-yy, zero(T),
             zero(T), zero(T), zero(T), one(T)))
end

"""
    mat4_compose(position, quaternion, scale)

Affine matrix `translation * rotation * scale` (three.js `Matrix4.compose`).
"""
function mat4_compose(position::Vec3, quaternion::Quaternion, scale::Vec3)
    r = quat_to_mat4(quaternion).e
    T = promote_type(eltype(r), typeof(position.x), typeof(scale.x), Float64)
    z, o = zero(T), one(T)
    t = (T(position.x), T(position.y), T(position.z))
    s = (T(scale.x), T(scale.y), T(scale.z))
    # Evaluate (translation * rotation) * scale with the products and sums the
    # dense multiply performs, so finite results match it bit for bit,
    # including signed zeros, while skipping the structurally zero work.
    tx, ty, tz = t
    sx, sy, sz = s
    q = ntuple(Val(3)) do column
        r1, r2, r3 = T(r[4column - 3]), T(r[4column - 2]), T(r[4column - 1])
        (((o * r1 + z * r2) + z * r3) + tx * z,
         ((z * r1 + o * r2) + z * r3) + ty * z,
         ((z * r1 + z * r2) + o * r3) + tz * z,
         ((z * r1 + z * r2) + z * r3) + o * z)
    end
    zero_sum = (z * z + z * z) + z * z
    q14, q24, q34 = zero_sum + tx * o, zero_sum + ty * o, zero_sum + tz * o
    (q11, q21, q31, q41), (q12, q22, q32, q42), (q13, q23, q33, q43) = q
    scaled(a1, a2, a3, a4, j) =
        ((a1 * (j == 1 ? sx : z) + a2 * (j == 2 ? sy : z)) +
         a3 * (j == 3 ? sz : z)) + a4 * z
    shifted(a1, a2, a3, a4) = ((a1 * z + a2 * z) + a3 * z) + a4 * o
    return Mat4{T}((
        scaled(q11, q12, q13, q14, 1), scaled(q21, q22, q23, q24, 1),
        scaled(q31, q32, q33, q34, 1), scaled(q41, q42, q43, o, 1),
        scaled(q11, q12, q13, q14, 2), scaled(q21, q22, q23, q24, 2),
        scaled(q31, q32, q33, q34, 2), scaled(q41, q42, q43, o, 2),
        scaled(q11, q12, q13, q14, 3), scaled(q21, q22, q23, q24, 3),
        scaled(q31, q32, q33, q34, 3), scaled(q41, q42, q43, o, 3),
        shifted(q11, q12, q13, q14), shifted(q21, q22, q23, q24),
        shifted(q31, q32, q33, q34), shifted(q41, q42, q43, o)))
end

"""
    mat4_determinant(m)

Determinant of a 4×4 matrix (three.js `Matrix4.determinant`).
"""
function mat4_determinant(m::Mat4)
    e = m.e
    n11, n21, n31, n41 = e[1], e[2], e[3], e[4]
    n12, n22, n32, n42 = e[5], e[6], e[7], e[8]
    n13, n23, n33, n43 = e[9], e[10], e[11], e[12]
    n14, n24, n34, n44 = e[13], e[14], e[15], e[16]
    t11 = n23 * n34 - n24 * n33
    t12 = n22 * n34 - n24 * n32
    t13 = n22 * n33 - n23 * n32
    t21 = n21 * n34 - n24 * n31
    t22 = n21 * n33 - n23 * n31
    t23 = n21 * n32 - n22 * n31
    return n11 * (n42 * t11 - n43 * t12 + n44 * t13) -
           n12 * (n41 * t11 - n43 * t21 + n44 * t22) +
           n13 * (n41 * t12 - n42 * t21 + n44 * t23) -
           n14 * (n41 * t13 - n42 * t22 + n43 * t23)
end

"""
    quat_from_rotation_matrix(m)

Quaternion of the pure rotation in the upper 3×3 block of `m` (three.js
`Quaternion.setFromRotationMatrix`).
"""
function quat_from_rotation_matrix(m::Mat4)
    m11, m12, m13 = mat4_get(m, 1, 1), mat4_get(m, 1, 2), mat4_get(m, 1, 3)
    m21, m22, m23 = mat4_get(m, 2, 1), mat4_get(m, 2, 2), mat4_get(m, 2, 3)
    m31, m32, m33 = mat4_get(m, 3, 1), mat4_get(m, 3, 2), mat4_get(m, 3, 3)
    trace = m11 + m22 + m33
    # 1/2 and 1/4 in the element type (exact in every binary float) keep a
    # Float32 matrix from producing a Float64 quaternion.
    half = one(trace) / 2
    quarter = one(trace) / 4
    if trace > 0
        s = half / sqrt(trace + 1)
        return Quaternion((m32 - m23) * s, (m13 - m31) * s, (m21 - m12) * s, quarter / s)
    elseif m11 > m22 && m11 > m33
        s = 2 * sqrt(1 + m11 - m22 - m33)
        return Quaternion(quarter * s, (m12 + m21) / s, (m13 + m31) / s, (m32 - m23) / s)
    elseif m22 > m33
        s = 2 * sqrt(1 + m22 - m11 - m33)
        return Quaternion((m12 + m21) / s, quarter * s, (m23 + m32) / s, (m13 - m31) / s)
    end
    s = 2 * sqrt(1 + m33 - m11 - m22)
    return Quaternion((m13 + m31) / s, (m23 + m32) / s, quarter * s, (m21 - m12) / s)
end

# Determinant of the upper-left 3×3 block (three.js `Matrix4.determinantAffine`,
# src/math/Matrix4.js:661-673), evaluated with the same products and order.
function _mat4_determinant_affine(m::Mat4)
    e = m.e
    n11, n21, n31 = e[1], e[2], e[3]
    n12, n22, n32 = e[5], e[6], e[7]
    n13, n23, n33 = e[9], e[10], e[11]
    return n11 * (n22 * n33 - n23 * n32) -
           n12 * (n21 * n33 - n23 * n31) +
           n13 * (n21 * n32 - n22 * n31)
end

# Only finite columns can trigger the singular fallback. Non-finite entries
# should propagate through the arithmetic, even if the orientation is unknown.
@inline _mat4_finite_linear(e) =
    all(i -> isfinite(_primal_value(e[i])), (1, 2, 3, 5, 6, 7, 9, 10, 11))

# Keep the usual reciprocal multiply, except where the reciprocal would
# overflow or a subnormal length would lose the column's direction.
@inline function _mat4_unit_column(x, y, z, scale)
    if _normal_length_needs_scaling(scale)
        v = normalize(Vec3(x, y, z))
        return scale < 0 ? -v : v
    end
    factor = one(scale) / scale
    return Vec3(x * factor, y * factor, z * factor)
end

function _mat4_remove_scale(e, sx, sy, sz)
    a = _mat4_unit_column(e[1], e[2], e[3], sx)
    b = _mat4_unit_column(e[5], e[6], e[7], sy)
    c = _mat4_unit_column(e[9], e[10], e[11], sz)
    z = zero(a.x)
    return Mat4((a.x, a.y, a.z, z, b.x, b.y, b.z, z, c.x, c.y, c.z, z, z, z, z, one(z)))
end

"""
    mat4_decompose(m) -> (position, quaternion, scale)

Split an affine matrix into translation, rotation, and scale (three.js
`Matrix4.decompose`). The bottom row is ignored. A negative determinant of the
upper-left 3×3 block negates the x scale; a singular 3×3 block yields an
identity rotation and unit scale.
"""
function mat4_decompose(m::Mat4)
    e = m.e
    position = Vec3(e[13], e[14], e[15])
    # three.js r186 Matrix4.decompose (src/math/Matrix4.js:1079) tests the
    # affine 3×3 determinant, so a projective bottom row cannot flip or zero it.
    # The determinant itself may underflow or overflow for an invertible TRS.
    orientation = _mat4_linear_orientation_sign(m)
    if iszero(orientation) && _mat4_finite_linear(e)
        # Divide so integer input yields the floating type of the general path.
        o = one(e[1]) / one(e[1])
        z = zero(o)
        return position, Quaternion(z, z, z, o), Vec3(o, o, o)
    end
    sx = _norm3(e[1], e[2], e[3])
    sy = _norm3(e[5], e[6], e[7])
    sz = _norm3(e[9], e[10], e[11])
    orientation < 0 && (sx = -sx)
    rotation = _mat4_remove_scale(e, sx, sy, sz)
    return position, quat_from_rotation_matrix(rotation), Vec3(sx, sy, sz)
end

function quat_normalize(q::Quaternion)
    # Check component primals: hypot(::Dual...) at zero yields NaN value for
    # 4 args, so length primal cannot be trusted (VERIFIED: hypot 4xDual(0,1)
    # -> Dual(NaN,NaN) while 3-arg preserves 0). Matches normalize() intent.
    if iszero(_primal_value(q.x)) && iszero(_primal_value(q.y)) &&
       iszero(_primal_value(q.z)) && iszero(_primal_value(q.w))
        # Divide so integer input yields the floating type of the general path.
        z = zero(q.x) / one(q.x)
        return Quaternion(z, z, z, one(q.w) / one(q.w))
    end
    l = _norm4(q.x, q.y, q.z, q.w)
    !_normal_length_needs_scaling(l) && return Quaternion(q.x/l, q.y/l, q.z/l, q.w/l)

    # Preserve direction when the four-dimensional length overflows or rounds
    # to a subnormal value.
    scale = max(max(abs(q.x), abs(q.y)), max(abs(q.z), abs(q.w)))
    if isfinite(scale) && scale > zero(scale)
        x, y, z, w = q.x/scale, q.y/scale, q.z/scale, q.w/scale
        sl = _norm4(x, y, z, w)
        return Quaternion(x/sl, y/sl, z/sl, w/sl)
    end
    return Quaternion(q.x/l, q.y/l, q.z/l, q.w/l)
end

# ========================== Euler ==========================

struct Euler{T<:Real}
    x::T
    y::T
    z::T
    order::Symbol
end
Euler() = Euler(0.0, 0.0, 0.0, :XYZ)
Euler(x, y, z) = Euler(promote(x, y, z)..., :XYZ)
Euler(x::Real, y::Real, z::Real, order::Symbol) = Euler(promote(x, y, z)..., order)
Base.convert(::Type{Euler{T}}, e::Euler) where {T<:Real} =
    Euler{T}(convert(T, e.x), convert(T, e.y), convert(T, e.z), e.order)

function _rotation_matrix_to_euler(matrix::Mat4, order::Symbol=:XYZ)
    axes, orientation = if order === :XYZ
        (1,2,3), 1
    elseif order === :XZY
        (1,3,2), -1
    elseif order === :YXZ
        (2,1,3), -1
    elseif order === :YZX
        (2,3,1), 1
    elseif order === :ZXY
        (3,1,2), 1
    elseif order === :ZYX
        (3,2,1), -1
    else
        throw(ArgumentError("unknown Euler order :$order"))
    end
    a, b, c = axes
    r11 = mat4_get(matrix,a,a); r12 = mat4_get(matrix,a,b)
    r13 = mat4_get(matrix,a,c)
    r21 = mat4_get(matrix,b,a); r22 = mat4_get(matrix,b,b)
    r31 = mat4_get(matrix,c,a); r32 = mat4_get(matrix,c,b)
    # A signed axis permutation reduces every intrinsic order to XYZ. Keep
    # the small cosine explicitly; asin loses it near a gimbal position.
    cosine_middle = hypot(r11,r12)
    third = iszero(cosine_middle) ? zero(cosine_middle) : atan(-r12,r11)
    sine_third, cosine_third = sincos(third)
    # Recover the first angle from rows whose magnitude remains near one,
    # retaining the coupled phase even when the first row is almost singular.
    first = atan(r32*cosine_third+r31*sine_third,
                 r22*cosine_third+r21*sine_third)
    middle = atan(r13,cosine_middle)
    angles = ntuple(i -> orientation*(i==a ? first : i==b ? middle : third),3)
    return Euler(angles...,order)
end

"""
    euler_from_rotation_matrix(m, order=:XYZ)

Intrinsic Euler angles, in the given order, of the pure rotation in the
upper-left 3×3 block of `m` (three.js `Euler.setFromRotationMatrix`). When the
sine of the middle angle is within 1e-7 of ±1 (the middle angle within about
4.5e-4 radians of ±π/2), three.js sets one of the other angles to zero, which
only approximates `m`; this function instead returns coupled angles that
reproduce `m`, so the angles differ from three.js in that band.
"""
euler_from_rotation_matrix(m::Mat4, order::Symbol=:XYZ) =
    _rotation_matrix_to_euler(m, order)

"""
    euler_from_quaternion(q, order=:XYZ)

Intrinsic Euler angles of the unit quaternion `q` (three.js
`Euler.setFromQuaternion`), with the gimbal-lock behaviour of
[`euler_from_rotation_matrix`](@ref).
"""
euler_from_quaternion(q::Quaternion, order::Symbol=:XYZ) =
    _rotation_matrix_to_euler(quat_to_mat4(q), order)

# Orthonormal basis (u, v) spanning the plane perpendicular to unit vector w.
function _perp_basis(w::Vec3)
    ref = abs(w.y) < 0.99 ? Vec3(0.0, 1.0, 0.0) : Vec3(1.0, 0.0, 0.0)
    u = normalize(cross(ref, w))
    v = cross(w, u)
    return u, v
end

# ========================== Bounding volumes ==========================

struct Box3{T<:Real}
    min::Vec3{T}
    max::Vec3{T}
end
Box3() = Box3(Vec3(Inf, Inf, Inf), Vec3(-Inf, -Inf, -Inf))
# Mixed element types promote like the Vec3 and Ray constructors.
Box3(min::Vec3, max::Vec3) = Box3(_promote_vec3s(min, max)...)

function box3_expand_by_point(box::Box3, p::Vec3)
    Box3(
        Vec3(min(box.min.x, p.x), min(box.min.y, p.y), min(box.min.z, p.z)),
        Vec3(max(box.max.x, p.x), max(box.max.y, p.y), max(box.max.z, p.z))
    )
end

"""
    box3_is_empty(box)

`true` when `box` contains no point, i.e. some `max` component is below the
matching `min` component (three.js `Box3.isEmpty`). `Box3()` is empty.
"""
box3_is_empty(box::Box3) =
    box.max.x < box.min.x || box.max.y < box.min.y || box.max.z < box.min.z

# (a + b) / 2 as three.js computes it; halve first only when the sum overflows.
# Integer bounds are summed as floats because an integer sum wraps silently.
@inline function _box3_midpoint(a, b)
    a isa Integer && return (float(a) + float(b)) / 2
    sum = a + b
    isfinite(_primal_value(sum)) && return sum / 2
    return a / 2 + b / 2
end

"""
    box3_center(box)

Center of `box`, or the origin for an empty box (three.js `Box3.getCenter`).
Unlike three.js, a finite box whose `min + max` overflows still has a finite
center.
"""
function box3_center(box::Box3)
    if box3_is_empty(box)
        z = zero(box.min.x) / 2
        return Vec3(z, z, z)
    end
    return Vec3(_box3_midpoint(box.min.x, box.max.x),
                _box3_midpoint(box.min.y, box.max.y),
                _box3_midpoint(box.min.z, box.max.z))
end

"""
    box3_size(box)

Extent `max - min` of `box`, or the zero vector for an empty box (three.js
`Box3.getSize`).
"""
function box3_size(box::Box3)
    if box3_is_empty(box)
        z = zero(box.min.x)
        return Vec3(z, z, z)
    end
    return box.max - box.min
end

"""
    box3_union(a, b)

Smallest box containing both `a` and `b` (three.js `Box3.union`).
"""
function box3_union(a::Box3, b::Box3)
    return Box3(
        Vec3(min(a.min.x, b.min.x), min(a.min.y, b.min.y), min(a.min.z, b.min.z)),
        Vec3(max(a.max.x, b.max.x), max(a.max.y, b.max.y), max(a.max.z, b.max.z)))
end

"""
    box3_intersect(a, b)

Overlap of `a` and `b` (three.js `Box3.intersect`). Disjoint boxes give the
empty box with `+Inf` minimum and `-Inf` maximum, like three.js `makeEmpty`;
integer boxes, which cannot hold infinities, return the empty overlap itself.
"""
function box3_intersect(a::Box3, b::Box3)
    result = Box3(
        Vec3(max(a.min.x, b.min.x), max(a.min.y, b.min.y), max(a.min.z, b.min.z)),
        Vec3(min(a.max.x, b.max.x), min(a.max.y, b.max.y), min(a.max.z, b.max.z)))
    box3_is_empty(result) || return result
    # three.js makeEmpty() uses ±Infinity, which integers cannot hold; an
    # integer box stays the (already empty) overlap.
    result.min.x isa Integer && return result
    inf = oftype(result.min.x, Inf)
    return Box3(Vec3(inf, inf, inf), Vec3(-inf, -inf, -inf))
end

"""
    box3_contains_point(box, p)

`true` when `p` lies inside or on the boundary of `box` (three.js
`Box3.containsPoint`).
"""
box3_contains_point(box::Box3, p::Vec3) =
    # three.js's conjunction of >=/<= tests, so a NaN coordinate is outside.
    p.x >= box.min.x && p.x <= box.max.x &&
    p.y >= box.min.y && p.y <= box.max.y &&
    p.z >= box.min.z && p.z <= box.max.z

"""
    box3_intersects_box(a, b)

`true` when `a` and `b` overlap, including touching faces (three.js
`Box3.intersectsBox`).
"""
box3_intersects_box(a::Box3, b::Box3) =
    # three.js's conjunction of >=/<= tests, so a NaN bound never overlaps.
    b.max.x >= a.min.x && b.min.x <= a.max.x &&
    b.max.y >= a.min.y && b.min.y <= a.max.y &&
    b.max.z >= a.min.z && b.min.z <= a.max.z

"""
    box3_apply_matrix4(box, m)

Axis-aligned box around the eight corners of `box` transformed by `m` with
`mat4_transform_point`; an empty box stays unchanged (three.js
`Box3.applyMatrix4`).
"""
function box3_apply_matrix4(box::Box3, m::Mat4)
    if box3_is_empty(box)
        # Same element type as mat4_transform_point results.
        R = typeof(zero(eltype(m.e)) * zero(box.min.x) / one(eltype(m.e)))
        return Box3(convert(Vec3{R}, box.min), convert(Vec3{R}, box.max))
    end
    lo, hi = box.min, box.max
    p = mat4_transform_point(m, lo)
    result = Box3(p, p)
    result = box3_expand_by_point(result, mat4_transform_point(m, Vec3(lo.x, lo.y, hi.z)))
    result = box3_expand_by_point(result, mat4_transform_point(m, Vec3(lo.x, hi.y, lo.z)))
    result = box3_expand_by_point(result, mat4_transform_point(m, Vec3(lo.x, hi.y, hi.z)))
    result = box3_expand_by_point(result, mat4_transform_point(m, Vec3(hi.x, lo.y, lo.z)))
    result = box3_expand_by_point(result, mat4_transform_point(m, Vec3(hi.x, lo.y, hi.z)))
    result = box3_expand_by_point(result, mat4_transform_point(m, Vec3(hi.x, hi.y, lo.z)))
    return box3_expand_by_point(result, mat4_transform_point(m, hi))
end

struct BoundingSphere{T<:Real}
    center::Vec3{T}
    radius::T
end
function BoundingSphere(center::Vec3, radius::Real)
    T = promote_type(_vec3_eltype(center), typeof(radius))
    return BoundingSphere{T}(convert(Vec3{T}, center), convert(T, radius))
end

struct Ray{T<:Real}
    origin::Vec3{T}
    direction::Vec3{T}
end
Ray(origin::Vec3, direction::Vec3) =
    Ray(Vec3(promote(origin.x, direction.x)[1],
             promote(origin.y, direction.y)[1],
             promote(origin.z, direction.z)[1]),
        Vec3(promote(origin.x, direction.x)[2],
             promote(origin.y, direction.y)[2],
             promote(origin.z, direction.z)[2]))

struct Plane{T<:Real}
    normal::Vec3{T}
    constant::T
end
function Plane(normal::Vec3, constant::Real)
    T = promote_type(_vec3_eltype(normal), typeof(constant))
    return Plane{T}(convert(Vec3{T}, normal), convert(T, constant))
end

# Signed distance from a plane (a·x + d = 0) to a point; >0 on the normal side.
function plane_distance_to_point(p::Plane, pt::Vec3)
    projected = dot(p.normal, pt)
    result = projected + p.constant
    if result isa AbstractFloat &&
       !_float_dot_clearly_accurate(
           result, max(abs(projected), abs(p.constant)), 2) &&
       isfinite(p.normal.x) && isfinite(p.normal.y) &&
       isfinite(p.normal.z) && isfinite(p.constant) &&
       isfinite(pt.x) && isfinite(pt.y) && isfinite(pt.z) &&
       _float_dot_needs_fallback(
           result,
           max(abs(projected), abs(p.constant)),
           !iszero(projected) || !iszero(p.constant),
           2,
       )
        return _stable_float_plane_distance(p, pt)
    end
    return result
end

# ========================== Quaternion slerp / setFromUnitVectors ==========================

quat_dot(a::Quaternion, b::Quaternion) = a.x*b.x + a.y*b.y + a.z*b.z + a.w*b.w

"""
    quat_slerp(a, b, t)

Spherical linear interpolation between unit quaternions along the shorter arc
(matches three.js `Quaternion.slerp`). `t=0` gives `a`, `t=1` gives `b`.
"""
function quat_slerp(a::Quaternion, b::Quaternion, t)
    d = quat_dot(a, b)
    if d < 0                       # take the shorter arc
        b = Quaternion(-b.x, -b.y, -b.z, -b.w); d = -d
    end
    if d >= 0.9995                 # nearly parallel: nlerp to avoid division by ~0
        q = Quaternion(a.x + t*(b.x-a.x), a.y + t*(b.y-a.y),
                       a.z + t*(b.z-a.z), a.w + t*(b.w-a.w))
        return quat_normalize(q)
    end
    θ0 = acos(clamp(d, -one(d), one(d)))
    sinθ0 = sin(θ0)
    θ = θ0 * t
    s0 = sin(θ0 - θ) / sinθ0
    s1 = sin(θ) / sinθ0
    Quaternion(s0*a.x + s1*b.x, s0*a.y + s1*b.y, s0*a.z + s1*b.z, s0*a.w + s1*b.w)
end

"""
    quat_from_unit_vectors(from, to)

Quaternion rotating unit vector `from` onto unit vector `to`
(three.js `Quaternion.setFromUnitVectors`). Handles the antiparallel case.
"""
function quat_from_unit_vectors(from::Vec3, to::Vec3)
    f = normalize(from); t = normalize(to)
    r = dot(f, t) + 1
    if r < 1e-8                    # opposite vectors: rotate π about an axis ⟂ f
        if abs(f.x) > abs(f.z)
            q = Quaternion(-f.y, f.x, zero(f.x), zero(f.x))
        else
            q = Quaternion(zero(f.x), -f.z, f.y, zero(f.x))
        end
    else
        c = cross(f, t)
        q = Quaternion(c.x, c.y, c.z, r)
    end
    quat_normalize(q)
end

"""
    quat_from_axis_angle(axis, angle)

Quaternion rotating by `angle` radians about `axis` (three.js
`Quaternion.setFromAxisAngle`). As in three.js, `axis` is used as given and
should have unit length.
"""
function quat_from_axis_angle(axis::Vec3, angle::Real)
    half_angle = angle / 2
    s = sin(half_angle)
    return Quaternion(axis.x * s, axis.y * s, axis.z * s, cos(half_angle))
end

"""
    quat_conjugate(q)

Quaternion with the vector part negated (three.js `Quaternion.conjugate`). For
a unit quaternion this is the inverse rotation.
"""
quat_conjugate(q::Quaternion) = Quaternion(-q.x, -q.y, -q.z, q.w)

"""
    quat_invert(q)

Inverse rotation of the unit quaternion `q` (three.js `Quaternion.invert`,
which returns the conjugate and assumes unit length).
"""
quat_invert(q::Quaternion) = quat_conjugate(q)

"""
    quat_angle_to(a, b)

Angle in radians, in `[0, π]`, of the rotation between unit quaternions `a`
and `b` (three.js `Quaternion.angleTo`).
"""
function quat_angle_to(a::Quaternion, b::Quaternion)
    d = quat_dot(a, b)
    return 2 * acos(abs(clamp(d, -one(d), one(d))))
end

"""
    quat_rotate_towards(a, b, step)

Rotate unit quaternion `a` towards `b` by at most `step` radians, reaching the
rotation of `b` (as `b` or `-b`, along the shorter arc) when the remaining angle
is not larger than `step` (three.js `Quaternion.rotateTowards`).
"""
function quat_rotate_towards(a::Quaternion, b::Quaternion, step::Real)
    angle = quat_angle_to(a, b)
    if iszero(angle)
        # three.js returns `a` unchanged; give it the element type of the
        # slerp branch so the result type does not depend on the value.
        R = promote_type(typeof(a.x), typeof(angle), typeof(step))
        return convert(Quaternion{R}, a)
    end
    return quat_slerp(a, b, min(one(angle), step / angle))
end

"""
    quat_rotate_vector(q, v)

Rotate `v` by the unit quaternion `q` (three.js `Vector3.applyQuaternion`).
"""
function quat_rotate_vector(q::Quaternion, v::Vec3)
    # t = 2 q.xyz × v; v' = v + q.w t + q.xyz × t, in three.js's order.
    tx = 2 * (q.y * v.z - q.z * v.y)
    ty = 2 * (q.z * v.x - q.x * v.z)
    tz = 2 * (q.x * v.y - q.y * v.x)
    return Vec3(v.x + q.w * tx + q.y * tz - q.z * ty,
                v.y + q.w * ty + q.z * tx - q.x * tz,
                v.z + q.w * tz + q.x * ty - q.y * tx)
end

# ========================== Triangle ==========================

struct Triangle{T<:Real}
    a::Vec3{T}
    b::Vec3{T}
    c::Vec3{T}
end
Triangle(a::Vec3, b::Vec3, c::Vec3) = Triangle(_promote_vec3s(a, b, c)...)

@inline _vec3_max_abs(v::Vec3) =
    max(max(abs(v.x), abs(v.y)), abs(v.z))

@inline function _triangle_axis_edges(a, b, c)
    scale = max(abs(_primal_value(a)), abs(_primal_value(b)), abs(_primal_value(c)))
    # A zero coordinate axis still has edge derivatives when vertices move.
    iszero(scale) && return (b - a) / one(scale), (c - a) / one(scale), one(scale)
    ab, ac = b - a, c - a
    return (isfinite(_primal_value(ab)) ? ab / scale : b / scale - a / scale),
           (isfinite(_primal_value(ac)) ? ac / scale : c / scale - a / scale), scale
end

@inline function _triangle_scaled_cross(tri::Triangle)
    abx, acx, sx = _triangle_axis_edges(tri.a.x, tri.b.x, tri.c.x)
    aby, acy, sy = _triangle_axis_edges(tri.a.y, tri.b.y, tri.c.y)
    abz, acz, sz = _triangle_axis_edges(tri.a.z, tri.b.z, tri.c.z)
    # Each minor is computed after scaling its two coordinate axes
    # independently. This preserves thin triangles whose axes differ by
    # hundreds of orders of magnitude.
    nx = aby * acz - abz * acy
    ny = abz * acx - abx * acz
    nz = abx * acy - aby * acx
    return nx, ny, nz, sx, sy, sz
end

@inline _triangle_cross_logmag(minor, scale1, scale2) =
    log(abs(minor)) + log(scale1) + log(scale2)

@inline function _triangle_rescale_minor(minor, scale1, scale2, logscale)
    exponent = log(scale1) + log(scale2) - logscale
    factor = exp(exponent)
    if isfinite(factor) && !iszero(factor)
        return minor * factor
    end
    # An IEEE axis-scale ratio divided by a nonzero minor can exceed the
    # scalar range. Five stages keep each individual factor representable.
    factor = exp(exponent / 5)
    return ((((minor * factor) * factor) * factor) * factor) * factor
end

function _triangle_cross_direction_and_logscale(tri::Triangle)
    nx, ny, nz, sx, sy, sz = _triangle_scaled_cross(tri)
    px, py, pz = _primal_value(nx), _primal_value(ny), _primal_value(nz)
    has_x, has_y, has_z = !iszero(px), !iszero(py), !iszero(pz)
    if !(has_x || has_y || has_z)
        z = zero(nx + ny + nz)
        return Vec3(z, z, z), z, false
    end
    # Select a primal reference magnitude, then retain every component's AD
    # dependence through linear scaling, including components whose value is 0.
    logscale = has_x ? _triangle_cross_logmag(px, sy, sz) :
        has_y ? _triangle_cross_logmag(py, sx, sz) : _triangle_cross_logmag(pz, sx, sy)
    has_y && (logscale = max(logscale, _triangle_cross_logmag(py, sx, sz)))
    has_z && (logscale = max(logscale, _triangle_cross_logmag(pz, sx, sy)))
    scaled = Vec3(_triangle_rescale_minor(nx, sy, sz, logscale),
                  _triangle_rescale_minor(ny, sx, sz, logscale),
                  _triangle_rescale_minor(nz, sx, sy, logscale))
    return scaled, oftype(scaled.x, logscale), true
end

function triangle_normal(tri::Triangle)
    direction, _, nondegenerate =
        _triangle_cross_direction_and_logscale(tri)
    nondegenerate || return direction
    return normalize(direction)
end

@inline function _float_product_representation(a::T, b::T) where {T<:AbstractFloat}
    (iszero(a) || iszero(b)) && return zero(T), 0, false
    ma, ea = frexp(a)
    mb, eb = frexp(b)
    m, correction = frexp(ma * mb)
    return m, ea + eb + correction, true
end

struct _FloatRepresentation{T<:AbstractFloat}
    mantissa::T
    exponent::Int
    nonzero::Bool
end

# frexp(::BigFloat) returns a Clong exponent, which is Int32 on Windows.
_FloatRepresentation(mantissa::T, exponent::Integer, nonzero::Bool) where {T<:AbstractFloat} =
    _FloatRepresentation{T}(mantissa, Int(exponent), nonzero)

@inline _float_zero_representation(::Type{T}) where {T<:AbstractFloat} =
    _FloatRepresentation(zero(T), 0, false)

@inline function _float_value_representation(value::T) where {T<:AbstractFloat}
    iszero(value) && return _float_zero_representation(T)
    mantissa, exponent = frexp(value)
    return _FloatRepresentation(mantissa, exponent, true)
end

@inline function _float_difference_representation(
        value1::T, value2::T) where {T<:AbstractFloat}
    difference, scale, nonzero = _axis_difference(value1, value2)
    nonzero || return _float_zero_representation(T)
    mantissa, exponent, nonzero =
        _float_product_representation(difference, scale)
    return _FloatRepresentation(mantissa, exponent, nonzero)
end

@inline function _float_representation_add(
        a::_FloatRepresentation{T},
        b::_FloatRepresentation{T}) where {T<:AbstractFloat}
    a.nonzero || return b
    b.nonzero || return a
    exponent = max(a.exponent, b.exponent)
    value = ldexp(a.mantissa, a.exponent - exponent) +
            ldexp(b.mantissa, b.exponent - exponent)
    iszero(value) && return _float_zero_representation(T)
    mantissa, correction = frexp(value)
    return _FloatRepresentation(mantissa, exponent + correction, true)
end

@inline _float_representation_precedes(a::_FloatRepresentation,
                                       b::_FloatRepresentation) =
    a.nonzero && (!b.nonzero || a.exponent >= b.exponent)

@inline function _float_representation_sum4(a, b, c, d)
    !_float_representation_precedes(a, b) && ((a, b) = (b, a))
    !_float_representation_precedes(c, d) && ((c, d) = (d, c))
    !_float_representation_precedes(a, c) && ((a, c) = (c, a))
    !_float_representation_precedes(b, d) && ((b, d) = (d, b))
    !_float_representation_precedes(b, c) && ((b, c) = (c, b))
    result = _float_representation_add(a, b)
    result = _float_representation_add(result, c)
    return _float_representation_add(result, d)
end

@inline _float_representation_negate(a::_FloatRepresentation{T}) where
        {T<:AbstractFloat} =
    _FloatRepresentation(-a.mantissa, a.exponent, a.nonzero)

@inline function _float_representation_multiply(
        a::_FloatRepresentation{T},
        b::_FloatRepresentation{T}) where {T<:AbstractFloat}
    (a.nonzero && b.nonzero) || return _float_zero_representation(T)
    mantissa, correction = frexp(a.mantissa * b.mantissa)
    return _FloatRepresentation(
        mantissa, a.exponent + b.exponent + correction, true)
end

@inline function _float_representation_value(
        value::_FloatRepresentation{T}) where {T<:AbstractFloat}
    value.nonzero || return zero(T)
    return ldexp(value.mantissa, value.exponent)
end

@inline function _stable_float_lerp_fallback(
        a::AbstractFloat, b::AbstractFloat, t::Real)
    a, b, t = promote(a, b, t)
    # `muladd` is permitted to remain as separate multiply/add operations at
    # low optimization levels, which loses the finite result when the product
    # overflows before cancellation. `fma` requires the single-rounding
    # operation on every compiler path.
    return fma(t, b - a, a)
end

@inline function _float_representation_cross(a, b)
    return (
        _float_representation_add(
            _float_representation_multiply(a[2], b[3]),
            _float_representation_negate(
                _float_representation_multiply(a[3], b[2]))),
        _float_representation_add(
            _float_representation_multiply(a[3], b[1]),
            _float_representation_negate(
                _float_representation_multiply(a[1], b[3]))),
        _float_representation_add(
            _float_representation_multiply(a[1], b[2]),
            _float_representation_negate(
                _float_representation_multiply(a[2], b[1]))),
    )
end

@inline function _float_representation_dot(a, b)
    xy = _float_representation_add(
        _float_representation_multiply(a[1], b[1]),
        _float_representation_multiply(a[2], b[2]),
    )
    return _float_representation_add(
        xy, _float_representation_multiply(a[3], b[3]))
end

@inline function _float_representation_dot4(a, b)
    return _float_representation_sum4(
        _float_representation_multiply(a[1], b[1]),
        _float_representation_multiply(a[2], b[2]),
        _float_representation_multiply(a[3], b[3]),
        _float_representation_multiply(a[4], b[4]),
    )
end

@inline function _stable_float_components(a::Vec3, b::Vec3)
    ax, ay, az, bx, by, bz = promote(
        a.x, a.y, a.z, b.x, b.y, b.z)
    return (
        (
            _float_value_representation(ax),
            _float_value_representation(ay),
            _float_value_representation(az),
        ),
        (
            _float_value_representation(bx),
            _float_value_representation(by),
            _float_value_representation(bz),
        ),
    )
end

# Cheap sufficient test that `_float_dot_needs_fallback` is false: a finite
# sum larger than its cancellation bound cannot need the fallback (when the
# largest product is zero the sum is zero and this test fails). Evaluating it
# before the input finiteness checks leaves each fallback decision unchanged.
@inline _float_dot_clearly_accurate(result::T, largest_product,
                                    term_count::Int) where {T<:AbstractFloat} =
    isfinite(result) & (abs(result) > largest_product * ((2 * term_count) * eps(T)))

@inline function _float_dot_needs_fallback(
        result::T, largest_product, has_nonzero_input_product::Bool,
        term_count::Int) where {T<:AbstractFloat}
    isfinite(result) || return true
    iszero(largest_product) && return has_nonzero_input_product
    tolerance = (2 * term_count) * eps(T)
    return abs(result) <= largest_product * tolerance
end

@inline function _float_two_sum_error(a, b, result)
    residual = result - a
    return (a - (result - residual)) + (b - residual)
end

@inline function _float_product_difference(a, b, c, d)
    product1 = a * b
    product2 = c * d
    result = product1 - product2
    if result isa AbstractFloat &&
       !_float_dot_clearly_accurate(
           result, max(abs(product1), abs(product2)), 2) &&
       isfinite(a) && isfinite(b) && isfinite(c) && isfinite(d) &&
       _float_dot_needs_fallback(
           result,
           max(abs(product1), abs(product2)),
           (!iszero(a) && !iszero(b)) ||
           (!iszero(c) && !iszero(d)),
           2,
       )
        return _stable_float_product_difference(a, b, c, d)
    end
    return result
end

@noinline function _stable_float_product_difference(a, b, c, d)
    a, b, c, d = promote(a, b, c, d)
    product1 = a * b
    product2 = c * d
    result = product1 - product2
    products_representable =
        !(iszero(product1) && !iszero(a) && !iszero(b)) &&
        !(iszero(product2) && !iszero(c) && !iszero(d))
    if products_representable &&
       isfinite(product1) && isfinite(product2) && isfinite(result)
        correction =
            fma(a, b, -product1) -
            fma(c, d, -product2) +
            _float_two_sum_error(product1, -product2, result)
        return result + correction
    end
    difference = _float_representation_add(
        _float_representation_multiply(
            _float_value_representation(a),
            _float_value_representation(b)),
        _float_representation_negate(
            _float_representation_multiply(
                _float_value_representation(c),
                _float_value_representation(d))),
    )
    return _float_representation_value(difference)
end

@noinline function _stable_float_dot(a::Vec3, b::Vec3)
    ax, ay, az, bx, by, bz = promote(
        a.x, a.y, a.z, b.x, b.y, b.z)
    product_x = ax * bx
    product_y = ay * by
    product_z = az * bz
    partial = product_x + product_y
    result = partial + product_z
    products_representable =
        !(iszero(product_x) && !iszero(ax) && !iszero(bx)) &&
        !(iszero(product_y) && !iszero(ay) && !iszero(by)) &&
        !(iszero(product_z) && !iszero(az) && !iszero(bz))
    if products_representable &&
       isfinite(product_x) && isfinite(product_y) &&
       isfinite(product_z) && isfinite(partial) && isfinite(result)
        correction =
            fma(ax, bx, -product_x) +
            fma(ay, by, -product_y) +
            fma(az, bz, -product_z) +
            _float_two_sum_error(product_x, product_y, partial) +
            _float_two_sum_error(partial, product_z, result)
        return result + correction
    end
    a_representation, b_representation =
        _stable_float_components(a, b)
    products = (
        _float_representation_multiply(
            a_representation[1], b_representation[1]),
        _float_representation_multiply(
            a_representation[2], b_representation[2]),
        _float_representation_multiply(
            a_representation[3], b_representation[3]),
    )
    return _float_representation_value(
        _float_representation_sum4(
            products[1], products[2], products[3],
            _float_zero_representation(typeof(ax))))
end

@noinline function _stable_float_dot(a::Vec2, b::Vec2)
    ax, ay, bx, by = promote(a.x, a.y, b.x, b.y)
    product_x = ax * bx
    product_y = ay * by
    result = product_x + product_y
    products_representable =
        !(iszero(product_x) && !iszero(ax) && !iszero(bx)) &&
        !(iszero(product_y) && !iszero(ay) && !iszero(by))
    if products_representable &&
       isfinite(product_x) && isfinite(product_y) && isfinite(result)
        correction =
            fma(ax, bx, -product_x) +
            fma(ay, by, -product_y) +
            _float_two_sum_error(product_x, product_y, result)
        return result + correction
    end
    return _float_representation_value(
        _float_representation_add(
            _float_representation_multiply(
                _float_value_representation(ax),
                _float_value_representation(bx)),
            _float_representation_multiply(
                _float_value_representation(ay),
                _float_value_representation(by)),
        ),
    )
end

@inline function _stable_float_mat4_row_representation(
        m::Mat4, row::Int, v::Vec4)
    m1, m2, m3, m4, x, y, z, w = promote(
        mat4_get(m, row, 1), mat4_get(m, row, 2),
        mat4_get(m, row, 3), mat4_get(m, row, 4),
        v.x, v.y, v.z, v.w,
    )
    matrix_row = (
        _float_value_representation(m1),
        _float_value_representation(m2),
        _float_value_representation(m3),
        _float_value_representation(m4),
    )
    vector = (
        _float_value_representation(x),
        _float_value_representation(y),
        _float_value_representation(z),
        _float_value_representation(w),
    )
    return _float_representation_dot4(matrix_row, vector)
end

@noinline function _stable_float_mat4_row(m::Mat4, row::Int, v::Vec4)
    return _float_representation_value(
        _stable_float_mat4_row_representation(m, row, v))
end

@noinline function _stable_float_mat4_transform_point(m::Mat4, p::Vec3)
    homogeneous = Vec4(p.x, p.y, p.z, one(p.x))
    x = _stable_float_mat4_row_representation(m, 1, homogeneous)
    y = _stable_float_mat4_row_representation(m, 2, homogeneous)
    z = _stable_float_mat4_row_representation(m, 3, homogeneous)
    w = _stable_float_mat4_row_representation(m, 4, homogeneous)
    result = Vec3(
        _float_representation_ratio(x, w),
        _float_representation_ratio(y, w),
        _float_representation_ratio(z, w),
    )
    return result, w.nonzero
end

@noinline function _stable_float_plane_distance(p::Plane, pt::Vec3)
    nx, ny, nz, constant, x, y, z = promote(
        p.normal.x, p.normal.y, p.normal.z, p.constant,
        pt.x, pt.y, pt.z,
    )
    result = _float_representation_sum4(
        _float_representation_multiply(
            _float_value_representation(nx),
            _float_value_representation(x)),
        _float_representation_multiply(
            _float_value_representation(ny),
            _float_value_representation(y)),
        _float_representation_multiply(
            _float_value_representation(nz),
            _float_value_representation(z)),
        _float_value_representation(constant),
    )
    return _float_representation_value(result)
end

@inline _float_vector_difference(a::Vec3{T}, b::Vec3{T}) where
        {T<:AbstractFloat} = (
    _float_difference_representation(a.x, b.x),
    _float_difference_representation(a.y, b.y),
    _float_difference_representation(a.z, b.z),
)

@inline function _float_representation_ratio(
        numerator::_FloatRepresentation{T},
        denominator::_FloatRepresentation{T}) where {T<:AbstractFloat}
    numerator.nonzero || return zero(T)
    denominator.nonzero || return T(NaN)
    return ldexp(
        numerator.mantissa / denominator.mantissa,
        numerator.exponent - denominator.exponent,
    )
end

function triangle_normal(tri::Triangle{T}) where {T<:AbstractFloat}
    normal = _float_representation_cross(
        _float_vector_difference(tri.a, tri.b),
        _float_vector_difference(tri.a, tri.c),
    )
    return _float_representation_unit(normal, Vec3(zero(T), zero(T), zero(T)))
end

function _float_representation_unit(normal::NTuple{3,_FloatRepresentation{T}},
                                    fallback::Vec3) where {T<:AbstractFloat}
    has_x = normal[1].nonzero
    has_y = normal[2].nonzero
    has_z = normal[3].nonzero
    (has_x || has_y || has_z) || return fallback
    exponent = has_x ? normal[1].exponent :
               (has_y ? normal[2].exponent : normal[3].exponent)
    has_y && normal[2].exponent > exponent &&
        (exponent = normal[2].exponent)
    has_z && normal[3].exponent > exponent &&
        (exponent = normal[3].exponent)
    direction = Vec3(
        has_x ? ldexp(
            normal[1].mantissa, normal[1].exponent - exponent) : zero(T),
        has_y ? ldexp(
            normal[2].mantissa, normal[2].exponent - exponent) : zero(T),
        has_z ? ldexp(
            normal[3].mantissa, normal[3].exponent - exponent) : zero(T),
    )
    return normalize(direction)
end

function triangle_area(tri::Triangle)
    direction, logscale, nondegenerate =
        _triangle_cross_direction_and_logscale(tri)
    nondegenerate || return zero(logscale)
    # `direction` is the true cross product divided by `exp(logscale)`.
    # Keeping the scale logarithmic prevents premature overflow/underflow when
    # different coordinate axes have radically different magnitudes.
    return exp(logscale + log(norm(direction)) - log(2))
end

function triangle_area(tri::Triangle{T}) where {T<:AbstractFloat}
    normal = _float_representation_cross(
        _float_vector_difference(tri.a, tri.b),
        _float_vector_difference(tri.a, tri.c),
    )
    squared_norm = _float_representation_dot(normal, normal)
    squared_norm.nonzero || return zero(T)
    mantissa = squared_norm.mantissa
    exponent = squared_norm.exponent
    if isodd(exponent)
        mantissa *= 2
        exponent -= 1
    end
    # sqrt(m * 2^e) / 2 = sqrt(m) * 2^(e/2 - 1), with the
    # exponent kept integral so no intermediate cross component must fit in T.
    return ldexp(sqrt(mantissa), div(exponent, 2) - 1)
end

@inline function _mean3_scaled(a, b, c)
    # The zero mean is still linear in every input; bypass scale selection
    # without discarding AD derivatives or dividing by a zero-valued scale.
    if iszero(_primal_value(a)) && iszero(_primal_value(b)) && iszero(_primal_value(c))
        return (a + b + c) / 3
    end
    scale = max(max(abs(a), abs(b)), abs(c))
    iszero(_primal_value(scale)) && return zero(a) / one(a)
    return ((a / scale + b / scale + c / scale) / 3) * scale
end

@inline _mean3_vec3(a::Vec3, b::Vec3, c::Vec3) = Vec3(
    _mean3_scaled(a.x, b.x, c.x),
    _mean3_scaled(a.y, b.y, c.y),
    _mean3_scaled(a.z, b.z, c.z),
)

triangle_centroid(tri::Triangle) =
    _mean3_vec3(tri.a, tri.b, tri.c)

"""Barycentric coordinates `(u,v,w)` of `p` relative to the triangle plane."""
function triangle_barycentric(tri::Triangle, p::Vec3)
    scale = max(
        max(_vec3_max_abs(tri.a), _vec3_max_abs(tri.b)),
        _vec3_max_abs(tri.c),
    )
    if iszero(_primal_value(scale))
        z = zero(tri.a.x + p.x) / one(tri.a.x + p.x)
        return Vec3(z, z, z)
    end
    a = tri.a / scale
    v0 = tri.b / scale - a
    v1 = tri.c / scale - a
    v2 = p / scale - a
    d00 = dot(v0, v0)
    d01 = dot(v0, v1)
    d11 = dot(v1, v1)
    d20 = dot(v2, v0)
    d21 = dot(v2, v1)
    denominator = d00 * d11 - d01 * d01
    if iszero(denominator)
        z = zero(denominator)
        return Vec3(z, z, z)
    end
    v = (d11 * d20 - d01 * d21) / denominator
    w = (d00 * d21 - d01 * d20) / denominator
    Vec3(one(v) - v - w, v, w)
end

function triangle_barycentric(
        tri::Triangle{T}, p::Vec3{T}) where {T<:AbstractFloat}
    edge_b = _float_vector_difference(tri.a, tri.b)
    edge_c = _float_vector_difference(tri.a, tri.c)
    offset = _float_vector_difference(tri.a, p)
    normal = _float_representation_cross(edge_b, edge_c)
    denominator = _float_representation_dot(normal, normal)
    if !denominator.nonzero
        return Vec3(zero(T), zero(T), zero(T))
    end
    numerator_v = _float_representation_dot(
        _float_representation_cross(offset, edge_c), normal)
    numerator_w = _float_representation_dot(
        _float_representation_cross(edge_b, offset), normal)
    v = _float_representation_ratio(numerator_v, denominator)
    w = _float_representation_ratio(numerator_w, denominator)
    return Vec3(one(T) - v - w, v, w)
end

function triangle_contains_point(tri::Triangle, p::Vec3; atol=1e-9)
    bc = triangle_barycentric(tri, p)
    # `triangle_barycentric` uses the zero vector as its finite sentinel for a
    # degenerate triangle.  A zero-area triangle has no interior,
    # so do not let that sentinel satisfy the component-wise containment test.
    iszero(bc.x) && iszero(bc.y) && iszero(bc.z) && return false
    bc.x >= -atol && bc.y >= -atol && bc.z >= -atol
end

# ========================== Line3 ==========================
# `finish` denotes the segment end (`end` is a reserved word in Julia).

struct Line3{T<:Real}
    start::Vec3{T}
    finish::Vec3{T}
end
Line3(start::Vec3, finish::Vec3) = Line3(_promote_vec3s(start, finish)...)

line3_delta(l::Line3)  = l.finish - l.start
line3_length(l::Line3) = norm(line3_delta(l))

@inline function _stable_midpoint(a, b)
    # A half in the operands' own float type, so Float32 stays Float32.
    return _stable_lerp(a, b, one(float(promote_type(typeof(a), typeof(b)))) / 2)
end

line3_center(l::Line3) = Vec3(
    _stable_midpoint(l.start.x, l.finish.x),
    _stable_midpoint(l.start.y, l.finish.y),
    _stable_midpoint(l.start.z, l.finish.z),
)

line3_at(l::Line3, t) = Vec3(
    _stable_lerp(l.start.x, l.finish.x, t),
    _stable_lerp(l.start.y, l.finish.y, t),
    _stable_lerp(l.start.z, l.finish.z, t),
)

@inline function _axis_difference(value1, value2)
    direct = value2 - value1
    if isfinite(direct) && !iszero(direct)
        return direct, one(direct), true
    elseif iszero(direct) && value1 == value2
        return direct, one(direct), false
    end

    # Only scale when direct subtraction overflowed (or an exotic numeric type
    # rounded distinct values to zero). For nearby IEEE floats, subtraction is
    # exact by Sterbenz's lemma; normalizing first would round away the true ulp.
    scale = max(abs(value1), abs(value2))
    iszero(_primal_value(scale)) && return zero(value1), scale, false
    difference = value2 / scale - value1 / scale
    iszero(difference) && return difference, scale, false
    return difference, scale, true
end

@inline function _difference_divided_by(a::Vec3, b::Vec3,
                                        difference::Vec3, scale)
    return Vec3(
        isfinite(_primal_value(difference.x)) ? difference.x / scale :
            b.x / scale - a.x / scale,
        isfinite(_primal_value(difference.y)) ? difference.y / scale :
            b.y / scale - a.y / scale,
        isfinite(_primal_value(difference.z)) ? difference.z / scale :
            b.z / scale - a.z / scale)
end

@inline function _difference_direction_and_scale(a::Vec3, b::Vec3)
    difference = b - a
    # A primal reference scale keeps zero-component derivatives in the vector.
    scale = max(abs(_primal_value(difference.x)),
                abs(_primal_value(difference.y)),
                abs(_primal_value(difference.z)))
    if iszero(scale)
        return difference, one(scale), false
    end
    if !isfinite(scale)
        # Only overflowing differences require scaling the finite endpoints.
        scale = max(abs(_primal_value(a.x)), abs(_primal_value(a.y)),
                    abs(_primal_value(a.z)), abs(_primal_value(b.x)),
                    abs(_primal_value(b.y)), abs(_primal_value(b.z)))
    end
    return _difference_divided_by(a, b, difference, scale), scale, true
end

@inline function _difference_direction_and_logscale(a::Vec3, b::Vec3)
    scaled, scale, nonzero = _difference_direction_and_scale(a, b)
    if !nonzero
        z = zero(scaled.x + scaled.y + scaled.z)
        return Vec3(z, z, z), z, false
    end
    return scaled, oftype(scaled.x, log(scale)), true
end

@inline function _direction_between(a::Vec3, b::Vec3)
    direction = b - a
    if isfinite(direction.x) &&
       isfinite(direction.y) &&
       isfinite(direction.z)
        return normalize(direction)
    end
    if isfinite(a.x) && isfinite(a.y) && isfinite(a.z) &&
       isfinite(b.x) && isfinite(b.y) && isfinite(b.z)
        scaled, _, nonzero =
            _difference_direction_and_logscale(a, b)
        nonzero && return normalize(scaled)
    end
    return normalize(direction)
end

"""Parameter `t` of the point on the line/segment closest to `p`."""
function line3_closest_point_parameter(l::Line3, p::Vec3; clamp_to_segment=true)
    direction, direction_scale, nondegenerate =
        _difference_direction_and_scale(l.start, l.finish)
    nondegenerate || return zero(p.x) / one(l.start.x + l.finish.x + p.x)
    denominator = dot(direction, direction)
    # A common scale evaluates the projection directly, including its AD
    # derivative at coincident or perpendicular query points.
    offset = _difference_divided_by(l.start, p, p - l.start, direction_scale)
    if isfinite(_primal_value(offset.x)) && isfinite(_primal_value(offset.y)) &&
       isfinite(_primal_value(offset.z))
        parameter = dot(offset, direction) / denominator
        if isfinite(_primal_value(parameter))
            return clamp_to_segment ?
                clamp(parameter, zero(parameter), one(parameter)) : parameter
        end
    end

    offset, offset_scale, _ = _difference_direction_and_scale(l.start, p)
    ratio = dot(offset, direction) / denominator
    if iszero(_primal_value(ratio))
        # Evaluate the linear projection without log(0), retaining derivatives.
        weight = (direction / denominator) / direction_scale
        parameter = dot(p - l.start, weight)
        return clamp_to_segment ?
            clamp(parameter, zero(parameter), one(parameter)) : parameter
    end
    if clamp_to_segment && ratio < zero(ratio)
        return zero(ratio)
    end
    log_parameter = log(offset_scale) - log(direction_scale) + log(abs(ratio))
    if clamp_to_segment && log_parameter >= zero(log_parameter)
        return one(ratio)
    end
    parameter = (ratio / abs(ratio)) * exp(log_parameter)
    return clamp_to_segment ? clamp(parameter, zero(parameter), one(parameter)) : parameter
end

function line3_closest_point_parameter(
        l::Line3{T}, p::Vec3{T}; clamp_to_segment=true) where {T<:AbstractFloat}
    direction = _float_vector_difference(l.start, l.finish)
    denominator = _float_representation_dot(direction, direction)
    denominator.nonzero || return zero(T)
    offset = _float_vector_difference(l.start, p)
    numerator = _float_representation_dot(offset, direction)
    parameter = _float_representation_ratio(numerator, denominator)
    return clamp_to_segment ? clamp(parameter, zero(T), one(T)) : parameter
end
line3_closest_point(l::Line3, p::Vec3; clamp_to_segment=true) =
    line3_at(l, line3_closest_point_parameter(l, p; clamp_to_segment=clamp_to_segment))

# ========================== Spherical / Cylindrical ==========================
# three.js convention: phi = polar angle measured from +Y, theta = azimuth in xz.

struct Spherical{T<:Real}
    radius::T
    phi::T
    theta::T
end
Spherical(radius::Real, phi::Real, theta::Real) =
    Spherical(promote(radius, phi, theta)...)

function spherical_to_cartesian(s::Spherical)
    sinphi_r = sin(s.phi) * s.radius
    Vec3(sinphi_r * sin(s.theta), cos(s.phi) * s.radius, sinphi_r * cos(s.theta))
end

function cartesian_to_spherical(v::Vec3)
    r = norm(v)
    iszero(_primal_value(r)) && return Spherical(zero(r), zero(r), zero(r))
    phi = if isfinite(r)
        acos(clamp(v.y / r, -one(r), one(r)))
    else
        # The radius itself may be unrepresentable even though every component
        # is finite. Scale only for the angular calculation in that case.
        scale = max(max(abs(v.x), abs(v.y)), abs(v.z))
        if isfinite(scale) && scale > zero(scale)
            sx, sy, sz = v.x/scale, v.y/scale, v.z/scale
            atan(hypot(sx, sz), sy)
        else
            acos(clamp(v.y / r, -one(r), one(r)))
        end
    end
    Spherical(r, phi, atan(v.x, v.z))
end

struct Cylindrical{T<:Real}
    radius::T
    theta::T
    y::T
end
Cylindrical(radius::Real, theta::Real, y::Real) =
    Cylindrical(promote(radius, theta, y)...)

cylindrical_to_cartesian(c::Cylindrical) =
    Vec3(c.radius * sin(c.theta), c.y, c.radius * cos(c.theta))
cartesian_to_cylindrical(v::Vec3) =
    Cylindrical(hypot(v.x, v.z), atan(v.x, v.z), v.y)

# ========================== Interpolant ==========================

# Search validated key times with numeric < throughout. Julia's default
# isless distinguishes signed zeros, but both zeros name the same key.
function _validate_interpolant_inputs(kind::AbstractString, times::AbstractVector,
                                      values::AbstractVector)
    length(times) == length(values) ||
        throw(ArgumentError("$kind times and values must have the same length"))
    isempty(times) && throw(ArgumentError("$kind requires at least one keyframe"))
    for i in eachindex(times)
        isfinite(times[i]) ||
            throw(ArgumentError("$kind times must be finite"))
        i == firstindex(times) && continue
        _primal_value(times[i]) > _primal_value(times[i - 1]) ||
            throw(ArgumentError("$kind times must be strictly increasing"))
    end
    return length(times)
end

"""
    interpolate_linear(times, values, t)

Piecewise-linear interpolation of `values` sampled at sorted `times`, evaluated
at `t`, clamped to the endpoints. `values` may be reals or `Vec3`.
"""
function interpolate_linear(times::AbstractVector, values::AbstractVector, t)
    _validate_interpolant_inputs("interpolate_linear", times, values)
    isnan(t) && throw(ArgumentError("interpolate_linear: query time t must not be NaN"))
    # Clamped endpoints go through the interpolation with a zero weight of the
    # interior weight's type, so integer or narrower values (and AD query
    # times) return the same type as an interior evaluation.
    start = first(times)
    endpoint_weight = zero((t - start) / one(start - start))
    t <= start && return _lerp_value(first(values), first(values), endpoint_weight)
    t >= last(times) && return _lerp_value(last(values), last(values), endpoint_weight)
    hi = searchsortedfirst(times, t; lt=(<))
    lo = hi - 1
    α = _interpolation_fraction(times[lo], times[hi], t)
    i = firstindex(values) + (lo - firstindex(times))
    return _lerp_value(values[i], values[i + 1], α)
end
_lerp_value(a::Real, b::Real, α) = _stable_lerp(a, b, α)
_lerp_value(a::Vec3, b::Vec3, α) = lerp(a, b, α)

# ========================== Frustum (+ culling) ==========================

struct Frustum{T<:Real}
    planes::NTuple{6, Plane{T}}
end

@inline function _make_plane(a, b, c, d)
    n = _norm3(a, b, c)
    if !_normal_length_needs_scaling(n)
        inv = n > zero(n) ? one(n)/n : one(n)
        return Plane(Vec3(a*inv, b*inv, c*inv), d*inv)
    end

    # Keep finite plane coefficients normalizable at either end of the scalar
    # range. Dividing d by the same scale preserves a·x+d=0.
    scale = max(max(abs(a), abs(b)), abs(c))
    if isfinite(scale) && scale > zero(scale)
        sa, sb, sc = a/scale, b/scale, c/scale
        inv = one(n) / _norm3(sa, sb, sc)
        return Plane(Vec3(sa*inv, sb*inv, sc*inv), (d/scale)*inv)
    end

    # Preserve the previous propagation behavior for non-finite coefficients.
    inv = n > zero(n) ? one(n)/n : one(n)
    return Plane(Vec3(a*inv, b*inv, c*inv), d*inv)
end

"""
    frustum_from_matrix(m; coordinate_system=:webgl, reversed_depth=false)

Extract the six clip planes (right, left, bottom, top, far, near) from a
view-projection matrix via the Gribb–Hartmann method (three.js
`Frustum.setFromProjectionMatrix`). Plane normals point inward.

`coordinate_system` is the clip-space depth range of `m`: `:webgl` for
`[-1, 1]` (three.js `WebGLCoordinateSystem`, the projection matrices Diff3D
builds) or `:webgpu` for `[0, 1]` (`WebGPUCoordinateSystem`). With
`reversed_depth=true` the far plane is `z = 0` and the near plane `z = w`
in clip space, as three.js derives them for a reversed-depth projection.
"""
function frustum_from_matrix(m::Mat4; coordinate_system::Symbol=:webgl,
                             reversed_depth::Bool=false)
    coordinate_system === :webgl || coordinate_system === :webgpu ||
        throw(ArgumentError("frustum_from_matrix coordinate_system must be :webgl or :webgpu, got $(repr(coordinate_system))"))
    e = m.e
    scale = maximum(abs, e)
    divisor = isfinite(scale) && scale > zero(scale) ? scale : one(scale)
    # A homogeneous view-projection matrix may be multiplied by any non-zero
    # scalar without changing its frustum. Normalize before adding/subtracting
    # rows so two finite coefficients cannot overflow before plane normalization.
    me0, me1, me2, me3 = (
        e[1] / divisor, e[2] / divisor,
        e[3] / divisor, e[4] / divisor)
    me4, me5, me6, me7 = (
        e[5] / divisor, e[6] / divisor,
        e[7] / divisor, e[8] / divisor)
    me8, me9, me10, me11 = (
        e[9] / divisor, e[10] / divisor,
        e[11] / divisor, e[12] / divisor)
    me12, me13, me14, me15 = (
        e[13] / divisor, e[14] / divisor,
        e[15] / divisor, e[16] / divisor)
    planes = (
        _make_plane(me3-me0, me7-me4, me11-me8,  me15-me12),
        _make_plane(me3+me0, me7+me4, me11+me8,  me15+me12),
        _make_plane(me3+me1, me7+me5, me11+me9,  me15+me13),
        _make_plane(me3-me1, me7-me5, me11-me9,  me15-me13),
        # Far and near (Frustum.js:109-132).
        reversed_depth ? _make_plane(me2, me6, me10, me14) :
            _make_plane(me3-me2, me7-me6, me11-me10, me15-me14),
        reversed_depth ? _make_plane(me3-me2, me7-me6, me11-me10, me15-me14) :
            coordinate_system === :webgl ?
            _make_plane(me3+me2, me7+me6, me11+me10, me15+me14) :
            _make_plane(me2, me6, me10, me14),
    )
    Frustum(planes)
end

function frustum_contains_point(f::Frustum, p::Vec3)
    for pl in f.planes
        plane_distance_to_point(pl, p) < 0 && return false
    end
    return true
end

function frustum_intersects_sphere(f::Frustum, s::BoundingSphere)
    for pl in f.planes
        plane_distance_to_point(pl, s.center) < -s.radius && return false
    end
    return true
end

function frustum_intersects_box(f::Frustum, b::Box3)
    for pl in f.planes
        n = pl.normal
        px = n.x > 0 ? b.max.x : b.min.x
        py = n.y > 0 ? b.max.y : b.min.y
        pz = n.z > 0 ? b.max.z : b.min.z
        plane_distance_to_point(pl, Vec3(px, py, pz)) < 0 && return false
    end
    return true
end

# ========================== three.js math API additions ==========================
# Free-function counterparts of three.js r186 Vector3, Matrix4, Sphere, Box3,
# Plane, Ray, Triangle and MathUtils methods. They are generic over the scalar
# type (Float32/Float64, ForwardDiff.Dual, reverse-mode ADVar) and return new
# values instead of mutating a target. A three.js `null` result is `nothing`.

@inline _squared_length(v::Vec3) = v.x * v.x + v.y * v.y + v.z * v.z
@inline _zero_vec3(v::Vec3) = Vec3(zero(v.x), zero(v.y), zero(v.z))

"""
    vec3_distance_squared(a, b)

Squared Euclidean distance between `a` and `b` (three.js
`Vector3.distanceToSquared`).
"""
function vec3_distance_squared(a::Vec3, b::Vec3)
    dx, dy, dz = a.x - b.x, a.y - b.y, a.z - b.z
    return dx * dx + dy * dy + dz * dz
end

"""
    vec3_manhattan_distance(a, b)

Sum of the absolute coordinate differences (three.js
`Vector3.manhattanDistanceTo`).
"""
vec3_manhattan_distance(a::Vec3, b::Vec3) =
    abs(a.x - b.x) + abs(a.y - b.y) + abs(a.z - b.z)

"""
    vec3_angle_to(a, b)

Angle in radians, in `[0, π]`, between `a` and `b`; `π/2` when either is zero
(three.js `Vector3.angleTo`).
"""
function vec3_angle_to(a::Vec3, b::Vec3)
    denominator = sqrt(_squared_length(a) * _squared_length(b))
    # acos(0) is π/2 in the scalar type of the general path.
    iszero(_primal_value(denominator)) && return acos(zero(denominator / one(denominator)))
    theta = dot(a, b) / denominator
    return acos(clamp(theta, -one(theta), one(theta)))
end

"""
    vec3_project_on_vector(v, onto)

Projection of `v` onto the line along `onto`; the zero vector when `onto` is
zero (three.js `Vector3.projectOnVector`).
"""
function vec3_project_on_vector(v::Vec3, onto::Vec3)
    denominator = _squared_length(onto)
    if iszero(_primal_value(denominator))
        z = zero(dot(v, onto) / one(denominator))
        return Vec3(z, z, z)
    end
    return onto * (dot(onto, v) / denominator)
end

"""
    vec3_project_on_plane(v, plane_normal)

Projection of `v` onto the plane through the origin with normal
`plane_normal` (three.js `Vector3.projectOnPlane`).
"""
vec3_project_on_plane(v::Vec3, plane_normal::Vec3) =
    v - vec3_project_on_vector(v, plane_normal)

"""
    vec3_reflect(v, normal)

Reflection of `v` off the plane orthogonal to the unit `normal` (three.js
`Vector3.reflect`).
"""
vec3_reflect(v::Vec3, normal::Vec3) = v - normal * (2 * dot(v, normal))

"""
    vec3_clamp_length(v, min_length, max_length)

`v` rescaled so its length lies in `[min_length, max_length]` (three.js
`Vector3.clampLength`); a zero vector stays zero.
"""
function vec3_clamp_length(v::Vec3, min_length::Real, max_length::Real)
    len = norm(v)
    divisor = iszero(_primal_value(len)) ? one(len) : len
    # MathUtils.clamp is max(min, min(max, value)), which differs from
    # Base.clamp when min_length > max_length.
    return (v / divisor) * max(min_length, min(max_length, len))
end

"""
    vec3_apply_axis_angle(v, axis, angle)

Rotate `v` by `angle` radians about the unit `axis` (three.js
`Vector3.applyAxisAngle`).
"""
vec3_apply_axis_angle(v::Vec3, axis::Vec3, angle::Real) =
    quat_rotate_vector(quat_from_axis_angle(axis, angle), v)

"""
    vec3_apply_euler(v, euler)

Rotate `v` by the Euler rotation `euler` (three.js `Vector3.applyEuler`).
"""
vec3_apply_euler(v::Vec3, euler::Euler) =
    quat_rotate_vector(quat_from_euler(euler.x, euler.y, euler.z; order=euler.order), v)

"""
    vec3_min(a, b)

Componentwise minimum (three.js `Vector3.min`).
"""
vec3_min(a::Vec3, b::Vec3) = Vec3(min(a.x, b.x), min(a.y, b.y), min(a.z, b.z))

"""
    vec3_max(a, b)

Componentwise maximum (three.js `Vector3.max`).
"""
vec3_max(a::Vec3, b::Vec3) = Vec3(max(a.x, b.x), max(a.y, b.y), max(a.z, b.z))

"""
    vec3_clamp(v, lo, hi)

Componentwise clamp of `v` between the vectors `lo` and `hi`, as three.js
`Vector3.clamp` (`max(lo, min(hi, v))` per component).
"""
vec3_clamp(v::Vec3, lo::Vec3, hi::Vec3) =
    Vec3(max(lo.x, min(hi.x, v.x)), max(lo.y, min(hi.y, v.y)),
         max(lo.z, min(hi.z, v.z)))

"""
    mat4_max_scale_on_axis(m)

Largest length of the three linear columns of `m` (three.js
`Matrix4.getMaxScaleOnAxis`).
"""
mat4_max_scale_on_axis(m::Mat4) =
    max(_mat4_linear_column_norm(m, 1), _mat4_linear_column_norm(m, 2),
        _mat4_linear_column_norm(m, 3))

"""
    mat4_get_position(m)

Translation column of `m` (three.js `Vector3.setFromMatrixPosition`).
"""
mat4_get_position(m::Mat4) = Vec3(m.e[13], m.e[14], m.e[15])

"""
    mat4_get_scale(m)

Lengths of the three linear columns of `m` (three.js
`Vector3.setFromMatrixScale`).
"""
mat4_get_scale(m::Mat4) = Vec3(_mat4_linear_column_norm(m, 1),
                              _mat4_linear_column_norm(m, 2),
                              _mat4_linear_column_norm(m, 3))

"""
    mat4_get_column(m, index)

Column `index` (1 to 4) of `m` as a `Vec4`. three.js
`Vector3.setFromMatrixColumn(m, index - 1)` returns its first three components.
"""
function mat4_get_column(m::Mat4, index::Integer)
    1 <= index <= 4 || throw(ArgumentError("mat4_get_column index must be in 1:4"))
    base = (index - 1) * 4
    return Vec4(m.e[base + 1], m.e[base + 2], m.e[base + 3], m.e[base + 4])
end

"""
    mat4_set_position(m, position)

`m` with its translation column replaced by `position` (three.js
`Matrix4.setPosition`).
"""
function mat4_set_position(m::Mat4, position::Vec3)
    T = promote_type(eltype(m.e), _vec3_eltype(position))
    p = (position.x, position.y, position.z)
    return Mat4{T}(ntuple(i -> convert(T, 13 <= i <= 15 ? p[i - 12] : m.e[i]), Val(16)))
end

"""
    mat4_make_basis(x_axis, y_axis, z_axis)

Matrix whose first three columns are the given axes (three.js
`Matrix4.makeBasis`).
"""
function mat4_make_basis(x::Vec3, y::Vec3, z::Vec3)
    a, b, c = _promote_vec3s(x, y, z)
    T = _vec3_eltype(a)
    return Mat4{T}((a.x, a.y, a.z, zero(T), b.x, b.y, b.z, zero(T),
                    c.x, c.y, c.z, zero(T), zero(T), zero(T), zero(T), one(T)))
end

"""
    mat4_extract_basis(m) -> (x_axis, y_axis, z_axis)

First three columns of `m` (three.js `Matrix4.extractBasis`).
"""
mat4_extract_basis(m::Mat4) = (Vec3(m.e[1], m.e[2], m.e[3]),
                               Vec3(m.e[5], m.e[6], m.e[7]),
                               Vec3(m.e[9], m.e[10], m.e[11]))

"""
    mat4_extract_rotation(m)

Rotation part of `m`: its linear columns divided by their lengths, without
translation (three.js `Matrix4.extractRotation`; the result is not a pure
rotation when `m` has shear). As in three.js r186, a singular upper-left 3×3
block gives the identity.
"""
function mat4_extract_rotation(m::Mat4)
    e = m.e
    # three.js Matrix4.extractRotation returns the identity when
    # determinantAffine() === 0 (src/math/Matrix4.js:289-295).
    if iszero(_mat4_linear_orientation_sign(m)) && _mat4_finite_linear(e)
        z = zero(one(e[1]) / one(e[1]))
        l = one(z)
        return Mat4((l, z, z, z, z, l, z, z, z, z, l, z, z, z, z, l))
    end
    return _mat4_remove_scale(e, _mat4_linear_column_norm(m, 1),
                              _mat4_linear_column_norm(m, 2), _mat4_linear_column_norm(m, 3))
end

"""
    mat4_make_rotation_axis(axis, angle)

Rotation by `angle` radians about the unit `axis` (three.js
`Matrix4.makeRotationAxis`).
"""
function mat4_make_rotation_axis(axis::Vec3, angle::Real)
    c, s = cos(angle), sin(angle)
    t = 1 - c
    x, y, z = axis.x, axis.y, axis.z
    tx, ty = t * x, t * y
    o = zero(tx * c)
    return Mat4((tx * x + c, tx * y + s * z, tx * z - s * y, o,
                 tx * y - s * z, ty * y + c, ty * z + s * x, o,
                 tx * z + s * y, ty * z - s * x, t * z * z + c, o,
                 o, o, o, one(o)))
end

"""
    mat4_make_shear(xy, xz, yx, yz, zx, zy)

Shear matrix (three.js `Matrix4.makeShear`): `xy` is the amount x is sheared
by y, and so on.
"""
function mat4_make_shear(xy, xz, yx, yz, zx, zy)
    T = float(promote_type(typeof(xy), typeof(xz), typeof(yx), typeof(yz),
                           typeof(zx), typeof(zy)))
    o, l = zero(T), one(T)
    return Mat4{T}((l, convert(T, xy), convert(T, xz), o,
                    convert(T, yx), l, convert(T, yz), o,
                    convert(T, zx), convert(T, zy), l, o,
                    o, o, o, l))
end

# ------------------------------ Sphere ------------------------------

"""
    sphere_is_empty(sphere)

`true` for a negative radius (three.js `Sphere.isEmpty`).
"""
sphere_is_empty(s::BoundingSphere) = s.radius < 0

"""
    sphere_contains_point(sphere, point)

Whether `point` lies inside or on `sphere` (three.js `Sphere.containsPoint`).
"""
sphere_contains_point(s::BoundingSphere, p::Vec3) =
    vec3_distance_squared(p, s.center) <= s.radius * s.radius

"""
    sphere_distance_to_point(sphere, point)

Signed distance from the surface of `sphere` to `point`, negative inside
(three.js `Sphere.distanceToPoint`).
"""
sphere_distance_to_point(s::BoundingSphere, p::Vec3) = distance(p, s.center) - s.radius

"""
    sphere_intersects_sphere(a, b)

Whether two spheres overlap or touch (three.js `Sphere.intersectsSphere`).
"""
function sphere_intersects_sphere(a::BoundingSphere, b::BoundingSphere)
    radius_sum = a.radius + b.radius
    return vec3_distance_squared(b.center, a.center) <= radius_sum * radius_sum
end

"""
    sphere_intersects_plane(sphere, plane)

Whether `plane` cuts or touches `sphere` (three.js `Sphere.intersectsPlane`).
"""
sphere_intersects_plane(s::BoundingSphere, plane::Plane) =
    abs(plane_distance_to_point(plane, s.center)) <= s.radius

"""
    sphere_intersects_box(sphere, box)

Whether `sphere` and `box` overlap (three.js `Sphere.intersectsBox`).
"""
sphere_intersects_box(s::BoundingSphere, box::Box3) = box3_intersects_sphere(box, s)

"""
    sphere_clamp_point(sphere, point)

`point` moved onto `sphere` when it lies outside (three.js
`Sphere.clampPoint`).
"""
function sphere_clamp_point(s::BoundingSphere, p::Vec3)
    if vec3_distance_squared(s.center, p) > s.radius * s.radius
        return normalize(p - s.center) * s.radius + s.center
    end
    return p + _zero_vec3(s.center)
end

"""
    sphere_bounding_box(sphere)

Axis-aligned box enclosing `sphere`; `Box3()` for an empty sphere (three.js
`Sphere.getBoundingBox`).
"""
function sphere_bounding_box(s::BoundingSphere)
    if sphere_is_empty(s)
        T = _vec3_eltype(s.center)
        return Box3(Vec3{T}(T(Inf), T(Inf), T(Inf)), Vec3{T}(T(-Inf), T(-Inf), T(-Inf)))
    end
    r = Vec3(s.radius, s.radius, s.radius)
    return Box3(s.center - r, s.center + r)
end

"""
    sphere_apply_matrix4(sphere, m)

`sphere` transformed by `m`: the center is transformed as a point and the
radius scaled by [`mat4_max_scale_on_axis`](@ref) (three.js
`Sphere.applyMatrix4`).
"""
sphere_apply_matrix4(s::BoundingSphere, m::Mat4) =
    BoundingSphere(mat4_transform_point(m, s.center),
                   s.radius * mat4_max_scale_on_axis(m))

"""
    sphere_expand_by_point(sphere, point)

Smallest sphere that contains `sphere` and `point`, moving the center toward
`point` (three.js `Sphere.expandByPoint`). An empty sphere becomes the point.
"""
function sphere_expand_by_point(s::BoundingSphere, p::Vec3)
    sphere_is_empty(s) && return BoundingSphere(p, zero(s.radius))
    offset = p - s.center
    length_sq = _squared_length(offset)
    if length_sq > s.radius * s.radius
        len = sqrt(length_sq)
        delta = (len - s.radius) / 2
        return BoundingSphere(s.center + offset * (delta / len), s.radius + delta)
    end
    return BoundingSphere(s.center, s.radius + zero(length_sq))
end

"""
    sphere_union(a, b)

Smallest sphere containing both spheres (three.js `Sphere.union`).
"""
function sphere_union(a::BoundingSphere, b::BoundingSphere)
    sphere_is_empty(b) && return a
    sphere_is_empty(a) && return b
    if a.center.x == b.center.x && a.center.y == b.center.y && a.center.z == b.center.z
        return BoundingSphere(a.center, max(a.radius, b.radius))
    end
    reach = normalize(b.center - a.center) * b.radius
    return sphere_expand_by_point(sphere_expand_by_point(a, b.center + reach),
                                  b.center - reach)
end

# ------------------------------ Box3 ------------------------------

"""
    box3_clamp_point(box, point)

Closest point of `box` to `point` (three.js `Box3.clampPoint`).
"""
box3_clamp_point(box::Box3, p::Vec3) = vec3_clamp(p, box.min, box.max)

"""
    box3_distance_to_point(box, point)

Distance from `point` to `box`, zero inside (three.js `Box3.distanceToPoint`).
"""
box3_distance_to_point(box::Box3, p::Vec3) = distance(box3_clamp_point(box, p), p)

"""
    box3_bounding_sphere(box)

Sphere centered on `box` with half its diagonal as radius; an empty box gives
an empty sphere of radius -1 at the origin (three.js `Box3.getBoundingSphere`).
"""
function box3_bounding_sphere(box::Box3)
    if box3_is_empty(box)
        z = zero(box.min.x) / one(box.min.x)
        return BoundingSphere(Vec3(z, z, z), z - one(z))
    end
    return BoundingSphere(box3_center(box), norm(box3_size(box)) / 2)
end

"""
    box3_intersects_sphere(box, sphere)

Whether `box` and `sphere` overlap (three.js `Box3.intersectsSphere`).
"""
box3_intersects_sphere(box::Box3, s::BoundingSphere) =
    vec3_distance_squared(box3_clamp_point(box, s.center), s.center) <= s.radius * s.radius

"""
    box3_intersects_plane(box, plane)

Whether `plane` cuts or touches `box` (three.js `Box3.intersectsPlane`).
"""
function box3_intersects_plane(box::Box3, plane::Plane)
    n = plane.normal
    lo_x, hi_x = n.x > 0 ? (n.x * box.min.x, n.x * box.max.x) : (n.x * box.max.x, n.x * box.min.x)
    lo_y, hi_y = n.y > 0 ? (n.y * box.min.y, n.y * box.max.y) : (n.y * box.max.y, n.y * box.min.y)
    lo_z, hi_z = n.z > 0 ? (n.z * box.min.z, n.z * box.max.z) : (n.z * box.max.z, n.z * box.min.z)
    lo = lo_x + lo_y + lo_z
    hi = hi_x + hi_y + hi_z
    return lo <= -plane.constant && hi >= -plane.constant
end

# ------------------------------ Plane ------------------------------

"""
    plane_from_normal_and_coplanar_point(normal, point)

Plane with `normal` through `point` (three.js
`Plane.setFromNormalAndCoplanarPoint`); `normal` should have unit length.
"""
plane_from_normal_and_coplanar_point(normal::Vec3, point::Vec3) =
    Plane(normal, -dot(point, normal))

"""
    plane_from_coplanar_points(a, b, c)

Plane through `a`, `b` and `c`, with the normal `normalize((c-b)×(a-b))`
(three.js `Plane.setFromCoplanarPoints`, counter-clockwise front side).
"""
plane_from_coplanar_points(a::Vec3, b::Vec3, c::Vec3) =
    plane_from_normal_and_coplanar_point(normalize(cross(c - b, a - b)), a)

"""
    plane_normalize(plane)

`plane` with a unit normal and the constant scaled to match (three.js
`Plane.normalize`).
"""
function plane_normalize(plane::Plane)
    inverse_length = one(plane.constant) / norm(plane.normal)
    return Plane(plane.normal * inverse_length, plane.constant * inverse_length)
end

"""
    plane_project_point(plane, point)

Orthogonal projection of `point` onto `plane` (three.js `Plane.projectPoint`).
"""
plane_project_point(plane::Plane, p::Vec3) =
    p + plane.normal * (-plane_distance_to_point(plane, p))

"""
    plane_coplanar_point(plane)

Point of `plane` closest to the origin, `-constant * normal` (three.js
`Plane.coplanarPoint`).
"""
plane_coplanar_point(plane::Plane) = plane.normal * (-plane.constant)

"""
    plane_intersect_line(plane, line; clamp_to_line=true) -> Vec3 or nothing

Intersection of `plane` with the segment `line` (with the infinite line when
`clamp_to_line=false`). A line lying in the plane returns its start; no
intersection returns `nothing` (three.js `Plane.intersectLine`).
"""
function plane_intersect_line(plane::Plane, line::Line3; clamp_to_line::Bool=true)
    direction = line3_delta(line)
    denominator = dot(plane.normal, direction)
    if iszero(_primal_value(denominator))
        iszero(_primal_value(plane_distance_to_point(plane, line.start))) &&
            return line.start + _zero_vec3(direction)
        return nothing
    end
    t = -(dot(line.start, plane.normal) + plane.constant) / denominator
    clamp_to_line && (t < 0 || t > 1) && return nothing
    return line.start + direction * t
end

"""
    plane_intersects_line(plane, line)

Whether the endpoints of `line` lie strictly on opposite sides of `plane`
(three.js `Plane.intersectsLine`).
"""
function plane_intersects_line(plane::Plane, line::Line3)
    start_side = plane_distance_to_point(plane, line.start)
    end_side = plane_distance_to_point(plane, line.finish)
    return (start_side < 0 && end_side > 0) || (end_side < 0 && start_side > 0)
end

"""
    plane_intersects_box(plane, box)

Whether `plane` cuts or touches `box` (three.js `Plane.intersectsBox`).
"""
plane_intersects_box(plane::Plane, box::Box3) = box3_intersects_plane(box, plane)

"""
    plane_intersects_sphere(plane, sphere)

Whether `plane` cuts or touches `sphere` (three.js `Plane.intersectsSphere`).
"""
plane_intersects_sphere(plane::Plane, s::BoundingSphere) = sphere_intersects_plane(s, plane)

"""
    plane_apply_matrix4(plane, m)

`plane` transformed by the affine matrix `m`: a coplanar point is transformed
by `m` and the normal by the normal matrix of `m` (three.js
`Plane.applyMatrix4`).
"""
function plane_apply_matrix4(plane::Plane, m::Mat4)
    reference = mat4_transform_point(m, plane_coplanar_point(plane))
    normal = normalize(mat4_transform_direction(mat4_normal_matrix(m), plane.normal))
    return Plane(normal, -dot(reference, normal))
end

# ------------------------------ Ray ------------------------------

"""
    ray_at(ray, t)

Point `origin + t * direction` (three.js `Ray.at`).
"""
ray_at(ray::Ray, t::Real) = ray.origin + ray.direction * t

"""
    ray_closest_point_to_point(ray, point)

Point of `ray` closest to `point`; the origin when `point` lies behind it
(three.js `Ray.closestPointToPoint`). `direction` should have unit length.
"""
function ray_closest_point_to_point(ray::Ray, p::Vec3)
    along = dot(p - ray.origin, ray.direction)
    along < 0 && return ray.origin + _zero_vec3(ray.direction) * along
    return ray.origin + ray.direction * along
end

"""
    ray_distance_sq_to_point(ray, point)

Squared distance from `point` to `ray` (three.js `Ray.distanceSqToPoint`).
"""
ray_distance_sq_to_point(ray::Ray, p::Vec3) =
    vec3_distance_squared(ray_closest_point_to_point(ray, p), p)

"""
    ray_distance_to_point(ray, point)

Distance from `point` to `ray` (three.js `Ray.distanceToPoint`).
"""
ray_distance_to_point(ray::Ray, p::Vec3) = sqrt(ray_distance_sq_to_point(ray, p))

"""
    ray_distance_sq_to_segment(ray, v0, v1) -> (distance_sq, point_on_ray, point_on_segment)

Squared distance between `ray` and the segment `v0`–`v1` with the two closest
points (three.js `Ray.distanceSqToSegment`, after Eberly's
DistRaySegment). `direction` should have unit length.
"""
function ray_distance_sq_to_segment(ray::Ray, v0::Vec3, v1::Vec3)
    center = (v0 + v1) / 2
    segment_direction = normalize(v1 - v0)
    diff = ray.origin - center
    extent = distance(v0, v1) / 2
    a01 = -dot(ray.direction, segment_direction)
    b0 = dot(diff, ray.direction)
    b1 = -dot(diff, segment_direction)
    det = abs(1 - a01 * a01)
    if det > 0
        s0 = a01 * b1 - b0
        s1 = a01 * b0 - b1
        ext_det = extent * det
        if s0 >= 0
            if s1 >= -ext_det
                if s1 <= ext_det
                    inv_det = 1 / det
                    s0 *= inv_det
                    s1 *= inv_det
                else
                    s1 = extent
                    s0 = max(zero(s0), -(a01 * s1 + b0))
                end
            else
                s1 = -extent
                s0 = max(zero(s0), -(a01 * s1 + b0))
            end
        else
            if s1 <= -ext_det
                s0 = max(zero(s0), -(-a01 * extent + b0))
                s1 = s0 > 0 ? -extent : min(max(-extent, -b1), extent)
            elseif s1 <= ext_det
                s0 = zero(s0)
                s1 = min(max(-extent, -b1), extent)
            else
                s0 = max(zero(s0), -(a01 * extent + b0))
                s1 = s0 > 0 ? extent : min(max(-extent, -b1), extent)
            end
        end
    else
        s1 = a01 > 0 ? -extent : extent
        s0 = max(zero(a01), -(a01 * s1 + b0))
    end
    on_ray = ray.origin + ray.direction * s0
    on_segment = center + segment_direction * s1
    return vec3_distance_squared(on_ray, on_segment), on_ray, on_segment
end

"""
    ray_intersect_sphere(ray, sphere) -> Vec3 or nothing

First intersection of `ray` with `sphere` at or after the origin (the exit
point when the origin is inside); `nothing` for a miss or an empty sphere
(three.js `Ray.intersectSphere`). A finite nonzero direction need not have
unit length.
"""
function ray_intersect_sphere(ray::Ray, s::BoundingSphere)
    radius = s.radius
    radius_value = _primal_value(radius)
    isfinite(radius_value) && radius_value >= 0 || return nothing
    origin, center, d = _promote_vec3s(ray.origin, s.center, ray.direction)
    scale = float(max(abs(_primal_value(d.x)), abs(_primal_value(d.y)), abs(_primal_value(d.z))))
    isfinite(scale) && scale > 0 || return nothing
    ieee = origin.x isa Base.IEEEFloat
    ieee && iszero(radius_value) && return _ray_sphere_point(origin, center, d)
    # Keep the direction's component ratios intact for the cross product.
    # Dividing each by a power of two precedes the projection and avoids
    # squaring arbitrarily large or small direction components.
    direction = (d / ldexp(one(scale), exponent(scale))) * (one(scale) / 2)
    if ieee && (
            (radius_value isa Base.IEEEFloat && issubnormal(radius_value)) ||
            _ray_sphere_lost_component(d.x, direction.x) ||
            _ray_sphere_lost_component(d.y, direction.y) ||
            _ray_sphere_lost_component(d.z, direction.z))
        return _ray_sphere_exact(origin, center, d, radius)
    end
    direction_sq = _squared_length(direction)
    direction_length = sqrt(direction_sq)
    to_center = center - origin
    along = dot(to_center, direction) / direction_length
    # |to_center × direction| / |direction| is the perpendicular distance.
    # Computing it before squaring avoids cancellation for distant spheres.
    transverse = cross(to_center, direction)
    if iszero(radius_value)
        on_ray = _primal_value(along) >= 0 && iszero(_primal_value(transverse.x)) &&
                 iszero(_primal_value(transverse.y)) && iszero(_primal_value(transverse.z))
        return on_ray ? center : nothing
    end
    ratio = transverse / radius
    relative_sq = _squared_length(ratio) / direction_sq
    if ieee
        # Error in the center subtraction and cross product grows with the
        # displacement. Near a tangent, the squared ratio cannot resolve
        # the sign of the discriminant within that bound.
        T = typeof(origin.x)
        uncertainty = (32 * eps(T)) * (one(T) + _vec3_max_abs(to_center) / radius)
        if !isfinite(along) || uncertainty >= T(0.25) ||
           abs(relative_sq - one(T)) <= uncertainty
            return _ray_sphere_exact(origin, center, d, radius)
        end
    end
    _primal_value(relative_sq) <= 1 || return nothing
    half_chord = radius * sqrt(one(relative_sq) - relative_sq)
    entry = along - half_chord
    exit = along + half_chord
    # A root near the surface origin subtracts nearly equal distances.
    # Evaluate it exactly for IEEE inputs or recover it from the product
    # of the roots for generic arithmetic.
    entering = _primal_value(along) >= 0
    near, far = entering ? (entry, exit) : (exit, entry)
    far_value = _primal_value(far)
    if ieee && !isfinite(far_value)
        return _ray_sphere_exact(origin, center, d, radius)
    end
    if isfinite(far_value) && !iszero(far_value) &&
       abs(_primal_value(near)) <= abs(far_value) * sqrt(eps(float(typeof(far_value))))
        ieee && return _ray_sphere_exact(origin, center, d, radius)
        r = float(radius_value)
        unit = ldexp(one(r), exponent(r))
        residual = _ray_sphere_residual(to_center / unit, radius / unit)
        near = (residual / (far / unit)) * unit
        entry, exit = entering ? (near, far) : (far, near)
    end
    hit = _primal_value(entry) >= 0 ? entry : exit
    _primal_value(hit) >= 0 || return nothing
    point = origin + (direction / direction_length) * hit
    if ieee
        tolerance = sqrt(eps(typeof(origin.x)))
        if !isfinite(_vec3_max_abs(point)) ||
           abs(point.x) < tolerance * abs(origin.x) ||
           abs(point.y) < tolerance * abs(origin.y) ||
           abs(point.z) < tolerance * abs(origin.z)
            return _ray_sphere_exact(origin, center, d, radius)
        end
    end
    return point
end

@inline _ray_sphere_lost_component(raw::T, scaled::T) where {T<:Base.IEEEFloat} =
    abs(scaled) < floatmin(T) && !iszero(raw)

@inline _ray_point_is_forward(o, c, d) = d > 0 ? c >= o : c <= o

function _ray_sphere_point(o::Vec3{T}, c::Vec3{T}, d::Vec3{T}) where {T<:Base.IEEEFloat}
    isfinite(_vec3_max_abs(o)) && isfinite(_vec3_max_abs(c)) || return nothing
    if iszero(d.y) && iszero(d.z)
        return c.y == o.y && c.z == o.z && _ray_point_is_forward(o.x, c.x, d.x) ? c : nothing
    elseif iszero(d.x) && iszero(d.z)
        return c.x == o.x && c.z == o.z && _ray_point_is_forward(o.y, c.y, d.y) ? c : nothing
    elseif iszero(d.x) && iszero(d.y)
        return c.x == o.x && c.y == o.y && _ray_point_is_forward(o.z, c.z, d.z) ? c : nothing
    end
    return _ray_sphere_exact(o, c, d, zero(T))
end

@noinline function _ray_sphere_exact(origin::Vec3{T}, center::Vec3{T},
                                    direction::Vec3{T}, radius) where {T<:Base.IEEEFloat}
    isfinite(_vec3_max_abs(origin)) && isfinite(_vec3_max_abs(center)) || return nothing
    o = convert(Vec3{Rational{BigInt}}, origin)
    d = convert(Vec3{Rational{BigInt}}, direction)
    m = convert(Vec3{Rational{BigInt}}, center) - o
    b = dot(m, d)
    if iszero(radius)
        b < 0 && return nothing
        perpendicular = cross(m, d)
        return iszero(perpendicular.x) && iszero(perpendicular.y) && iszero(perpendicular.z) ?
               center : nothing
    end
    a = dot(d, d)
    c = dot(m, m) - Rational{BigInt}(radius)^2
    iszero(c) && return origin
    c > 0 && b <= 0 && return nothing
    discriminant = b * b - a * c
    discriminant < 0 && return nothing
    # The point is o + d * (b ± sqrt(discriminant)) / a. Combine its
    # rational terms first, so the ray parameter does not have to fit in T.
    base = o + d * (b / a)
    slope = d / (c > 0 ? -a : a)
    denominator_root = denominator(discriminant)
    radicand = numerator(discriminant) * denominator_root
    root = isqrt(radicand)
    if root * root == radicand
        return _ray_sphere_ieee_point(T, base + slope * (root // denominator_root))
    end
    # Each nonconstant coordinate has an irrational value here. Refine
    # its enclosing interval until both endpoints round to the same float.
    bits = precision(T)
    while true
        root = isqrt(radicand << (2 * bits))
        bound_denominator = denominator_root << bits
        lower = _ray_sphere_ieee_point(T, base + slope * (root // bound_denominator))
        upper = _ray_sphere_ieee_point(T, base + slope * ((root + 1) // bound_denominator))
        lower === upper && return lower
        bits *= 2
    end
end

@inline _ray_sphere_ieee_point(::Type{T}, v::Vec3) where {T<:Base.IEEEFloat} =
    Vec3(_round_rational_ieee(T, v.x),
         _round_rational_ieee(T, v.y),
         _round_rational_ieee(T, v.z))

function _round_rational_ieee(::Type{T}, x::Rational{BigInt}) where {T<:Base.IEEEFloat}
    iszero(x) && return zero(T)
    n, d = abs(numerator(x)), denominator(x)
    power = ndigits(n; base=2) - ndigits(d; base=2)
    if power >= 0 ? n < (d << power) : (n << -power) < d
        power -= 1
    end
    # Subnormal results share one fixed grid. Round the integer significand
    # directly so conversion never double-rounds through BigFloat.
    shift = max(power, exponent(floatmin(T))) - precision(T) + 1
    mantissa = shift >= 0 ? div(n, d << shift, RoundNearest) :
                            div(n << -shift, d, RoundNearest)
    value = ldexp(T(mantissa), shift)
    return x < 0 ? -value : value
end

@inline function _ray_sphere_residual(v::Vec3, r)
    x, y, z = v.x*v.x, v.y*v.y, v.z*v.z
    rr = r*r
    xy = x + y
    xyz = xy + z
    residual = xyz - rr
    residual isa AbstractFloat || return residual
    # Recover the rounding errors of the scaled squared terms and their sums.
    product_error = fma(v.x, v.x, -x) + fma(v.y, v.y, -y) + fma(v.z, v.z, -z) -
                    fma(r, r, -rr)
    sum_error = _float_two_sum_error(x, y, xy) + _float_two_sum_error(xy, z, xyz) +
                _float_two_sum_error(xyz, -rr, residual)
    return residual + (product_error + sum_error)
end

"""
    ray_intersects_sphere(ray, sphere)

Whether `ray` hits `sphere` (three.js `Ray.intersectsSphere`).
"""
ray_intersects_sphere(ray::Ray, s::BoundingSphere) =
    ray_intersect_sphere(ray, s) !== nothing

"""
    ray_distance_to_plane(ray, plane) -> distance or nothing

Ray parameter at which `ray` meets `plane`: zero when the origin lies in a
parallel plane, `nothing` when the plane is parallel or behind (three.js
`Ray.distanceToPlane`).
"""
function ray_distance_to_plane(ray::Ray, plane::Plane)
    denominator = dot(plane.normal, ray.direction)
    if iszero(_primal_value(denominator))
        iszero(_primal_value(plane_distance_to_point(plane, ray.origin))) &&
            return zero(denominator)
        return nothing
    end
    t = -(dot(ray.origin, plane.normal) + plane.constant) / denominator
    return t >= 0 ? t : nothing
end

"""
    ray_intersect_plane(ray, plane) -> Vec3 or nothing

Point where `ray` meets `plane` (three.js `Ray.intersectPlane`).
"""
function ray_intersect_plane(ray::Ray, plane::Plane)
    t = ray_distance_to_plane(ray, plane)
    t === nothing && return nothing
    return ray_at(ray, t)
end

"""
    ray_intersects_plane(ray, plane)

Whether `ray` starts on or points toward `plane` (three.js
`Ray.intersectsPlane`).
"""
function ray_intersects_plane(ray::Ray, plane::Plane)
    to_point = _primal_value(plane_distance_to_point(plane, ray.origin))
    iszero(to_point) && return true
    direction = _primal_value(dot(plane.normal, ray.direction))
    return (to_point > 0 && direction < 0) || (to_point < 0 && direction > 0)
end

"""
    ray_intersect_box(ray, box) -> Vec3 or nothing

First point of `box` hit by `ray` (the exit point when the origin is inside);
`nothing` for a miss (three.js `Ray.intersectBox` slab test).
"""
function ray_intersect_box(ray::Ray, box::Box3)
    box3_is_empty(box) && return nothing
    o = ray.origin
    inv_x = 1 / ray.direction.x
    inv_y = 1 / ray.direction.y
    inv_z = 1 / ray.direction.z
    tmin, tmax = inv_x >= 0 ? ((box.min.x - o.x) * inv_x, (box.max.x - o.x) * inv_x) :
                              ((box.max.x - o.x) * inv_x, (box.min.x - o.x) * inv_x)
    tymin, tymax = inv_y >= 0 ? ((box.min.y - o.y) * inv_y, (box.max.y - o.y) * inv_y) :
                                ((box.max.y - o.y) * inv_y, (box.min.y - o.y) * inv_y)
    (tmin > tymax || tymin > tmax) && return nothing
    (tymin > tmin || isnan(tmin)) && (tmin = tymin)
    (tymax < tmax || isnan(tmax)) && (tmax = tymax)
    tzmin, tzmax = inv_z >= 0 ? ((box.min.z - o.z) * inv_z, (box.max.z - o.z) * inv_z) :
                                ((box.max.z - o.z) * inv_z, (box.min.z - o.z) * inv_z)
    (tmin > tzmax || tzmin > tmax) && return nothing
    (tzmin > tmin || isnan(tmin)) && (tmin = tzmin)
    (tzmax < tmax || isnan(tmax)) && (tmax = tzmax)
    tmax < 0 && return nothing
    return ray_at(ray, tmin >= 0 ? tmin : tmax)
end

"""
    ray_intersects_box(ray, box)

Whether `ray` hits `box` (three.js `Ray.intersectsBox`).
"""
ray_intersects_box(ray::Ray, box::Box3) = ray_intersect_box(ray, box) !== nothing

"""
    ray_apply_matrix4(ray, m)

`ray` transformed by `m`: the origin as a point and the direction as a
normalized direction (three.js `Ray.applyMatrix4`).
"""
ray_apply_matrix4(ray::Ray, m::Mat4) =
    Ray(mat4_transform_point(m, ray.origin),
        normalize(mat4_transform_direction(m, ray.direction)))

# ------------------------------ Triangle ------------------------------

"""
    triangle_plane(triangle)

Plane containing `triangle` (three.js `Triangle.getPlane`).
"""
triangle_plane(tri::Triangle) = plane_from_coplanar_points(tri.a, tri.b, tri.c)

"""
    triangle_is_front_facing(triangle, direction)

Whether `triangle` faces against `direction`, i.e. its normal has a negative
dot product with it (three.js `Triangle.isFrontFacing`).
"""
triangle_is_front_facing(tri::Triangle, direction::Vec3) =
    dot(cross(tri.c - tri.b, tri.a - tri.b), direction) < 0

"""
    triangle_closest_point_to_point(triangle, point)

Point of `triangle` (including its edges) closest to `point` (three.js
`Triangle.closestPointToPoint`, after Ericson's Real-Time Collision Detection
5.1.5).
"""
function triangle_closest_point_to_point(tri::Triangle, p::Vec3)
    a, b, c = tri.a, tri.b, tri.c
    ab = b - a
    ac = c - a
    ap = p - a
    d1 = dot(ab, ap)
    d2 = dot(ac, ap)
    (d1 <= 0 && d2 <= 0) && return a + _zero_vec3(ap)
    bp = p - b
    d3 = dot(ab, bp)
    d4 = dot(ac, bp)
    (d3 >= 0 && d4 <= d3) && return b + _zero_vec3(ap)
    vc = d1 * d4 - d3 * d2
    if vc <= 0 && d1 >= 0 && d3 <= 0
        v = d1 / (d1 - d3)
        return a + ab * v
    end
    cp = p - c
    d5 = dot(ab, cp)
    d6 = dot(ac, cp)
    (d6 >= 0 && d5 <= d6) && return c + _zero_vec3(ap)
    vb = d5 * d2 - d1 * d6
    if vb <= 0 && d2 >= 0 && d6 <= 0
        w = d2 / (d2 - d6)
        return a + ac * w
    end
    va = d3 * d6 - d5 * d4
    if va <= 0 && (d4 - d3) >= 0 && (d5 - d6) >= 0
        w = (d4 - d3) / ((d4 - d3) + (d5 - d6))
        return b + (c - b) * w
    end
    denominator = 1 / (va + vb + vc)
    v = vb * denominator
    w = vc * denominator
    return a + ab * v + ac * w
end

# ------------------------------ MathUtils ------------------------------

"""
    map_linear(x, a1, a2, b1, b2)

Linear map of `x` from the range `[a1, a2]` to `[b1, b2]` (three.js
`MathUtils.mapLinear`).
"""
map_linear(x, a1, a2, b1, b2) = b1 + (x - a1) * (b2 - b1) / (a2 - a1)
function map_linear(x::Real, a1::Real, a2::Real, b1::Real, b2::Real)
    t = _interpolation_fraction(a1, a2, x)
    # A representable result can still have an unrepresentable fraction.
    # In that case scale by the output span before dividing.
    if !isfinite(_primal_value(t)) ||
       (iszero(_primal_value(t)) && _primal_value(x) != _primal_value(a1))
        return b1 + _interpolation_delta(x, a1) * _interpolation_delta(b2, b1) /
                    _interpolation_delta(a2, a1)
    end
    return _stable_lerp(b1, b2, t)
end

"""
    euclidean_modulo(n, m)

`((n % m) + m) % m` with the remainder `%` of JavaScript (Julia `rem`), so the
result has the sign of `m` (three.js `MathUtils.euclideanModulo`).
"""
euclidean_modulo(n::Real, m::Real) = rem(rem(n, m) + m, m)

"""
    inverse_lerp(x, y, value)

Fraction of the way `value` lies from `x` to `y`; zero when `x == y`
(three.js `MathUtils.inverseLerp`).
"""
function inverse_lerp(x, y, value)
    _primal_value(x) != _primal_value(y) && return _interpolation_fraction(x, y, value)
    return zero((value - x) / one(y - x))
end

"""
    damp(x, y, lambda, dt)

Frame-rate independent exponential smoothing from `x` toward `y`
(three.js `MathUtils.damp`, `lerp(x, y, 1 - exp(-lambda*dt))`).
"""
function damp(x, y, lambda, dt)
    t = 1 - exp(-lambda * dt)
    return (1 - t) * x + t * y
end

"""
    pingpong(x, length=1)

Value that moves back and forth between 0 and `length` as `x` increases
(three.js `MathUtils.pingpong`).
"""
pingpong(x, len=1) = len - abs(mod(x, len * 2) - len)

"""
    smoothstep(x, min, max)

Cubic Hermite step: 0 for `x <= min`, 1 for `x >= max`, `t²(3-2t)` between
(three.js `MathUtils.smoothstep`).
"""
function smoothstep(x, lo, hi)
    x <= lo && return zero((x - lo) / one(hi - lo))
    x >= hi && return one((x - lo) / one(hi - lo))
    t = _interpolation_fraction(lo, hi, x)
    return t * t * (3 - 2 * t)
end

"""
    smootherstep(x, min, max)

Ken Perlin's quintic step `t³(t(6t-15)+10)`, clamped like
[`smoothstep`](@ref) (three.js `MathUtils.smootherstep`).
"""
function smootherstep(x, lo, hi)
    x <= lo && return zero((x - lo) / one(hi - lo))
    x >= hi && return one((x - lo) / one(hi - lo))
    t = _interpolation_fraction(lo, hi, x)
    return t * t * t * (t * (t * 6 - 15) + 10)
end

# ========================== MathUtils ==========================
# three.js src/math/MathUtils.js. Functions that draw random numbers take a
# `random` keyword: a zero-argument function returning a Float64 in [0, 1),
# `rand` by default, where three.js calls Math.random().

"""
    deg_to_rad(degrees)
    rad_to_deg(radians)

Convert between degrees and radians with three.js `MathUtils.DEG2RAD` and
`RAD2DEG` (`MathUtils.degToRad`, `MathUtils.radToDeg`), computed in the
argument's floating-point type.
"""
deg_to_rad(degrees::AbstractFloat) = degrees * (oftype(degrees, π) / 180)
deg_to_rad(degrees::Real) = degrees * (π / 180)
@doc (@doc deg_to_rad)
rad_to_deg(radians::AbstractFloat) = radians * (180 / oftype(radians, π))
rad_to_deg(radians::Real) = radians * (180 / π)

"""
    rand_int(low, high; random=rand) -> Int

Random integer in `low:high` (three.js `MathUtils.randInt`:
`low + floor(random() * (high - low + 1))`).
"""
rand_int(low::Integer, high::Integer; random=rand) =
    Int(low) + floor(Int, random() * (Int(high) - Int(low) + 1))

"""
    rand_float(low, high; random=rand)

Random float in `[low, high)` (three.js `MathUtils.randFloat`).
"""
rand_float(low::Real, high::Real; random=rand) = low + random() * (high - low)

"""
    rand_float_spread(range; random=rand)

Random float in `(-range/2, range/2]` (three.js `MathUtils.randFloatSpread`:
`range * (0.5 - random())`).
"""
rand_float_spread(range::Real; random=rand) = range * (0.5 - random())

# Mulberry32 state of three.js MathUtils.seededRandom (initial seed 1234567).
const _SEEDED_RANDOM_STATE = Threads.Atomic{UInt32}(UInt32(1234567))

"""
    seeded_random([seed]) -> Float64

Deterministic pseudo-random number in [0, 1) from three.js's Mulberry32
generator (`MathUtils.seededRandom`). Passing an integer `seed` restarts the
sequence; three.js starts from seed 1234567. The state is shared by the whole
process, as in three.js, and advanced atomically.
"""
function seeded_random(seed::Integer)
    _SEEDED_RANDOM_STATE[] = seed % UInt32
    return seeded_random()
end

function seeded_random()
    t = Threads.atomic_add!(_SEEDED_RANDOM_STATE, 0x6d2b79f5) + 0x6d2b79f5
    t = (t ⊻ (t >> 15)) * (t | 0x00000001)
    t ⊻= t + (t ⊻ (t >> 7)) * (t | 0x0000003d)
    return Float64(t ⊻ (t >> 14)) / 4294967296.0
end

const _UUID_HEX = "0123456789abcdef"

"""
    generate_uuid(; random=rand) -> String

Random RFC 4122 version 4 UUID string in lower case (three.js
`MathUtils.generateUUID`, which draws four 32-bit words from `random()`).
"""
function generate_uuid(; random=rand)
    words = ntuple(_ -> trunc(Int64, random() * 4294967295.0) % UInt32, 4)
    d0, d1, d2, d3 = words
    bytes = (d0 & 0xff, d0 >> 8 & 0xff, d0 >> 16 & 0xff, d0 >> 24 & 0xff,
             d1 & 0xff, d1 >> 8 & 0xff, (d1 >> 16 & 0x0f) | 0x40, d1 >> 24 & 0xff,
             (d2 & 0x3f) | 0x80, d2 >> 8 & 0xff, d2 >> 16 & 0xff, d2 >> 24 & 0xff,
             d3 & 0xff, d3 >> 8 & 0xff, d3 >> 16 & 0xff, d3 >> 24 & 0xff)
    io = IOBuffer(sizehint=36)
    for (index, byte) in enumerate(bytes)
        index in (5, 7, 9, 11) && write(io, '-')
        write(io, _UUID_HEX[(byte >> 4) + 1], _UUID_HEX[(byte & 0x0f) + 1])
    end
    return String(take!(io))
end

"""
    is_power_of_two(value) -> Bool

Whether `value` is a positive integer power of two (three.js
`MathUtils.isPowerOfTwo`, MathUtils.js:288-292, which accepts any
integer-valued number).
"""
is_power_of_two(value::Integer) = value > 0 && (value & (value - 1)) == 0
is_power_of_two(value::Real) =
    isfinite(value) && value > 0 && isinteger(value) && significand(Float64(value)) == 1

"""
    ceil_power_of_two(value)
    floor_power_of_two(value)

Smallest power of two `>= value` and largest power of two `<= value` for
positive `value`, as Float64 (three.js `MathUtils.ceilPowerOfTwo` and
`floorPowerOfTwo`). The exponent is exact: three.js computes it as
`Math.log(value) / Math.LN2`, which rounds above `k` for some powers of two
`2^k` (the first is `2^29`), so its `ceilPowerOfTwo(2^29)` is `2^30`.
"""
function ceil_power_of_two(value::Real)
    x = Float64(value)
    x > 0 || throw(DomainError(value, "ceil_power_of_two needs a positive value"))
    isfinite(x) || return x
    return significand(x) == 1 ? x : ldexp(1.0, exponent(x) + 1)
end
@doc (@doc ceil_power_of_two)
function floor_power_of_two(value::Real)
    x = Float64(value)
    x > 0 || throw(DomainError(value, "floor_power_of_two needs a positive value"))
    isfinite(x) || return x
    return ldexp(1.0, exponent(x))
end

# ---------------------------- Box3 additions ----------------------------
# three.js src/math/Box3.js r186.

"""
    box3_from_points(points) -> Box3

Smallest box containing every point of `points` (three.js
`Box3.setFromPoints`); an empty collection gives the empty box `Box3()`.
"""
function box3_from_points(points)
    box = Box3()
    for point in points
        box = box3_expand_by_point(box, point)
    end
    return box
end

"""
    box3_from_array(values::AbstractVector) -> Box3

Box of the points stored as consecutive `x, y, z` triples in `values` (three.js
`Box3.setFromArray`). The length must be a multiple of 3.
"""
function box3_from_array(values::AbstractVector{<:Real})
    rem(length(values), 3) == 0 ||
        throw(ArgumentError("box3_from_array needs a length that is a multiple of 3"))
    box = Box3()
    for index in firstindex(values):3:lastindex(values)
        box = box3_expand_by_point(box, Vec3(values[index], values[index + 1],
                                             values[index + 2]))
    end
    return box
end

"""
    box3_from_center_and_size(center, size) -> Box3

Box centred on `center` with edge lengths `size` (three.js
`Box3.setFromCenterAndSize`).
"""
function box3_from_center_and_size(center::Vec3, size::Vec3)
    half = size * 0.5
    return Box3(center - half, center + half)
end

"""
    box3_expand_by_vector(box, v) -> Box3
    box3_expand_by_scalar(box, s) -> Box3

Grow `box` by `v` (per axis) or by `s` on every side (three.js
`Box3.expandByVector`, `Box3.expandByScalar`). Negative amounts shrink it.
"""
box3_expand_by_vector(box::Box3, v::Vec3) = Box3(box.min - v, box.max + v)
@doc (@doc box3_expand_by_vector)
box3_expand_by_scalar(box::Box3, s::Real) =
    Box3(Vec3(box.min.x + (-s), box.min.y + (-s), box.min.z + (-s)),
         Vec3(box.max.x + s, box.max.y + s, box.max.z + s))

"""
    box3_translate(box, offset) -> Box3

`box` moved by `offset` (three.js `Box3.translate`).
"""
box3_translate(box::Box3, offset::Vec3) = Box3(box.min + offset, box.max + offset)

"""
    box3_equals(a, b) -> Bool

Whether the corners of `a` and `b` compare equal with `==` per component
(three.js `Box3.equals`, which uses `===`: `0.0` equals `-0.0` and NaN equals
nothing).
"""
box3_equals(a::Box3, b::Box3) =
    # Component `==`, not the struct default (`===` on the bit patterns).
    a.min.x == b.min.x && a.min.y == b.min.y && a.min.z == b.min.z &&
    a.max.x == b.max.x && a.max.y == b.max.y && a.max.z == b.max.z

"""
    box3_contains_box(a, b) -> Bool

Whether `b` lies inside `a`, boundaries included (three.js `Box3.containsBox`).
"""
box3_contains_box(a::Box3, b::Box3) =
    a.min.x <= b.min.x && b.max.x <= a.max.x &&
    a.min.y <= b.min.y && b.max.y <= a.max.y &&
    a.min.z <= b.min.z && b.max.z <= a.max.z

"""
    box3_get_parameter(box, point) -> Vec3

Position of `point` relative to `box` as `(point - min) ./ (max - min)` (three.js
`Box3.getParameter`); an axis of zero size divides by zero, as in three.js.
"""
box3_get_parameter(box::Box3, p::Vec3) =
    Vec3((p.x - box.min.x) / (box.max.x - box.min.x),
         (p.y - box.min.y) / (box.max.y - box.min.y),
         (p.z - box.min.z) / (box.max.z - box.min.z))

# three.js satForAxes (Box3.js:784-808) for one axis.
@inline function _box_triangle_separated(axis::Vec3, v0::Vec3, v1::Vec3, v2::Vec3,
                                         extents::Vec3)
    r = extents.x * abs(axis.x) + extents.y * abs(axis.y) + extents.z * abs(axis.z)
    p0 = dot(v0, axis)
    p1 = dot(v1, axis)
    p2 = dot(v2, axis)
    return max(-max(p0, p1, p2), min(p0, p1, p2)) > r
end

"""
    box3_intersects_triangle(box, triangle) -> Bool

Separating-axis test of `box` against `triangle` (three.js
`Box3.intersectsTriangle`): the nine edge-cross-axis directions, the three box
axes and the triangle normal. An empty box intersects nothing.
"""
function box3_intersects_triangle(box::Box3, tri::Triangle)
    box3_is_empty(box) && return false
    center = (box.min + box.max) * 0.5
    extents = box.max - center
    v0 = tri.a - center
    v1 = tri.b - center
    v2 = tri.c - center
    f0 = v1 - v0
    f1 = v2 - v1
    f2 = v0 - v2
    for f in (f0, f1, f2)
        z = zero(f.x)
        _box_triangle_separated(Vec3(z, -f.z, f.y), v0, v1, v2, extents) && return false
    end
    for f in (f0, f1, f2)
        z = zero(f.x)
        _box_triangle_separated(Vec3(f.z, z, -f.x), v0, v1, v2, extents) && return false
    end
    for f in (f0, f1, f2)
        z = zero(f.x)
        _box_triangle_separated(Vec3(-f.y, f.x, z), v0, v1, v2, extents) && return false
    end
    o = one(extents.x)
    z = zero(extents.x)
    _box_triangle_separated(Vec3(o, z, z), v0, v1, v2, extents) && return false
    _box_triangle_separated(Vec3(z, o, z), v0, v1, v2, extents) && return false
    _box_triangle_separated(Vec3(z, z, o), v0, v1, v2, extents) && return false
    return !_box_triangle_separated(cross(f0, f1), v0, v1, v2, extents)
end

"""
    triangle_intersects_box(triangle, box) -> Bool

Same as [`box3_intersects_triangle`](@ref) (three.js `Triangle.intersectsBox`).
"""
triangle_intersects_box(tri::Triangle, box::Box3) = box3_intersects_triangle(box, tri)

"""
    mat4_rotation_from_euler(euler::Euler) -> Mat4

Pure rotation matrix of `euler` computed entry by entry as three.js
`Matrix4.makeRotationFromEuler` does (Matrix4.js:338-466), for each of the six
Tait-Bryan orders.
"""
function mat4_rotation_from_euler(euler::Euler)
    a, b = cos(euler.x), sin(euler.x)
    c, d = cos(euler.y), sin(euler.y)
    e, f = cos(euler.z), sin(euler.z)
    order = euler.order
    if order === :XYZ
        ae, af, be, bf = a * e, a * f, b * e, b * f
        m = (c * e, af + be * d, bf - ae * d,
             -c * f, ae - bf * d, be + af * d,
             d, -b * c, a * c)
    elseif order === :YXZ
        ce, cf, de, df = c * e, c * f, d * e, d * f
        m = (ce + df * b, a * f, cf * b - de,
             de * b - cf, a * e, df + ce * b,
             a * d, -b, a * c)
    elseif order === :ZXY
        ce, cf, de, df = c * e, c * f, d * e, d * f
        m = (ce - df * b, cf + de * b, -a * d,
             -a * f, a * e, b,
             de + cf * b, df - ce * b, a * c)
    elseif order === :ZYX
        ae, af, be, bf = a * e, a * f, b * e, b * f
        m = (c * e, c * f, -d,
             be * d - af, bf * d + ae, b * c,
             ae * d + bf, af * d - be, a * c)
    elseif order === :YZX
        ac, ad, bc, bd = a * c, a * d, b * c, b * d
        m = (c * e, f, -d * e,
             bd - ac * f, a * e, ad * f + bc,
             bc * f + ad, -b * e, ac - bd * f)
    elseif order === :XZY
        ac, ad, bc, bd = a * c, a * d, b * c, b * d
        m = (c * e, ac * f + bd, bc * f - ad,
             -f, a * e, b * e,
             d * e, ad * f - bc, bd * f + ac)
    else
        throw(ArgumentError("mat4_rotation_from_euler: unknown Euler order $(repr(order))"))
    end
    z = zero(m[1])
    o = one(m[1])
    return Mat4((m[1], m[2], m[3], z, m[4], m[5], m[6], z, m[7], m[8], m[9], z,
                 z, z, z, o))
end

"""
    mat4_rotation_from_quaternion(q::Quaternion) -> Mat4

Rotation matrix of `q` (three.js `Matrix4.makeRotationFromQuaternion`, which
composes a zero translation, `q` and unit scale).
"""
function mat4_rotation_from_quaternion(q::Quaternion)
    z = zero(q.x)
    o = one(q.x)
    return mat4_compose(Vec3(z, z, z), q, Vec3(o, o, o))
end

"""
    mat4_scale(m::Mat4, v::Vec3) -> Mat4

`m` with its first three columns multiplied by `v.x`, `v.y` and `v.z` (three.js
`Matrix4.scale`, the product `m * mat4_scaling(v)` without the extra rounding).
"""
function mat4_scale(m::Mat4, v::Vec3)
    e = m.e
    return Mat4((e[1] * v.x, e[2] * v.x, e[3] * v.x, e[4] * v.x,
                 e[5] * v.y, e[6] * v.y, e[7] * v.y, e[8] * v.y,
                 e[9] * v.z, e[10] * v.z, e[11] * v.z, e[12] * v.z,
                 e[13], e[14], e[15], e[16]))
end

"""
    mat4_premultiply(m, a) -> Mat4

`a * m` (three.js `Matrix4.premultiply`; `mat4_multiply(m, a)` is
`Matrix4.multiply`).
"""
mat4_premultiply(m::Mat4, a::Mat4) = mat4_multiply(a, m)

"""
    quat_random(; random=rand) -> Quaternion{Float64}

Uniformly distributed random unit quaternion (Shoemake's method, three.js
`Quaternion.random`). `random` is a zero-argument function returning a number in
[0, 1), called three times in three.js's order.
"""
function quat_random(; random=rand)
    theta1 = 2 * π * random()
    theta2 = 2 * π * random()
    x0 = random()
    r1 = sqrt(1 - x0)
    r2 = sqrt(x0)
    return Quaternion(r1 * sin(theta1), r1 * cos(theta1), r2 * sin(theta2),
                      r2 * cos(theta2))
end

"""
    quat_from_proper_euler(a, b, c, order::Symbol) -> Quaternion

Quaternion of the proper Euler angles `a`, `b`, `c` (radians) in the intrinsic
order `:XYX`, `:YZY`, `:ZXZ`, `:XZX`, `:YXY` or `:ZYZ` (three.js
`MathUtils.setQuaternionFromProperEuler`, which only warns on another order;
here it raises `ArgumentError`).
"""
function quat_from_proper_euler(a::Real, b::Real, c::Real, order::Symbol)
    c2 = cos(b / 2)
    s2 = sin(b / 2)
    c13 = cos((a + c) / 2)
    s13 = sin((a + c) / 2)
    c1_3 = cos((a - c) / 2)
    s1_3 = sin((a - c) / 2)
    c3_1 = cos((c - a) / 2)
    s3_1 = sin((c - a) / 2)
    order === :XYX && return Quaternion(c2 * s13, s2 * c1_3, s2 * s1_3, c2 * c13)
    order === :YZY && return Quaternion(s2 * s1_3, c2 * s13, s2 * c1_3, c2 * c13)
    order === :ZXZ && return Quaternion(s2 * c1_3, s2 * s1_3, c2 * s13, c2 * c13)
    order === :XZX && return Quaternion(c2 * s13, s2 * s3_1, s2 * c3_1, c2 * c13)
    order === :YXY && return Quaternion(s2 * c3_1, c2 * s13, s2 * s3_1, c2 * c13)
    order === :ZYZ && return Quaternion(s2 * s3_1, s2 * c3_1, c2 * s13, c2 * c13)
    throw(ArgumentError("quat_from_proper_euler: unknown order $(repr(order))"))
end

# Scale of each integer component type in three.js MathUtils.normalize and
# denormalize (MathUtils.js:383-470); Float32 values pass through.
_normalized_scale(::Type{UInt32}) = 4294967295.0
_normalized_scale(::Type{UInt16}) = 65535.0
_normalized_scale(::Type{UInt8}) = 255.0
_normalized_scale(::Type{Int32}) = 2147483647.0
_normalized_scale(::Type{Int16}) = 32767.0
_normalized_scale(::Type{Int8}) = 127.0
_normalized_scale(::Type{T}) where {T} =
    throw(ArgumentError("normalized component type must be Float32, UInt8/16/32 or Int8/16/32, got $T"))

"""
    normalize_component(value, T::Type) -> Float64
    denormalize_component(value, T::Type) -> Float64

Encode a float in `[0, 1]` (unsigned) or `[-1, 1]` (signed) as the integer
code of component type `T`, rounded half up, or decode a code back to a float
(three.js `MathUtils.normalize` and `MathUtils.denormalize`, which take the
type from the typed array). Signed decoding clamps at `-1`. `Float32` values
pass through unchanged.
"""
normalize_component(value::Real, ::Type{Float32}) = Float64(value)
normalize_component(value::Real, ::Type{T}) where {T} =
    round(value * _normalized_scale(T), RoundNearestTiesUp)
@doc (@doc normalize_component)
denormalize_component(value::Real, ::Type{Float32}) = Float64(value)
denormalize_component(value::Real, ::Type{T}) where {T<:Unsigned} =
    value / _normalized_scale(T)
denormalize_component(value::Real, ::Type{T}) where {T<:Signed} =
    max(value / _normalized_scale(T), -1.0)
denormalize_component(value::Real, ::Type{T}) where {T} = _normalized_scale(T)

"""
    triangle_interpolation(triangle, point, v1, v2, v3)

Value at `point` interpolated from the vertex values `v1`, `v2`, `v3` with the
barycentric coordinates of `point` in `triangle` (three.js
`Triangle.getInterpolation`). Returns `nothing` for a degenerate triangle,
where three.js returns `null`. The values may be numbers or `Vec2`/`Vec3`.
"""
function triangle_interpolation(tri::Triangle, p::Vec3, v1, v2, v3)
    bc = triangle_barycentric(tri, p)
    # triangle_barycentric's sentinel for a degenerate triangle.
    iszero(bc.x) && iszero(bc.y) && iszero(bc.z) && return nothing
    return v1 * bc.x + v2 * bc.y + v3 * bc.z
end

# ------------------------------ Matrix3 ------------------------------

"""
    mat3_from_mat4(m)

Upper-left 3×3 block of `m` (three.js `Matrix3.setFromMatrix4`).
"""
mat3_from_mat4(m::Mat4) = Mat3((m.e[1], m.e[2], m.e[3], m.e[5], m.e[6], m.e[7],
                                m.e[9], m.e[10], m.e[11]))

"""
    mat3_determinant(m)

Determinant of the 3×3 matrix `m` (three.js `Matrix3.determinant`).
"""
function mat3_determinant(m::Mat3)
    a, b, c, d, e, f, g, h, i = m.e
    return a * e * i - a * f * h - b * d * i + b * f * g + c * d * h - c * e * g
end

"""
    mat3_transpose(m)

Transpose of `m` (three.js `Matrix3.transpose`).
"""
function mat3_transpose(m::Mat3)
    e = m.e
    return Mat3((e[1], e[4], e[7], e[2], e[5], e[8], e[3], e[6], e[9]))
end

"""
    mat3_inverse(m)

Inverse of `m`; the zero matrix when `m` is singular (three.js
`Matrix3.invert`).
"""
function mat3_inverse(m::Mat3)
    n11, n21, n31, n12, n22, n32, n13, n23, n33 = m.e
    t11 = n33 * n22 - n32 * n23
    t12 = n32 * n13 - n33 * n12
    t13 = n23 * n12 - n22 * n13
    det = n11 * t11 + n21 * t12 + n31 * t13
    if iszero(_primal_value(det))
        z = zero(det) / one(det)
        return Mat3((z, z, z, z, z, z, z, z, z))
    end
    inv_det = 1 / det
    return Mat3((t11 * inv_det, (n31 * n23 - n33 * n21) * inv_det,
                 (n32 * n21 - n31 * n22) * inv_det,
                 t12 * inv_det, (n33 * n11 - n31 * n13) * inv_det,
                 (n31 * n12 - n32 * n11) * inv_det,
                 t13 * inv_det, (n21 * n13 - n23 * n11) * inv_det,
                 (n22 * n11 - n21 * n12) * inv_det))
end

"""
    mat3_normal_matrix(m::Mat4)

Inverse transpose of the upper-left 3×3 block of `m`, which transforms normals
(three.js `Matrix3.getNormalMatrix`).
"""
mat3_normal_matrix(m::Mat4) = mat3_transpose(mat3_inverse(mat3_from_mat4(m)))

"""
    mat3_set_uv_transform(tx, ty, sx, sy, rotation, cx, cy)

UV transform with offset `(tx, ty)`, repeat `(sx, sy)` and `rotation` about
the center `(cx, cy)` (three.js `Matrix3.setUvTransform`).
"""
function mat3_set_uv_transform(tx, ty, sx, sy, rotation, cx, cy)
    c, s = cos(rotation), sin(rotation)
    m13 = -sx * (c * cx + s * cy) + cx + tx
    m23 = -sy * (-s * cx + c * cy) + cy + ty
    a, b, d, e = sx * c, sx * s, -sy * s, sy * c
    z = zero(m13 * m23)
    # three.js `set` takes row-major arguments; elements are column-major.
    return Mat3((a + z, d + z, z, b + z, e + z, z, m13 + z, m23 + z, one(z)))
end

"""
    mat3_transform_vec3(m, v)

`m * v` (three.js `Vector3.applyMatrix3`).
"""
function mat3_transform_vec3(m::Mat3, v::Vec3)
    e = m.e
    return Vec3(e[1] * v.x + e[4] * v.y + e[7] * v.z,
                e[2] * v.x + e[5] * v.y + e[8] * v.z,
                e[3] * v.x + e[6] * v.y + e[9] * v.z)
end

"""
    *(a::Mat3, b::Mat3)

Matrix product `a * b` (three.js `Matrix3.multiplyMatrices`).
"""
function Base.:*(a::Mat3, b::Mat3)
    ae, be = a.e, b.e
    return Mat3(ntuple(Val(9)) do index
        column = (index - 1) ÷ 3
        row = (index - 1) % 3 + 1
        ae[row] * be[3column + 1] + ae[row + 3] * be[3column + 2] +
            ae[row + 6] * be[3column + 3]
    end)
end

# ------------------------- three.js Color API -------------------------
# Color3 holds linear working-space RGB, as three.js Color does under
# ColorManagement (src/math/ColorManagement.js). Constructors and queries
# take a `colorspace` of `:srgb` or `:linear`; their defaults follow
# three.js: hex values and CSS strings are sRGB, HSL and RGB components are
# in the working (linear) space. Color3 is immutable, so the three.js setters
# are functions returning a new color.

@noinline _throw_color_space(colorspace) =
    throw(ArgumentError("color space must be :srgb or :linear, got $(repr(colorspace))"))

@inline function _validated_color_space(colorspace)
    colorspace === :srgb || colorspace === :linear || _throw_color_space(colorspace)
    return colorspace
end

# three.js SRGBToLinear and LinearToSRGB (ColorManagement.js:205-215), with
# their rounded constants. Julia's `^` and V8's Math.pow can differ in the last
# bit, so the curved branch can be 1 ulp from three.js.
@inline _threejs_srgb_to_linear(c) =
    c < 0.04045 ? c * 0.0773993808 : (c * 0.9478672986 + 0.0521327014)^2.4
@inline _threejs_linear_to_srgb(c) =
    c < 0.0031308 ? c * 12.92 : 1.055 * c^0.41666 - 0.055

@inline _color_map(f, c::Color3) = Color3(f(c.r), f(c.g), f(c.b))

# ColorManagement.colorSpaceToWorking / workingToColorSpace.
@inline _color_to_working(c::Color3, colorspace::Symbol) =
    _validated_color_space(colorspace) === :srgb ? _color_map(_threejs_srgb_to_linear, c) : c
@inline _color_from_working(c::Color3, colorspace::Symbol) =
    _validated_color_space(colorspace) === :srgb ? _color_map(_threejs_linear_to_srgb, c) : c

"""
    color_convert_srgb_to_linear(c::Color3) -> Color3
    color_convert_linear_to_srgb(c::Color3) -> Color3

Apply three.js `SRGBToLinear` or `LinearToSRGB` to each channel (three.js
`Color.convertSRGBToLinear` and `Color.convertLinearToSRGB`). These use the
rounded constants of `ColorManagement.js`, unlike [`srgb_to_linear`](@ref),
which uses the exact IEC 61966-2-1 constants.
"""
color_convert_srgb_to_linear(c::Color3) = _color_map(_threejs_srgb_to_linear, c)
@doc (@doc color_convert_srgb_to_linear)
color_convert_linear_to_srgb(c::Color3) = _color_map(_threejs_linear_to_srgb, c)

"""
    color_from_hex(hex::Integer; colorspace=:srgb) -> Color3{Float64}

Color with the 24-bit `hex` value `0xRRGGBB`, given in `colorspace` and
converted to the linear working space (three.js `Color.setHex`, whose default
color space is sRGB). Bits above the low 24 are ignored, as three.js does.
"""
function color_from_hex(hex::Integer; colorspace::Symbol=:srgb)
    value = Int(hex & 0xffffff)
    srgb = Color3(((value >> 16) & 0xff) / 255, ((value >> 8) & 0xff) / 255,
                  (value & 0xff) / 255)
    return _color_to_working(srgb, colorspace)
end

# JavaScript Math.round rounds halves toward +Inf.
@inline _js_round(x) = round(x, RoundNearestTiesUp)

@noinline _throw_color_nan(what) =
    throw(ArgumentError("$what needs channels that are not NaN"))

"""
    color_hex(c::Color3; colorspace=:srgb) -> Int

`0xRRGGBB` integer of `c` in `colorspace` (three.js `Color.getHex`): each
channel is converted from the linear working space, clamped to [0, 1] and
rounded to 8 bits. A NaN channel raises `ArgumentError`.
"""
function color_hex(c::Color3; colorspace::Symbol=:srgb)
    out = _color_from_working(c, colorspace)
    (isnan(out.r) || isnan(out.g) || isnan(out.b)) && _throw_color_nan("color_hex")
    byte(x) = Int(_js_round(clamp(x * 255, 0, 255)))
    return byte(out.r) * 65536 + byte(out.g) * 256 + byte(out.b)
end

"""
    color_hex_string(c::Color3; colorspace=:srgb) -> String

Six lower-case hexadecimal digits of [`color_hex`](@ref) (three.js
`Color.getHexString`).
"""
color_hex_string(c::Color3; colorspace::Symbol=:srgb) =
    string(color_hex(c; colorspace); base=16, pad=6)

# three.js hue2rgb (Color.js:34-43).
@inline function _hue_to_rgb(p, q, t)
    t < 0 && (t += 1)
    t > 1 && (t -= 1)
    t < 1 / 6 && return p + (q - p) * 6 * t
    t < 1 / 2 && return q
    t < 2 / 3 && return p + (q - p) * 6 * (2 / 3 - t)
    return p
end

"""
    color_from_hsl(h, s, l; colorspace=:linear) -> Color3

Color with hue `h`, saturation `s` and lightness `l`, each in [0, 1], given in
`colorspace` (three.js `Color.setHSL`, whose default is the working color
space). `h` wraps with [`euclidean_modulo`](@ref); `s` and `l` are clamped.
"""
function color_from_hsl(h::Real, s::Real, l::Real; colorspace::Symbol=:linear)
    hue = euclidean_modulo(h, one(h))
    saturation = clamp(s, zero(s), one(s))
    lightness = clamp(l, zero(l), one(l))
    color = if saturation == 0
        Color3(lightness, lightness, lightness)
    else
        p = lightness <= 0.5 ? lightness * (1 + saturation) :
            lightness + saturation - lightness * saturation
        q = 2 * lightness - p
        Color3(_hue_to_rgb(q, p, hue + 1 / 3), _hue_to_rgb(q, p, hue),
               _hue_to_rgb(q, p, hue - 1 / 3))
    end
    return _color_to_working(color, colorspace)
end

"""
    color_hsl(c::Color3; colorspace=:linear) -> (h=..., s=..., l=...)

Hue, saturation and lightness of `c` in `colorspace`, each in [0, 1] (three.js
`Color.getHSL`, whose default is the working color space).
"""
function color_hsl(c::Color3; colorspace::Symbol=:linear)
    color = _color_from_working(c, colorspace)
    r, g, b = color.r, color.g, color.b
    high = max(r, g, b)
    low = min(r, g, b)
    lightness = (low + high) / 2
    if low == high
        return (h=zero(lightness), s=zero(lightness), l=lightness)
    end
    delta = high - low
    saturation = lightness <= 0.5 ? delta / (high + low) : delta / (2 - high - low)
    hue = if high == r
        (g - b) / delta + (g < b ? 6 : 0)
    elseif high == g
        (b - r) / delta + 2
    else
        (r - g) / delta + 4
    end
    return (h=hue / 6, s=saturation, l=lightness)
end

"""
    color_offset_hsl(c::Color3, h, s, l) -> Color3

`c` with `h`, `s` and `l` added to its working-space HSL components (three.js
`Color.offsetHSL`).
"""
function color_offset_hsl(c::Color3, h::Real, s::Real, l::Real)
    hsl = color_hsl(c)
    return color_from_hsl(hsl.h + h, hsl.s + s, hsl.l + l)
end

"""
    color_lerp(a::Color3, b::Color3, alpha) -> Color3

Channel-wise linear interpolation from `a` to `b` (three.js `Color.lerp` and
`Color.lerpColors`).
"""
color_lerp(a::Color3, b::Color3, alpha::Real) =
    Color3(a.r + (b.r - a.r) * alpha, a.g + (b.g - a.g) * alpha,
           a.b + (b.b - a.b) * alpha)

"""
    color_lerp_hsl(a::Color3, b::Color3, alpha) -> Color3

Interpolate the working-space hue, saturation and lightness of `a` towards
those of `b` (three.js `Color.lerpHSL`; the hue is interpolated linearly, not
along the shorter arc).
"""
function color_lerp_hsl(a::Color3, b::Color3, alpha::Real)
    p = color_hsl(a)
    q = color_hsl(b)
    # MathUtils.lerp: (1 - t) * x + t * y.
    mix(x, y) = (1 - alpha) * x + alpha * y
    return color_from_hsl(mix(p.h, q.h), mix(p.s, q.s), mix(p.l, q.l))
end

"""
    color_equals(a::Color3, b::Color3) -> Bool

Whether every channel compares equal with `==` (three.js `Color.equals`, which
uses `===`: `0.0` equals `-0.0` and NaN equals nothing).
"""
color_equals(a::Color3, b::Color3) = a.r == b.r && a.g == b.g && a.b == b.b

@noinline _throw_color_style(style, reason) =
    throw(ArgumentError("invalid color style $(repr(style)): $reason"))

# parseInt of a run of decimal digits, capped as Math.min(cap, parseInt(...)).
@inline function _css_capped_int(digits::AbstractString, cap::Int)
    value = tryparse(Int, digits)
    return value === nothing ? cap : min(cap, value)
end

# The regular expressions of three.js Color.setStyle (Color.js:296-440).
const _COLOR_STYLE_FUNCTION = r"^(\w+)\(([^\)]*)\)"
const _COLOR_STYLE_RGB = r"^\s*(\d+)\s*,\s*(\d+)\s*,\s*(\d+)\s*(?:,\s*(\d*\.?\d+)\s*)?$"
const _COLOR_STYLE_RGB_PERCENT =
    r"^\s*(\d+)\%\s*,\s*(\d+)\%\s*,\s*(\d+)\%\s*(?:,\s*(\d*\.?\d+)\s*)?$"
const _COLOR_STYLE_HSL =
    r"^\s*(\d*\.?\d+)\s*,\s*(\d*\.?\d+)\%\s*,\s*(\d*\.?\d+)\%\s*(?:,\s*(\d*\.?\d+)\s*)?$"
const _COLOR_STYLE_HEX = r"^\#([A-Fa-f\d]+)$"

"""
    color_from_style(style::AbstractString; colorspace=:srgb) -> Color3{Float64}

Parse a CSS color the way three.js `Color.setStyle` does: `rgb(r,g,b)` and
`rgba(...)` with integers (capped at 255) or percentages (capped at 100%),
`hsl(h,s%,l%)` and `hsla(...)`, `#rgb`, `#rrggbb`, and the CSS color keywords
of [`color_from_name`](@ref). The value is read in `colorspace` (sRGB by
default) and returned in the linear working space; an alpha component is
ignored. Where three.js only logs a warning or leaves the color unchanged (an
unknown model, keyword or hex length, malformed components, or an empty
string), this raises `ArgumentError`.
"""
function color_from_style(style::AbstractString; colorspace::Symbol=:srgb)
    _validated_color_space(colorspace)
    text = String(style)
    m = match(_COLOR_STYLE_FUNCTION, text)
    if m !== nothing
        model = m.captures[1]
        components = m.captures[2]
        if model == "rgb" || model == "rgba"
            c = match(_COLOR_STYLE_RGB, components)
            if c !== nothing
                return _color_to_working(
                    Color3(_css_capped_int(c.captures[1], 255) / 255,
                           _css_capped_int(c.captures[2], 255) / 255,
                           _css_capped_int(c.captures[3], 255) / 255), colorspace)
            end
            c = match(_COLOR_STYLE_RGB_PERCENT, components)
            if c !== nothing
                return _color_to_working(
                    Color3(_css_capped_int(c.captures[1], 100) / 100,
                           _css_capped_int(c.captures[2], 100) / 100,
                           _css_capped_int(c.captures[3], 100) / 100), colorspace)
            end
        elseif model == "hsl" || model == "hsla"
            c = match(_COLOR_STYLE_HSL, components)
            if c !== nothing
                return color_from_hsl(parse(Float64, c.captures[1]) / 360,
                                      parse(Float64, c.captures[2]) / 100,
                                      parse(Float64, c.captures[3]) / 100;
                                      colorspace=colorspace)
            end
        else
            _throw_color_style(style, "unknown color model $(model)")
        end
        _throw_color_style(style, "malformed $(model)() components")
    end
    m = match(_COLOR_STYLE_HEX, text)
    if m !== nothing
        hex = m.captures[1]
        if ncodeunits(hex) == 3
            digit(i) = parse(Int, hex[i:i]; base=16) / 15
            return _color_to_working(Color3(digit(1), digit(2), digit(3)), colorspace)
        elseif ncodeunits(hex) == 6
            return color_from_hex(parse(Int, hex; base=16); colorspace=colorspace)
        end
        _throw_color_style(style, "a hex color needs 3 or 6 digits")
    end
    isempty(text) && _throw_color_style(style, "empty string")
    return color_from_name(text; colorspace=colorspace)
end

"""
    color_from_name(name::AbstractString; colorspace=:srgb) -> Color3{Float64}

Color of a CSS color keyword such as `"skyblue"`, case-insensitive (three.js
`Color.setColorName` with its `Color.NAMES` table), read in `colorspace` and
returned in the linear working space. An unknown name raises `ArgumentError`.
"""
function color_from_name(name::AbstractString; colorspace::Symbol=:srgb)
    _validated_color_space(colorspace)
    hex = get(_SVG_COLOR_KEYWORDS, lowercase(String(name)), nothing)
    hex === nothing && _throw_color_style(name, "unknown color name")
    return color_from_hex(hex; colorspace=colorspace)
end

# Number.prototype.toFixed: the nearest multiple of 10^-digits to the exact
# binary value, ties to the larger magnitude.
function _js_to_fixed(x::Real, digits::Int)
    value = Rational{BigInt}(x)
    scaled = round(BigInt, abs(value) * big(10)^digits, RoundNearestTiesUp)
    text = lpad(string(scaled), digits + 1, '0')
    body = text[1:end-digits] * "." * text[end-digits+1:end]
    return value < 0 ? "-" * body : body
end

"""
    color_style(c::Color3; colorspace=:srgb) -> String

CSS string of `c` (three.js `Color.getStyle`): `"rgb(R,G,B)"` with each sRGB
channel times 255 rounded half up, or for `colorspace=:linear`
`"color(srgb-linear r g b)"` with three decimals.
"""
function color_style(c::Color3; colorspace::Symbol=:srgb)
    out = _color_from_working(c, colorspace)
    if colorspace === :linear
        isfinite(out.r) && isfinite(out.g) && isfinite(out.b) ||
            throw(ArgumentError("color_style needs finite channels"))
        return "color(srgb-linear $(_js_to_fixed(out.r, 3)) $(_js_to_fixed(out.g, 3)) " *
               "$(_js_to_fixed(out.b, 3)))"
    end
    isfinite(out.r) && isfinite(out.g) && isfinite(out.b) ||
        throw(ArgumentError("color_style needs finite channels"))
    channel(x) = string(Int(_js_round(x * 255)))
    return "rgb($(channel(out.r)),$(channel(out.g)),$(channel(out.b)))"
end

# ------------------------- ImprovedNoise -------------------------
# three.js examples/jsm/math/ImprovedNoise.js (r186), Ken Perlin's 2002
# improved noise, with the same operations in the same order.

# ImprovedNoise.js `_p` (its second half repeats the first, so p[k] is
# _IMPROVED_NOISE_P[(k & 255) + 1]).
const _IMPROVED_NOISE_P = (
    151, 160, 137, 91, 90, 15, 131, 13, 201, 95, 96, 53, 194, 233, 7, 225, 140, 36, 103, 30,
    69, 142, 8, 99, 37, 240, 21, 10, 23, 190, 6, 148, 247, 120, 234, 75, 0, 26, 197, 62, 94,
    252, 219, 203, 117, 35, 11, 32, 57, 177, 33, 88, 237, 149, 56, 87, 174, 20, 125, 136, 171,
    168, 68, 175, 74, 165, 71, 134, 139, 48, 27, 166, 77, 146, 158, 231, 83, 111, 229, 122, 60,
    211, 133, 230, 220, 105, 92, 41, 55, 46, 245, 40, 244, 102, 143, 54, 65, 25, 63, 161, 1,
    216, 80, 73, 209, 76, 132, 187, 208, 89, 18, 169, 200, 196, 135, 130, 116, 188, 159, 86,
    164, 100, 109, 198, 173, 186, 3, 64, 52, 217, 226, 250, 124, 123, 5, 202, 38, 147, 118,
    126, 255, 82, 85, 212, 207, 206, 59, 227, 47, 16, 58, 17, 182, 189, 28, 42, 223, 183, 170,
    213, 119, 248, 152, 2, 44, 154, 163, 70, 221, 153, 101, 155, 167, 43, 172, 9, 129, 22, 39,
    253, 19, 98, 108, 110, 79, 113, 224, 232, 178, 185, 112, 104, 218, 246, 97, 228, 251, 34,
    242, 193, 238, 210, 144, 12, 191, 179, 162, 241, 81, 51, 145, 235, 249, 14, 239, 107, 49,
    192, 214, 31, 181, 199, 106, 157, 184, 84, 204, 176, 115, 121, 50, 45, 127, 4, 150, 254,
    138, 236, 205, 93, 222, 114, 67, 29, 24, 72, 243, 141, 128, 195, 78, 66, 215, 61, 156, 180)

@inline _improved_noise_p(k::Int) = @inbounds _IMPROVED_NOISE_P[(k & 255) + 1]

# `floor(x) & 255` in JavaScript: ToInt32 (non-finite values become 0) of the
# floored value, then the low byte, which for an integer-valued double is
# its residue mod 256.
@inline _improved_noise_cell(f::Float64) = isfinite(f) ? Int(mod(f, 256.0)) : 0

@inline _improved_noise_fade(t) = t * t * t * (t * (t * 6 - 15) + 10)
@inline _improved_noise_lerp(a, b, t) = (1 - t) * a + t * b   # MathUtils.lerp

@inline function _improved_noise_grad(hash::Int, x, y, z)
    h = hash & 15
    u = h < 8 ? x : y
    v = h < 4 ? y : (h == 12 || h == 14) ? x : z
    return ((h & 1) == 0 ? u : -u) + ((h & 2) == 0 ? v : -v)
end

"""
    improved_noise(x, y, z)

Ken Perlin's improved 3D gradient noise at `(x, y, z)` (three.js
`ImprovedNoise.noise`, examples/jsm/math/ImprovedNoise.js), in about
`[-1, 1]` and zero at every integer lattice point. It uses the fixed
permutation table of three.js and repeats its arithmetic, so `Float64`
results equal three.js bit for bit. The lattice cell comes from the primal
value, so ForwardDiff `Dual` and reverse-mode inputs differentiate through
the smooth interpolation. A non-finite coordinate gives `NaN`, as in
three.js.
"""
function improved_noise(x::Real, y::Real, z::Real)
    fx = floor(Float64(_primal_value(x)))
    fy = floor(Float64(_primal_value(y)))
    fz = floor(Float64(_primal_value(z)))
    X = _improved_noise_cell(fx)
    Y = _improved_noise_cell(fy)
    Z = _improved_noise_cell(fz)
    x = x - fx
    y = y - fy
    z = z - fz
    x1 = x - 1
    y1 = y - 1
    z1 = z - 1
    u = _improved_noise_fade(x)
    v = _improved_noise_fade(y)
    w = _improved_noise_fade(z)
    A = _improved_noise_p(X) + Y
    AA = _improved_noise_p(A) + Z
    AB = _improved_noise_p(A + 1) + Z
    B = _improved_noise_p(X + 1) + Y
    BA = _improved_noise_p(B) + Z
    BB = _improved_noise_p(B + 1) + Z
    p = _improved_noise_p
    g = _improved_noise_grad
    l = _improved_noise_lerp
    return l(l(l(g(p(AA), x, y, z), g(p(BA), x1, y, z), u),
               l(g(p(AB), x, y1, z), g(p(BB), x1, y1, z), u), v),
             l(l(g(p(AA + 1), x, y, z1), g(p(BA + 1), x1, y, z1), u),
               l(g(p(AB + 1), x, y1, z1), g(p(BB + 1), x1, y1, z1), u), v),
             w)
end
