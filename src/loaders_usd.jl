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
#
# The writers below put the characters straight into an IO, with `buf` (at
# least 24 bytes) as digit scratch space, so the exporter's millions of
# numbers allocate nothing each.

# The shortest round-trip digits of a finite x > 0 in buf[1:k], without
# trailing zeros, and n with x = 0.d1...dk * 10^n (ECMA-262 k and n).
function _usd_shortest_digits!(buf::Vector{UInt8}, x::Float64)
    m, e = Base.Ryu.reduce_shortest(x)
    while m % 10 == 0          # m > 0 for x > 0
        m = div(m, 10)
        e += 1
    end
    k = ndigits(m)
    for i in k:-1:1
        @inbounds buf[i] = UInt8('0') + (m % 10) % UInt8
        m = div(m, 10)
    end
    return k, e + k
end

@inline _usd_write_zeros(io::IO, n::Int) = for _ in 1:n; write(io, UInt8('0')); end
@inline _usd_write_bytes(io::IO, buf::Vector{UInt8}, a::Int, b::Int) = for i in a:b; write(io, @inbounds buf[i]); end

# A non-negative integer in decimal.
function _usd_write_uint(io::IO, v::Integer, buf::Vector{UInt8})
    v == 0 && return (write(io, UInt8('0')); nothing)
    k = 0
    while v > 0
        k += 1
        @inbounds buf[k] = UInt8('0') + (v % 10) % UInt8
        v = div(v, 10)
    end
    for i in k:-1:1
        write(io, @inbounds buf[i])
    end
    return nothing
end

function _usd_write_int(io::IO, v::Int, buf::Vector{UInt8})
    v < 0 && (write(io, UInt8('-')); return _usd_write_uint(io, -Int128(v), buf))
    return _usd_write_uint(io, v, buf)
end

function _usd_write_num(io::IO, x::Float64, buf::Vector{UInt8})
    isnan(x) && return (print(io, "NaN"); nothing)
    x == 0 && return (write(io, UInt8('0')); nothing)
    isinf(x) && return (print(io, x > 0 ? "Infinity" : "-Infinity"); nothing)
    x < 0 && (write(io, UInt8('-')); x = -x)
    k, n = _usd_shortest_digits!(buf, x)
    if k <= n <= 21
        _usd_write_bytes(io, buf, 1, k)
        _usd_write_zeros(io, n - k)
    elseif 0 < n <= 21
        _usd_write_bytes(io, buf, 1, n)
        write(io, UInt8('.'))
        _usd_write_bytes(io, buf, n + 1, k)
    elseif -6 < n <= 0
        write(io, UInt8('0'), UInt8('.'))
        _usd_write_zeros(io, -n)
        _usd_write_bytes(io, buf, 1, k)
    else
        write(io, @inbounds buf[1])
        k > 1 && (write(io, UInt8('.')); _usd_write_bytes(io, buf, 2, k))
        write(io, UInt8('e'), n - 1 >= 0 ? UInt8('+') : UInt8('-'))
        _usd_write_uint(io, abs(n - 1), buf)
    end
    return nothing
end

function _usd_num_string(x::Float64)
    io = IOBuffer()
    _usd_write_num(io, x, Vector{UInt8}(undef, 24))
    return String(take!(io))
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
    pow10(k) = k >= 0 ? Rational{BigInt}(big(10)^k) : 1 // big(10)^(-k)
    # e = floor(log10(x)), corrected for the rounding of the logarithm.
    e = floor(Int, log10(x))
    while r >= pow10(e + 1)
        e += 1
    end
    while r < pow10(e)
        e -= 1
    end
    n = round(BigInt, r * pow10(p - 1 - e), RoundNearestTiesUp)
    if n >= big(10)^p
        n = div(n, 10)
        e += 1
    end
    return _usd_precision_format(string(n), e, p)
end

# The p significant digits `digits` of a value with decimal exponent e, as
# toPrecision writes them.
function _usd_precision_format(digits::String, e::Int, p::Int)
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
                # A `None` sample blocks the value at that time, as the
                # crate's ValueBlock does; the composer leaves it out.
                push!(vals, v isa _UsdaNone ? _USD_UNDEF : _usda_convert(prop, v, src))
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

# ============================== USDC ==============================
# USDCParser.js reads the binary crate. Diff3D builds the same data model
# with every read bounds-checked; a corrupt crate raises an ArgumentError
# where three.js reads zeros or stops short (its LZ4 decoder truncates
# silently, out-of-range token and path indices become ""). Values three.js
# reads wrongly or not at all follow the crate format (see `parse_usd`):
# negative inlined ints (USDCParser.js:1139 returns the unsigned bits),
# inlined halves and double/half vectors (USDCParser.js:1229 returns the raw
# payload), non-inlined strings (USDCParser.js:1331 indexes the token table
# with a string index), dictionaries (USDCParser.js:1424 reads a nonexistent
# `reader.position`), list ops other than paths and the reference and payload
# arcs (USDCParser.js:1476, 1557 return null), the array types
# USDCParser.js:1721 skips, and compressed int64, double and half arrays
# (USDCParser.js:1797).

const _USDC_BOOL = 1
const _USDC_UCHAR = 2
const _USDC_INT = 3
const _USDC_UINT = 4
const _USDC_INT64 = 5
const _USDC_UINT64 = 6
const _USDC_HALF = 7
const _USDC_FLOAT = 8
const _USDC_DOUBLE = 9
const _USDC_STRING = 10
const _USDC_TOKEN = 11
const _USDC_ASSET = 12
const _USDC_MATRIX2D = 13
const _USDC_MATRIX3D = 14
const _USDC_MATRIX4D = 15
const _USDC_QUATD = 16
const _USDC_QUATF = 17
const _USDC_QUATH = 18
const _USDC_VEC2D = 19
const _USDC_VEC4I = 30
const _USDC_DICTIONARY = 31
const _USDC_TOKEN_LISTOP = 32
const _USDC_STRING_LISTOP = 33
const _USDC_PATH_LISTOP = 34
const _USDC_REFERENCE_LISTOP = 35
const _USDC_INT_LISTOP = 36
const _USDC_INT64_LISTOP = 37
const _USDC_UINT_LISTOP = 38
const _USDC_UINT64_LISTOP = 39
const _USDC_PATH_VECTOR = 40
const _USDC_TOKEN_VECTOR = 41
const _USDC_SPECIFIER = 42
const _USDC_PERMISSION = 43
const _USDC_VARIABILITY = 44
const _USDC_VARIANT_SELECTION = 45
const _USDC_TIME_SAMPLES = 46
const _USDC_PAYLOAD = 47
const _USDC_DOUBLE_VECTOR = 48
const _USDC_STRING_VECTOR = 50
const _USDC_VALUE_BLOCK = 51
const _USDC_PAYLOAD_LISTOP = 55
const _USDC_TIMECODE = 56
const _USDC_ANIMATION_BLOCK = 60

# Vec2d (19) through Vec4i (30): (components, scalar kind) with kind
# :d double, :f float, :h half, :i int.
const _USDC_VEC_SHAPES = ((2, :d), (2, :f), (2, :h), (2, :i), (3, :d), (3, :f), (3, :h), (3, :i),
                          (4, :d), (4, :f), (4, :h), (4, :i))

# Value nesting (time samples and dictionaries hold values) is bounded.
const _USDC_MAX_DEPTH = 64

mutable struct _USDCReader
    data::Vector{UInt8}
    major::Int
    minor::Int
    patch::Int
    tokens::Vector{String}
    strings::Vector{UInt32}
    field_tokens::Vector{Int32}
    field_reps::Vector{UInt64}
    field_sets::Vector{UInt32}
    paths::Vector{String}
    cache::Dict{Int,Any}
end

@noinline _usdc_error(msg::AbstractString) = _usd_error("USDC: $msg")

@inline function _usdc_check(r::_USDCReader, offset::Integer, n::Integer, what::AbstractString)
    (offset >= 0 && n >= 0 && Int128(offset) + Int128(n) <= length(r.data)) ||
        _usdc_error("$what at offset $offset ($n bytes) is outside the $(length(r.data))-byte file")
    return nothing
end

@inline function _usdc_load(::Type{T}, data::Vector{UInt8}, offset::Int) where {T}
    # Little-endian load of a bits type at a 0-based offset already checked.
    v = zero(T)
    @inbounds for k in sizeof(T):-1:1
        v = (v << 8) | T(data[offset + k])
    end
    return v
end

@inline _usdc_u8(r::_USDCReader, o::Integer, what) = (_usdc_check(r, o, 1, what); r.data[o + 1])
@inline _usdc_u16(r::_USDCReader, o::Integer, what) = (_usdc_check(r, o, 2, what); _usdc_load(UInt16, r.data, Int(o)))
@inline _usdc_u32(r::_USDCReader, o::Integer, what) = (_usdc_check(r, o, 4, what); _usdc_load(UInt32, r.data, Int(o)))
@inline _usdc_u64(r::_USDCReader, o::Integer, what) = (_usdc_check(r, o, 8, what); _usdc_load(UInt64, r.data, Int(o)))
@inline _usdc_i64(r::_USDCReader, o::Integer, what) = reinterpret(Int64, _usdc_u64(r, o, what))
@inline _usdc_f32(r::_USDCReader, o::Integer, what) = Float64(reinterpret(Float32, _usdc_u32(r, o, what)))
@inline _usdc_f64(r::_USDCReader, o::Integer, what) = reinterpret(Float64, _usdc_u64(r, o, what))
@inline _usdc_half(bits::UInt16) = Float64(reinterpret(Float16, bits))

# A count read as uint64 that must fit in what remains of the file at
# `bytes_each` bytes per item.
function _usdc_count(r::_USDCReader, o::Integer, bytes_each::Int, what::AbstractString)
    n = _usdc_u64(r, o, what)
    n <= UInt64(length(r.data)) ÷ UInt64(max(bytes_each, 1)) ||
        _usdc_error("$what count $n does not fit in the file")
    return Int(n)
end

# A count of items stored compressed: integer coding packs an item in two
# bits at best and LZ4 expands at most 255 times, so a count above 1020
# items per byte of the file is corrupt.
function _usdc_packed_count(r::_USDCReader, o::Integer, what::AbstractString)
    n = _usdc_u64(r, o, what)
    n <= UInt64(1020) * UInt64(length(r.data)) || _usdc_error("$what count $n does not fit in the file")
    return Int(n)
end

# ---- LZ4 (TfFastCompression) ----

# One LZ4 block from src[ipos:iend] (1-based) into out starting at opos;
# returns the next output position. Every literal and match must stay inside
# both buffers.
function _usdc_lz4_block!(out::Vector{UInt8}, opos::Int, src::Vector{UInt8}, ipos::Int, iend::Int)
    oend = length(out)
    ostart = opos
    @inbounds while ipos <= iend
        token = src[ipos]
        ipos += 1
        lit = Int(token >> 4)
        if lit == 15
            while true
                ipos <= iend || _usdc_error("an LZ4 literal length runs past its block")
                b = src[ipos]
                ipos += 1
                lit += b
                b == 0xff || break
            end
        end
        ipos + lit - 1 <= iend || _usdc_error("LZ4 literals run past their block")
        opos + lit - 1 <= oend || _usdc_error("LZ4 literals overrun the declared size")
        copyto!(out, opos, src, ipos, lit)
        ipos += lit
        opos += lit
        ipos > iend && break                      # the last sequence has no match
        ipos + 1 <= iend || _usdc_error("an LZ4 match offset runs past its block")
        offset = Int(src[ipos]) | (Int(src[ipos + 1]) << 8)
        ipos += 2
        offset == 0 && _usdc_error("an LZ4 match has offset 0")
        ml = Int(token & 0x0f) + 4
        if ml == 19
            while true
                ipos <= iend || _usdc_error("an LZ4 match length runs past its block")
                b = src[ipos]
                ipos += 1
                ml += b
                b == 0xff || break
            end
        end
        opos - offset >= ostart || _usdc_error("an LZ4 match reaches before the start of the output")
        opos + ml - 1 <= oend || _usdc_error("an LZ4 match overruns the declared size")
        m = opos - offset
        for k in 0:(ml - 1)
            out[opos + k] = out[m + k]
        end
        opos += ml
    end
    return opos
end

# TfFastCompression::DecompressFromBuffer on file bytes [offset, offset+size)
# into at most `capacity` bytes; returns the decoded bytes. A chunked buffer
# (byte 0 = chunk count) holds int32 chunk sizes, and each chunk continues the
# output where the previous one ended (USDCParser.js:227 assumes 64 KiB
# chunks; OpenUSD's chunks are LZ4_MAX_INPUT_SIZE).
function _usdc_decompress(r::_USDCReader, offset::Integer, size::Integer, capacity::Integer, what::AbstractString)
    _usdc_check(r, offset, size, what)
    size >= 1 || _usdc_error("$what is an empty compressed buffer")
    # LZ4 cannot expand its input by more than 255 times, which bounds the
    # buffer whatever size the file declares.
    out = Vector{UInt8}(undef, min(Int(capacity), 255 * Int(size) + 64))
    src = r.data
    first = Int(offset) + 1
    last = Int(offset + size)
    nchunks = Int(src[first])
    if nchunks == 0
        n = _usdc_lz4_block!(out, 1, src, first + 1, last) - 1
    else
        header = first + 1
        body = header + 4 * nchunks
        body - 1 <= last || _usdc_error("$what chunk table runs past its buffer")
        opos = 1
        for c in 0:(nchunks - 1)
            csize = Int(reinterpret(Int32, _usdc_load(UInt32, src, header + 4c - 1)))
            (csize >= 0 && body + csize - 1 <= last) || _usdc_error("$what chunk $c runs past its buffer")
            opos = _usdc_lz4_block!(out, opos, src, body, body + csize - 1)
            body += csize
        end
        n = opos - 1
    end
    resize!(out, n)
    return out
end

# Usd_IntegerCompression: a common value, 2-bit codes, then the deltas
# (int8/int16/int32 for 32-bit integers, int16/int32/int64 for 64-bit ones).
function _usdc_decode_ints(::Type{T}, enc::Vector{UInt8}, n::Int, what::AbstractString) where {T}
    W = sizeof(T)
    out = Vector{T}(undef, n)
    n == 0 && return out
    ncodes = (2n + 7) >> 3
    length(enc) >= W + ncodes || _usdc_error("$what integer codes are truncated")
    common = reinterpret(signed(T), _usdc_load(T, enc, 0))
    codes = W
    vints = W + ncodes
    prev = zero(signed(T))
    len = length(enc)
    # Delta widths for codes 1-3: W/4, W/2 and W bytes; each branch has a
    # fixed type so the loop compiles without dispatch.
    @inbounds for i in 1:n
        code = (enc[codes + ((i - 1) >> 2) + 1] >> (2 * ((i - 1) & 3))) & 0x03
        delta = if code == 0
            common
        elseif code == 1
            W == 4 ? _usdc_delta(Int8, T, enc, vints, len, what) : _usdc_delta(Int16, T, enc, vints, len, what)
        elseif code == 2
            W == 4 ? _usdc_delta(Int16, T, enc, vints, len, what) : _usdc_delta(Int32, T, enc, vints, len, what)
        else
            W == 4 ? _usdc_delta(Int32, T, enc, vints, len, what) : _usdc_delta(Int64, T, enc, vints, len, what)
        end
        code == 0 || (vints += code == 1 ? W >> 2 : code == 2 ? W >> 1 : W)
        prev += delta
        out[i] = reinterpret(T, prev)
    end
    return out
end

@inline function _usdc_delta(::Type{D}, ::Type{T}, enc::Vector{UInt8}, at::Int, len::Int, what::AbstractString) where {D,T}
    at + sizeof(D) <= len || _usdc_error("$what integer deltas are truncated")
    return signed(T)(reinterpret(D, _usdc_load(unsigned(D), enc, at)))
end

# A compressed integer array of n items stored as u64 size + buffer at `o`;
# returns (values, offset after).
function _usdc_compressed_ints(r::_USDCReader, ::Type{T}, o::Integer, n::Int, what::AbstractString) where {T}
    size = _usdc_count(r, o, 1, what)
    W = sizeof(T)
    n <= 255 * size * 4 || _usdc_error("$what declares $n integers in $size bytes")
    enc = n == 0 ? UInt8[] : _usdc_decompress(r, o + 8, size, n * W + ((2n + 7) >> 3) + W, what)
    return _usdc_decode_ints(T, enc, n, what), Int(o) + 8 + size
end

# ---- structure ----

function _usdc_token(r::_USDCReader, i::Integer, what::AbstractString)
    (0 <= i < length(r.tokens)) || _usdc_error("$what token index $i is out of range")
    return r.tokens[i + 1]
end

function _usdc_string(r::_USDCReader, i::Integer, what::AbstractString)
    (0 <= i < length(r.strings)) || _usdc_error("$what string index $i is out of range")
    return _usdc_token(r, r.strings[i + 1], what)
end

function _usdc_path(r::_USDCReader, i::Integer, what::AbstractString)
    (0 <= i < length(r.paths) && !isempty(r.paths[i + 1])) || _usdc_error("$what path index $i is out of range")
    return r.paths[i + 1]
end

function _usdc_split_tokens(bytes::AbstractVector{UInt8}, n::Int)
    tokens = Vector{String}(undef, n)
    s = 1
    len = length(bytes)
    for i in 1:n
        e = s
        while e <= len && bytes[e] != 0x00
            e += 1
        end
        tokens[i] = s > len ? "" : _utf8_replace_invalid(String(bytes[s:(e - 1)]))
        s = e + 1
    end
    return tokens
end

@inline _usdc_old(r::_USDCReader) = r.major == 0 && r.minor < 4

function _usdc_read_tokens!(r::_USDCReader, sec)
    sec === nothing && return
    o = sec[1]
    # Each token takes at least its NUL byte of the (decompressed) table.
    n = _usdc_u64(r, o, "TOKENS")
    if _usdc_old(r)
        nbytes = _usdc_count(r, o + 8, 1, "TOKENS")
        _usdc_check(r, o + 16, nbytes, "TOKENS")
        n <= UInt64(nbytes) || _usdc_error("TOKENS declares $n tokens in $nbytes bytes")
        r.tokens = _usdc_split_tokens(view(r.data, (o + 17):(o + 16 + nbytes)), Int(n))
    else
        usize = _usdc_u64(r, o + 8, "TOKENS")
        csize = _usdc_count(r, o + 16, 1, "TOKENS")
        usize <= UInt64(255 * csize + 64) || _usdc_error("TOKENS declare $usize bytes from $csize compressed bytes")
        bytes = _usdc_decompress(r, o + 24, csize, Int(usize), "TOKENS")
        length(bytes) == usize || _usdc_error("TOKENS decompress to $(length(bytes)) bytes, not $usize")
        n <= usize || _usdc_error("TOKENS declares $n tokens in $usize bytes")
        r.tokens = _usdc_split_tokens(bytes, Int(n))
    end
end

function _usdc_read_strings!(r::_USDCReader, sec)
    sec === nothing && return
    o = sec[1]
    n = _usdc_count(r, o, 4, "STRINGS")
    _usdc_check(r, o + 8, 4n, "STRINGS")
    r.strings = UInt32[_usdc_load(UInt32, r.data, o + 8 + 4i) for i in 0:(n - 1)]
end

function _usdc_read_fields!(r::_USDCReader, sec)
    sec === nothing && return
    o, size = sec
    if _usdc_old(r)
        n = size ÷ 12
        _usdc_check(r, o, 12n, "FIELDS")
        r.field_tokens = Int32[reinterpret(Int32, _usdc_load(UInt32, r.data, o + 12i)) for i in 0:(n - 1)]
        r.field_reps = UInt64[_usdc_load(UInt64, r.data, o + 12i + 4) for i in 0:(n - 1)]
    else
        n = _usdc_packed_count(r, o, "FIELDS")
        tokens, o2 = _usdc_compressed_ints(r, Int32, o + 8, n, "FIELDS token indices")
        rsize = _usdc_count(r, o2, 1, "FIELDS")
        reps = _usdc_decompress(r, o2 + 8, rsize, 8n, "FIELDS value reps")
        length(reps) == 8n || _usdc_error("FIELDS value reps decompress to $(length(reps)) bytes, not $(8n)")
        r.field_tokens = tokens
        r.field_reps = UInt64[_usdc_load(UInt64, reps, 8i) for i in 0:(n - 1)]
    end
end

function _usdc_read_field_sets!(r::_USDCReader, sec)
    sec === nothing && return
    o, size = sec
    if _usdc_old(r)
        n = size ÷ 4
        _usdc_check(r, o, 4n, "FIELDSETS")
        r.field_sets = UInt32[_usdc_load(UInt32, r.data, o + 4i) for i in 0:(n - 1)]
    else
        n = _usdc_packed_count(r, o, "FIELDSETS")
        r.field_sets = _usdc_compressed_ints(r, UInt32, o + 8, n, "FIELDSETS")[1]
    end
end

function _usdc_path_join(r::_USDCReader, parent::String, token_index::Integer, is_property::Bool)
    elem = _usdc_token(r, token_index, "PATHS element")
    is_property && return parent * "." * elem
    return parent == "/" ? "/" * elem : parent * "/" * elem
end

function _usdc_set_path!(r::_USDCReader, index::Integer, path::String)
    (0 <= index < length(r.paths)) || _usdc_error("PATHS index $index is out of range")
    r.paths[index + 1] = path
end

function _usdc_read_paths!(r::_USDCReader, sec)
    sec === nothing && return
    o = sec[1]
    n = _usdc_packed_count(r, o, "PATHS")
    r.paths = fill("", n)
    if _usdc_old(r)
        # The pre-0.4 tree: (index, token, bits) items, children first, then
        # siblings at a stored offset. An explicit stack replaces the recursion
        # of USDCParser.js:841, and an item is read at most once.
        stack = Tuple{Int,String}[(Int(o) + 8, "")]
        seen = Set{Int}()
        while !isempty(stack)
            pos, parent = pop!(stack)
            while true
                pos in seen && _usdc_error("PATHS items form a cycle")
                push!(seen, pos)
                index = _usdc_u32(r, pos, "PATHS")
                elem = _usdc_u32(r, pos + 4, "PATHS")
                bits = _usdc_u8(r, pos + 8, "PATHS")
                path = isempty(parent) ? "/" : _usdc_path_join(r, parent, elem, (bits & 0x04) != 0)
                _usdc_set_path!(r, index, path)
                has_child = (bits & 0x01) != 0
                has_sibling = (bits & 0x02) != 0
                pos += 9
                if has_child && has_sibling
                    sibling = _usdc_u64(r, pos, "PATHS")
                    sibling <= UInt64(length(r.data)) || _usdc_error("PATHS sibling offset $sibling is outside the file")
                    push!(stack, (Int(sibling), parent))
                    pos += 8
                    parent = path
                elseif has_child
                    parent = path
                elseif !has_sibling
                    break
                end
            end
        end
    else
        # The encoded entries can be fewer than the table (the empty path is
        # not encoded); USDCParser.js:806 decodes the table size instead.
        encoded = _usdc_u64(r, o + 8, "PATHS")
        encoded <= UInt64(n) || _usdc_error("PATHS encodes $encoded entries for a table of $n")
        n = Int(encoded)
        indices, o2 = _usdc_compressed_ints(r, Int32, o + 16, n, "PATHS indices")
        elements, o3 = _usdc_compressed_ints(r, Int32, o2, n, "PATHS element tokens")
        jumps, _ = _usdc_compressed_ints(r, Int32, o3, n, "PATHS jumps")
        # USDCParser.js:905 with the recursion on siblings made a stack; each
        # entry is visited once.
        visited = falses(n)
        stack = Tuple{Int,String}[(1, "")]
        while !isempty(stack)
            cur, parent = pop!(stack)
            while cur <= n
                visited[cur] && _usdc_error("PATHS jumps revisit entry $(cur - 1)")
                visited[cur] = true
                this = cur
                cur += 1
                elem = elements[this]
                if isempty(parent)
                    path = "/"
                    parent = path
                else
                    elem == typemin(Int32) && _usdc_error("PATHS element token index is out of range")
                    path = _usdc_path_join(r, parent, abs(elem), elem < 0)
                end
                _usdc_set_path!(r, indices[this], path)
                jump = jumps[this]
                if jump > 0 || jump == -1
                    if jump > 0
                        this + jump <= n || _usdc_error("PATHS jump $jump leaves the table")
                        push!(stack, (this + jump, parent))
                    end
                    parent = path
                elseif jump != 0
                    break
                end
            end
        end
    end
