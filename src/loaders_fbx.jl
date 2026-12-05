# --------------------------------------------------------------------------
# FBX loader (three.js r186 examples/jsm/loaders/FBXLoader.js): the binary
# and ASCII readers build the node tree FBXLoader calls FBXTree, which the
# scene, geometry, material and animation builders below read.
# --------------------------------------------------------------------------

@noinline _fbx_error(msg::AbstractString) = throw(ArgumentError("FBX: " * msg))

# Nesting of FBX nodes beyond this depth raises (each level is a recursive
# call; real files nest about six levels).
const _FBX_MAX_DEPTH = 512

# ========================== FBXTree values ==========================
# FBXTree is a tree of plain JavaScript objects whose keys are added as the
# readers meet them; the builders look keys up by name, iterate them in
# JavaScript order (array-index keys first, ascending, then the rest in
# insertion order) and copy whole objects between nodes. _FBXObj is such an
# object. Values are: _FBXObj, String, Bool, Int64 (FBX integer properties
# and ids; three.js reads 64-bit integers as doubles and so rounds values
# beyond 2^53, which Diff3D keeps exact), Float64, typed numeric vectors
# (binary arrays), Vector{Float64} (ASCII arrays, NaN where parseFloat
# fails), Vector{Any} (property lists, connections, PoseNode lists) and
# _FBXBuffer (raw `R` properties, an ArrayBuffer in three.js).

struct _JSUndefined end
const _JS_UNDEF = _JSUndefined()    # a key that is present with the value undefined

struct _FBXBuffer
    data::Vector{UInt8}
end

mutable struct _FBXObj
    keys::Vector{String}
    vals::Vector{Any}
    index::Dict{String,Int}
end
_FBXObj() = _FBXObj(String[], Any[], Dict{String,Int}())

function _fbx_set!(o::_FBXObj, key::String, value)
    i = get(o.index, key, 0)
    if i == 0
        push!(o.keys, key)
        push!(o.vals, value)
        o.index[key] = length(o.keys)
    else
        o.vals[i] = value
    end
    return value
end

# The value at `key`, or `nothing` when the key is missing or undefined.
function _fbx_get(o::_FBXObj, key::String)
    i = get(o.index, key, 0)
    i == 0 && return nothing
    v = o.vals[i]
    return v === _JS_UNDEF ? nothing : v
end
_fbx_get(::Any, ::String) = nothing
_fbx_has(o::_FBXObj, key::String) = haskey(o.index, key)
_fbx_has(::Any, ::String) = false

# Keys in JavaScript property order (OrdinaryOwnPropertyKeys).
_fbx_keys(o::_FBXObj) = _js_key_order(o.keys)

# Number.prototype.toString for a double (property keys of non-integer ids).
function _fbx_js_number_string(x::Float64)
    isnan(x) && return "NaN"
    x == 0 && return "0"
    isinf(x) && return x > 0 ? "Infinity" : "-Infinity"
    sign = x < 0 ? "-" : ""
    s = string(abs(x))                     # shortest round-trip digits
    mant, ex = occursin('e', s) ? split(s, 'e') : (s, "0")
    e = parse(Int, ex)
    ip, fp = occursin('.', mant) ? split(mant, '.') : (mant, "")
    digits = ip * fp
    point = length(ip) + e                 # decimal point after `point` digits
    lead = findfirst(!=('0'), digits)
    point -= lead - 1
    digits = rstrip(digits[lead:end], '0')
    k = length(digits)
    n = point
    body = if k <= n <= 21
        digits * "0"^(n - k)
    elseif 0 < n <= 21
        digits[1:n] * "." * digits[(n + 1):end]
    elseif -6 < n <= 0
        "0." * "0"^(-n) * digits
    else
        exp = n - 1
        es = (exp < 0 ? "-" : "+") * string(abs(exp))
        k == 1 ? digits * "e" * es : digits[1:1] * "." * digits[2:end] * "e" * es
    end
    return sign * body
end

# ToPropertyKey of a JavaScript value used as a key (`node[subNode.id]`).
_fbx_key(v::Int64) = string(v)
_fbx_key(v::Float64) = isinteger(v) && abs(v) < 2.0^63 ? string(Int64(v)) == "-0" ? "0" :
                       _fbx_js_number_string(v) : _fbx_js_number_string(v)
_fbx_key(v::String) = v
_fbx_key(::Nothing) = "undefined"
_fbx_key(::_JSUndefined) = "undefined"
_fbx_key(v::Bool) = v ? "true" : "false"

# typeof v === 'number'
_fbx_isnumber(v) = v isa Real && !(v isa Bool)

# TextDecoder('utf-8').decode: a leading BOM is dropped and malformed
# sequences become U+FFFD.
function _fbx_decode_text(bytes::AbstractVector{UInt8})
    s = String(_has_utf8_bom(bytes) ? bytes[4:end] : bytes[1:end])
    return isvalid(s) ? s : _utf8_replace_invalid(s)
end

# ========================== Binary reader ==========================
# BinaryParser and BinaryReader (FBXLoader.js:3786-4348). Reads past the end
# of the buffer, which raise RangeError in three.js, raise ArgumentError.

mutable struct _FBXReader
    data::Vector{UInt8}
    offset::Int          # 0-based, as BinaryReader.offset
    inflated::Int        # bytes produced by compressed arrays so far
    inflate_budget::Int
    depth::Int
end

@inline function _fbx_need(r::_FBXReader, n::Integer)
    (n >= 0 && r.offset + n <= length(r.data)) ||
        _fbx_error("the file is truncated: $(n) bytes are needed at offset $(r.offset) of $(length(r.data))")
    return nothing
end

@inline function _fbx_u8(r::_FBXReader)
    _fbx_need(r, 1)
    @inbounds v = r.data[r.offset + 1]
    r.offset += 1
    return v
end

@inline function _fbx_load(::Type{T}, r::_FBXReader) where {T}
    n = sizeof(T)
    _fbx_need(r, n)
    v = zero(UInt64)
    @inbounds for k in n:-1:1
        v = (v << 8) | UInt64(r.data[r.offset + k])
    end
    r.offset += n
    return reinterpret(T, n == 8 ? v : n == 4 ? UInt32(v) : n == 2 ? UInt16(v) : UInt8(v))
end

_fbx_u32(r::_FBXReader) = Int64(_fbx_load(UInt32, r))
_fbx_u64(r::_FBXReader) = _fbx_load(UInt64, r)

# getString: the bytes up to the first NUL, decoded.
function _fbx_string(r::_FBXReader, size::Integer)
    _fbx_need(r, size)
    start = r.offset + 1
    stop = r.offset + Int(size)
    r.offset = stop
    nul = findfirst(==(0x00), view(r.data, start:stop))
    nul === nothing || (stop = start + nul - 2)
    return _fbx_decode_text(view(r.data, start:stop))
end

function _fbx_array(::Type{T}, data::AbstractVector{UInt8}, from::Int, count::Int) where {T}
    out = Vector{T}(undef, count)
    count == 0 && return out
    copyto!(reinterpret(UInt8, out), 1, data, from, count * sizeof(T))
    ENDIAN_BOM == 0x04030201 || (out .= ltoh.(out))
    return out
end

# Element arrays: b and c are booleans read from each byte's lowest bit
# (BinaryReader.getBoolean); d, f, i and l are little-endian numbers.
function _fbx_typed_array(type::UInt8, data::AbstractVector{UInt8}, from::Int, count::Int)
    if type == UInt8('b') || type == UInt8('c')
        out = Vector{Bool}(undef, count)
        @inbounds for k in 1:count
            out[k] = (data[from + k - 1] & 0x01) == 0x01
        end
        return out
    end
    T = type == UInt8('d') ? Float64 : type == UInt8('f') ? Float32 :
        type == UInt8('i') ? Int32 : Int64
    return _fbx_array(T, data, from, count)
end

_fbx_element_size(type::UInt8) = (type == UInt8('b') || type == UInt8('c')) ? 1 :
                                 (type == UInt8('f') || type == UInt8('i')) ? 4 : 8

# parseProperty (FBXLoader.js:4008-4106).
function _fbx_property(r::_FBXReader)
    _fbx_need(r, 1)
    type = r.data[r.offset + 1]
    if type >= 0x80 || type == 0x00
        _fbx_string(r, 1)
        _fbx_error("unknown property type code 0x$(string(type; base=16, pad=2)) at offset $(r.offset - 1)")
    end
    r.offset += 1
    if type == UInt8('C')
        return (_fbx_u8(r) & 0x01) == 0x01
    elseif type == UInt8('D')
        return _fbx_load(Float64, r)
    elseif type == UInt8('F')
        return Float64(_fbx_load(Float32, r))
    elseif type == UInt8('I')
        return Int64(_fbx_load(Int32, r))
    elseif type == UInt8('L')
        return _fbx_load(Int64, r)
    elseif type == UInt8('Y')
        return Int64(_fbx_load(Int16, r))
    elseif type == UInt8('R')
        len = _fbx_u32(r)
        _fbx_need(r, len)
        buf = r.data[(r.offset + 1):(r.offset + len)]
        r.offset += len
        return _FBXBuffer(buf)
    elseif type == UInt8('S')
        return _fbx_string(r, _fbx_u32(r))
    elseif type in (UInt8('b'), UInt8('c'), UInt8('d'), UInt8('f'), UInt8('i'), UInt8('l'))
        count = _fbx_u32(r)
        encoding = _fbx_u32(r)
        compressed = _fbx_u32(r)
        bytes_needed = count * _fbx_element_size(type)
        if encoding == 0
            _fbx_need(r, bytes_needed)
            out = _fbx_typed_array(type, r.data, r.offset + 1, Int(count))
            r.offset += bytes_needed
            return out
        end
        _fbx_need(r, compressed)
        r.inflated + bytes_needed <= r.inflate_budget ||
            _fbx_error("compressed arrays inflate to more than $(r.inflate_budget) bytes, the limit for a $(length(r.data))-byte file")
        packed = view(r.data, (r.offset + 1):(r.offset + compressed))
        r.offset += compressed
        data = try
            _zlib_inflate(packed, Int(bytes_needed), nothing)
        catch err
            err isa ErrorException || rethrow()
            _fbx_error("a compressed '$(Char(type))' array of $count elements is corrupt: $(err.msg)")
        end
        length(data) == bytes_needed ||
            _fbx_error("a compressed '$(Char(type))' array of $count elements inflates to $(length(data)) bytes, not $bytes_needed")
        r.inflated += bytes_needed
        return _fbx_typed_array(type, data, 1, Int(count))
    end
    _fbx_error("unknown property type '$(Char(type))' at offset $(r.offset - 1)")
end

# parseNode (FBXLoader.js:3838-3888); `nothing` for a NULL record.
function _fbx_node(r::_FBXReader, version::Int64)
    wide = version >= 7500
    start = r.offset
    end_offset = wide ? _fbx_u64(r) : UInt64(_fbx_u32(r))
    num_properties = wide ? _fbx_u64(r) : UInt64(_fbx_u32(r))
    wide ? _fbx_u64(r) : _fbx_u32(r)
    name_len = _fbx_u8(r)
    name = _fbx_string(r, name_len)
    end_offset == 0 && return nothing
    end_offset <= length(r.data) ||
        _fbx_error("node \"$name\" at offset $start ends at $(end_offset), beyond the $(length(r.data))-byte file")
    stop = Int(end_offset)
    stop >= r.offset ||
        _fbx_error("node \"$name\" at offset $start ends at $stop, before its own header")
    num_properties <= stop - r.offset ||
        _fbx_error("node \"$name\" at offset $start declares $num_properties properties in $(stop - r.offset) bytes")
    r.depth < _FBX_MAX_DEPTH || _fbx_error("nodes are nested deeper than $_FBX_MAX_DEPTH levels")
    node = _FBXObj()
    properties = Vector{Any}(undef, Int(num_properties))
    for i in eachindex(properties)
        properties[i] = _fbx_property(r)
    end
    r.offset <= stop || _fbx_error("the properties of node \"$name\" at offset $start run past its end offset $stop")
    id = isempty(properties) ? "" : properties[1]
    attr_name = length(properties) > 1 ? properties[2] : ""
    attr_type = length(properties) > 2 ? properties[3] : ""
    _fbx_set!(node, "singleProperty", num_properties == 1 && r.offset == stop)
    r.depth += 1
    while stop > r.offset
        sub = _fbx_node(r, version)
        r.offset <= stop || _fbx_error("a child of node \"$name\" at offset $start runs past its end offset $stop")
        sub === nothing || _fbx_sub_node!(name, node, sub)
    end
    r.depth -= 1
    _fbx_set!(node, "propertyList", properties)
    _fbx_isnumber(id) && _fbx_set!(node, "id", id)
    attr_name == "" || _fbx_set!(node, "attrName", attr_name)
    attr_type == "" || _fbx_set!(node, "attrType", attr_type)
    name == "" || _fbx_set!(node, "name", name)
    return node
end

_fbx_name_key(node::_FBXObj) = _fbx_key(_fbx_get(node, "name"))

# parseSubNode (FBXLoader.js:3890-4006).
function _fbx_sub_node!(name::String, node::_FBXObj, sub::_FBXObj)
    sub_name = _fbx_get(sub, "name")
    key = _fbx_key(sub_name)
    props = _fbx_get(sub, "propertyList")::Vector{Any}
    if _fbx_get(sub, "singleProperty") === true
        value = props[1]
        if value isa AbstractVector
            _fbx_set!(node, key, sub)
            _fbx_set!(sub, "a", value)
        else
            _fbx_set!(node, key, value)
        end
    elseif name == "Connections" && sub_name == "C"
        conns = _fbx_get(node, "connections")
        if conns === nothing
            conns = _fbx_set!(node, "connections", Any[])
        end
        conns isa Vector{Any} || _fbx_error("Connections holds a \"connections\" value that is not a list")
        push!(conns, props[2:end])
    elseif sub_name == "Properties70"
        for k in _fbx_keys(sub)
            _fbx_set!(node, k, sub.vals[sub.index[k]])
        end
    elseif name == "Properties70" && sub_name == "P"
        length(props) >= 2 && props[1] isa String && props[2] isa String ||
            _fbx_error("a Properties70 P record does not start with a name and a type")
        prop_name = props[1]::String
        type1 = props[2]::String
        startswith(prop_name, "Lcl ") && (prop_name = "Lcl_" * prop_name[5:end])
        startswith(type1, "Lcl ") && (type1 = "Lcl_" * type1[5:end])
        at(i) = i <= length(props) ? props[i] : _JS_UNDEF
        value = if type1 == "Color" || type1 == "ColorRGB" || type1 == "Vector" ||
                   type1 == "Vector3D" || startswith(type1, "Lcl_")
            Any[at(5), at(6), at(7)]
        else
            at(5)
        end
        p = _FBXObj()
        _fbx_set!(p, "type", type1)
        _fbx_set!(p, "type2", at(3))
        _fbx_set!(p, "flag", at(4))
        _fbx_set!(p, "value", value)
        _fbx_set!(node, prop_name, p)
    else
        existing = _fbx_get(node, key)
        sub_id = _fbx_get(sub, "id")
        if !_fbx_has(node, key) || _fbx_get(node, key) === nothing
            if _fbx_isnumber(sub_id)
                holder = _FBXObj()
                _fbx_set!(holder, _fbx_key(sub_id), sub)
                _fbx_set!(node, key, holder)
            else
                _fbx_set!(node, key, sub)
            end
        elseif sub_name == "PoseNode"
            if !(existing isa Vector{Any})
                existing = _fbx_set!(node, key, Any[existing])
            end
            push!(existing, sub)
        else
            existing isa _FBXObj ||
                _fbx_error("node \"$name\" has a child \"$key\" after a property of the same name")
            id_key = _fbx_key(sub_id)
            _fbx_get(existing, id_key) === nothing && _fbx_set!(existing, id_key, sub)
        end
    end
    return nothing
end

# endOfContent (FBXLoader.js:3815-3835): the footer is about 160 bytes.
function _fbx_end_of_content(r::_FBXReader)
    size = length(r.data)
    if size % 16 == 0
        return ((r.offset + 160 + 16) & ~15) >= size
    end
    return r.offset + 160 + 16 >= size
end

const _FBX_BINARY_MAGIC = codeunits("Kaydara FBX Binary  \0")

function _fbx_is_binary(bytes::AbstractVector{UInt8})
    length(bytes) >= length(_FBX_BINARY_MAGIC) || return false
    return view(bytes, firstindex(bytes):(firstindex(bytes) + length(_FBX_BINARY_MAGIC) - 1)) == _FBX_BINARY_MAGIC
end

function _fbx_parse_binary(bytes::Vector{UInt8})
    # Compressed arrays may inflate to 64 MiB plus 256 times the file size
    # in total; DEFLATE itself allows about 1032 times.
    budget = 64 * 1024 * 1024 + 256 * length(bytes)
    r = _FBXReader(bytes, 23, 0, budget, 0)
    version = _fbx_u32(r)
    version < 6400 && _fbx_error("FBX version not supported, FileVersion: $version")
    tree = _FBXObj()
    closed = false
    while !_fbx_end_of_content(r)
        node = _fbx_node(r, version)
        node === nothing ? (closed = true) : _fbx_set!(tree, _fbx_name_key(node), node)
    end
    # The top-level node list ends with a null record, which three.js reads
    # only when more than the footer follows it, and never checks. Diff3D
    # accepts what writers produce: the null record, a footer (its last 16
    # bytes are the FBX footer magic) without one, or nothing at all after
    # the last node. Other trailing bytes are a record cut short, which
    # three.js skips silently (Diff3D-only: an error).
    if !closed
        head = version >= 7500 ? 25 : 13
        rest = length(bytes) - r.offset
        null_record = rest >= head && all(iszero, view(bytes, (r.offset + 1):(r.offset + head)))
        footer = rest >= 16 && view(bytes, (length(bytes) - 15):length(bytes)) == _FBX_FOOTER_MAGIC
        rest == 0 || null_record || footer ||
            _fbx_error("the file is truncated: its node list ends at offset $(r.offset) with $rest bytes that are neither a null record nor the footer")
    end
    return tree
end

# The last 16 bytes of the footer the FBX SDK writes.
const _FBX_FOOTER_MAGIC = UInt8[0xf8, 0x5a, 0x8c, 0x6a, 0xde, 0xf5, 0xd9, 0x7e,
                                0xec, 0xe9, 0x0c, 0xe3, 0x75, 0x8f, 0x29, 0x0b]

# ========================== ASCII reader ==========================
# TextParser (FBXLoader.js:3452-3783). The regular expressions are matched
# by hand: \s is the JavaScript whitespace class, `.` stops at U+2028 and
# U+2029, \w is [A-Za-z0-9_].

@inline _fbx_word(b::UInt8) = (UInt8('a') <= b <= UInt8('z')) || (UInt8('A') <= b <= UInt8('Z')) ||
                             (UInt8('0') <= b <= UInt8('9')) || b == UInt8('_')

# Index of the first U+2028/U+2029 at or after i (where `.*` stops), or n + 1.
function _fbx_dot_end(bytes, i::Int, n::Int)
    while i + 2 <= n
        if bytes[i] == 0xe2 && bytes[i + 1] == 0x80 && (bytes[i + 2] == 0xa8 || bytes[i + 2] == 0xa9)
            return i
        end
        i += 1
    end
    return n + 1
end

# The prefix /^\t{n}(\w+):/: (name end, position after the colon) or (0, 0).
function _fbx_match_prefix(bytes, n::Int, indent::Int)
    indent <= n || return (0, 0)
    for k in 1:indent
        bytes[k] == UInt8('\t') || return (0, 0)
    end
    i = indent + 1
    while i <= n && _fbx_word(bytes[i])
        i += 1
    end
    (i > indent + 1 && i <= n && bytes[i] == UInt8(':')) || return (0, 0)
    return (i - 1, i + 1)
end

_fbx_all_space(bytes, i, n) = (while i <= n; k = _js_space_len(bytes, i, n); k == 0 && return false; i += k; end; true)

function _fbx_strip_quotes(s::AbstractString)
    t = String(s)
    startswith(t, '"') && (t = t[2:end])
    endswith(t, '"') && (t = t[1:prevind(t, lastindex(t))])
    return t
end

mutable struct _FBXTextState
    tree::_FBXObj
    stack::Vector{_FBXObj}
end

# parseInt(s) for an id: the integer, NaN when no digits lead.
function _fbx_parse_id(s::AbstractString)
    t = String(s)
    bytes = codeunits(t)
    i, last = _js_trim_range(bytes, 1, ncodeunits(t))
    i <= last || return NaN
    negative = false
    if bytes[i] == UInt8('+') || bytes[i] == UInt8('-')
        negative = bytes[i] == UInt8('-')
        i += 1
    end
    value = Int128(0)
    digits = false
    while i <= last && _js_digit(bytes[i])
        value = 10value + (bytes[i] - UInt8('0'))
        digits = true
        value > Int128(typemax(Int64)) + 1 && _fbx_error("the id \"$t\" is outside the 64-bit integer range of FBX ids")
        i += 1
    end
    digits || return NaN
    negative && (value = -value)
    typemin(Int64) <= value <= typemax(Int64) ||
        _fbx_error("the id \"$t\" is outside the 64-bit integer range of FBX ids")
    return Int64(value)
end

_fbx_parse_number_array(s::AbstractString) = Float64[_js_parse_float(p) for p in split(s, ',')]

