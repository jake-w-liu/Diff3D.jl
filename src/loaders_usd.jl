# --------------------------------------------------------------------------
# USD loader and USDZ exporter: three.js r186 examples/jsm/loaders/USDLoader.js
# with usd/USDAParser.js, usd/USDCParser.js and usd/USDComposer.js, and
# examples/jsm/exporters/USDZExporter.js.
#
# Both parsers produce three.js's data model: `specsByPath`, a JavaScript
# object from path strings to `{specType, fields}`. The values keep their
# JavaScript shapes, because the composer's decisions depend on them (a plain
# Array passes `Array.isArray`, a typed array does not):
#
#   JavaScript              Julia
#   number                  Float64
#   string / boolean        String / Bool
#   null / undefined        nothing / _USD_UNDEF
#   Array                   Vector{Any}, or _USDNums when every item is a number
#   Float32Array ...        Vector{Float32}, Vector{Float64}, Vector{Int32},
#                           Vector{UInt32}, Vector{UInt16}
#   object                  _USDObj (keys in JavaScript property order)
# --------------------------------------------------------------------------

const _USD_CONTEXT = "USD"
@noinline _usd_error(msg::AbstractString) = _fmt_error("$_USD_CONTEXT: $msg")

# JavaScript `undefined` where it can be a value (an array hole, a missing
# element read by the parsers).
struct _USDUndefined end
const _USD_UNDEF = _USDUndefined()

# A plain JavaScript Array whose items are all numbers, stored unboxed.
struct _USDNums <: AbstractVector{Float64}
    v::Vector{Float64}
end
Base.size(a::_USDNums) = size(a.v)
Base.getindex(a::_USDNums, i::Int) = a.v[i]
Base.IndexStyle(::Type{_USDNums}) = IndexLinear()

# A JavaScript object: keys in insertion order, an overwritten key keeps its
# place, and array-index keys ("0", "17") enumerate first in ascending order
# (OrdinaryOwnPropertyKeys). `meta` is the USDAParser VALUE_METADATA symbol
# property, which no key enumeration sees.
mutable struct _USDObj
    keys::Vector{String}
    vals::Vector{Any}
    index::Dict{String,Int}
    has_index_keys::Bool
    meta::Union{Nothing,_USDObj}
end
_USDObj() = _USDObj(String[], Any[], Dict{String,Int}(), false, nothing)

# An array index key: the canonical decimal form of an integer below 2^32 - 1.
function _usd_is_index_key(k::String)
    n = ncodeunits(k)
    (1 <= n <= 10) || return false
    b = codeunits(k)
    (n == 1 || b[1] != UInt8('0')) || return false
    v = UInt64(0)
    @inbounds for c in b
        _js_digit(c) || return false
        v = 10v + (c - UInt8('0'))
    end
    return v < 0xffffffff
end

function Base.setindex!(o::_USDObj, v, k::String)
    i = get(o.index, k, 0)
    if i == 0
        push!(o.keys, k)
        push!(o.vals, v)
        o.index[k] = length(o.keys)
        o.has_index_keys |= _usd_is_index_key(k)
    else
        o.vals[i] = v
    end
    return v
end
Base.haskey(o::_USDObj, k::String) = haskey(o.index, k)
# o[k] as JavaScript reads it: undefined when absent.
Base.getindex(o::_USDObj, k::String) = (i = get(o.index, k, 0); i == 0 ? _USD_UNDEF : o.vals[i])
Base.length(o::_USDObj) = length(o.keys)

# The keys in for-in / Object.keys order.
function _usd_keys(o::_USDObj)
    o.has_index_keys || return o.keys
    idx = filter(_usd_is_index_key, o.keys)
    sort!(idx; by=k -> parse(UInt64, k))
    return vcat(idx, filter(!_usd_is_index_key, o.keys))
end

@inline _usd_defined(v) = !(v isa _USDUndefined)
# JavaScript truthiness.
_usd_truthy(v) = !(v === nothing || v isa _USDUndefined || v === false ||
                   (v isa Float64 && (v == 0.0 || isnan(v))) ||
                   (v isa String && isempty(v)))
_usd_is_plain_array(v) = v isa Vector{Any} || v isa _USDNums
_usd_is_typed_array(v) = v isa Vector{Float32} || v isa Vector{Float64} ||
                         v isa Vector{Int32} || v isa Vector{UInt32} || v isa Vector{UInt16}
_usd_is_arraylike(v) = _usd_is_plain_array(v) || _usd_is_typed_array(v)

# UTF-16 length of a valid UTF-8 string (String.prototype.length).
function _usd_utf16_length(s::String)
    n = 0
    for c in s
        n += UInt32(c) >= 0x10000 ? 2 : 1
    end
    return n
end

# `v.length` as a number, or undefined.
function _usd_js_length(v)
    _usd_is_arraylike(v) && return Float64(length(v))
    v isa String && return Float64(_usd_utf16_length(v))
    return _USD_UNDEF
end

# v[i] for a 0-based integer index of an array (undefined past the end).
@inline function _usd_at(v, i::Integer)
    if _usd_is_arraylike(v)
        0 <= i < length(v) || return _USD_UNDEF
        x = @inbounds v[i + 1]
        return x isa Real && !(x isa Bool) ? Float64(x) : x
    end
    return _USD_UNDEF
end

# String(value) for the values the USDA parser stores (strings and objects).
_usd_js_string(v::String) = v
_usd_js_string(::_USDObj) = "[object Object]"
_usd_js_string(::_USDUndefined) = "undefined"
_usd_js_string(::Nothing) = "null"
_usd_js_string(v::Bool) = v ? "true" : "false"
_usd_js_string(v::Float64) = _usd_num_string(v)
_usd_js_string(v::AbstractVector) = join((x === nothing || x isa _USDUndefined ? "" :
                                          _usd_js_string(x isa Real && !(x isa Bool) ? Float64(x) : x)
                                          for x in v), ",")

# Number::toString(x) (ECMA-262 6.1.6.1.20): the shortest round-trip digits,
# in decimal notation for exponents -7 < n <= 21 and exponent notation
# otherwise.
function _usd_num_string(x::Float64)
    isnan(x) && return "NaN"
    x == 0 && return "0"
    isinf(x) && return x > 0 ? "Infinity" : "-Infinity"
    x < 0 && return "-" * _usd_num_string(-x)
    m, e = Base.Ryu.reduce_shortest(x)
    digits = string(m)
    # Drop trailing zeros so `digits` is the shortest digit string s with
    # x = s * 10^(n - k).
    k = ncodeunits(digits)
    while k > 1 && codeunit(digits, k) == UInt8('0')
        k -= 1
        e += 1
    end
    digits = digits[1:k]
    n = e + k
    if k <= n <= 21
        return digits * "0"^(n - k)
    elseif 0 < n <= 21
        return digits[1:n] * "." * digits[(n + 1):end]
    elseif -6 < n <= 0
        return "0." * "0"^(-n) * digits
    end
    exponent = n - 1
    sign = exponent >= 0 ? "+" : "-"
    k == 1 && return digits * "e" * sign * string(abs(exponent))
    return digits[1:1] * "." * digits[2:end] * "e" * sign * string(abs(exponent))