end

function _usdc_read_specs(r::_USDCReader, sec)
    sec === nothing && return Tuple{Int,Int,Int}[]
    o, size = sec
    if _usdc_old(r)
        width = (r.minor == 0 && r.patch == 1) ? 16 : 12
        n = size ÷ width
        _usdc_check(r, o, width * n, "SPECS")
        return [(Int(_usdc_load(UInt32, r.data, o + width * i)), Int(_usdc_load(UInt32, r.data, o + width * i + 4)),
                 Int(_usdc_load(UInt32, r.data, o + width * i + 8))) for i in 0:(n - 1)]
    end
    n = _usdc_packed_count(r, o, "SPECS")
    paths, o2 = _usdc_compressed_ints(r, UInt32, o + 8, n, "SPECS paths")
    sets, o3 = _usdc_compressed_ints(r, UInt32, o2, n, "SPECS field sets")
    types, _ = _usdc_compressed_ints(r, UInt32, o3, n, "SPECS types")
    return [(Int(paths[i]), Int(sets[i]), Int(types[i])) for i in 1:n]
end

# ---- values ----

@inline _usdc_rep_type(rep::UInt64) = Int((rep >> 48) & 0xff)
@inline _usdc_rep_array(rep::UInt64) = (rep & 0x8000000000000000) != 0
@inline _usdc_rep_inlined(rep::UInt64) = (rep & 0x4000000000000000) != 0
@inline _usdc_rep_compressed(rep::UInt64) = (rep & 0x2000000000000000) != 0
@inline _usdc_rep_payload(rep::UInt64) = Int(rep & 0x0000ffffffffffff)

function _usdc_value(r::_USDCReader, rep::UInt64, depth::Int)
    depth <= _USDC_MAX_DEPTH || _usdc_error("values nest deeper than $_USDC_MAX_DEPTH levels")
    t = _usdc_rep_type(rep)
    t == _USDC_TIME_SAMPLES && return _usdc_time_samples(r, _usdc_rep_payload(rep), depth)
    _usdc_rep_inlined(rep) && return _usdc_inlined(r, t, UInt32(rep & 0xffffffff))
    o = _usdc_rep_payload(rep)
    _usdc_rep_array(rep) && o == 0 && return Any[]           # USDCParser.js:1092
    o < length(r.data) || _usdc_error("payload offset $o of type $t is outside the file")
    _usdc_rep_array(rep) && return _usdc_array(r, t, o, _usdc_rep_compressed(rep))
    return _usdc_scalar(r, t, o, depth)
end

@inline _usdc_int8s(p::UInt32, k::Int) = Float64[Float64(reinterpret(Int8, UInt8((p >> (8i)) & 0xff))) for i in 0:(k - 1)]

function _usdc_inlined(r::_USDCReader, t::Int, p::UInt32)
    t == _USDC_BOOL && return p != 0
    t == _USDC_UCHAR && return Float64(p & 0xff)
    (t == _USDC_INT || t == _USDC_INT64) && return Float64(reinterpret(Int32, p))
    (t == _USDC_UINT || t == _USDC_UINT64) && return Float64(p)
    t == _USDC_HALF && return _usdc_half(UInt16(p & 0xffff))
    (t == _USDC_FLOAT || t == _USDC_DOUBLE || t == _USDC_TIMECODE) && return Float64(reinterpret(Float32, p))
    (t == _USDC_TOKEN || t == _USDC_ASSET) && return _usdc_token(r, p, "inlined value")
    t == _USDC_STRING && return _usdc_string(r, p, "inlined value")
    (t == _USDC_SPECIFIER || t == _USDC_PERMISSION || t == _USDC_VARIABILITY) && return Float64(p)
    if _USDC_VEC2D <= t <= _USDC_VEC4I
        k, kind = _USDC_VEC_SHAPES[t - _USDC_VEC2D + 1]
        # A two-half vector fits in the payload; other vectors whose
        # components are small integers are stored as int8s.
        (k == 2 && kind === :h) && return _USDNums([_usdc_half(UInt16(p & 0xffff)), _usdc_half(UInt16(p >> 16))])
        return _USDNums(_usdc_int8s(p, k))
    end
    if _USDC_MATRIX2D <= t <= _USDC_MATRIX4D
        k = t - _USDC_MATRIX2D + 2
        d = _usdc_int8s(p, k)
        m = zeros(k * k)
        for i in 1:k
            m[(i - 1) * k + i] = d[i]
        end
        return _USDNums(m)
    end
    t == _USDC_DICTIONARY && return _USDObj()                 # an empty dictionary
    t == _USDC_VALUE_BLOCK && return _USD_UNDEF
    t == _USDC_ANIMATION_BLOCK && return _USD_UNDEF
    return Float64(p)                                         # USDCParser.js:1229
end

# Time samples (USDCParser.js:1235): relative offsets to the times rep and to
# the count and reps of the values.
function _usdc_time_samples(r::_USDCReader, o::Int, depth::Int)
    times_at = o + _usdc_i64(r, o, "time samples")
    times = _usdc_value(r, _usdc_u64(r, times_at, "time samples"), depth + 1)
    values_at = times_at + 8 + _usdc_i64(r, times_at + 8, "time samples")
    n = _usdc_count(r, values_at, 8, "time sample values")
    _usdc_check(r, values_at + 8, 8n, "time sample values")
    values = Any[_usdc_value(r, _usdc_load(UInt64, r.data, values_at + 8 + 8i), depth + 1) for i in 0:(n - 1)]
    tlist = times isa Vector{Float64} ? _USDNums(times) :
            times isa Vector{Any} || times isa _USDNums ? times : Any[times]
    length(tlist) == n || _usdc_error("time samples hold $(length(tlist)) times and $n values")
    s = _USDObj()
    s["times"] = tlist
    s["values"] = _usd_compact_array(values)
    return s
end

function _usdc_vec(r::_USDCReader, o::Int, k::Int, kind::Symbol)
    if kind === :d
        return _USDNums([_usdc_f64(r, o + 8i, "vector") for i in 0:(k - 1)])
    elseif kind === :f
        return _USDNums([_usdc_f32(r, o + 4i, "vector") for i in 0:(k - 1)])
    elseif kind === :h
        return _USDNums([_usdc_half(_usdc_u16(r, o + 2i, "vector")) for i in 0:(k - 1)])
    end
    return _USDNums([Float64(reinterpret(Int32, _usdc_u32(r, o + 4i, "vector"))) for i in 0:(k - 1)])
end

# A list op: a flag byte, then the explicit, added, prepended, appended,
# deleted and reordered item lists. The first non-empty list of prepend,
# explicit, append, add is the value (USDCParser.js:1527).
function _usdc_listop(r::_USDCReader, o::Int, item)
    flags = _usdc_u8(r, o, "list op")
    pos = o + 1
    lists = Dict{UInt8,Vector{Any}}()
    for bit in (0x02, 0x04, 0x20, 0x40, 0x08, 0x10)
        (flags & bit) == 0 && continue
        n = _usdc_count(r, pos, 1, "list op")
        pos += 8
        items = Any[]
        for _ in 1:n
            v, pos = item(pos)
            push!(items, v)
        end
        lists[bit] = items
    end
    for bit in (0x20, 0x02, 0x40, 0x04)
        items = get(lists, bit, Any[])
        isempty(items) || return items
    end
    return nothing
end

# SdfReference / SdfPayload: asset path (string index), prim path (path
# index), layer offset (two doubles); a reference also has customData.
function _usdc_arc(r::_USDCReader, pos::Int, is_reference::Bool, depth::Int)
    asset = _usdc_string(r, _usdc_u32(r, pos, "reference"), "reference asset")
    prim_index = _usdc_u32(r, pos + 4, "reference")
    # An arc without a prim path stores the index of the empty path.
    prim_index < length(r.paths) || _usdc_error("reference prim path index $prim_index is out of range")
    prim = r.paths[prim_index + 1]
    pos += 8
    # Payloads carry a layer offset from crate version 0.8.0 on.
    if is_reference || (r.major, r.minor) >= (0, 8)
        _usdc_check(r, pos, 16, "reference layer offset")
        pos += 16
    end
    if is_reference
        _, pos = _usdc_dictionary(r, pos, depth + 1)
    end
    text = (isempty(asset) ? "" : "@" * asset * "@") * (isempty(prim) || prim == "/" ? "" : "<" * prim * ">")
    return text, pos
end

_usdc_arc_text(items::Vector{Any}) = length(items) == 1 ? items[1] : "[" * join(items, ", ") * "]"

# VtDictionary: a count, then per entry a key string index and an int64
# offset, relative to itself, of the value's rep; the next entry follows the
# rep (OpenUSD's _RecursiveRead, as for time samples).
function _usdc_dictionary(r::_USDCReader, o::Int, depth::Int)
    depth <= _USDC_MAX_DEPTH || _usdc_error("dictionaries nest deeper than $_USDC_MAX_DEPTH levels")
    n = _usdc_count(r, o, 20, "dictionary")
    pos = o + 8
    d = _USDObj()
    for _ in 1:n
        key = _usdc_string(r, _usdc_u32(r, pos, "dictionary"), "dictionary key")
        rel = _usdc_i64(r, pos + 4, "dictionary")
        at = pos + 4 + rel
        (0 <= at <= length(r.data) - 8) || _usdc_error("dictionary value offset is outside the file")
        v = _usdc_value(r, _usdc_load(UInt64, r.data, Int(at)), depth + 1)
        d[key] = v
        pos = Int(at) + 8
    end
    return d, pos
end

function _usdc_scalar(r::_USDCReader, t::Int, o::Int, depth::Int)
    t == 0 && return nothing
    t == _USDC_BOOL && return _usdc_u8(r, o, "bool") != 0
    t == _USDC_UCHAR && return Float64(_usdc_u8(r, o, "uchar"))
    t == _USDC_INT && return Float64(reinterpret(Int32, _usdc_u32(r, o, "int")))
    t == _USDC_UINT && return Float64(_usdc_u32(r, o, "uint"))
    t == _USDC_INT64 && return Float64(_usdc_i64(r, o, "int64"))
    t == _USDC_UINT64 && return Float64(_usdc_u64(r, o, "uint64"))
    t == _USDC_HALF && return _usdc_half(_usdc_u16(r, o, "half"))
    t == _USDC_FLOAT && return _usdc_f32(r, o, "float")
    (t == _USDC_DOUBLE || t == _USDC_TIMECODE) && return _usdc_f64(r, o, "double")
    t == _USDC_STRING && return _usdc_string(r, _usdc_u32(r, o, "string"), "string")
    (t == _USDC_TOKEN || t == _USDC_ASSET) && return _usdc_token(r, _usdc_u32(r, o, "token"), "token")
    if _USDC_VEC2D <= t <= _USDC_VEC4I
        k, kind = _USDC_VEC_SHAPES[t - _USDC_VEC2D + 1]
        return _usdc_vec(r, o, k, kind)
    end
    if _USDC_MATRIX2D <= t <= _USDC_MATRIX4D
        k = t - _USDC_MATRIX2D + 2
        return _usdc_vec(r, o, k * k, :d)
    end
    t == _USDC_QUATD && return _usdc_vec(r, o, 4, :d)
    t == _USDC_QUATF && return _usdc_vec(r, o, 4, :f)
    t == _USDC_QUATH && return _usdc_vec(r, o, 4, :h)
    if t == _USDC_TOKEN_VECTOR || t == _USDC_PATH_VECTOR || t == _USDC_STRING_VECTOR
        n = _usdc_count(r, o, 4, "vector")
        _usdc_check(r, o + 8, 4n, "vector")
        idx = (_usdc_load(UInt32, r.data, o + 8 + 4i) for i in 0:(n - 1))
        t == _USDC_TOKEN_VECTOR && return Any[_usdc_token(r, i, "token vector") for i in idx]
        t == _USDC_STRING_VECTOR && return Any[_usdc_string(r, i, "string vector") for i in idx]
        return Any[_usdc_path(r, i, "path vector") for i in idx]
    end
    if t == _USDC_DOUBLE_VECTOR
        n = _usdc_count(r, o, 8, "double vector")
        _usdc_check(r, o + 8, 8n, "double vector")
        return Float64[reinterpret(Float64, _usdc_load(UInt64, r.data, o + 8 + 8i)) for i in 0:(n - 1)]
    end
    t == _USDC_DICTIONARY && return _usdc_dictionary(r, o, depth)[1]
    if t == _USDC_PATH_LISTOP
        return _usdc_listop(r, o, p -> (_usdc_path(r, _usdc_u32(r, p, "path list op"), "path list op"), p + 4))
    elseif t == _USDC_TOKEN_LISTOP
        return _usdc_listop(r, o, p -> (_usdc_token(r, _usdc_u32(r, p, "token list op"), "token list op"), p + 4))
    elseif t == _USDC_STRING_LISTOP
        return _usdc_listop(r, o, p -> (_usdc_string(r, _usdc_u32(r, p, "string list op"), "string list op"), p + 4))
    elseif t == _USDC_INT_LISTOP
        return _usdc_listop(r, o, p -> (Float64(reinterpret(Int32, _usdc_u32(r, p, "list op"))), p + 4))
    elseif t == _USDC_UINT_LISTOP
        return _usdc_listop(r, o, p -> (Float64(_usdc_u32(r, p, "list op")), p + 4))
    elseif t == _USDC_INT64_LISTOP
        return _usdc_listop(r, o, p -> (Float64(_usdc_i64(r, p, "list op")), p + 8))
    elseif t == _USDC_UINT64_LISTOP
        return _usdc_listop(r, o, p -> (Float64(_usdc_u64(r, p, "list op")), p + 8))
    elseif t == _USDC_REFERENCE_LISTOP || t == _USDC_PAYLOAD_LISTOP
        items = _usdc_listop(r, o, p -> _usdc_arc(r, p, t == _USDC_REFERENCE_LISTOP, depth))
        items === nothing && return nothing
        # The text shape USDAParser gives a reference list
        # ([ "@a@<p>" ]) or a payload ("@a@<p>").
        return t == _USDC_REFERENCE_LISTOP ? Any[_usdc_arc_text(items)] : _usdc_arc_text(items)
    elseif t == _USDC_PAYLOAD
        return _usdc_arc(r, o, false, depth)[1]
    end
    if t == _USDC_VARIANT_SELECTION
        n = _usdc_count(r, o, 8, "variant selection")
        m = _USDObj()
        for i in 0:(n - 1)
            k = _usdc_string(r, _usdc_u32(r, o + 8 + 8i, "variant selection"), "variant selection")
            v = _usdc_string(r, _usdc_u32(r, o + 12 + 8i, "variant selection"), "variant selection")
            (isempty(k) || isempty(v)) || (m[k] = v)
        end
        return m
    end
    (t == _USDC_SPECIFIER || t == _USDC_PERMISSION || t == _USDC_VARIABILITY) &&
        return Float64(_usdc_u32(r, o, "enum"))
    t == _USDC_VALUE_BLOCK && return _USD_UNDEF
    # Layer offsets, relocates, splines, path expressions and unregistered
    # values carry nothing the composer reads (USDCParser.js:1557 returns
    # null for them too).
    return nothing
end

# Element layout of an array type: (bytes per item, components, kind).
function _usdc_array_layout(t::Int)
    t == _USDC_INT && return (4, 1, :i)
    t == _USDC_UINT && return (4, 1, :u)
    t == _USDC_INT64 && return (8, 1, :i64)
    t == _USDC_UINT64 && return (8, 1, :u64)
    t == _USDC_HALF && return (2, 1, :h)
    t == _USDC_FLOAT && return (4, 1, :f)
    (t == _USDC_DOUBLE || t == _USDC_TIMECODE) && return (8, 1, :d)
    t == _USDC_BOOL && return (1, 1, :bool)
    t == _USDC_UCHAR && return (1, 1, :uchar)
    # Asset path arrays hold string indices, unlike inlined asset paths.
    t == _USDC_TOKEN && return (4, 1, :token)
    (t == _USDC_STRING || t == _USDC_ASSET) && return (4, 1, :string)
    t == _USDC_QUATD && return (32, 4, :d)
    t == _USDC_QUATF && return (16, 4, :f)
    t == _USDC_QUATH && return (8, 4, :h)
    if _USDC_MATRIX2D <= t <= _USDC_MATRIX4D
        k = (t - _USDC_MATRIX2D + 2)^2
        return (8k, k, :d)
    end
    if _USDC_VEC2D <= t <= _USDC_VEC4I
        k, kind = _USDC_VEC_SHAPES[t - _USDC_VEC2D + 1]
        w = kind === :d ? 8 : kind === :h ? 2 : 4
        return (w * k, k, kind)
    end
    return nothing
end

function _usdc_array(r::_USDCReader, t::Int, o::Int, compressed::Bool)
    if r.major == 0 && r.minor < 7
        n = Int(_usdc_u32(r, o, "array size"))
        o += 4
    else
        n64 = _usdc_u64(r, o, "array size")
        n64 <= 0x7fffffff || _usdc_error("array size $n64 exceeds implementation limits")
        n = Int(n64)
        o += 8
    end
    n == 0 && return Any[]
    layout = _usdc_array_layout(t)
    layout === nothing && _usdc_error("arrays of value type $t are not a USD array type")
    width, k, kind = layout
    compressed && return _usdc_compressed_array(r, t, kind, o, n)
    n <= (length(r.data) - o) ÷ width || _usdc_error("array of $n items of type $t runs past the end of the file")
    m = n * k
    d = r.data
    if kind === :f
        return Float32[reinterpret(Float32, _usdc_load(UInt32, d, o + 4i)) for i in 0:(m - 1)]
    elseif kind === :d
        return Float64[reinterpret(Float64, _usdc_load(UInt64, d, o + 8i)) for i in 0:(m - 1)]
    elseif kind === :h
        return Float32[Float32(reinterpret(Float16, _usdc_load(UInt16, d, o + 2i))) for i in 0:(m - 1)]
    elseif kind === :i
        return Int32[reinterpret(Int32, _usdc_load(UInt32, d, o + 4i)) for i in 0:(m - 1)]
    elseif kind === :u
        return UInt32[_usdc_load(UInt32, d, o + 4i) for i in 0:(m - 1)]
    elseif kind === :i64
        return _USDNums(Float64[Float64(reinterpret(Int64, _usdc_load(UInt64, d, o + 8i))) for i in 0:(m - 1)])
    elseif kind === :u64
        return _USDNums(Float64[Float64(_usdc_load(UInt64, d, o + 8i)) for i in 0:(m - 1)])
    elseif kind === :bool
        return Any[d[o + i + 1] != 0 for i in 0:(m - 1)]
    elseif kind === :uchar
        return _USDNums(Float64[d[o + i + 1] for i in 0:(m - 1)])
    elseif kind === :token
        return Any[_usdc_token(r, _usdc_load(UInt32, d, o + 4i), "token array") for i in 0:(m - 1)]
    end
    return Any[_usdc_string(r, _usdc_load(UInt32, d, o + 4i), "string array") for i in 0:(m - 1)]
end

# Compressed arrays: integers by Usd_IntegerCompression; floating-point
# values as integers ('i') or as a lookup table of values plus compressed
# indices ('t').
function _usdc_compressed_array(r::_USDCReader, t::Int, kind::Symbol, o::Int, n::Int)
    if kind === :i
        return _usdc_compressed_ints(r, Int32, o, n, "int array")[1]
    elseif kind === :u
        return _usdc_compressed_ints(r, UInt32, o, n, "uint array")[1]
    elseif kind === :i64 || kind === :u64
        T = kind === :i64 ? Int64 : UInt64
        return _USDNums(Float64.(_usdc_compressed_ints(r, T, o, n, "int64 array")[1]))
    elseif (kind === :f || kind === :d || kind === :h) && t in (_USDC_FLOAT, _USDC_DOUBLE, _USDC_HALF, _USDC_TIMECODE)
        V = kind === :d ? Float64 : Float32
        code = _usdc_u8(r, o, "float array compression")
        if code == 0x69
            ints = _usdc_compressed_ints(r, Int32, o + 1, n, "float array")[1]
            return V[V(x) for x in ints]
        elseif code == 0x74
            lsize = Int(_usdc_u32(r, o + 1, "float table"))
            w = kind === :d ? 8 : kind === :h ? 2 : 4
            _usdc_check(r, o + 5, w * lsize, "float table")
            lut = V[kind === :d ? reinterpret(Float64, _usdc_load(UInt64, r.data, o + 5 + 8i)) :
                    kind === :h ? Float32(reinterpret(Float16, _usdc_load(UInt16, r.data, o + 5 + 2i))) :
                    reinterpret(Float32, _usdc_load(UInt32, r.data, o + 5 + 4i)) for i in 0:(lsize - 1)]
            idx = _usdc_compressed_ints(r, UInt32, o + 5 + w * lsize, n, "float table indices")[1]
            out = Vector{V}(undef, n)
            for i in 1:n
                idx[i] < lsize || _usdc_error("float table index $(idx[i]) is out of range")
                out[i] = lut[idx[i] + 1]
            end
            return out
        end
        _usdc_error("unknown float array compression code $code")
    end
    _usdc_error("arrays of value type $t cannot be compressed")
end

# The specsByPath of a USDC crate (USDCParser.parseData, USDCParser.js:511).
function _usdc_parse_data(bytes::AbstractVector{UInt8})
    data = Vector{UInt8}(bytes)
    length(data) >= 24 || _usdc_error("the file is too short for a crate header")
    data[1:8] == codeunits("PXR-USDC") || _usdc_error("the file does not start with PXR-USDC")
    r = _USDCReader(data, Int(data[9]), Int(data[10]), Int(data[11]), String[], UInt32[], Int32[], UInt64[],
                    UInt32[], String[], Dict{Int,Any}())
    toc = _usdc_u64(r, 16, "table of contents")
    toc <= UInt64(length(data)) || _usdc_error("the table of contents offset $toc is outside the file")
    toc = Int(toc)
    nsec = _usdc_count(r, toc, 32, "table of contents")
    sections = Dict{String,Tuple{Int,Int}}()
    for i in 0:(nsec - 1)
        at = Int(toc) + 8 + 32i
        _usdc_check(r, at, 32, "table of contents")
        name_bytes = data[(at + 1):(at + 16)]
        z = findfirst(==(0x00), name_bytes)
        name = _utf8_replace_invalid(String(name_bytes[1:(z === nothing ? 16 : z - 1)]))
        start = _usdc_u64(r, at + 16, "section")
        size = _usdc_u64(r, at + 24, "section")
        (start <= UInt64(length(data)) && size <= UInt64(length(data)) - start) ||
            _usdc_error("section $name lies outside the file")
        sections[name] = (Int(start), Int(size))
    end
    _usdc_read_tokens!(r, get(sections, "TOKENS", nothing))
    _usdc_read_strings!(r, get(sections, "STRINGS", nothing))
    _usdc_read_fields!(r, get(sections, "FIELDS", nothing))
    _usdc_read_field_sets!(r, get(sections, "FIELDSETS", nothing))
    _usdc_read_paths!(r, get(sections, "PATHS", nothing))
    specs = _usdc_read_specs(r, get(sections, "SPECS", nothing))
    out = _USDObj()
    for (path_index, set_index, spec_type) in specs
        path = _usdc_path(r, path_index, "spec")
        fields = _USDObj()
        i = set_index
        while true
            (0 <= i < length(r.field_sets)) || _usdc_error("field set $set_index runs past the FIELDSETS table")
            f = r.field_sets[i + 1]
            f == 0xffffffff && break
            f < length(r.field_reps) || _usdc_error("field index $f is out of range")
            name = _usdc_token(r, r.field_tokens[f + 1], "field name")
            # A field shared by many specs is decoded once, which keeps a
            # crate's cost linear in its size.
            value = get!(() -> _usdc_value(r, r.field_reps[f + 1], 0), r.cache, Int(f))
            fields[name] = value
            i += 1
        end
        out[path] = _usd_spec(Float64(spec_type), fields)
    end
    return out
end

