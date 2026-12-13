# --------------------------------------------------------------------------
# Minimal reverse-mode automatic differentiation (a Wengert-list / tape engine),
# pure Julia, no external dependencies. `ADVar <: Real` flows through the same
# generic math used by the soft rasterizer, so a scalar loss over high-dimensional
# parameters (vertex positions, per-face colours) gets its full gradient in a
# single backward traversal of the recorded operations.
#
# This is the engine's own Float64 reverse mode. Correctness is validated against
# ForwardDiff and independent derivative oracles in the test suite.
# --------------------------------------------------------------------------

# Parents and partials are stored inline (unset parent fields mark leaves and
# unary nodes), so recording an operation allocates one fixed-size object.
"""
    ADVar

Reverse-mode automatic-differentiation scalar used by [`reverse_gradient`](@ref)
and [`reverse_value_gradient`](@ref). Its primal value and returned gradients
use `Float64`. Intermediate adjoints retain a wider exponent when needed.
Arithmetic, comparisons, and the elementary functions of Base
(including the trigonometric, hyperbolic, exponential, logarithmic, power,
rounding, `fma`, `hypot`, `min`/`max`, `mod`/`rem` and `rem2pi` families) are
recorded on a task-local tape while a gradient pass is active; other `Real`
types promote to `ADVar`. At nonsmooth points the recorded derivative is a
selected branch derivative (for example, `min`/`max` ties select the first
argument), which can differ from ForwardDiff's choice there.

Comparisons use the value alone. `iszero` and `isone` are also `false` for any
value that depends on a differentiated input, as for a `ForwardDiff.Dual` with
nonzero partials, so generic code that skips work for a scalar equal to 0 or 1
(`mul!`, `lmul!`, `normalize`) keeps its derivative.
"""
mutable struct ADVar <: Real
    val::Float64
    adj::Float64                 # accumulated adjoint (∂output/∂this)
    p1::Float64
    p2::Float64
    dep::Bool                    # depends on a differentiated input
    a1::ADVar
    a2::ADVar
    ADVar(val::Float64, ::Tuple{}, ::Tuple{}) = new(val, 0.0, 0.0, 0.0, false)
    ADVar(val::Float64, a::Tuple{ADVar}, p::Tuple{Any}) =
        new(val, 0.0, p[1], 0.0, a[1].dep, a[1])
    ADVar(val::Float64, a::Tuple{ADVar,ADVar}, p::Tuple{Any,Any}) =
        new(val, 0.0, p[1], p[2], a[1].dep | a[2].dep, a[1], a[2])
end

# A finite mantissa and separate binary exponent preserve a nonzero tangent
# through a product or quotient outside Float64's range. Nonfinite mantissas
# represent actual IEEE exceptions, never a saturated finite magnitude.
struct _ADWide <: Real
    parts::_FloatRepresentation{Float64}
end

@inline _ADWide(value::Float64) = _ADWide(isfinite(value) ?
    _float_value_representation(value) : _FloatRepresentation(value, 0, true))
Base.convert(::Type{_ADWide}, value::Union{Float64,Int}) = _ADWide(Float64(value))
Base.promote_rule(::Type{_ADWide}, ::Type{Float64}) = _ADWide
Base.zero(::Type{_ADWide}) = _ADWide(0.0)
Base.zero(::_ADWide) = zero(_ADWide)
Base.iszero(x::_ADWide) = !x.parts.nonzero
Base.isfinite(x::_ADWide) = isfinite(x.parts.mantissa)
Base.signbit(x::_ADWide) = signbit(x.parts.mantissa)
Base.Float64(x::_ADWide) = _float_representation_value(x.parts)

# Substitute a finite sign-bearing value only when arithmetic already has a
# nonfinite operand or a zero denominator. A nonzero wide value must not round
# to zero before multiplication by an actual infinity.
@inline _ad_wide_class(x::_ADWide) = isfinite(x) && !iszero(x) ?
    copysign(1.0, x.parts.mantissa) : x.parts.mantissa
Base.:+(a::_ADWide, b::_ADWide) = _ADWide(isfinite(a) && isfinite(b) ?
    _float_representation_add(a.parts, b.parts) :
    _ADWide(_ad_wide_class(a) + _ad_wide_class(b)).parts)
Base.:-(a::_ADWide) = _ADWide(_float_representation_negate(a.parts))
Base.:-(a::_ADWide, b::_ADWide) = a + (-b)
Base.:*(a::_ADWide, b::_ADWide) = _ADWide(isfinite(a) && isfinite(b) ?
    _float_representation_multiply(a.parts, b.parts) :
    _ADWide(_ad_wide_class(a) * _ad_wide_class(b)).parts)
function Base.:/(a::_ADWide, b::_ADWide)
    (isfinite(a) && isfinite(b) && !iszero(a) && !iszero(b)) ||
        return _ADWide(_ad_wide_class(a) / _ad_wide_class(b))
    mantissa, correction = frexp(a.parts.mantissa / b.parts.mantissa)
    return _ADWide(_FloatRepresentation(
        mantissa, a.parts.exponent - b.parts.exponent + correction, true))
end
Base.:<=(a::_ADWide, b::_ADWide) = isfinite(a) && isfinite(b) ?
    (a - b).parts.mantissa <= 0.0 : _ad_wide_class(a) <= _ad_wide_class(b)
Base.:>=(a::_ADWide, b::_ADWide) = b <= a

for op in (:+, :-, :*, :/)
    @eval begin
        Base.$op(a::_ADWide, b::Union{Float64,Int}) = Base.$op(a, _ADWide(Float64(b)))
        Base.$op(a::Union{Float64,Int}, b::_ADWide) = Base.$op(_ADWide(Float64(a)), b)
    end
end

@inline _ad_preserve_range(value::Float64, a::Float64, b::Float64) =
    (!isfinite(value) || abs(value) < floatmin(Float64)) &&
    isfinite(a) && isfinite(b) && !iszero(a) && !iszero(b)

@inline function _ad_times(a::Float64, b::Float64)
    value = a * b
    return _ad_preserve_range(value, a, b) ? _ADWide(a) * _ADWide(b) : value
end
@inline _ad_times(a, b) = a * b

@inline function _ad_divided(a::Float64, b::Float64)
    value = a / b
    return _ad_preserve_range(value, a, b) ? _ADWide(a) / _ADWide(b) : value