end
_usd_num_string(x::Real) = _usd_num_string(Float64(x))

# Number.prototype.toPrecision(p) (ECMA-262 21.1.3.5) for 1 <= p <= 100: the
# p-digit n with n * 10^(e - p + 1) nearest the exact value (ties to the larger
# n), in exponent notation when e < -6 or e >= p.
function _usd_to_precision(x::Float64, p::Int)
    isnan(x) && return "NaN"
    isinf(x) && return x > 0 ? "Infinity" : "-Infinity"
    if x == 0
        p == 1 && return "0"
        return "0." * "0"^(p - 1)
    end
    x < 0 && return "-" * _usd_to_precision(-x, p)
    r = Rational{BigInt}(x)
    # e = floor(log10(x)), corrected for the rounding of the logarithm.
    e = floor(Int, log10(x))
    while r >= big(10)^(e + 1)
        e += 1
    end
    while r < big(10)^e
        e -= 1
    end
    scale = big(10)^(p - 1 - e)
    nq = e - p + 1 >= 0 ? r / big(10)^(e - p + 1) : r * big(10)^(p - 1 - e)
    n = round(BigInt, nq, RoundNearestTiesUp)
    if n >= big(10)^p
        n = div(n, 10)
        e += 1
    end
    digits = string(n)
    if e < -6 || e >= p
        a = digits[1:1]
        rest = digits[2:end]
        s = isempty(rest) ? a : a * "." * rest
        return s * "e" * (e >= 0 ? "+" : "-") * string(abs(e))
    end
    e == p - 1 && return digits
    e >= 0 && return digits[1:(e + 1)] * "." * digits[(e + 2):end]
    return "0." * "0"^(-(e + 1)) * digits
end

# Number.prototype.toFixed(digits) for finite |x| < 1e21 (the math helper
# rounds the exact binary value).
_usd_to_fixed(x::Float64, digits::Int) =
    (isfinite(x) && abs(x) < 1e21) ? _js_to_fixed(x, digits) : _usd_num_string(x)

# String.prototype.trim / trimEnd.
function _usd_trim(s::AbstractString)
    t = String(s)
    f, l = _js_trim_range(codeunits(t), 1, ncodeunits(t))
    return (f == 1 && l == ncodeunits(t)) ? t : _xml_sub(t, f, l)
end
function _usd_trim_end(s::AbstractString)
    t = String(s)
    bytes = codeunits(t)
    l = ncodeunits(t)
    while l >= 1
        k = _js_space_len_before(bytes, 1, l)
        k == 0 && break
        l -= k
    end
    return _xml_sub(t, 1, l)
end

# ============================== USDA ==============================
# three.js USDAParser.js reads USDA line by line. It throws a TypeError on
# valid files whose structure it misreads (empty prim metadata `()` on a
# `def` line closes the enclosing block, a tuple value spread over several
# lines, a `{ ... }` dictionary or an attribute declared with metadata but no
# value), and it ignores variant sets, list-edited references other than
# `prepend` and every `over`/`class` block. Diff3D tokenizes the text with the
# USD text-format grammar instead and builds the same data model from it:
# where USDAParser reads a construct correctly, the specsByPath are the ones it
# builds; the constructs it misreads follow USD semantics (see
# `parse_usd`). Malformed text raises an ArgumentError naming the line.

const _USD_SPEC_ATTRIBUTE = 1.0
const _USD_SPEC_PRIM = 6.0
const _USD_SPEC_RELATIONSHIP = 8.0
const _USD_SPEC_VARIANT = 10.0
const _USD_SPEC_VARIANT_SET = 11.0
# Nesting of prims, variant sets and values: deeper text is rejected before
# the recursive reader could exhaust the stack.
const _USD_MAX_DEPTH = 256

function _usd_spec(spec_type::Float64, fields::_USDObj)
    s = _USDObj()
    s["specType"] = spec_type
    s["fields"] = fields
    return s
end

# ---- tokens ----
const _UT_EOF = 0
const _UT_IDENT = 1
const _UT_NUMBER = 2
const _UT_STRING = 3
const _UT_ASSET = 4
const _UT_PATH = 5
const _UT_PUNCT = 6

mutable struct _UsdaLexer
    src::String
    b::Base.CodeUnits{UInt8,String}
    n::Int
    pos::Int          # next unread byte
    kind::Int         # current token
    first::Int
    last::Int
    punct::UInt8
    num::Float64
    str::String
end

function _UsdaLexer(src::String)
    lx = _UsdaLexer(src, codeunits(src), ncodeunits(src), 1, _UT_EOF, 1, 0, 0x00, 0.0, "")
    _usda_next!(lx)
    return lx
end

function _usda_line(lx::_UsdaLexer, at::Int)
    line = 1
    @inbounds for i in 1:min(at - 1, lx.n)
        lx.b[i] == UInt8('\n') && (line += 1)
    end
    return line
end

@noinline _usda_fail(lx::_UsdaLexer, msg::AbstractString) =
    _usd_error("USDA line $(_usda_line(lx, lx.first)): $msg")
@noinline _usda_fail_at(lx::_UsdaLexer, at::Int, msg::AbstractString) =
    _usd_error("USDA line $(_usda_line(lx, at)): $msg")

@inline _usda_ident_start(c::UInt8) = (UInt8('a') <= c <= UInt8('z')) || (UInt8('A') <= c <= UInt8('Z')) || c == UInt8('_')
@inline _usda_ident_char(c::UInt8) = _usda_ident_start(c) || _js_digit(c)

function _usda_describe(lx::_UsdaLexer)
    lx.kind == _UT_EOF && return "the end of the text"
    lx.kind == _UT_PUNCT && return "'" * Char(lx.punct) * "'"
    return "\"" * _fmt_snippet(lx.src, lx.first, min(lx.last, lx.first + 40)) * "\""
end

# TfEscapeString decoding of a quoted string's content.
function _usda_unescape(lx::_UsdaLexer, first::Int, last::Int, drop_cr::Bool)
    b = lx.b
    needs = false
    @inbounds for i in first:last
        (b[i] == UInt8('\\') || (drop_cr && b[i] == UInt8('\r'))) && (needs = true; break)
    end
    needs || return _xml_sub(lx.src, first, last)
    out = IOBuffer(sizehint=last - first + 1)
    i = first
    while i <= last
        c = b[i]
        if c == UInt8('\r') && drop_cr
            i += 1
        elseif c == UInt8('\\') && i < last
            d = b[i + 1]
            i += 2
            if d == UInt8('n')
                write(out, UInt8('\n'))
            elseif d == UInt8('t')
                write(out, UInt8('\t'))
            elseif d == UInt8('r')
                write(out, UInt8('\r'))
            elseif d == UInt8('a')
                write(out, 0x07)
            elseif d == UInt8('b')
                write(out, 0x08)
            elseif d == UInt8('f')
                write(out, 0x0c)
            elseif d == UInt8('v')
                write(out, 0x0b)
            elseif d == UInt8('x')
                v = 0
                k = 0
                while k < 2 && i <= last && (_js_digit(b[i]) || UInt8('a') <= (b[i] | 0x20) <= UInt8('f'))
                    h = b[i]
                    v = 16v + (_js_digit(h) ? Int(h - UInt8('0')) : Int((h | 0x20) - UInt8('a')) + 10)
                    i += 1
                    k += 1
                end
                k == 0 ? write(out, UInt8('x')) : write(out, UInt8(v))
            elseif UInt8('0') <= d <= UInt8('7')
                v = Int(d - UInt8('0'))
                k = 1
                while k < 3 && i <= last && UInt8('0') <= b[i] <= UInt8('7')
                    v = 8v + Int(b[i] - UInt8('0'))
                    i += 1
                    k += 1
                end
                write(out, UInt8(v & 0xff))
            else
                write(out, d)
            end
        else
            write(out, c)
            i += 1
        end
    end
    # An escape can produce bytes that are not UTF-8; TextDecoder semantics.
    return _utf8_replace_invalid(String(take!(out)))