# ============================== composition ==============================
# USDComposer.js: specsByPath -> scene graph. Diff3D objects carry no
# userData, so what three.js stores there is kept in the asset's `user_data`;
# what three.js only warns about (a texture it cannot find or decode, a
# skinned mesh without a skeleton, an animation track that names no object)
# is listed in the asset's `warnings`.

"""
    USDAsset

What [`parse_usd`](@ref) and [`load_usd`](@ref) return, as three.js r186
`USDLoader.parse` does:

- `scene`: the composed [`Group`](@ref), scaled by the layer's
  `metersPerUnit` and rotated by (-π/2, 0, 0) for `upAxis = "Z"`;
- `animations`: the [`AnimationClip`](@ref)s three.js puts on
  `group.animations` (one per `SkelAnimation` prim, then a
  `"TransformAnimation"` clip of time-sampled transform ops);
- `skeleton`: the [`Skeleton`](@ref) three.js sets as `group.skeleton` when
  the layer has exactly one skeleton, else `nothing`;
- `user_data`: per object or texture, what three.js keeps in `userData`
  (`"isSkelRoot"`, a camera's `"fStop"`, `"usdProjection"`,
  `"verticalApertureOffset"` and `"focusDistance"`, a texture's `"scale"` and
  `"bias"`);
- `warnings`: what three.js reports with `console.warn` and continues past;
- `missing_textures`: a [`MissingTexture`](@ref) for each texture that was
  not found (in the archive, or on disk next to a standalone layer) and so
  left its material slot empty, as three.js leaves it.
"""
struct USDAsset
    scene::Group
    animations::Vector{AnimationClip}
    skeleton::Union{Nothing,Skeleton}
    user_data::IdDict{Any,Dict{String,Any}}
    warnings::Vector{String}
    missing_textures::Vector{MissingTexture}
end
# The five-field constructor of Diff3D 2.0, without missing textures.
USDAsset(scene, animations, skeleton, user_data, warnings) =
    USDAsset(scene, animations, skeleton, user_data, warnings, MissingTexture[])

# State shared by a layer and the layers it references.
mutable struct _USDShared
    assets::Dict{String,Any}          # zip entry name -> specs (_USDObj) or image bytes
    names::Vector{String}             # entry names in archive order
    disk::Bool                        # resolve missing files on disk (standalone layers)
    stack::Vector{String}             # layers being composed, for cycle detection
    composed::Int                     # layers composed so far
    prims::Int                        # prims composed so far, over all layers
    budget::Base.RefValue{Int}        # bytes that may still be inflated from the archive
    zip::Union{Nothing,_ZipArchive}
    user_data::IdDict{Any,Dict{String,Any}}
    warnings::Vector{String}
    missing::Union{Nothing,_MissingTextures}  # textures not found (nothing: raise, missing_textures=:error)
end

# Referenced layers composed per load, and nesting of layers and prims.
# References re-compose their layer each time (as three.js does), so a few
# layers that reference each other several times multiply: the prims
# composed over all layers are bounded too.
const _USD_MAX_LAYERS = 1 << 16
const _USD_MAX_PRIMS = 1 << 22
const _USD_MAX_LAYER_DEPTH = 64
const _USD_MAX_PRIM_DEPTH = 256

mutable struct _USDComposer
    specs::_USDObj
    shared::_USDShared
    variants::Dict{String,String}
    base_path::String
    fps::Float64
    children::Dict{String,Vector{Tuple{String,String}}}
    attributes::Dict{String,_USDObj}                 # prim path -> attribute name -> spec
    materials_by_root::Dict{String,Vector{String}}
    shaders::Dict{String,Vector{String}}
    subsets::Dict{String,Vector{String}}
    bindings::Vector{Tuple{String,Int}}              # sorted (path, spec order) of *.material:binding
    skinned::Vector{Any}
    skeletons::Vector{Pair{String,Any}}
    texture_cache::Dict{String,Any}
    order::Dict{String,Int}
    variant_prims::Set{String}                       # prims with variantSetChildren
    attr_cache::Dict{String,_USDObj}
    binding_cache::Dict{String,Any}                  # prim -> its material:binding spec or nothing
    target_cache::Dict{String,Any}                   # prim -> the binding that applies or nothing
end

_uc_user!(c::_USDComposer, obj) = get!(() -> Dict{String,Any}(), c.shared.user_data, obj)
_uc_warn!(c::_USDComposer, msg::AbstractString) = push!(c.shared.warnings, String(msg))

# ---- JavaScript value helpers ----

@inline _uc_isarr(v) = _usd_is_arraylike(v)
_uc_len(v) = _uc_isarr(v) ? length(v) : v isa String ? _usd_utf16_length(v) : -1
@inline _uc_nonempty(v) = _uc_isarr(v) && length(v) > 0

# The i-th (0-based) number of an array value; out of range or not a number
# is the undefined/NaN three.js would compute with.
function _uc_num(v, i::Integer, what::AbstractString)
    (_uc_isarr(v) && 0 <= i < length(v)) || _usd_error("$what: item $i is out of range")
    x = v[i + 1]
    x isa Real && !(x isa Bool) || _usd_error("$what: item $i is not a number")
    return Float64(x)
end

function _uc_index(v, i::Integer, what::AbstractString)
    x = _uc_num(v, i, what)
    (isinteger(x) && x >= 0) || _usd_error("$what: $x is not an index")
    return Int(x)
end

# Number(value) with a fallback for NaN and infinities (_parseNumber,
# USDComposer.js:1632).
function _uc_number(v, fallback::Float64)
    n = if v isa Bool
        v ? 1.0 : 0.0
    elseif v isa Real
        Float64(v)
    elseif v === nothing
        0.0
    elseif v isa String
        b = codeunits(v)
        i, j = _js_trim_range(b, 1, length(b))
        _js_number(v, i, j)
    elseif _uc_isarr(v)
        length(v) == 0 ? 0.0 : length(v) == 1 ? _uc_number(v[1] isa Real ? Float64(v[1]) : v[1], NaN) : NaN
    else
        NaN
    end
    return isfinite(n) ? n : fallback
end

# `value || fallback` for a number attribute.
_uc_or(v, fallback::Float64) = _usd_truthy(v) ? (v isa Real ? Float64(v) : _usd_error("a USD size attribute is not a number")) : fallback

_uc_f32(x::Real) = Float64(Float32(x))

# ---- indexes (_buildIndexes, USDComposer.js:402) ----

function _USDComposer(specs::_USDObj, shared::_USDShared, variants::Dict{String,String}, base_path::String)
    c = _USDComposer(specs, shared, variants, base_path, 24.0, Dict{String,Vector{Tuple{String,String}}}(),
                     Dict{String,_USDObj}(), Dict{String,Vector{String}}(), Dict{String,Vector{String}}(),
                     Dict{String,Vector{String}}(), Tuple{String,Int}[], Any[], Pair{String,Any}[],
                     Dict{String,Any}(), Dict{String,Int}(), Set{String}(), Dict{String,_USDObj}(),
                     Dict{String,Any}(), Dict{String,Any}())
    keys = _usd_keys(specs)
    for (k, path) in enumerate(keys)
        c.order[path] = k
        spec = specs[path]
        spec isa _USDObj || _usd_error("the spec of $path is not an object")
        st = spec["specType"]
        fields = spec["fields"]
        fields isa _USDObj || _usd_error("the spec of $path has no fields")
        if st == _USD_SPEC_PRIM || st == _USD_SPEC_VARIANT
            _uc_nonempty(fields["variantSetChildren"]) && push!(c.variant_prims, path)
        end
        if st == _USD_SPEC_PRIM
            slash = something(findlast('/', path), 0)
            if slash > 1
                push!(get!(c.children, path[1:prevind(path, slash)], Tuple{String,String}[]),
                      (path[nextind(path, slash):end], path))
            elseif slash == 1 && ncodeunits(path) > 1
                push!(get!(c.children, "/", Tuple{String,String}[]), (path[2:end], path))
            end
            t = fields["typeName"]
            if t == "Material"
                parts = split(path, '/')
                root = length(parts) > 1 ? "/" * parts[2] : "/"
                push!(get!(c.materials_by_root, root, String[]), path)
            end
            if t == "Shader" && slash > 1
                anc = path[1:prevind(path, slash)]
                while !isempty(anc)
                    as = specs[anc]
                    if as isa _USDObj && as["specType"] == _USD_SPEC_PRIM && as["fields"]["typeName"] == "Material"
                        push!(get!(c.shaders, anc, String[]), path)
                        break
                    end
                    s2 = something(findlast('/', anc), 0)
                    s2 <= 1 && break
                    anc = anc[1:prevind(anc, s2)]
                end
            end
            if t == "GeomSubset" && slash > 1
                push!(get!(c.subsets, path[1:prevind(path, slash)], String[]), path)
            end
        elseif st == _USD_SPEC_ATTRIBUTE || st == _USD_SPEC_RELATIONSHIP
            dot = something(findlast('.', path), 0)
            if dot > 1
                get!(() -> _USDObj(), c.attributes, path[1:prevind(path, dot)])[path[nextind(path, dot):end]] = spec
            end
            endswith(path, ".material:binding") && push!(c.bindings, (path, k))
        end
    end
    sort!(c.bindings)
    root = specs["/"]
    rf = root isa _USDObj ? root["fields"] : _USDObj()
    fps = _usd_truthy(rf["timeCodesPerSecond"]) ? rf["timeCodesPerSecond"] :
          _usd_truthy(rf["framesPerSecond"]) ? rf["framesPerSecond"] : 24.0
    (fps isa Float64 && isfinite(fps) && fps > 0) || _usd_error("timeCodesPerSecond is not a positive number")
    c.fps = fps
    return c
end

# ---- attributes (USDComposer.js:1088-1206) ----

function _uc_resolve(c::_USDComposer, path::String, visited::Vector{String}=String[])
    p = replace(path, r"[<>]" => "")
    p in visited && return _USD_UNDEF
    spec = c.specs[p]
    spec isa _USDObj || return _USD_UNDEF
    fields = spec["fields"]
    fields isa _USDObj || return _USD_UNDEF
    length(visited) < _USD_MAX_PRIM_DEPTH || _usd_error("connections chain deeper than $_USD_MAX_PRIM_DEPTH")
    next = vcat(visited, p)
    conns = fields["connectionPaths"]
    if _uc_isarr(conns)
        for cp in conns
            cp isa String || continue
            v = _uc_resolve(c, cp, next)
            _usd_defined(v) && return v
        end
    end
    d = fields["default"]
    _usd_defined(d) && return d
    ts = fields["timeSamples"]
    if ts isa _USDObj
        times = ts["times"]
        values = ts["values"]
        if _uc_nonempty(times) && _uc_isarr(values)
            i = findfirst(==(0.0), times)
            k = i === nothing ? 1 : i
            return k <= length(values) ? values[k] : _USD_UNDEF
        end
    end
    return _USD_UNDEF
end

function _uc_collect!(c::_USDComposer, path::String, attrs::_USDObj)
    m = get(c.attributes, path, nothing)
    m === nothing && return
    for name in _usd_keys(m)
        spec = m[name]
        v = _uc_resolve(c, path * "." * name)
        _usd_defined(v) && (attrs[name] = v)
        f = spec["fields"]
        if f isa _USDObj
            es = f["elementSize"]
            _usd_defined(es) && (attrs[name * ":elementSize"] = es)
            tn = f["typeName"]
            (startswith(name, "primvars:") && _usd_defined(tn)) && (attrs[name * ":typeName"] = tn)
        end
    end
end

const _UC_VARIANT_PATH = r"\A(.+?)/\{(\w+)=(\w+)\}/(.+)\z"s

# (ancestor, path below it) for each proper or full prefix of `path` that
# has variant sets, outermost first.
function _uc_variant_ancestors(c::_USDComposer, path::String)
    out = Tuple{String,String}[]
    isempty(c.variant_prims) && return out
    i = 1
    while true
        j = findnext('/', path, i + 1)
        # Character indices, not byte offsets: a prim name may end in a
        # multi-byte (or invalid) UTF-8 sequence.
        e = j === nothing ? lastindex(path) : prevind(path, j)
        e >= 2 || break
        anc = SubString(path, 1, e)
        anc in c.variant_prims && push!(out, (String(anc), j === nothing ? "" : path[(j + 1):end]))
        j === nothing && break
        i = j
    end
    return out
end

function _uc_attributes(c::_USDComposer, path::String)
    cached = get(c.attr_cache, path, nothing)
    cached === nothing || return cached
    attrs = _uc_attributes_uncached(c, path)
    c.attr_cache[path] = attrs
    return attrs
end

function _uc_attributes_uncached(c::_USDComposer, path::String)
    attrs = _USDObj()
    _uc_collect!(c, path, attrs)
    m = match(_UC_VARIANT_PATH, path)
    if m !== nothing
        base = String(m.captures[1])
        rel = String(m.captures[4])
        for vp in _uc_variant_paths(c, base)
            startswith(path, vp) && continue
            _uc_collect!(c, vp * "/" * rel, attrs)
        end
    else
        # Variant opinions on ancestors, and on the prim itself (USD; three.js
        # reads only ancestors', USDComposer.js:1155).
        for (anc, rel) in _uc_variant_ancestors(c, path)
            for vp in _uc_variant_paths(c, anc)
                if isempty(rel)
                    _uc_collect!(c, vp, attrs)
                    # A text layer keeps xformOpOrder in the prim's fields.
                    vs = c.specs[vp]
                    if vs isa _USDObj && vs["fields"] isa _USDObj
                        order = vs["fields"]["xformOpOrder"]
                        _usd_defined(order) && (attrs["xformOpOrder"] = order)
                    end
                else
                    _uc_collect!(c, vp * "/" * rel, attrs)
                end
            end
        end
    end
    return attrs
end

# _getVariantPaths (USDComposer.js:793).
function _uc_variant_paths(c::_USDComposer, parent::String)
    out = String[]
    spec = c.specs[parent]
    spec isa _USDObj || return out
    f = spec["fields"]
    sets = f["variantSetChildren"]
    _uc_nonempty(sets) || return out
    for set in sets
        set isa String || continue
        sel = get(c.variants, set, "")
        if isempty(sel)
            vs = f["variantSelection"]
            vs isa _USDObj && (x = vs[set]; x isa String && (sel = x))
        end
        if isempty(sel)
            ss = c.specs[parent * "/{" * set * "=}"]
            if ss isa _USDObj
                vc = ss["fields"]["variantChildren"]
                _uc_nonempty(vc) && vc[1] isa String && (sel = vc[1])
            end
        end
        isempty(sel) || push!(out, parent * "/{" * set * "=" * sel * "}")
    end
    return out
end

# ---- transforms (applyTransform, USDComposer.js:162) ----

_uc_mat_from_usd(m) = Mat4(ntuple(i -> _uc_num(m, i - 1, "xformOp:transform"), 16))
_uc_scale_mat(x, y, z) = Mat4((x, 0.0, 0.0, 0.0, 0.0, y, 0.0, 0.0, 0.0, 0.0, z, 0.0, 0.0, 0.0, 0.0, 1.0))

function _uc_vec3(v, what::AbstractString)
    (_uc_isarr(v) && length(v) >= 3) || _usd_error("$what is not a 3-vector")
    return (_uc_num(v, 0, what), _uc_num(v, 1, what), _uc_num(v, 2, what))
end

# Matrix4.decompose, except where a scale is zero (or too small to divide
# by): three.js r186 then gives unit scale and no rotation (Matrix4.js:1079),
# which shows a prim USD collapses (a zero scale is how USD hides one). Here
# the scale keeps its zero and the rotation comes from the other columns.
function _uc_decompose(m::Mat4)
    e = m.e
    cols = ((e[1], e[2], e[3]), (e[5], e[6], e[7]), (e[9], e[10], e[11]))
    n = map(c -> sqrt(c[1]^2 + c[2]^2 + c[3]^2), cols)
    good = map(x -> x > 0 && isfinite(1 / x), n)
    all(good) && return mat4_decompose(m)
    pos = Vec3(e[13], e[14], e[15])
    unit(v) = (l = sqrt(v[1]^2 + v[2]^2 + v[3]^2); (v[1] / l, v[2] / l, v[3] / l))
    dot3(a, b) = a[1] * b[1] + a[2] * b[2] + a[3] * b[3]
    cross3(a, b) = (a[2] * b[3] - a[3] * b[2], a[3] * b[1] - a[1] * b[3], a[1] * b[2] - a[2] * b[1])
    r = Any[nothing, nothing, nothing]
    for i in 1:3
        good[i] || continue
        v = unit(cols[i])
        # Orthogonalize against the columns already kept; a column parallel to
        # one of them adds no direction.
        for j in 1:(i - 1)
            r[j] === nothing && continue
            d = dot3(v, r[j])
            v = (v[1] - d * r[j][1], v[2] - d * r[j][2], v[3] - d * r[j][3])
        end
        l = sqrt(dot3(v, v))
        l > 1e-12 && (r[i] = (v[1] / l, v[2] / l, v[3] / l))
    end
    kept = findall(x -> x !== nothing, r)
    if isempty(kept)
        return pos, Quaternion(0.0, 0.0, 0.0, 1.0), Vec3(n...)
    elseif length(kept) == 1
        # Any direction perpendicular to the one kept: the axis least along it.
        a = r[kept[1]]
        k = argmin(abs.(a))
        ax = ntuple(t -> t == k ? 1.0 : 0.0, 3)
        d = dot3(ax, a)
        r[mod1(kept[1] + 1, 3)] = unit((ax[1] - d * a[1], ax[2] - d * a[2], ax[3] - d * a[3]))
    end
    # The last axis completes a right-handed frame: r1 = r2 × r3, r2 = r3 × r1, r3 = r1 × r2.
    i = findfirst(x -> x === nothing, r)
    r[i] = cross3(r[mod1(i + 1, 3)], r[mod1(i + 2, 3)])
    rot = Mat4((r[1]..., 0.0, r[2]..., 0.0, r[3]..., 0.0, 0.0, 0.0, 0.0, 1.0))
    return pos, quat_from_rotation_matrix(rot), Vec3(n...)
end

function _uc_set_trs!(obj, m::Mat4, scale_values)
    pos, q, s = _uc_decompose(m)
    if scale_values !== nothing && count(<(0), scale_values) == 3
        # Keep an all-negative scale negative (USDComposer.js:316, so scale
        # tracks keep their sign) and turn the rotation by the half turn that
        # moves the decomposition's signs there: R' = R * diag(r) with
        # r = s ./ s' a half turn about the one axis where it is +1, so
        # R' * diag(s') is still the composed matrix. three.js instead keeps
        # the authored values and negates quaternion y and w, which for the
        # half turn about x its decompose returns changes nothing, leaving
        # the matrix mirrored on the other two axes.
        r = (s.x < 0 ? 1 : -1, s.y < 0 ? 1 : -1, s.z < 0 ? 1 : -1)
        if count(<(0), r) == 2
            k = findfirst(>(0), r)
            half = k == 1 ? Quaternion(1.0, 0.0, 0.0, 0.0) : k == 2 ? Quaternion(0.0, 1.0, 0.0, 0.0) : Quaternion(0.0, 0.0, 1.0, 0.0)
            q = quat_multiply(q, half)
            s = Vec3(-abs(s.x), -abs(s.y), -abs(s.z))
        end
    end
    all(isfinite, (pos.x, pos.y, pos.z, s.x, s.y, s.z, q.x, q.y, q.z, q.w)) ||
        _usd_error("the transform of $(obj.name) is not finite")
    obj.position = pos
    obj.rotation = euler_from_quaternion(q, :XYZ)
    obj.scale = s
    return obj
end

const _UC_ROTATE3 = ("rotateXYZ", "rotateXZY", "rotateYXZ", "rotateYZX", "rotateZXY", "rotateZYX")

# xformOpOrder applied in order, as three.js does; op names with a suffix
# (`xformOp:rotateZ:spin`) and the six three-axis rotations are USD ops too
# (three.js reads only the unsuffixed names, translate:pivot and rotateXYZ).
# Without xformOpOrder no op applies, as in USD (three.js applies the ops
# it finds, USDComposer.js:343).
function _uc_apply_transform!(c::_USDComposer, obj, fields::_USDObj, attrs::_USDObj)
    get_(k) = haskey(attrs, k) ? attrs[k] : fields[k]
    order = get_("xformOpOrder")
    (_usd_truthy(order) && _uc_isarr(order) && length(order) > 0) || return obj
    m = Mat4()
    scale_values = nothing
    for op in order
        op isa String || _usd_error("an xformOpOrder entry is not a token")
        inverse = startswith(op, "!invert!")
        name = inverse ? op[9:end] : op
        startswith(name, "xformOp:") || continue
        kind = split(name, ':')[2]
        v = get_(name)
        t = nothing
        if kind == "transform"
            (_uc_isarr(v) && length(v) == 16) || continue
            t = _uc_mat_from_usd(v)
        elseif kind == "translate"
            _usd_truthy(v) || continue
            x, y, z = _uc_vec3(v, name)
            t = mat4_translation(x, y, z)
        elseif kind == "scale"
            _usd_truthy(v) || continue
            if _uc_isarr(v)
                x, y, z = _uc_vec3(v, name)
            else
                v isa Real || _usd_error("$name is not a number")
                x = y = z = Float64(v)
            end
            t = _uc_scale_mat(x, y, z)
            scale_values = (x, y, z)
        elseif kind in _UC_ROTATE3
            _usd_truthy(v) || continue
            x, y, z = _uc_vec3(v, name) .* (π / 180)
            # rotateABC applies A first: three.js Euler order CBA.
            q = quat_from_euler(x, y, z; order=Symbol(reverse(kind[7:9])))
            t = quat_to_mat4(q)
        elseif kind in ("rotateX", "rotateY", "rotateZ")
            _usd_defined(v) || continue
            v isa Real || _usd_error("$name is not a number")
            a = Float64(v) * π / 180
            t = kind == "rotateX" ? mat4_rotation_x(a) : kind == "rotateY" ? mat4_rotation_y(a) : mat4_rotation_z(a)
        elseif kind == "orient"
            (_uc_isarr(v) && length(v) == 4) || continue
            t = quat_to_mat4(Quaternion(_uc_num(v, 0, name), _uc_num(v, 1, name), _uc_num(v, 2, name), _uc_num(v, 3, name)))
        else
            continue
        end
        if inverse
            t = mat4_inverse(t)
            all(iszero, t.e) && _usd_error("$op inverts a singular matrix")
        end
        m = m * t
    end
    return _uc_set_trs!(obj, m, scale_values)
end

# ---- hierarchy (_buildHierarchy, USDComposer.js:574) ----

# The child prims of a path in the order of its primChildren field, as USD
# composes them; children it does not list follow in layer order (three.js
# uses layer order alone, USDComposer.js:412, which a crate writes sorted by
# path).
function _uc_ordered_children(c::_USDComposer, path::String)
    list = get(c.children, path, Tuple{String,String}[])
    spec = c.specs[path]
    spec isa _USDObj && spec["fields"] isa _USDObj || return list
    pc = spec["fields"]["primChildren"]
    _uc_nonempty(pc) || return list
    rank = Dict{String,Int}()
    for (i, n) in enumerate(pc)
        n isa String && !haskey(rank, n) && (rank[n] = i)
    end
    return sort(list; by=e -> get(rank, e[1], typemax(Int)), alg=MergeSort)
end

function _uc_children(c::_USDComposer, parent_path::String)
    out = Tuple{String,String}[]
    seen = Set{String}()
    for e in _uc_ordered_children(c, parent_path)
        e[2] in seen || (push!(seen, e[2]); push!(out, e))
    end
    for vp in _uc_variant_paths(c, parent_path)
        for e in _uc_ordered_children(c, vp)
            e[2] in seen || (push!(seen, e[2]); push!(out, e))
        end
    end
    return out
end

const _UC_REF = r"@([^@]+)@(?:<([^>]+)>)?"

function _uc_references(spec::_USDObj)
    out = String[]
    f = spec["fields"]
    refs = f["references"]
    if _uc_nonempty(refs)
        r = refs[1]
        if r isa String
            for m in eachmatch(_UC_REF, r)
                push!(out, m.match)
            end
        elseif r isa _USDObj && _usd_truthy(r["assetPath"])
            push!(out, "@" * _usd_js_string(r["assetPath"]) * "@")
        end
    end
    if isempty(out) && _usd_truthy(f["payload"])
        p = f["payload"]
        if p isa String
            push!(out, p)
        elseif p isa _USDObj && _usd_truthy(p["assetPath"])
            push!(out, "@" * _usd_js_string(p["assetPath"]) * "@")
        end
    end
    return out
