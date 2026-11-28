# --------------------------------------------------------------------------
# VTK, 3MF and Collada loaders (three.js r186 examples/jsm/loaders/VTKLoader.js,
# 3MFLoader.js, ColladaLoader.js with collada/ColladaParser.js and
# collada/ColladaComposer.js), on a shared XML document model.
# --------------------------------------------------------------------------

@noinline _fmt_error(msg::AbstractString) = throw(ArgumentError(msg))

# Decoders shared with other loaders report malformed data with `error`; these
# loaders document ArgumentError for every malformed input, so the message is
# kept and the type is made the documented one.
function _fmt_rethrow_as_argument(f, context::AbstractString)
    try
        return f()
    catch err
        err isa ErrorException && _fmt_error("$context: $(err.msg)")
        rethrow()
    end
end

_fmt_zlib(data::AbstractVector{UInt8}, max_output::Int, context::AbstractString) =
    _fmt_rethrow_as_argument(() -> _zlib_inflate(data, max_output, nothing), context)

_fmt_inflate(data::AbstractVector{UInt8}, max_output::Int, context::AbstractString) =
    _fmt_rethrow_as_argument(() -> _inflate_stream!(_BitReader(data), max_output), context)

# ========================== XML document model ==========================
# A non-validating XML 1.0 parser that keeps the document as flat arrays
# ("tape"): one entry per node, attributes and text as byte ranges of the
# source. Building the tree allocates only amortised vector growth, so a mesh
# stored as one element per vertex is read without a heap allocation per
# vertex. Names are interned; element children are linked lists in document
# order, as DOM childNodes are. Malformed markup (DOMParser's parsererror),
# undeclared entities, DOCTYPE entity declarations and nesting deeper than
# _XML_MAX_DEPTH raise ArgumentError.

const _XML_ELEMENT = 0x01
const _XML_TEXT = 0x03
const _XML_CDATA = 0x04
const _XML_MAX_DEPTH = 512

mutable struct _XMLDoc
    src::String
    kind::Vector{UInt8}
    name::Vector{Int}          # interned qualified name (elements)
    lname::Vector{Int}         # interned local name, after any prefix
    parent::Vector{Int}
    first_child::Vector{Int}
    last_child::Vector{Int}
    next_sibling::Vector{Int}
    attr_first::Vector{Int}
    attr_count::Vector{Int}
    tfirst::Vector{Int}        # text byte range (inclusive)
    tlast::Vector{Int}
    tentity::Vector{Bool}      # range holds a reference or a CR to normalise
    attr_name::Vector{Int}
    attr_vfirst::Vector{Int}
    attr_vlast::Vector{Int}
    attr_entity::Vector{Bool}
    names::Vector{String}
    name_ids::Dict{String,Int}
    root::Int
    # Attribute values set after parsing (ColladaParser.prepareNodes assigns
    # generated ids), keyed by (node, interned attribute name).
    overrides::Dict{Tuple{Int,Int},String}
end

function _xml_intern!(doc::_XMLDoc, s::SubString{String})
    id = get(doc.name_ids, s, 0)
    id != 0 && return id
    str = String(s)
    push!(doc.names, str)
    id = length(doc.names)
    doc.name_ids[str] = id
    return id
end

# Interned id of `name`, or 0 when the document never uses it.
_xml_id(doc::_XMLDoc, name::AbstractString) = get(doc.name_ids, name, 0)

@inline _xml_space(b::UInt8) = b == 0x20 || b == 0x09 || b == 0x0a || b == 0x0d
@inline _xml_name_byte(b::UInt8) =
    !(_xml_space(b) || b == UInt8('>') || b == UInt8('/') || b == UInt8('=') ||
      b == UInt8('<') || b == UInt8('"') || b == UInt8('\'') || b == UInt8('&'))

function _xml_find(src::String, pat::String, from::Int)
    r = findnext(pat, src, from)
    r === nothing && return 0
    return first(r)
end

function _xml_new_node!(doc::_XMLDoc, kind::UInt8, parent::Int)
    push!(doc.kind, kind)
    push!(doc.name, 0)
    push!(doc.lname, 0)
    push!(doc.parent, parent)
    push!(doc.first_child, 0)
    push!(doc.last_child, 0)
    push!(doc.next_sibling, 0)
    push!(doc.attr_first, length(doc.attr_name) + 1)
    push!(doc.attr_count, 0)
    push!(doc.tfirst, 0)
    push!(doc.tlast, -1)
    push!(doc.tentity, false)
    node = length(doc.kind)
    if parent != 0
        last = doc.last_child[parent]
        if last == 0
            doc.first_child[parent] = node
        else
            doc.next_sibling[last] = node
        end
        doc.last_child[parent] = node
    end
    return node
end

function _xml_text_node!(doc::_XMLDoc, kind::UInt8, parent::Int, first::Int, last::Int,
                         entity::Bool)
    node = _xml_new_node!(doc, kind, parent)
    doc.tfirst[node] = first
    doc.tlast[node] = last
    doc.tentity[node] = entity
    return node
end