function _fbx_parse_text(text::String)
    st = _FBXTextState(_FBXObj(), _FBXObj[])
    lines = split(text, r"[\r\n]+")
    for (i, line) in enumerate(lines)
        _fbx_text_line!(st, line, lines, i)
    end
    return st.tree
end

function _fbx_text_line!(st::_FBXTextState, line::AbstractString, lines, i::Int)
    s = String(line)
    bytes = codeunits(s)
    n = length(bytes)
    # /^[\s\t]*;/ and /^[\s\t]*$/
    j = 1
    while j <= n
        k = _js_space_len(bytes, j, n)
        k == 0 && break
        j += k
    end
    (j > n || bytes[j] == UInt8(';')) && return nothing
    indent = length(st.stack)
    name_end, after = _fbx_match_prefix(bytes, n, indent)
    if after != 0
        stop = _fbx_dot_end(bytes, after, n)
        brace = findprev(==(UInt8('{')), bytes, stop - 1)
        if brace !== nothing && brace >= after
            _fbx_node_begin!(st, SubString(s, indent + 1, name_end), SubString(s, after, prevind(s, brace)))
            return nothing
        end
        k = after <= n ? _js_space_len(bytes, after, n) : 0
        if k > 0
            value_end = _fbx_dot_end(bytes, after + k, n)
            value = SubString(s, after + k, prevind(s, value_end))
            content = i < length(lines) ? lines[i + 1] : nothing
            _fbx_node_property!(st, SubString(s, indent + 1, name_end), value, content)
            return nothing
        end
    end
    # /^\t{indent-1}}/
    if indent >= 1
        if n >= indent && all(k -> bytes[k] == UInt8('\t'), 1:(indent - 1)) && bytes[indent] == UInt8('}')
            pop!(st.stack)
            return nothing
        end
    elseif startswith(s, "\t{-1}}")
        _fbx_error("a closing brace has no node to close")
    end
    # /^[^\s\t}]/: a continuation line of an array
    if _js_space_len(bytes, 1, n) == 0 && bytes[1] != UInt8('}')
        _fbx_property_continued!(st, s)
    end
    return nothing
end

# parseNodeBegin and parseNodeAttr (FBXLoader.js:3543-3631).
function _fbx_node_begin!(st::_FBXTextState, name_part::AbstractString, attr_part::AbstractString)
    length(st.stack) < _FBX_MAX_DEPTH || _fbx_error("nodes are nested deeper than $_FBX_MAX_DEPTH levels")
    node_name = _fbx_strip_quotes(_js_trim(name_part))
    attrs = [_fbx_strip_quotes(_js_trim(a)) for a in split(attr_part, ',')]
    id = attrs[1] == "" ? "" : (v = _fbx_parse_id(attrs[1]); v isa Float64 ? attrs[1] : v)
    attr_name = ""
    attr_type = ""
    if length(attrs) > 1
        attr_name = replace(attrs[2], r"^(\w+)::" => ""; count=1)
        attr_type = length(attrs) > 2 ? attrs[3] : _JS_UNDEF
    end
    node = _FBXObj()
    _fbx_set!(node, "name", node_name)
    if isempty(st.stack)
        _fbx_set!(st.tree, node_name, node)
    else
        current = st.stack[end]
        if _fbx_has(current, node_name)
            existing = _fbx_get(current, node_name)
            if node_name == "PoseNode"
                existing isa Vector{Any} || _fbx_error("PoseNode follows a PoseNode property that is not a list")
                push!(existing, node)
            elseif _fbx_get(existing, "id") !== nothing
                # FBXLoader.js:3573-3576 replaces the earlier node with an
                # object that contains itself.
                _fbx_error("node \"$node_name\" repeats a node that has an id but no id map")
            end
            if id != ""
                target = _fbx_get(current, node_name)
                target isa _FBXObj ||
                    _fbx_error("node \"$node_name\" follows a property of the same name")
                _fbx_set!(target, _fbx_key(id), node)
            end
        elseif id isa Int64
            holder = _FBXObj()
            _fbx_set!(holder, _fbx_key(id), node)
            _fbx_set!(current, node_name, holder)
        elseif node_name != "Properties70"
            _fbx_set!(current, node_name, node_name == "PoseNode" ? Any[node] : node)
        end
    end
    id isa Int64 && _fbx_set!(node, "id", id)
    attr_name == "" || _fbx_set!(node, "attrName", attr_name)
    attr_type == "" || _fbx_set!(node, "attrType", attr_type)
    push!(st.stack, node)
    return nothing
end

# parseNodeProperty (FBXLoader.js:3633-3708).
function _fbx_node_property!(st::_FBXTextState, name_part::AbstractString, value_part::AbstractString, content)
    prop_name = _js_trim(_fbx_strip_quotes(name_part))
    value_text = _js_trim(_fbx_strip_quotes(value_part))
    if prop_name == "Content" && value_text == ","
        content === nothing && _fbx_error("\"Content: ,\" is the last line of the file")
        value_text = _js_trim(replace(replace(String(content), "\"" => ""), r",$" => ""; count=1))
    end
    isempty(st.stack) && _fbx_error("the property \"$prop_name\" is outside every node")
    current = st.stack[end]
    if _fbx_get(current, "name") == "Properties70"
        _fbx_special_property!(st, value_text)
        return nothing
    end
    value::Any = value_text
    if prop_name == "C"
        parts = split(value_text, ',')
        from = length(parts) >= 2 ? _fbx_parse_id(parts[2]) : NaN
        to = length(parts) >= 3 ? _fbx_parse_id(parts[3]) : NaN
        rest = Any[replace(_js_trim(p), r"^\"" => ""; count=1) for p in parts[min(4, length(parts) + 1):end]]
        prop_name = "connections"
        value = Any[from, to, rest...]
        _fbx_has(current, prop_name) || _fbx_set!(current, prop_name, Any[])
    end
    prop_name == "Node" && _fbx_set!(current, "id", value)
    existing = _fbx_get(current, prop_name)
    if existing isa Vector{Any}
        push!(existing, value)
    elseif existing isa AbstractVector
        _fbx_error("node \"$(_fbx_get(current, "name"))\" repeats the array property \"$prop_name\"")
    else
        _fbx_set!(current, prop_name, value)
    end
    if prop_name == "a" && !endswith(value_text, ",")
        _fbx_set!(current, "a", _fbx_parse_number_array(value_text))
    end
    return nothing
end

# parseNodePropertyContinued (FBXLoader.js:3710-3724).
function _fbx_property_continued!(st::_FBXTextState, line::String)
    isempty(st.stack) && _fbx_error("the line \"$(first(line, 40))\" is outside every node")
    current = st.stack[end]
    a = _fbx_get(current, "a")
    a isa String || _fbx_error("the line \"$(first(line, 40))\" continues no unfinished array")
    a = a * line
    _fbx_set!(current, "a", endswith(line, ",") ? a : _fbx_parse_number_array(a))
    return nothing
end

# s.replace(/\s/, '_') with the JavaScript whitespace class.
function _fbx_first_space_to_underscore(s::String)
    bytes = codeunits(s)
    n = length(bytes)
    for i in 1:n
        k = _js_space_len(bytes, i, n)
        k > 0 && return String(vcat(bytes[1:(i - 1)], UInt8('_'), bytes[(i + k):n]))
    end
    return s
end

# parseNodeSpecialProperty (FBXLoader.js:3727-3781).
function _fbx_special_property!(st::_FBXTextState, value_text::String)
    length(st.stack) >= 2 || _fbx_error("Properties70 is not inside a node")
    props = String[_fbx_first_space_to_underscore(replace(_js_trim(p), r"^\"" => ""; count=1))
                   for p in split(value_text, "\",")]
    at(i) = i <= length(props) ? props[i] : _JS_UNDEF
    prop_name = props[1]
    type1 = at(2)
    value = at(5)
    if type1 in ("int", "enum", "bool", "ULongLong", "double", "Number", "FieldOfView")
        value = value isa String ? _js_parse_float(value) : NaN
    elseif type1 in ("Color", "ColorRGB", "Vector3D", "Lcl_Translation", "Lcl_Rotation", "Lcl_Scaling")
        value isa String || _fbx_error("property \"$prop_name\" of type $type1 has no value")
        value = _fbx_parse_number_array(value)
    end
    p = _FBXObj()
    _fbx_set!(p, "type", type1)
    _fbx_set!(p, "type2", at(3))
    _fbx_set!(p, "flag", at(4))
    _fbx_set!(p, "value", value)
    _fbx_set!(st.stack[end - 1], prop_name, p)
    return nothing
end

# isFbxFormatASCII (FBXLoader.js:4372-4400) reads the UTF-16 code units at
# offsets 0, 1, 3, 6, 10, ...: the text is ASCII FBX unless one of them is
# the matching character of "Kaydara\FBX\Binary\\".
function _fbx_is_ascii(text::String)
    correct = "Kaydara\\FBX\\Binary\\\\"
    units = transcode(UInt16, first(text, 200))
    pos = 0
    for (i, c) in enumerate(correct)
        pos + 1 <= length(units) && units[pos + 1] == UInt16(c) && return false
        pos += i
    end
    return true
end

# getFbxVersion (FBXLoader.js:4402-4416).
function _fbx_text_version(text::String)
    m = match(r"FBXVersion: ([0-9]+)", text)
    m === nothing && _fbx_error("Cannot find the version number for the file given.")
    return _js_parse_int(m.captures[1])
end

# FBXLoader.parse (FBXLoader.js:155-187) up to the tree.
function _fbx_parse_tree(bytes::Vector{UInt8})
    _fbx_is_binary(bytes) && return _fbx_parse_binary(bytes)
    text = _fbx_decode_text(bytes)
    _fbx_is_ascii(text) || _fbx_error("Unknown format.")
    version = _fbx_text_version(text)
    version < 7000 && _fbx_error("FBX version not supported, FileVersion: $(_fmt_number(version))")
    return _fbx_parse_text(text)
end

# ========================== Scene builder state ==========================

struct _FBXRel
    id::Int64
    relationship::Any        # nothing (undefined) or the connection's property name
end

struct _FBXConn
    parents::Vector{_FBXRel}
    children::Vector{_FBXRel}
end

# userData.transformData (getTransformData, FBXLoader.js:1487-1512).
mutable struct _FBXTransformData
    inherit_type::Int
    euler_order::Union{Nothing,Symbol}
    translation::Union{Nothing,Vec3{Float64}}
    pre_rotation::Union{Nothing,Vec3{Float64}}
    rotation::Union{Nothing,Vec3{Float64}}
    post_rotation::Union{Nothing,Vec3{Float64}}
    scale::Union{Nothing,Vec3{Float64}}
    scaling_offset::Union{Nothing,Vec3{Float64}}
    scaling_pivot::Union{Nothing,Vec3{Float64}}
    rotation_offset::Union{Nothing,Vec3{Float64}}
    rotation_pivot::Union{Nothing,Vec3{Float64}}
    parent_matrix::Union{Nothing,Mat4{Float64}}
    parent_matrix_world::Union{Nothing,Mat4{Float64}}
end
_FBXTransformData() = _FBXTransformData(0, nothing, nothing, nothing, nothing, nothing, nothing,
                                        nothing, nothing, nothing, nothing, nothing, nothing)

# A Skin deformer (parseSkeleton, FBXLoader.js:826-863).
struct _FBXRawBone
    id::Int64
    indices::Vector{Int64}
    weights::Vector{Float64}
    transform_link::Mat4{Float64}
end

mutable struct _FBXSkeleton
    id::Int64
    geometry_id::Int64
    raw_bones::Vector{_FBXRawBone}
    bones::Vector{Union{Nothing,Bone}}
end

struct _FBXRawMorphTarget
    name::Any
    initial_weight::Any
    id::Int64
    geo_id::Int64
end

struct _FBXMorphTarget
    id::Int64
    raw_targets::Vector{_FBXRawMorphTarget}
end

mutable struct _FBXState
    tree::_FBXObj
    objects::_FBXObj
    conns::Dict{Int64,_FBXConn}
    base_path::String
    root::Group
    model_id::IdDict{AbstractObject3D,Int64}
    tdata::IdDict{AbstractObject3D,_FBXTransformData}
    world::IdDict{AbstractObject3D,Mat4{Float64}}       # three.js matrixWorld as last stored
    user_data::IdDict{AbstractObject3D,Dict{String,Any}}
    vertex_colors::Base.IdSet{Any}                  # materials createMesh turns vertexColors on
    multi_material::IdDict{AbstractObject3D,Int}    # Group standing for a multi-material Mesh => its part count
    skinned::Vector{Tuple{SkinnedMesh,Any}}         # each SkinnedMesh and its _FBXGeometry
    texture_source::IdDict{Any,String}              # each built Texture or CubeTexture => its image file, or "embedded"
    env_source::IdDict{Any,Texture}                 # each environment CubeTexture => the equirectangular Texture
    material_name::Dict{Int64,String}               # Material id => material.name
    material_names::IdDict{AbstractObject3D,String} # each Mesh, SkinnedMesh or Line => its material's name
    texture_names::IdDict{Any,String}               # each Texture or CubeTexture => texture.name
    geometry_names::IdDict{BufferGeometry,String}   # each geometry => geo.name
    missing::Union{Nothing,_MissingTextures}        # missing_textures=:skip records, or nothing
    key_interpolation::Symbol                       # :linear (three.js) or :fbx
end

_fbx_objects_of(st::_FBXState, kind::String) = _fbx_get(st.objects, kind)

# An FBX id read as a JavaScript number: a whole number in the Int64 range.
function _fbx_id(v, what::AbstractString)
    if v isa Int64
        return v
    elseif v isa Real && !(v isa Bool) && isfinite(v) && isinteger(v) && -2.0^63 <= v < 2.0^63
        return Int64(v)
    end
    _fbx_error("$what is not an integer id (got $(repr(v)))")
end

# parseInt(nodeID) for a key of an object map; FBX object ids are integers.
function _fbx_key_id(key::String, kind::String)
    v = _fbx_parse_id(key)
    (v isa Int64 && string(v) == key) || _fbx_error("Objects.$kind has the entry \"$key\", which is not an integer id")
    return v
end

# The entries of Objects.<kind> in JavaScript key order, as (id, node).
function _fbx_object_entries(st::_FBXState, kind::String)
    map = _fbx_objects_of(st, kind)
    map === nothing && return Tuple{Int64,_FBXObj}[]
    map isa _FBXObj || _fbx_error("Objects.$kind is not a list of objects")
    out = Tuple{Int64,_FBXObj}[]
    for k in _fbx_keys(map)
        node = _fbx_get(map, k)
        node isa _FBXObj || _fbx_error("Objects.$kind entry \"$k\" is not an object node")
        push!(out, (_fbx_key_id(k, kind), node))
    end
    return out
end

function _fbx_object(st::_FBXState, kind::String, id::Int64)
    map = _fbx_objects_of(st, kind)
    map isa _FBXObj || return nothing
    node = _fbx_get(map, string(id))
    return node isa _FBXObj ? node : nothing
end

# connections.get(id); three.js reads .parents/.children of a missing entry
# and throws a TypeError.
function _fbx_conn(st::_FBXState, id::Int64, what::AbstractString)
    c = get(st.conns, id, nothing)
    c === nothing && _fbx_error("$what (id $id) has no connections")
    return c
end

# parseConnections (FBXLoader.js:220-264).
function _fbx_parse_connections!(st::_FBXState)
    conns = _fbx_get(st.tree, "Connections")
    _fbx_has(st.tree, "Connections") || return nothing
    raw = _fbx_get(conns, "connections")
    raw === nothing && _fbx_error("Connections has no C records")
    raw isa Vector{Any} || _fbx_error("Connections.connections is not a list")
    for c in raw
        (c isa AbstractVector && length(c) >= 2) || _fbx_error("a connection does not name two objects")
        from = _fbx_id(c[1], "a connection's child")
        to = _fbx_id(c[2], "a connection's parent")
        rel = length(c) >= 3 ? c[3] : nothing
        rel === _JS_UNDEF && (rel = nothing)
        get!(() -> _FBXConn(_FBXRel[], _FBXRel[]), st.conns, from).parents |> p -> push!(p, _FBXRel(to, rel))
        get!(() -> _FBXConn(_FBXRel[], _FBXRel[]), st.conns, to).children |> p -> push!(p, _FBXRel(from, rel))
    end
    return nothing
end

# A property object's value (`node.Name.value`), or nothing when the key is
# missing or its value undefined.
function _fbx_pvalue(node, key::String)
    p = _fbx_get(node, key)
    return p isa _FBXObj ? _fbx_get(p, "value") : nothing
end

_fbx_number(v) = v isa Real && !(v isa Bool) ? Float64(v) : nothing

# JavaScript truthiness of a tree value.
_fbx_truthy(v) = !(v === nothing || v === false || v == "" || (v isa Real && !(v isa Bool) && (iszero(v) || isnan(v))))

# fromArray(value) of a three-component property: three finite numbers.
function _fbx_vec3(v, what::AbstractString)
    _fbx_truthy(v) || return nothing
    if v isa AbstractVector && length(v) >= 3
        x, y, z = _fbx_number(v[1]), _fbx_number(v[2]), _fbx_number(v[3])
        if x !== nothing && y !== nothing && z !== nothing && isfinite(x) && isfinite(y) && isfinite(z)
            return Vec3(x, y, z)
        end
    end
    _fbx_error("$what is not three finite numbers (got $(repr(v)))")
end

# getEulerOrder (FBXLoader.js:4585-4608): the three.js intrinsic order of an
# FBX extrinsic RotationOrder (6, spheric XYZ, reads as 0). Any other value
# gives `enums[order]`, undefined, returned as `nothing`: the static
# transform then uses ZYX (`eulerOrder || defaultEulerOrder`, 4501) and the
# rotation tracks Euler's default XYZ (`euler.set(x, y, z, undefined)`, 3135).
const _FBX_EULER_ORDERS = (:ZYX, :YZX, :XZY, :ZXY, :YXZ, :XYZ)
function _fbx_euler_order(v)
    _fbx_truthy(v) || return :ZYX          # order || 0
    v === true && return nothing           # enums[true]
    if v isa AbstractString                # enums["1"] is element 1; "01", " 1" and "6" name none
        k = findfirst(==(String(v)), ("0", "1", "2", "3", "4", "5"))
        return k === nothing ? nothing : _FBX_EULER_ORDERS[k]
    end
    n = _fbx_number(v)
    n === nothing && return nothing
    n == 6 && return :ZYX                  # order === 6
    (isinteger(n) && 0 <= n <= 5) || return nothing
    return _FBX_EULER_ORDERS[Int(n) + 1]
end

# parseInt(value): the integer part of a number (NaN reads as 0 where used).
function _fbx_parse_int_value(v)
    n = v isa AbstractString ? _js_parse_int(v) : _fbx_number(v)
    n === nothing && return 0
    (isfinite(n) && abs(n) < 1e21) || return 0
    return Int(trunc(n))
end

# MathUtils.degToRad applied to each angle, as an Euler in `order`.
_fbx_euler_deg(v::Vec3, order::Symbol) = Euler(v.x * (π / 180), v.y * (π / 180), v.z * (π / 180), order)

# PropertyBinding.sanitizeNodeName: whitespace becomes "_", and the reserved
# characters [ ] . : / are removed.
function _fbx_sanitize_name(name)
    name isa AbstractString || _fbx_error("the object name $(repr(name)) is not a string")
    s = String(name)
    bytes = codeunits(s)
    n = length(bytes)
    out = IOBuffer(sizehint=n)
    i = 1
    while i <= n
        k = _js_space_len(bytes, i, n)
        if k > 0
            write(out, UInt8('_'))
            i += k
            continue
        end
        b = bytes[i]
        b in (UInt8('['), UInt8(']'), UInt8('.'), UInt8(':'), UInt8('/')) || write(out, b)
        i += 1
    end
    return String(take!(out))
end

_fbx_model_name(attr_name) = _fbx_truthy(attr_name) ? _fbx_sanitize_name(attr_name) : ""

# Color.fromArray(value) then colorSpaceToWorking(..., SRGBColorSpace)
# (ColorManagement.js:205-209).
function _fbx_color(v, what::AbstractString)
    c = _fbx_vec3(v isa AbstractVector ? v : (v === nothing ? nothing : v), what)
    c === nothing && _fbx_error("$what is not a colour (got $(repr(v)))")
    return Color3(_threejs_srgb_to_linear(c.x), _threejs_srgb_to_linear(c.y), _threejs_srgb_to_linear(c.z))
end

# ========================== Transforms ==========================

_fbx_translation(v::Vec3) = mat4_translation(v.x, v.y, v.z)

# Matrix4.invert: the zero matrix for a singular input, where the transform
# chain below produces NaN; FBX files with such transforms are rejected.
function _fbx_invert(m::Mat4{Float64}, what::AbstractString)
    d = mat4_determinant(m)
    (isfinite(d) && d != 0) || _fbx_error("$what is not invertible")
    return mat4_inverse(m)
end

function _fbx_extract_rotation(m::Mat4{Float64})
    e = m.e
    sx = 1 / norm(Vec3(e[1], e[2], e[3]))
    sy = 1 / norm(Vec3(e[5], e[6], e[7]))
    sz = 1 / norm(Vec3(e[9], e[10], e[11]))
    return Mat4((e[1] * sx, e[2] * sx, e[3] * sx, 0.0, e[5] * sy, e[6] * sy, e[7] * sy, 0.0,
                 e[9] * sz, e[10] * sz, e[11] * sz, 0.0, 0.0, 0.0, 0.0, 1.0))