end
@inline _ad_divided(a, b) = a / b

@inline function _ad_plus(a::Float64, b::Float64)
    value = a + b
    return !isfinite(value) && isfinite(a) && isfinite(b) ? _ADWide(a) + _ADWide(b) : value
end
@inline _ad_plus(a, b) = a + b

function _ad_wide_scale_decay(scale::_ADWide, value::Float64)
    iszero(scale) && return scale
    isfinite(scale) || return scale
    decay = exp(value)
    decay >= floatmin(Float64) && return scale * decay
    ln2 = 0x1.62e42fefa39efp-1          # nearest Float64 to log(2)
    ln2_tail = 0x1.abc9e3b39803fp-56     # residual of log(2) minus ln2
    binary = value / ln2
    # Add the seed exponent before applying the wider carrier's own range.
    # Int128 also covers a decay exponent just below Int's lower endpoint
    # whose product with a large positive seed still fits the carrier.
    # Even the largest seed exponent cannot recover three times the carrier's
    # lower bound. The margin allows for rounding of the binary logarithm.
    binary < 3.0 * Float64(typemin(Int)) && return zero(_ADWide)
    exponent = floor(Int128, binary)
    n = Float64(exponent)
    remainder = fma(-n, ln2_tail, fma(-n, ln2, value))
    # At large |n| the rounded quotient need not be accurate to one integer.
    # Reduce its small residual before forming the exponential mantissa.
    shift = floor(Int, remainder / ln2)
    reduced = fma(-Float64(shift), ln2_tail, fma(-Float64(shift), ln2, remainder))
    mantissa, correction = frexp(scale.parts.mantissa * exp(reduced))
    combined = Int128(scale.parts.exponent) + exponent + shift + correction
    combined < typemin(Int) && return zero(_ADWide)
    return _ADWide(_FloatRepresentation(mantissa, combined, true))
end

const _ADPartialPair = Tuple{_ADWide,_ADWide}

# The two side tables are allocated only for a pass that encounters extended
# values. Keeping them per pass preserves task-local nesting and the node size.
mutable struct _ADRangeState
    partials::Union{Nothing,IdDict{ADVar,_ADPartialPair}}
    adjoints::Union{Nothing,IdDict{ADVar,_ADWide}}
end
_ADRangeState() = _ADRangeState(nothing, nothing)

@inline function _ad_adjoint(state::_ADRangeState, node::ADVar)
    wide = state.adjoints
    wide === nothing && return node.adj
    value = get(wide, node, nothing)
    return value === nothing ? node.adj : value
end

@inline _ad_as_wide(x::_ADWide) = x
@inline _ad_as_wide(x::Real) = _ADWide(Float64(x))

function _ad_store_adjoint!(state::_ADRangeState, node::ADVar, value::_ADWide)
    rounded = Float64(value)
    node.adj = rounded
    if !isfinite(value) || iszero(value) || (isfinite(rounded) && abs(rounded) >= floatmin(Float64))
        state.adjoints === nothing || delete!(state.adjoints, node)
    else
        state.adjoints === nothing && (state.adjoints = IdDict{ADVar,_ADWide}())
        state.adjoints[node] = value
    end
    return nothing
end

@inline function _ad_add_adjoint!(state::_ADRangeState, node::ADVar, value::Float64)
    current = _ad_adjoint(state, node)
    if current isa Float64
        combined = current + value
        if isfinite(combined) || !isfinite(current) || !isfinite(value)
            node.adj = combined
            return nothing
        end
    end
    return _ad_store_adjoint!(state, node, _ad_as_wide(current) + _ADWide(value))
end

@inline function _ad_add_adjoint!(state::_ADRangeState, node::ADVar, value::_ADWide)
    return _ad_store_adjoint!(state, node, _ad_as_wide(_ad_adjoint(state, node)) + value)
end

@noinline function _ad_range_edge!(state::_ADRangeState, parent::ADVar, adjoint, partial)
    return _ad_add_adjoint!(state, parent, _ad_times(adjoint, partial))
end

@inline function _ad_float_edge!(state::_ADRangeState, parent::ADVar,
                                 adjoint::Float64, partial::Float64)
    product = adjoint * partial
    combined = parent.adj + product
    if isfinite(combined) && (abs(product) >= floatmin(Float64) || iszero(partial))
        parent.adj = combined
        return true
    end
    _ad_range_edge!(state, parent, adjoint, partial)
    return false
end

@noinline function _ad_range_node!(state::_ADRangeState, node::ADVar)
    a = _ad_adjoint(state, node)
    iszero(a) && return nothing
    wide = state.partials
    partials = wide === nothing ? nothing : get(wide, node, nothing)
    p1, p2 = partials === nothing ? (node.p1, node.p2) : partials
    _ad_range_edge!(state, node.a1, a, p1)
    isdefined(node, :a2) && _ad_range_edge!(state, node.a2, a, p2)
    return nothing
end

@inline _primal_value(value::ADVar) = value.val
# Pixel centres are constants; keep them off the reverse tape.
@inline _soft_pixel_center(::Type{ADVar}, index::Int) = Float64(index) - 0.5

# Per-task stack of active tapes (operations recorded in creation = topological
# order). Task-local so concurrent reverse_gradient calls (e.g. Threads.@threads
# over independent gradients) never corrupt each other's tape, and a STACK so a
# nested reverse_gradient records onto its own tape without wiping the enclosing
# pass's graph. ADVars reference their parents directly, so the tape is only an
# ordering for the backward pass. Emptied tapes keep their capacity for the next
# pass on the same task; emptying releases every recorded node.
#
# `pullbacks` parallels `stack`: each entry lists `position => pullback` pairs
# for fused multi-input/multi-output operations (see `_ad_record_pullback!`).
struct _ADTapeState
    stack::Vector{Vector{ADVar}}
    spare::Vector{Vector{ADVar}}
    pullbacks::Vector{Vector{Pair{Int,Any}}}
    ranges::Vector{_ADRangeState}
end

const _AD_SPARE_TAPES = 2
const _AD_SPARE_TAPE_CAPACITY = 1 << 20