end

function _usda_skip_space!(lx::_UsdaLexer)
    b = lx.b
    n = lx.n
    i = lx.pos
    while i <= n
        c = b[i]
        if c == UInt8(' ') || c == UInt8('\t') || c == UInt8('\n') || c == UInt8('\r') ||
           c == 0x0b || c == 0x0c
            i += 1
        elseif c == UInt8('#') || (c == UInt8('/') && i < n && b[i + 1] == UInt8('/'))
            while i <= n && b[i] != UInt8('\n')
                i += 1
            end
        elseif c == UInt8('/') && i < n && b[i + 1] == UInt8('*')
            j = i + 2
            while j < n && !(b[j] == UInt8('*') && b[j + 1] == UInt8('/'))
                j += 1
            end
            j < n || _usda_fail_at(lx, i, "a /* comment is not closed")
            i = j + 2
        else
            break
        end
    end
    lx.pos = i
    return nothing
end

function _usda_next!(lx::_UsdaLexer)
    _usda_skip_space!(lx)
    b = lx.b
    n = lx.n
    i = lx.pos
    lx.first = i
    if i > n
        lx.kind = _UT_EOF
        lx.last = n
        return lx
    end
    c = b[i]
    if _usda_ident_start(c)
        j = i + 1
        while j <= n && (_usda_ident_char(b[j]) ||
                         (b[j] == UInt8(':') && j < n && _usda_ident_char(b[j + 1])))
            j += 1
        end
        lx.kind = _UT_IDENT
        lx.last = j - 1
        lx.str = _xml_sub(lx.src, i, j - 1)
        lx.pos = j
        if lx.str == "inf" || lx.str == "nan"
            lx.kind = _UT_NUMBER
            lx.num = lx.str == "inf" ? Inf : NaN
        end
        return lx
    end
    if _js_digit(c) || ((c == UInt8('-') || c == UInt8('+') || c == UInt8('.')) && i < n &&
                        (_js_digit(b[i + 1]) || (c != UInt8('.') && b[i + 1] == UInt8('.') &&
                                                 i + 1 < n && _js_digit(b[i + 2])) ||
                         (c != UInt8('.') && i + 3 <= n && b[i + 1] == UInt8('i') &&
                          b[i + 2] == UInt8('n') && b[i + 3] == UInt8('f'))))
        j = i
        (c == UInt8('-') || c == UInt8('+')) && (j += 1)
        if j + 2 <= n && b[j] == UInt8('i') && b[j + 1] == UInt8('n') && b[j + 2] == UInt8('f') &&
           !(j + 3 <= n && _usda_ident_char(b[j + 3]))
            lx.kind = _UT_NUMBER
            lx.num = c == UInt8('-') ? -Inf : Inf
            lx.last = j + 2
            lx.pos = j + 3
            return lx
        end
        while j <= n && _js_digit(b[j])
            j += 1
        end
        if j <= n && b[j] == UInt8('.')
            j += 1
            while j <= n && _js_digit(b[j])
                j += 1
            end
        end
        if j <= n && (b[j] == UInt8('e') || b[j] == UInt8('E'))
            k = j + 1
            k <= n && (b[k] == UInt8('+') || b[k] == UInt8('-')) && (k += 1)
            if k <= n && _js_digit(b[k])
                while k <= n && _js_digit(b[k])
                    k += 1
                end
                j = k
            end
        end
        text = SubString(lx.src, i, j - 1)
        v = tryparse(Float64, text)
        v === nothing && _usda_fail_at(lx, i, "\"$text\" is not a number")
        lx.kind = _UT_NUMBER
        lx.num = v
        lx.last = j - 1
        lx.pos = j
        return lx
    end
    if c == UInt8('"') || c == UInt8('\'')
        if i + 2 <= n && b[i + 1] == c && b[i + 2] == c
            j = i + 3
            while j + 2 <= n && !(b[j] == c && b[j + 1] == c && b[j + 2] == c)
                j += b[j] == UInt8('\\') ? 2 : 1
            end
            j + 2 <= n || _usda_fail_at(lx, i, "a triple-quoted string is not closed")
            lx.str = _usda_unescape(lx, i + 3, j - 1, true)
            lx.last = j + 2
        else
            j = i + 1
            while j <= n && b[j] != c
                b[j] == UInt8('\n') && _usda_fail_at(lx, i, "a quoted string runs past the end of its line")
                j += b[j] == UInt8('\\') ? 2 : 1
            end
            j <= n || _usda_fail_at(lx, i, "a quoted string is not closed")
            lx.str = _usda_unescape(lx, i + 1, j - 1, false)
            lx.last = j
        end
        lx.kind = _UT_STRING
        lx.pos = lx.last + 1
        return lx
    end
    if c == UInt8('@')
        if i + 2 <= n && b[i + 1] == UInt8('@') && b[i + 2] == UInt8('@')
            j = i + 3
            while j + 2 <= n && !(b[j] == UInt8('@') && b[j + 1] == UInt8('@') && b[j + 2] == UInt8('@'))
                j += (b[j] == UInt8('\\') && j + 3 <= n && b[j + 1] == UInt8('@')) ? 4 : 1
            end
            j + 2 <= n || _usda_fail_at(lx, i, "an @@@ asset path is not closed")
            lx.str = replace(_xml_sub(lx.src, i + 3, j - 1), "\\@@@" => "@@@")
            lx.last = j + 2
        else
            j = i + 1
            while j <= n && b[j] != UInt8('@') && b[j] != UInt8('\n')
                j += 1
            end
            (j <= n && b[j] == UInt8('@')) || _usda_fail_at(lx, i, "an @ asset path is not closed")
            lx.str = _xml_sub(lx.src, i + 1, j - 1)
            lx.last = j
        end
        lx.kind = _UT_ASSET
        lx.pos = lx.last + 1
        return lx
    end
    if c == UInt8('<')
        j = i + 1
        while j <= n && b[j] != UInt8('>') && b[j] != UInt8('\n')
            j += 1
        end
        (j <= n && b[j] == UInt8('>')) || _usda_fail_at(lx, i, "a <path> is not closed")
        lx.kind = _UT_PATH
        lx.str = _xml_sub(lx.src, i + 1, j - 1)
        lx.last = j
        lx.pos = j + 1
        return lx
    end
    if c in (UInt8('('), UInt8(')'), UInt8('['), UInt8(']'), UInt8('{'), UInt8('}'),
             UInt8('='), UInt8(','), UInt8(';'), UInt8(':'), UInt8('.'))
        lx.kind = _UT_PUNCT
        lx.punct = c
        lx.last = i
        lx.pos = i + 1
        return lx
    end
    _usda_fail_at(lx, i, "unexpected character \"$(_fmt_snippet(lx.src, i, i + 3))\"")