end

function _uc_resolve_file(c::_USDComposer, ref::String)
    clean = startswith(ref, "./") ? ref[3:end] : ref
    isempty(c.base_path) && return clean
    base = endswith(c.base_path, '/') ? c.base_path : c.base_path * "/"
    # LoaderUtils.resolveURL.
    isempty(clean) && return ""
    (occursin(r"\A(https?:)?//"i, clean) || occursin(r"\Adata:.*,.*\z"i, clean) || occursin(r"\Ablob:"i, clean)) &&
        return clean
    return base * clean
end

_uc_dirname(p::String) = (i = findlast('/', p); i === nothing ? "" : p[1:prevind(p, i)])

# A layer of the archive, or of the disk next to a standalone layer (USD
# resolves references there; three.js resolves them only inside a USDZ).
function _uc_asset(c::_USDComposer, path::String)
    s = c.shared
    haskey(s.assets, path) && return s.assets[path]
    if s.disk && !isempty(path) && isfile(path)
        ext = lowercase(something(match(r"\.([^./]*)\z", path), (; captures=[""])).captures[1])
        if ext in ("usd", "usda", "usdc")
            data = _usd_layer_specs(read(path), path)
            s.assets[path] = data
            push!(s.names, path)
            return data
        elseif ext in ("png", "jpg", "jpeg", "avif")
            bytes = read(path)
            s.assets[path] = bytes
            push!(s.names, path)
            return bytes
        end
    end
    return nothing
end

function _uc_resolve_reference(c::_USDComposer, ref::String, local_variants::Dict{String,String})
    m = match(_UC_REF, ref)
    m === nothing && return nothing
    file = String(m.captures[1])
    prim = m.captures[2]
    resolved = _uc_resolve_file(c, file)
    merged = merge(local_variants, c.variants)
    data = _uc_asset(c, resolved)
    data isa _USDObj || return nothing
    s = c.shared
    resolved in s.stack && _usd_error("the reference to $resolved forms a cycle ($(join(s.stack, " -> ")))")
    length(s.stack) < _USD_MAX_LAYER_DEPTH || _usd_error("references nest deeper than $_USD_MAX_LAYER_DEPTH layers")
    s.composed += 1
    s.composed <= _USD_MAX_LAYERS || _usd_error("the layers reference more than $_USD_MAX_LAYERS layers")
    push!(s.stack, resolved)
    sub = _USDComposer(data, s, merged, _uc_dirname(resolved))
    group = _uc_compose(sub)[1]
    pop!(s.stack)
    if prim !== nothing && !isempty(prim)
        name = String(last(split(prim, '/')))
        for child in group.children
            if child.name == name
                remove!(group, child)
                wrapper = Group(name="")
                add!(wrapper, child)
                return wrapper
            end
        end
    end
    return group
end

_uc_is_mesh(o) = o isa Mesh || o isa SkinnedMesh

function _uc_find_single_mesh(group)
    for child in group.children
        if _uc_is_mesh(child)
            remove!(group, child)
            return child
        end
    end
    if length(group.children) == 1
        child = group.children[1]
        if length(child.children) == 1
            g = child.children[1]
            p, r, s = child.position, child.rotation, child.scale
            identity = p.x == 0 && p.y == 0 && p.z == 0 && r.x == 0 && r.y == 0 && r.z == 0 &&
                       s.x == 1 && s.y == 1 && s.z == 1
            if _uc_is_mesh(g) && identity
                remove!(child, g)
                return g
            end
        end
    end
    return nothing
end

function _uc_local_variants(fields::_USDObj)
    out = Dict{String,String}()
    vs = fields["variantSelection"]
    if vs isa _USDObj
        for k in _usd_keys(vs)
            v = vs[k]
            v isa String && (out[k] = v)
        end
    end
    return out
end

function _uc_hierarchy!(c::_USDComposer, parent, parent_path::String, depth::Int)
    depth <= _USD_MAX_PRIM_DEPTH || _usd_error("prims nest deeper than $_USD_MAX_PRIM_DEPTH levels")
    for (name, path) in _uc_children(c, parent_path)
        c.shared.prims += 1
        c.shared.prims <= _USD_MAX_PRIMS || _usd_error("the layers compose more than $_USD_MAX_PRIMS prims")
        spec = c.specs[path]
        (spec isa _USDObj && spec["specType"] == _USD_SPEC_PRIM) || continue
        fields = spec["fields"]
        t = fields["typeName"]
        tname = t isa String ? t : ""
        refs = _uc_references(spec)
        if !isempty(refs)
            local_variants = _uc_local_variants(fields)
            groups = Any[]
            for r in refs
                g = _uc_resolve_reference(c, r, local_variants)
                g === nothing || push!(groups, g)
            end
            if !isempty(groups)
                attrs = _uc_attributes(c, path)
                if length(groups) == 1
                    single = _uc_find_single_mesh(groups[1])
                    if single !== nothing && (tname == "Xform" || isempty(tname))
                        single.name = name
                        _uc_apply_transform!(c, single, fields, attrs)
                        _uc_apply_material_binding!(c, single, path)
                        add!(parent, single)
                        _uc_hierarchy!(c, single, path, depth + 1)
                        continue
                    end
                end
                obj = Object3D(name=name)
                _uc_apply_transform!(c, obj, fields, attrs)
                for g in groups
                    while !isempty(g.children)
                        add!(obj, g.children[1])
                    end
                end
                add!(parent, obj)
                _uc_hierarchy!(c, obj, path, depth + 1)
                continue
            end
        end
        if tname == "SkelRoot"
            obj = Object3D(name=name)
            _uc_user!(c, obj)["isSkelRoot"] = true
            _uc_apply_transform!(c, obj, fields, _uc_attributes(c, path))
            add!(parent, obj)
            _uc_hierarchy!(c, obj, path, depth + 1)
        elseif tname == "Skeleton"
            skel = _uc_build_skeleton(c, path)
            skel === nothing || _uc_set_skeleton!(c, path, skel)
            _uc_hierarchy!(c, parent, path, depth + 1)
        elseif tname == "SkelAnimation"
        elseif tname == "Mesh"
            obj = _uc_build_mesh(c, path, spec)
            add!(parent, obj)
            _uc_hierarchy!(c, obj, path, depth + 1)
        elseif tname == "Camera"
            obj = _uc_build_camera(c, path)
            obj.name = name
            _uc_apply_transform!(c, obj, fields, _uc_attributes(c, path))
            add!(parent, obj)
            _uc_hierarchy!(c, obj, path, depth + 1)
        elseif tname in ("DistantLight", "SphereLight", "RectLight", "DiskLight")
            obj = _uc_build_light(c, path, tname)
            obj.name = name
            _uc_apply_transform!(c, obj, fields, _uc_attributes(c, path))
            add!(parent, obj)
            _uc_hierarchy!(c, obj, path, depth + 1)
        elseif tname in ("Cube", "Sphere", "Cylinder", "Cone", "Capsule")
            obj = _uc_build_primitive(c, path, spec, tname)
            add!(parent, obj)
            _uc_hierarchy!(c, obj, path, depth + 1)
        elseif tname in ("Material", "Shader", "GeomSubset")
        else
            obj = Object3D(name=name)
            _uc_apply_transform!(c, obj, fields, _uc_attributes(c, path))
            add!(parent, obj)
            _uc_hierarchy!(c, obj, path, depth + 1)
        end
    end
    return parent
end

function _uc_set_skeleton!(c::_USDComposer, path::String, skel)
    i = findfirst(p -> p.first == path, c.skeletons)
    i === nothing ? push!(c.skeletons, path => skel) : (c.skeletons[i] = path => skel)
end

# compose (USDComposer.js:99): (group, animations, skeleton).
function _uc_compose(c::_USDComposer)
    group = Group(name="")
    _uc_hierarchy!(c, group, "/", 0)
    _uc_bind_skeletons!(c)
    skeleton = length(c.skeletons) == 1 ? c.skeletons[1].second.skeleton : nothing
    animations = _uc_build_animations(c, group, skeleton)
    root = c.specs["/"]
    rf = root isa _USDObj ? root["fields"] : _USDObj()
    mpu = rf["metersPerUnit"]
    if _usd_defined(mpu) && mpu != 1
        (mpu isa Float64 && isfinite(mpu)) || _usd_error("metersPerUnit is not a finite number")
        group.scale = Vec3(mpu, mpu, mpu)
    end
    rf["upAxis"] == "Z" && (group.rotation = Euler(-π / 2, 0.0, 0.0))
    return group, animations, skeleton
end

# ---- geometry (USDComposer.js:1731-2840) ----

function _uc_hole_map(holes)
    parent_to_holes = Dict{Int,Vector{Int}}()
    hole_faces = Set{Int}()
    _uc_nonempty(holes) || return parent_to_holes, hole_faces
    length(holes) % 2 == 0 || _usd_error("primvars:arnold:polygon_holes has an odd length")
    for i in 0:2:(length(holes) - 1)
        h = _uc_index(holes, i, "polygon_holes")
        p = _uc_index(holes, i + 1, "polygon_holes")
        push!(hole_faces, h)
        push!(get!(parent_to_holes, p, Int[]), h)
    end
    return parent_to_holes, hole_faces
end

function _uc_project(points, idx::Vector{Int}, outer::Vector{Int})
    pt(i) = Vec3(_uc_num(points, 3i, "points"), _uc_num(points, 3i + 1, "points"), _uc_num(points, 3i + 2, "points"))
    nx = ny = nz = 0.0
    n = length(outer)
    for k in 1:n
        a = pt(outer[k])
        b = pt(outer[mod1(k + 1, n)])
        nx += (a.y - b.y) * (a.z + b.z)
        ny += (a.z - b.z) * (a.x + b.x)
        nz += (a.x - b.x) * (a.y + b.y)
    end
    len = sqrt(nx^2 + ny^2 + nz^2)
    nrm = len > 0 ? Vec3(nx / len, ny / len, nz / len) : Vec3(nx, ny, nz)
    tangent = abs(nrm.y) > 0.9 ? Vec3(1.0, 0.0, 0.0) : Vec3(0.0, 1.0, 0.0)
    bit = cross(nrm, tangent)
    bl = sqrt(bit.x^2 + bit.y^2 + bit.z^2)
    bit = bl > 0 ? bit / bl : bit
    tan = cross(bit, nrm)
    tl = sqrt(tan.x^2 + tan.y^2 + tan.z^2)
    tan = tl > 0 ? tan / tl : tan
    return [Vec2(dot(pt(i), tan), dot(pt(i), bit)) for i in idx]
end

# _triangulateIndicesWithPattern (USDComposer.js:2374): triangle corners as
# point indices, face-vertex indices and face numbers (all 0-based).
function _uc_triangulate(indices, counts, points, holes)
    parent_to_holes, hole_faces = holes
    nf = length(counts)
    offsets = zeros(Int, nf)
    acc = 0
    for i in 1:nf
        offsets[i] = acc
        acc += _uc_index(counts, i - 1, "faceVertexCounts")
    end
    acc <= _uc_len(indices) || _usd_error("faceVertexCounts need $acc indices, faceVertexIndices has $(max(_uc_len(indices), 0))")
    tri = Int[]
    pattern = Int[]
    face = Int[]
    vi(k) = _uc_index(indices, k, "faceVertexIndices")
    for i in 0:(nf - 1)
        n = _uc_index(counts, i, "faceVertexCounts")
        off = offsets[i + 1]
        i in hole_faces && continue
        hs = get(parent_to_holes, i, Int[])
        if !isempty(hs) && _uc_nonempty(points)
            fv = Dict{Int,Int}()
            outer = Int[]
            for j in 0:(n - 1)
                v = vi(off + j)
                push!(outer, v)
                fv[v] = off + j
            end
            all_idx = copy(outer)
            contours = Vector{Vector{Int}}()
            for h in hs
                h < nf || _usd_error("polygon_holes names face $h of $nf")
                hc = Int[]
                for j in 0:(_uc_index(counts, h, "faceVertexCounts") - 1)
                    v = vi(offsets[h + 1] + j)
                    push!(hc, v)
                    fv[v] = offsets[h + 1] + j
                end
                push!(contours, hc)
                append!(all_idx, hc)
            end
            outer2 = _uc_project(points, outer, outer)
            holes2 = [_uc_project(points, hc, outer) for hc in contours]
            for t in shape_utils_triangulate_shape(outer2, holes2)
                for k in t
                    v = all_idx[k]
                    push!(tri, v)
                    push!(pattern, fv[v])
                    push!(face, i)
                end
            end
        elseif n == 3
            append!(tri, (vi(off), vi(off + 1), vi(off + 2)))
            append!(pattern, (off, off + 1, off + 2))
            append!(face, (i, i, i))
        elseif n == 4
            append!(tri, (vi(off), vi(off + 1), vi(off + 2), vi(off), vi(off + 2), vi(off + 3)))
            append!(pattern, (off, off + 1, off + 2, off, off + 2, off + 3))
            append!(face, (i, i, i, i, i, i))
        elseif n > 4
            if _uc_nonempty(points)
                fi = [vi(off + j) for j in 0:(n - 1)]
                first_at = Dict{Int,Int}()
                for (j, v) in enumerate(fi)
                    haskey(first_at, v) || (first_at[v] = j - 1)
                end
                for t in shape_utils_triangulate_shape(_uc_project(points, fi, fi))
                    for k in t
                        push!(tri, fi[k])
                        push!(pattern, off + first_at[fi[k]])
                        push!(face, i)
                    end
                end
            else
                for j in 1:(n - 2)
                    append!(tri, (vi(off), vi(off + j), vi(off + j + 1)))
                    append!(pattern, (off, off + j, off + j + 1))
                    append!(face, (i, i, i))
                end
            end
        end
    end
    return tri, pattern, face, acc
end

# _computeVertexNormals (USDComposer.js:2794), accumulated in float32.
function _uc_vertex_normals(points, tri::Vector{Int})
    np = length(points) ÷ 3
    n = zeros(Float32, 3np)
    p(i, k) = _uc_num(points, 3i + k, "points")
    for t in 1:3:length(tri)
        a, b, cc = tri[t], tri[t + 1], tri[t + 2]
        (a < np && b < np && cc < np) || _usd_error("a face index is outside the points")
        e1 = (p(b, 0) - p(a, 0), p(b, 1) - p(a, 1), p(b, 2) - p(a, 2))
        e2 = (p(cc, 0) - p(a, 0), p(cc, 1) - p(a, 1), p(cc, 2) - p(a, 2))
        nx = e1[2] * e2[3] - e1[3] * e2[2]
        ny = e1[3] * e2[1] - e1[1] * e2[3]
        nz = e1[1] * e2[2] - e1[2] * e2[1]
        for v in (a, b, cc)
            n[3v + 1] += Float32(nx)
            n[3v + 2] += Float32(ny)
            n[3v + 3] += Float32(nz)
        end
    end
    for i in 0:(np - 1)
        x, y, z = Float64(n[3i + 1]), Float64(n[3i + 2]), Float64(n[3i + 3])
        len = sqrt(x * x + y * y + z * z)
        if len > 0
            n[3i + 1] = Float32(x / len)
            n[3i + 2] = Float32(y / len)
            n[3i + 3] = Float32(z / len)
        end
    end
    return n
end

# Gather `size`-wide items of a primvar at the given 0-based item indices.
function _uc_gather(data, src::AbstractVector{Int}, size::Int, what::AbstractString)
    n = _uc_len(data)
    # Every item is checked before the output is allocated, so a declared
    # item size (elementSize) larger than the data allocates nothing.
    size >= 1 || _usd_error("$what: the item size $size is not positive")
    items = n ÷ size                      # (s + 1) * size <= n without overflow
    for s in src
        (0 <= s < items) || _usd_error("$what: item $s is outside its $items items")
    end
    out = Vector{Float64}(undef, length(src) * size)
    for (k, s) in enumerate(src)
        for j in 1:size
            x = _uc_f32(_uc_num(data, s * size + j - 1, what))
            isfinite(x) || _usd_error("$what: item $s is not finite as a float")
            out[(k - 1) * size + j] = x
        end
    end
    return out
end

# The item each triangle corner reads from a primvar, in the order
# USDComposer.js:1770 and 1820 test the cases; a primvar with one item per
# face (uniform) or a single item (constant), where three.js copies the
# array unexpanded, follows USD's interpolation.
function _uc_primvar_items(data, size::Int, idx_raw, tri, pattern, face, npoints, nfv, nfaces,
                           has_tri::Bool, what::AbstractString; prefer_face_varying::Bool=false)
    n = _uc_len(data) ÷ size
    if _uc_nonempty(idx_raw) && has_tri
        # three.js reads an index array per face-vertex (USDComposer.js:1770);
        # one with an index per point, per face or a single index is the
        # vertex, uniform or constant primvar USD makes it (Reality Composer
        # Pro writes constant `primvars:st` this way).
        ni = _uc_len(idx_raw)
        at = ni == nfv ? pattern : ni == npoints ? tri : (ni == nfaces && nfaces > 0) ? face :
             ni == 1 ? zeros(Int, length(pattern)) :
             _usd_error("$what:indices has $ni items for $npoints points, $nfv face-vertices and $nfaces faces")
        return [_uc_index(idx_raw, p, what * ":indices") for p in at]
    end
    vertex = n == npoints && !isempty(tri)
    fvar = has_tri && n == nfv
    prefer_face_varying && fvar && return copy(pattern)
    vertex && return copy(tri)
    fvar && return copy(pattern)
    n == nfaces && nfaces > 0 && return copy(face)
    n == 1 && return zeros(Int, length(tri))
    _usd_error("$what has $n items for $npoints points, $nfv face-vertices and $nfaces faces")
end

function _uc_uv_primvar(attrs::_USDObj)
    for key in _usd_keys(attrs)
        startswith(key, "primvars:") || continue
        (endswith(key, ":typeName") || endswith(key, ":elementSize") || endswith(key, ":indices")) && continue
        occursin("skel:", key) && continue
        tn = attrs[key * ":typeName"]
        if tn isa String && occursin("texCoord", tn)
            return attrs[key], attrs[key * ":indices"]
        end
    end
    uvs = _usd_truthy(attrs["primvars:st"]) ? attrs["primvars:st"] : attrs["primvars:UVMap"]
    return uvs, attrs["primvars:st:indices"]
end

# Four influences per vertex (_selectTopWeights, USDComposer.js:2209); the
# indices are 1-based for SkinnedMesh.
function _uc_top_weights(idx::Vector{Float64}, w::Vector{Float64}, es::Int, nv::Int)
    si = Vector{NTuple{4,Int}}(undef, nv)
    sw = Vector{NTuple{4,Float64}}(undef, nv)
    joint(x) = (isinteger(x) && 0 <= x <= 65535) ? Int(x) : _usd_error("a joint index $x is not a 16-bit index")
    for i in 0:(nv - 1)
        b = i * es
        if es <= 4
            si[i + 1] = ntuple(j -> j <= es ? joint(idx[b + j]) : 0, 4)
            sw[i + 1] = ntuple(j -> j <= es ? Float64(Float32(w[b + j])) : 0.0, 4)
        else
            order = collect(0:(es - 1))
            for k in 0:3
                mi = k
                mw = w[b + order[k + 1] + 1]
                for j in (k + 1):(es - 1)
                    x = w[b + order[j + 1] + 1]
                    x > mw && (mw = x; mi = j)
                end
                mi != k && ((order[k + 1], order[mi + 1]) = (order[mi + 1], order[k + 1]))
            end
            total = sum(w[b + order[j] + 1] for j in 1:4)
            if total > 0
                si[i + 1] = ntuple(j -> joint(idx[b + order[j] + 1]), 4)
                sw[i + 1] = ntuple(j -> Float64(Float32(w[b + order[j] + 1] / total)), 4)
            else
                si[i + 1] = (0, 0, 0, 0)
                sw[i + 1] = (0.0, 0.0, 0.0, 0.0)
            end
        end
    end
    # SkinnedMesh needs weights summing to one; three.js keeps up to four
    # weights as authored, so they are scaled as SkinnedMesh.normalizeSkinWeights
    # does (by the sum of magnitudes; a vertex with no weight binds fully to
    # its first influence), the convention of the other loaders here.
    for i in 1:nv
        w4 = sw[i]
        total = abs(w4[1]) + abs(w4[2]) + abs(w4[3]) + abs(w4[4])
        scale = 1 / total
        sw[i] = scale != Inf ? w4 .* scale : (1.0, 0.0, 0.0, 0.0)
    end
    return [(a + 1, b + 1, c + 1, d + 1) for (a, b, c, d) in si], sw
end

function _uc_element_size(attrs::_USDObj)
    es = attrs["primvars:skel:jointIndices:elementSize"]
    _usd_truthy(es) || return 4
    (es isa Real && isinteger(es) && es >= 1) || _usd_error("primvars:skel:jointIndices elementSize $es is not a positive integer")
    return Int(es)
end

# Mesh geometry: (BufferGeometry, skin indices, skin weights, unassigned
# faces exist); triangles reordered by subset when `subsets` is non-empty
# (_buildGeometry USDComposer.js:1731, _buildGeometryWithSubsets 1916).
function _uc_geometry(c::_USDComposer, attrs::_USDObj, subsets::Vector{Any}, skinning::Bool)
    points = attrs["points"]
    empty_result = (BufferGeometry(), NTuple{4,Int}[], NTuple{4,Float64}[], false)
    _uc_nonempty(points) || return empty_result
    length(points) % 3 == 0 || _usd_error("points has $(length(points)) numbers, not a multiple of 3")
    npoints = length(points) ÷ 3
    indices = attrs["faceVertexIndices"]
    counts = attrs["faceVertexCounts"]
    _uc_nonempty(counts) || _usd_error("a Mesh with points has no faceVertexCounts")
    _uc_isarr(indices) || _usd_error("a Mesh with points has no faceVertexIndices")
    holes = _uc_hole_map(attrs["primvars:arnold:polygon_holes"])
    tri, pattern, face, nfv = _uc_triangulate(indices, counts, points, holes)
    nfaces = length(counts)
    for v in tri
        v < npoints || _usd_error("faceVertexIndices names point $v of $npoints")
    end
    order = collect(1:(length(tri) ÷ 3))
    groups = NTuple{3,Int}[]
    unassigned = false
    if !isempty(subsets)
        # Triangles per face, holes counted with their parent face.
        parent_to_holes, hole_faces = holes
        tri_offset = zeros(Int, nfaces)
        ntri = 0
        for i in 0:(nfaces - 1)
            tri_offset[i + 1] = ntri
            i in hole_faces && continue
            n = _uc_index(counts, i, "faceVertexCounts")
            hs = get(parent_to_holes, i, Int[])
            if !isempty(hs)
                ntri += n + sum(h -> _uc_index(counts, h, "faceVertexCounts"), hs) - 2
            elseif n >= 3
                ntri += n - 2
            end
        end
        ntri == length(tri) ÷ 3 || _usd_error("the faces do not triangulate into $ntri triangles")
        owner = fill(-1, ntri)
        for (si, s) in enumerate(subsets)
            for k in 0:(length(s.indices) - 1)
                f = _uc_index(s.indices, k, "GeomSubset indices")
                f >= nfaces && continue
                start = tri_offset[f + 1]
                for t in 0:(_uc_index(counts, f, "faceVertexCounts") - 3)
                    start + t < ntri && (owner[start + t + 1] = si - 1)
                end
            end
        end
        order = sortperm(owner; alg=MergeSort)
        # Faces in no subset keep the mesh's material, as in USD (three.js
        # sorts them first and draws them in no group).
        unassigned = any(==(-1), owner)
        cur = owner[order[1]]
        start = 0
        for i in 0:length(order)
            o = i < length(order) ? owner[order[i + 1]] : typemin(Int)
            if o != cur
                push!(groups, (start + 1, i - start, cur >= 0 ? cur : length(subsets)))
                cur = o
                start = i
            end
        end
    end
    corners = Vector{Int}(undef, 3 * length(order))
    for (k, t) in enumerate(order)
        corners[3k - 2], corners[3k - 1], corners[3k] = 3t - 2, 3t - 1, 3t
    end
    ctri = tri[corners]
    cpat = pattern[corners]
    cface = face[corners]
    positions = _uc_gather(points, ctri, 3, "points")
    with_subsets = !isempty(subsets)
    normals = _usd_truthy(attrs["normals"]) ? attrs["normals"] : attrs["primvars:normals"]
    nidx = _usd_truthy(attrs["normals:indices"]) ? attrs["normals:indices"] : attrs["primvars:normals:indices"]
    normal_data = if _uc_nonempty(normals)
        src = _uc_primvar_items(normals, 3, nidx, ctri, cpat, cface, npoints, nfv, nfaces, true, "normals";
                                prefer_face_varying=with_subsets)
        _uc_gather(normals, src, 3, "normals")
    else
        vn = _uc_vertex_normals(points, tri)
        _uc_gather(vn, ctri, 3, "normals")
    end
    uvs, uv_idx = _uc_uv_primvar(attrs)
    uv_data = Float64[]
    if _uc_nonempty(uvs)
        src = _uc_primvar_items(uvs, 2, uv_idx, ctri, cpat, cface, npoints, nfv, nfaces, true, "texture coordinates";
                                prefer_face_varying=with_subsets)
        uv_data = _uc_gather(uvs, src, 2, "texture coordinates")
    end
    attributes = Dict{Symbol,BufferAttribute}()
    uvs2 = attrs["primvars:st1"]
    if _uc_nonempty(uvs2)
        src = _uc_primvar_items(uvs2, 2, attrs["primvars:st1:indices"], ctri, cpat, cface, npoints, nfv, nfaces,
                                true, "primvars:st1"; prefer_face_varying=with_subsets)
        attributes[:uv2] = BufferAttribute(_uc_gather(uvs2, src, 2, "primvars:st1"), 2)
    end
    nv = length(ctri)
    skin_i = NTuple{4,Int}[]
    skin_w = NTuple{4,Float64}[]
    if skinning
        ji = attrs["primvars:skel:jointIndices"]
        jw = attrs["primvars:skel:jointWeights"]
        es = _uc_element_size(attrs)
        idx = _uc_gather(ji, ctri, es, "primvars:skel:jointIndices")
        w = _uc_gather(jw, ctri, es, "primvars:skel:jointWeights")
        idx = [Float64(Int32(x)) for x in idx]   # read through an integer array
        skin_i, skin_w = _uc_top_weights(idx, w, es, nv)
    end
    geo = BufferGeometry(positions, normal_data, uv_data, collect(1:nv), nv, nv ÷ 3, attributes, groups)
    return geo, skin_i, skin_w, unassigned
