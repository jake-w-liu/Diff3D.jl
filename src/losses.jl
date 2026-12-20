# --------------------------------------------------------------------------
# Image-space loss functions for inverse rendering.
# All pure Julia, ForwardDiff compatible.
# --------------------------------------------------------------------------

function _checked_loss_image_size(image::AbstractArray, target::AbstractArray, label::String)
    size(image) == size(target) ||
        throw(ArgumentError("$label: image and target sizes must match; got $(size(image)) and $(size(target))"))
    H, W, C = size(image)
    (H > 0 && W > 0 && C > 0) ||
        throw(ArgumentError("$label: image dimensions must be positive; got $(size(image))"))
    return H, W, C
end

function _checked_ssim_window_size(window_size)
    window_size isa Bool &&
        throw(ArgumentError("loss_ssim: window_size must be an odd integer >= 3 (got $window_size)"))
    window_size isa Integer ||
        throw(ArgumentError("loss_ssim: window_size must be an odd integer >= 3 (got $window_size)"))
    (window_size >= 3 && isodd(window_size)) ||
        throw(ArgumentError("loss_ssim: window_size must be an odd integer >= 3 (got $window_size)"))
    return window_size
end

function _checked_ssim_constant(value, label::String)
    value isa Bool &&
        throw(ArgumentError("loss_ssim: $label must be positive and finite"))
    scalar = _primal_value(value)
    (isfinite(scalar) && scalar > zero(scalar)) ||
        throw(ArgumentError("loss_ssim: $label must be positive and finite"))
    return value
end

function _checked_silhouette_threshold(threshold)
    threshold isa Real && !(threshold isa Bool) ||
        throw(ArgumentError("loss_silhouette_iou: threshold must be finite and in [0, 1]"))
    scalar = _primal_value(threshold)
    (isfinite(scalar) && 0 <= scalar <= 1) ||
        throw(ArgumentError("loss_silhouette_iou: threshold must be finite and in [0, 1]"))
    return threshold
end

@inline _loss_accumulator_type(::Type{T}, ::Type{S}) where {T, S} =
    promote_type(Float32, float(promote_type(T, S)))

@inline _loss_computation_type(::Type{R}) where {R} =
    R <: Union{Float16,Float32} ? Float64 : R
@inline _loss_computation_type(::Type{ForwardDiff.Dual{Tag,V,N}}) where {Tag,V,N} =
    ForwardDiff.Dual{Tag,_loss_computation_type(V),N}

@inline _loss_difference(::Type{A}, x, y) where {A} = convert(A, x) - convert(A, y)

# Adjacent large integers can round to the same float. Compute the signed
# distance before conversion, including when the inputs are unsigned.
@inline _loss_difference(::Type{A}, x::Base.BitInteger, y::Base.BitInteger) where {A} =
    convert(A, _interpolation_delta(x, y))

@noinline function _loss_precise_average(
        image::Array{T,3}, target::Array{S,3}, ::Type{R}, squared::Bool
    ) where {T,S,R}
    # Widen all partials along with the primal, including for nested duals.
    W = _soft_wide_depth_type(R)
    return setprecision(BigFloat, 512) do
        total = zero(W)
        @inbounds for index in eachindex(image, target)
            difference = convert(W, image[index]) - convert(W, target[index])
            total += squared ? difference * difference : abs(difference)
        end
        return convert(R, total / length(image))
    end
end

@inline function _loss_average(image::Array{T,3}, target::Array{S,3}, squared::Bool) where {T,S}
    R = _loss_accumulator_type(T, S)
    A = _loss_computation_type(R)
    total = zero(A)
    correction = zero(A)
    @inbounds for i in eachindex(image, target)
        d = _loss_difference(A, image[i], target[i])
        term = squared ? d * d : abs(d)
        adjusted = term - correction
        next_total = total + adjusted
        correction = (next_total - total) - adjusted
        total = next_total
    end
    # An overflowing term or partial sum stays nonfinite through the
    # recurrence. Check once, including derivative lanes, outside the loop.
    if A <: Union{AbstractFloat,ForwardDiff.Dual} && !_soft_depth_finite(total)
        return _loss_precise_average(image, target, R, squared)
    end
    return convert(R, total / length(image))