end

@inline _usda_is_punct(lx::_UsdaLexer, c::Char) = lx.kind == _UT_PUNCT && lx.punct == UInt8(c)
@inline _usda_is_ident(lx::_UsdaLexer, s::String) = lx.kind == _UT_IDENT && lx.str == s

function _usda_expect!(lx::_UsdaLexer, c::Char, what::AbstractString)
    _usda_is_punct(lx, c) || _usda_fail(lx, "expected '$c' $what, found $(_usda_describe(lx))")
    _usda_next!(lx)
    return nothing
end

function _usda_take_ident!(lx::_UsdaLexer, what::AbstractString)
    lx.kind == _UT_IDENT || _usda_fail(lx, "expected $what, found $(_usda_describe(lx))")
    s = lx.str
    _usda_next!(lx)
    return s
end

function _usda_take_string!(lx::_UsdaLexer, what::AbstractString)
    lx.kind == _UT_STRING || _usda_fail(lx, "expected $what (a quoted string), found $(_usda_describe(lx))")
    s = lx.str
    _usda_next!(lx)
    return s
end

# ---- values ----
struct _UsdaNone end
struct _UsdaIdent
    name::String
end
struct _UsdaAsset
    path::String
end
struct _UsdaPath
    path::String
end
struct _UsdaRef            # @asset@<prim>, or <prim> alone (an internal reference)
    asset::Union{Nothing,String}
    prim::Union{Nothing,String}
end
struct _UsdaTuple
    items::Vector{Any}
end
struct _UsdaList
    items::Vector{Any}
end
# A list of numbers, or of numeric tuples of one arity, stored flat.
struct _UsdaNumList
    arity::Int        # 0: plain numbers
    data::Vector{Float64}
end
struct _UsdaTimeSamples
    times::Vector{Float64}
    values::Vector{Any}
end

function _usda_check_depth(lx::_UsdaLexer, depth::Int)
    depth <= _USD_MAX_DEPTH || _usda_fail(lx, "the text nests deeper than $_USD_MAX_DEPTH levels")
    return nothing
end

# A tuple's items; numeric tuples are appended to `flat` when given.
function _usda_tuple!(lx::_UsdaLexer, depth::Int)
    _usda_check_depth(lx, depth)
    _usda_next!(lx)                        # '('
    items = Any[]
    while !_usda_is_punct(lx, ')')
        push!(items, _usda_value!(lx, depth + 1))
        if _usda_is_punct(lx, ',')
            _usda_next!(lx)
        elseif !_usda_is_punct(lx, ')')
            _usda_fail(lx, "expected ',' or ')' in a tuple, found $(_usda_describe(lx))")
        end
    end
    _usda_next!(lx)
    return _UsdaTuple(items)
end

# A list; numbers and numeric tuples of a single arity are kept unboxed.
function _usda_list!(lx::_UsdaLexer, depth::Int)
    _usda_check_depth(lx, depth)
    _usda_next!(lx)                        # '['
    flat = Float64[]
    arity = -1                             # -1: nothing yet, 0: numbers, k: k-tuples
    generic = nothing
    while !_usda_is_punct(lx, ']')
        if generic === nothing && lx.kind == _UT_NUMBER && arity <= 0
            push!(flat, lx.num)
            arity = 0
            _usda_next!(lx)
        elseif generic === nothing && _usda_is_punct(lx, '(') && arity != 0
            # A tuple of numbers goes straight into `flat`.
            start = length(flat)
            mark = (lx.pos, lx.first)
            _usda_next!(lx)
            ok = true
            while !_usda_is_punct(lx, ')')
                if lx.kind != _UT_NUMBER
                    ok = false
                    break
                end
                push!(flat, lx.num)
                _usda_next!(lx)
                if _usda_is_punct(lx, ',')
                    _usda_next!(lx)
                elseif !_usda_is_punct(lx, ')')
                    ok = false
                    break
                end
            end
            k = length(flat) - start
            if ok && (arity == -1 || arity == k) && k > 0
                arity = k
                _usda_next!(lx)
            else
                # Not a flat numeric tuple: re-read it as a generic value.
                resize!(flat, start)
                lx.pos = mark[1]
                lx.first = mark[2]
                lx.kind = _UT_PUNCT
                lx.punct = UInt8('(')
                lx.last = mark[2]
                generic = _usda_unflatten(flat, arity)
                push!(generic, _usda_value!(lx, depth + 1))
            end
        else
            generic === nothing && (generic = _usda_unflatten(flat, arity))
            push!(generic, _usda_value!(lx, depth + 1))
        end
        if _usda_is_punct(lx, ',')
            _usda_next!(lx)
        elseif !_usda_is_punct(lx, ']')
            _usda_fail(lx, "expected ',' or ']' in a list, found $(_usda_describe(lx))")
        end
    end
    _usda_next!(lx)
    generic === nothing && return _UsdaNumList(max(arity, 0), flat)
    return _UsdaList(generic)
end

function _usda_unflatten(flat::Vector{Float64}, arity::Int)
    arity <= 0 && return Any[x for x in flat]
    return Any[_UsdaTuple(Any[flat[i + j] for j in 1:arity]) for i in 0:arity:(length(flat) - arity)]
end

# A dictionary `{ type key = value ... }` as a _USDObj of (type, value) pairs.
function _usda_dictionary!(lx::_UsdaLexer, depth::Int)
    _usda_check_depth(lx, depth)
    _usda_next!(lx)                        # '{'
    d = _USDObj()
    while !_usda_is_punct(lx, '}')
        if _usda_is_punct(lx, ';') || _usda_is_punct(lx, ',')
            _usda_next!(lx)
            continue
        end
        type_name = _usda_take_ident!(lx, "a dictionary value type")
        if _usda_is_punct(lx, '[')
            _usda_next!(lx)
            _usda_expect!(lx, ']', "after a dictionary array type")
            type_name *= "[]"
        end
        key = lx.kind == _UT_STRING ? _usda_take_string!(lx, "a key") : _usda_take_ident!(lx, "a dictionary key")
        _usda_expect!(lx, '=', "after a dictionary key")
        d[key] = (type_name, _usda_value!(lx, depth + 1))
    end
    _usda_next!(lx)
    return d
end

function _usda_value!(lx::_UsdaLexer, depth::Int)
    k = lx.kind
    if k == _UT_NUMBER
        v = lx.num
        _usda_next!(lx)
        return v
    elseif k == _UT_STRING
        v = lx.str
        _usda_next!(lx)
        return v
    elseif k == _UT_ASSET
        a = lx.str
        _usda_next!(lx)
        if lx.kind == _UT_PATH
            p = lx.str
            _usda_next!(lx)
            return _UsdaRef(a, p)
        end
        return _UsdaAsset(a)
    elseif k == _UT_PATH
        p = lx.str
        _usda_next!(lx)
        return _UsdaPath(p)
    elseif k == _UT_IDENT
        s = lx.str
        _usda_next!(lx)
        s == "true" && return true
        s == "false" && return false
        s == "None" && return _UsdaNone()
        return _UsdaIdent(s)
    elseif _usda_is_punct(lx, '(')
        return _usda_tuple!(lx, depth)
    elseif _usda_is_punct(lx, '[')
        return _usda_list!(lx, depth)
    elseif _usda_is_punct(lx, '{')
        return _usda_dictionary!(lx, depth)
    end
    _usda_fail(lx, "expected a value, found $(_usda_describe(lx))")