end

# ---- materials (USDComposer.js:2844-3301) ----

# A color3f value as the linear working colour. USD colour attributes are
# linear Rec.709 unless they name another colour space (OpenUSD colour user
# guide, the default `lin_rec709_scene`; UsdPreviewSurface's sourceColorSpace
# applies to texture files only), and three.js's own USDZExporter writes the
# linear `color.r` (USDZExporter.js:1159). three.js's loader instead reads
# UsdPreviewSurface and displayColor colours as sRGB (USDComposer.js:1333,
# 3110, 3123, 3138, 3152, 3231, 3244, 3325, 3338, 3385), which is the one
# deviation from it here.
_uc_color(v) = Color3(_uc_num(v, 0, "color"), _uc_num(v, 1, "color"), _uc_num(v, 2, "color"))

function _uc_binding_spec(c::_USDComposer, prim::String)
    haskey(c.binding_cache, prim) && return c.binding_cache[prim]
    spec = c.specs[prim * ".material:binding"]
    best = spec isa _USDObj ? spec : nothing
    for (anc, rel) in _uc_variant_ancestors(c, prim)
        for vp in _uc_variant_paths(c, anc)
            o = c.specs[isempty(rel) ? vp * ".material:binding" : vp * "/" * rel * ".material:binding"]
            o isa _USDObj && _uc_nonempty(o["fields"]["targetPaths"]) && (best = o)
        end
    end
    c.binding_cache[prim] = best
    return best
end

# The binding that applies to a prim: its own, unless an ancestor's binding
# is strongerThanDescendants (_getMaterialBindingTarget, USDComposer.js:2950),
# found from the parent's so each prim is resolved once.
function _uc_binding_resolved(c::_USDComposer, prim::String)
    haskey(c.target_cache, prim) && return c.target_cache[prim]
    slash = findlast('/', prim)
    parent = (slash === nothing || slash <= 1) ? nothing : _uc_binding_resolved(c, prim[1:prevind(prim, slash)])
    b = (isempty(prim) || prim == "/") ? nothing : _uc_binding_spec(c, prim)
    resolved = parent
    if b !== nothing && _uc_nonempty(b["fields"]["targetPaths"]) &&
       (parent === nothing || parent["fields"]["bindMaterialAs"] != "strongerThanDescendants")
        resolved = b
    end
    c.target_cache[prim] = resolved
    return resolved
end

function _uc_binding_target(c::_USDComposer, prim::String)
    resolved = _uc_binding_resolved(c, replace(prim, r"/+\z" => ""))
    resolved === nothing && return nothing
    t = resolved["fields"]["targetPaths"][1]
    return t isa String && !isempty(t) ? t : nothing
end

function _uc_material_path(c::_USDComposer, mesh_path::String, fields::_USDObj)
    mb = fields["material:binding"]
    p = _usd_truthy(mb) ? (_uc_isarr(mb) ? mb[1] : mb) : nothing
    p isa String && !isempty(p) && return p
    return _uc_binding_target(c, mesh_path)
end

function _uc_material(c::_USDComposer, mesh_path::String, fields::_USDObj)
    p = _uc_material_path(c, mesh_path, fields)
    if p === nothing
        # Bindings on descendants, in layer order (USDComposer.js:2888).
        prefix = mesh_path * "/"
        lo = searchsortedfirst(c.bindings, (prefix, 0))
        found = Tuple{Int,String}[]
        for k in lo:length(c.bindings)
            path, ord = c.bindings[k]
            startswith(path, prefix) || break
            tp = c.specs[path]["fields"]["targetPaths"]
            _uc_nonempty(tp) && tp[1] isa String && push!(found, (ord, tp[1]))
        end
        sort!(found)
        isempty(found) || (p = _uc_pick_material(c, String[f[2] for f in found]))
    end
    if p === nothing
        parts = split(mesh_path, '/')
        root = "/" * (length(parts) > 1 ? parts[2] : "")
        for mp in get(c.materials_by_root, root, String[])
            if startswith(mp, root * "/Looks/") || startswith(mp, root * "/Materials/")
                p = mp
                break
            end
        end
    end
    return _uc_material_for(c, p)
end

function _uc_pick_material(c::_USDComposer, paths::Vector{String})
    for mp in paths
        for sp in get(c.shaders, mp, String[])
            a = _uc_attributes(c, sp)
            a["info:id"] == "UsdUVTexture" && _usd_truthy(a["inputs:file"]) && return mp
        end
    end
    return paths[1]
end

# The MeshPhysicalMaterial keywords for a material path (or the defaults).
function _uc_material_for(c::_USDComposer, path)
    m = Dict{Symbol,Any}()
    path isa String || return m
    spec = c.specs[path]
    spec isa _USDObj || return m
    for sp in get(c.shaders, path, String[])
        s = c.specs[sp]
        s isa _USDObj || continue
        id = _uc_attributes(c, sp)["info:id"]
        _usd_truthy(id) || (id = s["fields"]["info:id"])
        if id == "UsdPreviewSurface" || id == "ND_UsdPreviewSurface_surfaceshader"
            _uc_preview_surface!(c, m, sp)
        elseif id == "arnold:openpbr_surface"
            _uc_warn!(c, "the OpenPBR surface $sp is not read (Diff3D reads UsdPreviewSurface only)")
        end
    end
    return m
end

function _uc_real(v, what::AbstractString)
    (v isa Real && !(v isa Bool) && isfinite(v)) || _usd_error("$what is not a finite number")
    return Float64(v)
end

function _uc_preview_surface!(c::_USDComposer, m::Dict{Symbol,Any}, sp::String)
    fields = _uc_attributes(c, sp)
    function apply(attr, prop, colorspace, callback)
        spec = c.specs[sp * "." * attr]
        if spec isa _USDObj && _uc_nonempty(spec["fields"]["connectionPaths"])
            cp = spec["fields"]["connectionPaths"][1]
            tex = cp isa String ? _uc_texture_from_connection(c, cp, prop) : nothing
            if tex !== nothing
                tex.colorspace = colorspace
                m[prop] = tex
                return true
            end
        end
        v = fields[attr]
        (_usd_defined(v) && callback !== nothing) && callback(v)
        return false
    end
    color3(v) = _uc_isarr(v) && length(v) >= 3
    scale_of(tex) = get(get(c.shared.user_data, tex, Dict{String,Any}()), "scale", nothing)
    apply("inputs:diffuseColor", :map, :srgb, v -> color3(v) && (m[:color] = _uc_color(v)))
    if haskey(m, :map)
        s = scale_of(m[:map])
        (s !== nothing && color3(s)) && (m[:color] = _uc_color(s))
    end
    apply("inputs:emissiveColor", :emissive_map, :srgb, v -> color3(v) && (m[:emissive] = _uc_color(v)))
    if haskey(m, :emissive_map)
        s = scale_of(m[:emissive_map])
        if s !== nothing
            color3(s) && (m[:emissive] = _uc_color(s))
        else
            m[:emissive] = Color3(1.0, 1.0, 1.0)
        end
    end
    apply("inputs:normal", :normal_map, :linear, nothing)
    if haskey(m, :normal_map)
        s = scale_of(m[:normal_map])
        if s !== nothing
            # Diff3D's normal scale is one number (three.js: Vector2(s[0], s[1])).
            m[:normal_scale] = _uc_num(s, 0, "normal map scale")
            _uc_num(s, 1, "normal map scale") == m[:normal_scale] ||
                _uc_warn!(c, "$sp: the normal map scale y differs from x; Diff3D uses x for both")
        end
    end
    apply("inputs:roughness", :roughness_map, :linear, v -> (m[:roughness] = _uc_real(v, "$sp inputs:roughness"))) &&
        (m[:roughness] = 1.0)
    apply("inputs:metallic", :metalness_map, :linear, v -> (m[:metalness] = _uc_real(v, "$sp inputs:metallic"))) &&
        (m[:metalness] = 1.0)
    apply("inputs:occlusion", :ao_map, :linear, nothing)
    ior = fields["inputs:ior"]
    # three.js clamps ior to [1, 2.333] (MeshPhysicalMaterial.js).
    _usd_defined(ior) && (m[:ior] = clamp(_uc_real(ior, "$sp inputs:ior"), 1.0, 2.333))
    apply("inputs:specularColor", :specular_color_map, :srgb, v -> color3(v) && (m[:specular_color] = _uc_color(v)))
    if haskey(m, :specular_color_map)
        s = scale_of(m[:specular_color_map])
        (s !== nothing && color3(s)) && (m[:specular_color] = _uc_color(s))
    end
    cc = fields["inputs:clearcoat"]
    _usd_defined(cc) && (m[:clearcoat] = _uc_real(cc, "$sp inputs:clearcoat"))
    ccr = fields["inputs:clearcoatRoughness"]
    _usd_defined(ccr) && (m[:clearcoat_roughness] = _uc_real(ccr, "$sp inputs:clearcoatRoughness"))
    th = fields["inputs:opacityThreshold"]
    threshold = _usd_defined(th) ? _uc_real(th, "$sp inputs:opacityThreshold") : 0.0
    os = c.specs[sp * ".inputs:opacity"]
    if os isa _USDObj && _uc_nonempty(os["fields"]["connectionPaths"])
        if threshold > 0
            m[:alpha_test] = threshold
            m[:transparent] = false
        else
            m[:transparent] = true
        end
    else
        o = fields["inputs:opacity"]
        opacity = _usd_defined(o) ? _uc_real(o, "$sp inputs:opacity") : 1.0
        if opacity < 1
            m[:transparent] = true
            m[:opacity] = opacity
        end
    end
    return m
end

function _uc_apply_material_binding!(c::_USDComposer, mesh, prim::String)
    p = _uc_binding_target(c, prim)
    p === nothing && return
    p = replace(p, r"\A<|>\z" => "")
    mesh.material = MeshPhysicalMaterial(; _uc_material_for(c, p)...)
end

# ---- textures (USDComposer.js:3702-3973) ----

function _uc_texture_from_connection(c::_USDComposer, conn::String, slot::Symbol)
    sp = String(split(conn, '.')[1])
    spec = c.specs[sp]
    spec isa _USDObj || return nothing
    attrs = _uc_attributes(c, sp)
    id = _usd_truthy(attrs["info:id"]) ? attrs["info:id"] : spec["fields"]["info:id"]
    id == "UsdUVTexture" || return nothing
    file = attrs["inputs:file"]
    _usd_truthy(file) || return nothing
    file isa String || _usd_error("$sp inputs:file is not an asset path")
    transform = nothing
    channel = 0
    st = c.specs[sp * ".inputs:st"]
    if st isa _USDObj && _uc_nonempty(st["fields"]["connectionPaths"])
        stp = String(split(replace(_usd_js_string(st["fields"]["connectionPaths"][1]), r"[<>]" => ""), '.')[1])
        sts = c.specs[stp]
        if sts isa _USDObj
            sta = _uc_attributes(c, stp)
            sid = _usd_truthy(sta["info:id"]) ? sta["info:id"] : sts["fields"]["info:id"]
            if sid == "UsdTransform2d"
                transform = sta
                ins = c.specs[stp * ".inputs:in"]
                if ins isa _USDObj && _uc_nonempty(ins["fields"]["connectionPaths"])
                    pr = String(split(replace(_usd_js_string(ins["fields"]["connectionPaths"][1]), r"[<>]" => ""), '.')[1])
                    vn = _uc_attributes(c, pr)["inputs:varname"]
                    channel = vn == "st1" ? 1 : vn == "st2" ? 2 : 0
                end
            elseif sid == "UsdPrimvarReader_float2"
                vn = sta["inputs:varname"]
                channel = vn == "st1" ? 1 : vn == "st2" ? 2 : 0
            end
        end
    end
    scale = attrs["inputs:scale"]
    bias = attrs["inputs:bias"]
    key = file
    _usd_truthy(scale) && (key *= ":s" * _usd_js_string(scale))
    _usd_truthy(bias) && (key *= ":b" * _usd_js_string(bias))
    haskey(c.texture_cache, key) && return c.texture_cache[key]
    tex = _uc_load_texture(c, file, attrs, transform, slot)
    if tex !== nothing
        u = _uc_user!(c, tex)
        _usd_truthy(scale) && (u["scale"] = scale)
        _usd_truthy(bias) && (u["bias"] = bias)
        if channel == 1
            tex.tex_coord = 1
        elseif channel == 2
            _uc_warn!(c, "texture $file reads primvar st2; Diff3D has two UV sets and reads uv")
        end
        c.texture_cache[key] = tex
    end
    return tex
end

_uc_wrap(v) = v == "mirror" ? :mirror : v == "clamp" ? :clamp : :repeat

function _uc_load_texture(c::_USDComposer, file::String, tattrs, xattrs, slot::Symbol)
    clean = file
    startswith(clean, "@") && (clean = clean[2:end])
    endswith(clean, "@") && (clean = clean[1:prevind(clean, ncodeunits(clean))])
    resolved = _uc_resolve_file(c, clean)
    assets = c.shared.assets
    haskey(assets, resolved) && return _uc_texture_from_data(c, assets[resolved], resolved, tattrs, xattrs)
    haskey(assets, clean) && return _uc_texture_from_data(c, assets[clean], clean, tattrs, xattrs)
    base = String(last(split(clean, '/')))
    for k in c.shared.names
        endswith(k, base) && return _uc_texture_from_data(c, assets[k], k, tattrs, xattrs)
    end
    # A standalone layer's textures are files next to it (three.js fetches
    # the resolved URL, USDComposer.js:3866).
    data = _uc_asset(c, resolved)
    data === nothing || return _uc_texture_from_data(c, data, resolved, tattrs, xattrs)
    missing = c.shared.missing
    missing === nothing && _usd_error("texture \"$clean\" was not found at $resolved")
    _uc_warn!(c, "texture not found: $clean")
    _record_missing_texture!(missing, slot, clean, resolved)
    return nothing
end

function _uc_texture_from_data(c::_USDComposer, data, name::String, tattrs, xattrs)
    data isa Vector{UInt8} || return nothing
    image = try
        _decode_image_bytes(data, name)
    catch err
        err isa InterruptException && rethrow()
        _uc_warn!(c, "texture $name could not be decoded: " * sprint(showerror, err))
        return nothing
    end
    ws = tattrs === nothing ? :clamp : _uc_wrap(tattrs["inputs:wrapS"])
    wt = tattrs === nothing ? :clamp : _uc_wrap(tattrs["inputs:wrapT"])
    tex = Texture(image; wrap_s=ws, wrap_t=wt)
    if xattrs !== nothing
        s = xattrs["inputs:scale"]
        (_usd_is_plain_array(s) && length(s) >= 2) && (tex.repeat = Vec2(_uc_num(s, 0, "scale"), _uc_num(s, 1, "scale")))
        t = xattrs["inputs:translation"]
        (_usd_is_plain_array(t) && length(t) >= 2) && (tex.offset = Vec2(_uc_num(t, 0, "translation"), _uc_num(t, 1, "translation")))
        r = xattrs["inputs:rotation"]
        r isa Float64 && (tex.rotation = r * π / 180)
    end
    return tex
end

# ---- meshes, primitives, cameras, lights ----

function _uc_build_mesh(c::_USDComposer, path::String, spec::_USDObj)
    attrs = _uc_attributes(c, path)
    ji = attrs["primvars:skel:jointIndices"]
    jw = attrs["primvars:skel:jointWeights"]
    skinning = _uc_nonempty(ji) && _uc_nonempty(jw)
    subsets = Any[]
    for p in get(c.subsets, path, String[])
        a = _uc_attributes(c, p)
        idx = a["indices"]
        _uc_nonempty(idx) || continue
        push!(subsets, (; name=String(last(split(p, '/'))), indices=idx, material=_uc_binding_target(c, p)))
    end
    geo, skin_i, skin_w, unassigned = _uc_geometry(c, attrs, subsets, skinning)
    mats = if isempty(subsets)
        [_uc_material(c, path, spec["fields"])]
    else
        mesh_mat = _uc_material_path(c, path, spec["fields"])
        list = [_uc_material_for(c, s.material === nothing ? mesh_mat : s.material) for s in subsets]
        unassigned && push!(list, _uc_material(c, path, spec["fields"]))
        list
    end
    dc = attrs["primvars:displayColor"]
    if _uc_isarr(dc) && length(dc) >= 3
        for m in mats
            col = get(m, :color, Color3(1.0, 1.0, 1.0))
            (col.r == 1 && col.g == 1 && col.b == 1 && !haskey(m, :map)) && (m[:color] = _uc_color(dc))
        end
    end
    dop = attrs["primvars:displayOpacity"]
    if _uc_isarr(dop) && length(dop) == 1 && isempty(subsets)
        o = _uc_num(dop, 0, "primvars:displayOpacity")
        for m in mats
            (o < 1 && get(m, :opacity, 1.0) == 1 && get(m, :transparent, false) == false) &&
                (m[:opacity] = o; m[:transparent] = true)
        end
    end
    built = [MeshPhysicalMaterial(; m...) for m in mats]
    material = isempty(subsets) ? built[1] : built
    name = String(last(split(path, '/')))
    mesh = Mesh(geo, material; name=name)
    if skinning
        sb = c.specs[path * ".skel:skeleton"]
        sb isa _USDObj || (sb = c.specs[path * ".rel skel:skeleton"])
        skel_path = nothing
        if sb isa _USDObj
            tp = sb["fields"]["targetPaths"]
            if _uc_nonempty(tp)
                skel_path = tp[1]
            elseif _usd_truthy(sb["fields"]["default"])
                skel_path = replace(_usd_js_string(sb["fields"]["default"]), r"[<>]" => "")
            end
        end
        push!(c.skinned, (; mesh, skel_path, local_joints=attrs["skel:joints"],
                          geom_bind=attrs["primvars:skel:geomBindTransform"], skin_i, skin_w))
    end
    _uc_apply_transform!(c, mesh, spec["fields"], attrs)
    return mesh
end

function _uc_build_primitive(c::_USDComposer, path::String, spec::_USDObj, kind::String)
    attrs = _uc_attributes(c, path)
    geo = if kind == "Cube"
        s = _uc_or(attrs["size"], 2.0)
        BoxGeometry(width=s, height=s, depth=s)
    elseif kind == "Sphere"
        SphereGeometry(radius=_uc_or(attrs["radius"], 1.0), width_segments=32, height_segments=16)
    elseif kind == "Cylinder"
        r = _uc_or(attrs["radius"], 1.0)
        CylinderGeometry(radius_top=r, radius_bottom=r, height=_uc_or(attrs["height"], 2.0), radial_segments=32)
    elseif kind == "Cone"
        ConeGeometry(radius=_uc_or(attrs["radius"], 1.0), height=_uc_or(attrs["height"], 2.0), radial_segments=32)
    else
        CapsuleGeometry(radius=_uc_or(attrs["radius"], 0.5), length=_uc_or(attrs["height"], 1.0),
                        cap_segments=16, radial_segments=32)
    end
    axis = _usd_truthy(attrs["axis"]) ? attrs["axis"] : "Z"
    axis == "X" && apply_matrix4!(geo, mat4_rotation_z(-π / 2))
    axis == "Z" && apply_matrix4!(geo, mat4_rotation_x(π / 2))
    mesh = Mesh(geo, MeshPhysicalMaterial(; _uc_material(c, path, spec["fields"])...); name=String(last(split(path, '/'))))
    _uc_apply_transform!(c, mesh, spec["fields"], attrs)
    return mesh
end

function _uc_build_camera(c::_USDComposer, path::String)
    a = _uc_attributes(c, path)
    proj = a["projection"] isa String ? lowercase(a["projection"]) : "perspective"
    clip = _usd_truthy(a["clippingRange"]) ? a["clippingRange"] : Any[1.0, 1.0e6]
    item(v, i) = _uc_isarr(v) && i < length(v) ? v[i + 1] : _USD_UNDEF
    near = max(eps(Float64), _uc_number(item(clip, 0), 1.0))
    far = max(near + eps(Float64), _uc_number(item(clip, 1), 1.0e6))
    ha = _uc_number(a["horizontalAperture"], 20.955)
    va = _uc_number(a["verticalAperture"], 15.2908)
    hoff = _uc_number(a["horizontalApertureOffset"], 0.0)
    voff = _uc_number(a["verticalApertureOffset"], 0.0)
    fl = _uc_number(a["focalLength"], 50.0)
    focus = _uc_number(a["focusDistance"], 0.0)
    fstop = _uc_number(a["fStop"], 0.0)
    if proj == "orthographic"
        w, h, ox, oy = ha / 10, va / 10, hoff / 10, voff / 10
        cam = OrthographicCamera(left=ox - w / 2, right=ox + w / 2, top=oy + h / 2, bottom=oy - h / 2,
                                 near=near, far=far, rotation_driven=true)
    else
        sva = max(eps(Float64), va)
        sfl = max(eps(Float64), fl)
        cam = PerspectiveCamera(fov=2 * atan(sva / (2 * sfl)), aspect=ha / sva, near=near, far=far,
                                film_gauge=max(ha, va), film_offset=hoff, rotation_driven=true)
        # Diff3D requires a positive focus distance; three.js stores 0.
        focus > 0 ? (cam.focus = focus) : (_uc_user!(c, cam)["focusDistance"] = focus)
        set_focal_length!(cam, sfl)
        voff != 0 && (_uc_user!(c, cam)["verticalApertureOffset"] = voff)
    end
    cam.position = Vec3(0.0, 0.0, 0.0)
    u = _uc_user!(c, cam)
    u["fStop"] = fstop
    u["usdProjection"] = proj
    return cam
end