end

_fbx_position_only(m::Mat4{Float64}) = mat4_translation(m.e[13], m.e[14], m.e[15])

# generateTransform (FBXLoader.js:4466-4581): the FBX transform chain
# T * Roff * Rp * Rpre * R * Rpost^-1 * Rp^-1 * Soff * Sp * S * Sp^-1, with
# the inherited rotation and scale of InheritType 0 (RrSs), 1 (RSrs) or
# other (Rrs), returned relative to the parent.
function _fbx_generate_transform(td::_FBXTransformData, what::AbstractString)
    I = Mat4()
    t = td.translation === nothing ? I : _fbx_translation(td.translation)
    pre = td.pre_rotation === nothing ? I :
          mat4_rotation_from_euler(_fbx_euler_deg(td.pre_rotation, :ZYX))
    rot = td.rotation === nothing ? I :
          mat4_rotation_from_euler(_fbx_euler_deg(td.rotation, something(td.euler_order, :ZYX)))
    post = td.post_rotation === nothing ? I :
           _fbx_invert(mat4_rotation_from_euler(_fbx_euler_deg(td.post_rotation, :ZYX)), "$what PostRotation")
    s = td.scale === nothing ? I : mat4_scaling(td.scale.x, td.scale.y, td.scale.z)
    soff = td.scaling_offset === nothing ? I : _fbx_translation(td.scaling_offset)
    sp = td.scaling_pivot === nothing ? I : _fbx_translation(td.scaling_pivot)
    roff = td.rotation_offset === nothing ? I : _fbx_translation(td.rotation_offset)
    rp = td.rotation_pivot === nothing ? I : _fbx_translation(td.rotation_pivot)
    parent_lx = I
    parent_gx = I
    if td.parent_matrix_world !== nothing
        parent_lx = td.parent_matrix
        parent_gx = td.parent_matrix_world
    end
    lrm = pre * rot * post
    parent_grm = _fbx_extract_rotation(parent_gx)
    parent_tm = _fbx_position_only(parent_gx)
    parent_grsm = _fbx_invert(parent_tm, "$what parent translation") * parent_gx
    parent_gsm = _fbx_invert(parent_grm, "$what parent rotation") * parent_grsm
    global_rs = if td.inherit_type == 0
        parent_grm * lrm * parent_gsm * s
    elseif td.inherit_type == 1
        parent_grm * parent_gsm * lrm * s
    else
        ls = mat4_get_scale(parent_lx)
        parent_lsm = mat4_scaling(ls.x, ls.y, ls.z)
        parent_gsm_nolocal = parent_gsm * _fbx_invert(parent_lsm, "$what parent scale")
        parent_grm * lrm * parent_gsm_nolocal * s
    end
    local_t = t * roff * rp * pre * rot * post * _fbx_invert(rp, "$what RotationPivot") *
              soff * sp * s * _fbx_invert(sp, "$what ScalingPivot")
    global_translation = parent_gx * _fbx_position_only(local_t)
    transform = _fbx_position_only(global_translation) * global_rs
    return _fbx_invert(parent_gx, "$what parent world matrix") * transform
end

# getTransformData (FBXLoader.js:1487-1512).
function _fbx_transform_data(node::_FBXObj, what::AbstractString)
    td = _FBXTransformData()
    _fbx_has(node, "InheritType") && (td.inherit_type = _fbx_parse_int_value(_fbx_pvalue(node, "InheritType")))
    td.euler_order = _fbx_euler_order(_fbx_has(node, "RotationOrder") ? _fbx_pvalue(node, "RotationOrder") : 0)
    td.translation = _fbx_vec3(_fbx_pvalue(node, "Lcl_Translation"), "$what Lcl Translation")
    td.pre_rotation = _fbx_vec3(_fbx_pvalue(node, "PreRotation"), "$what PreRotation")
    td.rotation = _fbx_vec3(_fbx_pvalue(node, "Lcl_Rotation"), "$what Lcl Rotation")
    td.post_rotation = _fbx_vec3(_fbx_pvalue(node, "PostRotation"), "$what PostRotation")
    td.scale = _fbx_vec3(_fbx_pvalue(node, "Lcl_Scaling"), "$what Lcl Scaling")
    td.scaling_offset = _fbx_vec3(_fbx_pvalue(node, "ScalingOffset"), "$what ScalingOffset")
    td.scaling_pivot = _fbx_vec3(_fbx_pvalue(node, "ScalingPivot"), "$what ScalingPivot")
    td.rotation_offset = _fbx_vec3(_fbx_pvalue(node, "RotationOffset"), "$what RotationOffset")
    td.rotation_pivot = _fbx_vec3(_fbx_pvalue(node, "RotationPivot"), "$what RotationPivot")
    return td
end

# Object3D.applyMatrix4: premultiply the local matrix, then decompose it
# into position, quaternion (kept as an XYZ Euler) and scale.
function _fbx_apply_matrix!(obj::AbstractObject3D, m::Mat4{Float64}, what::AbstractString)
    local_m = m * compute_local_matrix(obj)
    p, q, s = mat4_decompose(local_m)
    all(isfinite, (p.x, p.y, p.z, q.x, q.y, q.z, q.w, s.x, s.y, s.z)) ||
        _fbx_error("$what has a transform that is not finite")
    obj.position = p
    obj.rotation = euler_from_quaternion(q, :XYZ)
    obj.scale = s
    return obj
end

_fbx_set_quaternion!(obj::AbstractObject3D, q) = (obj.rotation = euler_from_quaternion(q, :XYZ); obj)

# The matrix three.js holds in Object3D.matrix after updateMatrix().
_fbx_local(obj::AbstractObject3D) = compute_local_matrix(obj)
_fbx_world(st::_FBXState, obj) = obj === nothing ? Mat4() : get(st.world, obj, Mat4())

function _fbx_add!(parent::AbstractObject3D, child::AbstractObject3D, what::AbstractString)
    parent === child && _fbx_error("$what is connected to itself as its parent")
    try
        add!(parent, child)
    catch err
        err isa ArgumentError || rethrow()
        _fbx_error("$what: the model connections form a cycle ($(err.msg))")
    end
    return nothing
end

# ========================== Models ==========================

# The last NodeAttribute among a model's children (createCamera and
# createLight read `fbxTree.Objects.NodeAttribute[child.ID]`, which throws
# when the file has no NodeAttribute objects).
# The last NodeAttribute child of a camera or light model, or nothing
# (createCamera and createLight, FBXLoader.js:1152-1166; three.js throws a
# TypeError when the model has children and the file has no NodeAttribute).
function _fbx_node_attribute(st::_FBXState, conn::_FBXConn, what::AbstractString)
    isempty(conn.children) || _fbx_objects_of(st, "NodeAttribute") isa _FBXObj ||
        _fbx_error("$what has children, and the file has no NodeAttribute")
    attr = nothing
    for child in conn.children
        a = _fbx_object(st, "NodeAttribute", child.id)
        a === nothing || (attr = a)
    end
    return attr
end

# v === n for a JavaScript number n.
_fbx_is(v, n) = v isa Real && !(v isa Bool) && v == n

_fbx_num_or(v, default::Float64, what::AbstractString) =
    v === nothing ? default : (n = _fbx_number(v); n === nothing ? _fbx_error("$what is not a number (got $(repr(v)))") : n)

# createCamera (FBXLoader.js:1152-1241). three.js takes the aspect ratio of
# a camera without AspectWidth/AspectHeight from the browser window; Diff3D
# uses 1.
function _fbx_create_camera(st::_FBXState, conn::_FBXConn, what::AbstractString)
    attr = _fbx_node_attribute(st, conn, what)
    attr === nothing && return Object3D(; name="")
    type = _fbx_is(_fbx_pvalue(attr, "CameraProjectionType"), 1) ? 1 : 0
    near = _fbx_get(attr, "NearPlane") !== nothing ? _fbx_num_or(_fbx_pvalue(attr, "NearPlane"), NaN, "$what NearPlane") / 1000 : 1.0
    far = _fbx_get(attr, "FarPlane") !== nothing ? _fbx_num_or(_fbx_pvalue(attr, "FarPlane"), NaN, "$what FarPlane") / 1000 : 1000.0
    width, height = 1.0, 1.0
    if _fbx_get(attr, "AspectWidth") !== nothing && _fbx_get(attr, "AspectHeight") !== nothing
        width = _fbx_num_or(_fbx_pvalue(attr, "AspectWidth"), NaN, "$what AspectWidth")
        height = _fbx_num_or(_fbx_pvalue(attr, "AspectHeight"), NaN, "$what AspectHeight")
    end
    fov = _fbx_get(attr, "FieldOfView") !== nothing ? _fbx_num_or(_fbx_pvalue(attr, "FieldOfView"), NaN, "$what FieldOfView") : 45.0
    has_focal = _fbx_truthy(_fbx_get(attr, "FocalLength"))
    type == 1 && return Object3D(; name="")    # orthographic cameras: an Object3D in three.js
    camera = _fmt_with_context("FBX: $what") do
        PerspectiveCamera(; fov=fov * (π / 180), aspect=width / height, near=near, far=far,
                          name="", rotation_driven=true)
    end
    camera.position = Vec3()
    if has_focal
        f = _fbx_num_or(_fbx_pvalue(attr, "FocalLength"), NaN, "$what FocalLength")
        _fmt_with_context(() -> set_focal_length!(camera, f), "FBX: $what FocalLength")
    end
    return camera
end

# createLight (FBXLoader.js:1244-1368).
function _fbx_create_light(st::_FBXState, conn::_FBXConn, what::AbstractString)
    attr = _fbx_node_attribute(st, conn, what)
    attr === nothing && return Object3D(; name="")
    type = _fbx_get(attr, "LightType") === nothing ? 0.0 : _fbx_num_or(_fbx_pvalue(attr, "LightType"), NaN, "$what LightType")
    color = _fbx_get(attr, "Color") === nothing ? Color3(1.0, 1.0, 1.0) : _fbx_color(_fbx_pvalue(attr, "Color"), "$what Color")
    intensity = _fbx_get(attr, "Intensity") === nothing ? 1.0 :
                _fbx_num_or(_fbx_pvalue(attr, "Intensity"), NaN, "$what Intensity") / 100
    _fbx_get(attr, "CastLightOnObject") !== nothing && _fbx_is(_fbx_pvalue(attr, "CastLightOnObject"), 0) && (intensity = 0.0)
    distance = 0.0
    if _fbx_get(attr, "FarAttenuationEnd") !== nothing
        if !(_fbx_get(attr, "EnableFarAttenuation") !== nothing && _fbx_is(_fbx_pvalue(attr, "EnableFarAttenuation"), 0))
            distance = _fbx_num_or(_fbx_pvalue(attr, "FarAttenuationEnd"), NaN, "$what FarAttenuationEnd")
        end
    end
    cast = _fbx_get(attr, "CastShadows") !== nothing && _fbx_is(_fbx_pvalue(attr, "CastShadows"), 1)
    return _fmt_with_context("FBX: $what") do
        if type == 0
            PointLight(; color, intensity, distance, decay=1.0, name="", cast_shadow=cast)
        elseif type == 1
            DirectionalLight(; color, intensity, name="", cast_shadow=cast)
        elseif type == 2
            angle = π / 3
            penumbra = 0.0
            if _fbx_get(attr, "OuterAngle") !== nothing
                outer = _fbx_num_or(_fbx_pvalue(attr, "OuterAngle"), NaN, "$what OuterAngle")
                angle = outer * (π / 180)
                if _fbx_get(attr, "InnerAngle") !== nothing
                    inner = _fbx_num_or(_fbx_pvalue(attr, "InnerAngle"), NaN, "$what InnerAngle")
                    penumbra = max(0.0, 1 - inner / outer)
                end
            elseif _fbx_get(attr, "InnerAngle") !== nothing
                angle = _fbx_num_or(_fbx_pvalue(attr, "InnerAngle"), NaN, "$what InnerAngle") * (π / 180)
            end
            SpotLight(; color, intensity, distance, angle, penumbra, decay=1.0, name="", cast_shadow=cast)
        else
            # An unknown LightType gives new PointLight(color, intensity): decay 2.
            PointLight(; color, intensity, name="", cast_shadow=cast)
        end
    end
end

# buildSkeleton (FBXLoader.js:1104-1149): a model that a cluster links to
# becomes a Bone; when several skins share it, each skin gets its own Bone
# and the earlier one becomes a child of the later.
# `clusters` maps a cluster id to its (skeleton, bone index) pairs in the
# order three.js's loops over skeletons and raw bones meet them.
function _fbx_cluster_index(skeletons)
    clusters = Dict{Int64,Vector{Tuple{_FBXSkeleton,Int}}}()
    for skeleton in skeletons, (i, raw) in enumerate(skeleton.raw_bones)
        push!(get!(() -> Tuple{_FBXSkeleton,Int}[], clusters, raw.id), (skeleton, i))
    end
    return clusters
end

function _fbx_build_skeleton(st::_FBXState, conn::_FBXConn, clusters, id::Int64, name)
    bone = nothing
    for parent in conn.parents
        for (skeleton, i) in get(clusters, parent.id, ())
            raw = skeleton.raw_bones[i]
            sub = bone
            bone = Bone(; name=_fbx_model_name(name))
            st.world[bone] = raw.transform_link
            st.model_id[bone] = id
            st.user_data[bone] = Dict{String,Any}("originalName" => name)
            skeleton.bones[i] = bone
            sub === nothing || _fbx_add!(bone, sub, "bone $id")
        end
    end
    return bone
end

# parseModels (FBXLoader.js:1048-1102).
function _fbx_parse_models(st::_FBXState, skeletons, geometry_map, material_map)
    models = Tuple{Int64,AbstractObject3D}[]
    index = Dict{Int64,AbstractObject3D}()
    clusters = _fbx_cluster_index(skeletons)
    for (id, node) in _fbx_object_entries(st, "Model")
        what = "model $id"
        conn = _fbx_conn(st, id, what)
        attr_name = _fbx_get(node, "attrName")
        model = _fbx_build_skeleton(st, conn, clusters, id, attr_name)
        if model === nothing
            type = _fbx_get(node, "attrType")
            model = if type == "Camera"
                _fbx_create_camera(st, conn, what)
            elseif type == "Light"
                _fbx_create_light(st, conn, what)
            elseif type == "Mesh"
                _fbx_create_mesh(st, conn, geometry_map, material_map, what)
            elseif type == "NurbsCurve"
                _fbx_create_curve(st, conn, geometry_map, what)
            elseif type == "LimbNode" || type == "Root"
                Bone(; name="")
            else
                Group(; name="")
            end
            model.name = _fbx_model_name(attr_name)
            st.user_data[model] = Dict{String,Any}("originalName" => attr_name)
            st.model_id[model] = id
        end
        st.tdata[model] = _fbx_transform_data(node, what)
        push!(models, (id, model))
        index[id] = model
    end
    _fbx_apply_vertex_colors!(st, models)
    return models, index
end

# setLookAtProperties (FBXLoader.js:1514-1550). Lights aim their target at
# the LookAtProperty model's translation (three.js adds the target object to
# the root group; Diff3D keeps it as the light's world-space target, with the
# root's Z-up rotation applied); other models turn their +z (cameras and
# lights their -z) towards it.
function _fbx_set_look_at!(st::_FBXState, model::AbstractObject3D, node::_FBXObj, targets, what::AbstractString)
    _fbx_has(node, "LookAtProperty") || return nothing
    for child in _fbx_conn(st, st.model_id[model], what).children
        child.relationship == "LookAtProperty" || continue
        target = _fbx_object(st, "Model", child.id)
        target === nothing && _fbx_error("$what looks at model $(child.id), which is not a model")
        _fbx_has(target, "Lcl_Translation") || continue
        pos = _fbx_vec3(_fbx_pvalue(target, "Lcl_Translation"), "model $(child.id) Lcl Translation")
        pos === nothing && _fbx_error("model $(child.id) Lcl Translation is not three finite numbers")
        if model isa DirectionalLight || model isa SpotLight
            push!(targets, (model, pos))
        else
            eye_order = model isa AbstractCamera || model isa AbstractLight
            m = eye_order ? mat4_look_at_rotation(Vec3(), pos, Vec3(0.0, 1.0, 0.0)) :
                            mat4_look_at_rotation(pos, Vec3(), Vec3(0.0, 1.0, 0.0))
            _fbx_set_quaternion!(model, quat_from_rotation_matrix(m))
        end
    end
    return nothing
end

# Object3D.traverse order.
function _fbx_traverse(f, obj::AbstractObject3D)
    f(obj)
    for c in copy(get_children(obj))
        _fbx_traverse(f, c)
    end
    return nothing
end

# parsePoseNodes (FBXLoader.js:1617-1653): node id => bind matrix.
function _fbx_pose_nodes(st::_FBXState)
    out = Dict{String,Mat4{Float64}}()
    for (id, pose) in _fbx_object_entries(st, "Pose")
        _fbx_get(pose, "attrType") == "BindPose" || continue
        nb = _fbx_get(pose, "NbPoseNodes")
        count = nb isa AbstractString ? _js_number(String(nb), 1, ncodeunits(nb)) : _fbx_number(nb)
        (count !== nothing && count > 0) || continue
        nodes = _fbx_get(pose, "PoseNode")
        list = nodes isa Vector{Any} ? nodes : Any[nodes]
        for pn in list
            pn isa _FBXObj || _fbx_error("pose $id has a PoseNode that is not a node")
            node_id = _fbx_get(pn, "Node")
            matrix = _fbx_get(pn, "Matrix")
            a = _fbx_get(matrix, "a")
            (a isa AbstractVector && length(a) >= 16 && all(x -> x isa Real && isfinite(x), view(a, 1:16))) ||
                _fbx_error("pose $id PoseNode $(repr(node_id)) has no 16-number Matrix")
            out[_fbx_key(node_id isa Real && !(node_id isa Bool) ? (node_id isa Int64 ? node_id : Float64(node_id)) : node_id)] =
                Mat4(ntuple(k -> Float64(a[k]), 16))
        end
    end
    return out
end

# addGlobalSceneSettings (FBXLoader.js:1655-1685).
function _fbx_global_settings!(st::_FBXState)
    gs = _fbx_get(st.tree, "GlobalSettings")
    _fbx_has(st.tree, "GlobalSettings") || return nothing
    if _fbx_has(gs, "AmbientColor")
        c = _fbx_vec3(_fbx_pvalue(gs, "AmbientColor"), "GlobalSettings AmbientColor")
        c === nothing && _fbx_error("GlobalSettings AmbientColor is not three finite numbers")
        if c.x != 0 || c.y != 0 || c.z != 0
            color = Color3(_threejs_srgb_to_linear(c.x), _threejs_srgb_to_linear(c.y), _threejs_srgb_to_linear(c.z))
            add!(st.root, AmbientLight(; color, intensity=1.0, name=""))
        end
    end
    if _fbx_has(gs, "UnitScaleFactor")
        get!(() -> Dict{String,Any}(), st.user_data, st.root)["unitScaleFactor"] = _fbx_pvalue(gs, "UnitScaleFactor")
    end
    return nothing
end

# ========================== Images and textures ==========================

# An image three.js hands to a texture loader (parseImages and parseImage,
# FBXLoader.js:269-385): embedded bytes, or a file name under base_path.
struct _FBXImage
    name::String                       # the file name (RelativeFilename || Filename)
    bytes::Union{Nothing,Vector{UInt8}}  # embedded Content, or nothing for a file
end

# parseImage's MIME type from the extension; nothing for one three.js skips.
function _fbx_image_extension(name::String)
    dot = findlast('.', name)
    ext = lowercase(dot === nothing ? name : name[nextind(name, dot):end])
    return ext in ("bmp", "jpg", "jpeg", "png", "tif", "tga", "webp") ? ext : nothing
end

function _fbx_parse_images(st::_FBXState)
    entries = Tuple{Int64,String}[]
    blobs = Dict{String,_FBXImage}()
    for (id, node) in _fbx_object_entries(st, "Video")
        rel = _fbx_get(node, "RelativeFilename")
        name = _fbx_truthy(rel) ? rel : _fbx_get(node, "Filename")
        name isa String || _fbx_error("video $id has no file name")
        push!(entries, (id, name))
        content = _fbx_get(node, "Content")
        bytes = if content isa _FBXBuffer && !isempty(content.data)
            content.data
        elseif content isa String && !isempty(content)
            try
                _gltf_base64_decode_strict(content)
            catch err
                # _gltf_base64_decode_strict reports bad base64 with error().
                err isa ErrorException || rethrow()
                _fbx_error("video $id Content is not valid base64")
            end
        else
            nothing
        end
        bytes === nothing && continue
        # parseImage returns undefined for other extensions; the blob entry is then undefined.
        _fbx_image_extension(name) === nothing && (delete!(blobs, name); continue)
        blobs[name] = _FBXImage(name, bytes)
    end
    images = Dict{Int64,_FBXImage}()
    for (id, name) in entries
        images[id] = get(blobs, name, _FBXImage(String(last(split(name, '\\'))), nothing))
    end
    return images
end

# A Texture node (parseTexture, FBXLoader.js:411-499). three.js decodes the
# image asynchronously; Diff3D decodes it when a material uses the texture,
# with the colour space the materials gave it (they set it on the shared
# texture object, so sRGB wins once any material uses it as a colour map).
mutable struct _FBXTexture
    id::Int64
    image::Union{Nothing,_FBXImage}
    wrap_s::Symbol
    wrap_t::Symbol
    repeat::Vec2{Float64}
    offset::Vec2{Float64}
    srgb::Bool
    built::Union{Nothing,Texture}
    cube::Union{Nothing,CubeTexture}
    name::String                       # texture.name = textureNode.attrName (417)
