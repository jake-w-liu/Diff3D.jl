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

# CanonicalNumericIndexString below 2^32 - 1 (an array index).
function _fbx_index_key(k::String)
    n = ncodeunits(k)
    (1 <= n <= 10) || return -1
    b = codeunits(k)
    (b[1] == UInt8('0') && n > 1) && return -1
    v = 0
    @inbounds for c in b
        UInt8('0') <= c <= UInt8('9') || return -1
        v = 10v + Int(c - UInt8('0'))
    end
    return v < 4294967295 ? v : -1
end

# Keys in JavaScript property order (OrdinaryOwnPropertyKeys).
function _fbx_keys(o::_FBXObj)
    indexed = Tuple{Int,String}[]
    rest = String[]
    for k in o.keys
        v = _fbx_index_key(k)
        v >= 0 ? push!(indexed, (v, k)) : push!(rest, k)
    end
    isempty(indexed) && return rest
    sort!(indexed; by=first)
    return vcat(String[k for (_, k) in indexed], rest)
end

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
    first = firstindex(bytes)
    n = length(bytes)
    start = (n >= 3 && bytes[first] == 0xef && bytes[first + 1] == 0xbb && bytes[first + 2] == 0xbf) ? 3 : 0
    s = String(bytes[(first + start):lastindex(bytes)])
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
    while !_fbx_end_of_content(r)
        node = _fbx_node(r, version)
        node === nothing || _fbx_set!(tree, _fbx_name_key(node), node)
    end
    return tree
end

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
# FBX extrinsic RotationOrder (6, spheric XYZ, reads as 0).
const _FBX_EULER_ORDERS = (:ZYX, :YZX, :XZY, :ZXY, :YXZ, :XYZ)
function _fbx_euler_order(v)
    n = _fbx_truthy(v) ? _fbx_number(v) : 0.0
    n === nothing && _fbx_error("RotationOrder is not a number (got $(repr(v)))")
    n == 6 && return :ZYX
    (isinteger(n) && 0 <= n <= 5) || _fbx_error("RotationOrder $(repr(v)) is not one of the FBX orders 0-6")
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
_fbx_srgb_to_linear(c::Float64) = c < 0.04045 ? c * 0.0773993808 : (c * 0.9478672986 + 0.0521327014)^2.4
function _fbx_color(v, what::AbstractString)
    c = _fbx_vec3(v isa AbstractVector ? v : (v === nothing ? nothing : v), what)
    c === nothing && _fbx_error("$what is not a colour (got $(repr(v)))")
    return Color3(_fbx_srgb_to_linear(c.x), _fbx_srgb_to_linear(c.y), _fbx_srgb_to_linear(c.z))
end

# ========================== Transforms ==========================

# Matrix4.lookAt (Matrix4.js) with three.js's degenerate-direction handling.
function _fbx_look_at_rotation(eye::Vec3, target::Vec3, up::Vec3)
    z = eye - target
    dot(z, z) == 0 && (z = Vec3(z.x, z.y, 1.0))
    z = z / norm(z)
    x = cross(up, z)
    if dot(x, x) == 0
        z = abs(up.z) == 1 ? Vec3(z.x + 0.0001, z.y, z.z) : Vec3(z.x, z.y, z.z + 0.0001)
        z = z / norm(z)
        x = cross(up, z)
    end
    x = x / norm(x)
    y = cross(z, x)
    return Mat4((x.x, x.y, x.z, 0.0, y.x, y.y, y.z, 0.0, z.x, z.y, z.z, 0.0, 0.0, 0.0, 0.0, 1.0))
end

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
function _fbx_build_skeleton(st::_FBXState, conn::_FBXConn, skeletons, id::Int64, name)
    bone = nothing
    for parent in conn.parents
        for skeleton in skeletons
            for (i, raw) in enumerate(skeleton.raw_bones)
                raw.id == parent.id || continue
                sub = bone
                bone = Bone(; name=_fbx_model_name(name))
                st.world[bone] = raw.transform_link
                st.model_id[bone] = id
                st.user_data[bone] = Dict{String,Any}("originalName" => name)
                skeleton.bones[i] = bone
                sub === nothing || _fbx_add!(bone, sub, "bone $id")
            end
        end
    end
    return bone
end