end

# `{ time: value, ... }` of a .timeSamples assignment; a repeated time keeps
# its last value, as the USD text reader does.
function _usda_time_samples!(lx::_UsdaLexer, depth::Int)
    _usda_is_punct(lx, '{') || _usda_fail(lx, "expected '{' to open timeSamples, found $(_usda_describe(lx))")
    _usda_next!(lx)
    times = Float64[]
    values = Any[]
    while !_usda_is_punct(lx, '}')
        lx.kind == _UT_NUMBER || _usda_fail(lx, "expected a time code, found $(_usda_describe(lx))")
        t = lx.num
        isfinite(t) || _usda_fail(lx, "a time code is not finite")
        _usda_next!(lx)
        _usda_expect!(lx, ':', "after a time code")
        v = _usda_value!(lx, depth + 1)
        k = findfirst(==(t), times)
        if k === nothing
            push!(times, t)
            push!(values, v)
        else
            values[k] = v
        end
        if _usda_is_punct(lx, ',')
            _usda_next!(lx)
        elseif !_usda_is_punct(lx, '}')
            _usda_fail(lx, "expected ',' or '}' in timeSamples, found $(_usda_describe(lx))")
        end
    end
    _usda_next!(lx)
    order = sortperm(times; alg=MergeSort)
    return _UsdaTimeSamples(times[order], values[order])
end

# Skip a balanced { } block (a spline, which the loader does not read).
function _usda_skip_block!(lx::_UsdaLexer)
    _usda_is_punct(lx, '{') || _usda_fail(lx, "expected '{', found $(_usda_describe(lx))")
    level = 0
    while true
        lx.kind == _UT_EOF && _usda_fail(lx, "a block is not closed")
        if _usda_is_punct(lx, '{')
            level += 1
        elseif _usda_is_punct(lx, '}')
            level -= 1
            if level == 0
                _usda_next!(lx)
                return nothing
            end
        end
        _usda_next!(lx)
    end
end

# ---- statements ----
const _USDA_LIST_OPS = ("prepend", "append", "add", "delete", "reorder")

struct _UsdaMeta
    listop::String
    key::String
    value::Any
end

mutable struct _UsdaProp
    is_rel::Bool
    listop::String
    custom::Bool
    type_name::String
    name::String
    suffix::String        # "", "connect", "timeSamples", "spline"
    has_value::Bool
    value::Any
    raw_first::Int
    raw_last::Int
    meta::Vector{_UsdaMeta}
end

mutable struct _UsdaVariantSet
    name::String
    variants::Vector{Any}       # (name, _UsdaPrim) pairs
end

mutable struct _UsdaPrim
    specifier::String
    type_name::String
    name::String
    meta::Vector{_UsdaMeta}
    props::Vector{_UsdaProp}
    children::Vector{_UsdaPrim}
    variant_sets::Vector{_UsdaVariantSet}
    line::Int
end
_UsdaPrim(specifier, type_name, name, line) =
    _UsdaPrim(specifier, type_name, name, _UsdaMeta[], _UsdaProp[], _UsdaPrim[], _UsdaVariantSet[], line)

# A `( ... )` metadata list: doc strings and [listop] key = value entries.
# References and payloads may carry a layer offset `( offset = ... )`.
function _usda_metadata!(lx::_UsdaLexer, depth::Int)
    _usda_check_depth(lx, depth)
    _usda_next!(lx)                        # '('
    items = _UsdaMeta[]
    while !_usda_is_punct(lx, ')')
        if _usda_is_punct(lx, ';')
            _usda_next!(lx)
            continue
        end
        if lx.kind == _UT_STRING
            push!(items, _UsdaMeta("", "doc", lx.str))
            _usda_next!(lx)
            continue
        end
        key = _usda_take_ident!(lx, "a metadata key")
        listop = ""
        if key in _USDA_LIST_OPS && lx.kind == _UT_IDENT
            listop = key
            key = _usda_take_ident!(lx, "a metadata key")
        end
        if !_usda_is_punct(lx, '=')
            # A bare key (for example `instanceable`) holds no value.
            push!(items, _UsdaMeta(listop, key, _UsdaNone()))
            continue
        end
        _usda_next!(lx)
        if key == "references" || key == "payload"
            push!(items, _UsdaMeta(listop, key, _usda_reference_value!(lx, depth + 1)))
        else
            push!(items, _UsdaMeta(listop, key, _usda_value!(lx, depth + 1)))
        end
    end
    _usda_next!(lx)
    return items
end

# A reference or payload: one item or a list; layer offsets are read and
# dropped.
function _usda_reference_value!(lx::_UsdaLexer, depth::Int)
    if _usda_is_punct(lx, '[')
        _usda_check_depth(lx, depth)
        _usda_next!(lx)
        items = Any[]
        while !_usda_is_punct(lx, ']')
            push!(items, _usda_reference_item!(lx, depth + 1))
            if _usda_is_punct(lx, ',')
                _usda_next!(lx)
            elseif !_usda_is_punct(lx, ']')
                _usda_fail(lx, "expected ',' or ']' in a reference list, found $(_usda_describe(lx))")
            end
        end
        _usda_next!(lx)
        return _UsdaList(items)
    end
    return _usda_reference_item!(lx, depth)
end

function _usda_reference_item!(lx::_UsdaLexer, depth::Int)
    v = _usda_value!(lx, depth)
    v isa _UsdaAsset && (v = _UsdaRef(v.path, nothing))
    v isa _UsdaPath && (v = _UsdaRef(nothing, v.path))
    (v isa _UsdaRef || v isa _UsdaNone) ||
        _usda_fail(lx, "a reference is not an @asset@ or a <path>")
    _usda_is_punct(lx, '(') && _usda_metadata!(lx, depth + 1)
    return v
end