end

# Two numbers of a texture Scaling or Translation. An ASCII file keeps a
# "Vector" property as the text "x,y,z", which three.js indexes by character;
# Diff3D reads the numbers, as FBX defines them.
function _fbx_vec2_value(v, what::String)
    vals = v isa AbstractString ? _fbx_parse_number_array(v) : v
    (vals isa AbstractVector && length(vals) >= 2 && all(x -> x isa Real && !(x isa Bool) && isfinite(x), view(vals, 1:2))) ||
        _fbx_error("$what is not two finite numbers (got $(repr(v)))")
    return Vec2(Float64(vals[1]), Float64(vals[2]))
end

function _fbx_parse_textures(st::_FBXState, images)
    out = Dict{Int64,_FBXTexture}()
    for (id, node) in _fbx_object_entries(st, "Texture")
        what = "texture $id"
        _fbx_get(node, "FileName") isa String || _fbx_error("$what has no FileName")
        conn = _fbx_conn(st, id, what)
        image = isempty(conn.children) ? nothing : get(images, conn.children[1].id, nothing)
        wrap(key) = (p = _fbx_get(node, key); p === nothing || _fbx_is(_fbx_pvalue(node, key), 0)) ? :repeat : :clamp
        repeat = _fbx_has(node, "Scaling") ? _fbx_vec2_value(_fbx_pvalue(node, "Scaling"), "$what Scaling") : Vec2(1.0, 1.0)
        offset = _fbx_has(node, "Translation") ? _fbx_vec2_value(_fbx_pvalue(node, "Translation"), "$what Translation") : Vec2(0.0, 0.0)
        out[id] = _FBXTexture(id, image, wrap("WrapModeU"), wrap("WrapModeV"), repeat, offset, false, nothing, nothing,
                              _fbx_attr_name(node))
    end
    return out
end

function _fbx_decode_image(st::_FBXState, img::_FBXImage, what::String)
    bytes = img.bytes
    source = bytes === nothing ? img.name : "embedded"
    if bytes === nothing
        path = normpath(st.base_path * "/" * img.name)
        isfile(path) || _fbx_error("$what image \"$(img.name)\" was not found at $path")
        bytes = try
            read(path)
        catch err
            err isa SystemError || rethrow()
            _fbx_error("$what image \"$(img.name)\" could not be read: $(sprint(showerror, err))")
        end
    end
    data = if _fbx_is_tiff_bytes(bytes)
        # TIFF, as TIFFLoader decodes it (load_tiff).
        _fmt_rethrow_as_argument(() -> _decode_tiff(bytes), "FBX: $what image \"$(img.name)\"")
    elseif _fbx_image_extension(img.name) == "tga" && !_is_png_bytes(bytes) && !_is_jpeg_bytes(bytes)
        _fmt_rethrow_as_argument(() -> _decode_tga(bytes), "FBX: $what image \"$(img.name)\"")
    else
        (_is_png_bytes(bytes) || _is_jpeg_bytes(bytes)) ||
            _fbx_error("$what image \"$(img.name)\" is not a PNG, JPEG, TGA or TIFF image (Diff3D decodes no other kind)")
        _fmt_rethrow_as_argument(() -> _decode_image_bytes(bytes, img.name), "FBX: $what image \"$(img.name)\"")
    end
    return data, source
end

# A classic TIFF header: "II*\0" (little-endian) or "MM\0*" (big-endian).
_fbx_is_tiff_bytes(b::Vector{UInt8}) =
    length(b) >= 4 && ((b[1] == 0x49 && b[2] == 0x49 && b[3] == 0x2a && b[4] == 0x00) ||
                       (b[1] == 0x4d && b[2] == 0x4d && b[3] == 0x00 && b[4] == 0x2a))

# With missing_textures=:skip, whether the external image of `t` is not
# there: three.js's TextureLoader then fails and the texture stays empty, so
# the slot is left out and recorded.
function _fbx_skip_missing(st::_FBXState, img::_FBXImage, slot::Symbol)
    (st.missing === nothing || img.bytes !== nothing) && return false
    path = normpath(st.base_path * "/" * img.name)
    isfile(path) && return false
    _record_missing_texture!(st.missing, slot, img.name, path)
    return true
end

# The Diff3D texture for a material slot, built once per Texture node, or
# nothing for an image skipped under missing_textures=:skip.
function _fbx_texture(st::_FBXState, t::_FBXTexture, slot::Symbol)
    t.built === nothing || return t.built
    what = "texture $(t.id)"
    # loadTexture's placeholder (487-488) has no image to draw.
    t.image === nothing && _fbx_error("$what has no image (its first child is not a Video)")
    _fbx_skip_missing(st, t.image, slot) && return nothing
    data, source = _fbx_decode_image(st, t.image, what)
    tex = _fmt_with_context("FBX: $what") do
        Texture(data; wrap_s=t.wrap_s, wrap_t=t.wrap_t, filter=:bilinear, min_filter=:linear_mipmap_linear,
                mag_filter=:linear, colorspace=t.srgb ? :srgb : :linear, offset=t.offset, repeat=t.repeat)
    end
    generate_mipmaps!(tex)
    st.texture_source[tex] = source
    st.texture_names[tex] = t.name
    t.built = tex
    return tex
end

# envMap with EquirectangularReflectionMapping: WebGLRenderer turns it into a
# cube map whose faces are image.height pixels (WebGLCubeMaps, built
# three.module.js:3890); Diff3D materials take a CubeTexture.
function _fbx_env_texture(st::_FBXState, t::_FBXTexture)
    t.cube === nothing || return t.cube
    tex = _fbx_texture(st, t, :envmap)
    tex === nothing && return nothing
    cube = _fmt_with_context(() -> equirectangular_to_cubemap(tex; size=size(tex.data, 1)), "FBX: texture $(t.id) as an environment map")
    st.texture_source[cube] = st.texture_source[tex]
    st.env_source[cube] = tex
    st.texture_names[cube] = t.name
    t.cube = cube
    return cube
end

# ========================== Materials ==========================

const _FBX_SRGB_SLOTS = (:map, :emissive_map, :envmap, :specular_map)

# The texture slot of a material connection (parseParameters, 664-746);
# nothing for the relationships three.js skips.
function _fbx_texture_slot(rel)
    rel == "Bump" && return :bump_map
    rel == "Maya|TEX_ao_map" && return :ao_map
    (rel == "DiffuseColor" || rel == "Maya|TEX_color_map") && return :map
    rel == "DisplacementColor" && return :displacement_map
    rel == "EmissiveColor" && return :emissive_map
    (rel == "NormalMap" || rel == "Maya|TEX_normal_map") && return :normal_map
    rel == "ReflectionColor" && return :envmap
    rel == "SpecularColor" && return :specular_map
    (rel == "TransparentColor" || rel == "TransparencyFactor") && return :alpha_map
    return nothing
end

# getTexture (753-765): a LayeredTexture stands for its first layer.
function _fbx_material_texture(st::_FBXState, textures, id::Int64)
    if _fbx_object(st, "LayeredTexture", id) !== nothing
        c = _fbx_conn(st, id, "layered texture $id")
        isempty(c.children) && _fbx_error("layered texture $id has no layers")
        id = c.children[1].id
    end
    return get(textures, id, nothing)
end

# parseFloat of a property value.
function _fbx_parse_float_value(v, what::String)
    x = v isa AbstractString ? _js_parse_float(v) : _fbx_number(v)
    (x === nothing || isnan(x)) && _fbx_error("$what is not a number (got $(repr(v)))")
    return x
end

function _fbx_finite_value(v, what::String)
    x = _fbx_number(v)
    (x !== nothing && isfinite(x)) || _fbx_error("$what is not a finite number (got $(repr(v)))")
    return x
end

# The node's attrName, "" when it has none (three.js names an object
# undefined then, or keeps its default "").
_fbx_attr_name(node::_FBXObj) = (a = _fbx_get(node, "attrName"); a isa String ? a : "")

_fbx_ptype(node, key) = (p = _fbx_get(node, key); p isa _FBXObj ? _fbx_get(p, "type") : nothing)

# parseMaterials, parseMaterial and parseParameters (FBXLoader.js:502-750).
function _fbx_parse_materials(st::_FBXState, textures)
    nodes = Tuple{Int64,_FBXObj,Symbol,Vector{Tuple{Symbol,_FBXTexture}},Bool}[]
    for (id, node) in _fbx_object_entries(st, "Material")
        what = "material $id"
        # Unused materials, with no connections, are skipped (540-541).
        haskey(st.conns, id) || continue
        type = _fbx_get(node, "ShadingModel")
        type isa _FBXObj && (type = _fbx_get(type, "value"))
        type isa String || _fbx_error("$what has no ShadingModel")
        kind = lowercase(type) == "lambert" ? :lambert : :phong
        slots = Tuple{Symbol,_FBXTexture}[]
        alpha = false
        for child in st.conns[id].children
            slot = _fbx_texture_slot(child.relationship)
            slot === nothing && continue
            slot === :alpha_map && (alpha = true)
            t = _fbx_material_texture(st, textures, child.id)
            t === nothing && continue          # setValues skips an undefined parameter
            slot in _FBX_SRGB_SLOTS && (t.srgb = true)
            push!(slots, (slot, t))
        end
        push!(nodes, (id, node, kind, slots, alpha))
    end
    out = Dict{Int64,Any}()
    for (id, node, kind, slots, alpha) in nodes
        out[id] = _fbx_build_material(st, id, node, kind, slots, alpha)
        st.material_name[id] = _fbx_attr_name(node)   # material.name = materialNode.attrName (563)
    end
    return out
end

function _fbx_build_material(st::_FBXState, id::Int64, node::_FBXObj, kind::Symbol, slots, alpha::Bool)
    what = "material $id"
    kw = Dict{Symbol,Any}()
    has(key) = _fbx_truthy(_fbx_get(node, key))
    color_of(key) = _fbx_color(_fbx_pvalue(node, key), "$what $key")
    has("BumpFactor") && (kw[:bump_scale] = _fbx_finite_value(_fbx_pvalue(node, "BumpFactor"), "$what BumpFactor"))
    if has("Diffuse")
        kw[:color] = color_of("Diffuse")
    elseif has("DiffuseColor") && _fbx_ptype(node, "DiffuseColor") in ("Color", "ColorRGB")
        kw[:color] = color_of("DiffuseColor")
    end
    has("DisplacementFactor") && (kw[:displacement_scale] = _fbx_finite_value(_fbx_pvalue(node, "DisplacementFactor"), "$what DisplacementFactor"))
    if has("Emissive")
        kw[:emissive] = color_of("Emissive")
    elseif has("EmissiveColor") && _fbx_ptype(node, "EmissiveColor") in ("Color", "ColorRGB")
        kw[:emissive] = color_of("EmissiveColor")
    end
    has("EmissiveFactor") && (kw[:emissive_intensity] = _fbx_parse_float_value(_fbx_pvalue(node, "EmissiveFactor"), "$what EmissiveFactor"))
    # Blender's transparency rule (615-639).
    opacity = 1 - (has("TransparencyFactor") ? _fbx_parse_float_value(_fbx_pvalue(node, "TransparencyFactor"), "$what TransparencyFactor") : 0.0)
    if opacity == 1 || opacity == 0
        opacity = has("Opacity") ? _fbx_parse_float_value(_fbx_pvalue(node, "Opacity"), "$what Opacity") : 1.0
    end
    transparent = opacity < 1.0 || alpha
    # Diff3D materials take an opacity in [0, 1]. WebGL clamps the fragment
    # alpha to [0, 1], so a clamped opacity draws the same, except above 1
    # in a transparent material, whose alpha is opacity times the alpha
    # map's (an opaque one draws with alpha 1, opaque_fragment).
    (opacity > 1 && transparent) &&
        _fbx_error("$what has the opacity $opacity, above 1, with an alpha map, which Diff3D's materials cannot draw")
    kw[:opacity] = clamp(opacity, 0.0, 1.0)
    kw[:transparent] = transparent
    has("ReflectionFactor") && (kw[:reflectivity] = _fbx_finite_value(_fbx_pvalue(node, "ReflectionFactor"), "$what ReflectionFactor"))
    if kind === :phong
        has("Shininess") && (kw[:shininess] = _fbx_finite_value(_fbx_pvalue(node, "Shininess"), "$what Shininess"))
        if has("Specular")
            kw[:specular] = color_of("Specular")
        elseif has("SpecularColor") && _fbx_ptype(node, "SpecularColor") == "Color"
            kw[:specular] = color_of("SpecularColor")
        end
    end
    lambert_envmap = kind === :lambert && any(s -> first(s) === :envmap, slots)
    for (slot, t) in slots
        if slot === :envmap
            env = _fbx_env_texture(st, t)
            env === nothing || (kw[:envmap] = env)
        elseif kind === :lambert && slot === :specular_map
            # MeshLambertMaterial reads specularMap only to scale the
            # environment reflection (envmap_fragment); its lighting
            # (RE_Direct_Lambert) ignores it. Without an envMap it has no
            # effect and is dropped.
            lambert_envmap &&
                _fbx_error("$what is a Lambert material with a specular map and an environment map, which Diff3D's MeshLambertMaterial cannot draw")
        else
            tex = _fbx_texture(st, t, slot)
            tex === nothing || (kw[slot] = tex)
        end
    end
    kw[:name] = _fbx_attr_name(node)        # material.name = name (FBXLoader.js:563)
    return _fmt_with_context("FBX: $what") do
        kind === :lambert ? MeshLambertMaterial(; kw...) : MeshPhongMaterial(; kw...)
    end
end

# ========================== Skin binding ==========================

# Object3D.updateMatrixWorld(true) from the stored parent matrixWorld.
function _fbx_update_world!(st::_FBXState, obj::AbstractObject3D)
    st.world[obj] = _fbx_world(st, get_parent(obj)) * _fbx_local(obj)
    foreach(c -> _fbx_update_world!(st, c), get_children(obj))
    return nothing
end

# bindSkeleton (FBXLoader.js:1552-1614): bone inverses from the clusters'
# TransformLink, bound at the mesh's world matrix.
function _fbx_bind_skeletons!(st::_FBXState, skeletons, geometry_map, index)
    for skel in skeletons
        what = "skin $(skel.id)"
        bones = Bone[]
        inverses = Mat4{Float64}[]
        for (i, raw) in enumerate(skel.raw_bones)
            bone = skel.bones[i]
            bone === nothing && _fbx_error("$what cluster $(raw.id) is not linked to a bone model")
            push!(bones, bone)
            push!(inverses, _fbx_invert(raw.transform_link, "$what cluster $(raw.id) TransformLink"))
        end
        for parent in _fbx_conn(st, skel.id, what).parents
            haskey(geometry_map, parent.id) || continue
            for gp in _fbx_conn(st, parent.id, "geometry $(parent.id)").parents
                model = get(index, gp.id, nothing)
                model === nothing && continue
                mwhat = "model $(gp.id)"
                parts = haskey(st.multi_material, model) ? get_children(model)[1:st.multi_material[model]] : AbstractObject3D[model]
                all(p -> p isa SkinnedMesh, parts) || _fbx_error("$mwhat uses skinned geometry $(parent.id) and is not a mesh")
                _fbx_update_world!(st, model)
                bind = st.world[model]
                _fbx_invert(bind, "$mwhat world matrix (its skin's bind matrix)")
                # One Skeleton per model (1602), shared by a multi-material model's parts.
                skeleton = _fmt_with_context(() -> Skeleton(copy(bones), copy(inverses)), "FBX: $what")
                for p in parts
                    _fmt_with_context(() -> bind_skeleton!(p, skeleton, bind; calculate_inverses=false), "FBX: $mwhat")
                end
            end
        end
    end
    return nothing
end

# ========================== Animation ==========================
# AnimationParser (FBXLoader.js:2627-3445). Tracks hold their target object,
# as Diff3D tracks do, where three.js names it ("modelName.position") and
# binds the first object of that name; a file with two models of one name
# animates each model here.

# convertFBXTimeToSeconds (4419-4423): FBX time is in 1/46186158000 s.
const _FBX_TICKS_PER_SECOND = 46186158000.0

# Per key, the interpolation of the segment it starts (key_interpolation=:fbx):
# mode, (right slope, next key's left slope) and their weights.
struct _FBXCurveKeys
    modes::Vector{Symbol}                  # :constant, :constant_next, :linear or :cubic
    slopes::Vector{NTuple{2,Float64}}
    weights::Vector{NTuple{2,Float64}}
end

struct _FBXCurve
    times::Vector{Float64}    # seconds
    values::Vector{Float64}
    keys::Union{Nothing,_FBXCurveKeys}   # read only under key_interpolation=:fbx
end

struct _FBXCurveNode
    attr::String
    curves::Dict{String,_FBXCurve}   # "x", "y", "z" or "morph"
end

# One entry of a layer (parseAnimationLayers, 2768-2907): a curve node and
# the model it animates; morph_name is the blend shape channel's name for a
# DeformPercent curve node and nothing for a transform one.
struct _FBXLayerEntry
    model_id::Int64
    node::_FBXCurveNode
    morph_name::Union{Nothing,String}
end

# KeyTime and KeyValueFloat of an AnimationCurve (parseAnimationCurves,
# 2713-2764). Diff3D's tracks need increasing key times and finite values,
# which three.js does not check.
function _fbx_curve(id::Int64, node::_FBXObj, with_keys::Bool)
    what = "animation curve $id"
    kt = _fbx_array_of(node, "KeyTime", what)
    kv = _fbx_array_of(node, "KeyValueFloat", what)
    length(kt) == length(kv) || _fbx_error("$what has $(length(kt)) key times but $(length(kv)) values")
    times = Vector{Float64}(undef, length(kt))
    values = Vector{Float64}(undef, length(kv))
    for i in eachindex(kt)
        t = _fbx_number(kt[i])
        v = _fbx_number(kv[i])
        (t !== nothing && isfinite(t)) || _fbx_error("$what has a key time that is not a finite number")
        (v !== nothing && isfinite(v)) || _fbx_error("$what has a key value that is not a finite number")
        times[i] = t / _FBX_TICKS_PER_SECOND
        values[i] = v
        i > 1 && times[i] <= times[i - 1] && _fbx_error("$what has key times that do not increase")
    end
    return _FBXCurve(times, values, with_keys ? _fbx_curve_keys(node, length(times), what) : nothing)
end

# parseAnimationCurveNodes and parseAnimationCurves (2680-2764).
function _fbx_curve_nodes(st::_FBXState)
    nodes = Dict{Int64,_FBXCurveNode}()
    for (id, node) in _fbx_object_entries(st, "AnimationCurveNode")
        attr = _fbx_get(node, "attrName")
        attr isa String || _fbx_error("animation curve node $id has no name")
        # attrName.match( /S|R|T|DeformPercent/ ) (2690).
        any(c -> c in ('S', 'R', 'T'), attr) || occursin("DeformPercent", attr) || continue
        nodes[id] = _FBXCurveNode(attr, Dict{String,_FBXCurve}())
    end
    for (id, node) in _fbx_object_entries(st, "AnimationCurve")
        curve = _fbx_curve(id, node, st.key_interpolation === :fbx)
        conn = get(st.conns, id, nothing)
        conn === nothing && continue
        isempty(conn.parents) && continue
        parent = conn.parents[1]
        rel = parent.relationship
        rel isa String || _fbx_error("animation curve $id is connected to $(parent.id) without a property name")
        axis = occursin('X', rel) ? "x" : occursin('Y', rel) ? "y" : occursin('Z', rel) ? "z" :
               occursin("DeformPercent", rel) ? "morph" : nothing
        axis === nothing && continue
        # three.js throws a TypeError for an X, Y or Z curve of a curve node
        # it did not keep (2743); such a node animates a property three.js
        # does not read (Visibility, a light's Color), so it is skipped here,
        # as three.js skips a DeformPercent curve (2753).
        cn = get(nodes, parent.id, nothing)
        cn === nothing && continue
        cn.curves[axis] = curve
    end
    return nodes
end

function _fbx_first_parent(st::_FBXState, id::Int64, what::String)
    c = _fbx_conn(st, id, what)
    isempty(c.parents) && _fbx_error("$what has no parent")
    return c.parents[1].id
end

# parseAnimationLayers (2768-2907).
function _fbx_animation_layers(st::_FBXState, nodes)
    layers = Dict{Int64,Vector{_FBXLayerEntry}}()
    for (lid, _) in _fbx_object_entries(st, "AnimationLayer")
        entries = _FBXLayerEntry[]
        layers[lid] = entries
        conn = get(st.conns, lid, nothing)
        conn === nothing && continue
        for child in conn.children
            cn = get(nodes, child.id, nothing)
            cn === nothing && continue
            what = "animation curve node $(child.id)"
            parents = [p for p in _fbx_conn(st, child.id, what).parents if p.relationship !== nothing]
            isempty(parents) && continue
            if any(k -> haskey(cn.curves, k), ("x", "y", "z"))
                model_id = parents[1].id
                # "Encountered a unused curve" (2810-2813).
                _fbx_object(st, "Model", model_id) === nothing && continue
                push!(entries, _FBXLayerEntry(model_id, cn, nothing))
            elseif haskey(cn.curves, "morph")
                channel = parents[1].id
                morpher = _fbx_first_parent(st, channel, "blend shape channel $channel")
                geo = _fbx_first_parent(st, morpher, "blend shape $morpher")
                model_id = _fbx_first_parent(st, geo, "geometry $geo")
                _fbx_object(st, "Model", model_id) === nothing &&
                    _fbx_error("$what animates blend shape channel $channel, whose geometry $geo is not under a model")
                deformer = _fbx_object(st, "Deformer", channel)
                deformer === nothing && _fbx_error("$what animates $channel, which is not a blend shape channel")
                name = _fbx_get(deformer, "attrName")
                name isa String || _fbx_error("blend shape channel $channel has no name to find its morph target by")
                push!(entries, _FBXLayerEntry(model_id, cn, name))
            end
        end
    end
    return layers