# Tanner Helland's colour temperature fit (USDComposer.js:1593).
function _uc_color_temperature(k::Float64)
    t = k / 100
    if t <= 66
        r = 1.0
        g = 0.39008157876901960784 * log(t) - 0.63184144378862745098
    else
        r = 1.29293618606274509804 * (t - 60)^-0.1332047592
        g = 1.12989086089529411765 * (t - 60)^-0.0755148492
    end
    b = t >= 66 ? 1.0 : t <= 19 ? 0.0 : 0.54320678911019607843 * log(t - 10) - 1.19625408914
    return clamp(r, 0, 1), clamp(g, 0, 1), clamp(b, 0, 1)
end

function _uc_build_light(c::_USDComposer, path::String, kind::String)
    a = _uc_attributes(c, path)
    intensity = _uc_number(a["inputs:intensity"], 1.0)
    base = _usd_truthy(a["inputs:color"]) ? a["inputs:color"] : Any[1.0, 1.0, 1.0]
    r, g, b = _uc_num(base, 0, "inputs:color"), _uc_num(base, 1, "inputs:color"), _uc_num(base, 2, "inputs:color")
    if a["inputs:enableColorTemperature"] === true
        tr, tg, tb = _uc_color_temperature(_uc_number(a["inputs:colorTemperature"], 6500.0))
        r, g, b = r * tr, g * tg, b * tb
    end
    color = Color3(r, g, b)
    if kind == "DistantLight"
        return DirectionalLight(color=color, intensity=intensity)
    elseif kind == "SphereLight"
        cone = _uc_number(a["shaping:cone:angle"], 0.0)
        if cone > 0
            return SpotLight(color=color, intensity=intensity, distance=0.0, angle=cone * π / 180,
                             penumbra=_uc_number(a["shaping:cone:softness"], 0.0))
        end
        return PointLight(color=color, intensity=intensity)
    elseif kind == "RectLight"
        return RectAreaLight(color=color, intensity=intensity, width=_uc_number(a["inputs:width"], 1.0),
                             height=_uc_number(a["inputs:height"], 1.0), position=Vec3(0.0, 0.0, 0.0))
    end
    side = 2 * _uc_number(a["inputs:radius"], 0.5)
    return RectAreaLight(color=color, intensity=intensity, width=side, height=side, position=Vec3(0.0, 0.0, 0.0))
end

# ---- skeletons and skinning (USDComposer.js:3979-4208) ----

function _uc_matrices(v, n::Int, what::AbstractString)
    _uc_nonempty(v) || return nothing
    if v[1] isa Real
        return Float64[_uc_num(v, i, what) for i in 0:(length(v) - 1)]
    end
    out = Float64[]
    for m in 0:(n - 1), row in 0:3
        k = 4m + row
        rd = k < length(v) ? v[k + 1] : nothing
        if _uc_isarr(rd) && length(rd) == 4
            append!(out, (_uc_num(rd, j, what) for j in 0:3))
        else
            append!(out, (row == 0 ? 1.0 : 0.0, row == 1 ? 1.0 : 0.0, row == 2 ? 1.0 : 0.0, row == 3 ? 1.0 : 0.0))
        end
    end
    return out
end

_uc_mat16(v::Vector{Float64}, i::Int) = Mat4(ntuple(k -> v[16i + k], 16))

function _uc_build_skeleton(c::_USDComposer, path::String)
    a = _uc_attributes(c, path)
    joints = a["joints"]
    _uc_nonempty(joints) || return nothing
    names = String[]
    for j in joints
        j isa String || _usd_error("$path joints holds a value that is not a token")
        push!(names, j)
    end
    n = length(names)
    bind = _uc_matrices(a["bindTransforms"], n, "$path bindTransforms")
    rest = _uc_matrices(a["restTransforms"], n, "$path restTransforms")
    bones = Bone[]
    by_path = Dict{String,Int}()
    inverses = Mat4{Float64}[]
    for (i, jp) in enumerate(names)
        push!(bones, Bone(name=String(last(split(jp, '/')))))
        by_path[jp] = i
        if bind !== nothing && length(bind) >= 16i
            push!(inverses, mat4_inverse(_uc_mat16(bind, i - 1)))
        else
            push!(inverses, Mat4())
        end
    end
    for (i, jp) in enumerate(names)
        parts = split(jp, '/')
        if length(parts) > 1
            k = get(by_path, join(parts[1:end - 1], '/'), 0)
            # A joint that is its own ancestor would make the bones a cycle.
            (k == 0 || k == i) || add!(bones[k], bones[i])
        end
    end
    if rest !== nothing && length(rest) >= 16n
        for i in 1:n
            _uc_set_trs!(bones[i], _uc_mat16(rest, i - 1), nothing)
        end
    end
    roots = [b for b in bones if !(b.parent isa Bone)]
    src = c.specs[path * ".skel:animationSource"]
    anim = nothing
    if src isa _USDObj && _uc_nonempty(src["fields"]["targetPaths"])
        anim = src["fields"]["targetPaths"][1]
    end
    return (; skeleton=Skeleton(bones, inverses), joints=names, roots, animation=anim, path)
end

function _uc_replace!(old, new)
    p = old.parent
    new.position, new.rotation, new.scale, new.visible = old.position, old.rotation, old.scale, old.visible
    while !isempty(old.children)
        add!(new, old.children[1])
    end
    if p !== nothing
        kids = p.children
        i = findfirst(x -> x === old, kids)
        kids[i] = new
        new.parent = p
        old.parent = nothing
    end
    return new
end

function _uc_bind_skeletons!(c::_USDComposer)
    for d in c.skinned
        data = nothing
        if d.skel_path isa String
            i = findfirst(p -> p.first == d.skel_path, c.skeletons)
            i === nothing || (data = c.skeletons[i].second)
            if data === nothing
                for p in c.skeletons
                    if occursin(p.first, d.skel_path) || occursin(d.skel_path, p.first)
                        data = p.second
                        break
                    end
                end
            end
        end
        data === nothing && !isempty(c.skeletons) && (data = c.skeletons[1].second)
        if data === nothing
            _uc_warn!(c, "no skeleton found for skinned mesh $(d.mesh.name); it is loaded unskinned")
            continue
        end
        skin_i = d.skin_i
        lj = d.local_joints
        if _uc_nonempty(lj)
            at = Dict{Any,Int}()
            for (k, j) in enumerate(data.joints)
                haskey(at, j) || (at[j] = k)
            end
            # A joint the skeleton lacks maps to joint 0 (localToGlobal,
            # USDComposer.js:4157).
            map = [get(at, j, 1) for j in lj]
            # three.js remaps the Uint16 indices that are below the local
            # joint count (USDComposer.js:4164); the values here are 1-based.
            skin_i = [ntuple(k -> t[k] - 1 < length(map) ? map[t[k]] : t[k], 4) for t in skin_i]
        end
        bind = Mat4()
        gb = d.geom_bind
        (_uc_isarr(gb) && length(gb) == 16) && (bind = _uc_mat_from_usd(gb))
        mesh = d.mesh
        sm = SkinnedMesh(mesh.geometry, mesh.material, data.skeleton, skin_i, d.skin_w;
                         name=mesh.name, bind_matrix=bind)
        _uc_replace!(mesh, sm)
        for r in data.roots
            add!(sm, r)
        end
    end
end

# ---- animations (USDComposer.js:4210-4629) ----

# PropertyBinding.findNode by name: the root, its skeleton's bones, then the
# scene depth first; the first object of each name, indexed once.
function _uc_node_index(root, skeleton)
    index = Dict{String,Any}()
    index[root.name] = root
    if skeleton !== nothing
        for b in skeleton.bones
            haskey(index, b.name) || (index[b.name] = b)
        end
    end
    stack = Any[reverse(root.children)...]
    while !isempty(stack)
        n = pop!(stack)
        haskey(index, n.name) || (index[n.name] = n)
        append!(stack, reverse(n.children))
    end
    return (; root, index)
end

_uc_find_node(nodes, name::String) = (isempty(name) || name == ".") ? nodes.root : get(nodes.index, name, nothing)

# Keyframes in time order, a repeated time keeping its last value: time
# samples are a map from time to value in USD (three.js keeps the layer's
# order, which KeyframeTrack.validate rejects when unsorted).
function _uc_track(c::_USDComposer, nodes, name::String, prop::Symbol, times::Vector{Float64}, values::Vector{Float64})
    target = _uc_find_node(nodes, name)
    if target === nothing
        _uc_warn!(c, "animation track $name.$prop names no object; it is dropped")
        return nothing
    end
    w = prop === :quaternion ? 4 : 3
    t32 = [_uc_f32(x) for x in times]
    all(isfinite, t32) || _usd_error("animation track $name.$prop has a time that is not finite")
    perm = sortperm(t32; alg=MergeSort)
    keep = Int[]
    for k in perm
        (!isempty(keep) && t32[keep[end]] == t32[k]) ? (keep[end] = k) : push!(keep, k)
    end
    t = t32[keep]
    v = [_uc_f32(values[w * (k - 1) + j]) for k in keep for j in 1:w]
    if prop === :quaternion
        q = [Quaternion(v[4i + 1], v[4i + 2], v[4i + 3], v[4i + 4]) for i in 0:(length(t) - 1)]
        return QuaternionKeyframeTrack(target, :rotation, t, q)
    end
    return KeyframeTrack(target, prop, t, [Vec3(v[3i + 1], v[3i + 2], v[3i + 3]) for i in 0:(length(t) - 1)])
end

function _uc_samples(c::_USDComposer, path::String)
    s = c.specs[path]
    s isa _USDObj || return nothing
    ts = s["fields"]["timeSamples"]
    ts isa _USDObj || return nothing
    times = ts["times"]
    values = ts["values"]
    (_uc_isarr(times) && _uc_isarr(values)) || return nothing
    length(values) >= length(times) || _usd_error("$path has fewer time sample values than times")
    # A blocked sample (`None`, a crate ValueBlock) has no value to key, so it
    # is left out (three.js keys it as NaN).
    keep = [k for k in 1:length(times) if _usd_defined(values[k])]
    length(keep) == length(times) && return times, values
    _uc_warn!(c, "$path has $(length(times) - length(keep)) blocked time samples; they are left out of the animation")
    return Float64[_uc_num(times, k - 1, "time") for k in keep], Any[values[k] for k in keep]
end

function _uc_build_animations(c::_USDComposer, root, skeleton)
    clips = AnimationClip[]
    nodes = _uc_node_index(root, skeleton)
    push_track!(tracks, t) = t === nothing || push!(tracks, t)
    for path in _usd_keys(c.specs)
        spec = c.specs[path]
        (spec["specType"] == _USD_SPEC_PRIM && spec["fields"]["typeName"] == "SkelAnimation") || continue
        a = _uc_attributes(c, path)
        joints = a["joints"]
        _uc_nonempty(joints) || continue
        tracks = AbstractKeyframeTrack[]
        for (attr, prop, w) in (("rotations", :quaternion, 4), ("translations", :position, 3), ("scales", :scale, 3))
            ts = _uc_samples(c, path * "." * attr)
            ts === nothing && continue
            times, values = ts
            for (ji, jp) in enumerate(joints)
                jname = String(last(split(_usd_js_string(jp), '/')))
                kt = Float64[]
                kv = Float64[]
                for (k, data) in enumerate(values[1:length(times)])
                    (_uc_isarr(data) && length(data) >= ji * w) || continue
                    push!(kt, _uc_num(times, k - 1, "time") / c.fps)
                    append!(kv, (_uc_num(data, (ji - 1) * w + j, attr) for j in 0:(w - 1)))
                end
                isempty(kt) || push_track!(tracks, _uc_track(c, nodes, jname, prop, kt, kv))
            end
        end
        isempty(tracks) || push!(clips, AnimationClip(String(last(split(path, '/'))), tracks))
    end
    tracks = AbstractKeyframeTrack[]
    for path in _usd_keys(c.specs)
        spec = c.specs[path]
        spec["specType"] == _USD_SPEC_PRIM || continue
        tn = spec["fields"]["typeName"]
        tn in ("Xform", "Scope", "Mesh") || continue
        name = String(last(split(path, '/')))
        ts = _uc_samples(c, path * ".xformOp:orient")
        if ts !== nothing && length(ts[1]) > 0
            times, values = ts
            kv = Float64[]
            for k in 1:length(times)
                append!(kv, (_uc_num(values[k], j, "xformOp:orient") for j in 0:3))
            end
            push_track!(tracks, _uc_track(c, nodes, name, :quaternion,
                                          [_uc_num(times, k, "time") / c.fps for k in 0:(length(times) - 1)], kv))
        end
        ts = _uc_samples(c, path * ".xformOp:rotateXYZ")
        if ts !== nothing && length(ts[1]) > 0
            times, values = ts
            kv = Float64[]
            for k in 1:length(times)
                x, y, z = _uc_vec3(values[k], "xformOp:rotateXYZ") .* (π / 180)
                q = quat_from_euler(x, y, z; order=:ZYX)
                append!(kv, (q.x, q.y, q.z, q.w))
            end
            push_track!(tracks, _uc_track(c, nodes, name, :quaternion,
                                          [_uc_num(times, k, "time") / c.fps for k in 0:(length(times) - 1)], kv))
        end
        for (op, prop) in (("translate", :position), ("scale", :scale))
            ts = _uc_samples(c, path * ".xformOp:" * op)
            (ts !== nothing && length(ts[1]) > 0) || continue
            times, values = ts
            kv = Float64[]
            for k in 1:length(times)
                append!(kv, _uc_vec3(values[k], "xformOp:" * op))
            end
            push_track!(tracks, _uc_track(c, nodes, name, prop,
                                          [_uc_num(times, k, "time") / c.fps for k in 0:(length(times) - 1)], kv))
        end
        # Animated matrices: the first xformOp:transform* property with
        # samples (three.js lists properties from the crate's `properties`
        # field only, USDComposer.js:4388, so a USDA layer's are missed).
        props = spec["fields"]["properties"]
        names = _uc_isarr(props) ? String[p for p in props if p isa String] :
                (m = get(c.attributes, path, nothing); m === nothing ? String[] : _usd_keys(m))
        for p in names
            startswith(p, "xformOp:transform") || continue
            ts = _uc_samples(c, path * "." * p)
            ts === nothing && continue
            times, values = ts
            kt = Float64[]
            pv = Float64[]
            qv = Float64[]
            sv = Float64[]
            for k in 1:length(times)
                m = values[k]
                (_uc_isarr(m) && length(m) >= 16) || continue
                pos, q, s = _uc_decompose(_uc_mat_from_usd(m))
                push!(kt, _uc_num(times, k - 1, "time") / c.fps)
                append!(pv, (pos.x, pos.y, pos.z))
                append!(qv, (q.x, q.y, q.z, q.w))
                append!(sv, (s.x, s.y, s.z))
            end
            if !isempty(kt)
                push_track!(tracks, _uc_track(c, nodes, name, :position, kt, pv))
                push_track!(tracks, _uc_track(c, nodes, name, :quaternion, kt, qv))
                push_track!(tracks, _uc_track(c, nodes, name, :scale, kt, sv))
            end
            break
        end
    end
    isempty(tracks) || push!(clips, AnimationClip("TransformAnimation", tracks))
    return clips
end

# ---- entry points (USDLoader.parse, USDLoader.js:83) ----

@inline _usd_is_crate(b::AbstractVector{UInt8}) = length(b) >= 8 && view(b, 1:8) == codeunits("PXR-USDC")

# The specs of one layer's bytes, text or crate.
function _usd_layer_specs(bytes::AbstractVector{UInt8}, name::AbstractString)
    _usd_is_crate(bytes) && return _usdc_parse_data(bytes)
    return _usda_parse_data(_utf8_replace_invalid(String(copy(bytes))))
end

_usd_ext(name::String) = (d = findlast('.', name); s = findlast('/', name);
                          (d === nothing || (s !== nothing && s > d)) ? "" : lowercase(name[nextind(name, d):end]))

# Shared zip reader errors carry the 3MF prefix; USD errors carry USD's.
function _usd_zip(f)
    try
        return f()
    catch err
        err isa ArgumentError || rethrow()
        msg = replace(err.msg, r"\A3MF: " => "")
        throw(ArgumentError("$_USD_CONTEXT: USDZ: $msg"))
    end
end

function _usd_compose_root(specs::_USDObj, shared::_USDShared, base::String, root_name::String)
    push!(shared.stack, root_name)
    c = _USDComposer(specs, shared, Dict{String,String}(), base)
    group, animations, skeleton = _uc_compose(c)
    return USDAsset(group, animations, skeleton, shared.user_data, shared.warnings,
                    _missing_textures_list(shared.missing))
end

"""
    parse_usd(bytes; base_path="", missing_textures=:skip, missing_texture_report=nothing) -> USDAsset

Compose a USD layer (`.usda` text, `.usdc` crate, or `.usdz` archive, told
apart by content as three.js r186 `USDLoader.parse` does) into a
[`USDAsset`](@ref). `base_path` is the directory that references and
textures of a standalone layer resolve against; with the default `""` a
standalone layer reads nothing from the disk (its references to other
files are not composed and its textures are reported missing). For an
archive they resolve inside it, against the directory of its first entry
(the root layer), and the disk is never read.

A texture that is not found leaves its material slot empty, as in three.js,
with a warning and a [`MissingTexture`](@ref) in the asset's
`missing_textures` (also appended to `missing_texture_report` when that is a
`Vector{MissingTexture}`). Unlike the other scene loaders, whose default is
`missing_textures=:error`, the default here is `missing_textures=:skip`: this
loader reports what three.js's `USDLoader` warns about in `warnings` and
continues (a texture that does not decode is skipped with a warning too), and
a missing texture follows that rule. `missing_textures=:error` raises an
`ArgumentError` for a texture that is not found instead; any other value
raises an `ArgumentError` too.

Read as three.js r186 reads them: prims in layer order with active variant
selections; references and payloads to layers of the archive (a single
referenced mesh merges into an `Xform` prim); `xformOpOrder` with translate,
scale, rotateX/Y/Z, rotateXYZ (and the other five axis orders), orient and
transform ops, with or without a `:suffix`, and `!invert!`; `upAxis` and `metersPerUnit` on the root;
`Mesh` prims triangulated as three.js does (quads split 0-1-2 / 0-2-3,
larger polygons and `primvars:arnold:polygon_holes` ear-clipped in the plane
of their Newell normal) into non-indexed [`BufferGeometry`](@ref) with
normals (computed when absent), `st`/`UVMap`/`texCoord` UVs, `st1` as the
`:uv2` attribute, `GeomSubset` groups with one material each and
`displayColor`/`displayOpacity`; `Cube`, `Sphere`, `Cylinder`, `Cone` and
`Capsule`; `UsdPreviewSurface` materials as [`MeshPhysicalMaterial`](@ref)
with `UsdUVTexture` maps (PNG/JPEG/KTX2 from the archive or the disk,
`UsdTransform2d`, wrap modes, scale and bias); cameras, `DistantLight`,
`SphereLight` (spot when shaped), `RectLight` and `DiskLight`; skeletons
with bind and rest transforms, skinned meshes with four influences, and
`SkelAnimation` and time-sampled transform animations.

Where three.js misreads valid USD the result follows USD, and where it would
throw or compute with undefined values an `ArgumentError` is raised; the
differences are listed in the Diff3D USD loader notes (USDA parsed by the
text grammar, crate values three.js mis-decodes, xformOps ignored without
`xformOpOrder`, standalone references read from the disk, uniform and
constant primvars expanded, faces outside every subset drawn with the mesh
material, reference cycles rejected). Also unlike three.js:

- Colours (`diffuseColor`, `emissiveColor`, `specularColor`, a texture's
  `scale` standing in for one, `displayColor`) are read as the linear values
  USD authors them in (Rec.709 linear is USD's default colour space), where
  three.js converts them from sRGB (USDComposer.js:1333, 3110-3385). The
  exporter writes linear values too, as three.js's does, so a scene written
  by [`save_usdz`](@ref) reads back with its colours unchanged.
- An indexed primvar whose index array has one entry per point, per face or
  a single entry is read as vertex, uniform or constant data (three.js reads
  every index array per face-vertex).
- A blocked time sample (`None`, a crate ValueBlock) is left out of the
  animation with a warning (three.js keys it as NaN).
- Skin weights are normalised as `SkinnedMesh.normalizeSkinWeights` does (a
  vertex without weight binds fully to its first joint); three.js keeps up
  to four authored weights as they are.
- An all-negative scale op keeps its signs with a rotation that reproduces
  the composed matrix (three.js's sign fix, USDComposer.js:316, mirrors the
  other two axes).

Not read: OpenPBR surfaces (a warning is recorded), `!resetXformStack!`
(the parent transform still applies), references to a prim of the same
layer (`</Path>` without an asset), blend shapes, instancing and
subdivision (three.js r186 does not compose them either).
"""
function parse_usd(bytes::AbstractVector{UInt8}; base_path::AbstractString="", missing_textures=:skip,
                   missing_texture_report::Union{Nothing,Vector{MissingTexture}}=nothing)
    missing = _missing_textures_context(missing_textures, missing_texture_report)
    data = Vector{UInt8}(bytes)
    shared = _USDShared(Dict{String,Any}(), String[], !isempty(base_path), String[], 0, 0,
                        Ref(_TMF_MAX_INFLATED), nothing, IdDict{Any,Dict{String,Any}}(), String[],
                        missing)
    if length(data) >= 2 && data[1] == 0x50 && data[2] == 0x4b && !_usd_is_crate(data)
        shared.disk = false
        zip = _usd_zip(() -> _zip_archive(data))
        shared.zip = zip
        for name in zip.names
            ext = _usd_ext(name)
            if ext in ("png", "jpg", "jpeg", "avif")
                shared.assets[name] = _usd_zip(() -> _zip_read(zip, name, shared.budget))
                push!(shared.names, name)
            elseif ext in ("usd", "usda", "usdc")
                bytes_i = _usd_zip(() -> _zip_read(zip, name, shared.budget))
                shared.assets[name] = _usd_layer_specs(bytes_i, name)
                push!(shared.names, name)
            end
        end
        isempty(zip.names) && _usd_error("USDZ: the archive is empty")
        first_name = zip.names[1]
        ext = _usd_ext(first_name)
        ext in ("usda", "usdc", "usd") ||
            _usd_error("USDZ: the first entry \"$first_name\" is not a USD layer (.usd/.usda/.usdc)")
        slash = findlast('/', first_name)
        base = slash === nothing ? "" : first_name[1:prevind(first_name, slash)]
        return _usd_compose_root(shared.assets[first_name], shared, base, first_name)
    end
    return _usd_compose_root(_usd_layer_specs(data, "layer"), shared, String(base_path), "")
end

"""
    load_usd(path; missing_textures=:skip, missing_texture_report=nothing) -> USDAsset

Read a `.usda`, `.usdc`, `.usd` or `.usdz` file with [`parse_usd`](@ref);
references and textures of a standalone layer resolve against the file's
directory, as `USDLoader.load` resolves them against the URL's base. The
keywords are those of `parse_usd`.
"""
function load_usd(path::AbstractString; missing_textures=:skip,
                  missing_texture_report::Union{Nothing,Vector{MissingTexture}}=nothing)
    dir = dirname(abspath(path))
    return parse_usd(read(path); base_path=dir * "/", missing_textures=missing_textures,
                     missing_texture_report=missing_texture_report)
end

"""
    USDLoader(path; kwargs...) -> USDAsset

Load a USD file with [`load_usd`](@ref) (taking its keywords), matching
three.js `USDLoader` naming.
"""
USDLoader(path::AbstractString; kwargs...) = load_usd(path; kwargs...)

"""
    USDZLoader(path; kwargs...) -> USDAsset

Load a USD file with [`load_usd`](@ref) (taking its keywords) under the name of three.js
`USDZLoader`, the deprecated alias of [`USDLoader`](@ref) (USDZLoader.js,
deprecated in r179); it reads `.usdz` archives and standalone layers alike.
"""
USDZLoader(path::AbstractString; kwargs...) = load_usd(path; kwargs...)

# ============================== USDZ export ==============================
# USDZExporter.js: a scene as a USDA root layer, one USDA layer per
# single-material geometry and PNG textures, in a stored zip whose entries
# start on 64-byte boundaries.