function _usda_property!(lx::_UsdaLexer, prim::_UsdaPrim, depth::Int)
    listop = ""
    if lx.kind == _UT_IDENT && lx.str in _USDA_LIST_OPS
        listop = lx.str
        _usda_next!(lx)
    end
    custom = false
    if _usda_is_ident(lx, "custom")
        custom = true
        _usda_next!(lx)
    end
    if _usda_is_ident(lx, "uniform") || _usda_is_ident(lx, "varying") || _usda_is_ident(lx, "config")
        _usda_next!(lx)
    end
    is_rel = _usda_is_ident(lx, "rel")
    type_name = ""
    if is_rel
        _usda_next!(lx)
    else
        type_name = _usda_take_ident!(lx, "an attribute type or a prim")
        if _usda_is_punct(lx, '[')
            _usda_next!(lx)
            _usda_expect!(lx, ']', "after an array type")
            type_name *= "[]"
        end
    end
    name = _usda_take_ident!(lx, is_rel ? "a relationship name" : "an attribute name")
    suffix = ""
    if _usda_is_punct(lx, '.')
        _usda_next!(lx)
        suffix = _usda_take_ident!(lx, "connect, timeSamples or spline after '.'")
        suffix in ("connect", "timeSamples", "spline", "default") ||
            _usda_fail(lx, "unknown property suffix .$suffix")
    end
    prop = _UsdaProp(is_rel, listop, custom, type_name, name, suffix, false, nothing, 0, -1, _UsdaMeta[])
    if _usda_is_punct(lx, '=')
        _usda_next!(lx)
        prop.has_value = true
        prop.raw_first = lx.first
        if suffix == "timeSamples"
            prop.value = _usda_time_samples!(lx, depth + 1)
        elseif suffix == "spline"
            _usda_skip_block!(lx)
            prop.has_value = false
        else
            prop.value = _usda_value!(lx, depth + 1)
        end
        # The raw text ends where the previous token ended.
        prop.raw_last = _usda_prev_end(lx)
    end
    _usda_is_punct(lx, '(') && (prop.meta = _usda_metadata!(lx, depth + 1))
    push!(prim.props, prop)
    return nothing
end

# Byte index just before the current token, less trailing whitespace and
# comments: the end of the previous token's text.
function _usda_prev_end(lx::_UsdaLexer)
    i = lx.first - 1
    b = lx.b
    while i >= 1 && (b[i] == UInt8(' ') || b[i] == UInt8('\t') || b[i] == UInt8('\n') ||
                     b[i] == UInt8('\r'))
        i -= 1
    end
    return i
end

# The statements of a prim body (or a variant) up to its closing '}'.
function _usda_body!(lx::_UsdaLexer, prim::_UsdaPrim, depth::Int)
    _usda_check_depth(lx, depth)
    while !_usda_is_punct(lx, '}')
        lx.kind == _UT_EOF && _usda_fail(lx, "the block of prim \"$(prim.name)\" is not closed")
        if _usda_is_punct(lx, ';')
            _usda_next!(lx)
        elseif lx.kind == _UT_IDENT && (lx.str == "def" || lx.str == "over" || lx.str == "class")
            push!(prim.children, _usda_prim!(lx, depth + 1))
        elseif _usda_is_ident(lx, "variantSet")
            _usda_next!(lx)
            set_name = _usda_take_string!(lx, "a variant set name")
            _usda_expect!(lx, '=', "after the variant set name")
            _usda_expect!(lx, '{', "to open the variant set")
            vs = _UsdaVariantSet(set_name, Any[])
            while !_usda_is_punct(lx, '}')
                vline = _usda_line(lx, lx.first)
                vname = _usda_take_string!(lx, "a variant name")
                variant = _UsdaPrim("variant", "", vname, vline)
                _usda_is_punct(lx, '(') && (variant.meta = _usda_metadata!(lx, depth + 1))
                _usda_expect!(lx, '{', "to open variant \"$vname\"")
                _usda_body!(lx, variant, depth + 1)
                push!(vs.variants, (vname, variant))
            end
            _usda_next!(lx)
            push!(prim.variant_sets, vs)
        elseif _usda_is_ident(lx, "reorder") && lx.pos <= lx.n
            # `reorder nameChildren = [...]` / `reorder properties = [...]`.
            save = (lx.pos, lx.first, lx.last, lx.str)
            _usda_next!(lx)
            if _usda_is_ident(lx, "nameChildren") || _usda_is_ident(lx, "properties")
                _usda_next!(lx)
                _usda_expect!(lx, '=', "after reorder")
                _usda_value!(lx, depth + 1)
            else
                lx.pos, lx.first, lx.last, lx.str = save
                lx.kind = _UT_IDENT
                _usda_property!(lx, prim, depth)
            end
        else
            _usda_property!(lx, prim, depth)
        end
    end
    _usda_next!(lx)
    return nothing
end

function _usda_prim!(lx::_UsdaLexer, depth::Int)
    _usda_check_depth(lx, depth)
    line = _usda_line(lx, lx.first)
    specifier = lx.str
    _usda_next!(lx)
    type_name = lx.kind == _UT_IDENT ? _usda_take_ident!(lx, "a prim type") : ""
    name = _usda_take_string!(lx, "a prim name")
    prim = _UsdaPrim(specifier, type_name, name, line)
    _usda_is_punct(lx, '(') && (prim.meta = _usda_metadata!(lx, depth + 1))
    _usda_expect!(lx, '{', "to open prim \"$name\"")
    _usda_body!(lx, prim, depth + 1)
    return prim
end

# ---- conversion to the data model ----

@noinline _usda_value_error(prop::_UsdaProp, msg::AbstractString) =
    _usd_error("USDA attribute $(prop.name) ($(prop.type_name)): $msg")

const _USDA_NUMERIC_SCALARS = ("float", "double", "int", "half", "uint", "uchar",
                               "int64", "uint64", "timecode")

# A tuple's numbers, nested tuples flattened (the `replace(/[()]/g, '')` of
# USDAParser.js:814).
function _usda_flatten_numbers!(out::Vector{Float64}, v, prop::_UsdaProp)
    if v isa Float64
        push!(out, v)
    elseif v isa _UsdaTuple
        for x in v.items
            _usda_flatten_numbers!(out, x, prop)
        end
    else
        _usda_value_error(prop, "a tuple holds a value that is not a number")
    end
    return out
end

# One item of an array value as JSON.parse gives it (tuples are arrays).
function _usda_array_item(v)
    v isa Float64 && return v
    v isa String && return v
    v isa Bool && return v
    v isa _UsdaAsset && return v.path
    v isa _UsdaPath && return v.path
    v isa _UsdaIdent && return v.name
    v isa _UsdaRef && return _usda_ref_string(v)
    v isa _UsdaTuple && return _usd_compact_array(Any[_usda_array_item(x) for x in v.items])
    v isa _UsdaList && return _usd_compact_array(Any[_usda_array_item(x) for x in v.items])
    v isa _UsdaNumList && return _usda_numlist_array(v)
    v isa _UsdaNone && return nothing
    v isa _USDObj && return _usda_dict_object(v)
    return _USD_UNDEF
end

_usda_numlist_array(v::_UsdaNumList) = v.arity == 0 ? _USDNums(copy(v.data)) :
    _usd_compact_array(Any[_USDNums(v.data[(i + 1):(i + v.arity)]) for i in 0:v.arity:(length(v.data) - v.arity)])

function _usda_dict_object(d::_USDObj)
    o = _USDObj()
    for k in _usd_keys(d)
        o[k] = _usda_array_item(d[k][2])
    end
    return o
end

# The (w, x, y, z) -> (x, y, z, w) reordering of quaternion arrays
# (USDAParser.js:792) on a flat number list.
function _usda_reorder_quats!(v::Vector{Float64}, prop::_UsdaProp)
    length(v) % 4 == 0 || _usda_value_error(prop, "the quaternion array length is not a multiple of 4")
    @inbounds for i in 1:4:length(v)
        w = v[i]
        v[i] = v[i + 1]
        v[i + 1] = v[i + 2]
        v[i + 2] = v[i + 3]
        v[i + 3] = w
    end
    return v