end

# Quaternion.multiplyQuaternions, Quaternion.slerp and
# Euler.setFromQuaternion of three.js r186 with its operation order, so the
# Float32 key values come out the same.
_fbx_qmul(a::Quaternion{Float64}, b::Quaternion{Float64}) = Quaternion(
    a.x * b.w + a.w * b.x + a.y * b.z - a.z * b.y,
    a.y * b.w + a.w * b.y + a.z * b.x - a.x * b.z,
    a.z * b.w + a.w * b.z + a.x * b.y - a.y * b.x,
    a.w * b.w - a.x * b.x - a.y * b.y - a.z * b.z)
_fbx_qneg(q::Quaternion{Float64}) = Quaternion(-q.x, -q.y, -q.z, -q.w)

function _fbx_slerp(a::Quaternion{Float64}, b::Quaternion{Float64}, t::Float64)
    x, y, z, w = b.x, b.y, b.z, b.w
    d = quat_dot(a, b)
    if d < 0
        x, y, z, w = -x, -y, -z, -w
        d = -d
    end
    s = 1 - t
    if d < 0.9995
        theta = acos(d)
        sn = sin(theta)
        s = sin(s * theta) / sn
        t = sin(t * theta) / sn
        return Quaternion(a.x * s + x * t, a.y * s + y * t, a.z * s + z * t, a.w * s + w * t)
    end
    q = Quaternion(a.x * s + x * t, a.y * s + y * t, a.z * s + z * t, a.w * s + w * t)
    l = sqrt(q.x * q.x + q.y * q.y + q.z * q.z + q.w * q.w)
    l == 0 && return Quaternion(0.0, 0.0, 0.0, 1.0)
    l = 1 / l
    return Quaternion(q.x * l, q.y * l, q.z * l, q.w * l)
end

function _fbx_euler_from_quat(q::Quaternion{Float64}, order::Symbol)
    x, y, z, w = q.x, q.y, q.z, q.w
    x2, y2, z2 = x + x, y + y, z + z
    xx, xy, xz = x * x2, x * y2, x * z2
    yy, yz, zz = y * y2, y * z2, z * z2
    wx, wy, wz = w * x2, w * y2, w * z2
    m11, m12, m13 = 1 - (yy + zz), xy - wz, xz + wy
    m21, m22, m23 = xy + wz, 1 - (xx + zz), yz - wx
    m31, m32, m33 = xz - wy, yz + wx, 1 - (xx + yy)
    lim = 0.9999999
    if order === :XYZ
        b = asin(clamp(m13, -1.0, 1.0))
        return abs(m13) < lim ? (atan(-m23, m33), b, atan(-m12, m11)) : (atan(m32, m22), b, 0.0)
    elseif order === :YXZ
        a = asin(-clamp(m23, -1.0, 1.0))
        return abs(m23) < lim ? (a, atan(m13, m33), atan(m21, m22)) : (a, atan(-m31, m11), 0.0)
    elseif order === :ZXY
        a = asin(clamp(m32, -1.0, 1.0))
        return abs(m32) < lim ? (a, atan(-m31, m33), atan(-m12, m22)) : (a, 0.0, atan(m21, m11))
    elseif order === :ZYX
        b = asin(-clamp(m31, -1.0, 1.0))
        return abs(m31) < lim ? (atan(m32, m33), b, atan(m21, m11)) : (0.0, b, atan(-m12, m22))
    elseif order === :YZX
        c = asin(clamp(m21, -1.0, 1.0))
        return abs(m21) < lim ? (atan(-m23, m22), atan(-m31, m11), c) : (0.0, atan(m13, m33), c)
    else  # :XZY
        c = asin(-clamp(m12, -1.0, 1.0))
        return abs(m12) < lim ? (atan(m32, m22), atan(m13, m11), c) : (atan(-m23, m33), 0.0, c)
    end
end

_fbx_f32v(v::Float64) = Float64(Float32(v))
_fbx_deg(v::Float64) = v * (π / 180)

# getTimesForAllAxes (3182-3220): the sorted, distinct key times of the axes.
function _fbx_merged_times(curves::Dict{String,_FBXCurve})
    times = Float64[]
    for k in ("x", "y", "z")
        haskey(curves, k) && append!(times, curves[k].times)
    end
    return unique!(sort!(times))
end

# synchronizeCurve and sampleCurveValue (3286-3337): an axis's values at
# the merged key times, linear between its keys and its end values outside
# them. sampleCurveValue scans the keys from the start for each time; the
# merged times increase, so one forward walk finds the same segment (the
# first i with times[i] <= t <= times[i + 1]) in linear time.
function _fbx_sync(curves::Dict{String,_FBXCurve}, axis::String, times::Vector{Float64}, initial::Float64)
    c = get(curves, axis, nothing)
    c === nothing && return fill(initial, length(times))
    length(c.times) == length(times) && return c.values
    isempty(c.times) && return fill(initial, length(times))
    ct, cv = c.times, c.values
    out = Vector{Float64}(undef, length(times))
    i = 1
    for (k, t) in enumerate(times)
        if t <= ct[1]
            out[k] = cv[1]
        elseif t >= ct[end]
            out[k] = cv[end]
        else
            # ct[i] < t <= ct[i + 1] after the walk (ct[1] < t < ct[end]).
            while ct[i + 1] < t
                i += 1
            end
            alpha = (t - ct[i]) / (ct[i + 1] - ct[i])
            out[k] = cv[i] * (1 - alpha) + cv[i + 1] * alpha
        end
    end
    return out
end

function _fbx_track(f, what::String)
    return _fmt_with_context(f, "FBX: $what")
end

# generateVectorTrack (3064-3070). three.js fills an axis between its keys
# with its last key (getKeyframeTrackValues, 3224-3280), or with the model's
# value before its first key; Diff3D interpolates each axis between its keys
# and holds its end keys outside them, as FBX curves are evaluated and as
# three.js itself does for rotations (synchronizeCurve).
function _fbx_vector_track(obj, curves, initial::Vec3{Float64}, property::Symbol, what::String)
    # KeyframeTrack throws for a track with no keys, as three.js does.
    times = _fbx_merged_times(curves)
    xs = _fbx_sync(curves, "x", times, initial.x)
    ys = _fbx_sync(curves, "y", times, initial.y)
    zs = _fbx_sync(curves, "z", times, initial.z)
    values = [Vec3(_fbx_f32v(xs[i]), _fbx_f32v(ys[i]), _fbx_f32v(zs[i])) for i in eachindex(times)]
    return _fbx_track(() -> KeyframeTrack(obj, property, _fbx_f32v.(times), values, :linear), "$what $property track")
end

# interpolateRotations (3343-3445). A span of 180 degrees or more on an axis
# is resampled by slerp; three.js's loop starts at t = 0, repeating the
# previous key's time, and never adds the span's end key (3421-3432), so the
# rotation stops short of it. Diff3D leaves out the repeat and keeps the end
# key. The samples all lie on the one slerp arc from the start to the end
# key, so their number changes no rotation. three.js takes span / 180 steps,
# a loop that never ends for a span of 1e30 degrees; Diff3D takes at most
# _FBX_MAX_SPAN_STEPS steps, a span of 64800 degrees (180 turns). That bounds
# the keys one key can add, so parsing stays linear in the file size.
const _FBX_MAX_SPAN_STEPS = 360.0
function _fbx_interpolate_rotations(times, xs, ys, zs, order::Symbol)
    out_t = Float64[times[1]]
    out_v = NTuple{3,Float64}[(_fbx_deg(xs[1]), _fbx_deg(ys[1]), _fbx_deg(zs[1]))]
    for i in 2:length(times)
        a = (xs[i - 1], ys[i - 1], zs[i - 1])
        b = (xs[i], ys[i], zs[i])
        span = (abs(b[1] - a[1]), abs(b[2] - a[2]), abs(b[3] - a[3]))
        if span[1] >= 180 || span[2] >= 180 || span[3] >= 180
            n = min(max(span...) / 180, _FBX_MAX_SPAN_STEPS)
            q1 = quat_from_euler(_fbx_deg(a[1]), _fbx_deg(a[2]), _fbx_deg(a[3]); order=order)
            q2 = quat_from_euler(_fbx_deg(b[1]), _fbx_deg(b[2]), _fbx_deg(b[3]); order=order)
            quat_dot(q1, q2) < 0 && (q2 = _fbx_qneg(q2))
            t0 = times[i - 1]
            dt = times[i] - t0
            t = 1 / n
            while t < 1
                # A sample whose time, stored as Float32, is that of the key
                # before it or of the end key cannot be told from that key.
                s = t0 + t * dt
                if _fbx_f32v(out_t[end]) < _fbx_f32v(s) < _fbx_f32v(times[i])
                    push!(out_t, s)
                    push!(out_v, _fbx_euler_from_quat(_fbx_slerp(q1, q2, t), order))
                end
                t += 1 / n
            end
        end
        push!(out_t, times[i])
        push!(out_v, (_fbx_deg(b[1]), _fbx_deg(b[2]), _fbx_deg(b[3])))
    end
    return out_t, out_v
end

# generateRotationTrack (3073-3162); no track when no axis has keys (3131).
function _fbx_rotation_track(obj, curves, td::_FBXTransformData, what::String)
    times = _fbx_merged_times(curves)
    isempty(times) && return nothing
    order = td.euler_order === nothing ? :XYZ : td.euler_order
    init = td.rotation === nothing ? Vec3(0.0, 0.0, 0.0) : td.rotation
    ts, eulers = _fbx_interpolate_rotations(times, _fbx_sync(curves, "x", times, init.x),
                                            _fbx_sync(curves, "y", times, init.y),
                                            _fbx_sync(curves, "z", times, init.z), order)
    # Pre- and post-rotations in getEulerOrder( 0 ) order (3104-3124).
    rot(v) = quat_from_euler(_fbx_deg(v.x), _fbx_deg(v.y), _fbx_deg(v.z); order=:ZYX)
    pre = td.pre_rotation === nothing ? nothing : rot(td.pre_rotation)
    post = td.post_rotation === nothing ? nothing : quat_conjugate(rot(td.post_rotation))
    quats = Quaternion{Float64}[]
    for (i, e) in enumerate(eulers)
        q = quat_from_euler(e[1], e[2], e[3]; order=order)
        pre === nothing || (q = _fbx_qmul(pre, q))
        post === nothing || (q = _fbx_qmul(q, post))
        i > 1 && quat_dot(quats[i - 1], q) < 0 && (q = _fbx_qneg(q))
        push!(quats, q)
    end
    values = [Quaternion(_fbx_f32v(q.x), _fbx_f32v(q.y), _fbx_f32v(q.z), _fbx_f32v(q.w)) for q in quats]
    return _fbx_track(() -> QuaternionKeyframeTrack(obj, :rotation, _fbx_f32v.(ts), values, :slerp), "$what rotation track")
end

# generateMorphTrack (3165-3177). three.js finds the morph target by name
# and writes "morphTargetInfluences[undefined]", which binds nothing, when
# the mesh has no target of the channel's name (a channel named "" takes its
# shape's name, 2427); that is an error here.
function _fbx_morph_track(st::_FBXState, obj, node::_FBXCurveNode, name::String, what::String,
                          keys::Bool=false)
    c = node.curves["morph"]
    holder = get(st.multi_material, obj, 0)
    mesh = holder > 0 ? get_children(obj)[1] : obj
    names = hasproperty(mesh, :morph_target_names) ? mesh.morph_target_names : String[]
    k = findlast(==(name), names)
    k === nothing && _fbx_error("$what animates the blend shape \"$name\", which its mesh does not have")
    keys && return _fbx_keys_morph_track(obj, c, k, name, "$what morph track")
    values = [_fbx_f32v(v / 100) for v in c.values]
    # A Group standing for a multi-material mesh passes the weights to its
    # parts, which find the target by name.
    return _fbx_track(() -> NumberKeyframeTrack(obj, :morph_target_influences, k, _fbx_f32v.(c.times), values, :linear, name),
                      "$what morph track")
end

# ---- key_interpolation=:fbx: per-key interpolation (FbxAnimCurveDef) --------
#
# KeyAttrFlags, KeyAttrDataFloat and KeyAttrRefCount of an AnimationCurve hold
# attribute sets, each applying to KeyAttrRefCount consecutive keys. A key's
# flags choose the interpolation of the segment from it to the next key:
# constant (0x2; with 0x100 the next key's value, eConstantNext), linear (0x4)
# or cubic (0x8). Its four data numbers are the right slope at the key, the
# left slope at the next key (value units per second), the two weights as
# fractions of the segment packed into one 32-bit pattern (right weight in
# the low 16 bits, next-left weight in the high 16 bits, in units of 1/9999,
# the FBX SDK's weight divider, so the default 1/3 is 3333 exactly) and the
# packed velocities. Weights count only with the weighted flags (0x1000000
# right, 0x2000000 next-left); otherwise a cubic segment's control points lie
# a third of the way in, the Hermite curve with those slopes. A TCB key
# (0x200) keeps tension, continuity and bias where the slopes are
# (FbxAnimCurveDef::EDataIndex: eTCBTension = eRightSlope = 0), and velocity
# keys (0x10000000, 0x20000000) bend the curve by the velocities; neither is
# evaluated here, so a cubic key with those flags raises.
const _FBX_KEY_CONSTANT = 0x00000002
const _FBX_KEY_LINEAR = 0x00000004
const _FBX_KEY_CUBIC = 0x00000008
const _FBX_KEY_CONSTANT_NEXT = 0x00000100
const _FBX_KEY_WEIGHTED_RIGHT = 0x01000000
const _FBX_KEY_WEIGHTED_NEXT_LEFT = 0x02000000
const _FBX_KEY_TANGENT_TCB = 0x00000200
const _FBX_KEY_VELOCITY = 0x30000000            # eVelocityRight | eVelocityNextLeft
const _FBX_KEY_WEIGHT_DIVIDER = 9999            # FBX SDK sWEIGHT_DIVIDER

function _fbx_key_flags(x, what::String)
    v = _fbx_number(x)
    (v !== nothing && isinteger(v) && -2.0^31 <= v < 2.0^32) ||
        _fbx_error("$what has a KeyAttrFlags entry that is not a 32-bit integer")
    return v < 0 ? reinterpret(UInt32, Int32(v)) : UInt32(v)
end

# The packed weights: a binary file stores the 32-bit pattern as a Float32,
# an ASCII file writes it as an integer.
function _fbx_key_weights(x, what::String)
    v = _fbx_number(x)
    (v !== nothing && isfinite(v)) || _fbx_error("$what has KeyAttrDataFloat weights that are not a number")
    bits = isinteger(v) && 0 <= v < 2.0^32 ? UInt32(v) : reinterpret(UInt32, Float32(v))
    return (bits & 0xffff) / _FBX_KEY_WEIGHT_DIVIDER, (bits >> 16) / _FBX_KEY_WEIGHT_DIVIDER
end

# Each key's segment: mode (:constant, :constant_next, :linear or :cubic) and
# Bezier control points relative to the segment (slopes and weights).
function _fbx_curve_keys(node::_FBXObj, n::Int, what::String)
    flags = _fbx_array_of(node, "KeyAttrFlags", what)
    data = _fbx_array_of(node, "KeyAttrDataFloat", what)
    refs = _fbx_array_of(node, "KeyAttrRefCount", what)
    m = length(flags)
    (length(refs) == m && length(data) == 4m) || _fbx_error(
        "$what has $m KeyAttrFlags, $(length(refs)) KeyAttrRefCount and $(length(data)) " *
        "KeyAttrDataFloat entries (4 per attribute)")
    modes = Vector{Symbol}(undef, n)
    slopes = Vector{NTuple{2,Float64}}(undef, n)
    weights = Vector{NTuple{2,Float64}}(undef, n)
    k = 0
    for a in 1:m
        r = _fbx_number(refs[a])
        (r !== nothing && isinteger(r) && r >= 0) ||
            _fbx_error("$what has a KeyAttrRefCount entry that is not a count")
        f = _fbx_key_flags(flags[a], what)
        mode = f & _FBX_KEY_CONSTANT != 0 ?
                   (f & _FBX_KEY_CONSTANT_NEXT != 0 ? :constant_next : :constant) :
               f & _FBX_KEY_CUBIC != 0 ? :cubic :
               f & _FBX_KEY_LINEAR != 0 ? :linear :
               _fbx_error("$what has a key attribute with no interpolation flag")
        mode === :cubic && f & _FBX_KEY_TANGENT_TCB != 0 && _fbx_error(
            "$what has a TCB key, which key_interpolation=:fbx does not evaluate")
        mode === :cubic && f & _FBX_KEY_VELOCITY != 0 && _fbx_error(
            "$what has a key with tangent velocities, which key_interpolation=:fbx does not evaluate")
        rs = _fbx_number(data[4a - 3])
        ls = _fbx_number(data[4a - 2])
        (rs !== nothing && ls !== nothing && isfinite(rs) && isfinite(ls)) ||
            _fbx_error("$what has KeyAttrDataFloat slopes that are not finite numbers")
        wr, wl = _fbx_key_weights(data[4a - 1], what)
        f & _FBX_KEY_WEIGHTED_RIGHT == 0 && (wr = 1 / 3)
        f & _FBX_KEY_WEIGHTED_NEXT_LEFT == 0 && (wl = 1 / 3)
        # Beyond a whole segment the curve's time can turn back (no function of t).
        (wr <= 1 && wl <= 1) || mode !== :cubic ||
            _fbx_error("$what has a tangent weight above 1")
        for _ in 1:Int(r)
            k += 1
            k > n && _fbx_error("$what has KeyAttrRefCount entries for more than its $n keys")
            modes[k] = mode
            slopes[k] = (rs, ls)
            weights[k] = (wr, wl)
        end
    end
    k == n || _fbx_error("$what has KeyAttrRefCount entries for $k of its $n keys")
    return _FBXCurveKeys(modes, slopes, weights)
end

const _FBXBezier = NTuple{4,NTuple{2,Float64}}   # P0..P3 as (time, value)

# The cubic of the segment from key i of `c` to key i + 1: linear segments
# have their control points on the chord, cubic ones along the slopes.
function _fbx_segment(c::_FBXCurve, i::Int)
    t0, t1 = c.times[i], c.times[i + 1]
    v0, v1 = c.values[i], c.values[i + 1]
    dt = t1 - t0
    keys = c.keys::_FBXCurveKeys
    if keys.modes[i] === :cubic
        rs, ls = keys.slopes[i]
        wr, wl = keys.weights[i]
        return ((t0, v0), (t0 + wr * dt, v0 + rs * wr * dt), (t1 - wl * dt, v1 - ls * wl * dt), (t1, v1))
    end
    dv = v1 - v0
    return ((t0, v0), (t0 + dt / 3, v0 + dv / 3), (t1 - dt / 3, v1 - dv / 3), (t1, v1))
end

_fbx_lerp2(a, b, s) = (a[1] + (b[1] - a[1]) * s, a[2] + (b[2] - a[2]) * s)
_fbx_cubic(s, p0, p1, p2, p3) =
    (1 - s)^3 * p0 + 3 * (1 - s)^2 * s * p1 + 3 * (1 - s) * s^2 * p2 + s^3 * p3

# The parameter where the segment's time is `t`: its time is increasing in the
# parameter for weights in [0, 1], so bisection finds it to rounding.
function _fbx_solve(b::_FBXBezier, t::Float64)
    lo, hi = 0.0, 1.0
    for _ in 1:80
        mid = (lo + hi) / 2
        _fbx_cubic(mid, b[1][1], b[2][1], b[3][1], b[4][1]) < t ? (lo = mid) : (hi = mid)
    end
    return (lo + hi) / 2
end

# de Casteljau: the parts of `b` before and after parameter s.
function _fbx_split(b::_FBXBezier, s::Float64)
    p01 = _fbx_lerp2(b[1], b[2], s); p12 = _fbx_lerp2(b[2], b[3], s); p23 = _fbx_lerp2(b[3], b[4], s)
    p012 = _fbx_lerp2(p01, p12, s); p123 = _fbx_lerp2(p12, p23, s)
    p = _fbx_lerp2(p012, p123, s)
    return (b[1], p01, p012, p), (p, p123, p23, b[4])
end

# The part of `b` between times a and b (inside its span), as a cubic.
function _fbx_subcurve(bz::_FBXBezier, a::Float64, b::Float64)
    if a > bz[1][1]
        bz = _fbx_split(bz, _fbx_solve(bz, a))[2]
        bz = (( a, bz[1][2]), bz[2], bz[3], bz[4])
    end
    if b < bz[4][1]
        bz = _fbx_split(bz, _fbx_solve(bz, b))[1]
        bz = (bz[1], bz[2], bz[3], (b, bz[4][2]))
    end
    return bz