function _ad_tape_state()
    tls = task_local_storage()
    # Key by the module's own type. A second loaded copy of Diff3D on
    # this task has identically named but incompatible scratch types.
    state = get(tls, _ADTapeState, nothing)
    if state === nothing
        state = _ADTapeState(Vector{ADVar}[], Vector{ADVar}[],
                             Vector{Pair{Int,Any}}[], _ADRangeState[])
        tls[_ADTapeState] = state
    end
    return state::_ADTapeState
end

@inline _ad_tape_stack() = _ad_tape_state().stack

function _ad_acquire_tape!(state::_ADTapeState, n::Int)
    isempty(state.spare) || return pop!(state.spare)
    tape = ADVar[]
    sizehint!(tape, n <= typemax(Int) ÷ 3 ? max(16, 3n) : n)
    return tape
end

function _ad_release_tape!(state::_ADTapeState, tape::Vector{ADVar})
    retain = length(tape) <= _AD_SPARE_TAPE_CAPACITY &&
             length(state.spare) < _AD_SPARE_TAPES
    empty!(tape)
    retain && push!(state.spare, tape)
    return nothing
end

@inline function _ad_record(val::Float64, args::Tuple, partials::Tuple)
    any(p -> p isa _ADWide, partials) && return _ad_record_wide(val, args, partials)
    v = ADVar(val, args, partials)
    stack = _ad_tape_stack()
    isempty(stack) || push!(@inbounds(stack[end]), v)   # record only while a gradient pass is active
    return v
end

@noinline function _ad_record_wide(val::Float64, args::Tuple, partials::Tuple)
    v = ADVar(val, args, map(Float64, partials))
    state = _ad_tape_state()
    if !isempty(state.stack)
        push!(state.stack[end], v)
        range = state.ranges[end]
        range.partials === nothing && (range.partials = IdDict{ADVar,_ADPartialPair}())
        p2 = length(partials) == 2 ? _ad_as_wide(partials[2]) : zero(_ADWide)
        range.partials[v] = (_ad_as_wide(partials[1]), p2)
    end
    return v
end

_ad_constant(x::Real) = ADVar(Float64(x), (), ())

# A recorded leaf whose value depends on the differentiated inputs: a gradient
# input, or an output of a fused operation whose pullback reaches them.
@inline function _ad_dependent_leaf(val::Float64)
    v = _ad_record(val, (), ())
    v.dep = true
    return v
end

# Whether this task is inside a reverse pass that records operations.
@inline _ad_recording() = !isempty(_ad_tape_stack())

# Register a fused operation's pullback on the active tape. Its outputs must be
# leaves recorded immediately before this call, after all of its inputs. The
# backward sweep calls `pullback(tape, range)` once every node recorded after the
# outputs has propagated its adjoint and before any node at or below the last
# output is visited. The pullback uses `_ad_adjoint` and `_ad_add_adjoint!` to
# keep the range of its outputs and inputs. It must not record.
function _ad_record_pullback!(pullback)
    state = _ad_tape_state()
    isempty(state.stack) && return nothing
    push!(@inbounds(state.pullbacks[end]),
          length(@inbounds(state.stack[end])) => pullback)
    return nothing
end

ADVar(x::Real) = _ad_record(Float64(x), (), ())     # leaf / constant
ADVar(x::ADVar) = x

Base.convert(::Type{ADVar}, x::Real) = x isa ADVar ? x : ADVar(x)
Base.convert(::Type{ADVar}, x::ADVar) = x
Base.promote_rule(::Type{ADVar}, ::Type{<:Real}) = ADVar
# Base declares promote_rule(BigFloat, <:Real) = BigFloat, which would disagree
# with the rule above and make promote_type recurse without end.
Base.promote_rule(::Type{BigFloat}, ::Type{ADVar}) = ADVar
Base.promote_rule(
    ::Type{ADVar},
    ::Type{ForwardDiff.Dual{Tag,V,N}},
) where {Tag,V,N} =
    ForwardDiff.Dual{Tag,promote_type(ADVar, V),N}
Base.promote_rule(
    ::Type{ForwardDiff.Dual{Tag,V,N}},
    ::Type{ADVar},
) where {Tag,V,N} =
    ForwardDiff.Dual{Tag,promote_type(V, ADVar),N}

Base.Float64(x::ADVar) = x.val
# `float` must preserve the ADVar (ForwardDiff.Dual convention): Base's generic
# `f(x::Real) = f(float(x))` fallbacks then fail loudly for any function without
# an explicit overload instead of silently severing the gradient.
Base.float(x::ADVar) = x
Base.float(::Type{ADVar}) = ADVar
(::Type{T})(x::ADVar) where {T<:Integer} = T(x.val)
(::Type{T})(x::ADVar) where {T<:AbstractFloat} = convert(T, x.val)
Base.convert(::Type{T}, x::ADVar) where {T<:AbstractFloat} = convert(T, x.val)
Base.Bool(x::ADVar) = Bool(x.val)
Base.hash(x::ADVar, h::UInt) = hash(x.val, h)

# ForwardDiff defines each of these operations for `(Real, Dual)` and
# `(Dual, Real)`, while reverse mode defines the corresponding broad
# `(ADVar, Real)` methods below. Without an explicit intersection, combining
# the two AD modes raises an ambiguous-method error. Delegate the intersection
# to ForwardDiff's generic rule: it promotes the Dual's value and partials to
# ADVar, preserving both the forward partial and the reverse tape.
for op in (:+, :-, :*, :/, :^, :(==), :<, :<=, :>, :>=,
           :isless, :isequal, :min, :max, :hypot, :mod, :rem)
    @eval begin
        Base.$op(a::ADVar, b::ForwardDiff.Dual) =
            invoke(Base.$op, Tuple{Real,ForwardDiff.Dual}, a, b)
        Base.$op(a::ForwardDiff.Dual, b::ADVar) =
            invoke(Base.$op, Tuple{ForwardDiff.Dual,Real}, a, b)
    end
end