# parseModels (FBXLoader.js:1048-1102).
function _fbx_parse_models(st::_FBXState, skeletons, geometry_map, material_map)
    models = Tuple{Int64,AbstractObject3D}[]
    index = Dict{Int64,AbstractObject3D}()
    for (id, node) in _fbx_object_entries(st, "Model")
        what = "model $id"
        conn = _fbx_conn(st, id, what)
        attr_name = _fbx_get(node, "attrName")
        model = _fbx_build_skeleton(st, conn, skeletons, id, attr_name)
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
            m = eye_order ? _fbx_look_at_rotation(Vec3(), pos, Vec3(0.0, 1.0, 0.0)) :
                            _fbx_look_at_rotation(pos, Vec3(), Vec3(0.0, 1.0, 0.0))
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
            color = Color3(_fbx_srgb_to_linear(c.x), _fbx_srgb_to_linear(c.y), _fbx_srgb_to_linear(c.z))
            add!(st.root, AmbientLight(; color, intensity=1.0, name=""))
        end
    end
    if _fbx_has(gs, "UnitScaleFactor")
        get!(() -> Dict{String,Any}(), st.user_data, st.root)["unitScaleFactor"] = _fbx_pvalue(gs, "UnitScaleFactor")
    end
    return nothing
end

# ========================== Not read yet ==========================
# Geometry, materials, textures, skin binding and animation follow in later
# commits; until then a file that has them is rejected.

function _fbx_pending(st::_FBXState, kind::String)
    _fbx_objects_of(st, kind) === nothing || _fbx_error("Objects.$kind is not read yet")
    return Dict{Int64,Any}()
end
_fbx_parse_images(st::_FBXState) = _fbx_pending(st, "Video")
_fbx_parse_textures(st::_FBXState, images) = _fbx_pending(st, "Texture")
_fbx_parse_materials(st::_FBXState, textures) = _fbx_pending(st, "Material")
_fbx_parse_geometries(st::_FBXState, deformers) = _fbx_pending(st, "Geometry")
_fbx_create_mesh(st::_FBXState, conn, geometry_map, material_map, what) = _fbx_error("$what: meshes are not read yet")
_fbx_create_curve(st::_FBXState, conn, geometry_map, what) = _fbx_error("$what: NURBS curves are not read yet")
function _fbx_bind_skeletons!(st::_FBXState, skeletons, geometry_map, index)
    isempty(skeletons) || _fbx_error("skins are not read yet")
    return nothing
end
function _fbx_parse_animations(st::_FBXState)
    _fbx_pending(st, "AnimationCurve")
    return AnimationClip[]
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
  `scene`.
"""
struct FBXAsset
    scene::AbstractObject3D
    animations::Vector{AnimationClip}
    user_data::IdDict{AbstractObject3D,Dict{String,Any}}
end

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
    animations = _fbx_parse_animations(st)
    root = st.root
    # Light targets are children of the root group in three.js (setLookAtProperties, 1534).
    target_lights = Base.IdSet{Any}(first.(targets))
    if length(get_children(root)) + length(target_lights) == 1 && get_children(root)[1] isa Group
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
    return FBXAsset(root, animations, st.user_data)
end

# FBXTreeParser.parse (FBXLoader.js:202-216).
function _fbx_build(tree::_FBXObj, base_path::String)
    objects = _fbx_get(tree, "Objects")
    objects isa _FBXObj || _fbx_error("the file has no Objects section")
    st = _FBXState(tree, objects, Dict{Int64,_FBXConn}(), base_path, Group(; name=""),
                   IdDict{AbstractObject3D,Int64}(), IdDict{AbstractObject3D,_FBXTransformData}(),
                   IdDict{AbstractObject3D,Mat4{Float64}}(), IdDict{AbstractObject3D,Dict{String,Any}}())
    _fbx_parse_connections!(st)
    images = _fbx_parse_images(st)
    textures = _fbx_parse_textures(st, images)
    materials = _fbx_parse_materials(st, textures)
    deformers = _fbx_parse_deformers(st)
    geometry_map = _fbx_parse_geometries(st, deformers)
    return _fbx_parse_scene(st, deformers, geometry_map, materials)
end

"""
    parse_fbx(bytes; base_path=".") -> FBXAsset

Read an FBX file (binary, version 6400 or later, or ASCII, version 7000 or
later) as three.js r186 `FBXLoader.parse` does, returning an
[`FBXAsset`](@ref).
"""
function parse_fbx(bytes::AbstractVector{UInt8}; base_path::AbstractString=".")
    tree = _fbx_parse_tree(Vector{UInt8}(bytes))
    return _fbx_build(tree, String(base_path))
end

"""
    load_fbx(path) -> FBXAsset

Read the FBX file at `path` with [`parse_fbx`](@ref), resolving external
textures against the file's directory (three.js
`LoaderUtils.extractUrlBase`).
"""
load_fbx(path::AbstractString) = parse_fbx(read(path); base_path=dirname(abspath(path)))

"""
    FBXLoader(path) -> FBXAsset

Load a `.fbx` file with [`load_fbx`](@ref), matching three.js `FBXLoader`
naming; the result holds the `scene` group and the `animations` three.js
returns (three.js puts them on `scene.animations`).
"""
FBXLoader(path::AbstractString) = load_fbx(path)