function _xml_parse(text::AbstractString, context::AbstractString)
    src = String(text)
    isvalid(src) || _fmt_error("$context: the XML document is not valid UTF-8")
    bytes = codeunits(src)
    n = length(bytes)
    doc = _XMLDoc(src, UInt8[], Int[], Int[], Int[], Int[], Int[], Int[], Int[], Int[],
                  Int[], Int[], Bool[], Int[], Int[], Int[], Bool[], String[],
                  Dict{String,Int}(), 0, Dict{Tuple{Int,Int},String}())
    i = 1
    # UTF-8 byte order mark
    n >= 3 && bytes[1] == 0xef && bytes[2] == 0xbb && bytes[3] == 0xbf && (i = 4)
    stack = Int[]
    @inbounds while i <= n
        b = bytes[i]
        if b != UInt8('<')
            j = i
            entity = false
            while j <= n && bytes[j] != UInt8('<')
                (bytes[j] == UInt8('&') || bytes[j] == 0x0d) && (entity = true)
                j += 1
            end
            if isempty(stack)
                for k in i:(j - 1)
                    _xml_space(bytes[k]) ||
                        _fmt_error("$context: character data outside the root element")
                end
            else
                _xml_text_node!(doc, _XML_TEXT, stack[end], i, j - 1, entity)
            end
            i = j
            continue
        end
        i + 1 <= n || _fmt_error("$context: unterminated markup at the end of the document")
        c = bytes[i + 1]
        if c == UInt8('?')
            k = _xml_find(src, "?>", i + 2)
            k == 0 && _fmt_error("$context: unterminated processing instruction")
            i = k + 2
        elseif c == UInt8('!')
            if i + 3 <= n && bytes[i + 2] == UInt8('-') && bytes[i + 3] == UInt8('-')
                k = _xml_find(src, "-->", i + 4)
                k == 0 && _fmt_error("$context: unterminated comment")
                i = k + 3
            elseif i + 8 <= n && view(bytes, (i + 2):(i + 8)) == codeunits("[CDATA[")
                isempty(stack) && _fmt_error("$context: CDATA section outside the root element")
                k = _xml_find(src, "]]>", i + 9)
                k == 0 && _fmt_error("$context: unterminated CDATA section")
                _xml_text_node!(doc, _XML_CDATA, stack[end], i + 9, k - 1, false)
                i = k + 3
            elseif i + 8 <= n && view(bytes, (i + 2):(i + 8)) == codeunits("DOCTYPE")
                doc.root == 0 || _fmt_error("$context: DOCTYPE after the root element")
                j = i + 9
                depth = 0
                while j <= n
                    bj = bytes[j]
                    if bj == UInt8('[')
                        depth += 1
                    elseif bj == UInt8(']')
                        depth -= 1
                    elseif bj == UInt8('>') && depth <= 0
                        break
                    elseif bj == UInt8('<') && j + 2 <= n && bytes[j + 1] == UInt8('!') &&
                           bytes[j + 2] != UInt8('-')
                        # Entity and attribute-list declarations would change how
                        # the document reads; DOMParser expands them, this
                        # parser does not.
                        _fmt_error("$context: DOCTYPE declarations are not supported")
                    end
                    j += 1
                end
                j <= n || _fmt_error("$context: unterminated DOCTYPE")
                i = j + 1
            else
                _fmt_error("$context: malformed markup declaration")
            end
        elseif c == UInt8('/')
            j = i + 2
            while j <= n && _xml_name_byte(bytes[j])
                j += 1
            end
            j > i + 2 || _fmt_error("$context: end tag without a name")
            name = SubString(src, i + 2, prevind(src, j))
            while j <= n && _xml_space(bytes[j])
                j += 1
            end
            (j <= n && bytes[j] == UInt8('>')) || _fmt_error("$context: malformed end tag")
            isempty(stack) && _fmt_error("$context: end tag </$name> without a start tag")
            doc.names[doc.name[stack[end]]] == name ||
                _fmt_error("$context: end tag </$name> does not match " *
                           "<$(doc.names[doc.name[stack[end]]])>")
            pop!(stack)
            i = j + 1
        else
            j = i + 1
            while j <= n && _xml_name_byte(bytes[j])
                j += 1
            end
            j > i + 1 || _fmt_error("$context: start tag without a name")
            (doc.root != 0 && isempty(stack)) &&
                _fmt_error("$context: more than one root element")
            length(stack) < _XML_MAX_DEPTH ||
                _fmt_error("$context: elements are nested deeper than $_XML_MAX_DEPTH levels")
            parent = isempty(stack) ? 0 : stack[end]
            node = _xml_new_node!(doc, _XML_ELEMENT, parent)
            qname = SubString(src, i + 1, prevind(src, j))
            doc.name[node] = _xml_intern!(doc, qname)
            colon = findfirst(==(':'), qname)
            doc.lname[node] = colon === nothing ? doc.name[node] :
                              _xml_intern!(doc, SubString(qname, colon + 1))
            doc.root == 0 && (doc.root = node)
            closed = false
            while true
                while j <= n && _xml_space(bytes[j])
                    j += 1
                end
                j <= n || _fmt_error("$context: unterminated start tag <$qname>")
                bj = bytes[j]
                if bj == UInt8('>')
                    j += 1
                    break
                elseif bj == UInt8('/')
                    (j + 1 <= n && bytes[j + 1] == UInt8('>')) ||
                        _fmt_error("$context: malformed empty-element tag <$qname>")
                    closed = true
                    j += 2
                    break
                end
                a = j
                while j <= n && _xml_name_byte(bytes[j])
                    j += 1
                end
                j > a || _fmt_error("$context: malformed attribute in <$qname>")
                aname = SubString(src, a, prevind(src, j))
                while j <= n && _xml_space(bytes[j])
                    j += 1
                end
                (j <= n && bytes[j] == UInt8('=')) ||
                    _fmt_error("$context: attribute $aname in <$qname> has no value")
                j += 1
                while j <= n && _xml_space(bytes[j])
                    j += 1
                end
                j <= n || _fmt_error("$context: unterminated start tag <$qname>")
                q = bytes[j]
                (q == UInt8('"') || q == UInt8('\'')) ||
                    _fmt_error("$context: attribute $aname in <$qname> is not quoted")
                v = j + 1
                entity = false
                k = v
                while k <= n && bytes[k] != q
                    bk = bytes[k]
                    bk == UInt8('<') &&
                        _fmt_error("$context: '<' in the value of attribute $aname")
                    (bk == UInt8('&') || bk == 0x09 || bk == 0x0a || bk == 0x0d) &&
                        (entity = true)
                    k += 1
                end
                k <= n || _fmt_error("$context: unterminated value of attribute $aname")
                aid = _xml_intern!(doc, aname)
                for t in doc.attr_first[node]:(length(doc.attr_name))
                    doc.attr_name[t] == aid &&
                        _fmt_error("$context: attribute $aname repeated in <$qname>")
                end
                push!(doc.attr_name, aid)
                push!(doc.attr_vfirst, v)
                push!(doc.attr_vlast, k - 1)
                push!(doc.attr_entity, entity)
                doc.attr_count[node] += 1
                j = k + 1
            end
            closed || push!(stack, node)
            i = j
        end
    end
    isempty(stack) ||
        _fmt_error("$context: element <$(doc.names[doc.name[stack[end]]])> is not closed")
    doc.root == 0 && _fmt_error("$context: the document has no root element")
    return doc
end

# Replace the predefined and character references (XML 1.0 section 4.6),
# normalise line ends (2.11) and, for attribute values, map whitespace to
# spaces (3.3.3).
function _xml_decode(doc::_XMLDoc, first::Int, last::Int, attribute::Bool,
                     context::AbstractString)
    bytes = codeunits(doc.src)
    out = IOBuffer(sizehint=max(last - first + 1, 0))
    i = first
    @inbounds while i <= last
        b = bytes[i]
        if b == UInt8('&')
            k = i + 1
            while k <= last && bytes[k] != UInt8(';')
                k += 1
            end
            k <= last || _fmt_error("$context: unterminated character reference")
            ref = SubString(doc.src, i + 1, prevind(doc.src, k))
            if ref == "lt"
                write(out, '<')
            elseif ref == "gt"
                write(out, '>')
            elseif ref == "amp"
                write(out, '&')
            elseif ref == "quot"
                write(out, '"')
            elseif ref == "apos"
                write(out, '\'')
            elseif startswith(ref, "#x") || startswith(ref, "#")
                hex = startswith(ref, "#x")
                digits = SubString(ref, hex ? 3 : 2)
                code = isempty(digits) ? nothing :
                       tryparse(UInt32, digits; base=hex ? 16 : 10)
                (code === nothing || code == 0 || code > 0x10ffff ||
                 0xd800 <= code <= 0xdfff) &&
                    _fmt_error("$context: invalid character reference &$ref;")
                write(out, Char(code))
            else
                _fmt_error("$context: undeclared entity &$ref;")
            end
            i = k + 1
        elseif b == 0x0d
            write(out, attribute ? UInt8(' ') : UInt8('\n'))
            i += (i + 1 <= last && bytes[i + 1] == 0x0a) ? 2 : 1
        elseif attribute && (b == 0x09 || b == 0x0a)
            write(out, UInt8(' '))
            i += 1
        else
            write(out, b)
            i += 1
        end
    end
    return String(take!(out))
end

# The bytes first:last of a valid UTF-8 string as a String; `last` may fall
# inside a multi-byte character that ends there.
_xml_sub(src::String, first::Int, last::Int) =
    first > last ? "" : String(SubString(src, first, prevind(src, last + 1)))

# Bytes of `s` for an error message (any byte range of any string).
_fmt_snippet(s::AbstractString, first::Int, last::Int) =
    String(codeunits(s)[max(first, 1):min(last, ncodeunits(s))])

@inline _xml_is_element(doc::_XMLDoc, node::Int) = doc.kind[node] == _XML_ELEMENT
_xml_node_name(doc::_XMLDoc, node::Int) =
    doc.kind[node] == _XML_ELEMENT ? doc.names[doc.name[node]] :
    doc.kind[node] == _XML_TEXT ? "#text" : "#cdata-section"

# Attribute slot of interned name `aid` on `node`, or 0.
function _xml_attr_slot(doc::_XMLDoc, node::Int, aid::Int)
    aid == 0 && return 0
    first = doc.attr_first[node]
    @inbounds for t in first:(first + doc.attr_count[node] - 1)
        doc.attr_name[t] == aid && return t
    end
    return 0
end

function _xml_has_attr(doc::_XMLDoc, node::Int, name::AbstractString)
    aid = _xml_id(doc, name)
    haskey(doc.overrides, (node, aid)) && return true
    return _xml_attr_slot(doc, node, aid) != 0
end

# getAttribute: the value, or `nothing` when the attribute is absent.
function _xml_attr(doc::_XMLDoc, node::Int, name::AbstractString)
    aid = _xml_id(doc, name)
    aid == 0 && return nothing
    override = get(doc.overrides, (node, aid), nothing)
    override === nothing || return override
    t = _xml_attr_slot(doc, node, aid)
    t == 0 && return nothing
    doc.attr_entity[t] &&
        return _xml_decode(doc, doc.attr_vfirst[t], doc.attr_vlast[t], true, "XML attribute")
    return _xml_sub(doc.src, doc.attr_vfirst[t], doc.attr_vlast[t])
end

function _xml_set_attr!(doc::_XMLDoc, node::Int, name::AbstractString, value::String)
    aid = _xml_id(doc, name)
    aid == 0 && (aid = _xml_intern!(doc, SubString(String(name), 1)))
    doc.overrides[(node, aid)] = value
    return value
end