# ---- arithmetic ----
Base.:+(a::ADVar, b::ADVar) = _ad_record(a.val + b.val, (a, b), (1.0, 1.0))
Base.:+(a::ADVar, b::Real)  = _ad_record(a.val + Float64(b), (a,), (1.0,))
Base.:+(a::Real, b::ADVar)  = _ad_record(Float64(a) + b.val, (b,), (1.0,))
Base.:-(a::ADVar, b::ADVar) = _ad_record(a.val - b.val, (a, b), (1.0, -1.0))
Base.:-(a::ADVar, b::Real)  = _ad_record(a.val - Float64(b), (a,), (1.0,))
Base.:-(a::Real, b::ADVar)  = _ad_record(Float64(a) - b.val, (b,), (-1.0,))
Base.:-(a::ADVar)           = _ad_record(-a.val, (a,), (-1.0,))
Base.:*(a::ADVar, b::ADVar) = _ad_record(a.val * b.val, (a, b), (b.val, a.val))
Base.:*(a::ADVar, b::Real)  = (bf = Float64(b); _ad_record(a.val * bf, (a,), (bf,)))
Base.:*(a::Real, b::ADVar)  = (af = Float64(a); _ad_record(af * b.val, (b,), (af,)))
function Base.:/(a::ADVar, b::ADVar)
    quotient = a.val / b.val
    # The same tape node divided by itself is the constant one throughout the
    # finite, nonzero domain. Recording its two formal partials separately can
    # overflow at subnormal values before those alias contributions cancel.
    if a === b && isfinite(a.val) && !iszero(a.val)
        return _ad_record(quotient, (a,), (0.0,))
    end
    inv_b = _ad_divided(1.0, b.val)
    # Form ∂(a/b)/∂b as -(a/b)/b.  Computing -a/(b*b) first can
    # overflow or underflow `b*b` even when the derivative is representable.
    coefficient = _ad_divided(_ad_divided(-a.val, b.val), b.val)
    _ad_record(quotient, (a, b), (inv_b, coefficient))
end
function Base.:/(a::ADVar, b::Real)
    bf = Float64(b)
    _ad_record(a.val / bf, (a,), (_ad_divided(1.0, bf),))
end
function Base.:/(a::Real, b::ADVar)
    af = Float64(a)
    quotient = af / b.val
    _ad_record(quotient, (b,), (_ad_divided(_ad_divided(-af, b.val), b.val),))
end

# ---- powers ----
# Most derivative formulas below are a finite coefficient times an exponential.
# Evaluating the rounded primal first can erase or double a representable tail,
# while evaluating `base^(exponent - 1)` can overflow before multiplication by a
# tiny exponent brings the derivative back into range. Keep the ordinary path
# allocation-free, then use the original Float64 inputs in a rare high-precision
# fallback whenever the formal partial lands on a range boundary.
@inline _derivative_needs_precise(value::Float64) =
    !isfinite(value) || iszero(value) || issubnormal(value)

@inline function _stable_derivative(value::Float64, kind::K, input::Real) where {K}
    (!_derivative_needs_precise(value) || !isfinite(input)) && return value
    return _precise_derivative(kind, input)
end

@inline function _stable_derivative(value::Float64, kind::K,
                                    first::Real, second::Real) where {K}
    (!_derivative_needs_precise(value) ||
     !isfinite(first) || !isfinite(second)) && return value
    return _precise_derivative(kind, first, second)
end

@noinline function _precise_derivative(::Val{:exp2}, input::Real)
    return setprecision(BigFloat, 1024) do
        base_log = log(BigFloat(2))
        Float64(exp(BigFloat(input) * base_log) * base_log)
    end
end

@noinline function _precise_derivative(::Val{:exp10}, input::Real)
    return setprecision(BigFloat, 1024) do
        base_log = log(BigFloat(10))
        Float64(exp(BigFloat(input) * base_log) * base_log)
    end
end

@noinline function _precise_derivative(::Val{:power_base},
                                       base::Real, exponent::Real)
    return setprecision(BigFloat, 1024) do
        base_big = BigFloat(base)
        exponent_big = BigFloat(exponent)
        Float64(exponent_big * base_big^(exponent_big - 1))
    end
end

@noinline function _precise_derivative(::Val{:power_exponent},
                                       base::Real, exponent::Real)
    return setprecision(BigFloat, 1024) do
        base_big = BigFloat(base)
        exponent_big = BigFloat(exponent)
        Float64(base_big^exponent_big * log(base_big))
    end
end

@inline function _zero_power_base_derivative(base::Float64, exponent::Integer)
    iszero(exponent) && return 0.0
    if exponent < 0
        # Avoid `exponent - 1` overflow at typemin. The derivative at +0 is
        # always -Inf; at -0 its sign follows the integer parity.
        return signbit(base) && iseven(exponent) ? Inf : -Inf
    end
    return Float64(exponent) * base^(exponent - 1)
end

@inline function _zero_power_base_derivative(base::Float64, exponent::Real)
    iszero(exponent) && return 0.0
    return Float64(exponent) * base^(exponent - one(exponent))
end

@inline function _power_base_derivative(base::Float64, exponent::Real,
                                        value::Float64)
    iszero(base) && return _zero_power_base_derivative(base, exponent)
    iszero(exponent) && return 0.0
    exponent == one(exponent) && return 1.0
    exponent_float = Float64(exponent)
    if !isfinite(base) && exponent_float > 0.0
        return exponent_float * base^(exponent_float - 1.0)
    end
    # Divide the coefficient by the base before multiplying by the primal. This
    # keeps tiny-exponent/tiny-base cases such as x^x representable.
    ordinary = (exponent_float / base) * value
    return _stable_derivative(
        ordinary, Val(:power_base), base, exponent)
end

@inline function _power_exponent_derivative(base::Float64, exponent::Real,
                                            value::Float64)
    base > 0.0 || return 0.0
    base == 1.0 && return 0.0
    ordinary = value * log(base)
    return _stable_derivative(
        ordinary, Val(:power_exponent), base, exponent)
end

function Base.:^(a::ADVar, p::Integer)
    value = a.val^p
    derivative = _power_base_derivative(a.val, p, value)
    _ad_record(value, (a,), (derivative,))
end
function Base.:^(a::ADVar, p::Real)
    value = a.val^p
    derivative = _power_base_derivative(a.val, p, value)
    _ad_record(value, (a,), (derivative,))
end
# A BigFloat exponent or base would make the primal a BigFloat; ADVar values
# are Float64, so the power is taken at Float64 precision.
Base.:^(a::ADVar, p::BigFloat) = a^Float64(p)
Base.:^(a::BigFloat, b::ADVar) = Float64(a)^b
function Base.:^(a::Real, b::ADVar)
    af = Float64(a)
    v = af^b.val
    db = _power_exponent_derivative(af, b.val, v)
    _ad_record(v, (b,), (db,))