end

"""
    loss_mse(image, target)

Mean squared error `sum((image - target)^2) / length(image)` between two
`(H, W, C)` image arrays of equal size, accumulated with compensated summation.
The result type is `promote_type(Float32, float(promote_type(T, S)))`;
`Float16` and `Float32` data are accumulated in `Float64`.
"""
function loss_mse(image::Array{T, 3}, target::Array{S, 3}) where {T, S}
    _checked_loss_image_size(image, target, "loss_mse")
    return _loss_average(image, target, true)
end

"""
    loss_l1(image, target)

Mean absolute error `sum(abs(image - target)) / length(image)` between two
`(H, W, C)` image arrays of equal size, with the accumulation and result type
of [`loss_mse`](@ref).
"""
function loss_l1(image::Array{T, 3}, target::Array{S, 3}) where {T, S}
    _checked_loss_image_size(image, target, "loss_l1")
    return _loss_average(image, target, false)
end

"""
    loss_ssim(image, target; window_size=7, C1=0.01^2, C2=0.03^2)

Structural-similarity loss `1 - mean(SSIM)`, so minimizing it maximizes SSIM.
SSIM is evaluated per channel on every fully contained `window_size` x
`window_size` uniform window (no padding), using window means, unbiased
(`n - 1`) variances and covariance, and the stabilizing constants `C1`, `C2`;
the mean runs over all windows of all channels. Float16 and Float32 inputs
accumulate in Float64. `window_size` must be an odd integer `>= 3` no larger
than either image dimension.

With several Julia threads, at least 1024 windows and an isbits accumulator
(`Float32`, `Float64`, ForwardDiff duals), windows are evaluated in parallel
and summed in the serial order, so the result does not depend on the thread
count. That path stores one partial sum per window column and channel.

For floating-point images with fixed floating-point stabilizers and ordinary
pixel magnitudes, reverse mode accumulates gradients in image-sized buffers.
Differentiated stabilizers and extreme values use the scalar tape.
"""
function loss_ssim(image::Array{T, 3}, target::Array{S, 3};
                   window_size=7, C1=0.01^2, C2=0.03^2) where {T, S}
    H, W, C = _checked_loss_image_size(image, target, "loss_ssim")
    # A 1-pixel window (window_size ≤ 1 ⇒ hw=0 ⇒ n=1) has zero local variance and
    # divides the (n-1) Bessel correction by zero, silently returning NaN.
    window_size = _checked_ssim_window_size(window_size)
    C1 = _checked_ssim_constant(C1, "C1")
    C2 = _checked_ssim_constant(C2, "C2")
    R = promote_type(Float32, float(promote_type(T, S, typeof(C1), typeof(C2))))
    A = _loss_computation_type(R)
    if min(H, W) < window_size
        throw(ArgumentError("loss_ssim: image of size $(H)x$(W) is smaller than the SSIM window (window_size=$(window_size))"))
    end
    hw = Int(window_size) ÷ 2
    if A === ADVar && (T === ADVar || S === ADVar) &&
       T <: Union{ADVar,Base.IEEEFloat} && S <: Union{ADVar,Base.IEEEFloat} &&
       C1 isa Base.IEEEFloat && C2 isa Base.IEEEFloat
        result = _ad_ssim_loss(image, target, hw, Float64(C1), Float64(C2))
        result === nothing || return result
    end
    C1 = convert(A, C1)
    C2 = convert(A, C2)
    constant_scales = (sqrt(C1), sqrt(C2))
    windows_i = (hw + 1):(H - hw)
    windows_j = (hw + 1):(W - hw)
    count = length(windows_i) * length(windows_j) * C
    if _ssim_parallel(A, count)
        loss_sum = _ssim_parallel_sum(image, target, windows_i,
                                      windows_j, C, hw, C1, C2, constant_scales)
    else
        loss_sum = zero(A)
        for c in 1:C, j in windows_j
            loss_sum += _ssim_column(image, target, windows_i, j, c, hw,
                                     C1, C2, constant_scales)
        end
    end
    return convert(R, loss_sum / count)