end

# One axis of a curve node at the merged key times `times`: per key its value
# and the (time, value) control points before and after it, so that a Bezier
# track through them follows the axis's FBX curve exactly. An axis holds its
# end values outside its keys and `initial` without a curve.
function _fbx_axis_bezier(c::Union{Nothing,_FBXCurve}, times::Vector{Float64}, initial::Float64)
    n = length(times)
    values = Vector{Float64}(undef, n)
    tin = Vector{NTuple{2,Float64}}(undef, n)
    tout = Vector{NTuple{2,Float64}}(undef, n)
    tin[1] = (times[1], 0.0)
    tout[n] = (times[n], 0.0)
    k = 1
    for j in 1:(n - 1)
        a, b = times[j], times[j + 1]
        if c === nothing || b <= c.times[1] || a >= c.times[end]
            v = c === nothing ? initial : b <= c.times[1] ? c.values[1] : c.values[end]
            dt = b - a
            seg = ((a, v), (a + dt / 3, v), (b - dt / 3, v), (b, v))
        else
            while c.times[k + 1] <= a
                k += 1
            end
            seg = _fbx_subcurve(_fbx_segment(c, k), a, b)
        end
        values[j] = seg[1][2]
        tout[j] = seg[2]
        tin[j + 1] = seg[3]
        values[j + 1] = seg[4][2]
    end
    n == 1 && (values[1] = c === nothing ? initial : c.values[1])
    tin[1] = (times[1], values[1])
    tout[n] = (times[n], values[n])
    return values, tin, tout
end

# An axis's value at `t` under constant interpolation: the last key at or
# before t, or the key after it for an eConstantNext key.
function _fbx_axis_step(c::Union{Nothing,_FBXCurve}, t::Float64, initial::Float64)
    c === nothing && return initial
    t < c.times[1] && return c.values[1]
    k = searchsortedlast(c.times, t)
    keys = c.keys::_FBXCurveKeys
    return k < length(c.times) && keys.modes[k] === :constant_next ? c.values[k + 1] : c.values[k]
end

# The interpolation the curves of one track take: :step when every segment is
# constant, :bezier when none is; a mix cannot be one Diff3D track, whose keys
# share their interpolation.
function _fbx_keys_mode(curves, what::String)
    constant = false
    other = false
    for c in curves
        c === nothing && continue
        keys = c.keys::_FBXCurveKeys
        for i in 1:(length(c.times) - 1)
            m = keys.modes[i]
            m === :constant || m === :constant_next ? (constant = true) : (other = true)
        end
    end
    constant && other && _fbx_error(
        "$what mixes constant keys with linear or cubic ones, which key_interpolation=:fbx " *
        "cannot build as one track (load without key_interpolation to interpolate every key linearly)")
    return constant ? :step : :bezier
end

# generateVectorTrack under key_interpolation=:fbx.
function _fbx_keys_vector_track(obj, curves, initial::Vec3{Float64}, property::Symbol, what::String)
    times = _fbx_merged_times(curves)
    cs = (get(curves, "x", nothing), get(curves, "y", nothing), get(curves, "z", nothing))
    init = (initial.x, initial.y, initial.z)
    label = "$what $property track"
    if _fbx_keys_mode(cs, label) === :step
        values = [Vec3(_fbx_axis_step(cs[1], t, init[1]), _fbx_axis_step(cs[2], t, init[2]),
                       _fbx_axis_step(cs[3], t, init[3])) for t in times]
        return _fbx_track(() -> KeyframeTrack(obj, property, times, values, :step), label)
    end
    axes = ntuple(a -> _fbx_axis_bezier(cs[a], times, init[a]), 3)
    values = [Vec3(axes[1][1][i], axes[2][1][i], axes[3][1][i]) for i in eachindex(times)]
    flat(k) = Float64[p for i in eachindex(times) for a in 1:3 for p in axes[a][k][i]]
    return _fbx_track(() -> KeyframeTrack(obj, property, times, values, :bezier, flat(2), flat(3)), label)
end

# generateMorphTrack under key_interpolation=:fbx: the weights are percentages.
function _fbx_keys_morph_track(obj, c::_FBXCurve, k::Int, name::String, label::String)
    times = c.times
    if _fbx_keys_mode((c,), label) === :step
        values = [_fbx_axis_step(c, t, 0.0) / 100 for t in times]
        return _fbx_track(() -> NumberKeyframeTrack(obj, :morph_target_influences, k, times, values,
                                                    :step, name), label)
    end
    v, tin, tout = _fbx_axis_bezier(c, times, 0.0)
    flat(ps) = Float64[x for p in ps for x in (p[1], p[2] / 100)]
    return _fbx_track(() -> NumberKeyframeTrack(obj, :morph_target_influences, k, times, v ./ 100,
                                                :bezier, name, flat(tin), flat(tout)), label)
end

# generateRotationTrack under key_interpolation=:fbx: constant keys give a
# :step track of the quaternions at the merged key times; other keys are
# built as by default (_fbx_rotation_track), since a Bezier track cannot carry
# Euler curves composed with the pre- and post-rotations.
function _fbx_keys_rotation_track(obj, curves, td::_FBXTransformData, what::String)
    cs = (get(curves, "x", nothing), get(curves, "y", nothing), get(curves, "z", nothing))
    label = "$what rotation track"
    _fbx_keys_mode(cs, label) === :step || return _fbx_rotation_track(obj, curves, td, what)
    times = _fbx_merged_times(curves)
    isempty(times) && return nothing
    order = td.euler_order === nothing ? :XYZ : td.euler_order
    init = td.rotation === nothing ? Vec3(0.0, 0.0, 0.0) : td.rotation
    init3 = (init.x, init.y, init.z)
    rot(v) = quat_from_euler(_fbx_deg(v.x), _fbx_deg(v.y), _fbx_deg(v.z); order=:ZYX)
    pre = td.pre_rotation === nothing ? nothing : rot(td.pre_rotation)
    post = td.post_rotation === nothing ? nothing : quat_conjugate(rot(td.post_rotation))
    quats = Quaternion{Float64}[]
    for (i, t) in enumerate(times)
        e = ntuple(a -> _fbx_deg(_fbx_axis_step(cs[a], t, init3[a])), 3)
        q = quat_from_euler(e[1], e[2], e[3]; order=order)
        pre === nothing || (q = _fbx_qmul(pre, q))
        post === nothing || (q = _fbx_qmul(q, post))
        i > 1 && quat_dot(quats[i - 1], q) < 0 && (q = _fbx_qneg(q))
        push!(quats, q)
    end
    return _fbx_track(() -> QuaternionKeyframeTrack(obj, :rotation, times, quats, :step), label)
end

# generateTracks (3020-3061) for one layer entry.
function _fbx_layer_tracks!(tracks, st::_FBXState, index, e::_FBXLayerEntry)
    obj = get(index, e.model_id, nothing)
    what = "model $(e.model_id)"
    obj === nothing && _fbx_error("$what is animated but was not built")
    attr = e.node.attr
    curves = e.node.curves
    keys = st.key_interpolation === :fbx
    if e.morph_name === nothing
        td = st.tdata[obj]
        p, _, s = mat4_decompose(compute_local_matrix(obj))
        vector = keys ? _fbx_keys_vector_track : _fbx_vector_track
        t = attr == "T" ? vector(obj, curves, p, :position, what) :
            attr == "R" ? (keys ? _fbx_keys_rotation_track : _fbx_rotation_track)(obj, curves, td, what) :
            attr == "S" ? vector(obj, curves, s, :scale, what) : nothing
        attr == "DeformPercent" && _fbx_error("$what has a DeformPercent curve node with X, Y or Z curves")
    else
        t = attr == "DeformPercent" ? _fbx_morph_track(st, obj, e.node, e.morph_name, what, keys) : nothing
    end
    t === nothing || push!(tracks, t)
    return tracks
end

# AnimationParser.parse, parseClips and parseAnimStacks (2636-2947). Only an
# animation stack's first layer is read, as in three.js (2924-2930).
function _fbx_parse_animations(st::_FBXState, index)
    clips = AnimationClip[]
    _fbx_objects_of(st, "AnimationCurve") === nothing && return clips
    layers = _fbx_animation_layers(st, _fbx_curve_nodes(st))
    for (sid, node) in _fbx_object_entries(st, "AnimationStack")
        what = "animation stack $sid"
        conn = _fbx_conn(st, sid, what)
        isempty(conn.children) && _fbx_error("$what has no animation layer")
        layer = get(layers, conn.children[1].id, nothing)
        layer === nothing && _fbx_error("$what's first child $(conn.children[1].id) is not an animation layer")
        name = _fbx_get(node, "attrName")
        name isa String || _fbx_error("$what has no name")
        tracks = AbstractKeyframeTrack[]
        foreach(e -> _fbx_layer_tracks!(tracks, st, index, e), layer)
        push!(clips, AnimationClip(name, tracks))
    end
    return clips
end

# ========================== Deformers ==========================

function _fbx_array_of(node, key::String, what::AbstractString)
    a = _fbx_get(_fbx_get(node, key), "a")
    a isa AbstractVector || _fbx_error("$what has no $key array")
    return a
end

function _fbx_matrix16(a::AbstractVector, what::AbstractString)
    (length(a) >= 16 && all(x -> x isa Real && !(x isa Bool) && isfinite(x), view(a, 1:16))) ||
        _fbx_error("$what is not 16 finite numbers")
    return Mat4(ntuple(k -> Float64(a[k]), 16))
end

# parseDeformers (FBXLoader.js:770-821), parseSkeleton and parseMorphTargets.
function _fbx_parse_deformers(st::_FBXState)
    skeletons = _FBXSkeleton[]
    morphs = _FBXMorphTarget[]
    for (id, node) in _fbx_object_entries(st, "Deformer")
        what = "deformer $id"
        conn = _fbx_conn(st, id, what)
        type = _fbx_get(node, "attrType")
        if type == "Skin"
            raw = _FBXRawBone[]
            for child in conn.children
                bone = _fbx_object(st, "Deformer", child.id)
                bone === nothing && _fbx_error("$what has the child $(child.id), which is not a deformer")
                _fbx_get(bone, "attrType") == "Cluster" || continue
                cwhat = "cluster $(child.id)"
                link = _fbx_matrix16(_fbx_array_of(bone, "TransformLink", cwhat), "$cwhat TransformLink")
                indices = Int64[]
                weights = Float64[]
                if _fbx_has(bone, "Indexes")
                    ia = _fbx_array_of(bone, "Indexes", cwhat)
                    wa = _fbx_array_of(bone, "Weights", cwhat)
                    for x in ia
                        push!(indices, _fbx_id(x, "$cwhat vertex index"))
                    end
                    for x in wa
                        w = _fbx_number(x)
                        (w !== nothing && isfinite(w)) || _fbx_error("$cwhat has a weight that is not a finite number")
                        push!(weights, w)
                    end
                    length(weights) >= length(indices) ||
                        _fbx_error("$cwhat has $(length(indices)) indexes but $(length(weights)) weights")
                end
                push!(raw, _FBXRawBone(child.id, indices, weights, link))
            end
            isempty(conn.parents) && _fbx_error("$what is not attached to a geometry")
            push!(skeletons, _FBXSkeleton(id, conn.parents[1].id, raw, Union{Nothing,Bone}[nothing for _ in raw]))
        elseif type == "BlendShape"
            targets = _FBXRawMorphTarget[]
            for child in conn.children
                target = _fbx_object(st, "Deformer", child.id)
                target === nothing && _fbx_error("$what has the child $(child.id), which is not a deformer")
                twhat = "blend shape channel $(child.id)"
                _fbx_array_of(target, "FullWeights", twhat)
                _fbx_get(target, "attrType") == "BlendShapeChannel" ||
                    _fbx_error("$what has the child $(child.id), which is not a BlendShapeChannel")
                geo = nothing
                for rel in _fbx_conn(st, child.id, twhat).children
                    rel.relationship === nothing && (geo = rel.id; break)
                end
                geo === nothing && _fbx_error("$twhat has no shape geometry")
                push!(targets, _FBXRawMorphTarget(_fbx_get(target, "attrName"), _fbx_get(target, "DeformPercent"),
                                                  _fbx_id(_fbx_get(target, "id"), "$twhat id"), geo))
            end
            push!(morphs, _FBXMorphTarget(id, targets))
        end
    end
    return (skeletons=skeletons, morph_targets=morphs)
end

# ========================== Geometry ==========================

# A geometry of geometryMap (GeometryParser, FBXLoader.js:1690-2624):
# skin_indices are three.js's 0-based positions in the skeleton's clusters,
# skin_weights its Float32 skinWeight attribute.
mutable struct _FBXGeometry
    geometry::BufferGeometry
    skeleton::Union{Nothing,_FBXSkeleton}
    skin_indices::Vector{NTuple{4,Int}}
    skin_weights::Vector{NTuple{4,Float64}}
    morph_names::Vector{String}
    all_same_material::Int    # an AllSame material layer's 0-based index, or -1
end

# A LayerElement (parseNormals, parseUVs, parseVertexColors and
# parseMaterialIndices, FBXLoader.js:2449-2572) as getData (4428-4458) reads it.
struct _FBXLayer
    data_size::Int
    buffer::Vector{Float64}
    indices::Vector{Int}
    mapping::Int            # 1 ByPolygonVertex, 2 ByPolygon, 3 ByVertice, 4 AllSame, 0 other
    mapping_name::Any
    index_to_direct::Bool
    what::String
end

function _fbx_numbers(a, what::AbstractString)
    a isa AbstractVector || _fbx_error("$what is not an array")
    out = Vector{Float64}(undef, length(a))
    @inbounds for k in eachindex(a)
        x = a[k]
        (x isa Real && !(x isa Bool)) || _fbx_error("$what holds $(repr(x)), which is not a number")
        out[k - firstindex(a) + 1] = Float64(x)
    end
    return out
end

function _fbx_ints(a, what::AbstractString)
    a isa AbstractVector || _fbx_error("$what is not an array")
    out = Vector{Int}(undef, length(a))
    @inbounds for k in eachindex(a)
        x = a[k]
        (x isa Real && !(x isa Bool) && isfinite(x) && isinteger(x) && abs(x) <= 2.0^53) ||
            _fbx_error("$what holds $(repr(x)), which is not a whole number")
        out[k - firstindex(a) + 1] = Int(x)
    end
    return out
end

function _fbx_layer(node, data_size::Int, key::String, index_key, what::String)
    node isa _FBXObj || _fbx_error("$what is not a node")
    mapping_name = _fbx_get(node, "MappingInformationType")
    mapping = mapping_name == "ByPolygonVertex" ? 1 : mapping_name == "ByPolygon" ? 2 :
              mapping_name == "ByVertice" ? 3 : mapping_name == "AllSame" ? 4 : 0
    direct = _fbx_get(node, "ReferenceInformationType") == "IndexToDirect"
    buffer = _fbx_numbers(_fbx_array_of(node, key, what), "$what $key")
    indices = Int[]
    if direct && index_key !== nothing
        for k in index_key
            if _fbx_has(node, k)
                indices = _fbx_ints(_fbx_array_of(node, k, what), "$what $k")
                break
            end
        end
    end
    return _FBXLayer(data_size, buffer, indices, mapping, mapping_name, direct, what)
end

# parseVertexColors converts the sRGB colours to the linear working space
# (ColorManagement.colorSpaceToWorking), leaving alpha.
function _fbx_color_layer(node, what::String)
    l = _fbx_layer(node, 4, "Colors", ("ColorIndex",), what)
    if l.index_to_direct && !_fbx_has(node, "ColorIndex")
        _fbx_error("$what is IndexToDirect and has no ColorIndex")
    end
    b = l.buffer
    @inbounds for i in eachindex(b)
        (i - 1) % 4 < 3 && (b[i] = _threejs_srgb_to_linear(b[i]))
    end
    return l
end

function _fbx_material_layer(node, what::String)
    node isa _FBXObj || _fbx_error("$what is not a node")
    mapping_name = _fbx_get(node, "MappingInformationType")
    direct = _fbx_get(node, "ReferenceInformationType") == "IndexToDirect"
    if mapping_name == "NoMappingInformation"
        return _FBXLayer(1, [0.0], [0], 4, "AllSame", direct, what)
    end
    buffer = _fbx_numbers(_fbx_array_of(node, "Materials", what), "$what Materials")
    mapping = mapping_name == "ByPolygonVertex" ? 1 : mapping_name == "ByPolygon" ? 2 :
              mapping_name == "ByVertice" ? 3 : mapping_name == "AllSame" ? 4 : 0
    return _FBXLayer(1, buffer, collect(0:(length(buffer) - 1)), mapping, mapping_name, direct, what)
end

# getData: the 0-based offset of the element for this corner. An AllSame
# layer reads element 0, as FBX defines it; three.js reads indices[0]
# (undefined for a Direct layer, so NaN data) and, for IndexToDirect, indexes
# twice (FBXLoader.js:4443-4451); the two agree for material layers.
function _fbx_layer_offset(l::_FBXLayer, pvi::Int, poly::Int, vi::Int, need::Int)
    m = l.mapping
    index = m == 1 ? pvi : m == 2 ? poly : m == 3 ? vi : m == 4 ? 0 :
            _fbx_error("$(l.what) has the unknown MappingInformationType $(repr(l.mapping_name))")
    if l.index_to_direct
        0 <= index < length(l.indices) || _fbx_error("$(l.what): element $index is outside its index array")
        index = @inbounds l.indices[index + 1]
    end
    from = index * l.data_size
    (index >= 0 && from + need <= length(l.buffer)) ||
        _fbx_error("$(l.what): element $index is outside its data")
    return from
end

struct _FBXGeoInfo{P<:AbstractVector{<:Real}}
    positions::P                      # vertexPositions
    base_positions::Vector{Float64}   # baseVertexPositions || vertexPositions (triangulation)
    vertex_indices::Vector{Int}
    color::Union{Nothing,_FBXLayer}
    normal::Union{Nothing,_FBXLayer}
    material::Union{Nothing,_FBXLayer}
    uv::Vector{_FBXLayer}
    weight_table::Union{Nothing,Dict{Int,Vector{Tuple{Int,Float64}}}}
    what::String
end

struct _FBXBuffers
    vertex::Vector{Float64}
    normal::Vector{Float64}
    colors::Vector{Float64}
    uvs::Vector{Vector{Float64}}
    material_index::Vector{Int}
    weights::Vector{Float64}
    weight_indices::Vector{Int}
end

# parseGeoNode (FBXLoader.js:1897-1969).
function _fbx_geo_info(node::_FBXObj, skeleton, what::String)
    vertices = _fbx_has(node, "Vertices") ? _fbx_numbers(_fbx_array_of(node, "Vertices", what), "$what Vertices") : Float64[]
    indices = _fbx_has(node, "PolygonVertexIndex") ?
        _fbx_ints(_fbx_array_of(node, "PolygonVertexIndex", what), "$what PolygonVertexIndex") : Int[]
    layer0(key) = (l = _fbx_get(node, key); l === nothing ? nothing :
                   (l isa _FBXObj ? _fbx_get(l, "0") : _fbx_error("$what $key is not a node")))
    color = nothing
    lc = _fbx_get(node, "LayerElementColor")
    if _fbx_truthy(lc)
        c0 = layer0("LayerElementColor")
        c0 === nothing && _fbx_error("$what has no LayerElementColor 0")
        _fbx_truthy(_fbx_get(c0, "Colors")) && (color = _fbx_color_layer(c0, "$what LayerElementColor"))
    end
    material = nothing
    if _fbx_truthy(_fbx_get(node, "LayerElementMaterial"))
        m0 = layer0("LayerElementMaterial")
        m0 === nothing && _fbx_error("$what has no LayerElementMaterial 0")
        material = _fbx_material_layer(m0, "$what LayerElementMaterial")
    end
    normal = nothing
    if _fbx_truthy(_fbx_get(node, "LayerElementNormal"))
        n0 = layer0("LayerElementNormal")
        n0 === nothing && _fbx_error("$what has no LayerElementNormal 0")
        normal = _fbx_layer(n0, 3, "Normals", ("NormalIndex", "NormalsIndex"), "$what LayerElementNormal")
    end
    uv = _FBXLayer[]
    luv = _fbx_get(node, "LayerElementUV")
    if _fbx_truthy(luv)
        luv isa _FBXObj || _fbx_error("$what LayerElementUV is not a node")
        i = 0
        while _fbx_truthy(_fbx_get(luv, string(i)))
            u = _fbx_get(luv, string(i))
            if _fbx_truthy(_fbx_get(u, "UV"))
                l = _fbx_layer(u, 2, "UV", ("UVIndex",), "$what LayerElementUV $i")
                l.index_to_direct && !_fbx_has(u, "UVIndex") && _fbx_error("$what LayerElementUV $i is IndexToDirect and has no UVIndex")
                push!(uv, l)
            end
            i += 1
        end
    end
    table = nothing
    if skeleton !== nothing
        # skinIndex is a Uint16BufferAttribute.
        length(skeleton.raw_bones) <= 65536 || _fbx_error("$what has more than 65536 clusters")
        table = Dict{Int,Vector{Tuple{Int,Float64}}}()
        for (i, raw) in enumerate(skeleton.raw_bones), (j, index) in enumerate(raw.indices)
            push!(get!(() -> Tuple{Int,Float64}[], table, index), (i - 1, raw.weights[j]))
        end
    end
    return _FBXGeoInfo(vertices, vertices, indices, color, normal, material, uv, table, what)