end
Base.:^(a::Irrational{:ℯ}, b::ADVar) = Float64(a)^b
# Resolve the dispatch ambiguity between ^(::ADVar, ::Real) above and Base's
# ^(::Number, ::Rational): a rational exponent (e.g. x^(1//3)) is ordinary input.
Base.:^(a::ADVar, p::Rational) = a^float(p)
function Base.:^(a::ADVar, b::ADVar)   # ADVar exponent (also reached by x::Real ^ ADVar via promotion)
    v = a.val^b.val
    da = _power_base_derivative(a.val, b.val, v)
    db = _power_exponent_derivative(a.val, b.val, v)
    _ad_record(v, (a, b), (da, db))
end
Base.literal_pow(::typeof(^), a::ADVar, ::Val{p}) where {p} = a^p

# ---- elementary functions ----
Base.exp(a::ADVar)  = (e = exp(a.val); _ad_record(e, (a,), (e,)))
Base.log(a::ADVar)  = _ad_record(log(a.val), (a,), (_ad_divided(1.0, a.val),))
Base.sqrt(a::ADVar) = (s = sqrt(a.val); _ad_record(s, (a,), (0.5 / s,)))
Base.abs(a::ADVar)  = _ad_record(abs(a.val), (a,), (a.val < 0 ? -1.0 : 1.0,))
Base.sin(a::ADVar)  = _ad_record(sin(a.val), (a,), (cos(a.val),))
Base.cos(a::ADVar)  = _ad_record(cos(a.val), (a,), (-sin(a.val),))
Base.tan(a::ADVar)  = (t = tan(a.val); _ad_record(t, (a,), (1.0 + t * t,)))
Base.sinh(a::ADVar) = _ad_record(sinh(a.val), (a,), (cosh(a.val),))
Base.cosh(a::ADVar) = _ad_record(cosh(a.val), (a,), (sinh(a.val),))
@inline function _tanh_derivative(x::Float64, value::Float64)
    # `1 - tanh(x)^2` has better absolute accuracy near zero, but loses the
    # entire representable derivative once tanh rounds to ±1. The exponential
    # sech² form has no subtractive cancellation in the tails.
    abs(x) < 1.0 && return 1.0 - value * value
    exponent = -2.0 * abs(x)
    tail = exp(exponent)
    numerator = (iszero(tail) || issubnormal(tail)) ?
                exp(log(4.0) + exponent) : 4.0 * tail
    denominator = 1.0 + tail
    return numerator / (denominator * denominator)
end
function Base.tanh(a::ADVar)
    value = tanh(a.val)
    return _ad_record(
        value, (a,), (_tanh_derivative(a.val, value),))
end
Base.asin(a::ADVar) = _ad_record(asin(a.val), (a,), (1.0 / sqrt(1.0 - a.val * a.val),))
Base.acos(a::ADVar) = _ad_record(acos(a.val), (a,), (-1.0 / sqrt(1.0 - a.val * a.val),))
@inline function _atan_derivative(x::Float64)
    if abs(x) > 1.0
        reciprocal = inv(x)
        squared = reciprocal * reciprocal
        return squared / (1.0 + squared)
    end
    return 1.0 / (1.0 + x * x)
end
Base.atan(a::ADVar) = _ad_record(atan(a.val), (a,), (_atan_derivative(a.val),))

function _atan2_partials(y::Float64, x::Float64)
    scale = max(abs(x), abs(y))
    iszero(scale) && return (NaN, NaN)
    scaled_x = x / scale
    scaled_y = y / scale
    denominator = scaled_x * scaled_x + scaled_y * scaled_y
    return (_ad_divided(scaled_x / denominator, scale),
            _ad_divided(-scaled_y / denominator, scale))
end

function Base.atan(y::ADVar, x::ADVar)
    # atan(x, x) is constant on each finite, nonzero sign domain. Its formal
    # partials overflow separately for subnormal x before cancelling.
    if y === x && isfinite(y.val) && !iszero(y.val)
        return _ad_record(atan(y.val, x.val), (y,), (0.0,))
    end
    dy, dx = _atan2_partials(y.val, x.val)
    _ad_record(atan(y.val, x.val), (y, x), (dy, dx))
end
Base.exp2(a::ADVar) = begin
    value = exp2(a.val)
    derivative = _stable_derivative(
        value * log(2.0), Val(:exp2), a.val)
    _ad_record(value, (a,), (derivative,))
end
Base.exp10(a::ADVar) = begin
    value = exp10(a.val)
    derivative = _stable_derivative(
        value * log(10.0), Val(:exp10), a.val)
    _ad_record(value, (a,), (derivative,))
end
Base.expm1(a::ADVar) = _ad_record(expm1(a.val), (a,), (exp(a.val),))
@inline function _log_base_derivative(x::Float64, log_base::Float64)
    return abs(x) >= 1.0 ? inv(x) / log_base : inv(x * log_base)
end
Base.log2(a::ADVar)  = _ad_record(
    log2(a.val), (a,), (_log_base_derivative(a.val, log(2.0)),))
Base.log10(a::ADVar) = _ad_record(
    log10(a.val), (a,), (_log_base_derivative(a.val, log(10.0)),))
Base.log1p(a::ADVar) = _ad_record(log1p(a.val), (a,), (1.0 / (1.0 + a.val),))
Base.cbrt(a::ADVar)  = (c = cbrt(a.val); _ad_record(c, (a,), (1.0 / (3.0 * c * c),)))
@inline function _scaled_hypot_partials(first::Float64, second::Float64)
    scale = max(abs(first), abs(second))
    iszero(scale) && return (0.0, 0.0)
    if isfinite(scale)
        first_scaled = first / scale
        second_scaled = second / scale
        scaled_norm = hypot(first_scaled, second_scaled)
        return (first_scaled / scaled_norm, second_scaled / scaled_norm)
    end
    value = hypot(first, second)
    return (first / value, second / value)
end
function Base.hypot(a::ADVar, b::ADVar)
    h = hypot(a.val, b.val)
    da, db = _scaled_hypot_partials(a.val, b.val)
    _ad_record(h, (a, b), (da, db))