# Byte range of attribute `aid` when it can be read in place (no reference to
# expand), (0, -1) when absent; `nothing` when it needs decoding.
function _xml_attr_range(doc::_XMLDoc, node::Int, aid::Int)
    t = _xml_attr_slot(doc, node, aid)
    t == 0 && return (0, -1)
    doc.attr_entity[t] && return nothing
    return (doc.attr_vfirst[t], doc.attr_vlast[t])
end

# Child nodes (elements and text) in document order.
struct _XMLChildren
    doc::_XMLDoc
    node::Int
end
_xml_children(doc::_XMLDoc, node::Int) = _XMLChildren(doc, node)
Base.IteratorSize(::Type{_XMLChildren}) = Base.SizeUnknown()
Base.eltype(::Type{_XMLChildren}) = Int
function Base.iterate(it::_XMLChildren, state::Int=it.doc.first_child[it.node])
    state == 0 && return nothing
    return state, it.doc.next_sibling[state]
end

# Element children with qualified name `name` (ColladaParser getElementsByTagName).
function _xml_child_elements(doc::_XMLDoc, node::Int, name::AbstractString)
    out = Int[]
    id = _xml_id(doc, name)
    id == 0 && return out
    for c in _xml_children(doc, node)
        doc.kind[c] == _XML_ELEMENT && doc.name[c] == id && push!(out, c)
    end
    return out
end

function _xml_first_child_element(doc::_XMLDoc, node::Int, name::AbstractString)
    id = _xml_id(doc, name)
    id == 0 && return 0
    for c in _xml_children(doc, node)
        doc.kind[c] == _XML_ELEMENT && doc.name[c] == id && return c
    end
    return 0
end

# Descendant elements of `node` in document order whose qualified name
# (`local_name=false`, Element.getElementsByTagName) or local name
# (`local_name=true`, a CSS type selector in an XML document) is `name`.
# Iterative, so deep documents cannot overflow the stack.
function _xml_descendants(doc::_XMLDoc, node::Int, name::AbstractString;
                          local_name::Bool=false, first_only::Bool=false)
    out = Int[]
    id = _xml_id(doc, name)
    id == 0 && return out
    names = local_name ? doc.lname : doc.name
    c = doc.first_child[node]
    while c != 0
        if doc.kind[c] == _XML_ELEMENT
            if names[c] == id
                push!(out, c)
                first_only && return out
            end
            if doc.first_child[c] != 0
                c = doc.first_child[c]
                continue
            end
        end
        while c != 0 && doc.next_sibling[c] == 0
            c = doc.parent[c]
            c == node && return out
        end
        c == 0 && return out
        c = doc.next_sibling[c]
    end
    return out
end

function _xml_has_ancestor(doc::_XMLDoc, node::Int, lid::Int)
    p = doc.parent[node]
    while p != 0
        doc.lname[p] == lid && return true
        p = doc.parent[p]
    end
    return false
end

# querySelectorAll("a b") for type selectors: descendants of `node` with local
# name `b` that have an ancestor with local name `a`.
function _xml_select_pair(doc::_XMLDoc, node::Int, a::AbstractString, b::AbstractString)
    found = _xml_descendants(doc, node, b; local_name=true)
    aid = _xml_id(doc, a)
    aid == 0 && return Int[]
    return filter(c -> _xml_has_ancestor(doc, c, aid), found)
end

function _xml_select_first(doc::_XMLDoc, node::Int, name::AbstractString)
    found = _xml_descendants(doc, node, name; local_name=true, first_only=true)
    return isempty(found) ? 0 : found[1]
end

# Node.textContent: the text of every text and CDATA descendant.
function _xml_text(doc::_XMLDoc, node::Int, context::AbstractString="XML text")
    kind = doc.kind[node]
    if kind != _XML_ELEMENT
        doc.tentity[node] &&
            return _xml_decode(doc, doc.tfirst[node], doc.tlast[node], false, context)
        return _xml_sub(doc.src, doc.tfirst[node], doc.tlast[node])
    end
    single = _xml_single_text_range(doc, node)
    single === nothing || return _xml_sub(doc.src, single[1], single[2])
    out = IOBuffer()
    c = doc.first_child[node]
    while c != 0
        if doc.kind[c] == _XML_ELEMENT
            if doc.first_child[c] != 0
                c = doc.first_child[c]
                continue
            end
        else
            write(out, _xml_text(doc, c, context))
        end
        while c != 0 && doc.next_sibling[c] == 0
            c = doc.parent[c]
            c == node && return String(take!(out))
        end
        c == 0 && break
        c = doc.next_sibling[c]
    end
    return String(take!(out))
end

# Byte range of the text content of `node` when it is a single text child that
# can be read in place; `nothing` otherwise (several pieces, references, child
# elements). An element without children has the empty range.
function _xml_single_text_range(doc::_XMLDoc, node::Int)
    c = doc.first_child[node]
    c == 0 && return (1, 0)
    (doc.next_sibling[c] == 0 && doc.kind[c] != _XML_ELEMENT && !doc.tentity[c]) ||
        return nothing
    return (doc.tfirst[c], doc.tlast[c])
end

# Text content as (string, first, last) for in-place number scanning.
function _xml_text_span(doc::_XMLDoc, node::Int, context::AbstractString)
    r = _xml_single_text_range(doc, node)
    r === nothing || return doc.src, r[1], r[2]
    s = _xml_text(doc, node, context)
    return s, 1, ncodeunits(s)
end

# ========================== JavaScript number parsing ==========================
# The loaders read numbers with JavaScript's parseFloat, parseInt and Number;
# these scanners reproduce their grammars on byte ranges without allocating.

@inline _js_space(b::UInt8) = b == 0x20 || b == 0x09 || b == 0x0a || b == 0x0d ||
                              b == 0x0b || b == 0x0c
@inline _js_digit(b::UInt8) = UInt8('0') <= b <= UInt8('9')

# End (inclusive) of the longest StrDecimalLiteral starting at `i`, or i - 1.
function _js_decimal_end(bytes, i::Int, last::Int)
    j = i
    j <= last && (bytes[j] == UInt8('+') || bytes[j] == UInt8('-')) && (j += 1)
    if j + 7 <= last && view(bytes, j:(j + 7)) == codeunits("Infinity")
        return j + 7
    end
    digits = false
    while j <= last && _js_digit(bytes[j])
        j += 1
        digits = true
    end
    if j <= last && bytes[j] == UInt8('.')
        k = j + 1
        while k <= last && _js_digit(bytes[k])
            k += 1
            digits = true
        end
        digits && (j = k)
    end
    digits || return i - 1
    if j <= last && (bytes[j] == UInt8('e') || bytes[j] == UInt8('E'))
        k = j + 1
        k <= last && (bytes[k] == UInt8('+') || bytes[k] == UInt8('-')) && (k += 1)
        if k <= last && _js_digit(bytes[k])
            while k <= last && _js_digit(bytes[k])
                k += 1
            end
            j = k
        end
    end
    return j - 1
end

function _js_decimal_value(s::String, first::Int, last::Int)
    bytes = codeunits(s)
    k = first
    negative = bytes[k] == UInt8('-')
    (bytes[k] == UInt8('+') || negative) && (k += 1)
    if bytes[k] == UInt8('I')
        return negative ? -Inf : Inf
    end
    value = tryparse(Float64, SubString(s, first, last))
    value === nothing && _fmt_error("number $(SubString(s, first, last)) could not be read")
    return value
end

# parseFloat(s[first:last]): NaN when no prefix is a number.
function _js_parse_float(s::String, first::Int, last::Int)
    bytes = codeunits(s)
    i = first
    while i <= last && _js_space(bytes[i])
        i += 1
    end
    i <= last || return NaN
    e = _js_decimal_end(bytes, i, last)
    e < i && return NaN
    return _js_decimal_value(s, i, e)
end
_js_parse_float(s::AbstractString) = (t = String(s); _js_parse_float(t, 1, ncodeunits(t)))
_js_parse_float(::Nothing) = NaN

# Number(s[first:last]) for a token without surrounding whitespace in the
# StrDecimalLiteral form (hexadecimal, octal and binary literals give NaN).
function _js_number(s::String, first::Int, last::Int)
    first > last && return 0.0
    e = _js_decimal_end(codeunits(s), first, last)
    e == last || return NaN
    return _js_decimal_value(s, first, last)
end