end

# Window evaluation is threaded only for isbits accumulators (no shared heap
# state or reverse tape) when Julia has several threads and enough windows.
_ssim_parallel(::Type{R}, windows::Int) where {R} =
    Threads.nthreads() > 1 && isbitstype(R) && windows >= 1024

# Use the same per-column reduction in serial and parallel, retaining
# only one scalar per column rather than every overlapping window.
function _ssim_column(image, target, windows_i, j, c, hw, C1::R, C2::R, scales) where {R}
    total = zero(R)
    for i in windows_i
        total += _ssim_window_loss(image, target, i, j, c, hw, C1, C2, scales)
    end
    return total
end

function _ssim_parallel_sum(image, target, windows_i, windows_j, C::Int,
                            hw::Int, C1::R, C2::R, constant_scales) where {R}
    columns = length(windows_j)
    partials = Vector{R}(undef, columns * C)
    Threads.@threads for column in eachindex(partials)
        c = (column - 1) ÷ columns + 1
        j = windows_j[(column - 1) % columns + 1]
        partials[column] = _ssim_column(image, target, windows_i, j, c, hw,
                                        C1, C2, constant_scales)
    end
    total = zero(R)
    for value in partials
        total += value
    end
    return total
end

# Write luminance as (L+ - L-)/(L+ + L-), where L± are the squared
# sum and difference of the means, with 2C1 added to L+. Structure
# has the same form with variances of x ± y and 2C2. Expanding one
# minus their product avoids subtracting almost identical numbers.
@inline function _ssim_loss(lp, lm, sp, sm)
    l = lp + lm
    s = sp + sm
    return 2 * ((lp / l) * (sm / s) + (lm / l) * (sp / s))
end

# Compute the moments of x + y and x - y from differences relative to
# each image's own center sample. That keeps the variance accurate
# for a small signal on a large constant background. Use a second pass
# for the centered variances to avoid subtracting nearly equal squares.
function _ssim_centered_moments(image, target, i, j, c, hw, C1::R, C2::R) where {R}
    rows = (i - hw):(i + hw)
    cols = (j - hw):(j + hw)
    n = length(rows) * length(cols)
    x0, y0 = image[i, j, c], target[i, j, c]
    p0 = convert(R, x0) + convert(R, y0)
    m0 = _loss_difference(R, x0, y0)
    ps, ms = zero(R), zero(R)
    @inbounds for col in cols
        for row in rows
            dx = _loss_difference(R, image[row, col, c], x0)
            dy = _loss_difference(R, target[row, col, c], y0)
            ps += dx + dy
            ms += dx - dy
        end
    end
    dp, dm = ps / n, ms / n
    vp, vm = zero(R), zero(R)
    @inbounds for col in cols
        for row in rows
            dx = _loss_difference(R, image[row, col, c], x0)
            dy = _loss_difference(R, target[row, col, c], y0)
            vp += ((dx + dy) - dp)^2
            vm += ((dx - dy) - dm)^2
        end
    end
    p, m = p0 + dp, m0 + dm
    lp, lm = p^2 + 2C1, m^2
    sp, sm = vp / (n - 1) + 2C2, vm / (n - 1)
    return (; x0, y0, dp, dm, p, m, lp, lm, sp, sm)
end