end
function Base.hypot(a::ADVar, b::Real)
    bf = Float64(b)
    h = hypot(a.val, bf)
    da, _ = _scaled_hypot_partials(a.val, bf)
    _ad_record(h, (a,), (da,))
end
function Base.hypot(a::Real, b::ADVar)
    af = Float64(a)
    h = hypot(af, b.val)
    _, db = _scaled_hypot_partials(af, b.val)
    _ad_record(h, (b,), (db,))
end

# ---- min/max (gradient flows to the selected argument) ----
# Values follow Base (NaN propagates, max(-0.0, 0.0) == 0.0); ties and NaN
# operands select the first argument.
@inline _ad_max_first(a::Float64, b::Float64) = a >= b || isnan(a)
@inline _ad_min_first(a::Float64, b::Float64) = a <= b || isnan(a)
Base.max(a::ADVar, b::ADVar) = _ad_max_first(a.val, b.val) ?
    _ad_record(max(a.val, b.val), (a, b), (1.0, 0.0)) :
    _ad_record(max(a.val, b.val), (a, b), (0.0, 1.0))
Base.min(a::ADVar, b::ADVar) = _ad_min_first(a.val, b.val) ?
    _ad_record(min(a.val, b.val), (a, b), (1.0, 0.0)) :
    _ad_record(min(a.val, b.val), (a, b), (0.0, 1.0))
Base.max(a::ADVar, b::Real) = (bf = Float64(b); _ad_max_first(a.val, bf) ?
    _ad_record(max(a.val, bf), (a,), (1.0,)) : _ad_constant(max(a.val, bf)))
Base.max(a::Real, b::ADVar) = (af = Float64(a); _ad_max_first(af, b.val) ?
    _ad_constant(max(af, b.val)) : _ad_record(max(af, b.val), (b,), (1.0,)))
Base.min(a::ADVar, b::Real) = (bf = Float64(b); _ad_min_first(a.val, bf) ?
    _ad_record(min(a.val, bf), (a,), (1.0,)) : _ad_constant(min(a.val, bf)))
Base.min(a::Real, b::ADVar) = (af = Float64(a); _ad_min_first(af, b.val) ?
    _ad_constant(min(af, b.val)) : _ad_record(min(af, b.val), (b,), (1.0,)))

# Three-argument hypot. Base's generic method scales by the largest magnitude
# and returns it when `iszero`; that test must look at the value, because a
# zero that depends on a differentiated input is not `iszero` (see below) and
# the division would then be 0/0. At the origin the result keeps the
# derivative of the largest-magnitude argument, a one-sided derivative.
function _ad_hypot3(a, b, c)
    # An infinite argument wins over NaN, as for Float64.
    (isinf(_primal_value(a)) || isinf(_primal_value(b)) || isinf(_primal_value(c))) &&
        return _ad_constant(Inf)
    scale = max(abs(a), abs(b), abs(c))
    scale_value = _primal_value(scale)
    (iszero(scale_value) || !isfinite(scale_value)) && return scale + zero(scale_value)
    x = a / scale
    y = b / scale
    z = c / scale
    return sqrt(x * x + y * y + z * z) * scale
end
for (A, B, C) in ((:ADVar, :ADVar, :ADVar), (:ADVar, :ADVar, :Real), (:ADVar, :Real, :ADVar),
                  (:Real, :ADVar, :ADVar), (:ADVar, :Real, :Real), (:Real, :ADVar, :Real),
                  (:Real, :Real, :ADVar))
    @eval Base.hypot(a::$A, b::$B, c::$C) = _ad_hypot3(a, b, c)
end

# ---- comparisons (decided by the value; no gradient) ----
Base.:<(a::ADVar, b::ADVar)  = a.val < b.val
Base.:<=(a::ADVar, b::ADVar) = a.val <= b.val
Base.:>(a::ADVar, b::ADVar)  = a.val > b.val
Base.:>=(a::ADVar, b::ADVar) = a.val >= b.val
Base.:(==)(a::ADVar, b::ADVar) = a.val == b.val
Base.:<(a::ADVar, b::Real)  = a.val < Float64(b)
Base.:<=(a::ADVar, b::Real) = a.val <= Float64(b)
Base.:>(a::ADVar, b::Real)  = a.val > Float64(b)
Base.:>=(a::ADVar, b::Real) = a.val >= Float64(b)
Base.:(==)(a::ADVar, b::Real) = a.val == Float64(b)
Base.:(==)(a::ADVar, b::AbstractIrrational) = a.val == Float64(b)
Base.:<(a::Real, b::ADVar)  = Float64(a) < b.val
Base.:<=(a::Real, b::ADVar) = Float64(a) <= b.val
Base.:>(a::Real, b::ADVar)  = Float64(a) > b.val
Base.:>=(a::Real, b::ADVar) = Float64(a) >= b.val
Base.:(==)(a::Real, b::ADVar) = Float64(a) == b.val
Base.:(==)(a::AbstractIrrational, b::ADVar) = Float64(a) == b.val
Base.isless(a::ADVar, b::ADVar) = a.val < b.val
Base.isless(a::ADVar, b::Real) = a.val < Float64(b)
Base.isless(a::Real, b::ADVar) = Float64(a) < b.val
Base.isless(a::ADVar, b::AbstractFloat) = isless(a.val, Float64(b))
Base.isless(a::AbstractFloat, b::ADVar) = isless(Float64(a), b.val)
Base.isfinite(a::ADVar) = isfinite(a.val)
Base.isnan(a::ADVar) = isnan(a.val)
# `hash` uses the value, so `isequal` must follow Float64's `isequal` (signed
# zeros differ, NaN equals NaN) rather than `==`.
Base.isequal(a::ADVar, b::ADVar) = isequal(a.val, b.val)
Base.isequal(a::ADVar, b::Real) = isequal(a.val, b)
Base.isequal(a::Real, b::ADVar) = isequal(a, b.val)
Base.isequal(a::ADVar, b::AbstractFloat) = isequal(a.val, b)
Base.isequal(a::AbstractFloat, b::ADVar) = isequal(a, b.val)
# A value that depends on a differentiated input is never "the constant" 0 or
# 1, so value-based shortcuts in generic code cannot drop its tape edge.
Base.iszero(a::ADVar) = !a.dep && iszero(a.val)
Base.isone(a::ADVar) = !a.dep && isone(a.val)