end

# Vector3 arithmetic in three.js's operation order.
_fbx_v3_normalize(x, y, z) = (l = sqrt(x * x + y * y + z * z); s = 1 / (l == 0 || isnan(l) ? 1.0 : l); (x * s, y * s, z * s))
_fbx_v3_cross(ax, ay, az, bx, by, bz) = (ay * bz - az * by, az * bx - ax * bz, ax * by - ay * bx)

# Scratch arrays genBuffers reuses from polygon to polygon: the earcut
# workspace, the flattened polygon, the triangles' corner indices and one
# vertex's skin influences.
struct _FBXScratch
    earcut::_Earcut
    flat::Vector{Float64}
    no_holes::Vector{Int}
    tris::Vector{Int}
    ws::Vector{Float64}
    is::Vector{Int}
end
_FBXScratch() = _FBXScratch(_Earcut(16), Float64[], Int[], Int[], Float64[], Int[])

const _FBX_NO_INFLUENCES = Tuple{Int,Float64}[]

# The triangles of one polygon (genFace, FBXLoader.js:2211-2257), as
# 0-based corner indices, three per triangle: earcut on the polygon
# projected onto its Newell plane (getNormalNewell,
# getNormalTangentAndBitangent and flattenVertex, 2164-2208), through
# ShapeUtils.triangulateShape (which drops a last point equal to the first).
function _fbx_face_triangles!(s::_FBXScratch, positions::Vector{Float64}, face::Vector{Int}, n::Int, what::String)
    tris = empty!(s.tris)
    if n == 3
        push!(tris, 0, 1, 2)
        return tris
    end
    nx = ny = nz = 0.0
    @inbounds for i in 1:n
        a = face[3i - 2]; b = face[3(i % n + 1) - 2]
        cx, cy, cz = positions[a + 1], positions[a + 2], positions[a + 3]
        dx, dy, dz = positions[b + 1], positions[b + 2], positions[b + 3]
        nx += (cy - dy) * (cz + dz)
        ny += (cz - dz) * (cx + dx)
        nz += (cx - dx) * (cy + dy)
    end
    nx, ny, nz = _fbx_v3_normalize(nx, ny, nz)
    ux, uy, uz = abs(nz) > 0.5 ? (0.0, 1.0, 0.0) : (0.0, 0.0, 1.0)
    tx, ty, tz = _fbx_v3_normalize(_fbx_v3_cross(ux, uy, uz, nx, ny, nz)...)
    bx, by, bz = _fbx_v3_normalize(_fbx_v3_cross(nx, ny, nz, tx, ty, tz)...)
    flat = empty!(s.flat)
    @inbounds for i in 1:n
        a = face[3i - 2]
        x, y, z = positions[a + 1], positions[a + 2], positions[a + 3]
        u = x * tx + y * ty + z * tz
        v = x * bx + y * by + z * bz
        (isfinite(u) && isfinite(v)) || _fbx_error("$what has a polygon whose projected corners are not finite")
        push!(flat, u, v)
    end
    # removeDupEndPts (ShapeUtils.js): Vector2.equals of the last and first points.
    @inbounds (flat[end - 1] == flat[1] && flat[end] == flat[2]) && resize!(flat, 2n - 2)
    append!(tris, _earcut!(_ec_reset!(s.earcut), flat, s.no_holes, 2))
    return tris
end

function _fbx_push_face!(b::_FBXBuffers, s::_FBXScratch, info::_FBXGeoInfo, face::Vector{Int}, n::Int, material::Int,
                         normals::Vector{Float64}, colors::Vector{Float64}, uvs::Vector{Vector{Float64}},
                         weights::Vector{Float64}, weight_indices::Vector{Int})
    n >= 3 || _fbx_error("$(info.what) has a polygon with $n vertices")
    tris = _fbx_face_triangles!(s, info.base_positions, face, n, info.what)
    for t in 1:3:length(tris)
        i0, i1, i2 = tris[t], tris[t + 1], tris[t + 2]
        for c in (i0, i1, i2)
            p = face[3c + 1]
            push!(b.vertex, info.positions[p + 1], info.positions[p + 2], info.positions[p + 3])
        end
        if info.weight_table !== nothing
            for c in (i0, i1, i2), k in 1:4
                push!(b.weights, weights[4c + k])
            end
            for c in (i0, i1, i2), k in 1:4
                push!(b.weight_indices, weight_indices[4c + k])
            end
        end
        if info.color !== nothing
            for c in (i0, i1, i2)
                push!(b.colors, colors[3c + 1], colors[3c + 2], colors[3c + 3])
            end
        end
        if info.material !== nothing && info.material.mapping != 4
            push!(b.material_index, material, material, material)
        end
        if info.normal !== nothing
            for c in (i0, i1, i2)
                push!(b.normal, normals[3c + 1], normals[3c + 2], normals[3c + 3])
            end
        end
        for (j, _) in enumerate(info.uv)
            j > length(b.uvs) && push!(b.uvs, Float64[])
            for c in (i0, i1, i2)
                push!(b.uvs[j], uvs[j][2c + 1], uvs[j][2c + 2])
            end
        end
    end
    return nothing
end

# genBuffers (FBXLoader.js:1971-2161).
function _fbx_gen_buffers(info::_FBXGeoInfo)
    b = _FBXBuffers(Float64[], Float64[], Float64[], Vector{Float64}[], Int[], Float64[], Int[])
    # Triangle corners: n - 2 triangles for each n-gon (earcut gives fewer
    # only for degenerate polygons), so the buffers are sized once.
    npoly = count(<(0), info.vertex_indices)
    corners = 3 * max(0, length(info.vertex_indices) - 2npoly)
    sizehint!(b.vertex, 3corners)
    info.normal === nothing || sizehint!(b.normal, 3corners)
    info.color === nothing || sizehint!(b.colors, 3corners)
    info.material === nothing || sizehint!(b.material_index, corners)
    info.weight_table === nothing || (sizehint!(b.weights, 4corners); sizehint!(b.weight_indices, 4corners))
    for _ in info.uv
        push!(b.uvs, sizehint!(Float64[], 2corners))
    end
    s = _FBXScratch()
    poly = 0
    n = 0
    face = Int[]; normals = Float64[]; colors = Float64[]
    uvs = [Float64[] for _ in info.uv]; weights = Float64[]; weight_indices = Int[]
    material = 0
    npos = min(length(info.positions), length(info.base_positions))
    for (k, raw) in enumerate(info.vertex_indices)
        pvi = k - 1
        vi = raw
        end_of_face = false
        if raw < 0
            raw >= -2^31 || _fbx_error("$(info.what) PolygonVertexIndex holds $raw, outside the 32-bit range")
            vi = ~raw
            end_of_face = true
        end
        vi < 2^31 || _fbx_error("$(info.what) PolygonVertexIndex holds $vi, outside the 32-bit range")
        3vi + 3 <= npos || _fbx_error("$(info.what) polygon vertex $vi is not in Vertices")
        push!(face, 3vi, 3vi + 1, 3vi + 2)
        if info.color !== nothing
            o = _fbx_layer_offset(info.color, pvi, poly, vi, 3)
            push!(colors, info.color.buffer[o + 1], info.color.buffer[o + 2], info.color.buffer[o + 3])
        end
        if info.weight_table !== nothing
            ws = empty!(s.ws); is = empty!(s.is)
            for (id, w) in get(info.weight_table, vi, _FBX_NO_INFLUENCES)
                push!(ws, w); push!(is, id)
            end
            if length(ws) > 4
                # Keep the four largest weights, by three.js's insertion (2042-2079).
                w1 = w2 = w3 = w4 = 0.0
                i1 = i2 = i3 = i4 = 0
                for (wi, cw) in enumerate(ws)
                    ci = is[wi]
                    cw > w1 && ((w1, cw) = (cw, w1); (i1, ci) = (ci, i1))
                    cw > w2 && ((w2, cw) = (cw, w2); (i2, ci) = (ci, i2))
                    cw > w3 && ((w3, cw) = (cw, w3); (i3, ci) = (ci, i3))
                    cw > w4 && ((w4, cw) = (cw, w4); (i4, ci) = (ci, i4))
                end
                push!(weights, w1, w2, w3, w4); push!(weight_indices, i1, i2, i3, i4)
            else
                while length(ws) < 4
                    push!(ws, 0.0); push!(is, 0)
                end
                append!(weights, ws); append!(weight_indices, is)
            end
        end
        if info.normal !== nothing
            o = _fbx_layer_offset(info.normal, pvi, poly, vi, 3)
            push!(normals, info.normal.buffer[o + 1], info.normal.buffer[o + 2], info.normal.buffer[o + 3])
        end
        if info.material !== nothing && info.material.mapping != 4
            v = info.material.buffer[_fbx_layer_offset(info.material, pvi, poly, vi, 1) + 1]
            isinteger(v) || _fbx_error("$(info.what) has the material index $v")
            material = v < 0 ? 0 : Int(v)   # negative indices fall back to 0 (2110-2115)
        end
        for (j, l) in enumerate(info.uv)
            o = _fbx_layer_offset(l, pvi, poly, vi, 2)
            push!(uvs[j], l.buffer[o + 1], l.buffer[o + 2])
        end
        n += 1
        if end_of_face
            _fbx_push_face!(b, s, info, face, n, material, normals, colors, uvs, weights, weight_indices)
            poly += 1
            n = 0
            empty!(face); empty!(normals); empty!(colors); foreach(empty!, uvs); empty!(weights); empty!(weight_indices)
        end
    end
    n == 0 || _fbx_error("$(info.what) PolygonVertexIndex ends inside a polygon")
    # genFace creates the UV arrays at the first triangle; without one there are none.
    isempty(b.vertex) && empty!(b.uvs)
    return b
end

# Float32BufferAttribute values, finite, rounded in place (every caller
# passes a buffer it owns).
function _fbx_f32!(values::Vector{Float64}, what::String)
    @inbounds for i in eachindex(values)
        v = Float64(Float32(values[i]))
        isfinite(v) || _fbx_error("$what holds a value that is not finite as a 32-bit float")
        values[i] = v
    end
    return values
end

# BufferAttribute.applyMatrix4 on Float32 positions (Vector3.applyMatrix4 of an affine matrix).
function _fbx_transform_positions!(p::Vector{Float64}, m::Mat4{Float64}, what::String)
    e = m.e
    @inbounds for i in 1:3:length(p)
        x, y, z = p[i], p[i + 1], p[i + 2]
        w = 1 / (e[4] * x + e[8] * y + e[12] * z + e[16])
        p[i] = Float64(Float32((e[1] * x + e[5] * y + e[9] * z + e[13]) * w))
        p[i + 1] = Float64(Float32((e[2] * x + e[6] * y + e[10] * z + e[14]) * w))
        p[i + 2] = Float64(Float32((e[3] * x + e[7] * y + e[11] * z + e[15]) * w))
        isfinite(p[i]) && isfinite(p[i + 1]) && isfinite(p[i + 2]) ||
            _fbx_error("$what has a transformed position that is not finite")
    end
    return p
end

# Matrix3.getNormalMatrix (setFromMatrix4, invert, transpose) and
# BufferAttribute.applyNormalMatrix (applyMatrix3, normalize).
function _fbx_transform_normals!(nrm::Vector{Float64}, m::Mat4{Float64})
    e = m.e
    n11, n21, n31, n12, n22, n32, n13, n23, n33 = e[1], e[2], e[3], e[5], e[6], e[7], e[9], e[10], e[11]
    t11 = n33 * n22 - n32 * n23
    t12 = n32 * n13 - n33 * n12
    t13 = n23 * n12 - n22 * n13
    det = n11 * t11 + n21 * t12 + n31 * t13
    te = if det == 0
        ntuple(_ -> 0.0, 9)
    else
        d = 1 / det
        (t11 * d, (n31 * n23 - n33 * n21) * d, (n32 * n21 - n31 * n22) * d,
         t12 * d, (n33 * n11 - n31 * n13) * d, (n31 * n12 - n32 * n11) * d,
         t13 * d, (n21 * n13 - n23 * n11) * d, (n22 * n11 - n21 * n12) * d)
    end
    # transpose
    a = (te[1], te[4], te[7], te[2], te[5], te[8], te[3], te[6], te[9])
    @inbounds for i in 1:3:length(nrm)
        x, y, z = nrm[i], nrm[i + 1], nrm[i + 2]
        x, y, z = _fbx_v3_normalize(a[1] * x + a[4] * y + a[7] * z, a[2] * x + a[5] * y + a[8] * z,
                                    a[3] * x + a[6] * y + a[9] * z)
        nrm[i], nrm[i + 1], nrm[i + 2] = Float64(Float32(x)), Float64(Float32(y)), Float64(Float32(z))
    end
    return nrm
end

# The geometric transform of a mesh's first model (parseMeshGeometry, 1778-1791).
function _fbx_geometric_transform(model::_FBXObj, what::String)
    td = _FBXTransformData()
    _fbx_has(model, "RotationOrder") && (td.euler_order = _fbx_euler_order(_fbx_pvalue(model, "RotationOrder")))
    _fbx_has(model, "InheritType") && (td.inherit_type = _fbx_parse_int_value(_fbx_pvalue(model, "InheritType")))
    td.translation = _fbx_vec3(_fbx_pvalue(model, "GeometricTranslation"), "$what GeometricTranslation")
    td.rotation = _fbx_vec3(_fbx_pvalue(model, "GeometricRotation"), "$what GeometricRotation")
    td.scale = _fbx_vec3(_fbx_pvalue(model, "GeometricScaling"), "$what GeometricScaling")
    return _fbx_generate_transform(td, what)
end

# parseMeshGeometry and genGeometry (FBXLoader.js:1746-1895).
function _fbx_mesh_geometry(st::_FBXState, id::Int64, node::_FBXObj, deformers)
    what = "geometry $id"
    conn = _fbx_conn(st, id, what)
    isempty(conn.parents) && return nothing
    first_model = _fbx_object(st, "Model", conn.parents[1].id)
    first_model === nothing && _fbx_error("$what is attached to $(conn.parents[1].id), which is not a model")
    skeleton = nothing
    morphs = _FBXMorphTarget[]
    for child in conn.children
        for s in deformers.skeletons
            s.id == child.id && (skeleton = s)
        end
        for m in deformers.morph_targets
            m.id == child.id && push!(morphs, m)
        end
    end
    transform = _fbx_geometric_transform(first_model, "model $(conn.parents[1].id)")
    info = _fbx_geo_info(node, skeleton, what)
    b = _fbx_gen_buffers(info)
    positions = _fbx_transform_positions!(_fbx_f32!(b.vertex, "$what positions"), transform, what)
    nv = length(positions) ÷ 3
    geo = BufferGeometry(positions, Float64[], Float64[], collect(1:nv), nv, nv ÷ 3)
    # if ( geoNode.attrName ) geo.name = geoNode.attrName (1801)
    st.geometry_names[geo] = _fbx_attr_name(node)
    isempty(b.colors) || set_attribute!(geo, :color, _fbx_f32!(b.colors, "$what colours"), 3)
    skin_indices = NTuple{4,Int}[]
    skin_weights = NTuple{4,Float64}[]
    if skeleton !== nothing
        w = _fbx_f32!(b.weights, "$what skin weights")
        for k in 1:4:length(w)
            push!(skin_weights, (w[k], w[k + 1], w[k + 2], w[k + 3]))
            push!(skin_indices, (b.weight_indices[k], b.weight_indices[k + 1], b.weight_indices[k + 2], b.weight_indices[k + 3]))
        end
    end
    isempty(b.normal) || (geo.normals = _fbx_transform_normals!(_fbx_f32!(b.normal, "$what normals"), transform))
    for (i, uv) in enumerate(b.uvs)
        data = _fbx_f32!(uv, "$what UVs")
        # three.js names the sets uv, uv1, uv2...; Diff3D's second set is :uv2.
        i == 1 ? (geo.uvs = data) : set_attribute!(geo, Symbol("uv", i), data, 2)
    end
    mat = info.material
    if mat !== nothing && mat.mapping != 4
        # Rendering groups from the per-corner material indices (1848-1889),
        # in faces: start (1-based) and count, as Diff3D groups are.
        mi = b.material_index
        start = 0
        for i in 2:length(mi)
            if mi[i] != mi[i - 1]
                push!(geo.groups, (start ÷ 3 + 1, (i - 1 - start) ÷ 3, mi[i - 1]))
                start = i - 1
            end
        end
        isempty(mi) || push!(geo.groups, (start ÷ 3 + 1, (length(mi) - start) ÷ 3, mi[end]))
    end
    all_same = -1
    if mat !== nothing && mat.mapping == 4 && !isempty(mat.buffer)
        # Negative indices fall back to 0, as genBuffers does (2110-2115);
        # three.js never reads this one, so another value is not an error.
        v = mat.buffer[1]
        all_same = !isinteger(v) ? -1 : v < 0 ? 0 : v < 2^31 ? Int(v) : -1
    end
    names = _fbx_add_morph_targets!(st, geo, node, morphs, transform, what)
    return _FBXGeometry(geo, skeleton, skin_indices, skin_weights, names, all_same)
end

# addMorphTargets and genMorphGeometry (FBXLoader.js:2370-2446). The deltas
# take the geometric transform without its translation. A morph's Vertices
# are per control point (three.js sizes the array by the expanded vertex
# count and ignores indices beyond it, reading NaN for them).
function _fbx_add_morph_targets!(st::_FBXState, geo::BufferGeometry, node::_FBXObj, morphs, transform::Mat4{Float64}, what::String)
    names = String[]
    isempty(morphs) && return names
    e = transform.e
    delta_transform = Mat4(ntuple(k -> k in (13, 14, 15) ? 0.0 : e[k], 16))
    base = _fbx_has(node, "Vertices") ? _fbx_numbers(_fbx_array_of(node, "Vertices", what), "$what Vertices") : Float64[]
    indices = _fbx_has(node, "PolygonVertexIndex") ?
        _fbx_ints(_fbx_array_of(node, "PolygonVertexIndex", what), "$what PolygonVertexIndex") : Int[]
    for morph in morphs, raw in morph.raw_targets
        shape = _fbx_object(st, "Geometry", raw.geo_id)
        shape === nothing && continue
        swhat = "shape geometry $(raw.geo_id)"
        sparse = _fbx_has(shape, "Vertices") ? _fbx_numbers(_fbx_array_of(shape, "Vertices", swhat), "$swhat Vertices") : Float64[]
        sidx = _fbx_has(shape, "Indexes") ? _fbx_ints(_fbx_array_of(shape, "Indexes", swhat), "$swhat Indexes") : Int[]
        deltas = zeros(Float64, length(base))
        for (i, vi) in enumerate(sidx)
            (vi >= 0 && 3vi + 3 <= length(deltas)) || _fbx_error("$swhat Indexes holds $vi, which is not a vertex of $what")
            3i <= length(sparse) || _fbx_error("$swhat has fewer Vertices than Indexes")
            for k in 1:3
                deltas[3vi + k] = Float64(Float32(sparse[3i - 3 + k]))   # a Float32Array
            end
        end
        info = _FBXGeoInfo(deltas, base, indices, nothing, nothing, nothing, _FBXLayer[], nothing, swhat)
        b = _fbx_gen_buffers(info)
        data = _fbx_transform_positions!(_fbx_f32!(b.vertex, "$swhat positions"), delta_transform, swhat)
        set_attribute!(geo, _morph_position_symbol(length(names) + 1), data, 3)
        name = _fbx_truthy(raw.name) ? raw.name : _fbx_get(shape, "attrName")
        push!(names, _fbx_truthy(name) ? string(name) : string(length(names)))
    end
    return names
end

# parseNurbsGeometry (FBXLoader.js:2575-2622). The curve is sampled over its
# B-spline domain [knots[degree], knots[n]]; three.js samples the whole knot
# vector of an open curve, which is the same for the clamped knot vectors
# FBX writes.
function _fbx_nurbs_geometry(id::Int64, node::_FBXObj)
    what = "NURBS geometry $id"
    # parseInt( geoNode.Order ); three.js logs NaN and returns an empty geometry.
    order = _fbx_get(node, "Order")
    n = order isa AbstractString ? _js_parse_int(order) : _fbx_number(order)
    (n !== nothing && isfinite(n) && 1 <= n < 2.0^31) || _fbx_error("$what has the Order $(repr(order))")
    degree = Int(trunc(n)) - 1
    knots = _fbx_numbers(_fbx_array_of(node, "KnotVector", what), "$what KnotVector")
    pts = _fbx_numbers(_fbx_array_of(node, "Points", what), "$what Points")
    length(pts) % 4 == 0 || _fbx_error("$what Points is not a list of 4D points")
    cps = [Vec4(pts[k], pts[k + 1], pts[k + 2], pts[k + 3]) for k in 1:4:length(pts)]
    isempty(cps) && _fbx_error("$what has no Points")
    form = _fbx_get(node, "Form")
    if form == "Closed"
        push!(cps, cps[1])
    elseif form == "Periodic"
        degree <= length(cps) || _fbx_error("$what has degree $degree and $(length(cps)) points")
        append!(cps, cps[1:degree])
    end
    points = _fmt_with_context("FBX: $what") do
        get_points(NURBSCurve(degree, knots, cps), length(cps) * 12)
    end
    flat = Float64[]
    for p in points
        push!(flat, p.x, p.y, p.z)
    end
    pos = _fbx_f32!(flat, "$what points")
    return _FBXGeometry(BufferGeometry(pos, Float64[], Float64[], Int[], length(points), 0), nothing,
                        NTuple{4,Int}[], NTuple{4,Float64}[], String[], -1)