end

# _parseAttributeValue (USDAParser.js:754) on a parsed value.
function _usda_convert(prop::_UsdaProp, v, src::String)
    t = prop.type_name
    v isa _UsdaNone && return _USD_UNDEF
    if endswith(t, "[]")
        is_quat = startswith(t, "quat")
        if v isa _UsdaNumList
            data = copy(v.data)
            is_quat && _usda_reorder_quats!(data, prop)
            return _USDNums(data)
        end
        v isa _UsdaList || _usda_value_error(prop, "the value is not a list")
        items = Any[_usda_array_item(x) for x in v.items]
        result = (!isempty(items) && _usd_is_plain_array(items[1])) ? _usd_flat(items) : _usd_compact_array(items)
        if is_quat
            result isa _USDNums || _usda_value_error(prop, "the quaternions are not numbers")
            _usda_reorder_quats!(result.v, prop)
        end
        return result
    end
    if (occursin('3', t) || occursin('2', t) || occursin('4', t) || occursin("matrix", t)) &&
       !(t == "int64" || t == "uint64")
        v isa _UsdaTuple || _usda_value_error(prop, "the value is not a tuple")
        return _USDNums(_usda_flatten_numbers!(Float64[], v, prop))
    end
    if startswith(t, "quat")
        v isa _UsdaTuple || _usda_value_error(prop, "the value is not a tuple")
        q = _usda_flatten_numbers!(Float64[], v, prop)
        length(q) == 4 || _usda_value_error(prop, "a quaternion has $(length(q)) components, not 4")
        return _USDNums([q[2], q[3], q[4], q[1]])
    end
    if t in _USDA_NUMERIC_SCALARS
        v isa Float64 && return v
        v isa Bool && return v ? 1.0 : 0.0
        _usda_value_error(prop, "the value is not a number")
    end
    if t == "bool"
        v isa Bool && return v
        (v isa Float64 && (v == 0 || v == 1)) && return v == 1
        _usda_value_error(prop, "the value is not a boolean")
    end
    if t == "string" || t == "token"
        v isa String && return v
        _usda_value_error(prop, "the value is not a quoted string")
    end
    if t == "asset"
        v isa _UsdaAsset && return v.path
        v isa String && return v
        _usda_value_error(prop, "the value is not an @asset@ path")
    end
    # Other types keep the value's text, unquoted (USDAParser.js:861).
    return _usda_text_value(src, prop.raw_first, prop.raw_last)
end

# _parseString (USDAParser.js:865) on the text of a value.
function _usda_text_value(src::String, first::Int, last::Int)
    str = _usd_trim(_xml_sub(src, first, last))
    if ncodeunits(str) >= 1 && ((startswith(str, '"') && endswith(str, '"')) ||
                                (startswith(str, '\'') && endswith(str, '\'')))
        str = ncodeunits(str) == 1 ? "" : _xml_sub(str, 2, ncodeunits(str) - 1)
    end
    occursin('\\', str) || return str
    out = IOBuffer(sizehint=ncodeunits(str))
    cs = collect(str)
    i = 1
    while i <= length(cs)
        if cs[i] == '\\' && i < length(cs)
            c = cs[i + 1]
            write(out, c == 'n' ? '\n' : c == 't' ? '\t' : c == 'r' ? '\r' : c)
            i += 2
        else
            write(out, cs[i])
            i += 1
        end
    end
    return String(take!(out))
end

function _usd_flat(items::Vector{Any})
    out = Any[]
    for x in items
        _usd_is_plain_array(x) ? append!(out, x) : push!(out, x)
    end
    return _usd_compact_array(out)
end

function _usd_compact_array(items::Vector{Any})
    all(x -> x isa Float64, items) || return items
    return _USDNums(Float64[x for x in items])
end

_usda_ref_string(r::_UsdaRef) =
    (r.asset === nothing ? "" : "@" * r.asset * "@") * (r.prim === nothing ? "" : "<" * r.prim * ">")

# The text USDAParser keeps for a reference or payload (`@asset@<prim>`, a
# bracketed list for several).
function _usda_reference_text(v)
    v isa _UsdaRef && return _usda_ref_string(v)
    if v isa _UsdaList
        parts = String[_usda_ref_string(x) for x in v.items if x isa _UsdaRef]
        return "[" * join(parts, ", ") * "]"
    end
    return ""
end

# A target or connection path made absolute against the prim that owns the
# property (USD resolves relative paths; three.js keeps them as written).
function _usda_absolute_path(p::String, prim_path::String)
    (startswith(p, '/') || isempty(p)) && return p
    parts = String[s for s in split(prim_path, '/') if !isempty(s) && !startswith(s, '{')]
    for c in split(p, '/')
        if c == ".."
            isempty(parts) || pop!(parts)
        elseif c == "." || isempty(c)
        elseif startswith(c, '.') && !isempty(parts)
            parts[end] *= c
        elseif startswith(c, "..") && !isempty(parts)
            pop!(parts)
            isempty(parts) || (parts[end] *= String(codeunits(c)[3:end]))
        else
            push!(parts, String(c))
        end
    end
    return "/" * join(parts, "/")
end

function _usda_paths(v, prop::_UsdaProp, prim_path::String)
    v isa _UsdaNone && return Any[]
    v isa _UsdaPath && return Any[_usda_absolute_path(v.path, prim_path)]
    if v isa _UsdaList
        out = Any[]
        for x in v.items
            x isa _UsdaPath || _usda_value_error(prop, "a target is not a <path>")
            push!(out, _usda_absolute_path(x.path, prim_path))
        end
        return out
    end
    _usda_value_error(prop, "the value is not a <path> or a list of paths")
end

function _usda_emit_props!(specs::_USDObj, prim_fields::_USDObj, props::Vector{_UsdaProp},
                           path::String, src::String)
    for prop in props
        prop.listop == "delete" && continue
        prop_path = path * "." * prop.name
        if prop.is_rel
            prop.has_value || continue
            fields = _USDObj()
            fields["targetPaths"] = _usda_paths(prop.value, prop, path)
            for m in prop.meta
                if m.key == "bindMaterialAs"
                    m.value isa String || _usda_value_error(prop, "bindMaterialAs is not a string")
                    fields["bindMaterialAs"] = m.value
                end
            end
            specs[prop_path] = _usd_spec(_USD_SPEC_RELATIONSHIP, fields)
            continue
        end
        if occursin("xformOpOrder", prop.name)
            prop.has_value || continue
            v = prop.value
            ops = Any[]
            if v isa _UsdaList
                for x in v.items
                    x isa String || _usda_value_error(prop, "an xformOp is not a quoted token")
                    push!(ops, x)
                end
            elseif !(v isa _UsdaNone || (v isa _UsdaNumList && isempty(v.data)))
                _usda_value_error(prop, "the value is not a list of tokens")
            end
            prim_fields["xformOpOrder"] = ops
            continue
        end
        existing = specs[prop_path]
        fields = existing isa _USDObj ? existing["fields"] : _USDObj()
        if prop.suffix == "connect"
            prop.has_value || continue
            haskey(fields, "typeName") || (fields["typeName"] = prop.type_name)
            fields["connectionPaths"] = _usda_paths(prop.value, prop, path)
        elseif prop.suffix == "timeSamples"
            prop.has_value || continue
            ts = prop.value::_UsdaTimeSamples
            samples = _USDObj()
            samples["times"] = _USDNums(copy(ts.times))
            vals = Any[]
            for v in ts.values
                v isa _UsdaNone && _usda_value_error(prop, "value blocks in timeSamples are not supported")
                push!(vals, _usda_convert(prop, v, src))
            end
            samples["values"] = _usd_compact_array(vals)
            fields["timeSamples"] = samples
            fields["typeName"] = prop.type_name
        elseif prop.suffix == "" || prop.suffix == "default"
            if prop.has_value
                value = _usda_convert(prop, prop.value, src)
                if _usd_defined(value)
                    fields["default"] = value
                end
                fields["typeName"] = prop.type_name
            elseif isempty(prop.meta) || !any(m -> m.key == "elementSize", prop.meta)
                continue
            end
        else
            continue
        end
        for m in prop.meta
            if m.key == "elementSize"
                m.value isa Float64 || _usda_value_error(prop, "elementSize is not a number")
                fields["elementSize"] = m.value
            end
        end
        haskey(fields, "typeName") || (fields["typeName"] = prop.type_name)
        existing isa _USDObj || (specs[prop_path] = _usd_spec(_USD_SPEC_ATTRIBUTE, fields))
    end
    return nothing