# parseInt(s[first:last], 10) (or without a radix when `auto_hex`, which
# also reads a 0x prefix as hexadecimal): NaN when no digits lead.
function _js_parse_int(s::String, first::Int, last::Int; auto_hex::Bool=false)
    bytes = codeunits(s)
    i = first
    while i <= last && _js_space(bytes[i])
        i += 1
    end
    i <= last || return NaN
    negative = false
    if bytes[i] == UInt8('+') || bytes[i] == UInt8('-')
        negative = bytes[i] == UInt8('-')
        i += 1
    end
    base = 10
    if auto_hex && i + 1 <= last && bytes[i] == UInt8('0') &&
       (bytes[i + 1] == UInt8('x') || bytes[i + 1] == UInt8('X'))
        base = 16
        i += 2
    end
    value = 0.0
    digits = false
    while i <= last
        b = bytes[i]
        d = _js_digit(b) ? Int(b - UInt8('0')) :
            base == 16 && UInt8('a') <= (b | 0x20) <= UInt8('f') ? Int((b | 0x20) - UInt8('a')) + 10 :
            -1
        d < 0 && break
        value = value * base + d
        digits = true
        i += 1
    end
    digits || return NaN
    return negative ? -value : value
end
_js_parse_int(s::AbstractString; auto_hex::Bool=false) =
    (t = String(s); _js_parse_int(t, 1, ncodeunits(t); auto_hex=auto_hex))
_js_parse_int(::Nothing; auto_hex::Bool=false) = NaN

# The next whitespace-separated token of bytes[i:last] (String.split(/\s+/)
# after trim) as (first, last), or (0, -1) when none is left.
@inline function _js_next_token(bytes, i::Int, last::Int)
    @inbounds while i <= last && _js_space(bytes[i])
        i += 1
    end
    i <= last || return (0, -1)
    j = i
    @inbounds while j <= last && !_js_space(bytes[j])
        j += 1
    end
    return (i, j - 1)
end

# An integer index read as a JavaScript number, checked to be a whole number
# representable as Int.
function _fmt_checked_int(value::Float64, context::AbstractString)
    (isfinite(value) && isinteger(value) && abs(value) <= 2.0^53) ||
        _fmt_error("$context must be an integer (got $value)")
    return Int(value)
end

# JavaScript object key order (OrdinaryOwnPropertyKeys): array-index keys in
# ascending numeric order, then the other keys in insertion order.
function _js_key_order(keys::Vector{String})
    is_index(k) = !isempty(k) && all(c -> '0' <= c <= '9', k) &&
                  (k == "0" || k[1] != '0') && ncodeunits(k) <= 10 &&
                  parse(Int, k) < 4294967295
    indexed = filter(is_index, keys)
    sort!(indexed; by=k -> parse(Int, k))
    return vcat(indexed, filter(!is_index, keys))
end

# ========================== VTK ==========================
# three.js VTKLoader (examples/jsm/loaders/VTKLoader.js). VTKLoader.parse
# looks at the first 250 bytes (VTKLoader.js:1273): a first line holding
# "xml" selects the XML reader, a third line holding "ASCII" the legacy ASCII
# reader, anything else the legacy binary reader.

const _VTK_CONTEXT = "VTK"

_vtk_error(msg::AbstractString) = _fmt_error("VTK: " * msg)

# Lines of bytes split at '\n' (String.split('\n')), each passed trimmed.
function _vtk_line_ranges(bytes)
    starts = Int[]
    stops = Int[]
    n = length(bytes)
    i = 1
    while true
        j = i
        while j <= n && bytes[j] != UInt8('\n')
            j += 1
        end
        push!(starts, i)
        push!(stops, j - 1)
        j > n && break
        i = j + 1
    end
    return starts, stops
end

# String.prototype.trim: whitespace and the byte order mark.
function _vtk_trim(bytes, first::Int, last::Int)
    while first <= last
        b = bytes[first]
        if _js_space(b)
            first += 1
        elseif b == 0xef && first + 2 <= last && bytes[first + 1] == 0xbb &&
               bytes[first + 2] == 0xbf
            first += 3
        else
            break
        end
    end
    while last >= first && _js_space(bytes[last])
        last -= 1
    end
    return first, last
end

@inline function _vtk_startswith(bytes, first::Int, last::Int, word::String)
    w = codeunits(word)
    last - first + 1 >= length(w) || return false
    @inbounds for k in eachindex(w)
        bytes[first + k - 1] == w[k] || return false
    end
    return true
end

# `^WORD[ ]+...`: the word, then at least one space.
@inline _vtk_header(bytes, first::Int, last::Int, word::String) =
    _vtk_startswith(bytes, first, last, word) &&
    first + ncodeunits(word) <= last && bytes[first + ncodeunits(word)] == UInt8(' ')

# `line.split(' ')[k]` (0-based k) as a byte range, or (0, -1).
function _vtk_split_space(bytes, first::Int, last::Int, k::Int)
    field = 0
    i = first
    while true
        j = i
        while j <= last && bytes[j] != UInt8(' ')
            j += 1
        end
        field == k && return (i, j - 1)
        j > last && return (0, -1)
        field += 1
        i = j + 1
    end
end

# DATASET POLYDATA check of VTKLoader.js:175-179 and 443-447.
function _vtk_check_dataset(s::String, bytes, first::Int, last::Int)
    a, b = _vtk_split_space(bytes, first, last, 1)
    (a != 0 && b - a == 7 && _vtk_startswith(bytes, a, b, "POLYDATA")) && return nothing
    _vtk_error("unsupported DATASET type: " * (a == 0 ? "undefined" : _fmt_snippet(s, a, b)))
end

@inline _vtk_word_byte(b::UInt8) =
    _js_digit(b) || UInt8('a') <= (b | 0x20) <= UInt8('z') || b == UInt8('_')

# The header patterns of VTKLoader.js:148-157: `^WORD[ ]+`, then (with
# `named`) `(\w+)[ ]+`, then a digit (`:digit`), the character 3 (`:three`)
# or a word character (`:word`).
function _vtk_pattern(bytes, first::Int, last::Int, word::String, named::Bool,
                      tail::Symbol)
    _vtk_header(bytes, first, last, word) || return false
    i = first + ncodeunits(word)
    while i <= last && bytes[i] == UInt8(' ')
        i += 1
    end
    if named
        j = i
        while j <= last && _vtk_word_byte(bytes[j])
            j += 1
        end
        (j > i && j <= last && bytes[j] == UInt8(' ')) || return false
        i = j
        while i <= last && bytes[i] == UInt8(' ')
            i += 1
        end
    end
    i <= last || return false
    b = bytes[i]
    tail === :digit && return _js_digit(b)
    tail === :three && return b == UInt8('3')
    return _vtk_word_byte(b)
end

# patWord (VTKLoader.js:117): the line starts with a character that is not a
# digit, '.', whitespace or '-'.
@inline _vtk_is_word_line(bytes, first::Int, last::Int) =
    first <= last && !(_js_digit(bytes[first]) || bytes[first] == UInt8('.') ||
                       _js_space(bytes[first]) || bytes[first] == UInt8('-'))

# parseFloats of one line, grouped in threes (`k + 2 < values.length`); a
# value that parseFloat cannot read (NaN) or that is infinite is an error.
function _vtk_push_line_triples!(dest::Vector{Float64}, s::String, first::Int, last::Int,
                                 what::String, srgb::Bool)
    bytes = codeunits(s)
    count = 0
    a = 0.0
    b = 0.0
    p = first
    while true
        i, j = _js_next_token(bytes, p, last)
        i == 0 && break
        p = j + 1
        v = _js_parse_float(s, i, j)
        isfinite(v) || _vtk_error("$what value $(_fmt_snippet(s, i, j)) is not a finite number")
        count += 1
        r = count % 3
        if r == 1
            a = v
        elseif r == 2
            b = v
        elseif srgb
            push!(dest, _srgb_texel_to_linear(a), _srgb_texel_to_linear(b),
                  _srgb_texel_to_linear(v))
        else
            push!(dest, a, b, v)
        end
    end
    return dest
end

# patConnectivity (VTKLoader.js:136): `^(\d+)\s+([\s\d]*)`. Returns the vertex
# count and the byte range of the index list, or (-1, 0, -1).
function _vtk_connectivity(bytes, first::Int, last::Int)
    i = first
    while i <= last && _js_digit(bytes[i])
        i += 1
    end
    i > first || return (-1, 0, -1)
    (i <= last && _js_space(bytes[i])) || return (-1, 0, -1)
    count = 0.0
    for k in first:(i - 1)
        count = count * 10 + (bytes[k] - UInt8('0'))
    end
    while i <= last && _js_space(bytes[i])
        i += 1
    end
    j = i
    while j <= last && (_js_space(bytes[j]) || _js_digit(bytes[j]))
        j += 1
    end
    return (count, i, j - 1)