function _ssim_centered_window(image, target, i, j, c, hw, C1, C2)
    (; lp, lm, sp, sm) = _ssim_centered_moments(image, target, i, j, c, hw, C1, C2)
    # If any intermediate exceeded Float64 range, use the scaled path.
    isfinite(_primal_value(lp) + _primal_value(lm) + _primal_value(sp) + _primal_value(sm)) ||
        return nothing
    return _ssim_loss(lp, lm, sp, sm)
end

# Loss of the window centred at (i, j) in channel c, in accumulator type R.
function _ssim_window_loss(image, target, i::Int, j::Int, c::Int, hw::Int,
                           C1::R, C2::R, constant_scales) where {R}
    if _primal_value(C1) isa Float64 &&
       min(_primal_value(C1), _primal_value(C2)) >= floatmin(Float64)
        value = _ssim_centered_window(image, target, i, j, c, hw, C1, C2)
        value === nothing || return value
    end
    sqrt_C1, sqrt_C2 = constant_scales
    # Local means
    μx = zero(R)
    μy = zero(R)
    raw_scale = sqrt_C2
    n = 0
    # Only fully contained windows reach this function.
    @inbounds for dj in -hw:hw
        for di in -hw:hw
            n += 1
            x = convert(R, image[i+di, j+dj, c])
            y = convert(R, target[i+di, j+dj, c])
            raw_scale =
                max(raw_scale, abs(x), abs(y))
            if n == 1
                μx = x
                μy = y
            else
                factor = one(R) / n
                μx = _stable_lerp(μx, x, factor)
                μy = _stable_lerp(μy, y, factor)
            end
        end
    end

    sp, sm = _ssim_structure(image, target, i, j, c, hw, C2, sqrt_C2, μx, μy,
                             raw_scale, n)
    mean_scale = max(abs(μx), abs(μy), sqrt_C1)
    # Subtract before scaling if the operands have the same sign. The
    # larger of the sum and difference can overflow without scaling.
    same_sign = signbit(_primal_value(μx)) == signbit(_primal_value(μy))
    plus = same_sign ? μx / mean_scale + μy / mean_scale : (μx + μy) / mean_scale
    minus = same_sign ? (μx - μy) / mean_scale : μx / mean_scale - μy / mean_scale
    scaled_C1 = (C1 / mean_scale) / mean_scale
    return _ssim_loss(plus * plus + 2scaled_C1, minus * minus, sp, sm)
end

function _ssim_structure(image, target, i, j, c, hw, C2::R, sqrt_C2, μx, μy,
                         raw_scale, n) where {R}
    # The means are convex combinations of samples, so |dx| and |dy| are
    # bounded by twice raw_scale. Keep headroom for their squared sums and
    # for the stabilizer in the final ratio. With normal C2, underflow of
    # an individual squared deviation is below the ratio's working precision.
    if R <: Base.IEEEFloat && C2 >= floatmin(R) && raw_scale <= sqrt(floatmax(R) / n) / 4
        return _ssim_unscaled_structure(image, target, i, j, c, hw, C2, μx, μy, n)
    end
    # Variances of x + y and x - y. Keep the accumulators scaled
    # to the largest deviation seen so squared HDR values cannot
    # overflow before the bounded SSIM ratio is formed.
    plus2 = zero(R)
    minus2 = zero(R)
    deviation_scale = sqrt_C2
    @inbounds for dj in -hw:hw
        for di in -hw:hw
            x = convert(R, image[i+di, j+dj, c])
            y = convert(R, target[i+di, j+dj, c])
            dx = x - μx
            dy = y - μy
            finite_dx = isfinite(dx)
            finite_dy = isfinite(dy)
            next_scale =
                finite_dx && finite_dy ?
                max(deviation_scale, abs(dx), abs(dy)) :
                max(deviation_scale, raw_scale)
            if next_scale > deviation_scale
                ratio = deviation_scale / next_scale
                ratio2 = ratio * ratio
                plus2 *= ratio2
                minus2 *= ratio2
                deviation_scale = next_scale
            end
            scaled_dx = finite_dx ?
                dx / deviation_scale :
                x / deviation_scale -
                μx / deviation_scale
            scaled_dy = finite_dy ?
                dy / deviation_scale :
                y / deviation_scale -
                μy / deviation_scale
            plus2 += (scaled_dx + scaled_dy)^2
            minus2 += (scaled_dx - scaled_dy)^2
        end
    end
    scaled_C2 = (C2 / deviation_scale) / deviation_scale
    return plus2 / (n - 1) + 2scaled_C2, minus2 / (n - 1)