# ---- identities / rounding (discrete results carry no gradient) ----
Base.zero(::Type{ADVar}) = _ad_constant(0.0)
Base.one(::Type{ADVar})  = _ad_constant(1.0)
Base.zero(::ADVar) = _ad_constant(0.0)
Base.one(::ADVar)  = _ad_constant(1.0)
Base.floor(::Type{T}, a::ADVar) where {T<:Integer} = floor(T, a.val)
Base.ceil(::Type{T}, a::ADVar) where {T<:Integer}  = ceil(T, a.val)
Base.round(::Type{T}, a::ADVar) where {T<:Integer} = round(T, a.val)
Base.trunc(::Type{T}, a::ADVar) where {T<:Integer} = trunc(T, a.val)
# Single-argument floor/ceil/round/trunc(::ADVar) route through this; a rounded
# result is piecewise-constant, so it carries a zero derivative. Without it those
# forms raise MethodError instead of returning the rounded value.
Base.round(a::ADVar, r::RoundingMode) = ADVar(round(a.val, r))
# mod/rem are piecewise-linear away from quotient discontinuities.
Base.mod(a::ADVar, b::Real) =
    (bf = Float64(b); _ad_record(mod(a.val, bf), (a,), (1.0,)))
Base.rem(a::ADVar, b::Real) =
    (bf = Float64(b); _ad_record(rem(a.val, bf), (a,), (1.0,)))
function Base.mod(a::ADVar, b::ADVar)
    q = fld(a.val, b.val)
    _ad_record(mod(a.val, b.val), (a, b), (1.0, -q))
end
function Base.mod(a::Real, b::ADVar)
    af = Float64(a)
    q = fld(af, b.val)
    _ad_record(mod(af, b.val), (b,), (-q,))
end
# rem(a, b) = a - b * div(a, b). The exact `div` matches the primal remainder;
# truncating the rounded quotient `a / b` can step past it (rem(1.0, 0.1)
# subtracts 9 * 0.1, while 1.0 / 0.1 rounds to 10.0).
function Base.rem(a::ADVar, b::ADVar)
    q = div(a.val, b.val)
    _ad_record(rem(a.val, b.val), (a, b), (1.0, -q))
end
function Base.rem(a::Real, b::ADVar)
    af = Float64(a)
    q = div(af, b.val)
    _ad_record(rem(af, b.val), (b,), (-q,))
end

# Base's `sign(x)` returns `x` itself at zero, which would pass a unit
# derivative through a piecewise-constant function. ForwardDiff gives zero.
Base.sign(a::ADVar) = _ad_constant(sign(a.val))

# Discrete quotient operations carry no derivative, matching ForwardDiff.
Base.div(a::ADVar, b::ADVar, r::RoundingMode) = div(a.val, b.val, r)
# Base's `fld`/`cld(::T, ::T) where T<:Real` raise instead of using `div`.
Base.fld(a::ADVar, b::ADVar) = div(a.val, b.val, RoundDown)
Base.cld(a::ADVar, b::ADVar) = div(a.val, b.val, RoundUp)

# Floating-point traits of the Float64 primal, as ForwardDiff reports them
# for `Dual{T,Float64}`.
for op in (:typemin, :typemax, :floatmin, :floatmax, :maxintfloat, :eps)
    @eval Base.$op(::Type{ADVar}) = $op(Float64)
end
Base.precision(::Type{ADVar}; base::Integer=2) = precision(Float64; base=base)
Base.precision(a::ADVar; base::Integer=2) = precision(a.val; base=base)

function Base.modf(a::ADVar)
    fraction, integral = modf(a.val)
    return (_ad_record(fraction, (a,), (1.0,)), _ad_constant(integral))
end

Base.eps(a::ADVar) = eps(a.val)
Base.nextfloat(a::ADVar, n::Integer=1) =
    _ad_record(nextfloat(a.val, n), (a,), (1.0,))
Base.prevfloat(a::ADVar, n::Integer=1) =
    _ad_record(prevfloat(a.val, n), (a,), (1.0,))
Base.isinteger(a::ADVar) = isinteger(a.val)
Base.issubnormal(a::ADVar) = issubnormal(a.val)
Base.exponent(a::ADVar) = exponent(a.val)
# Angle conversions. Base routes these through `f(x::Real) = f(float(x))`, and
# `float(::ADVar) = ADVar` (above) makes that recurse forever (StackOverflow),
# so each is defined directly. The degree-based functions take their values from
# Base's exactly reduced Float64 methods (sind(180.0) == 0, unlike
# sin(deg2rad(180.0))) and their derivatives from the DiffRules formulas.
Base.deg2rad(x::ADVar) = x * (π / 180)
Base.rad2deg(x::ADVar) = x * (180 / π)
Base.sind(x::ADVar) = _ad_record(sind(x.val), (x,), (deg2rad(cosd(x.val)),))
Base.cosd(x::ADVar) = _ad_record(cosd(x.val), (x,), (-deg2rad(sind(x.val)),))
function Base.tand(x::ADVar)
    t = tand(x.val)
    return _ad_record(t, (x,), (deg2rad(1.0 + t * t),))
end
# Base composes cotd, acot, acsch and asech from a reciprocal, whose chained
# partials underflow or overflow where the derivative itself is finite.
function Base.cotd(x::ADVar)
    c = cotd(x.val)
    return _ad_record(c, (x,), (-deg2rad(1.0 + c * c),))
end
# d/dx acot(x) = -1 / (1 + x²), evaluated without overflowing x².
@inline function _acot_derivative(x::Float64)
    abs(x) <= 1.0 && return -1.0 / (1.0 + x * x)
    r = 1.0 / x
    return -(r * r) / (1.0 + r * r)
end
Base.acot(x::ADVar) = _ad_record(acot(x.val), (x,), (_acot_derivative(x.val),))
# d/dx acsch(x) = -1 / (|x| sqrt(1 + x²)) and d/dx asech(x) = -1 / (x sqrt(1 - x²)).
Base.acsch(x::ADVar) = _ad_record(
    acsch(x.val), (x,), (-inv(abs(x.val)) / hypot(1.0, x.val),))