end

# Triangles of one legacy ASCII cell (VTKLoader.js:198-218 fan, 224-251
# strip); the index list must hold the `count` indices the loader reads.
function _vtk_ascii_cell!(indices::Vector{Int}, s::String, count::Float64, first::Int,
                          last::Int, strip::Bool)
    count >= 3 || return indices
    bytes = codeunits(s)
    seen = 0
    w0 = 0
    w1 = 0
    p = first
    while seen < count
        i, j = _js_next_token(bytes, p, last)
        i == 0 && break
        p = j + 1
        v = _js_parse_int(s, i, j)
        idx = isfinite(v) && v <= typemax(Int) ? Int(v) : typemax(Int)
        if seen == 0
            w0 = idx
        elseif seen == 1
            w1 = idx
        elseif strip
            # the triangle starting at strip vertex j = seen - 2
            if isodd(seen - 2)
                push!(indices, w0, idx, w1)
            else
                push!(indices, w0, w1, idx)
            end
            w0, w1 = w1, idx
        else
            push!(indices, w0, w1, idx)
            w1 = idx
        end
        seen += 1
    end
    seen >= count ||
        _vtk_error("a cell lists $seen indices where its count is $(Int(min(count, 2.0^53)))")
    return indices
end

# Headers that start a VERTICES or LINES cell list or an attribute section
# whose values VTKLoader.js would otherwise read as the section before them.
const _VTK_SECTION_ENDS = ("VERTICES", "LINES", "SCALARS", "VECTORS",
                           "TEXTURE_COORDINATES", "TENSORS", "FIELD", "LOOKUP_TABLE",
                           "COLOR_SCALARS")

function _vtk_parse_ascii(s::String)
    bytes = codeunits(s)
    indices = Int[]
    positions = Float64[]
    colors = Float64[]
    normals = Float64[]
    in_points = in_polygons = in_strips = false
    in_point_data = in_cell_data = in_color = in_normals = false
    starts, stops = _vtk_line_ranges(bytes)
    for l in eachindex(starts)
        first, last = _vtk_trim(bytes, starts[l], stops[l])
        if _vtk_startswith(bytes, first, last, "DATASET")
            _vtk_check_dataset(s, bytes, first, last)
        elseif in_points
            _vtk_is_word_line(bytes, first, last) ||
                _vtk_push_line_triples!(positions, s, first, last, "POINTS", false)
        elseif in_polygons || in_strips
            if _vtk_header(bytes, first, last, "OFFSETS") ||
               _vtk_header(bytes, first, last, "CONNECTIVITY")
                _vtk_error("the OFFSETS/CONNECTIVITY cell layout of legacy VTK 5 files " *
                           "is not supported; VTKLoader reads one cell per line")
            end
            count, a, b = _vtk_connectivity(bytes, first, last)
            count >= 0 && _vtk_ascii_cell!(indices, s, count, a, b, in_strips)
        elseif in_point_data || in_cell_data
            if in_color
                _vtk_is_word_line(bytes, first, last) ||
                    _vtk_push_line_triples!(colors, s, first, last, "COLOR_SCALARS", true)
            elseif in_normals
                _vtk_is_word_line(bytes, first, last) ||
                    _vtk_push_line_triples!(normals, s, first, last, "NORMALS", false)
            end
        end
        if _vtk_header(bytes, first, last, "POLYGONS")
            in_polygons, in_points, in_strips = true, false, false
        elseif _vtk_header(bytes, first, last, "POINTS")
            in_polygons, in_points, in_strips = false, true, false
        elseif _vtk_header(bytes, first, last, "TRIANGLE_STRIPS")
            in_polygons, in_points, in_strips = false, false, true
        elseif _vtk_pattern(bytes, first, last, "POINT_DATA", false, :digit)
            in_point_data = true
            in_points = in_polygons = in_strips = false
        elseif _vtk_pattern(bytes, first, last, "CELL_DATA", false, :digit)
            in_cell_data = true
            in_points = in_polygons = in_strips = false
        elseif _vtk_pattern(bytes, first, last, "COLOR_SCALARS", true, :three)
            in_color, in_normals = true, false
            in_points = in_polygons = in_strips = false
        elseif _vtk_pattern(bytes, first, last, "NORMALS", true, :word)
            in_normals, in_color = true, false
            in_points = in_polygons = in_strips = false
        elseif any(word -> _vtk_header(bytes, first, last, word), _VTK_SECTION_ENDS)
            in_points = in_polygons = in_strips = in_color = in_normals = false
        end
    end
    return _vtk_ascii_geometry(positions, normals, colors, indices)
end

function _vtk_check_indices(indices::Vector{Int}, npoints::Int)
    @inbounds for k in eachindex(indices)
        v = indices[k]
        0 <= v < npoints || _vtk_error("cell index $v is outside the $npoints points")
        indices[k] = v + 1
    end
    return indices
end

# VTKLoader.js:348-397.
function _vtk_ascii_geometry(positions, normals, colors, indices)
    npoints = length(positions) ÷ 3
    _vtk_check_indices(indices, npoints)
    nfaces = length(indices) ÷ 3
    geo = BufferGeometry(positions,
                         length(normals) == length(positions) ? normals : Float64[],
                         Float64[], indices, npoints, nfaces)
    if length(colors) != length(indices) || isempty(indices)
        # "stagger": one colour per point. With no cells three.js takes the
        # cell branch and its toNonIndexed() drops every point; the points
        # are kept here.
        length(colors) == length(positions) && set_attribute!(geo, :color, colors, 3)
        return geo
    end
    # "cell": one colour per triangle; VTKLoader.js:385 converts the already
    # linear colour from sRGB a second time.
    flat = to_non_indexed(geo)
    cell_colors = Vector{Float64}(undef, 9nfaces)
    @inbounds for t in 1:nfaces
        r = _srgb_texel_to_linear(colors[3t - 2])
        g = _srgb_texel_to_linear(colors[3t - 1])
        b = _srgb_texel_to_linear(colors[3t])
        for k in 0:2
            cell_colors[9(t - 1) + 3k + 1] = r
            cell_colors[9(t - 1) + 3k + 2] = g
            cell_colors[9(t - 1) + 3k + 3] = b
        end
    end
    set_attribute!(flat, :color, cell_colors, 3)
    return flat
end

@inline function _vtk_be_u32(bytes, p::Int)
    (p >= 1 && p + 3 <= length(bytes)) || _vtk_error("binary data is truncated")
    @inbounds return (UInt32(bytes[p]) << 24) | (UInt32(bytes[p + 1]) << 16) |
                     (UInt32(bytes[p + 2]) << 8) | UInt32(bytes[p + 3])
end
@inline _vtk_be_f32(bytes, p::Int) = Float64(reinterpret(Float32, _vtk_be_u32(bytes, p)))
@inline _vtk_be_i32(bytes, p::Int) = Int(reinterpret(Int32, _vtk_be_u32(bytes, p)))

# parseInt(line.split(' ')[k], 10) as a non-negative count.
function _vtk_header_count(s::String, bytes, first::Int, last::Int, k::Int, what::String)
    a, b = _vtk_split_space(bytes, first, last, k)
    v = a == 0 ? NaN : _js_parse_int(s, a, b)
    (isfinite(v) && isinteger(v) && 0 <= v <= 2.0^53) ||
        _vtk_error("$what header $(repr(_fmt_snippet(s, first, last))) has no valid count")
    return Int(v)
end

function _vtk_binary_type(s::String, bytes, first::Int, last::Int, k::Int, what::String)
    a, b = _vtk_split_space(bytes, first, last, k)
    a != 0 && b - a == 4 && _vtk_startswith(bytes, a, b, "float") && return nothing
    # VTKLoader.js:462 and 572 read every value as a big-endian float32.
    _vtk_error("binary $what data must be of type float, as VTKLoader reads it")
end