end

function _ssim_unscaled_structure(image, target, i, j, c, hw, C2::R, μx, μy,
                                  n) where {R}
    plus2 = zero(R)
    minus2 = zero(R)
    @inbounds for dj in -hw:hw, di in -hw:hw
        dx = convert(R, image[i+di, j+dj, c]) - μx
        dy = convert(R, target[i+di, j+dj, c]) - μy
        plus2 += (dx + dy)^2
        minus2 += (dx - dy)^2
    end
    return plus2 / (n - 1) + 2C2, minus2 / (n - 1)
end

# Per-pixel brightness as the max over the channels that exist, so a grayscale
# (H×W×1) or 2-channel silhouette/mask is handled instead of indexing past the
# end of the array with a BoundsError (the sibling losses accept any channel
# count too).
@inline function _silhouette_brightness(img, i, j)
    value = img[i, j, 1]
    @inbounds for channel in 2:size(img, 3)
        value = max(value, img[i, j, channel])
    end
    return value
end

"""
    loss_silhouette_iou(image, target; threshold=0.05)

Soft silhouette intersection-over-union loss `1 - IoU`. Each pixel's
occupancy is a steep sigmoid (slope 200) of its brightest channel minus
`threshold`, rescaled so a black pixel has occupancy 0; the intersection and
union sum the per-pixel minimum and maximum occupancies. A `1e-8` smoothing term
makes two empty silhouettes give loss 0. `threshold` must lie in `[0, 1]`.
"""
function loss_silhouette_iou(image::Array{T, 3}, target::Array{S, 3};
                              threshold=0.05) where {T, S}
    H, W, _ = _checked_loss_image_size(image, target, "loss_silhouette_iou")
    threshold = _checked_silhouette_threshold(threshold)
    R = promote_type(Float32, float(promote_type(T, S, typeof(threshold))))
    A = _loss_computation_type(R)
    level = convert(A, threshold)
    slope = 200
    black = exp(-level * slope)

    # Write occupancy at x as (1 - exp(-s*x)) / (1 + exp(s*(level-x))).
    # Clip negative brightness first. Since level <= 1, the exponent is at
    # most 200, which fits the widened accumulator even for Float16 masks.
    difference = zero(A)
    union_val = zero(A)
    for j in 1:W, i in 1:H
        x = max(convert(A, _silhouette_brightness(image, i, j)), zero(A))
        y = max(convert(A, _silhouette_brightness(target, i, j)), zero(A))
        hi = max(x, y)
        lo = min(x, y)
        A <: AbstractFloat && iszero(hi) && continue
        u = exp((level - hi) * slope)
        weight = inv(one(A) + u)
        # Use expm1 for nearby arguments, where subtracting the two
        # exponentials would sacrifice precision.
        scaled = hi * slope
        occupancy = weight * (_primal_value(scaled) < 0.5 ?
                              -expm1(-scaled) : one(A) - black * u)
        union_val += occupancy
        if A <: AbstractFloat && iszero(lo)
            difference += occupancy
        else
            # Sum union minus intersection directly. Factoring the
            # difference also resolves nearly saturated silhouettes.
            v = exp((level - lo) * slope)
            gap = (hi - lo) * slope
            delta = 0 < _primal_value(gap) < 0.5 ? -v * expm1(-gap) : v - u
            difference += (delta / (one(A) + v)) * weight * (one(A) + black)
        end
    end
    return convert(R, difference / (union_val + convert(A, 1e-8)))
end