# Number.prototype.toPrecision(7) for the many vertex values, written to io;
# returns the value the written string denotes (Number(x.toPrecision(7))).
# Ryu's exponent form rounds the exact binary value to nearest, which is
# JavaScript's rule except at an exact tie, where JavaScript takes the larger
# digits. An exact tie is a value of exactly eight significant digits ending
# in 5, whose shortest round-trip form is then those eight digits (any other
# value within half an ulp differs from it in the 16th digit), so only those
# values take the exact path.
const _USD_POW10 = (1e0, 1e1, 1e2, 1e3, 1e4, 1e5, 1e6, 1e7, 1e8, 1e9, 1e10, 1e11,
                    1e12, 1e13, 1e14, 1e15, 1e16, 1e17, 1e18, 1e19, 1e20, 1e21, 1e22)

function _usd_write_p7(io::IO, x::Float64, buf::Vector{UInt8})
    if !(isfinite(x) && x != 0)
        s = _usd_to_precision(x, 7)
        print(io, s)
        return x == 0 ? 0.0 : x
    end
    ax = abs(x)
    k, _ = _usd_shortest_digits!(buf, ax)
    if k == 8 && @inbounds(buf[8]) == UInt8('5')
        s = _usd_to_precision(x, 7)
        print(io, s)
        return parse(Float64, s)
    end
    p = Base.Ryu.writeexp(buf, 1, ax, 6)        # d.dddddde±XX
    e = 0
    for i in 11:(p - 1)
        e = 10e + Int(@inbounds(buf[i]) - UInt8('0'))
    end
    @inbounds(buf[10]) == UInt8('-') && (e = -e)
    m = Int(buf[1] - UInt8('0'))
    for i in 3:8
        m = 10m + Int(@inbounds(buf[i]) - UInt8('0'))
    end
    x < 0 && write(io, UInt8('-'))
    # Number.prototype.toPrecision steps 10-11 (digits d1...d7, exponent e).
    digit(i) = @inbounds buf[i == 1 ? 1 : i + 1]
    if e < -6 || e >= 7
        write(io, digit(1), UInt8('.'))
        for i in 2:7; write(io, digit(i)); end
        write(io, UInt8('e'), e >= 0 ? UInt8('+') : UInt8('-'))
        _usd_write_uint(io, abs(e), buf)
    elseif e >= 0
        for i in 1:(e + 1); write(io, digit(i)); end
        if e < 6
            write(io, UInt8('.'))
            for i in (e + 2):7; write(io, digit(i)); end
        end
    else
        write(io, UInt8('0'), UInt8('.'))
        _usd_write_zeros(io, -(e + 1))
        for i in 1:7; write(io, digit(i)); end
    end
    # The decimal m * 10^(e - 6) as a double: one correctly rounded product
    # or quotient while the power of ten is exact (Clinger's fast path).
    q = e - 6
    v = 0 <= q <= 22 ? m * _USD_POW10[q + 1] :
        -22 <= q < 0 ? m / _USD_POW10[-q + 1] :
        parse(Float64, string(m) * "e" * string(q))
    return x < 0 ? -v : v
end

function _usd_precision7(x::Float64)
    io = IOBuffer()
    _usd_write_p7(io, x, Vector{UInt8}(undef, 24))
    return String(take!(io))
end

# USDNode (USDZExporter.js:13): a prim with metadata, properties and children.
mutable struct _UZNode
    name::String
    type::String
    metadata::Vector{Pair{String,Any}}                 # value: String or lines of a dictionary
    properties::Vector{Tuple{String,Vector{String}}}
    children::Vector{_UZNode}
end
_UZNode(name::String, type::String="") = _UZNode(name, type, Pair{String,Any}[], Tuple{String,Vector{String}}[], _UZNode[])
_uz_meta!(n::_UZNode, key::String, value) = push!(n.metadata, key => value)
_uz_prop!(n::_UZNode, p::String, meta::Vector{String}=String[]) = push!(n.properties, (p, meta))

# USDNode.toString (USDZExporter.js:43), written to io: the metadata lines,
# the properties (a newline inside one indented to the property), then the
# children, separated by blank lines.
_uz_pad(io::IO, n::Int) = for _ in 1:n; write(io, UInt8('\t')); end

function _uz_write_node(io::IO, n::_UZNode, indent::Int=0)
    _uz_pad(io, indent)
    write(io, "def ")
    isempty(n.type) || (write(io, n.type); write(io, UInt8(' ')))
    write(io, UInt8('"'), n.name, UInt8('"'))
    if !isempty(n.metadata)
        write(io, " (\n")
        for (i, (key, value)) in enumerate(n.metadata)
            i > 1 && write(io, UInt8('\n'))
            _uz_pad(io, indent + 1)
            write(io, key, " = ")
            if value isa Vector{String}
                write(io, UInt8('{'))
                for line in value
                    write(io, UInt8('\n'))
                    _uz_pad(io, indent + 2)
                    write(io, line)
                end
                write(io, UInt8('\n'))
                _uz_pad(io, indent + 1)
                write(io, UInt8('}'))
            else
                print(io, value)
            end
        end
        write(io, UInt8('\n'))
        _uz_pad(io, indent)
        write(io, UInt8(')'))
    end
    write(io, UInt8('\n'))
    _uz_pad(io, indent)
    write(io, "{\n")
    first = true
    for (p, m) in n.properties
        first || write(io, UInt8('\n'))
        first = false
        _uz_pad(io, indent + 1)
        for c in codeunits(p)
            write(io, c)
            c == UInt8('\n') && _uz_pad(io, indent + 1)
        end
        if !isempty(m)
            write(io, " (")
            for x in m
                write(io, UInt8('\n'))
                _uz_pad(io, indent + 2)
                write(io, x)
            end
            write(io, UInt8('\n'))
            _uz_pad(io, indent + 1)
            write(io, UInt8(')'))
        end
    end
    if !isempty(n.children)
        isempty(n.properties) || write(io, UInt8('\n'))
        for (i, c) in enumerate(n.children)
            first || write(io, UInt8('\n'))
            first = false
            _uz_write_node(io, c, indent + 1)
            i < length(n.children) && write(io, UInt8('\n'))
        end
    end
    write(io, UInt8('\n'))
    _uz_pad(io, indent)
    write(io, UInt8('}'))
    return nothing
end

const _UZ_CREATOR = "Diff3D USDZ exporter"

# buildHeader (USDZExporter.js:440); the creator names Diff3D.
function _uz_header(time_range=nothing)
    t = time_range === nothing ? "" :
        "\n\tstartTimeCode = 0\n\tendTimeCode = $(_usd_num_string(time_range[2]))\n" *
        "\ttimeCodesPerSecond = $(_usd_num_string(time_range[1]))\n\tframesPerSecond = $(_usd_num_string(time_range[1]))"
    return "#usda 1.0\n(\n\tcustomLayerData = {\n\t\tstring creator = \"$_UZ_CREATOR\"\n\t}\n" *
           "\tdefaultPrim = \"Root\"\n\tmetersPerUnit = 1\n\tupAxis = \"Y\"$t\n)\n"
end

mutable struct _UZExport
    files::Vector{Pair{String,Vector{UInt8}}}
    file_names::Set{String}
    used_names::Set{String}
    materials::Vector{Any}
    material_ids::IdDict{Any,Int}
    geometry_ids::IdDict{Any,Int}
    texture_ids::IdDict{Any,Int}
    source_ids::IdDict{Any,Int}
    textures::Vector{Pair{String,Any}}               # file id -> texture, first insertion order
    tracks::IdDict{Any,Dict{String,Any}}
    anchoring_type::String
    alignment::String
    anchoring::Bool
    only_visible::Bool
    quick_look::Bool
    max_texture_size::Int
    fps::Float64
    digits::Vector{UInt8}                            # number-writer scratch
end

_uz_error(msg::AbstractString) = throw(ArgumentError("save_usdz: " * msg))
_uz_id!(d::IdDict{Any,Int}, x) = get!(d, x, length(d))
_uz_get(x, f::Symbol, default=nothing) = hasfield(typeof(x), f) ? getfield(x, f) : default
# Values as three.js writes them: Number::toString, toPrecision(7), and
# toPrecision(7) of the Float32Array value. USDA has no literal for a value
# that is not finite, so one (an overflow to Float32 included) is an error.
function _uz_finite(x::Float64)
    isfinite(x) || _uz_error("the scene holds a value that is not finite ($x), which USDA cannot hold")
    return x
end
_uz_num(x::Real) = _usd_num_string(_uz_finite(Float64(x)))
_uz_p7(x::Real) = _usd_precision7(_uz_finite(Float64(x)))
_uz_p7f(x::Real) = _usd_precision7(_uz_finite(Float64(Float32(x))))

# getName (USDZExporter.js:351).
function _uz_name!(w::_UZExport, obj)
    name = replace(String(_uz_get(obj, :name, "")), r"[^A-Za-z0-9_]" => "")
    occursin(r"\A[0-9]", name) && (name = "_" * name)
    isempty(name) && (name = obj isa AbstractCamera ? "Camera" : "Object")
    name in w.used_names && (name = name * "_" * string(_uz_get(obj, :id, 0)))
    push!(w.used_names, name)
    return name
end

# Matrix4.compose (three.js Matrix4.js).
function _uz_compose(p::Vec3, q::Quaternion, s::Vec3)
    x, y, z, ww = q.x, q.y, q.z, q.w
    x2, y2, z2 = x + x, y + y, z + z
    xx, xy, xz = x * x2, x * y2, x * z2
    yy, yz, zz = y * y2, y * z2, z * z2
    wx, wy, wz = ww * x2, ww * y2, ww * z2
    return (( 1 - (yy + zz)) * s.x, (xy + wz) * s.x, (xz - wy) * s.x, 0.0,
            (xy - wz) * s.y, (1 - (xx + zz)) * s.y, (yz + wx) * s.y, 0.0,
            (xz + wy) * s.z, (yz - wx) * s.z, (1 - (xx + yy)) * s.z, 0.0,
            p.x, p.y, p.z, 1.0)
end

# The object's quaternion: a camera aimed by its target uses the look-at
# rotation Diff3D renders it with (three.js cameras have no target).
function _uz_quaternion(obj)
    if obj isa AbstractCamera && !obj.rotation_driven
        d = obj.target - obj.position
        (iszero(d.x) && iszero(d.y) && iszero(d.z)) &&
            _uz_error("$(nameof(typeof(obj))) $(repr(obj.name)) has its target at its position, so it has no view direction")
        return _gltfx_look_quaternion(d, obj.up)
    end
    r = get_rotation(obj)
    return quat_from_euler(r.x, r.y, r.z; order=r.order)
end

function _uz_check_transform(obj)
    p, s, r = get_position(obj), get_scale(obj), get_rotation(obj)
    all(isfinite, (p.x, p.y, p.z, s.x, s.y, s.z, r.x, r.y, r.z)) ||
        _uz_error("$(nameof(typeof(obj))) $(repr(_uz_get(obj, :name, ""))) has a transform that is not finite")
end

function _uz_vec3_samples(op::String, track, fps::Float64)
    samples = String[]
    for (t, v) in zip(track.times, track.values)
        push!(samples, "$(_uz_p7(Float64(Float32(t)) * fps)): ($(_uz_p7f(v.x)), $(_uz_p7f(v.y)), $(_uz_p7f(v.z)))")
    end
    return "float3 $op.timeSamples = {\n\t$(join(samples, ",\n\t")),\n}"
end

function _uz_quat_samples(track, fps::Float64)
    samples = String[]
    for (t, q) in zip(track.times, track.values)
        push!(samples, "$(_uz_p7(Float64(Float32(t)) * fps)): ($(_uz_p7f(q.w)), $(_uz_p7f(q.x)), $(_uz_p7f(q.y)), $(_uz_p7f(q.z)))")
    end
    return "quatf xformOp:orient.timeSamples = {\n\t$(join(samples, ",\n\t")),\n}"
end

# addTransformProperties (USDZExporter.js:632).
function _uz_transform!(w::_UZExport, node::_UZNode, obj)
    _uz_check_transform(obj)
    p, s = get_position(obj), get_scale(obj)
    q = _uz_quaternion(obj)
    tracks = get(w.tracks, obj, nothing)
    # USDZExporter.js:635-693: a pivot is written as static
    # `translate:pivot` ops around the orient and scale ops.
    pivot = _object_pivot(obj)
    if pivot !== nothing
        all(isfinite, (pivot.x, pivot.y, pivot.z)) ||
            _uz_error("$(nameof(typeof(obj))) $(repr(_uz_get(obj, :name, ""))) has a pivot that is not finite")
        obj isa AbstractCamera && !obj.rotation_driven && _throw_camera_aim_pivot(obj)
    end
    if tracks === nothing && pivot === nothing
        e = _uz_compose(p, q, s)
        row(o) = "($(_uz_num(e[o + 1])), $(_uz_num(e[o + 2])), $(_uz_num(e[o + 3])), $(_uz_num(e[o + 4])))"
        _uz_prop!(node, "matrix4d xformOp:transform = ( $(row(0)), $(row(4)), $(row(8)), $(row(12)) )")
        _uz_prop!(node, "uniform token[] xformOpOrder = [\"xformOp:transform\"]")
        return node
    end
    fps = w.fps
    tracks === nothing && (tracks = Dict{String,Any}())
    haskey(tracks, "position") ? _uz_prop!(node, _uz_vec3_samples("xformOp:translate", tracks["position"], fps)) :
        _uz_prop!(node, "float3 xformOp:translate = ($(_uz_p7(p.x)), $(_uz_p7(p.y)), $(_uz_p7(p.z)))")
    pivot === nothing ||
        _uz_prop!(node, "float3 xformOp:translate:pivot = ($(_uz_p7(pivot.x)), $(_uz_p7(pivot.y)), $(_uz_p7(pivot.z)))")
    haskey(tracks, "quaternion") ? _uz_prop!(node, _uz_quat_samples(tracks["quaternion"], fps)) :
        _uz_prop!(node, "quatf xformOp:orient = ($(_uz_p7(q.w)), $(_uz_p7(q.x)), $(_uz_p7(q.y)), $(_uz_p7(q.z)))")
    haskey(tracks, "scale") ? _uz_prop!(node, _uz_vec3_samples("xformOp:scale", tracks["scale"], fps)) :
        _uz_prop!(node, "float3 xformOp:scale = ($(_uz_p7(s.x)), $(_uz_p7(s.y)), $(_uz_p7(s.z)))")
    if pivot === nothing
        _uz_prop!(node, "uniform token[] xformOpOrder = [\"xformOp:translate\", \"xformOp:orient\", \"xformOp:scale\"]")
    else
        _uz_prop!(node, "uniform token[] xformOpOrder = [\"xformOp:translate\", \"xformOp:translate:pivot\", \"xformOp:orient\", \"xformOp:scale\", \"!invert!xformOp:translate:pivot\"]")
    end
    return node
end

function _uz_xform(w::_UZExport, obj)
    node = _UZNode(_uz_name!(w, obj), "Xform")
    return _uz_transform!(w, node, obj)
end

# ---- geometry (buildMeshNode, USDZExporter.js:780) ----

# toPrecision(7) of the Float32 value, as the Float32Array holds it.
function _uz_write_p7f(io::IO, x::Float64, buf::Vector{UInt8})
    return _usd_write_p7(io, _uz_finite(Float64(Float32(x))), buf)
end

const _UZ_SEP = codeunits(", ")

# buildVector3Array, written to io between `head` and "]".
function _uz_vec3_prop(head::String, data::AbstractVector{<:Real}, n::Int, what::String, buf::Vector{UInt8})
    io = IOBuffer(sizehint=ncodeunits(head) + 32 * max(n, 1))
    write(io, head)
    if isempty(data)                                            # three.js: "Normals missing."
        for i in 1:n
            i > 1 && write(io, _UZ_SEP)
            write(io, "(0, 0, 0)")
        end
    else
        length(data) % 3 == 0 || _uz_error("the geometry's $what has $(length(data)) values, not three per vertex")
        for i in 0:(length(data) ÷ 3 - 1)
            i > 0 && write(io, _UZ_SEP)
            write(io, UInt8('('))
            _uz_write_p7f(io, Float64(data[3i + 1]), buf); write(io, _UZ_SEP)
            _uz_write_p7f(io, Float64(data[3i + 2]), buf); write(io, _UZ_SEP)
            _uz_write_p7f(io, Float64(data[3i + 3]), buf)
            write(io, UInt8(')'))
        end
    end
    write(io, UInt8(']'))
    return String(take!(io))
end

# buildVector2Array: v is written as 1 - Number(v.toPrecision(7)), by
# Number::toString.
function _uz_vec2_prop(head::String, data::AbstractVector{<:Real}, what::String, buf::Vector{UInt8})
    length(data) % 2 == 0 || _uz_error("the geometry's $what has $(length(data)) values, not two per vertex")
    io = IOBuffer(sizehint=ncodeunits(head) + 24 * length(data))
    write(io, head)
    for i in 0:(length(data) ÷ 2 - 1)
        i > 0 && write(io, _UZ_SEP)
        write(io, UInt8('('))
        _uz_write_p7f(io, Float64(data[2i + 1]), buf)
        write(io, _UZ_SEP)
        # The y digits go to a scratch stream: only their value is written.
        v = 1 - _usd_write_p7(devnull, _uz_finite(Float64(Float32(data[2i + 2]))), buf)
        _usd_write_num(io, v, buf)
        write(io, UInt8(')'))
    end
    write(io, UInt8(']'))
    return String(take!(io))
end

function _uz_check_geometry(g)
    g isa BufferGeometry || _uz_error("a mesh's geometry is a $(typeof(g)), not a BufferGeometry")
    n = length(g.positions)
    n % 3 == 0 || _uz_error("the geometry has $n position values, not three per vertex")
    all(isfinite, g.positions) || _uz_error("the geometry has positions that are not finite")
    length(g.indices) % 3 == 0 || _uz_error("the geometry has $(length(g.indices)) indices, not three per triangle")
    nv = n ÷ 3
    for i in g.indices
        1 <= i <= nv || _uz_error("the geometry's index $i is outside its $nv vertices")
    end
    return nv
end

function _uz_mesh_node(w::_UZExport, g::BufferGeometry, materials=nothing)
    nv = _uz_check_geometry(g)
    buf = w.digits
    node = _UZNode("Geometry", "Mesh")
    # A geometry without indices is a triangle list of its vertices
    # (buildMeshVertexCount / buildMeshVertexIndices, USDZExporter.js:871-911).
    indexed = !isempty(g.indices)
    indexed || nv % 3 == 0 || _uz_error("the geometry has no indices and $nv vertices, not three per triangle")
    nt = indexed ? length(g.indices) ÷ 3 : nv ÷ 3
    io = IOBuffer(sizehint=32 + 3nt)
    write(io, "int[] faceVertexCounts = [")
    for i in 1:nt
        i > 1 && write(io, _UZ_SEP)
        write(io, UInt8('3'))
    end
    write(io, UInt8(']'))
    _uz_prop!(node, String(take!(io)))
    io = IOBuffer(sizehint=32 + 8 * 3nt)
    write(io, "int[] faceVertexIndices = [")
    for k in 1:(3nt)
        k > 1 && write(io, _UZ_SEP)
        _usd_write_int(io, indexed ? g.indices[k] - 1 : k - 1, buf)
    end
    write(io, UInt8(']'))
    _uz_prop!(node, String(take!(io)))
    _uz_prop!(node, _uz_vec3_prop("normal3f[] normals = [", g.normals, nv, "normals", buf), ["interpolation = \"vertex\""])
    _uz_prop!(node, _uz_vec3_prop("point3f[] points = [", g.positions, nv, "positions", buf))
    isempty(g.uvs) || _uz_prop!(node, _uz_vec2_prop("texCoord2f[] primvars:st = [", g.uvs, "uvs", buf), ["interpolation = \"vertex\""])
    if haskey(g.attributes, :uv2)
        a = g.attributes[:uv2]
        a.item_size == 2 || _uz_error("the geometry's :uv2 attribute has item size $(a.item_size), not 2")
        _uz_prop!(node, _uz_vec2_prop("texCoord2f[] primvars:st1 = [", a.data, ":uv2", buf), ["interpolation = \"vertex\""])
    end
    if haskey(g.attributes, :color)
        a = g.attributes[:color]
        a.item_size >= 3 || _uz_error("the geometry's :color attribute has item size $(a.item_size)")
        d = a.data
        rgb = a.item_size == 3 ? d : Float64[d[a.item_size * i + j] for i in 0:(length(d) ÷ a.item_size - 1) for j in 1:3]
        _uz_prop!(node, _uz_vec3_prop("color3f[] primvars:displayColor = [", rgb, nv, ":color", buf), ["interpolation = \"vertex\""])
    end
    _uz_prop!(node, "uniform token subdivisionScheme = \"none\"")
    if materials !== nothing
        for (i, (start, count, mi)) in enumerate(g.groups)
            0 <= mi < length(materials) || continue
            first_face = start - 1
            last_face = min(first_face + count, nt)
            sub = _UZNode("subset_$(i - 1)", "GeomSubset")
            _uz_meta!(sub, "prepend apiSchemas", "[\"MaterialBindingAPI\"]")
            _uz_prop!(sub, "uniform token elementType = \"face\"")
            _uz_prop!(sub, "uniform token familyName = \"materialBind\"")
            _uz_prop!(sub, "int[] indices = [$(join(first_face:(last_face - 1), ", "))]")
            _uz_prop!(sub, "rel material:binding = </Materials/Material_$(w.material_ids[materials[mi + 1]])>")
            push!(node.children, sub)
        end
    end
    return node
end

function _uz_add_file!(w::_UZExport, name::String, bytes::Vector{UInt8})
    push!(w.files, name => bytes)
    push!(w.file_names, name)
end

# buildNode (USDZExporter.js:561).
function _uz_node!(w::_UZExport, obj, parent::_UZNode)
    (w.only_visible && !is_visible(obj)) && return
    node = if obj isa Union{Mesh,SkinnedMesh,InstancedMesh}
        mats = obj.material isa AbstractVector ? collect(obj.material) : [obj.material]
        isempty(mats) && _uz_error("mesh $(repr(obj.name)) has no material")
        for m in mats
            m isa AbstractMaterial || _uz_error("mesh $(repr(obj.name)) has a material of type $(typeof(m))")
            if !haskey(w.material_ids, m)
                _uz_id!(w.material_ids, m)
                push!(w.materials, m)
            end
        end
        g = obj.geometry
        _uz_check_geometry(g)
        n = _uz_xform(w, obj)
        if length(mats) == 1
            # A one-material array references the geometry layer too, so it is
            # written (three.js writes it only for a material that is not an
            # array, USDZExporter.js:594, leaving the reference dangling).
            gid = _uz_id!(w.geometry_ids, g)
            file = "geometries/Geometry_$gid.usda"
            if !(file in w.file_names)
                geo = _UZNode("Geometry")
                push!(geo.children, _uz_mesh_node(w, g))
                io = IOBuffer()
                write(io, _uz_header(), UInt8('\n'))
                _uz_write_node(io, geo)
                _uz_add_file!(w, file, take!(io))
            end
            _uz_meta!(n, "prepend references", "@./$file@</Geometry>")
            _uz_meta!(n, "prepend apiSchemas", "[\"MaterialBindingAPI\"]")
            _uz_prop!(n, "rel material:binding = </Materials/Material_$(w.material_ids[mats[1]])>")
        else
            push!(n.children, _uz_mesh_node(w, g, mats))
        end
        n
    elseif obj isa AbstractCamera
        _uz_camera(w, obj)
    else
        _uz_xform(w, obj)
    end
    push!(parent.children, node)
    for c in get_children(obj)
        _uz_node!(w, c, node)
    end
end