# Legacy binary polydata (VTKLoader.js:403-607): big-endian float32 points
# and normals, int32 cells.
function _vtk_parse_binary(s::String)
    bytes = codeunits(s)
    n = length(bytes)
    points = Float64[]
    normals = Float64[]
    indices = Int[]
    index = 1
    findline(start) = (e = something(findnext(==(UInt8('\n')), bytes, start), n + 1); (start, e - 1, e + 1))
    while true
        first, last, next = findline(index)
        if _vtk_startswith(bytes, first, last, "DATASET")
            _vtk_check_dataset(s, bytes, first, last)
        elseif _vtk_startswith(bytes, first, last, "POINTS")
            count = _vtk_header_count(s, bytes, first, last, 1, "POINTS")
            _vtk_binary_type(s, bytes, first, last, 2, "POINTS")
            count <= (n - next + 1) ÷ 12 || _vtk_error("POINTS data is truncated")
            points = Vector{Float64}(undef, 3count)
            p = next
            @inbounds for i in 1:3count
                points[i] = _vtk_be_f32(bytes, p)
                p += 4
            end
            next += 12count + 1
        elseif _vtk_startswith(bytes, first, last, "TRIANGLE_STRIPS") ||
               _vtk_startswith(bytes, first, last, "POLYGONS")
            strip = _vtk_startswith(bytes, first, last, "TRIANGLE_STRIPS")
            what = strip ? "TRIANGLE_STRIPS" : "POLYGONS"
            ncells = _vtk_header_count(s, bytes, first, last, 1, what)
            size = _vtk_header_count(s, bytes, first, last, 2, what)
            size <= (n - next + 1) ÷ 4 || _vtk_error("$what data is truncated")
            ncells <= size || _vtk_error("$what declares more cells than values")
            p = next
            stop = next + 4size
            for _ in 1:ncells
                m = _vtk_be_i32(bytes, p)
                p += 4
                (m >= 0 && p + 4m <= stop) ||
                    _vtk_error("$what cell size $m exceeds the declared data")
                if m >= 3
                    if strip
                        for j in 0:(m - 3)
                            a = _vtk_be_i32(bytes, p + 4j)
                            b = _vtk_be_i32(bytes, p + 4(j + 1))
                            c = _vtk_be_i32(bytes, p + 4(j + 2))
                            isodd(j) ? push!(indices, a, c, b) : push!(indices, a, b, c)
                        end
                    else
                        a = _vtk_be_i32(bytes, p)
                        for j in 1:(m - 2)
                            push!(indices, a, _vtk_be_i32(bytes, p + 4j),
                                  _vtk_be_i32(bytes, p + 4(j + 1)))
                        end
                    end
                end
                p += 4m
            end
            p == stop || _vtk_error("$what cells do not fill their declared size $size")
            next += 4size + 1
        elseif _vtk_startswith(bytes, first, last, "POINT_DATA")
            count = _vtk_header_count(s, bytes, first, last, 1, "POINT_DATA")
            f2, l2, next = findline(next)
            # VTKLoader.js:563-577 reads the first attribute as normals.
            _vtk_startswith(bytes, f2, l2, "NORMALS ") ||
                _vtk_error("binary POINT_DATA must start with NORMALS, the only " *
                           "attribute VTKLoader reads from binary files")
            _vtk_binary_type(s, bytes, f2, l2, 2, "NORMALS")
            count <= (n - next + 1) ÷ 12 || _vtk_error("NORMALS data is truncated")
            normals = Vector{Float64}(undef, 3count)
            p = next
            @inbounds for i in 1:3count
                normals[i] = _vtk_be_f32(bytes, p)
                p += 4
            end
            next += 12count
        end
        index = next
        index > n && break
    end
    npoints = length(points) ÷ 3
    _vtk_check_indices(indices, npoints)
    return BufferGeometry(points, length(normals) == length(points) ? normals : Float64[],
                          Float64[], indices, npoints, length(indices) ÷ 3)
end

# ---- VTK XML (.vtp) ----

struct _VTPArray
    node::Int
    type::String
    format::String
    name::Union{Nothing,String}
    components::Union{Nothing,String}
    # appended-data slice (base64 text) when the file has AppendedData
    appended::Union{Nothing,UnitRange{Int}}
end

# Base64toByteArray (VTKLoader.js:725-779): the length must be a multiple of
# four; '-' and '_' are 62 and 63, and '=' inside the text decodes as zero
# bits (it is how a separately encoded header's padding is read).
function _vtk_base64(s::String, first::Int, last::Int)
    bytes = codeunits(s)
    len = last - first + 1
    len % 4 == 0 || _vtk_error("base64 data length $len is not a multiple of 4")
    len == 0 && return UInt8[]
    ph = bytes[last - 1] == UInt8('=') ? 2 : bytes[last] == UInt8('=') ? 1 : 0
    out = Vector{UInt8}(undef, (len ÷ 4) * 3 - ph)
    function sextet(b::UInt8)
        UInt8('A') <= b <= UInt8('Z') && return Int(b - UInt8('A'))
        UInt8('a') <= b <= UInt8('z') && return Int(b - UInt8('a')) + 26
        UInt8('0') <= b <= UInt8('9') && return Int(b - UInt8('0')) + 52
        (b == UInt8('+') || b == UInt8('-')) && return 62
        (b == UInt8('/') || b == UInt8('_')) && return 63
        b == UInt8('=') && return 0
        _vtk_error("base64 data contains the byte 0x$(string(b; base=16))")
    end
    o = 1
    i = first
    full_last = ph > 0 ? last - 4 : last
    @inbounds while i + 3 <= full_last
        t = (sextet(bytes[i]) << 18) | (sextet(bytes[i + 1]) << 12) |
            (sextet(bytes[i + 2]) << 6) | sextet(bytes[i + 3])
        out[o] = UInt8((t >> 16) & 0xff)
        out[o + 1] = UInt8((t >> 8) & 0xff)
        out[o + 2] = UInt8(t & 0xff)
        o += 3
        i += 4
    end
    if ph == 2
        t = (sextet(bytes[i]) << 2) | (sextet(bytes[i + 1]) >> 4)
        out[o] = UInt8(t & 0xff)
    elseif ph == 1
        t = (sextet(bytes[i]) << 10) | (sextet(bytes[i + 1]) << 4) | (sextet(bytes[i + 2]) >> 2)
        out[o] = UInt8((t >> 8) & 0xff)
        out[o + 1] = UInt8(t & 0xff)
    end
    return out
end

function _vtk_read_uint(bytes::Vector{UInt8}, p::Int, width::Int, big::Bool)
    p + width - 1 <= length(bytes) || _vtk_error("binary data header is truncated")
    v = UInt64(0)
    @inbounds for k in 0:(width - 1)
        byte = UInt64(bytes[big ? p + k : p + width - 1 - k])
        v = (v << 8) | byte
    end
    v <= UInt64(typemax(Int)) || _vtk_error("binary data header value $v is too large")
    return Int(v)
end

_vtk_element_size(type::String) =
    type == "Float32" || type == "Int32" ? 4 :
    type == "Int64" ? 8 :
    _vtk_error("DataArray type $type is not supported; VTKLoader reads Float32, Int32 and Int64")

# Values of a binary payload (inline, appended or decompressed).
function _vtk_binary_values(raw::Vector{UInt8}, first::Int, nbytes::Int, type::String,
                            big::Bool, expected::Int)
    size = _vtk_element_size(type)
    nbytes == expected * size ||
        _vtk_error("DataArray holds $nbytes bytes where $expected $type values need $(expected * size)")
    out = Vector{Float64}(undef, expected)
    @inbounds for k in 1:expected
        p = first + (k - 1) * size
        if type == "Float32"
            u = UInt32(0)
            for t in 0:3
                u = (u << 8) | UInt32(raw[big ? p + t : p + 3 - t])
            end
            out[k] = Float64(reinterpret(Float32, u))
        elseif type == "Int32"
            u = UInt32(0)
            for t in 0:3
                u = (u << 8) | UInt32(raw[big ? p + t : p + 3 - t])
            end
            out[k] = Float64(reinterpret(Int32, u))
        else
            u = UInt64(0)
            for t in 0:7
                u = (u << 8) | UInt64(raw[big ? p + t : p + 7 - t])
            end
            v = reinterpret(Int64, u)
            # VTKLoader.js:939-951 keeps the low 32-bit word of each value.
            typemin(Int32) <= v <= typemax(Int32) ||
                _vtk_error("Int64 value $v does not fit the 32 bits VTKLoader keeps")
            out[k] = Float64(v)
        end
    end
    return out
end