end

function _usda_emit_prim!(specs::_USDObj, prim::_UsdaPrim, path::String, src::String)
    fields = _USDObj()
    fields["typeName"] = prim.type_name
    for m in prim.meta
        m.listop == "delete" && continue
        if m.key == "references"
            m.listop == "reorder" && continue
            fields["references"] = Any[_usda_reference_text(m.value)]
        elseif m.key == "payload"
            m.listop == "reorder" && continue
            fields["payload"] = _usda_reference_text(m.value)
        elseif m.key == "variants"
            m.value isa _USDObj || _usd_error("USDA prim $path: variants is not a dictionary")
            selection = _USDObj()
            for k in _usd_keys(m.value)
                type_name, v = m.value[k]
                (type_name == "string" && occursin(r"\A[A-Za-z0-9_]+\z", k)) || continue
                v isa String || _usd_error("USDA prim $path: the selection of variant set $k is not a string")
                selection[k] = v
            end
            length(selection) > 0 && (fields["variantSelection"] = selection)
        elseif m.key == "active" && m.value === false
            fields["active"] = false
        end
    end
    _usda_emit_props!(specs, fields, prim.props, path, src)
    if !isempty(prim.variant_sets)
        fields["variantSetChildren"] = Any[vs.name for vs in prim.variant_sets]
    end
    haskey(specs, path) && _usd_error("USDA line $(prim.line): prim $path is defined twice")
    specs[path] = _usd_spec(_USD_SPEC_PRIM, fields)
    _usda_emit_children!(specs, fields, prim, path, src)
    return nothing
end

function _usda_child_path(parent::String, name::String)
    (isempty(name) || occursin('/', name) || occursin('.', name)) &&
        _usd_error("USDA: \"$name\" is not a valid prim name")
    return parent == "/" ? "/" * name : parent * "/" * name
end

# Defined children (an `over` or `class` block defines no prim, so it and its
# contents are not composed), then the variant sets.
function _usda_emit_children!(specs::_USDObj, fields::_USDObj, prim::_UsdaPrim, path::String, src::String)
    children = Any[]
    for c in prim.children
        c.specifier == "def" || continue
        push!(children, c.name)
        _usda_emit_prim!(specs, c, _usda_child_path(path, c.name), src)
    end
    for vs in prim.variant_sets
        set_fields = _USDObj()
        set_fields["variantChildren"] = Any[v[1] for v in vs.variants]
        specs[path * "/{" * vs.name * "=}"] = _usd_spec(_USD_SPEC_VARIANT_SET, set_fields)
        for (vname, variant) in vs.variants
            vpath = path * "/{" * vs.name * "=" * vname * "}"
            vfields = _USDObj()
            specs[vpath] = _usd_spec(_USD_SPEC_VARIANT, vfields)
            _usda_emit_props!(specs, vfields, variant.props, vpath, src)
            _usda_emit_children!(specs, vfields, variant, vpath, src)
        end
    end
    isempty(children) || (fields["primChildren"] = children)
    return nothing
end

# _inferSkelElementSize (USDAParser.js:541): joint influences per point for
# skinning primvars that do not author elementSize.
function _usda_infer_element_size!(specs::_USDObj)
    for path in _usd_keys(specs)
        spec = specs[path]
        fields = spec["fields"]
        (spec["specType"] == _USD_SPEC_PRIM && fields["typeName"] == "Mesh") || continue
        points = specs[path * ".points"]
        points isa _USDObj || continue
        pdefault = points["fields"]["default"]
        _usd_is_arraylike(pdefault) || continue
        nv = length(pdefault) / 3
        nv == 0 && continue
        for attr in (".primvars:skel:jointIndices", ".primvars:skel:jointWeights")
            a = specs[path * attr]
            a isa _USDObj || continue
            af = a["fields"]
            haskey(af, "elementSize") && continue
            d = af["default"]
            _usd_is_arraylike(d) || continue
            len = Float64(length(d))
            (len > 0 && rem(len, nv) == 0) && (af["elementSize"] = len / nv)
        end
    end
    return nothing
end

# The specsByPath of a USDA layer (USDAParser.parseData, USDAParser.js:440).
function _usda_parse_data(text::String)
    lx = _UsdaLexer(text)
    header = Dict{String,Any}()
    if _usda_is_punct(lx, '(')
        for m in _usda_metadata!(lx, 1)
            header[m.key] = m.value
        end
    end
    roots = _UsdaPrim[]
    while lx.kind != _UT_EOF
        if lx.kind == _UT_IDENT && (lx.str == "def" || lx.str == "over" || lx.str == "class")
            push!(roots, _usda_prim!(lx, 1))
        elseif _usda_is_ident(lx, "reorder")
            _usda_next!(lx)
            _usda_take_ident!(lx, "rootPrims")
            _usda_expect!(lx, '=', "after reorder rootPrims")
            _usda_value!(lx, 1)
        else
            _usda_fail(lx, "expected a prim (def, over or class), found $(_usda_describe(lx))")
        end
    end
    specs = _USDObj()
    root_fields = _USDObj()
    for k in ("upAxis", "defaultPrim")
        v = get(header, k, nothing)
        v isa String && !isempty(v) && (root_fields[k] = v)
        v isa _UsdaIdent && (root_fields[k] = v.name)
    end
    for k in ("metersPerUnit", "framesPerSecond", "timeCodesPerSecond")
        v = get(header, k, nothing)
        v === nothing && continue
        v isa Float64 || _usd_error("USDA layer metadata $k is not a number")
        root_fields[k] = v
    end
    specs["/"] = _usd_spec(_USD_SPEC_PRIM, root_fields)
    pseudo = _UsdaPrim("def", "", "", 1)
    pseudo.children = roots
    _usda_emit_children!(specs, root_fields, pseudo, "/", text)
    _usda_infer_element_size!(specs)
    return specs
end