# buildCamera (USDZExporter.js:1387).
function _uz_camera(w::_UZExport, cam)
    node = _UZNode(_uz_name!(w, cam), "Camera")
    _uz_transform!(w, node, cam)
    ortho = cam isa OrthographicCamera
    ortho || cam isa PerspectiveCamera || _uz_error("cameras of type $(typeof(cam)) are not exported")
    _uz_prop!(node, "token projection = \"$(ortho ? "orthographic" : "perspective")\"")
    _uz_prop!(node, "float2 clippingRange = ($(_uz_p7(cam.near)), $(_uz_p7(cam.far)))")
    if ortho
        _uz_prop!(node, "float horizontalAperture = $(_uz_p7((abs(cam.left) + abs(cam.right)) * 10))")
        _uz_prop!(node, "float verticalAperture = $(_uz_p7((abs(cam.top) + abs(cam.bottom)) * 10))")
    else
        _uz_prop!(node, "float horizontalAperture = $(_uz_p7(get_film_width(cam)))")
        _uz_prop!(node, "float verticalAperture = $(_uz_p7(get_film_height(cam)))")
        # getFocalLength: 0.5 * filmHeight / tan(DEG2RAD * 0.5 * fov), fov in degrees.
        fov_deg = rad2deg(cam.fov)
        _uz_prop!(node, "float focalLength = $(_uz_p7(0.5 * get_film_height(cam) / tan(π / 180 * 0.5 * fov_deg)))")
        _uz_prop!(node, "float focusDistance = $(_uz_p7(cam.focus))")
    end
    return node
end

# ---- materials (buildMaterial, USDZExporter.js:981) ----

const _UZ_WRAP = Dict(:repeat => "repeat", :clamp => "clamp", :mirror => "mirror")

_uz_color(c) = "($(_uz_num(c.r)), $(_uz_num(c.g)), $(_uz_num(c.b)))"
_uz_color4(c, a) = "($(_uz_num(c.r)), $(_uz_num(c.g)), $(_uz_num(c.b)), $(_uz_num(a)))"

function _uz_texture_nodes!(w::_UZExport, mat_node::_UZNode, mid::Int, m, tex, map_type::String, color)
    tex isa Texture || _uz_error("the $map_type map is a $(typeof(tex)), not a Texture")
    sid = _uz_id!(w.source_ids, tex.data)
    tid = _uz_id!(w.texture_ids, tex)
    # Diff3D textures hold their rows top first, three.js's flipY = true.
    file_id = "$(sid)_true"
    i = findfirst(p -> p.first == file_id, w.textures)
    i === nothing ? push!(w.textures, file_id => tex) : (w.textures[i] = file_id => tex)
    uv = tex.tex_coord > 0 ? "st$(tex.tex_coord)" : "st"
    rx, ry = tex.repeat.x, tex.repeat.y
    ox, oy = tex.offset.x, tex.offset.y
    rot = tex.rotation
    all(isfinite, (rx, ry, ox, oy, rot)) || _uz_error("the $map_type map has a transform that is not finite")
    xr, yr = sin(rot), cos(rot)
    oy = 1 - oy - ry
    if w.quick_look
        ox = ox / rx
        oy = oy / ry
        ox += xr / rx
        oy += yr - 1
    else
        ox += xr * rx
        oy += (1 - yr) * ry
    end
    base = "/Materials/Material_$mid"
    reader = _UZNode("PrimvarReader_$map_type", "Shader")
    _uz_prop!(reader, "uniform token info:id = \"UsdPrimvarReader_float2\"")
    _uz_prop!(reader, "float2 inputs:fallback = (0.0, 0.0)")
    _uz_prop!(reader, "string inputs:varname = \"$uv\"")
    _uz_prop!(reader, "float2 outputs:result")
    xf = _UZNode("Transform2d_$map_type", "Shader")
    _uz_prop!(xf, "uniform token info:id = \"UsdTransform2d\"")
    _uz_prop!(xf, "float2 inputs:in.connect = <$base/PrimvarReader_$map_type.outputs:result>")
    _uz_prop!(xf, "float inputs:rotation = $(_usd_to_fixed(rot * (180 / Float64(π)), 7))")
    _uz_prop!(xf, "float2 inputs:scale = ($(_uz_num(rx)), $(_uz_num(ry)))")
    _uz_prop!(xf, "float2 inputs:translation = ($(_uz_num(ox)), $(_uz_num(oy)))")
    _uz_prop!(xf, "float2 outputs:result")
    tn = _UZNode("Texture_$(tid)_$map_type", "Shader")
    _uz_prop!(tn, "uniform token info:id = \"UsdUVTexture\"")
    _uz_prop!(tn, "asset inputs:file = @textures/Texture_$file_id.png@")
    _uz_prop!(tn, "float2 inputs:st.connect = <$base/Transform2d_$map_type.outputs:result>")
    color === nothing || _uz_prop!(tn, "float4 inputs:scale = $(_uz_color4(color, map_type == "diffuse" ? _uz_get(m, :opacity, 1.0) : 1.0))")
    if map_type == "normal"
        s = Float64(m.normal_scale isa Real ? m.normal_scale : m.normal_scale.x)
        _uz_prop!(tn, "float4 inputs:scale = ($(_uz_num(2 * s)), $(_uz_num(2 * s)), 2, 1)")
        _uz_prop!(tn, "float4 inputs:bias = ($(_uz_num(-s)), $(_uz_num(-s)), -1, 0)")
    end
    _uz_prop!(tn, "token inputs:sourceColorSpace = \"$(tex.colorspace === :srgb ? "sRGB" : "raw")\"")
    _uz_prop!(tn, "token inputs:wrapS = \"$(get(_UZ_WRAP, tex.wrap_s, "repeat"))\"")
    _uz_prop!(tn, "token inputs:wrapT = \"$(get(_UZ_WRAP, tex.wrap_t, "repeat"))\"")
    for o in ("float outputs:r", "float outputs:g", "float outputs:b", "float3 outputs:rgb")
        _uz_prop!(tn, o)
    end
    (_uz_get(m, :transparent, false) || _uz_get(m, :alpha_test, 0.0) > 0) && _uz_prop!(tn, "float outputs:a")
    append!(mat_node.children, (reader, xf, tn))
    return tid
end

function _uz_material(w::_UZExport, m)
    mid = w.material_ids[m]
    node = _UZNode("Material_$mid", "Material")
    ps = _UZNode("PreviewSurface", "Shader")
    _uz_prop!(ps, "uniform token info:id = \"UsdPreviewSurface\"")
    base = "/Materials/Material_$mid"
    gray(v) = Color3(Float64(v), Float64(v), Float64(v))
    map = _uz_get(m, :map)
    color = _uz_get(m, :color, Color3(1.0, 1.0, 1.0))
    if map !== nothing
        tid = _uz_id!(w.texture_ids, map)
        _uz_prop!(ps, "color3f inputs:diffuseColor.connect = <$base/Texture_$(tid)_diffuse.outputs:rgb>")
        if _uz_get(m, :transparent, false)
            _uz_prop!(ps, "float inputs:opacity.connect = <$base/Texture_$(tid)_diffuse.outputs:a>")
        elseif _uz_get(m, :alpha_test, 0.0) > 0
            _uz_prop!(ps, "float inputs:opacity.connect = <$base/Texture_$(tid)_diffuse.outputs:a>")
            _uz_prop!(ps, "float inputs:opacityThreshold = $(_uz_num(m.alpha_test))")
        end
        _uz_texture_nodes!(w, node, mid, m, map, "diffuse", color)
    else
        _uz_prop!(ps, "color3f inputs:diffuseColor = $(_uz_color(color))")
    end
    emissive = _uz_get(m, :emissive)
    if emissive !== nothing
        k = Float64(_uz_get(m, :emissive_intensity, 1.0))
        emap = _uz_get(m, :emissive_map)
        if emap !== nothing
            tid = _uz_id!(w.texture_ids, emap)
            _uz_prop!(ps, "color3f inputs:emissiveColor.connect = <$base/Texture_$(tid)_emissive.outputs:rgb>")
            _uz_texture_nodes!(w, node, mid, m, emap, "emissive", Color3(emissive.r * k, emissive.g * k, emissive.b * k))
        elseif color_hex(emissive) > 0
            _uz_prop!(ps, "color3f inputs:emissiveColor = $(_uz_color(emissive))")
        end
    end
    nmap = _uz_get(m, :normal_map)
    if nmap !== nothing
        tid = _uz_id!(w.texture_ids, nmap)
        _uz_prop!(ps, "normal3f inputs:normal.connect = <$base/Texture_$(tid)_normal.outputs:rgb>")
        _uz_texture_nodes!(w, node, mid, m, nmap, "normal", nothing)
    end
    ao = _uz_get(m, :ao_map)
    if ao !== nothing
        tid = _uz_id!(w.texture_ids, ao)
        _uz_prop!(ps, "float inputs:occlusion.connect = <$base/Texture_$(tid)_occlusion.outputs:r>")
        _uz_texture_nodes!(w, node, mid, m, ao, "occlusion", gray(_uz_get(m, :ao_map_intensity, 1.0)))
    end
    roughness = Float64(_uz_get(m, :roughness, 1.0))
    rmap = _uz_get(m, :roughness_map)
    if rmap !== nothing
        tid = _uz_id!(w.texture_ids, rmap)
        _uz_prop!(ps, "float inputs:roughness.connect = <$base/Texture_$(tid)_roughness.outputs:g>")
        _uz_texture_nodes!(w, node, mid, m, rmap, "roughness", gray(roughness))
    else
        _uz_prop!(ps, "float inputs:roughness = $(_uz_num(roughness))")
    end
    metalness = Float64(_uz_get(m, :metalness, 0.0))
    mmap = _uz_get(m, :metalness_map)
    if mmap !== nothing
        tid = _uz_id!(w.texture_ids, mmap)
        _uz_prop!(ps, "float inputs:metallic.connect = <$base/Texture_$(tid)_metallic.outputs:b>")
        _uz_texture_nodes!(w, node, mid, m, mmap, "metallic", gray(metalness))
    else
        _uz_prop!(ps, "float inputs:metallic = $(_uz_num(metalness))")
    end
    amap = _uz_get(m, :alpha_map)
    if amap !== nothing
        tid = _uz_id!(w.texture_ids, amap)
        _uz_prop!(ps, "float inputs:opacity.connect = <$base/Texture_$(tid)_opacity.outputs:r>")
        _uz_prop!(ps, "float inputs:opacityThreshold = 0.0001")
        _uz_texture_nodes!(w, node, mid, m, amap, "opacity", nothing)
    else
        _uz_prop!(ps, "float inputs:opacity = $(_uz_num(_uz_get(m, :opacity, 1.0)))")
    end
    if m isa MeshPhysicalMaterial
        cmap = m.clearcoat_map
        if cmap !== nothing
            tid = _uz_id!(w.texture_ids, cmap)
            _uz_prop!(ps, "float inputs:clearcoat.connect = <$base/Texture_$(tid)_clearcoat.outputs:r>")
            _uz_texture_nodes!(w, node, mid, m, cmap, "clearcoat", gray(m.clearcoat))
        else
            _uz_prop!(ps, "float inputs:clearcoat = $(_uz_num(m.clearcoat))")
        end
        crmap = m.clearcoat_roughness_map
        if crmap !== nothing
            tid = _uz_id!(w.texture_ids, crmap)
            _uz_prop!(ps, "float inputs:clearcoatRoughness.connect = <$base/Texture_$(tid)_clearcoatRoughness.outputs:g>")
            _uz_texture_nodes!(w, node, mid, m, crmap, "clearcoatRoughness", gray(m.clearcoat_roughness))
        else
            _uz_prop!(ps, "float inputs:clearcoatRoughness = $(_uz_num(m.clearcoat_roughness))")
        end
        _uz_prop!(ps, "float inputs:ior = $(_uz_num(m.ior))")
    end
    _uz_prop!(ps, "int inputs:useSpecularWorkflow = 0")
    _uz_prop!(ps, "token outputs:surface")
    push!(node.children, ps)
    _uz_prop!(node, "token outputs:surface.connect = <$base/PreviewSurface.outputs:surface>")
    return node
end

# ---- textures (imageToCanvas and canvas.toBlob, USDZExporter.js:393) ----

# The image as 8-bit PNG data: values clamped to [0, 1] as a canvas stores
# them, scaled down by area averaging when its larger side exceeds
# `max_size` (to floor(side * scale) pixels, as the canvas size is set, and
# at least one, where a browser canvas of zero width yields no image), and
# flipped vertically as three.js draws a flipY texture.
function _uz_texture_png(tex::Texture, max_size::Int)
    img = tex.data
    H, W, C = size(img)
    (H > 0 && W > 0) || _uz_error("a texture has an empty image")
    all(x -> !isnan(x), img) || _uz_error("a texture's image holds NaN")
    scale = max_size / max(H, W)
    if scale < 1
        h = max(1, floor(Int, H * scale))
        wd = max(1, floor(Int, W * scale))
        out = zeros(Float64, h, wd, C)
        sy, sx = H / h, W / wd
        for c in 1:C, j in 1:wd, i in 1:h
            y0, y1 = (i - 1) * sy, i * sy
            x0, x1 = (j - 1) * sx, j * sx
            acc = 0.0
            for yy in (floor(Int, y0) + 1):min(H, ceil(Int, y1)), xx in (floor(Int, x0) + 1):min(W, ceil(Int, x1))
                wy = min(y1, yy) - max(y0, yy - 1)
                wx = min(x1, xx) - max(x0, xx - 1)
                acc += wy * wx * clamp(img[yy, xx, c], 0.0, 1.0)
            end
            out[i, j, c] = acc / (sy * sx)
        end
        img = out
    else
        img = clamp.(img, 0.0, 1.0)
    end
    return _png_encode_bytes(img; flip_rows=true)
end

# ---- the archive ----

# A stored zip whose every entry's data starts on a 64-byte boundary, as
# the USDZ format requires: padding goes in an extra field (id 12345, as
# three.js writes it, USDZExporter.js:318). Entries carry the DOS date
# 1980-01-01, so equal scenes give equal bytes (three.js stamps the time of
# export).
function _uz_zip(files::Vector{Pair{String,Vector{UInt8}}})
    # Each entry costs its data, two headers with its name and at most 127
    # padding bytes.
    io = IOBuffer(sizehint=sum((length(d) + 2 * ncodeunits(n) + 256 for (n, d) in files); init=64))
    central = IOBuffer()
    le16(x) = write(io, htol(UInt16(x)))
    le32(x) = write(io, htol(UInt32(x)))
    for (name, data) in files
        n = codeunits(name)
        offset = position(io)
        offset + 30 + length(n) + 64 + length(data) < typemax(UInt32) ||
            _uz_error("the archive is too large for a zip without zip64")
        start = offset + 30 + length(n)
        pad = mod(-start, 64)
        extra = pad == 0 ? UInt8[] : (pad < 4 && (pad += 64);
                                      vcat(reinterpret(UInt8, [htol(UInt16(12345)), htol(UInt16(pad - 4))]), zeros(UInt8, pad - 4)))
        crc = _crc32(data)
        le32(0x04034b50); le16(10); le16(0); le16(0); le16(0); le16(0x0021)
        le32(crc); le32(length(data)); le32(length(data)); le16(length(n)); le16(length(extra))
        write(io, n, extra, data)
        for x in (UInt32(0x02014b50), UInt16(10), UInt16(10), UInt16(0), UInt16(0), UInt16(0), UInt16(0x0021),
                  crc, UInt32(length(data)), UInt32(length(data)), UInt16(length(n)), UInt16(0), UInt16(0),
                  UInt16(0), UInt16(0), UInt32(0), UInt32(offset))
            write(central, htol(x))
        end
        write(central, n)
    end
    length(files) < typemax(UInt16) || _uz_error("too many entries for a zip archive")
    cd = take!(central)
    start = position(io)
    write(io, cd)
    le32(0x06054b50); le16(0); le16(0); le16(length(files)); le16(length(files))
    le32(length(cd)); le32(start); le16(0)
    return take!(io)
end

# A name-based track as buildAnimationTracks reads it (USDZExporter.js:463-487):
# the node PropertyBinding.findNode finds under the exported scene and the
# property name; tracks of other properties and of nodes it does not find are
# skipped, as three.js skips them. Names with an object or a property index,
# whose values three.js would write to the node's own position, quaternion
# or scale, and value types that do not fit raise.
function _uz_named_track(root, t::NamedKeyframeTrack)
    parts = parse_track_name(t.name)
    parts.property_name in ("position", "quaternion", "scale") || return nothing
    target = find_node(root, parts.node_name)
    target === nothing && return nothing
    (parts.object_name === nothing && parts.property_index === nothing) || throw(ArgumentError(
        "save_usdz: three.js would write the track $(repr(t.name)) to the node's own " *
        "$(parts.property_name); bind its clip with clip_bind to animate what it names"))
    want = parts.property_name == "quaternion" ? :quaternion : :vector
    t.value_type === want || throw(ArgumentError(
        "save_usdz: the track $(repr(t.name)) holds $(t.value_type) values, not $want values"))
    return _named_typed_track(t, target, Symbol(parts.property_name), 0, "")
end

# buildAnimationTracks (USDZExporter.js:463): position, quaternion and scale
# tracks of the clips whose target is in the exported subtree; a later track
# of a channel replaces an earlier one.
function _uz_tracks(root, clips)
    inside = IdDict{Any,Bool}()
    stack = Any[root]
    while !isempty(stack)
        o = pop!(stack)
        inside[o] = true
        append!(stack, get_children(o))
    end
    out = IdDict{Any,Dict{String,Any}}()
    for clip in clips, t in clip.tracks
        if t isa NamedKeyframeTrack
            t = _uz_named_track(root, t)
            t === nothing && continue
        end
        prop = if t isa QuaternionKeyframeTrack && _rotation_track_property(t.property)
            "quaternion"
        elseif t isa KeyframeTrack && t.property in (:position, :scale)
            String(t.property)
        else
            continue
        end
        haskey(inside, t.target) || continue
        isempty(t.times) && continue
        get!(() -> Dict{String,Any}(), out, t.target)[prop] = t
    end
    return out
end

"""
    save_usdz(path, scene; animations=AnimationClip[], animation_frame_rate=60,
              include_anchoring_properties=true, anchoring_type="plane",
              plane_anchoring_alignment="horizontal", only_visible=true,
              quick_look_compatible=false, max_texture_size=1024) -> path

Write `scene` as a USDZ archive, as three.js r186 `USDZExporter.parseAsync`
does: a `model.usda` root layer (`Root/Scenes/Scene`, Y up, metres) with an
`Xform` per object (its local matrix as `xformOp:transform`, or translate /
orient / scale ops with time samples for the objects animated by
`animations`, at `animation_frame_rate` time codes per second), a `Camera`
per perspective or orthographic camera (clipping range, apertures, focal
length and focus distance), and a `Materials` scope of `UsdPreviewSurface`
materials; then one `geometries/Geometry_N.usda` layer per geometry of a
single-material mesh (a multi-material mesh holds its geometry inline with a
`GeomSubset` per group), and `textures/Texture_N_true.png` per image.

The scene's own transform is written unless it is a [`Scene`](@ref); a
`Scene` contributes its children. Meshes write positions, normals, `uvs` as
`primvars:st` (v flipped), the `:uv2` attribute as `primvars:st1`, the
`:color` attribute as `primvars:displayColor`, and triangle indices (a
geometry without indices as a list of its vertices' triangles);
materials write colour, emissive (with `emissive_intensity`), roughness,
metalness, opacity, alpha test, and for [`MeshPhysicalMaterial`](@ref)
clearcoat, clearcoat roughness and ior, with the map, emissive, normal,
ambient occlusion, roughness, metalness, alpha, clearcoat and clearcoat
roughness maps as `UsdUVTexture` shaders (texture offset, repeat, rotation
and wrap modes through `UsdTransform2d`; `quick_look_compatible` applies
three.js's QuickLook correction). Colours are written as the linear values
the materials hold, as three.js writes them (USD's default colour space);
[`parse_usd`](@ref) reads them back unchanged, while three.js's USDLoader
reads them as sRGB and so darkens them on a round trip. Hidden objects are left out unless
`only_visible=false`; `include_anchoring_properties` writes the AR anchoring
type and plane alignment on the scene prim. Animated channels are
`KeyframeTrack`s of `:position` and `:scale` and `QuaternionKeyframeTrack`s of
`:rotation` or `:quaternion` whose target is in `scene`, and name-based
[`NamedKeyframeTrack`](@ref)s `"node.position"`, `"node.quaternion"` and
`"node.scale"` whose node `find_node(scene, node)` finds, as three.js reads
track names; other tracks are not written, as in three.js. A name-based
track of those properties with an object or a property index in its name
(three.js would write it to the node's own transform) or with values of
another type raises `ArgumentError`.

Every entry is stored uncompressed and starts on a 64-byte boundary.
Differences from three.js: the creator in
the layer metadata is Diff3D; ids in prim and file names count from 0 per
export; textures are always PNG, drawn from the texture's data clamped to
[0, 1], and scaled down by area averaging (a browser canvas filters
differently) when larger than `max_texture_size`; a mesh with a one-element
material vector references a geometry layer that is written (three.js leaves
the reference dangling); a camera aimed by its `target` is written with that
aim; entries are dated 1980-01-01 rather than the time of export. As in three.js, double-sided materials
are written single-sided and negative scales as they are (USDZ supports
neither). Raises `ArgumentError` for a value to be written that is not
finite (a transform, vertex attribute, material or camera value, or a
vertex attribute past the Float32 range USDZ stores), an image holding NaN,
geometry indices outside the vertices, a mesh without a material, a camera
whose target is its position, or options out of range.
"""
function save_usdz(path::AbstractString, scene::AbstractObject3D;
                   animations::AbstractVector{AnimationClip}=AnimationClip[],
                   animation_frame_rate::Real=60,
                   include_anchoring_properties::Bool=true,
                   anchoring_type::AbstractString="plane",
                   plane_anchoring_alignment::AbstractString="horizontal",
                   only_visible::Bool=true,
                   quick_look_compatible::Bool=false,
                   max_texture_size::Integer=1024)
    fps = Float64(animation_frame_rate)
    (isfinite(fps) && fps > 0) || _uz_error("animation_frame_rate must be positive and finite, got $animation_frame_rate")
    max_texture_size >= 1 || _uz_error("max_texture_size must be at least 1, got $max_texture_size")
    for s in (anchoring_type, plane_anchoring_alignment)
        occursin(r"\A[A-Za-z0-9_]*\z", s) || _uz_error("anchoring tokens are letters, digits and underscores, got $(repr(s))")
    end
    w = _UZExport(Pair{String,Vector{UInt8}}[], Set{String}(), Set{String}(), Any[], IdDict{Any,Int}(),
                  IdDict{Any,Int}(), IdDict{Any,Int}(), IdDict{Any,Int}(), Pair{String,Any}[],
                  _uz_tracks(scene, animations), String(anchoring_type), String(plane_anchoring_alignment),
                  include_anchoring_properties, only_visible, quick_look_compatible, Int(max_texture_size), fps,
                  Vector{UInt8}(undef, 32))
    root = _UZNode("Root", "Xform")
    scenes = _UZNode("Scenes", "Scope")
    _uz_meta!(scenes, "kind", "\"sceneLibrary\"")
    push!(root.children, scenes)
    sn = _UZNode("Scene", "Xform")
    _uz_meta!(sn, "customData", ["bool preliminary_collidesWithEnvironment = 0", "string sceneName = \"Scene\""])
    _uz_meta!(sn, "sceneName", "\"Scene\"")
    if include_anchoring_properties
        _uz_prop!(sn, "token preliminary:anchoring:type = \"$(w.anchoring_type)\"")
        _uz_prop!(sn, "token preliminary:planeAnchoring:alignment = \"$(w.alignment)\"")
    end
    push!(scenes.children, sn)
    if scene isa Scene
        for c in get_children(scene)
            _uz_node!(w, c, sn)
        end
    else
        _uz_node!(w, scene, sn)
    end
    mats = _UZNode("Materials")
    for m in w.materials
        push!(mats.children, _uz_material(w, m))
    end
    time_range = isempty(w.tracks) ? nothing :
        (fps, maximum((Float64(c.duration) for c in animations); init=0.0) * fps)
    io = IOBuffer()
    write(io, _uz_header(time_range), UInt8('\n'))
    _uz_write_node(io, root)
    write(io, "\n\n")
    _uz_write_node(io, mats)
    files = Pair{String,Vector{UInt8}}["model.usda" => take!(io)]
    append!(files, w.files)
    for (id, tex) in w.textures
        push!(files, "textures/Texture_$id.png" => _uz_texture_png(tex, w.max_texture_size))
    end
    write(path, _uz_zip(files))
    return path
end