# parseDataArray (VTKLoader.js:781-959) for one array with `expected` values.
function _vtk_array_values(doc::_XMLDoc, arr::_VTPArray, expected::Int, header_bytes::Int,
                           big::Bool, compressed::Bool, appended_src::Union{Nothing,String})
    expected >= 0 || _vtk_error("DataArray size is negative")
    if arr.appended !== nothing || arr.format == "binary"
        s, lo, hi = if arr.appended !== nothing
            appended_src, Base.first(arr.appended), Base.last(arr.appended)
        else
            _xml_text_span(doc, arr.node, "VTK DataArray")
        end
        # the text node is trimmed (VTKLoader.js:653, 663)
        while lo <= hi && _js_space(codeunit(s, lo)); lo += 1; end
        while hi >= lo && _js_space(codeunit(s, hi)); hi -= 1; end
        raw = _vtk_base64(s, lo, hi)
        size = _vtk_element_size(arr.type)
        if compressed
            nblocks = _vtk_read_uint(raw, 1, header_bytes, big)
            nblocks <= length(raw) ÷ header_bytes || _vtk_error("compressed block count $nblocks exceeds the data")
            usize = _vtk_read_uint(raw, 1 + header_bytes, header_bytes, big)
            psize = _vtk_read_uint(raw, 1 + 2header_bytes, header_bytes, big)
            # The decompressed size the header declares must be what the
            # array needs; this bounds every block before it is inflated.
            total = nblocks == 0 ? 0 :
                    Int128(nblocks - 1) * usize + (psize == 0 ? usize : psize)
            total == Int128(expected) * size ||
                _vtk_error("compressed DataArray declares $total bytes where $expected $(arr.type) values need $(expected * size)")
            header = (nblocks + 3) * header_bytes
            header += header % 3 > 0 ? 3 - header % 3 : 0
            offset = header
            out = UInt8[]
            sizehint!(out, expected * size)
            for b in 1:nblocks
                csize = _vtk_read_uint(raw, 1 + (3 + b - 1) * header_bytes, header_bytes, big)
                csize <= length(raw) - offset || _vtk_error("compressed block $b is truncated")
                bsize = (b == nblocks && psize != 0) ? psize : usize
                block = _fmt_zlib(view(raw, (offset + 1):(offset + csize)), bsize,
                                  "VTK compressed block")
                length(block) == bsize ||
                    _vtk_error("compressed block $b inflates to $(length(block)) bytes, not $bsize")
                # VTKLoader.js:871-877 views each block as 32-bit values
                bsize % 4 == 0 || _vtk_error("compressed block $b size is not a multiple of 4")
                append!(out, block)
                offset += csize
            end
            return _vtk_binary_values(out, 1, length(out), arr.type, big, expected)
        end
        length(raw) >= header_bytes || _vtk_error("binary DataArray is shorter than its header")
        return _vtk_binary_values(raw, header_bytes + 1, length(raw) - header_bytes,
                                  arr.type, big, expected)
    end
    arr.format == "ascii" ||
        _vtk_error("DataArray format $(repr(arr.format)) is not supported")
    _vtk_element_size(arr.type)
    s, lo, hi = _xml_text_span(doc, arr.node, "VTK DataArray")
    bytes = codeunits(s)
    out = Vector{Float64}(undef, expected)
    k = 0
    integer = arr.type != "Float32"
    p = lo
    while true
        i, j = _js_next_token(bytes, p, hi)
        i == 0 && break
        p = j + 1
        k += 1
        k <= expected || break
        # new Float32Array(strings) / new Int32Array(strings) apply Number()
        v = _js_number(s, i, j)
        isfinite(v) || _vtk_error("DataArray value $(_fmt_snippet(s, i, j)) is not a finite number")
        if integer
            (isinteger(v) && typemin(Int32) <= v <= typemax(Int32)) ||
                _vtk_error("DataArray value $(_fmt_snippet(s, i, j)) is not a 32-bit integer")
        else
            isfinite(Float32(v)) ||
                _vtk_error("DataArray value $(_fmt_snippet(s, i, j)) overflows Float32")
        end
        out[k] = v
    end
    k == expected || _vtk_error("DataArray holds $k values where $expected are needed")
    return out
end

# xmlToJson trims attribute values (VTKLoader.js:653).
function _vtk_attr(doc::_XMLDoc, node::Int, name::String)
    v = _xml_attr(doc, node, name)
    return v === nothing ? nothing : String(strip(v))
end

function _vtk_count_attr(doc::_XMLDoc, node::Int, name::String)
    raw = _xml_attr(doc, node, name)
    raw === nothing && return 0
    v = _js_parse_int(strip(raw))
    (isfinite(v) && isinteger(v) && 0 <= v <= 2.0^40) ||
        _vtk_error("Piece $name=$(repr(raw)) is not a valid count")
    return Int(v)
end

function _vtk_cells!(indices::Vector{Int}, connectivity::Vector{Float64},
                     offsets::Vector{Float64}, strip::Bool)
    prev = 0
    for (c, o) in enumerate(offsets)
        stop = Int(o)
        prev <= stop <= length(connectivity) ||
            _vtk_error("cell offsets must increase and stay within the connectivity array")
        m = stop - prev
        if m >= 3
            if strip
                for j in 0:(m - 3)
                    a = Int(connectivity[prev + j + 1])
                    b = Int(connectivity[prev + j + 2])
                    d = Int(connectivity[prev + j + 3])
                    isodd(j) ? push!(indices, a, d, b) : push!(indices, a, b, d)
                end
            else
                a = Int(connectivity[prev + 1])
                for j in 1:(m - 2)
                    push!(indices, a, Int(connectivity[prev + j + 1]),
                          Int(connectivity[prev + j + 2]))
                end
            end
        end
        prev = stop
    end
    prev == length(connectivity) ||
        _vtk_error("cell offsets do not cover the connectivity array")
    return indices
end