end

# GeometryParser.parse (FBXLoader.js:1699-1728): every Geometry, in key
# order; nothing for one three.js maps to undefined (a Shape, or a mesh no
# model uses).
function _fbx_parse_geometries(st::_FBXState, deformers)
    out = Dict{Int64,Union{Nothing,_FBXGeometry}}()
    for (id, node) in _fbx_object_entries(st, "Geometry")
        type = _fbx_get(node, "attrType")
        out[id] = type == "Mesh" ? _fbx_mesh_geometry(st, id, node, deformers) :
                  type == "NurbsCurve" ? _fbx_nurbs_geometry(id, node) : nothing
        # parseNurbsGeometry names no geometry.
        type == "NurbsCurve" && (st.geometry_names[out[id].geometry] = "")
    end
    return out
end

# ========================== Meshes and curves ==========================

# MeshPhongMaterial({ color: 0xcccccc }) and LineBasicMaterial({ color:
# 0x3300ff }) through ColorManagement (sRGB hex to linear).
_fbx_hex_color(h::Integer) = Color3(_threejs_srgb_to_linear(((h >> 16) & 255) / 255),
                                    _threejs_srgb_to_linear(((h >> 8) & 255) / 255),
                                    _threejs_srgb_to_linear((h & 255) / 255))

function _fbx_mesh_object(st::_FBXState, g::_FBXGeometry, geo::BufferGeometry, material, range)
    names = g.morph_names
    if g.skeleton !== nothing
        r = range === nothing ? eachindex(g.skin_indices) : range
        idx = NTuple{4,Int}[(i[1] + 1, i[2] + 1, i[3] + 1, i[4] + 1) for i in g.skin_indices[r]]
        sm = SkinnedMesh(Vec3(), Euler(), Vec3(1.0, 1.0, 1.0), nothing, AbstractObject3D[], true, "", _next_id(),
                         geo, material, false, false, Skeleton(Bone[], Mat4{Float64}[]), idx, g.skin_weights[r],
                         zeros(length(names)), copy(names), :attached, Mat4(), Mat4(), 0.0)
        push!(st.skinned, (sm, g))
        return sm
    end
    return Mesh(geo, material; name="", morph_target_influences=zeros(length(names)), morph_target_names=names)
end

# SkinnedMesh.normalizeSkinWeights (three.js): scale each weight vector to a
# Manhattan length of 1, or (1, 0, 0, 0) when it is zero; stored as Float32.
function _fbx_normalize_skin_weights!(g::_FBXGeometry, what::String)
    for (k, w) in enumerate(g.skin_weights)
        all(x -> x >= 0, w) || _fbx_error("$what has a negative skin weight")
        s = 1.0 / (abs(w[1]) + abs(w[2]) + abs(w[3]) + abs(w[4]))
        g.skin_weights[k] = s == Inf ? (1.0, 0.0, 0.0, 0.0) :
            (Float64(Float32(w[1] * s)), Float64(Float32(w[2] * s)), Float64(Float32(w[3] * s)), Float64(Float32(w[4] * s)))
    end
    return g
end

# createMesh (FBXLoader.js:1370-1464). A mesh drawn with several materials
# is a three.js Mesh with a material array and draw groups; Diff3D draws one
# material per mesh, so it becomes a Group holding one mesh per group (as the
# Collada and OBJ loaders do). Without groups every polygon uses the first
# material, as FBX defines it (three.js draws nothing for a material array
# without groups).
function _fbx_create_mesh(st::_FBXState, conn::_FBXConn, geometry_map, material_map, what)
    g = nothing
    found = false
    materials = Any[]
    names = String[]
    for child in conn.children
        if haskey(geometry_map, child.id)
            g = geometry_map[child.id]; found = true
        end
        if haskey(material_map, child.id)
            push!(materials, material_map[child.id])
            push!(names, st.material_name[child.id])
        end
    end
    g === nothing && _fbx_error(found ? "$what uses a geometry three.js does not build (a Shape, or one with no model)" :
                                        "$what has no geometry")
    geo = g.geometry
    # A material array only when several materials are connected (1394-1410);
    # the default material the groups may add below joins that array only.
    is_array = length(materials) > 1
    if isempty(materials)
        push!(materials, MeshPhongMaterial(; color=_fbx_hex_color(0xcccccc), name="__DEFAULT"))
        push!(names, "__DEFAULT")              # Loader.DEFAULT_MATERIAL_NAME
    end
    if has_attribute(geo, :color)
        foreach(m -> push!(st.vertex_colors, m), materials)
    end
    if !isempty(geo.groups)
        default = false
        for (k, (s, c, m)) in enumerate(geo.groups)
            if m < 0 || m >= length(materials)
                geo.groups[k] = (s, c, length(materials))
                default = true
            end
        end
        default && (push!(materials, MeshPhongMaterial()); push!(names, ""))
    end
    g.skeleton === nothing || _fbx_normalize_skin_weights!(g, what)
    if is_array && !isempty(geo.groups)
        holder = Group(; name="")
        st.multi_material[holder] = length(geo.groups)
        for (s, c, m) in geo.groups
            range = (3s - 2):(3(s + c - 1))
            part = _dae_geometry_part(geo, range, true)
            st.geometry_names[part] = st.geometry_names[geo]
            obj = _fbx_mesh_object(st, g, part, materials[m + 1], range)
            st.material_names[obj] = names[m + 1]
            add!(holder, obj)
        end
        return holder
    end
    # A material array without groups: FBX draws the whole mesh with the
    # AllSame layer's material (three.js draws nothing); otherwise the
    # first material.
    k = is_array && 0 <= g.all_same_material < length(materials) ? g.all_same_material + 1 : 1
    obj = _fbx_mesh_object(st, g, geo, materials[k], nothing)
    st.material_names[obj] = names[k]
    return obj
end

# createCurve (FBXLoader.js:1466-1484).
function _fbx_create_curve(st::_FBXState, conn::_FBXConn, geometry_map, what)
    g = nothing
    for child in conn.children
        haskey(geometry_map, child.id) && (g = geometry_map[child.id])
    end
    g === nothing && _fbx_error("$what has no geometry")
    line = LineObject(g.geometry, LineBasicMaterial(; color=_fbx_hex_color(0x3300ff), linewidth=1.0,
                                                    name="__DEFAULT"); name="")
    st.material_names[line] = "__DEFAULT"     # Loader.DEFAULT_MATERIAL_NAME (1478)
    return line
end

# material.vertexColors = true (createMesh, 1412-1420) changes the shared
# material, so every mesh drawn with it gets vertex colours.
function _fbx_apply_vertex_colors!(st::_FBXState, models)
    isempty(st.vertex_colors) && return nothing
    swapped = IdDict{Any,Any}()
    swap(m) = m in st.vertex_colors ? get!(() -> _replace_field_value(m, :vertex_colors, true), swapped, m) : m
    for (_, model) in models
        objs = haskey(st.multi_material, model) ? get_children(model) : (model,)
        for o in objs
            (o isa Mesh || o isa SkinnedMesh) && (o.material = swap(o.material))
        end
    end
    return nothing
end

# ========================== Scene ==========================

"""
    FBXAsset

What [`parse_fbx`](@ref), [`load_fbx`](@ref) and [`FBXLoader`](@ref)
return, as three.js r186 `FBXLoader.parse` does:

- `scene`: the [`Group`](@ref) three.js returns (the only top-level group
  itself when the file has a single top-level `Null` model and nothing else);
- `animations`: a vector of [`AnimationClip`](@ref), one per animation stack
  (`scene.animations` in three.js);
- `user_data`: the `userData` three.js leaves on objects: `"originalName"`
  (the model name before sanitising) for every model and
  `"unitScaleFactor"` (GlobalSettings `UnitScaleFactor`, not applied) for
  `scene`;
- `material_names`: the `name` of the material each [`Mesh`](@ref),
  [`SkinnedMesh`](@ref) and line is drawn with (the FBX material's name,
  `"__DEFAULT"` for three.js's default materials, `""` for the material
  added for out-of-range group indices);
- `texture_names`: the `name` of each [`Texture`](@ref) and environment
  [`CubeTexture`](@ref) (the FBX texture's name);
- `geometry_names`: the `name` of each mesh's and line's
  [`BufferGeometry`](@ref) (the FBX mesh geometry's name, which every part of
  a multi-material mesh has; `""` for a NURBS curve);
- `missing_textures`: the [`MissingTexture`](@ref) records of the images
  left out under `missing_textures=:skip` (empty otherwise).

Diff3D materials, textures and geometries have no `name` field, so the
names three.js sets on them are kept here; a name the file does not give
is `""`.
"""
struct FBXAsset
    scene::AbstractObject3D
    animations::Vector{AnimationClip}
    user_data::IdDict{AbstractObject3D,Dict{String,Any}}
    material_names::IdDict{AbstractObject3D,String}
    texture_names::IdDict{Any,String}
    geometry_names::IdDict{BufferGeometry,String}
    missing_textures::Vector{MissingTexture}
end
# The six-field constructor of Diff3D 2.0, without missing textures.
FBXAsset(scene, animations, user_data, material_names, texture_names, geometry_names) =
    FBXAsset(scene, animations, user_data, material_names, texture_names, geometry_names,
             MissingTexture[])

# parseScene (FBXLoader.js:902-1045).
function _fbx_parse_scene(st::_FBXState, deformers, geometry_map, material_map)
    models, index = _fbx_parse_models(st, deformers.skeletons, geometry_map, material_map)
    targets = Tuple{AbstractObject3D,Vec3{Float64}}[]
    for (id, model) in models
        what = "model $id"
        _fbx_set_look_at!(st, model, _fbx_object(st, "Model", id), targets, what)
        for rel in _fbx_conn(st, id, what).parents
            parent = get(index, rel.id, nothing)
            parent === nothing || _fbx_add!(parent, model, what)
        end
        get_parent(model) === nothing && add!(st.root, model)
    end
    _fbx_global_settings!(st)
    st.world[st.root] = Mat4()
    _fbx_traverse(st.root) do node
        td = get(st.tdata, node, nothing)
        td === nothing && return
        parent = get_parent(node)
        what = "model $(st.model_id[node])"
        if parent !== nothing
            td.parent_matrix = _fbx_local(parent)
            td.parent_matrix_world = _fbx_world(st, parent)
        end
        _fbx_apply_matrix!(node, _fbx_generate_transform(td, what), what)
        st.world[node] = _fbx_world(st, parent) * _fbx_local(node)
    end
    # BindPose matrices give the rest pose of bones outside every cluster.
    bind = _fbx_pose_nodes(st)
    cluster_ids = Set{Int64}()
    for skeleton in deformers.skeletons, bone in skeleton.bones
        bone === nothing || push!(cluster_ids, st.model_id[bone])
    end
    _fbx_traverse(st.root) do node
        (node isa Bone && haskey(st.model_id, node)) || return
        id = st.model_id[node]
        id in cluster_ids && return
        pose = get(bind, string(id), nothing)
        pose === nothing && return
        parent = get_parent(node)
        what = "bone $id"
        local_m = parent === nothing ? pose : _fbx_invert(_fbx_world(st, parent), "$what parent world matrix") * pose
        p, q, s = mat4_decompose(local_m)
        all(isfinite, (p.x, p.y, p.z, q.x, q.y, q.z, q.w, s.x, s.y, s.z)) ||
            _fbx_error("$what has a bind pose that is not finite")
        node.position = p
        node.rotation = euler_from_quaternion(q, :XYZ)
        node.scale = s
        st.world[node] = pose
    end
    _fbx_bind_skeletons!(st, deformers.skeletons, geometry_map, index)
    animations = _fbx_parse_animations(st, index)
    root = st.root
    # Light targets are children of the root group in three.js (setLookAtProperties, 1534).
    target_lights = Base.IdSet{Any}(first.(targets))
    if length(get_children(root)) + length(target_lights) == 1 && get_children(root)[1] isa Group &&
       !haskey(st.multi_material, get_children(root)[1])
        child = get_children(root)[1]
        merge!(get!(() -> Dict{String,Any}(), st.user_data, child), get(st.user_data, root, Dict{String,Any}()))
        delete!(st.user_data, root)
        remove!(root, child)
        root = child
    end
    gs = _fbx_get(st.tree, "GlobalSettings")
    if _fbx_has(st.tree, "GlobalSettings") && _fbx_has(gs, "UpAxis") && _fbx_is(_fbx_pvalue(gs, "UpAxis"), 2)
        root.rotation = Euler(-π / 2, 0.0, 0.0)
    end
    root_matrix = compute_local_matrix(root)
    for (light, pos) in targets
        light.target = mat4_transform_point(root_matrix, pos)
    end
    # FBXLoader.js:1013-1025 attaches the clips to the returned root, and the
    # userData it sets lives on each object.
    root.animations = animations
    for (object, data) in st.user_data
        object.user_data = data
    end
    return FBXAsset(root, animations, st.user_data, st.material_names, st.texture_names, st.geometry_names,
                    _missing_textures_list(st.missing))
end

# FBXTreeParser.parse (FBXLoader.js:202-216): the asset and the parser state.
function _fbx_build_state(tree::_FBXObj, base_path::String,
                          missing::Union{Nothing,_MissingTextures}=nothing,
                          key_interpolation::Symbol=:linear)
    objects = _fbx_get(tree, "Objects")
    objects isa _FBXObj || _fbx_error("the file has no Objects section")
    st = _FBXState(tree, objects, Dict{Int64,_FBXConn}(), base_path, Group(; name=""),
                   IdDict{AbstractObject3D,Int64}(), IdDict{AbstractObject3D,_FBXTransformData}(),
                   IdDict{AbstractObject3D,Mat4{Float64}}(), IdDict{AbstractObject3D,Dict{String,Any}}(),
                   Base.IdSet{Any}(), IdDict{AbstractObject3D,Int}(), Tuple{SkinnedMesh,Any}[],
                   IdDict{Any,String}(), IdDict{Any,Texture}(), Dict{Int64,String}(),
                   IdDict{AbstractObject3D,String}(), IdDict{Any,String}(), IdDict{BufferGeometry,String}(),
                   missing, key_interpolation)
    _fbx_parse_connections!(st)
    images = _fbx_parse_images(st)
    textures = _fbx_parse_textures(st, images)
    materials = _fbx_parse_materials(st, textures)
    deformers = _fbx_parse_deformers(st)
    geometry_map = _fbx_parse_geometries(st, deformers)
    return _fbx_parse_scene(st, deformers, geometry_map, materials), st
end

_fbx_build(tree::_FBXObj, base_path::String, missing::Union{Nothing,_MissingTextures}=nothing,
           key_interpolation::Symbol=:linear) =
    first(_fbx_build_state(tree, base_path, missing, key_interpolation))

function _fbx_key_interpolation(mode)
    mode === :linear || mode === :fbx || throw(ArgumentError(
        "FBX: key_interpolation must be :linear or :fbx, got $(repr(mode))"))
    return mode
end

"""
    parse_fbx(bytes; base_path=".", missing_textures=:error, missing_texture_report=nothing,
              key_interpolation=:linear) -> FBXAsset

Read an FBX file (binary, version 6400 or later, or ASCII, version 7000 or
later) as three.js r186 `FBXLoader.parse` does, returning an
[`FBXAsset`](@ref).

Materials become [`MeshPhongMaterial`](@ref) or [`MeshLambertMaterial`](@ref).
A mesh drawn with several materials becomes a [`Group`](@ref) holding one
mesh per material group, where three.js uses one mesh with a material
array. Images embedded in the file (`Video` `Content`) are decoded directly.
External images are read from `base_path` joined with the file name three.js
uses: the part after the last backslash. Diff3D decodes PNG, JPEG, TGA and
TIFF images. An environment map (`ReflectionColor`) is converted from
equirectangular to a [`CubeTexture`](@ref) whose faces are the image height,
as WebGLRenderer does. Skinned meshes are bound with bone inverses taken
from the clusters' `TransformLink`, at the mesh's world matrix.

Model transforms follow three.js `generateTransform`, including a
`RotationOrder` outside 0-6 (three.js's undefined order: ZYX for the model,
XYZ for its rotation tracks). Both libraries decompose the transform into
position, rotation and scale, so neither keeps the shear of a model with
`InheritType` 0 or 2 under a non-uniformly scaled, rotated parent; there
the two differ slightly, as three.js keeps the non-unit quaternion
`Matrix4.decompose` gives and Diff3D an Euler rotation. A mesh
with several materials but no draw groups (an `AllSame` material layer) is
drawn with the layer's material, as FBX defines it; three.js draws nothing.
A binary file may end without the null record that closes its node list.

Each animation stack becomes an [`AnimationClip`](@ref) built from the
stack's first layer. Translation and scale become `KeyframeTrack`s,
rotation becomes a `QuaternionKeyframeTrack`, and blend shape weights become
`NumberKeyframeTrack`s. Each track targets its model. With the default
`key_interpolation=:linear` keys interpolate linearly, as in three.js, and the
file's per-key interpolation flags are not read. Two cases differ from
three.js:

- An axis with no key at a time where another axis has one is interpolated
  between its own keys. three.js holds its previous key instead.
- A rotation span of 180 degrees or more keeps its end key, which three.js
  drops.

With `key_interpolation=:fbx` the curves follow their keys' interpolation
flags (`KeyAttrFlags`, with `KeyAttrDataFloat` and `KeyAttrRefCount`), as FBX
evaluates them; three.js does not read them. A key's flags set the segment up
to the next key: constant (`0x2`; with `0x100` the next key's value), linear
(`0x4`) or cubic (`0x8`), whose curve leaves the key with its right slope and
reaches the next key with its next-left slope (value units per second), its
control points a third of the segment in, or at the stored weights with the
weighted flags (`0x1000000` right, `0x2000000` next-left; the packed weights
are in units of 1/9999, the FBX SDK's weight divider). Auto and user tangents
are taken as the slopes the file stores.
Translation, scale and blend-shape tracks become `:bezier` tracks whose
control points reproduce those curves, an axis's curve cut where another axis
has a key; a track whose keys are all constant becomes `:step`, an
`eConstantNext` key holding the next key's value from its own time on.
Rotations, whose Euler curves are turned into quaternions with the pre- and
post-rotations, become `:step` quaternion tracks when every key is constant
and are otherwise built as by default, linear between the keys. Key times and
values are kept as read, without the Float32 rounding three.js applies. A
track that mixes constant keys with linear or cubic ones, a curve without the
three key attribute arrays, attribute counts that do not cover its keys, a
key with no interpolation flag, a cubic key with TCB tangents (whose data
holds tension, continuity and bias instead of slopes) or tangent velocities,
and a tangent weight above 1 raise `ArgumentError`; any other
`key_interpolation` value raises one too.

Material, texture and geometry names are kept in the asset's
`material_names`, `texture_names` and `geometry_names`.

An external image file that does not exist raises an `ArgumentError` by
default (`missing_textures=:error`). With `missing_textures=:skip` the model
loads as three.js loads it, and the material slot of that texture (`map`,
`envmap`, ...) is left empty; three.js keeps a `Texture` whose image failed to
load there. Each skipped image is recorded as a [`MissingTexture`](@ref) in
the asset's `missing_textures` (and appended to `missing_texture_report` when
that is a vector). Any other `missing_textures` value raises an
`ArgumentError`.

Throws `ArgumentError` for a file that is malformed or truncated. It also
throws for anything three.js would build with undefined or NaN values, and
for anything Diff3D cannot draw. Examples: a texture whose image is missing
or in another format, a Lambert material with both a specular map and an
environment map, and an opacity above 1 with an alpha map. A Lambert
material's specular map without an environment map has no effect in
three.js and is dropped; an opacity outside [0, 1] otherwise draws as its
nearest bound, as in WebGL.
"""
function parse_fbx(bytes::AbstractVector{UInt8}; base_path::AbstractString=".",
                   missing_textures=:error,
                   missing_texture_report::Union{Nothing,Vector{MissingTexture}}=nothing,
                   key_interpolation=:linear)
    missing = _missing_textures_context(missing_textures, missing_texture_report)
    keys = _fbx_key_interpolation(key_interpolation)
    tree = _fbx_parse_tree(bytes isa Vector{UInt8} ? bytes : Vector{UInt8}(bytes))   # read only, not copied
    return _fbx_build(tree, String(base_path), missing, keys)
end

"""
    load_fbx(path; missing_textures=:error, missing_texture_report=nothing,
             key_interpolation=:linear) -> FBXAsset

Read the FBX file at `path` with [`parse_fbx`](@ref), resolving external
textures against the file's directory (three.js
`LoaderUtils.extractUrlBase`). The keywords are those of `parse_fbx`.
"""
load_fbx(path::AbstractString; missing_textures=:error,
         missing_texture_report::Union{Nothing,Vector{MissingTexture}}=nothing,
         key_interpolation=:linear) =
    parse_fbx(read(path); base_path=dirname(abspath(path)), missing_textures=missing_textures,
              missing_texture_report=missing_texture_report, key_interpolation=key_interpolation)

"""
    FBXLoader(path; kwargs...) -> FBXAsset

Load a `.fbx` file with [`load_fbx`](@ref) (taking its keywords), matching three.js `FBXLoader`
naming; the result holds the `scene` group and the `animations` three.js
returns (three.js puts them on `scene.animations`).
"""
FBXLoader(path::AbstractString; kwargs...) = load_fbx(path; kwargs...)