Base.asech(x::ADVar) = _ad_record(
    asech(x.val), (x,), (-inv(x.val) / (sqrt(1.0 - x.val) * sqrt(1.0 + x.val)),))

# ---- π-scaled trigonometry ----
Base.sinpi(x::ADVar) = _ad_record(sinpi(x.val), (x,), (π * cospi(x.val),))
Base.cospi(x::ADVar) = _ad_record(cospi(x.val), (x,), (-(π * sinpi(x.val)),))
function Base.sincospi(x::ADVar)
    s, c = sincospi(x.val)
    return (_ad_record(s, (x,), (π * c,)), _ad_record(c, (x,), (-(π * s),)))
end
function Base.tanpi(x::ADVar)
    t = tanpi(x.val)
    return _ad_record(t, (x,), (π * (1.0 + t * t),))
end
# Base's generic `sinc` divides sinpi(x) by πx and its chain rule cancels
# catastrophically near zero; use Base's accurate Float64 `cosc` instead.
Base.sinc(x::ADVar) = _ad_record(sinc(x.val), (x,), (cosc(x.val),))
# d/dx cosc(x) = -(π² sinc(x) + 2 cosc(x) / x). Below |x| = 1e-4 the series
# -π²/3 + π⁴x²/10 is exact to within one ulp (the next term is ~2e-16 relative).
@inline function _cosc_derivative(x::Float64)
    if abs(x) < 1.0e-4
        return -(π^2 / 3) + (π^4 / 10) * (x * x)
    end
    isinf(x) && return 0.0
    return -(π^2 * sinc(x) + 2.0 * (cosc(x) / x))
end
Base.cosc(x::ADVar) = _ad_record(cosc(x.val), (x,), (_cosc_derivative(x.val),))

# ---- inverse hyperbolic functions (DiffRules formulas, overflow-free) ----
Base.asinh(x::ADVar) = _ad_record(asinh(x.val), (x,), (inv(hypot(1.0, x.val)),))
Base.acosh(x::ADVar) = _ad_record(
    acosh(x.val), (x,), (inv(sqrt(x.val - 1.0) * sqrt(x.val + 1.0)),))
Base.atanh(x::ADVar) = _ad_record(
    atanh(x.val), (x,), (inv((1.0 - x.val) * (1.0 + x.val)),))

# ---- reductions, scaling and fused multiply-add ----
# rem2pi subtracts an exact multiple of 2π (piecewise unit slope); mod2pi
# reaches it through Base's `rem2pi(x, RoundDown)`.
Base.rem2pi(x::ADVar, r::RoundingMode) = _ad_record(rem2pi(x.val, r), (x,), (1.0,))
Base.ldexp(x::ADVar, n::Integer) = _ad_record(ldexp(x.val, n), (x,), (ldexp(1.0, n),))
# Base's `fma(::T, ::T, ::T) where T<:Real` raises; mixed arguments reach this
# method through promotion. ADVar nodes hold two parents, so the addend joins
# through a second node carrying the same exactly rounded value.
function Base.fma(a::ADVar, b::ADVar, c::ADVar)
    value = fma(a.val, b.val, c.val)
    product = _ad_record(value, (a, b), (b.val, a.val))
    return _ad_record(value, (product, c), (1.0, 1.0))
end

function _reverse_value_gradient(f, x::AbstractVector{<:Real})
    state = _ad_tape_state()
    stack = state.stack
    n = length(x)
    tape = _ad_acquire_tape!(state, n)
    pullbacks = Pair{Int,Any}[]
    range = _ADRangeState()
    push!(stack, tape)                    # this pass records onto its own tape
    push!(state.pullbacks, pullbacks)
    push!(state.ranges, range)
    try
        inputs = Vector{ADVar}(undef, n)
        input_index = 1
        @inbounds for i in eachindex(x)
            inputs[input_index] = _ad_dependent_leaf(Float64(x[i]))   # recorded on `tape`
            input_index += 1
        end
        y = f(inputs)
        y isa ADVar || error("reverse_gradient: f must return a scalar ADVar")
        # Backward pass: tape is in topological order, so iterate in reverse.
        for v in tape
            v.adj = 0.0
        end
        y.adj = 1.0
        next_pullback = length(pullbacks)
        @inbounds for k in length(tape):-1:1
            while next_pullback > 0 && pullbacks[next_pullback].first >= k
                pullbacks[next_pullback].second(tape, range)
                next_pullback -= 1
            end
            v = tape[k]
            isdefined(v, :a1) || continue
            if range.partials === nothing && range.adjoints === nothing
                a = v.adj
                iszero(a) && continue
                first_ordinary = _ad_float_edge!(range, v.a1, a, v.p1)
                if isdefined(v, :a2)
                    if first_ordinary
                        _ad_float_edge!(range, v.a2, a, v.p2)
                    else
                        _ad_range_edge!(range, v.a2, a, v.p2)
                    end
                end
            else
                _ad_range_node!(range, v)
            end
        end
        while next_pullback > 0
            @inbounds pullbacks[next_pullback].second(tape, range)
            next_pullback -= 1
        end
        grad = Vector{Float64}(undef, n)
        @inbounds for i in 1:n
            grad[i] = Float64(_ad_adjoint(range, inputs[i]))
        end
        return (Float64(y.val), grad)
    finally
        pop!(stack)                       # always release this pass's tape
        pop!(state.pullbacks)             # and the fused pullbacks it holds
        pop!(state.ranges)
        empty!(pullbacks)
        _ad_release_tape!(state, tape)
    end
end

"""
    reverse_gradient(f, x::AbstractVector{<:Real}) -> Vector{Float64}

Gradient of scalar `f(x)` via one reverse-mode pass. `f` must accept a vector of
`ADVar` and return a single `ADVar`. Validated against ForwardDiff in tests.
"""
function reverse_gradient(f, x::AbstractVector{<:Real})
    return _reverse_value_gradient(f, x)[2]
end

"""
    reverse_value_gradient(f, x::AbstractVector{<:Real}) -> (Float64, Vector{Float64})

Value and gradient of scalar `f` at `x` in one reverse pass, with the
requirements of [`reverse_gradient`](@ref).
"""
function reverse_value_gradient(f, x::AbstractVector{<:Real})
    return _reverse_value_gradient(f, x)
end