function _vtk_parse_xml(s::String)
    doc = _xml_parse(s, "VTK XML")
    root = doc.root
    _xml_node_name(doc, root) == "VTKFile" || _vtk_error("unsupported DATASET type")
    polydata = _xml_child_elements(doc, root, "PolyData")
    isempty(polydata) && _vtk_error("unsupported DATASET type")
    length(polydata) == 1 || _vtk_error("the file holds more than one PolyData element")
    pieces = _xml_child_elements(doc, polydata[1], "Piece")
    length(pieces) == 1 ||
        _vtk_error("PolyData must hold exactly one Piece (VTKLoader reads one)")
    piece = pieces[1]
    header_type = something(_vtk_attr(doc, root, "header_type"), "UInt32")
    header_bytes = header_type == "UInt64" ? 8 : header_type == "UInt32" ? 4 :
                   _vtk_error("header_type $header_type is not supported")
    byte_order = something(_vtk_attr(doc, root, "byte_order"), "LittleEndian")
    byte_order in ("LittleEndian", "BigEndian") ||
        _vtk_error("byte_order $byte_order is not supported")
    big = byte_order == "BigEndian"
    compressor = _xml_attr(doc, root, "compressor")
    compressed = compressor !== nothing
    compressed && strip(compressor) != "vtkZLibDataCompressor" &&
        _vtk_error("compressor $compressor is not supported; VTKLoader inflates zlib data")

    sections = ("PointData", "CellData", "Points", "Verts", "Lines", "Strips", "Polys")
    section_arrays = Dict{String,Vector{_VTPArray}}()
    section_nodes = Dict{String,Int}()
    appended_src = nothing
    appended = _xml_child_elements(doc, root, "AppendedData")
    length(appended) <= 1 || _vtk_error("the file holds more than one AppendedData element")
    appended_first = 0
    appended_last = -1
    if !isempty(appended)
        encoding = something(_vtk_attr(doc, appended[1], "encoding"), "base64")
        encoding == "base64" ||
            _vtk_error("AppendedData encoding $encoding is not supported; VTKLoader reads base64")
        appended_src, appended_first, appended_last =
            _xml_text_span(doc, appended[1], "VTK AppendedData")
        while appended_first <= appended_last && _js_space(codeunit(appended_src, appended_first))
            appended_first += 1
        end
        while appended_last >= appended_first && _js_space(codeunit(appended_src, appended_last))
            appended_last -= 1
        end
        (appended_first <= appended_last &&
         codeunit(appended_src, appended_first) == UInt8('_')) ||
            _vtk_error("AppendedData must start with '_'")
        appended_first += 1
    end
    # AppendedData slices (VTKLoader.js:973-1025): each array of the sections
    # in this order reads from its offset to the next array's offset.
    all_arrays = Tuple{String,Int}[]
    for sect in sections
        nodes = _xml_child_elements(doc, piece, sect)
        isempty(nodes) && continue
        length(nodes) == 1 || _vtk_error("Piece holds more than one $sect element")
        section_nodes[sect] = nodes[1]
        for a in _xml_child_elements(doc, nodes[1], "DataArray")
            push!(all_arrays, (sect, a))
        end
    end
    appended_offsets = Int[]
    if appended_src !== nothing
        for (_, a) in all_arrays
            raw = _xml_attr(doc, a, "offset")
            v = raw === nothing ? NaN : _js_parse_int(strip(raw))
            (isfinite(v) && isinteger(v) && v >= 0) ||
                _vtk_error("appended DataArray needs a non-negative offset")
            push!(appended_offsets, Int(v))
        end
        for k in 2:length(appended_offsets)
            appended_offsets[k] > appended_offsets[k - 1] ||
                _vtk_error("appended DataArray offsets must increase in document order")
        end
    end
    for (k, (sect, a)) in enumerate(all_arrays)
        type = something(_vtk_attr(doc, a, "type"), "")
        format = something(_vtk_attr(doc, a, "format"), "")
        slice = nothing
        if appended_src !== nothing
            lo = appended_first + appended_offsets[k]
            hi = k < length(all_arrays) ? appended_first + appended_offsets[k + 1] - 1 :
                 appended_last
            hi <= appended_last || _vtk_error("appended DataArray offset exceeds the data")
            slice = lo:hi
            format = "binary"
        end
        push!(get!(section_arrays, sect, _VTPArray[]),
              _VTPArray(a, type, format, _vtk_attr(doc, a, "Name"),
                        _vtk_attr(doc, a, "NumberOfComponents"), slice))
    end
    asrc = appended_src
    values(arr, expected) = _vtk_array_values(doc, arr, expected, header_bytes, big,
                                              compressed, asrc)
    function integer_values(arr, expected)
        v = values(arr, expected)
        all(isinteger, v) || _vtk_error("cell arrays must hold integers")
        return v
    end
    npoints = _vtk_count_attr(doc, piece, "NumberOfPoints")
    points = Float64[]
    if npoints > 0
        arrs = get(section_arrays, "Points", _VTPArray[])
        length(arrs) == 1 || _vtk_error("Points must hold one DataArray")
        components = arrs[1].components
        (components !== nothing && strip(components) == "3") ||
            _vtk_error("Points DataArray must have NumberOfComponents=\"3\"")
        points = values(arrs[1], 3npoints)
    end
    normals = Float64[]
    if npoints > 0 && haskey(section_nodes, "PointData")
        normals_name = _vtk_attr(doc, section_nodes["PointData"], "Normals")
        if normals_name !== nothing
            for arr in get(section_arrays, "PointData", _VTPArray[])
                arr.name == normals_name || continue
                components = arr.components === nothing ? NaN :
                             _js_parse_int(strip(arr.components))
                components == 3 ||
                    _vtk_error("the Normals DataArray must have NumberOfComponents=\"3\"")
                normals = values(arr, 3npoints)
            end
        end
    end
    indices = Int[]
    for (sect, count_attr, strip_cells) in (("Strips", "NumberOfStrips", true),
                                            ("Polys", "NumberOfPolys", false))
        ncells = _vtk_count_attr(doc, piece, count_attr)
        ncells > 0 || continue
        arrs = get(section_arrays, sect, _VTPArray[])
        length(arrs) >= 2 || _vtk_error("$sect must hold connectivity and offsets arrays")
        for (k, expected_name) in ((1, "connectivity"), (2, "offsets"))
            name = arrs[k].name
            (name === nothing || name == expected_name) ||
                _vtk_error("$sect DataArray $k is $(repr(name)); VTKLoader reads connectivity then offsets")
        end
        offsets = integer_values(arrs[2], ncells)
        nconn = isempty(offsets) ? 0 : Int(offsets[end])
        nconn >= 0 || _vtk_error("$sect offsets must not be negative")
        connectivity = integer_values(arrs[1], nconn)
        _vtk_cells!(indices, connectivity, offsets, strip_cells)
    end
    _vtk_check_indices(indices, npoints)
    return BufferGeometry(points, length(normals) == length(points) ? normals : Float64[],
                          Float64[], indices, npoints, length(indices) ÷ 3)
end

_fmt_bytes_string(data::AbstractVector{UInt8}) = String(copy(data))

function _vtk_contains(bytes, first::Int, last::Int, word::String)
    for i in first:(last - ncodeunits(word) + 1)
        _vtk_startswith(bytes, i, last, word) && return true
    end
    return false
end
_fmt_bytes_string(data::AbstractString) = String(data)

"""
    parse_vtk(data) -> BufferGeometry

Parse VTK polydata held in `data` (a byte vector or a string) as three.js
`VTKLoader.parse` does, choosing the reader from the start of the data as
`VTKLoader.parse` does: a first line containing `xml` selects the XML
(`.vtp`) reader, a third line containing `ASCII` the legacy ASCII reader, and
anything else the legacy binary reader.

- Legacy ASCII: `POINTS`, `POLYGONS` (fan-triangulated) and
  `TRIANGLE_STRIPS`, read one cell per line, and the `POINT_DATA`/`CELL_DATA`
  sections `COLOR_SCALARS name 3` and `NORMALS`. Colours are decoded from sRGB
  into the `:color` attribute. When there are as many colours as triangles
  the geometry is made non-indexed and each triangle takes one colour,
  decoded from sRGB a second time as `VTKLoader` does; when there are as many
  as points, they are per-vertex colours.
- Legacy binary: big-endian `float` points, int32 `POLYGONS` and
  `TRIANGLE_STRIPS`, and `POINT_DATA` normals.
- XML `PolyData`: one `Piece` with `Points`, `PointData` normals (the array
  named by the `Normals` attribute), `Strips` and `Polys`; `ascii`, inline
  base64 `binary` and base64 `AppendedData`; zlib-compressed blocks
  (`vtkZLibDataCompressor`); `UInt32`/`UInt64` headers; `Float32`, `Int32` and
  `Int64` arrays.

Normals that do not cover every point are dropped, as in `VTKLoader`. The
result has `:color` only when a colour section matched; `VTKLoader` stores
values as 32-bit floats, and ASCII values keep full precision here.

Differences from `VTKLoader`, all on input it misreads: a triangle strip of
an XML file reads its own connectivity (three.js reads the first strip's
indices for every strip); strips and polygons in one file are both kept
(three.js keeps the last section); the values of `VERTICES`, `LINES`,
`SCALARS`, `VECTORS`, `TEXTURE_COORDINATES`, `TENSORS`, `FIELD`,
`LOOKUP_TABLE` and four-component `COLOR_SCALARS` sections end the section
before them instead of being read as its data; a point cloud without cells
keeps its points (three.js returns an empty geometry); data shorter than 250
bytes, a file without a `header_type` (VTK's default `UInt32` header),
`BigEndian` XML data and a document starting with `<` but no `xml` on its
first line are read. Truncated data, counts or offsets that exceed the data,
indices outside the points, values that are not finite numbers, unsupported
datasets, array types (`Float64` among them), compressors and encodings, and
malformed XML raise an `ArgumentError`.
"""
function parse_vtk(data::Union{AbstractVector{UInt8},AbstractString})
    s = _fmt_bytes_string(data)
    bytes = codeunits(s)
    head = view(bytes, 1:min(250, length(bytes)))
    starts, stops = _vtk_line_ranges(head)
    first_byte = findfirst(b -> !_js_space(b), bytes)
    if _vtk_contains(head, starts[1], stops[1], "xml") ||
       (first_byte !== nothing && bytes[first_byte] == UInt8('<'))
        return _vtk_parse_xml(s)
    end
    length(starts) >= 3 || _vtk_error("the data has fewer than three header lines")
    if _vtk_contains(head, starts[3], stops[3], "ASCII")
        return _vtk_parse_ascii(s)
    end
    return _vtk_parse_binary(s)
end

"""
    load_vtk(path) -> BufferGeometry

Read the VTK file at `path` with [`parse_vtk`](@ref).
"""
load_vtk(path::AbstractString) = parse_vtk(read(path))
