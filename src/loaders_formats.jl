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

# An ArgumentError from a constructor or parser, with the loader's context.
function _fmt_with_context(f, context::AbstractString)
    try
        return f()
    catch err
        err isa ArgumentError && _fmt_error("$context: $(err.msg)")
        rethrow()
    end
end

# A number for an error message: integers without a fraction.
_fmt_number(x::Float64) = isfinite(x) && isinteger(x) && abs(x) < 1e15 ? string(Int(x)) : string(x)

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
# order, as DOM childNodes are (comments and processing instructions are not
# kept). Malformed UTF-8 is replaced with U+FFFD, as TextDecoder does. What
# makes DOMParser report a parsererror raises ArgumentError: malformed markup,
# characters XML forbids, undeclared entities and bad character references
# (checked while parsing, so in text that is never read as well), names that
# are not qualified names, undeclared namespace prefixes and duplicate
# expanded attribute names. Beyond DOMParser, DOCTYPE declarations (which it
# would expand) and nesting deeper than _XML_MAX_DEPTH raise too. Not checked:
# the Unicode name-character classes outside ASCII and the content of the XML
# declaration.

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
# NameStartChar and NameChar (XML 1.0 section 2.3) for ASCII bytes; every byte
# of a multi-byte character is accepted.
@inline _xml_name_start(b::UInt8) =
    b >= 0x80 || (UInt8('a') <= (b | 0x20) <= UInt8('z')) || b == UInt8('_') || b == UInt8(':')
@inline _xml_name_char(b::UInt8) =
    _xml_name_start(b) || UInt8('0') <= b <= UInt8('9') || b == UInt8('-') || b == UInt8('.')

# Byte classes as 256-entry tables, so the scanning loops test one load per byte.
_xml_byte_table(pred) = ntuple(k -> pred(UInt8(k - 1)), 256)
const _XML_NAME_CHAR = _xml_byte_table(_xml_name_char)
# Bytes that end a run of plain character data: markup, references, CR, the
# ']' of a ']]>', a control character and the first byte of U+FFFE / U+FFFF.
const _XML_TEXT_STOP = _xml_byte_table(b -> b == UInt8('<') || b == UInt8('&') || b == UInt8(']') ||
                                            b == 0xef || (b < 0x20 && b != 0x09 && b != 0x0a))
# The same for attribute values, which also stop at quotes and whitespace
# (normalised to spaces).
const _XML_ATTR_STOP = _xml_byte_table(b -> b == UInt8('"') || b == UInt8('\'') || b == UInt8('<') ||
                                            b == UInt8('&') || b == 0xef || b < 0x20)

function _xml_find(src::String, pat::String, from::Int)
    r = findnext(pat, src, from)
    r === nothing && return 0
    return first(r)
end

# TextDecoder('utf-8').decode: every maximal ill-formed subsequence becomes
# U+FFFD (WHATWG Encoding, UTF-8 decoder).
function _utf8_replace_invalid(src::String)
    bytes = codeunits(src)
    n = length(bytes)
    out = IOBuffer(sizehint=n + 16)
    i = 1
    while i <= n
        b = bytes[i]
        if b < 0x80
            write(out, b)
            i += 1
            continue
        end
        need, lo, hi = 0xc2 <= b <= 0xdf ? (1, 0x80, 0xbf) :
                       b == 0xe0 ? (2, 0xa0, 0xbf) :
                       b == 0xed ? (2, 0x80, 0x9f) :
                       0xe1 <= b <= 0xef ? (2, 0x80, 0xbf) :
                       b == 0xf0 ? (3, 0x90, 0xbf) :
                       b == 0xf4 ? (3, 0x80, 0x8f) :
                       0xf1 <= b <= 0xf3 ? (3, 0x80, 0xbf) : (0, 0x00, 0x00)
        j = i + 1
        seen = 0
        while seen < need && j <= n && lo <= bytes[j] <= hi
            lo, hi = 0x80, 0xbf
            seen += 1
            j += 1
        end
        if need > 0 && seen == need
            write(out, view(bytes, i:(j - 1)))
        else
            write(out, '�')
        end
        # A byte that broke the sequence starts the next one.
        i = need == 0 ? i + 1 : j
    end
    return String(take!(out))
end

# A character XML 1.0 allows (production Char, section 2.2).
@inline _xml_char_ok(c::UInt32) =
    c == 0x09 || c == 0x0a || c == 0x0d || (0x20 <= c <= 0xd7ff) ||
    (0xe000 <= c <= 0xfffd) || (0x10000 <= c <= 0x10ffff)

# Byte of a valid UTF-8 string that starts a character XML 1.0 forbids: a
# control character other than TAB, LF and CR, or U+FFFE / U+FFFF.
@inline function _xml_bad_char(bytes, j::Int, n::Int)
    @inbounds b = bytes[j]
    b < 0x20 && return !(b == 0x09 || b == 0x0a || b == 0x0d)
    b == 0xef || return false
    return j + 2 <= n && @inbounds(bytes[j + 1]) == 0xbf && @inbounds(bytes[j + 2]) >= 0xbe
end

function _xml_check_chars(bytes, first::Int, last::Int, what::String, context::AbstractString)
    for j in first:last
        _xml_bad_char(bytes, j, last) && _fmt_error("$context: invalid character in $what")
    end
    return nothing
end

# The reference that starts with '&' at bytes[i] (i < last): the index of its
# ';' and its character code (XML 1.0 sections 4.1 and 4.6).
function _xml_ref(src::String, i::Int, last::Int, context::AbstractString)
    bytes = codeunits(src)
    k = i + 1
    @inbounds while k <= last && bytes[k] != UInt8(';')
        k += 1
    end
    k <= last || _fmt_error("$context: unterminated character reference")
    if k > i + 1 && bytes[i + 1] == UInt8('#')
        hex = k > i + 2 && bytes[i + 2] == UInt8('x')
        d = i + (hex ? 3 : 2)
        code = UInt32(0)
        d < k || _fmt_error("$context: invalid character reference $(SubString(src, i, k))")
        for p in d:(k - 1)
            b = bytes[p]
            v = UInt8('0') <= b <= UInt8('9') ? b - UInt8('0') :
                hex && UInt8('a') <= (b | 0x20) <= UInt8('f') ? (b | 0x20) - UInt8('a') + 0x0a : 0xff
            (v == 0xff || code > 0x10ffff) &&
                _fmt_error("$context: invalid character reference $(_fmt_snippet(src, i, k))")
            code = code * (hex ? 0x10 : 0x0a) + v
        end
        _xml_char_ok(code) ||
            _fmt_error("$context: invalid character reference $(_fmt_snippet(src, i, k))")
        return k, code
    end
    len = k - i - 1
    ref = view(bytes, (i + 1):(k - 1))
    code = len == 2 && ref == codeunits("lt") ? UInt32('<') :
           len == 2 && ref == codeunits("gt") ? UInt32('>') :
           len == 3 && ref == codeunits("amp") ? UInt32('&') :
           len == 4 && ref == codeunits("quot") ? UInt32('"') :
           len == 4 && ref == codeunits("apos") ? UInt32('\'') : UInt32(0)
    code == 0 && _fmt_error("$context: undeclared entity $(_fmt_snippet(src, i, k))")
    return k, code
end

function _xml_check_refs(src::String, first::Int, last::Int, context::AbstractString)
    bytes = codeunits(src)
    i = first
    @inbounds while i <= last
        if bytes[i] == UInt8('&')
            i = _xml_ref(src, i, last, context)[1]
        end
        i += 1
    end
    return nothing
end

# A name at bytes[j]: (index after it, number of colons, index of the first).
@inline function _xml_scan_name(bytes, j::Int, n::Int)
    (j <= n && _xml_name_start(@inbounds bytes[j])) || return (j, 0, 0)
    colons = 0
    colon = 0
    @inbounds while j <= n
        b = bytes[j]
        _XML_NAME_CHAR[b + 1] || break
        if b == UInt8(':')
            colons += 1
            colon == 0 && (colon = j)
        end
        j += 1
    end
    return (j, colons, colon)
end

# Namespaces in XML 1.0 (section 3): a QName has at most one colon, with a
# prefix and a local part on either side.
@inline _xml_qname_ok(first::Int, last::Int, colons::Int, colon::Int) =
    colons == 0 || (colons == 1 && first < colon < last)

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

# Namespace prefixes declared on the open elements (Namespaces in XML 1.0):
# interned prefix, the element depth that declares it and the attribute slot
# holding its URI.
struct _XMLScope
    prefix::Vector{Int}
    depth::Vector{Int}
    slot::Vector{Int}
end

function _xml_prefix_slot(scope::_XMLScope, prefix::Int)
    for t in length(scope.prefix):-1:1
        scope.prefix[t] == prefix && return scope.slot[t]
    end
    return 0
end

function _xml_close_scope!(scope::_XMLScope, depth::Int)
    while !isempty(scope.depth) && scope.depth[end] > depth
        pop!(scope.prefix)
        pop!(scope.depth)
        pop!(scope.slot)
    end
    return nothing
end

_xml_attr_value(doc::_XMLDoc, t::Int) =
    doc.attr_entity[t] ? _xml_decode(doc, doc.attr_vfirst[t], doc.attr_vlast[t], true, "XML attribute") :
                         _xml_sub(doc.src, doc.attr_vfirst[t], doc.attr_vlast[t])

# The namespace constraints of a start tag whose attributes were just read:
# declarations go in scope, every prefix used must be declared and no two
# attributes may share a namespace and local name.
function _xml_check_namespaces!(doc::_XMLDoc, scope::_XMLScope, node::Int, depth::Int,
                                qname::SubString{String}, context::AbstractString)
    src = doc.src
    first_slot = doc.attr_first[node]
    last_slot = first_slot + doc.attr_count[node] - 1
    for t in first_slot:last_slot
        a = doc.names[doc.attr_name[t]]
        startswith(a, "xmlns:") || continue
        prefix = SubString(a, 7)
        doc.attr_vfirst[t] > doc.attr_vlast[t] &&
            _fmt_error("$context: namespace prefix $prefix is declared with an empty URI")
        (prefix == "xmlns" || (prefix == "xml") !=
         (_xml_attr_value(doc, t) == "http://www.w3.org/XML/1998/namespace")) &&
            _fmt_error("$context: namespace prefix $prefix cannot be declared that way")
        push!(scope.prefix, _xml_intern!(doc, prefix))
        push!(scope.depth, depth)
        push!(scope.slot, t)
    end
    declared(p) = p == "xml" || _xml_prefix_slot(scope, _xml_id(doc, p)) != 0
    colon = findfirst(==(':'), qname)
    colon === nothing || declared(SubString(qname, 1, prevind(qname, colon))) ||
        _fmt_error("$context: namespace prefix of <$qname> is not declared")
    for t in first_slot:last_slot
        a = doc.names[doc.attr_name[t]]
        c = findfirst(==(':'), a)
        c === nothing && continue
        p = SubString(a, 1, prevind(a, c))
        p == "xmlns" && continue
        declared(p) || _fmt_error("$context: namespace prefix of attribute $a is not declared")
        uri = p == "xml" ? "xml" : _xml_attr_value(doc, _xml_prefix_slot(scope, _xml_id(doc, p)))
        for u in (t + 1):last_slot
            b = doc.names[doc.attr_name[u]]
            cb = findfirst(==(':'), b)
            (cb === nothing || SubString(b, cb + 1) != SubString(a, c + 1)) && continue
            pb = SubString(b, 1, prevind(b, cb))
            (pb == "xmlns" || !declared(pb)) && continue
            ub = pb == "xml" ? "xml" : _xml_attr_value(doc, _xml_prefix_slot(scope, _xml_id(doc, pb)))
            ub == uri && _fmt_error("$context: attributes $a and $b of <$qname> have the same namespace and name")
        end
    end
    return nothing
end

# Reserve the node and attribute arrays for the counts the markup suggests, so
# that a large document (a 3MF mesh of one element per vertex) fills them
# without the repeated copying of amortised growth. A scan of tags: a node per
# `<` that does not start an end tag, a text node per tag-closing `>` that text
# follows, an attribute per `=` inside a tag outside quotes; comments and CDATA
# sections are skipped (a CDATA section is one text node). Markup characters in
# text or attribute values therefore count nothing. The counts are estimates
# (malformed markup can mislead them); a wrong one only changes how often push!
# grows an array, never the parse.
function _xml_reserve!(doc::_XMLDoc, bytes::AbstractVector{UInt8})
    n = length(bytes)
    nodes = 1
    attrs = 0
    in_tag = false
    quote_byte = 0x00
    i = 1
    @inbounds while i <= n
        b = bytes[i]
        if in_tag
            if quote_byte != 0x00
                b == quote_byte && (quote_byte = 0x00)
            elseif b == UInt8('"') || b == UInt8('\'')
                quote_byte = b
            elseif b == UInt8('=')
                attrs += 1
            elseif b == UInt8('>')
                in_tag = false
                nodes += (i < n && bytes[i + 1] != UInt8('<'))
            end
        elseif b == UInt8('<')
            if _xml_reserve_at(bytes, i, "<!--")
                i = _xml_reserve_skip(bytes, i + 4, "-->")
                continue
            elseif _xml_reserve_at(bytes, i, "<![CDATA[")
                nodes += 1
                i = _xml_reserve_skip(bytes, i + 9, "]]>")
                continue
            end
            in_tag = true
            nodes += (i == n || bytes[i + 1] != UInt8('/'))
        end
        i += 1
    end
    # Bound the reservation by the input: real documents have well over 8
    # bytes per node and per attribute (a 3MF vertex line is about 40 bytes
    # for 2 nodes and 3 attributes), while markup the parser rejects at once
    # (`<a ====...`, `<><><>...`) would otherwise reserve 30 to 50 times its
    # size. A capped count only lets push! grow the arrays as before.
    nodes = min(nodes, n ÷ 8 + 1)
    attrs = min(attrs, n ÷ 8)
    for v in (doc.kind, doc.name, doc.lname, doc.parent, doc.first_child, doc.last_child,
              doc.next_sibling, doc.attr_first, doc.attr_count, doc.tfirst, doc.tlast, doc.tentity)
        sizehint!(v, nodes)
    end
    for v in (doc.attr_name, doc.attr_vfirst, doc.attr_vlast, doc.attr_entity)
        sizehint!(v, attrs)
    end
    return doc
end

# Whether the ASCII string `s` occurs in `bytes` at index `i`.
@inline function _xml_reserve_at(bytes::AbstractVector{UInt8}, i::Int, s::String)
    i + ncodeunits(s) - 1 <= length(bytes) || return false
    @inbounds for k in 1:ncodeunits(s)
        bytes[i + k - 1] == codeunit(s, k) || return false
    end
    return true
end

# The index after the first `close` at or after `i`, or past the end.
function _xml_reserve_skip(bytes::AbstractVector{UInt8}, i::Int, close::String)
    n = length(bytes)
    while i <= n
        _xml_reserve_at(bytes, i, close) && return i + ncodeunits(close)
        i += 1
    end
    return n + 1
end

function _xml_parse(text::AbstractString, context::AbstractString)
    src = String(text)
    # TextDecoder (and the decoding a browser applies to a fetched document)
    # replaces malformed UTF-8 instead of failing.
    isvalid(src) || (src = _utf8_replace_invalid(src))
    bytes = codeunits(src)
    n = length(bytes)
    doc = _XMLDoc(src, UInt8[], Int[], Int[], Int[], Int[], Int[], Int[], Int[], Int[],
                  Int[], Int[], Bool[], Int[], Int[], Int[], Bool[], String[],
                  Dict{String,Int}(), 0, Dict{Tuple{Int,Int},String}())
    _xml_reserve!(doc, bytes)
    i = 1
    # UTF-8 byte order mark
    n >= 3 && bytes[1] == 0xef && bytes[2] == 0xbb && bytes[3] == 0xbf && (i = 4)
    start = i
    stack = Int[]
    scope = _XMLScope(Int[], Int[], Int[])
    @inbounds while i <= n
        b = bytes[i]
        if b != UInt8('<')
            j = i
            entity = false
            while j <= n
                bj = bytes[j]
                if !_XML_TEXT_STOP[bj + 1]
                    j += 1
                    continue
                end
                bj == UInt8('<') && break
                if bj == UInt8('&') || bj == 0x0d
                    entity = true
                elseif bj == UInt8(']')
                    j + 2 <= n && bytes[j + 1] == UInt8(']') && bytes[j + 2] == UInt8('>') &&
                        _fmt_error("$context: ']]>' in character data")
                elseif _xml_bad_char(bytes, j, n)
                    _fmt_error("$context: invalid character in character data")
                end
                j += 1
            end
            if isempty(stack)
                for k in i:(j - 1)
                    _xml_space(bytes[k]) ||
                        _fmt_error("$context: character data outside the root element")
                end
            else
                entity && _xml_check_refs(src, i, j - 1, context)
                _xml_text_node!(doc, _XML_TEXT, stack[end], i, j - 1, entity)
            end
            i = j
            continue
        end
        i + 1 <= n || _fmt_error("$context: unterminated markup at the end of the document")
        c = bytes[i + 1]
        if c == UInt8('?')
            t, _, _ = _xml_scan_name(bytes, i + 2, n)
            t > i + 2 || _fmt_error("$context: processing instruction without a target")
            k = _xml_find(src, "?>", t)
            k == 0 && _fmt_error("$context: unterminated processing instruction")
            if t - (i + 2) == 3 && view(bytes, (i + 2):(t - 1)) == codeunits("xml")
                i == start || _fmt_error("$context: the XML declaration is not at the start of the document")
            end
            (t == k || _xml_space(bytes[t])) ||
                _fmt_error("$context: malformed processing instruction")
            _xml_check_chars(bytes, t, k - 1, "a processing instruction", context)
            i = k + 2
        elseif c == UInt8('!')
            if i + 3 <= n && bytes[i + 2] == UInt8('-') && bytes[i + 3] == UInt8('-')
                k = _xml_find(src, "--", i + 4)
                k == 0 && _fmt_error("$context: unterminated comment")
                (k + 2 <= n && bytes[k + 2] == UInt8('>')) ||
                    _fmt_error("$context: '--' inside a comment")
                _xml_check_chars(bytes, i + 4, k - 1, "a comment", context)
                i = k + 3
            elseif i + 8 <= n && view(bytes, (i + 2):(i + 8)) == codeunits("[CDATA[")
                isempty(stack) && _fmt_error("$context: CDATA section outside the root element")
                k = _xml_find(src, "]]>", i + 9)
                k == 0 && _fmt_error("$context: unterminated CDATA section")
                _xml_check_chars(bytes, i + 9, k - 1, "a CDATA section", context)
                # Only a CR needs normalising; CDATA holds no references.
                _xml_text_node!(doc, _XML_CDATA, stack[end], i + 9, k - 1,
                                0x0d in view(bytes, (i + 9):(k - 1)))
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
            j, _, _ = _xml_scan_name(bytes, i + 2, n)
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
            _xml_close_scope!(scope, length(stack))
            i = j + 1
        else
            j, colons, colon = _xml_scan_name(bytes, i + 1, n)
            j > i + 1 || _fmt_error("$context: start tag without a name")
            qname = SubString(src, i + 1, prevind(src, j))
            _xml_qname_ok(i + 1, j - 1, colons, colon) ||
                _fmt_error("$context: element name <$qname> is not a qualified name")
            (doc.root != 0 && isempty(stack)) &&
                _fmt_error("$context: more than one root element")
            length(stack) < _XML_MAX_DEPTH ||
                _fmt_error("$context: elements are nested deeper than $_XML_MAX_DEPTH levels")
            parent = isempty(stack) ? 0 : stack[end]
            node = _xml_new_node!(doc, _XML_ELEMENT, parent)
            doc.name[node] = _xml_intern!(doc, qname)
            doc.lname[node] = colon == 0 ? doc.name[node] :
                              _xml_intern!(doc, SubString(src, colon + 1, prevind(src, j)))
            doc.root == 0 && (doc.root = node)
            closed = false
            prefixed = colon != 0
            while true
                separated = j <= n && _xml_space(bytes[j])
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
                separated || _fmt_error("$context: attributes of <$qname> are not separated by whitespace")
                a = j
                j, acolons, acolon = _xml_scan_name(bytes, j, n)
                j > a || _fmt_error("$context: malformed attribute in <$qname>")
                aname = SubString(src, a, prevind(src, j))
                _xml_qname_ok(a, j - 1, acolons, acolon) ||
                    _fmt_error("$context: attribute name $aname is not a qualified name")
                prefixed |= acolon != 0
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
                while k <= n
                    bk = bytes[k]
                    if !_XML_ATTR_STOP[bk + 1]
                        k += 1
                        continue
                    end
                    bk == q && break
                    bk == UInt8('<') &&
                        _fmt_error("$context: '<' in the value of attribute $aname")
                    if bk == UInt8('&') || bk == 0x09 || bk == 0x0a || bk == 0x0d
                        entity = true
                    elseif _xml_bad_char(bytes, k, n)
                        _fmt_error("$context: invalid character in the value of attribute $aname")
                    end
                    k += 1
                end
                k <= n || _fmt_error("$context: unterminated value of attribute $aname")
                entity && _xml_check_refs(src, v, k - 1, context)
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
            depth = length(stack) + 1
            prefixed && _xml_check_namespaces!(doc, scope, node, depth, qname, context)
            if closed
                _xml_close_scope!(scope, depth - 1)
            else
                push!(stack, node)
            end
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
# spaces (3.3.3). `refs` is false for a CDATA section.
function _xml_decode(doc::_XMLDoc, first::Int, last::Int, attribute::Bool,
                     context::AbstractString; refs::Bool=true)
    bytes = codeunits(doc.src)
    out = IOBuffer(sizehint=max(last - first + 1, 0))
    i = first
    @inbounds while i <= last
        b = bytes[i]
        if refs && b == UInt8('&')
            k, code = _xml_ref(doc.src, i, last, context)
            write(out, Char(code))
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
    return _xml_attr_value(doc, t)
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
    # In place: `found` is this call's own vector (one Int per 3MF vertex).
    return filter!(c -> _xml_has_ancestor(doc, c, aid), found)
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
            return _xml_decode(doc, doc.tfirst[node], doc.tlast[node], false, context;
                               refs=kind != _XML_CDATA)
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

# Byte length of the JavaScript WhiteSpace or LineTerminator character that
# starts at bytes[i] (UTF-8), or 0: the class `\s` of split(/\s+/) and the
# characters String.prototype.trim, parseFloat and Number skip (ECMA-262
# WhiteSpace: TAB, VT, FF, SP, U+00A0, U+FEFF and category Zs; LineTerminator:
# LF, CR, U+2028, U+2029).
@inline function _js_space_len(bytes, i::Int, last::Int)
    @inbounds b = bytes[i]
    _js_space(b) && return 1
    b < 0xc2 && return 0
    if b == 0xc2
        return (i + 1 <= last && @inbounds(bytes[i + 1]) == 0xa0) ? 2 : 0    # U+00A0
    end
    i + 2 <= last || return 0
    @inbounds b1 = bytes[i + 1]
    @inbounds b2 = bytes[i + 2]
    if b == 0xe1
        return (b1 == 0x9a && b2 == 0x80) ? 3 : 0                             # U+1680
    elseif b == 0xe2
        # U+2000-U+200A, U+2028, U+2029, U+202F
        b1 == 0x80 && ((0x80 <= b2 <= 0x8a) || b2 == 0xa8 || b2 == 0xa9 || b2 == 0xaf) &&
            return 3
        return (b1 == 0x81 && b2 == 0x9f) ? 3 : 0                             # U+205F
    elseif b == 0xe3
        return (b1 == 0x80 && b2 == 0x80) ? 3 : 0                             # U+3000
    elseif b == 0xef
        return (b1 == 0xbb && b2 == 0xbf) ? 3 : 0                             # U+FEFF
    end
    return 0
end

# Byte length of the JavaScript whitespace character that ends at bytes[last]
# (and starts at or after `first`), or 0.
@inline function _js_space_len_before(bytes, first::Int, last::Int)
    @inbounds b = bytes[last]
    _js_space(b) && return 1
    b >= 0x80 || return 0
    last - 1 >= first && _js_space_len(bytes, last - 1, last) == 2 && return 2
    last - 2 >= first && _js_space_len(bytes, last - 2, last) == 3 && return 3
    return 0
end

# String.prototype.trim on bytes[first:last]: the trimmed (first, last).
@inline function _js_trim_range(bytes, first::Int, last::Int)
    while first <= last
        k = _js_space_len(bytes, first, last)
        k == 0 && break
        first += k
    end
    while last >= first
        k = _js_space_len_before(bytes, first, last)
        k == 0 && break
        last -= k
    end
    return first, last
end

_js_trim(s::AbstractString) =
    (t = String(s); (f, l) = _js_trim_range(codeunits(t), 1, ncodeunits(t)); _xml_sub(t, f, l))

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
    i, _ = _js_trim_range(bytes, first, last)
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
    i, _ = _js_trim_range(bytes, first, last)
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
    while i <= last
        k = _js_space_len(bytes, i, last)
        k == 0 && break
        i += k
    end
    i <= last || return (0, -1)
    j = i
    while j <= last && _js_space_len(bytes, j, last) == 0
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

# String.prototype.trim.
_vtk_trim(bytes, first::Int, last::Int) = _js_trim_range(bytes, first, last)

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
    (i <= last && _js_space_len(bytes, i, last) > 0) || return (-1, 0, -1)
    count = 0.0
    for k in first:(i - 1)
        count = count * 10 + (bytes[k] - UInt8('0'))
    end
    while i <= last && (k = _js_space_len(bytes, i, last)) > 0
        i += k
    end
    j = i
    while j <= last
        if _js_digit(bytes[j])
            j += 1
        elseif (k = _js_space_len(bytes, j, last)) > 0
            j += k
        else
            break
        end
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
        lo, hi = _js_trim_range(codeunits(s), lo, hi)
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
            # The header's sizes are not trusted for the reservation: a
            # deflate stream inflates at most 1032-fold.
            sizehint!(out, min(expected * size, 1032 * length(raw)))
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
    # Each value takes at least one byte and a separator, so a declared count
    # past that is rejected before anything is allocated for it.
    expected <= (hi - lo + 2) ÷ 2 ||
        _vtk_error("DataArray text of $(max(hi - lo + 1, 0)) bytes cannot hold the $expected values needed")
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
    return v === nothing ? nothing : _js_trim(v)
end

function _vtk_count_attr(doc::_XMLDoc, node::Int, name::String)
    raw = _xml_attr(doc, node, name)
    raw === nothing && return 0
    v = _js_parse_int(raw)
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
    compressed && _js_trim(compressor) != "vtkZLibDataCompressor" &&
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
        appended_first, appended_last =
            _js_trim_range(codeunits(appended_src), appended_first, appended_last)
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
            v = raw === nothing ? NaN : _js_parse_int(raw)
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
        (components !== nothing && _js_trim(components) == "3") ||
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
                             _js_parse_int(arr.components)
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

# ================================= 3MF =================================
# three.js r186 examples/jsm/loaders/3MFLoader.js on a zip reader that follows
# fflate unzipSync (examples/jsm/libs/fflate.module.js:2632-2675).

const _TMF_CONTEXT = "3MF"
# Bytes inflated from the archive in total: entries are inflated only when
# read and each is bounded by its declared size, so a zip bomb fails here.
const _TMF_MAX_INFLATED = 1 << 30
# Objects created while building (meshes, groups and clones), and the depth of
# nested components: an object made of two copies of the previous one doubles
# the scene at every level.
const _TMF_MAX_NODES = 250_000
const _TMF_MAX_DEPTH = 256
# A triangle property that is absent, or present but not an index.
const _TMF_ABSENT = -1
const _TMF_INVALID = -2

@noinline _tmf_error(msg::AbstractString) = _fmt_error("$_TMF_CONTEXT: $msg")

struct _ZipEntry
    method::Int
    flags::Int
    csize::Int
    usize::Int
    header::Int     # 0-based offset of the local file header
end

struct _ZipArchive
    bytes::Vector{UInt8}
    names::Vector{String}               # first-insertion order (JS object keys)
    entries::Dict{String,_ZipEntry}     # a repeated name keeps its last entry
end

function _zip_need(bytes, offset::Int, n::Int)
    (offset >= 0 && n >= 0 && offset <= length(bytes) - n) ||
        _tmf_error("the zip archive is truncated")
    return nothing
end
_zip_u16(b, o::Int) = (_zip_need(b, o, 2); Int(b[o + 1]) | Int(b[o + 2]) << 8)
_zip_u32(b, o::Int) = (_zip_need(b, o, 4); _zip_u16(b, o) | _zip_u16(b, o + 2) << 16)
function _zip_u64(b, o::Int)
    lo = _zip_u32(b, o)
    hi = _zip_u32(b, o + 4)
    hi < (1 << 31) || _tmf_error("a zip64 size or offset is out of range")
    return lo | hi << 32
end

# fflate strFromU8: UTF-8 when general-purpose flag bit 11 is set, Latin-1
# otherwise; TextDecoder replaces malformed UTF-8.
function _zip_name(bytes, first::Int, n::Int, utf8::Bool)
    raw = view(bytes, (first + 1):(first + n))
    utf8 || return String(Char.(raw))
    s = String(copy(raw))
    isvalid(s) && return s
    return String(map(c -> isvalid(c) ? c : '�', collect(s)))
end

function _zip_archive(data::AbstractVector{UInt8})
    bytes = Vector{UInt8}(data)
    n = length(bytes)
    n >= 22 || _tmf_error("the data is not a zip archive")
    # Backwards search for the end of central directory record.
    e = n - 22
    lo = max(0, n - 65559)
    while _zip_u32(bytes, e) != 0x06054b50
        e == lo && _tmf_error("the data is not a zip archive (no end of central directory)")
        e -= 1
    end
    count = _zip_u16(bytes, e + 8)
    offset = _zip_u32(bytes, e + 16)
    zip64 = offset == 0xffffffff || count == 65535
    if zip64
        locator = e >= 12 ? _zip_u32(bytes, e - 12) : -1
        zip64 = locator >= 0 && locator <= n - 56 && _zip_u32(bytes, locator) == 0x06064b50
        if zip64
            count = _zip_u32(bytes, locator + 32)
            offset = _zip_u32(bytes, locator + 48)
        end
    end
    names = String[]
    entries = Dict{String,_ZipEntry}()
    for _ in 1:count
        _zip_need(bytes, offset, 46)
        flags = _zip_u16(bytes, offset + 8)
        method = _zip_u16(bytes, offset + 10)
        csize = _zip_u32(bytes, offset + 20)
        usize = _zip_u32(bytes, offset + 24)
        name_len = _zip_u16(bytes, offset + 28)
        extra_len = _zip_u16(bytes, offset + 30)
        comment_len = _zip_u16(bytes, offset + 32)
        header = _zip_u32(bytes, offset + 42)
        _zip_need(bytes, offset + 46, name_len)
        name = _zip_name(bytes, offset + 46, name_len, (flags & 0x0800) != 0)
        extra = offset + 46 + name_len
        if zip64 && csize == 0xffffffff
            # fflate z64e: the zip64 extended information field (id 1).
            b = extra
            stop = extra + extra_len
            while true
                b + 4 <= stop || _tmf_error("a zip64 entry has no zip64 extra field")
                _zip_u16(bytes, b) == 1 && break
                b += 4 + _zip_u16(bytes, b + 2)
            end
            b + 28 <= stop || _tmf_error("the zip64 extra field is truncated")
            usize = _zip_u64(bytes, b + 4)
            csize = _zip_u64(bytes, b + 12)
            header = _zip_u64(bytes, b + 20)
        end
        (method == 0 || method == 8) ||
            _tmf_error("zip entry $name uses unsupported compression method $method")
        (flags & 0x0001) == 0 || _tmf_error("zip entry $name is encrypted")
        haskey(entries, name) || push!(names, name)
        entries[name] = _ZipEntry(method, flags, csize, usize, header)
        offset = extra + extra_len + comment_len
    end
    return _ZipArchive(bytes, names, entries)
end

# The zip reader reports errors in the 3MF context; another loader reading an
# archive gives them its own.
function _zip_relabel(f, context::AbstractString)
    try
        return f()
    catch err
        err isa ArgumentError && startswith(err.msg, "$_TMF_CONTEXT: ") &&
            _fmt_error("$context: " * err.msg[(ncodeunits(_TMF_CONTEXT) + 3):end])
        rethrow()
    end
end

# The bytes of one entry; `budget` is what may still be inflated.
function _zip_read(zip::_ZipArchive, name::String, budget::Base.RefValue{Int})
    entry = zip.entries[name]
    bytes = zip.bytes
    h = entry.header
    _zip_need(bytes, h, 30)
    start = h + 30 + _zip_u16(bytes, h + 26) + _zip_u16(bytes, h + 28)
    _zip_need(bytes, start, entry.csize)
    raw = view(bytes, (start + 1):(start + entry.csize))
    entry.method == 0 && return Vector{UInt8}(raw)
    entry.usize <= budget[] ||
        _tmf_error("zip entry $name inflates to $(entry.usize) bytes, more than the " *
                   "$(_TMF_MAX_INFLATED)-byte limit for an archive")
    out = _fmt_inflate(raw, entry.usize, "3MF: zip entry $name")
    length(out) == entry.usize ||
        _tmf_error("zip entry $name inflates to $(length(out)) bytes, not the declared $(entry.usize)")
    budget[] -= entry.usize
    return out
end

# ---- file-name patterns of 3MFLoader.js:170-194 ----

@inline _js_line_terminator(c::Char) = c == '\n' || c == '\r' || c == ' ' || c == ' '
# A character that `.` matches: one UTF-16 code unit that ends no line.
@inline _js_dot(c::Char) = !_js_line_terminator(c) && UInt32(c) <= 0xffff

# /\_rels\/.rels$/
function _tmf_is_rels(name::String)
    cs = collect(name)
    n = length(cs)
    n >= 11 || return false
    return String(cs[(n - 10):(n - 5)]) == "_rels/" && _js_dot(cs[n - 4]) &&
           String(cs[(n - 3):n]) == "rels"
end

# /3D\/_rels\/.*\.model\.rels$/
function _tmf_is_model_rels(name::String)
    cs = collect(name)
    n = length(cs)
    tail = n - 10                       # first character of ".model.rels"
    tail >= 10 && String(cs[tail:n]) == ".model.rels" || return false
    clean = tail                        # cs[clean:tail-1] has no line terminator
    while clean > 1 && !_js_line_terminator(cs[clean - 1])
        clean -= 1
    end
    for s in 1:(tail - 9)
        String(cs[s:(s + 8)]) == "3D/_rels/" && s + 9 >= clean && return true
    end
    return false
end

# /^3D\/[^\/]*\.model$/
function _tmf_is_root_model(name::String)
    startswith(name, "3D/") && endswith(name, ".model") && ncodeunits(name) >= 9 || return false
    return !occursin('/', SubString(name, 4, prevind(name, ncodeunits(name) - 5)))
end

# /^3D\/.*\/.*\.model$/
function _tmf_is_sub_model(name::String)
    startswith(name, "3D/") && endswith(name, ".model") && ncodeunits(name) >= 10 || return false
    middle = SubString(name, 4, prevind(name, ncodeunits(name) - 5))
    return occursin('/', middle) && !any(_js_line_terminator, middle)
end

# /^3D\/Textures?\/.*/
_tmf_is_texture(name::String) = startswith(name, "3D/Texture/") || startswith(name, "3D/Textures/")

# ---- model data (3MFLoader.js:278-987) ----

# parseBeamLatticeNode (3MFLoader.js:628-695), radii resolved as
# buildLatticeMesh reads them: r1 defaults to the lattice radius, r2 to r1, a
# ball's r to the lattice ballradius (NaN when absent).
struct _TMFLattice
    min_length::Float64
    open_ended::Bool                # cap is not "butt": open cylinders and sphere caps
    ball_all::Bool                  # ballmode "all": a ball at every beam end
    ball_radius::Float64
    beams::Vector{Int}              # 0-based v1 v2 per beam
    beam_radii::Vector{Float64}     # r1 r2 per beam
    balls::Vector{Int}              # 0-based vindex per ball
    ball_radii::Vector{Float64}
end

mutable struct _TMFMesh
    vertices::Vector{Float64}
    triangles::Vector{Int}          # 0-based v1 v2 v3
    props::Vector{Int}              # p1 p2 p3 per triangle, or _TMF_ABSENT / _TMF_INVALID
    pids::Vector{Int}               # per triangle: index into pid_names, 0 when absent
    pid_names::Vector{String}
    lattice::Union{Nothing,_TMFLattice}
end

mutable struct _TMFObject
    id::String
    pid::Union{Nothing,String}
    pindex::Union{Nothing,String}
    name::String
    mesh::Union{Nothing,_TMFMesh}
    components::Union{Nothing,Vector{Tuple{String,Union{Nothing,Mat4{Float64}}}}}
    group::Union{Nothing,Group}     # getBuild cache
    size::Int                       # objects in `group`, itself included
    depth::Int                      # levels in `group`, itself included
    building::Bool
end

mutable struct _TMFBase
    name::String
    displaycolor::Union{Nothing,String}
    displaypropertiesid::Union{Nothing,String}
    index::Int
    material::Any                   # getBuild cache
end

struct _TMFTexture2D
    path::Union{Nothing,String}
    tilestyleu::Union{Nothing,String}
    tilestylev::Union{Nothing,String}
    filter::Union{Nothing,String}
end

mutable struct _TMFTextureGroup
    texid::Union{Nothing,String}
    uvs::Vector{Float64}
    built::Bool
    texture::Any                    # getBuild cache (nothing: no texture2d)
end

struct _TMFModel
    basematerials::Dict{String,Vector{_TMFBase}}
    texture2d::Dict{String,_TMFTexture2D}
    colorgroup::Dict{String,Vector{Float64}}
    pbmetallic::Dict{String,Vector{Tuple{Float64,Float64}}}   # (metallicness, roughness)
    texture2dgroup::Dict{String,_TMFTextureGroup}
    objects::Dict{String,_TMFObject}
    object_order::Vector{String}
    build::Union{Nothing,Vector{Tuple{String,Union{Nothing,Mat4{Float64}}}}}
end

# Dictionary keys of the `{ [id]: data }` maps: getAttribute's null becomes "null".
_tmf_key(value::Union{Nothing,String}) = value === nothing ? "null" : value
_tmf_truthy(value::Union{Nothing,String}) = value !== nothing && !isempty(value)

# A querySelector on the document: the root element itself or a descendant.
function _tmf_select_document(doc::_XMLDoc, name::String)
    id = _xml_id(doc, name)
    id != 0 && doc.lname[doc.root] == id && return doc.root
    return _xml_select_first(doc, doc.root, name)
end
function _tmf_select_document_all(doc::_XMLDoc, name::String)
    id = _xml_id(doc, name)
    found = _xml_descendants(doc, doc.root, name; local_name=true)
    id != 0 && doc.lname[doc.root] == id && pushfirst!(found, doc.root)
    return found
end

# The namespace URI of an element (Node.namespaceURI), or nothing.
function _xml_namespace(doc::_XMLDoc, node::Int)
    qname = doc.names[doc.name[node]]
    colon = findfirst(':', qname)
    decl = colon === nothing ? "xmlns" : "xmlns:" * qname[1:(colon - 1)]
    p = node
    while p != 0
        value = _xml_attr(doc, p, decl)
        value === nothing || return isempty(value) ? nothing : value
        p = doc.parent[p]
    end
    return nothing
end

# parseFloat / parseInt of an attribute read in place (NaN when absent).
function _tmf_attr_float(doc::_XMLDoc, node::Int, aid::Int)
    aid == 0 && return NaN
    r = _xml_attr_range(doc, node, aid)
    r === nothing && return _js_parse_float(_xml_attr(doc, node, doc.names[aid]))
    return r[1] == 0 ? NaN : _js_parse_float(doc.src, r[1], r[2])
end
function _tmf_attr_int(doc::_XMLDoc, node::Int, aid::Int)
    aid == 0 && return NaN
    r = _xml_attr_range(doc, node, aid)
    r === nothing && return _js_parse_int(_xml_attr(doc, node, doc.names[aid]))
    return r[1] == 0 ? NaN : _js_parse_int(doc.src, r[1], r[2])
end
# `if ( attribute )`: present and not empty.
function _tmf_attr_truthy(doc::_XMLDoc, node::Int, aid::Int)
    aid == 0 && return false
    r = _xml_attr_range(doc, node, aid)
    r === nothing && return !isempty(_xml_attr(doc, node, doc.names[aid]))
    return r[1] != 0 && r[2] >= r[1]
end

@inline _tmf_index(value::Float64) =
    isfinite(value) && value >= 0 && value <= 2.0^53 ? Int(value) : _TMF_INVALID

# The pid of a triangle as an index into `names` (interned without allocating
# for a name seen before).
function _tmf_intern_pid!(names::Vector{String}, doc::_XMLDoc, node::Int, aid::Int)
    r = _xml_attr_range(doc, node, aid)
    if r === nothing
        value = _xml_attr(doc, node, doc.names[aid])
        k = findfirst(==(value), names)
        k === nothing || return k
        push!(names, value)
        return length(names)
    end
    bytes = codeunits(doc.src)
    n = r[2] - r[1] + 1
    @inbounds for k in eachindex(names)
        name = codeunits(names[k])
        length(name) == n || continue
        same = true
        for t in 1:n
            if name[t] != bytes[r[1] + t - 1]
                same = false
                break
            end
        end
        same && return k
    end
    push!(names, _xml_sub(doc.src, r[1], r[2]))
    return length(names)
end

const _TMF_NS_BEAM_LATTICE = "http://schemas.microsoft.com/3dmanufacturing/beamlattice/2017/02"
const _TMF_NS_BEAM_BALLS = "http://schemas.microsoft.com/3dmanufacturing/beamlattice/balls/2020/07"
# Vertices one beam lattice may build (a beam is 18 to 52 vertices, a sphere
# 63; about 100 bytes each with the indices), so a file of short beam elements
# cannot ask for unbounded memory.
const _TMF_MAX_LATTICE_VERTICES = 1 << 23

# Element.getElementsByTagNameNS(ns, name): descendants of `node` with local
# name `name` in namespace `ns`. The namespace is resolved once per parent and
# qualified name unless an element declares namespaces itself, so siblings do
# not each walk their ancestors.
function _xml_descendants_ns(doc::_XMLDoc, node::Int, ns::String, name::String)
    out = Int[]
    cache = Dict{Tuple{Int,Int},Bool}()
    for c in _xml_descendants(doc, node, name; local_name=true)
        declares = false
        first = doc.attr_first[c]
        for t in first:(first + doc.attr_count[c] - 1)
            if startswith(doc.names[doc.attr_name[t]], "xmlns")
                declares = true
                break
            end
        end
        if declares
            in_ns = _xml_namespace(doc, c) == ns
        else
            key = (doc.parent[c], doc.name[c])
            known = get(cache, key, nothing)
            if known === nothing
                known = _xml_namespace(doc, c) == ns
                cache[key] = known
            end
            in_ns = known
        end
        in_ns && push!(out, c)
    end
    return out
end

# Element.getAttributeNS(ns, name): the value of the prefixed attribute with
# local name `name` whose prefix is bound to `ns`, or nothing.
function _xml_attr_ns(doc::_XMLDoc, node::Int, ns::String, name::String)
    first = doc.attr_first[node]
    for t in first:(first + doc.attr_count[node] - 1)
        q = doc.names[doc.attr_name[t]]
        colon = findfirst(':', q)
        colon === nothing && continue
        q[nextind(q, colon):end] == name || continue
        prefix = q[1:prevind(q, colon)]
        prefix == "xmlns" && continue
        decl = "xmlns:" * prefix
        p = node
        while p != 0
            uri = _xml_attr(doc, p, decl)
            if uri !== nothing
                uri == ns && return _xml_attr_value(doc, t)
                break
            end
            p = doc.parent[p]
        end
    end
    return nothing
end

_tmf_attr_present(doc::_XMLDoc, node::Int, aid::Int) = aid != 0 && _xml_attr_slot(doc, node, aid) != 0

# 3MFLoader.js:628-695 parseBeamLatticeNode. A vertex index that is not a
# vertex of the mesh gives NaN coordinates in buildLatticeMesh and raises here.
# clippingmode (or the legacy clipping) is not applied, as in three.js, which
# warns that the lattice is rendered unclipped.
function _tmf_parse_lattice(doc::_XMLDoc, node::Int, nv::Int, label::String)
    radius = _js_parse_float(_xml_attr(doc, node, "radius"))
    min_length = _js_parse_float(_xml_attr(doc, node, "minlength"))
    cap = _xml_attr(doc, node, "cap")
    mode = _xml_attr_ns(doc, node, _TMF_NS_BEAM_BALLS, "ballmode")
    ball_radius = _js_parse_float(_xml_attr_ns(doc, node, _TMF_NS_BEAM_BALLS, "ballradius"))
    function index(n, aid, what, k)
        value = _tmf_attr_int(doc, n, aid)
        i = _tmf_index(value)
        0 <= i < nv || _tmf_error("$label: $what $(k - 1) refers to vertex $(_fmt_number(value)) of $nv")
        return i
    end
    beam_nodes = _xml_descendants_ns(doc, node, _TMF_NS_BEAM_LATTICE, "beam")
    beams = Vector{Int}(undef, 2 * length(beam_nodes))
    beam_radii = Vector{Float64}(undef, 2 * length(beam_nodes))
    a1, a2, ar1, ar2 = _xml_id(doc, "v1"), _xml_id(doc, "v2"), _xml_id(doc, "r1"), _xml_id(doc, "r2")
    for (k, b) in enumerate(beam_nodes)
        beams[2k - 1] = index(b, a1, "beam", k)
        beams[2k] = index(b, a2, "beam", k)
        r1 = _tmf_attr_present(doc, b, ar1) ? _tmf_attr_float(doc, b, ar1) : radius
        beam_radii[2k - 1] = r1
        beam_radii[2k] = _tmf_attr_present(doc, b, ar2) ? _tmf_attr_float(doc, b, ar2) : r1
    end
    ball_nodes = _xml_descendants_ns(doc, node, _TMF_NS_BEAM_BALLS, "ball")
    balls = Vector{Int}(undef, length(ball_nodes))
    ball_radii = Vector{Float64}(undef, length(ball_nodes))
    av, ar = _xml_id(doc, "vindex"), _xml_id(doc, "r")
    for (k, b) in enumerate(ball_nodes)
        balls[k] = index(b, av, "ball", k)
        ball_radii[k] = _tmf_attr_present(doc, b, ar) ? _tmf_attr_float(doc, b, ar) : ball_radius
    end
    return _TMFLattice(min_length, cap != "butt", mode == "all", ball_radius,
                       beams, beam_radii, balls, ball_radii)
end

# sphereRadii.set(v, Math.max(r, sphereRadii.get(v) || 0)), in Map insertion order.
function _tmf_sphere!(slot::Dict{Int,Int}, order::Vector{Int}, radii::Vector{Float64}, v::Int, r::Float64)
    k = get(slot, v, 0)
    if k == 0
        push!(order, v)
        push!(radii, max(r, 0.0))
        slot[v] = length(order)
    else
        previous = radii[k]
        radii[k] = max(r, (previous == 0 || isnan(previous)) ? 0.0 : previous)
    end
    return nothing
end

@inline function _tmf_tri!(idx::Vector{Int}, fk::Int, a::Int, b::Int, c::Int)
    idx[fk + 1] = a
    idx[fk + 2] = b
    idx[fk + 3] = c
    return fk + 3
end

# A vertex of a lattice piece: position and normal placed by the 3x3 part `m`
# and translation `t` (BufferGeometry.applyMatrix4: the normal by the normal
# matrix, a rotation here, and normalised).
@inline function _tmf_put!(pos, nrm, uv, k::Int, m::Mat4{Float64}, t::Vec3{Float64},
                           x, y, z, nx, ny, nz, u, v)
    e = m.e
    pos[3k - 2] = e[1] * x + e[5] * y + e[9] * z + t.x
    pos[3k - 1] = e[2] * x + e[6] * y + e[10] * z + t.y
    pos[3k] = e[3] * x + e[7] * y + e[11] * z + t.z
    mx = e[1] * nx + e[5] * ny + e[9] * nz
    my = e[2] * nx + e[6] * ny + e[10] * nz
    mz = e[3] * nx + e[7] * ny + e[11] * nz
    l = sqrt(mx * mx + my * my + mz * mz)
    s = l == 0 ? 1.0 : 1 / l
    nrm[3k - 2] = mx * s
    nrm[3k - 1] = my * s
    nrm[3k] = mz * s
    uv[2k - 1] = u
    uv[2k] = v
    return nothing
end

# buildLatticeMesh (3MFLoader.js:1300-1403): per kept beam a
# CylinderGeometry(r2, r1, length, 8, 1, openEnded) turned from +y onto the
# beam and centred on it, then a SphereGeometry(radius, 8, 6) per joint, merged
# in that order. The vertices, normals, uvs and indices are written in the
# layout of three.js CylinderGeometry (a cap has one centre vertex per segment)
# and SphereGeometry, straight into the merged buffers instead of building a
# geometry per beam. A zero or non-finite beam length or a non-finite radius
# (NaN geometry in three.js) raises.
function _tmf_lattice_geometry(mesh::_TMFMesh, label::String)
    lat = mesh.lattice
    # buildLatticeMesh reads the beam ends from meshData.vertices, a
    # Float32Array (3MFLoader.js:554, 1303-1320): lengths (and so the
    # minlength test), directions and centres use the float32 coordinates.
    v = Float64.(Float32.(mesh.vertices))
    nb = length(lat.beams) ÷ 2
    keep = falses(nb)
    slot = Dict{Int,Int}()
    order = Int[]
    radii = Float64[]
    nverts = 0
    nfaces = 0
    budget(n) = n <= _TMF_MAX_LATTICE_VERTICES ||
        _tmf_error("$label: the beam lattice would have more than $_TMF_MAX_LATTICE_VERTICES vertices")
    for k in 1:nb
        i1, i2 = lat.beams[2k - 1], lat.beams[2k]
        dx = v[3i2 + 1] - v[3i1 + 1]
        dy = v[3i2 + 2] - v[3i1 + 2]
        dz = v[3i2 + 3] - v[3i1 + 3]
        len = sqrt(dx * dx + dy * dy + dz * dz)
        len < lat.min_length && continue      # "consumers must ignore beams shorter than minlength"
        (isfinite(len) && len > 0) ||
            _tmf_error("$label: beam $(k - 1) has length $(_fmt_number(len)), which has no direction")
        r1, r2 = lat.beam_radii[2k - 1], lat.beam_radii[2k]
        (isfinite(r1) && isfinite(r2)) || _tmf_error("$label: beam $(k - 1) has a radius that is not a finite number")
        keep[k] = true
        if lat.open_ended
            _tmf_sphere!(slot, order, radii, i1, r1)
            _tmf_sphere!(slot, order, radii, i2, r2)
        end
        if lat.ball_all
            _tmf_sphere!(slot, order, radii, i1, lat.ball_radius)
            _tmf_sphere!(slot, order, radii, i2, lat.ball_radius)
        end
        nverts += 18
        nfaces += (r2 > 0 ? 8 : 0) + (r1 > 0 ? 8 : 0)
        if !lat.open_ended
            nverts += (r2 > 0 ? 17 : 0) + (r1 > 0 ? 17 : 0)
            nfaces += (r2 > 0 ? 8 : 0) + (r1 > 0 ? 8 : 0)
        end
        budget(nverts)
    end
    for k in eachindex(lat.balls)
        _tmf_sphere!(slot, order, radii, lat.balls[k], lat.ball_radii[k])
    end
    for k in eachindex(order)
        isfinite(radii[k]) ||
            _tmf_error("$label: the sphere at vertex $(order[k]) has a radius that is not a finite number")
    end
    nverts += 63 * length(order)
    nfaces += 80 * length(order)
    budget(nverts)
    # mergeGeometries([]) reads geometries[0].index: a TypeError in three.js.
    nverts == 0 && _tmf_error("$label: the beam lattice has no beam or ball to build")
    pos = Vector{Float64}(undef, 3nverts)
    nrm = Vector{Float64}(undef, 3nverts)
    uv = Vector{Float64}(undef, 2nverts)
    idx = Vector{Int}(undef, 3nfaces)
    # The angles of CylinderGeometry (u * thetaLength + thetaStart) and
    # SphereGeometry (phiStart + u * phiLength) for 8 segments.
    s8 = ntuple(i -> sin(((i - 1) / 8) * 2π + 0.0), 9)
    c8 = ntuple(i -> cos(((i - 1) / 8) * 2π + 0.0), 9)
    vk = 0
    fk = 0
    identity3 = Mat4{Float64}()
    for k in 1:nb
        keep[k] || continue
        i1, i2 = lat.beams[2k - 1], lat.beams[2k]
        p1 = Vec3(v[3i1 + 1], v[3i1 + 2], v[3i1 + 3])
        p2 = Vec3(v[3i2 + 1], v[3i2 + 2], v[3i2 + 3])
        delta = p2 - p1
        len = sqrt(delta.x * delta.x + delta.y * delta.y + delta.z * delta.z)
        d = delta * (1 / len)                 # divideScalar
        # Quaternion.setFromUnitVectors((0, 1, 0), d), then normalize().
        r = d.y + 1
        qx, qy, qz, qw = r < 1e-8 ? (0.0, -0.0, 1.0, 0.0) :
                         (d.z - 0.0 * d.y, 0.0 * d.x - 0.0 * d.z, 0.0 * d.y - d.x, r)
        ql = sqrt(qx * qx + qy * qy + qz * qz + qw * qw)
        q = ql == 0 ? Quaternion(0.0, 0.0, 0.0, 1.0) : Quaternion(qx / ql, qy / ql, qz / ql, qw / ql)
        m = mat4_compose(Vec3(0.0, 0.0, 0.0), q, Vec3(1.0, 1.0, 1.0))
        mid = (p1 + p2) * 0.5
        rt, rb = lat.beam_radii[2k], lat.beam_radii[2k - 1]
        half = len / 2
        side_radial, side_y = _geometry_unit_delta2(0.0, rt, len, rb)
        o = vk
        for ys in 0:1
            t = Float64(ys)
            rr = _stable_lerp(rt, rb, t)
            y = half - t * len
            for xs in 0:8
                s, c = s8[xs + 1], c8[xs + 1]
                nx, ny, nz = side_radial * s, side_y, side_radial * c
                nl = hypot(nx, ny, nz)
                vk += 1
                _tmf_put!(pos, nrm, uv, vk, m, mid, rr * s, y, rr * c, nx / nl, ny / nl, nz / nl,
                          xs / 8, 1.0 - t)
            end
        end
        for xs in 0:7
            a = o + xs + 1
            b = a + 9
            rt > 0 && (fk = _tmf_tri!(idx, fk, a, b, a + 1))
            rb > 0 && (fk = _tmf_tri!(idx, fk, b, b + 1, a + 1))
        end
        lat.open_ended && continue
        for (cap_y, cap_r, cap_ny) in ((half, rt, 1.0), (-half, rb, -1.0))
            cap_r > 0 || continue
            center = vk + 1                   # one centre vertex per segment
            for xs in 1:8
                vk += 1
                _tmf_put!(pos, nrm, uv, vk, m, mid, 0.0, cap_y, 0.0, 0.0, cap_ny, 0.0, 0.5, 0.5)
            end
            ring = vk + 1
            for xs in 0:8
                s, c = s8[xs + 1], c8[xs + 1]
                vk += 1
                _tmf_put!(pos, nrm, uv, vk, m, mid, cap_r * s, cap_y, cap_r * c, 0.0, cap_ny, 0.0,
                          c * 0.5 + 0.5, s * 0.5 * cap_ny + 0.5)
            end
            for xs in 0:7
                c, i = center + xs, ring + xs
                fk = cap_ny > 0 ? _tmf_tri!(idx, fk, i, i + 1, c) : _tmf_tri!(idx, fk, i + 1, i, c)
            end
        end
    end
    for (n, vi) in enumerate(order)
        radius = radii[n]
        p = Vec3(v[3vi + 1], v[3vi + 2], v[3vi + 3])
        o = vk
        rsq = radius * radius
        for j in 0:6
            t = j / 6
            θ = 0.0 + t * π
            y = radius * cos(θ)
            ring = isfinite(rsq) && rsq >= floatmin(Float64) ? sqrt(rsq - y * y) : abs(radius) * abs(sin(θ))
            u_offset = j == 0 ? 0.5 / 8 : j == 6 ? -0.5 / 8 : 0.0
            for i in 0:8
                x = -ring * c8[i + 1]
                z = ring * s8[i + 1]
                lsq = x * x + y * y + z * z
                nl = isfinite(lsq) && lsq >= floatmin(Float64) ? sqrt(lsq) : hypot(x, y, z)
                inv = nl > 0 ? 1 / nl : 1.0
                vk += 1
                _tmf_put!(pos, nrm, uv, vk, identity3, p, x, y, z, x * inv, y * inv, z * inv,
                          i / 8 + u_offset, 1.0 - t)
            end
        end
        for j in 0:5, i in 0:7
            a = o + j * 9 + i + 1
            c = a + 9
            j != 0 && (fk = _tmf_tri!(idx, fk, a + 1, a, c + 1))
            j != 5 && (fk = _tmf_tri!(idx, fk, a, c, c + 1))
        end
    end
    # A guard for arithmetic that overflows with finite (float32) vertices and
    # radii, where three.js would give Infinity or NaN.
    (all(isfinite, pos) && all(isfinite, nrm)) ||
        _tmf_error("$label: the beam lattice has coordinates too large to represent")
    return BufferGeometry(pos, nrm, uv, idx, nverts, nfaces)
end

# 3MFLoader.js:536-626 parseMeshNode.
function _tmf_parse_mesh(doc::_XMLDoc, node::Int, label::String)
    vertex_nodes = _xml_select_pair(doc, node, "vertices", "vertex")
    ax, ay, az = _xml_id(doc, "x"), _xml_id(doc, "y"), _xml_id(doc, "z")
    vertices = Vector{Float64}(undef, 3 * length(vertex_nodes))
    for (k, v) in enumerate(vertex_nodes)
        x = _tmf_attr_float(doc, v, ax)
        y = _tmf_attr_float(doc, v, ay)
        z = _tmf_attr_float(doc, v, az)
        isfinite(x) && isfinite(y) && isfinite(z) ||
            _tmf_error("$label: vertex $(k - 1) has a coordinate that is not a finite number")
        vertices[3k - 2] = x
        vertices[3k - 1] = y
        vertices[3k] = z
    end
    nv = length(vertex_nodes)
    triangle_nodes = _xml_select_pair(doc, node, "triangles", "triangle")
    nt = length(triangle_nodes)
    triangles = Vector{Int}(undef, 3nt)
    props = Vector{Int}(undef, 3nt)
    pids = zeros(Int, nt)
    pid_names = String[]
    av = (_xml_id(doc, "v1"), _xml_id(doc, "v2"), _xml_id(doc, "v3"))
    ap = (_xml_id(doc, "p1"), _xml_id(doc, "p2"), _xml_id(doc, "p3"))
    apid = _xml_id(doc, "pid")
    for (k, t) in enumerate(triangle_nodes)
        for c in 1:3
            value = _tmf_attr_int(doc, t, av[c])
            index = _tmf_index(value)
            0 <= index < nv ||
                _tmf_error("$label: triangle $(k - 1) refers to vertex $(_fmt_number(value)) of $nv")
            triangles[3(k - 1) + c] = index
            props[3(k - 1) + c] = _tmf_attr_truthy(doc, t, ap[c]) ?
                _tmf_index(_tmf_attr_int(doc, t, ap[c])) : _TMF_ABSENT
        end
        _tmf_attr_truthy(doc, t, apid) && (pids[k] = _tmf_intern_pid!(pid_names, doc, t, apid))
    end
    # meshNode.getElementsByTagNameNS( NS_BEAM_LATTICE, 'beamlattice' )[ 0 ]
    lattices = _xml_descendants_ns(doc, node, _TMF_NS_BEAM_LATTICE, "beamlattice")
    lattice = isempty(lattices) ? nothing : _tmf_parse_lattice(doc, lattices[1], nv, label)
    return _TMFMesh(vertices, triangles, props, pids, pid_names, lattice)
end

# 3MFLoader.js:733-752 parseTransform: `split( ' ' )` and parseFloat, so a
# doubled or trailing space gives NaN there; here any whitespace separates the
# twelve numbers and anything else raises.
function _tmf_transform(value::String, label::String)
    bytes = codeunits(value)
    t = zeros(Float64, 12)
    n = 0
    p = 1
    while true
        i, j = _js_next_token(bytes, p, length(bytes))
        i == 0 && break
        n += 1
        n <= 12 || _tmf_error("$label: transform has more than 12 numbers")
        x = _js_number(value, i, j)
        isfinite(x) || _tmf_error("$label: transform value $(_fmt_snippet(value, i, j)) is not a finite number")
        t[n] = x
        p = j + 1
    end
    n == 12 || _tmf_error("$label: transform has $n numbers, not 12")
    return Mat4{Float64}((t[1], t[2], t[3], 0.0, t[4], t[5], t[6], 0.0,
                          t[7], t[8], t[9], 0.0, t[10], t[11], t[12], 1.0))
end

_tmf_optional_transform(doc::_XMLDoc, node::Int, label::String) =
    (v = _xml_attr(doc, node, "transform"); _tmf_truthy(v) ? _tmf_transform(v, label) : nothing)

# Color.setStyle( s.substring( 0, 7 ), SRGBColorSpace ).
function _tmf_color(value::Union{Nothing,String}, label::String)
    value === nothing && _tmf_error("$label has no color")
    all(c -> UInt32(c) <= 0xffff, value) || _tmf_error("$label: color $value is not #RRGGBB or #RRGGBBAA")
    return _fmt_with_context(() -> color_from_style(first(value, 7)), "$_TMF_CONTEXT: $label")
end

function _tmf_parse_model(text::String, part::String)
    doc = _xml_parse(text, "$_TMF_CONTEXT $part")
    model = _tmf_select_document(doc, "model")
    model == 0 && _tmf_error("$part has no model element")
    resources = _xml_select_first(doc, model, "resources")
    resources == 0 && _tmf_error("$part has no resources element")
    basematerials = Dict{String,Vector{_TMFBase}}()
    for g in _xml_descendants(doc, resources, "basematerials"; local_name=true)
        bases = _TMFBase[]
        for (i, b) in enumerate(_xml_descendants(doc, g, "base"; local_name=true))
            push!(bases, _TMFBase(something(_xml_attr(doc, b, "name"), ""),
                                  _xml_attr(doc, b, "displaycolor"),
                                  _xml_attr(doc, b, "displaypropertiesid"), i - 1, nothing))
        end
        basematerials[_tmf_key(_xml_attr(doc, g, "id"))] = bases
    end
    texture2d = Dict{String,_TMFTexture2D}()
    for t in _xml_descendants(doc, resources, "texture2d"; local_name=true)
        texture2d[_tmf_key(_xml_attr(doc, t, "id"))] =
            _TMFTexture2D(_xml_attr(doc, t, "path"), _xml_attr(doc, t, "tilestyleu"),
                          _xml_attr(doc, t, "tilestylev"), _xml_attr(doc, t, "filter"))
    end
    colorgroup = Dict{String,Vector{Float64}}()
    for g in _xml_descendants(doc, resources, "colorgroup"; local_name=true)
        colors = Float64[]
        for c in _xml_descendants(doc, g, "color"; local_name=true)
            rgb = _tmf_color(_xml_attr(doc, c, "color"), "$part colorgroup color")
            push!(colors, rgb.r, rgb.g, rgb.b)
        end
        colorgroup[_tmf_key(_xml_attr(doc, g, "id"))] = colors
    end
    pbmetallic = Dict{String,Vector{Tuple{Float64,Float64}}}()
    for g in _xml_descendants(doc, resources, "pbmetallicdisplayproperties"; local_name=true)
        pbmetallic[_tmf_key(_xml_attr(doc, g, "id"))] =
            [(_js_parse_float(_xml_attr(doc, m, "metallicness")),
              _js_parse_float(_xml_attr(doc, m, "roughness")))
             for m in _xml_descendants(doc, g, "pbmetallic"; local_name=true)]
    end
    texture2dgroup = Dict{String,_TMFTextureGroup}()
    au, av = _xml_id(doc, "u"), _xml_id(doc, "v")
    for g in _xml_descendants(doc, resources, "texture2dgroup"; local_name=true)
        coords = _xml_descendants(doc, g, "tex2coord"; local_name=true)
        uvs = Vector{Float64}(undef, 2 * length(coords))
        for (k, c) in enumerate(coords)
            u = _tmf_attr_float(doc, c, au)
            v = _tmf_attr_float(doc, c, av)
            isfinite(u) && isfinite(v) ||
                _tmf_error("$part: tex2coord $(k - 1) has a coordinate that is not a finite number")
            uvs[2k - 1] = u
            uvs[2k] = v
        end
        texture2dgroup[_tmf_key(_xml_attr(doc, g, "id"))] =
            _TMFTextureGroup(_xml_attr(doc, g, "texid"), uvs, false, nothing)
    end
    objects = Dict{String,_TMFObject}()
    order = String[]
    for o in _xml_descendants(doc, resources, "object"; local_name=true)
        # parseObjectNode sets objectData.id only for a non-empty id, so an
        # object without one is stored and built under the key "undefined".
        id = _xml_attr(doc, o, "id")
        _tmf_truthy(id) || (id = "undefined")
        label = "$part object $id"
        mesh_node = _xml_select_first(doc, o, "mesh")
        mesh = mesh_node == 0 ? nothing : _tmf_parse_mesh(doc, mesh_node, label)
        components = nothing
        components_node = _xml_select_first(doc, o, "components")
        if components_node != 0
            components = Tuple{String,Union{Nothing,Mat4{Float64}}}[]
            for c in _xml_descendants(doc, components_node, "component"; local_name=true)
                # getAttribute gives null, so the lookup key is "null".
                oid = something(_xml_attr(doc, c, "objectid"), "null")
                push!(components, (oid, _tmf_optional_transform(doc, c, label)))
            end
        end
        name = _xml_attr(doc, o, "name")
        pid = _xml_attr(doc, o, "pid")
        pindex = _xml_attr(doc, o, "pindex")
        haskey(objects, id) || push!(order, id)
        objects[id] = _TMFObject(id, _tmf_truthy(pid) ? pid : nothing,
                                 _tmf_truthy(pindex) ? pindex : nothing,
                                 something(name, ""), mesh, components, nothing, 0, 0, false)
    end
    build = nothing
    build_node = _xml_select_first(doc, model, "build")
    if build_node != 0
        build = Tuple{String,Union{Nothing,Mat4{Float64}}}[]
        for item in _xml_descendants(doc, build_node, "item"; local_name=true)
            oid = something(_xml_attr(doc, item, "objectid"), "null")
            push!(build, (oid, _tmf_optional_transform(doc, item, "$part build item")))
        end
    end
    return _TMFModel(basematerials, texture2d, colorgroup, pbmetallic, texture2dgroup,
                     objects, _js_key_order(order), build)
end

# ---- scene building (3MFLoader.js:989-1800) ----

mutable struct _TMFState
    zip::_ZipArchive
    budget::Base.RefValue{Int}
    textures::Dict{String,String}       # relationship target => zip entry
    objects::Dict{String,_TMFObject}    # the `objects` map shared by every model part
    nodes::Int                          # objects created so far
end

function _tmf_texture(state::_TMFState, model::_TMFModel, group::_TMFTextureGroup)
    group.built && return group.texture
    group.built = true
    texture2d = get(model.texture2d, _tmf_key(group.texid), nothing)
    texture2d === nothing && return (group.texture = nothing)
    path = _tmf_key(texture2d.path)
    entry = get(state.textures, path, nothing)
    entry === nothing && _tmf_error("texture $path is not a part of the archive named by a model relationship")
    bytes = _zip_read(state.zip, entry, state.budget)
    (_is_png_bytes(bytes) || _is_jpeg_bytes(bytes)) ||
        _tmf_error("texture $path is not a PNG or JPEG image")
    image = _fmt_rethrow_as_argument(() -> _decode_image_bytes(bytes, path), "3MF: texture $path")
    wrap(style) = style == "mirror" ? :mirror : (style == "none" || style == "clamp") ? :clamp : :repeat
    filter = texture2d.filter
    tex = if filter == "linear"
        Texture(image; wrap_s=wrap(texture2d.tilestyleu), wrap_t=wrap(texture2d.tilestylev),
                filter=:bilinear, min_filter=:linear, mag_filter=:linear)
    elseif filter == "nearest"
        Texture(image; wrap_s=wrap(texture2d.tilestyleu), wrap_t=wrap(texture2d.tilestylev),
                filter=:nearest, min_filter=:nearest, mag_filter=:nearest)
    else
        t = Texture(image; wrap_s=wrap(texture2d.tilestyleu), wrap_t=wrap(texture2d.tilestylev),
                    filter=:bilinear, min_filter=:linear_mipmap_linear, mag_filter=:linear)
        generate_mipmaps!(t)
        t
    end
    return (group.texture = tex)
end

# 3MFLoader.js:1591-1634 buildBasematerial.
function _tmf_base_material(model::_TMFModel, base::_TMFBase, label::String)
    base.material === nothing || return base.material
    displaycolor = base.displaycolor
    displaycolor === nothing && _tmf_error("$label: base material $(base.index) has no displaycolor")
    color = _tmf_color(displaycolor, "$label base material $(base.index)")
    opacity = 1.0
    if length(displaycolor) == 9
        alpha = _js_parse_int_radix16(String(collect(displaycolor)[8:9]))
        opacity = alpha / 255
    end
    properties = base.displaypropertiesid === nothing ? nothing :
                 get(model.pbmetallic, base.displaypropertiesid, nothing)
    base.material = if properties === nothing
        _fmt_with_context(() -> MeshPhongMaterial(; color=color, opacity=opacity),
                          "$_TMF_CONTEXT: $label base material $(base.index)")
    else
        base.index < length(properties) ||
            _tmf_error("$label: display properties $(base.displaypropertiesid) have no entry $(base.index)")
        metalness, roughness = properties[base.index + 1]
        _fmt_with_context(() -> MeshStandardMaterial(; color=color, opacity=opacity,
                                                     metalness=metalness, roughness=roughness),
                          "$_TMF_CONTEXT: $label base material $(base.index)")
    end
    return base.material
end

# parseInt( s, 16 ).
function _js_parse_int_radix16(s::AbstractString)
    t = String(s)
    bytes = codeunits(t)
    i, last = _js_trim_range(bytes, 1, length(bytes))
    negative = false
    if i <= last && (bytes[i] == UInt8('+') || bytes[i] == UInt8('-'))
        negative = bytes[i] == UInt8('-')
        i += 1
    end
    if i + 1 <= last && bytes[i] == UInt8('0') && (bytes[i + 1] | 0x20) == UInt8('x')
        i += 2
    end
    value = 0.0
    digits = false
    while i <= last
        b = bytes[i]
        d = _js_digit(b) ? Int(b - UInt8('0')) :
            UInt8('a') <= (b | 0x20) <= UInt8('f') ? Int((b | 0x20) - UInt8('a')) + 10 : -1
        d < 0 && break
        value = 16value + d
        digits = true
        i += 1
    end
    digits || return NaN
    return negative ? -value : value
end

# Number( pindex ) as an index (the object's default property index).
function _tmf_number_index(value::Union{Nothing,String})
    value === nothing && return _TMF_ABSENT
    i, j = _js_trim_range(codeunits(value), 1, ncodeunits(value))
    return _tmf_index(_js_number(value, i, j))
end

# An array-index key ("0", "17"; not "01"), as basematerials[ pindex ] reads it.
function _tmf_key_index(value::Union{Nothing,String})
    value === nothing && return _TMF_ABSENT
    (!isempty(value) && all(c -> '0' <= c <= '9', value) && (value == "0" || value[1] != '0') &&
     ncodeunits(value) <= 15) || return _TMF_INVALID
    return parse(Int, value)
end

function _tmf_positions(mesh::_TMFMesh, tris::Vector{Int})
    out = Vector{Float64}(undef, 9 * length(tris))
    v = mesh.vertices
    @inbounds for (k, t) in enumerate(tris)
        for c in 1:3
            i = 3 * mesh.triangles[3(t - 1) + c]
            o = 9(k - 1) + 3(c - 1)
            out[o + 1] = v[i + 1]
            out[o + 2] = v[i + 2]
            out[o + 3] = v[i + 3]
        end
    end
    return out
end

_tmf_flat_geometry(positions::Vector{Float64}, uvs::Vector{Float64}=Float64[]) =
    BufferGeometry(positions, Float64[], uvs, collect(1:(length(positions) ÷ 3)),
                   length(positions) ÷ 3, length(positions) ÷ 9)

# The property index of corner `c` of triangle `t` into a group of `count`
# entries: p1 falls back to the object's pindex, p2 and p3 to p1.
function _tmf_corner_index(mesh::_TMFMesh, t::Int, c::Int, fallback::Int, count::Int, label::String)
    p1 = mesh.props[3(t - 1) + 1]
    p1 == _TMF_ABSENT && (p1 = fallback)
    p = c == 1 ? p1 : mesh.props[3(t - 1) + c]
    p == _TMF_ABSENT && (p = p1)
    0 <= p < count ||
        _tmf_error("$label: triangle $(t - 1) has property index $(p < 0 ? "missing or invalid" : p) " *
                   "for a group of $count")
    return p
end

function _tmf_mesh_group(state::_TMFState, model::_TMFModel, obj::_TMFObject, label::String)
    mesh = obj.mesh
    nt = length(mesh.pids)
    # analyzeObject: triangles by pid (the object's pid, then "default").
    order = String[]
    members = Dict{String,Vector{Int}}()
    for t in 1:nt
        key = mesh.pids[t] != 0 ? mesh.pid_names[mesh.pids[t]] :
              obj.pid !== nothing ? obj.pid : "default"
        list = get(members, key, nothing)
        if list === nothing
            list = Int[]
            members[key] = list
            push!(order, key)
        end
        push!(list, t)
    end
    meshes = Mesh[]
    for key in _js_key_order(order)
        tris = members[key]
        if haskey(model.texture2dgroup, key)
            group = model.texture2dgroup[key]
            count = length(group.uvs) ÷ 2
            fallback = _tmf_number_index(obj.pindex)
            uvs = Vector{Float64}(undef, 6 * length(tris))
            for (k, t) in enumerate(tris), c in 1:3
                p = _tmf_corner_index(mesh, t, c, fallback, count, label)
                uvs[6(k - 1) + 2c - 1] = group.uvs[2p + 1]
                uvs[6(k - 1) + 2c] = group.uvs[2p + 2]
            end
            material = MeshPhongMaterial(; map=_tmf_texture(state, model, group))
            push!(meshes, Mesh(_tmf_flat_geometry(_tmf_positions(mesh, tris), uvs), material;
                               name=obj.name, flat_shading=true))
        elseif haskey(model.basematerials, key)
            bases = model.basematerials[key]
            fallback = _tmf_key_index(obj.pindex)
            by_index = Dict{Int,Vector{Int}}()
            for t in tris
                p = mesh.props[3(t - 1) + 1]
                p == _TMF_ABSENT && (p = fallback)
                0 <= p < length(bases) ||
                    _tmf_error("$label: triangle $(t - 1) has base material index " *
                               "$(p < 0 ? "missing or invalid" : p) for a group of $(length(bases))")
                push!(get!(Vector{Int}, by_index, p), t)
            end
            for p in sort!(collect(keys(by_index)))
                material = _tmf_base_material(model, bases[p + 1], label)
                push!(meshes, Mesh(_tmf_flat_geometry(_tmf_positions(mesh, by_index[p])), material;
                                   name=obj.name, flat_shading=true))
            end
        elseif haskey(model.colorgroup, key)
            colors = model.colorgroup[key]
            count = length(colors) ÷ 3
            fallback = _tmf_number_index(obj.pindex)
            rgb = Vector{Float64}(undef, 9 * length(tris))
            for (k, t) in enumerate(tris), c in 1:3
                p = _tmf_corner_index(mesh, t, c, fallback, count, label)
                o = 9(k - 1) + 3(c - 1)
                rgb[o + 1] = colors[3p + 1]
                rgb[o + 2] = colors[3p + 2]
                rgb[o + 3] = colors[3p + 3]
            end
            geo = _tmf_flat_geometry(_tmf_positions(mesh, tris))
            set_attribute!(geo, :color, rgb, 3)
            push!(meshes, Mesh(geo, MeshPhongMaterial(; vertex_colors=true);
                               name=obj.name, flat_shading=true))
        elseif key == "default"
            # buildDefaultMesh indexes every triangle of the mesh.
            geo = BufferGeometry(copy(mesh.vertices), Float64[], Float64[], mesh.triangles .+ 1,
                                 length(mesh.vertices) ÷ 3, nt)
            push!(meshes, Mesh(geo, MeshPhongMaterial(); name=obj.name, flat_shading=true))
        end
        # Other pids (resources 3MFLoader does not build) are skipped, as in
        # buildMeshes' default case.
    end
    # buildGroup: the lattice mesh after the triangle meshes, with a white
    # MeshPhongMaterial that is not flat shaded.
    if mesh.lattice !== nothing
        push!(meshes, Mesh(_tmf_lattice_geometry(mesh, label), MeshPhongMaterial();
                           name=obj.name, flat_shading=false))
    end
    group = Group(name="")
    for m in meshes
        add!(group, m)
    end
    return group, 1 + length(meshes), isempty(meshes) ? 1 : 2
end

function _tmf_count_nodes!(state::_TMFState, n::Int)
    n <= _TMF_MAX_NODES - state.nodes ||
        _tmf_error("building the scene would create more than $_TMF_MAX_NODES objects")
    state.nodes += n
    return nothing
end

function _tmf_apply_transform!(obj::AbstractObject3D, m::Union{Nothing,Mat4{Float64}})
    m === nothing && return obj
    # Object3D.applyMatrix4 on a clone with an identity matrix.
    position, quaternion, scale = mat4_decompose(m)
    obj.position = position
    obj.rotation = euler_from_quaternion(quaternion)
    obj.scale = scale
    return obj
end

# 3MFLoader.js:1672-1707 buildObject and 1636-1670 buildComposite.
function _tmf_build_object!(state::_TMFState, model::_TMFModel, id::String, level::Int)
    obj = get(model.objects, id, nothing)
    obj === nothing && _tmf_error("a component refers to object $id, which is not defined")
    if obj.group === nothing
        obj.building && _tmf_error("object $id contains itself through its components")
        level <= _TMF_MAX_DEPTH ||
            _tmf_error("components are nested deeper than $_TMF_MAX_DEPTH levels")
        label = "object $id"
        obj.building = true
        if obj.mesh !== nothing
            obj.group, obj.size, obj.depth = _tmf_mesh_group(state, model, obj, label)
            _tmf_count_nodes!(state, obj.size)
        elseif obj.components !== nothing
            _tmf_count_nodes!(state, 1)
            group = Group(name="")
            size, depth = 1, 1
            for (cid, transform) in obj.components
                child = get(state.objects, cid, nothing)
                if child === nothing
                    _tmf_build_object!(state, model, cid, level + 1)
                    child = state.objects[cid]
                end
                _tmf_count_nodes!(state, child.size)
                size += child.size
                depth = max(depth, child.depth + 1)
                depth <= _TMF_MAX_DEPTH ||
                    _tmf_error("components are nested deeper than $_TMF_MAX_DEPTH levels")
                add!(group, _tmf_apply_transform!(clone(child.group), transform))
            end
            obj.group, obj.size, obj.depth = group, size, depth
        else
            _tmf_error("$label has neither a mesh nor components")
        end
        obj.building = false
    end
    state.objects[obj.id] = obj
    isempty(obj.name) || (obj.group.name = obj.name)
    return obj
end

function _tmf_relationships(text::String, part::String)
    doc = _xml_parse(text, "$_TMF_CONTEXT $part")
    return [(_xml_attr(doc, r, "Target"), _xml_attr(doc, r, "Type"))
            for r in _tmf_select_document_all(doc, "Relationship")]
end

_tmf_text(bytes::Vector{UInt8}) = String(bytes)

"""
    parse_3mf(bytes) -> Group

Build the scene of a 3MF package (the bytes of a `.3mf` zip archive) as
three.js `ThreeMFLoader.parse` does. The result is a `Group` holding one
clone per `<build>` item of the model part that `_rels/.rels` names, placed
by the item's `transform`; an object is a `Group` of meshes, and an object
made of components is a `Group` of placed clones of those objects. Object
names become the names of the object's group and meshes.

Each object's triangles are split by property group as in three.js:

- a `basematerials` group gives one non-indexed mesh per base material, with a
  flat-shaded `MeshPhongMaterial` of the `displaycolor` (`#RRGGBBAA` sets
  `opacity`), or a `MeshStandardMaterial` with the metalness and roughness of
  the `pbmetallicdisplayproperties` it names;
- a `texture2dgroup` gives a mesh with its UVs and a `MeshPhongMaterial` whose
  `map` is the PNG or JPEG texture, with the `tilestyleu`/`tilestylev` wrap
  and `filter` of the `texture2d` (mipmaps for the default `auto` filter);
- a `colorgroup` gives a mesh with a per-vertex `:color` attribute (sRGB
  decoded to linear) and `vertex_colors=true`;
- triangles without a property give an indexed mesh of every triangle of the
  object with a white `MeshPhongMaterial`.

Meshes are flat shaded (`flat_shading=true`), as three.js's materials set
`flatShading`. A mesh's beam lattice (the `beamlattice` extension,
`http://schemas.microsoft.com/3dmanufacturing/beamlattice/2017/02`, with the
`balls/2020/07` ball extension) adds one more mesh after the triangle meshes,
named after the object, with a white, smoothly shaded `MeshPhongMaterial`, built
as ThreeMFLoader's `buildLatticeMesh` builds it: each beam at least `minlength`
long becomes an 8-segment, 1-row cylinder from radius `r1` (default `radius`)
to `r2` (default `r1`), open unless `cap="butt"`, and each joint becomes an
8×6 sphere of the largest radius asked for it there (the beam radii unless
`cap="butt"`, the `ballradius` at every beam end for `ballmode="all"`, and each
`ball`'s `r`, default `ballradius`), all merged into one indexed geometry in
three.js's vertex order. Clipping (`clippingmode`) is not applied, as in
three.js.

An object without an `id` is stored as the object `undefined`, and a build item
or component without an `objectid` refers to the object `null`, as the keys
three.js looks them up under. Sub-model parts (`3D/*/*.model`) are read before the root model
and share its object ids, as in three.js. The model's `unit`, metadata and
implicit functions are not used, as in three.js; material names are not kept
(Diff3D materials have no name).

Differences from `ThreeMFLoader`, all on input it misreads: a `transform` is
any whitespace-separated list of twelve numbers (three.js splits on single
spaces, so other spacing gives NaN); a texture triangle without `p1` uses the
object's `pindex` and one without `p2`/`p3` uses `p1`, as for colour groups
(three.js gives NaN coordinates). An `ArgumentError` is raised for a malformed
or truncated archive, entries that are encrypted or use a compression other than stored and deflate, an entry that inflates to more or
less than its declared size or past $(_TMF_MAX_INFLATED) bytes in total,
malformed XML (malformed UTF-8 is read with U+FFFD in its place, as
TextDecoder does), a missing `_rels/.rels`,
root model, `resources` or `build`, vertex or property indices outside their
lists, coordinates that are not finite numbers, colours that are not CSS
colours, objects without a mesh or components, a beam lattice with nothing to
build, a beam or ball vertex outside the vertex list, a kept beam of zero
length, a beam or sphere radius that is not a finite number, a lattice of more
than $_TMF_MAX_LATTICE_VERTICES vertices, references to undefined objects,
components that contain themselves, nesting deeper than $_TMF_MAX_DEPTH levels and scenes that need more than $_TMF_MAX_NODES objects (where
three.js throws a TypeError or RangeError, or builds NaN values). Triangles
whose `pid` names a resource three.js does not build (a `multiproperties`
group, for example) are skipped, as in three.js. Entries the loader does not
read are not decompressed.
"""
function parse_3mf(data::AbstractVector{UInt8})
    zip = _zip_archive(data)
    rels_name = nothing
    model_rels_name = nothing
    root_name = nothing
    parts = String[]
    texture_parts = Set{String}()
    for name in zip.names
        if _tmf_is_rels(name)
            rels_name = name
        elseif _tmf_is_model_rels(name)
            model_rels_name = name
        elseif _tmf_is_root_model(name)
            root_name = name
        elseif _tmf_is_sub_model(name)
            push!(parts, name)
        elseif _tmf_is_texture(name)
            push!(texture_parts, name)
        end
    end
    rels_name === nothing && _tmf_error("the archive has no relationship file _rels/.rels")
    root_name === nothing && _tmf_error("the archive has no root model part 3D/*.model")
    push!(parts, root_name)
    budget = Ref(_TMF_MAX_INFLATED)
    rels = _tmf_relationships(_tmf_text(_zip_read(zip, rels_name, budget)), rels_name)
    state = _TMFState(zip, budget, Dict{String,String}(), Dict{String,_TMFObject}(), 0)
    if model_rels_name !== nothing
        for (target, _) in _tmf_relationships(_tmf_text(_zip_read(zip, model_rels_name, budget)),
                                              model_rels_name)
            target === nothing && _tmf_error("$model_rels_name: a relationship has no Target")
            key = chop(target; head=1, tail=0)
            key in texture_parts && (state.textures[target] = key)
        end
    end
    models = Dict{String,_TMFModel}()
    for part in parts
        models[part] = _tmf_parse_model(_tmf_text(_zip_read(zip, part, budget)), part)
    end
    for part in parts
        model = models[part]
        for id in model.object_order
            _tmf_build_object!(state, model, id, 1)
        end
    end
    # fetch3DModelPart: the first relationship whose target ends in ".model".
    target = nothing
    for (t, _) in rels
        t === nothing && _tmf_error("$rels_name: a relationship has no Target")
        dot = findlast('.', t)
        if lowercase(dot === nothing ? t : t[nextind(t, dot):end]) == "model"
            target = t
            break
        end
    end
    target === nothing && _tmf_error("$rels_name names no model part")
    model = get(models, chop(target; head=1, tail=0), nothing)
    model === nothing && _tmf_error("$rels_name names model part $target, which the archive does not have")
    model.build === nothing && _tmf_error("model part $target has no build element")
    root = Group(name="")
    for (id, transform) in model.build
        obj = get(state.objects, id, nothing)
        obj === nothing && _tmf_error("a build item refers to object $id, which is not defined")
        _tmf_count_nodes!(state, obj.size)
        add!(root, _tmf_apply_transform!(clone(obj.group), transform))
    end
    return root
end

"""
    load_3mf(path) -> Group

Read the 3MF file at `path` with [`parse_3mf`](@ref).
"""
load_3mf(path::AbstractString) = parse_3mf(read(path))

# ================================ Collada ================================
# three.js r186 ColladaLoader.parse (ColladaLoader.js:87-149) on
# collada/ColladaParser.js (XML to library data) and collada/ColladaComposer.js
# (library data to objects). Library entries are kept in JavaScript object key
# order and built with ColladaComposer's getBuild cache, so lazily built
# entries, rebuilt libraries and shared nodes behave as they do in three.js.
# Where three.js throws a TypeError, recurses without end or yields NaN, an
# ArgumentError is raised instead.

const _DAE_CONTEXT = "Collada"
# Objects created while building, counting every object of a cloned
# instance_node subtree (a chain of nodes that each instance the previous one
# twice would otherwise double the scene per level).
const _DAE_MAX_OBJECTS = 250_000
# Nesting of node builds: child nodes, instance_node and skeleton roots.
const _DAE_MAX_DEPTH = 512
# Steps of skeleton traversal and rotation composition, whose cost is a
# product of two counts in the file.
const _DAE_MAX_WORK = 200_000_000
# MathUtils.DEG2RAD
const _DAE_DEG2RAD = Float64(π) / 180

@noinline _dae_error(msg::AbstractString) = _fmt_error("$_DAE_CONTEXT: $msg")

# A JavaScript object used as a map: values by key, iterated in
# OrdinaryOwnPropertyKeys order; assigning an existing key keeps its place.
struct _DAEObj{V}
    keys::Vector{String}
    dict::Dict{String,V}
end
_DAEObj{V}() where {V} = _DAEObj{V}(String[], Dict{String,V}())
function _dae_set!(o::_DAEObj, key::String, value)
    haskey(o.dict, key) || push!(o.keys, key)
    o.dict[key] = value
    return value
end
_dae_get(o::_DAEObj, key::String) = get(o.dict, key, nothing)
_dae_keys(o::_DAEObj) = _js_key_order(o.keys)
Base.isempty(o::_DAEObj) = isempty(o.keys)

# A JavaScript property key from getAttribute: null becomes "null".
_dae_key(value::Union{Nothing,String}) = value === nothing ? "null" : value
_dae_tag(doc::_XMLDoc, node::Int) = doc.names[doc.name[node]]
_dae_text(doc::_XMLDoc, node::Int) = _xml_text(doc, node, _DAE_CONTEXT)

# parseId: text.substring(1); getAttribute returning null is a TypeError.
function _dae_ref(value::Union{Nothing,String}, what::AbstractString)
    value === nothing && _dae_error("$what has no reference")
    isempty(value) && return ""
    return value[nextind(value, 1):end]
end

# parseFloats / parseInts: [] for empty text, else text.trim().split(/\s+/)
# mapped through parseFloat or parseInt (whitespace alone gives [NaN]).
function _dae_numbers(doc::_XMLDoc, node::Int, integer::Bool)
    s, first, last = _xml_text_span(doc, node, _DAE_CONTEXT)
    out = Float64[]
    first > last && return out
    bytes = codeunits(s)
    i = first
    while true
        a, b = _js_next_token(bytes, i, last)
        a == 0 && break
        push!(out, integer ? _js_parse_int(s, a, b; auto_hex=true) : _js_parse_float(s, a, b))
        i = b + 1
    end
    isempty(out) && push!(out, NaN)
    return out
end
_dae_floats(doc::_XMLDoc, node::Int) = _dae_numbers(doc, node, false)
_dae_ints(doc::_XMLDoc, node::Int) = _dae_numbers(doc, node, true)

function _dae_strings(doc::_XMLDoc, node::Int)
    s = _dae_text(doc, node)
    out = String[]
    isempty(s) && return out
    bytes = codeunits(s)
    i = 1
    while true
        a, b = _js_next_token(bytes, i, ncodeunits(s))
        a == 0 && break
        push!(out, _xml_sub(s, a, b))
        i = b + 1
    end
    isempty(out) && push!(out, "")
    return out
end

_dae_attr_int(doc::_XMLDoc, node::Int, name::String) =
    _js_parse_int(_xml_attr(doc, node, name); auto_hex=true)

function _dae_int(value::Float64, what::AbstractString)
    (isfinite(value) && isinteger(value) && abs(value) <= 2.0^53) ||
        _dae_error("$what must be an integer (got $(_fmt_number(value)))")
    return Int(value)
end

function _dae_stride(stride::Float64, what::AbstractString)
    (isfinite(stride) && isinteger(stride) && 1 <= stride <= 2.0^31) ||
        _dae_error("$what has stride $(_fmt_number(stride)); it must be a positive integer")
    return Int(stride)
end

_dae_truthy(x::Union{Nothing,Float64}) = x !== nothing && x != 0 && !isnan(x)

# Color.setRGB(r, g, b, SRGBColorSpace): SRGBToLinear (ColorManagement.js).
_dae_srgb(c::Float64) = c < 0.04045 ? c * 0.0773993808 : (c * 0.9478672986 + 0.0521327014)^2.4

function _dae_rgb(values::Vector{Float64}, what::AbstractString)
    length(values) >= 3 && all(isfinite, view(values, 1:3)) ||
        _dae_error("$what needs three finite colour components")
    return Color3(_dae_srgb(values[1]), _dae_srgb(values[2]), _dae_srgb(values[3]))
end

# Matrix4.fromArray(values, offset).transpose(): the 16 values row by row.
function _dae_rows(values::Vector{Float64}, offset::Int, what::AbstractString)
    offset + 16 <= length(values) ||
        _dae_error("$what needs 16 numbers from position $offset, the source has $(length(values))")
    r(i) = (x = values[offset + i]; isfinite(x) ? x : _dae_error("$what has a non-finite element"))
    return Mat4{Float64}((r(1), r(5), r(9), r(13), r(2), r(6), r(10), r(14),
                          r(3), r(7), r(11), r(15), r(4), r(8), r(12), r(16)))
end

_dae_translation(x, y, z) =
    Mat4{Float64}((1.0, 0.0, 0.0, 0.0, 0.0, 1.0, 0.0, 0.0, 0.0, 0.0, 1.0, 0.0, x, y, z, 1.0))
_dae_scaling(x, y, z) =
    Mat4{Float64}((x, 0.0, 0.0, 0.0, 0.0, y, 0.0, 0.0, 0.0, 0.0, z, 0.0, 0.0, 0.0, 0.0, 1.0))

# Matrix4.makeRotationAxis (the axis is used as given, not normalised).
function _dae_rotation(x::Float64, y::Float64, z::Float64, angle::Float64)
    c = cos(angle)
    s = sin(angle)
    t = 1 - c
    tx = t * x
    ty = t * y
    return Mat4{Float64}((tx * x + c, tx * y + s * z, tx * z - s * y, 0.0,
                          tx * y - s * z, ty * y + c, ty * z + s * x, 0.0,
                          tx * z + s * y, ty * z - s * x, t * z * z + c, 0.0,
                          0.0, 0.0, 0.0, 1.0))
end

# Quaternion.setFromAxisAngle (unnormalised axis) and Quaternion.multiply.
function _dae_axis_angle(x::Float64, y::Float64, z::Float64, angle::Float64)
    s = sin(angle / 2)
    return Quaternion(x * s, y * s, z * s, cos(angle / 2))
end
_dae_qmul(a::Quaternion, b::Quaternion) =
    Quaternion(a.x * b.w + a.w * b.x + a.y * b.z - a.z * b.y,
               a.y * b.w + a.w * b.y + a.z * b.x - a.x * b.z,
               a.z * b.w + a.w * b.z + a.x * b.y - a.y * b.x,
               a.w * b.w - a.x * b.x - a.y * b.y - a.z * b.z)

function _dae_finite_vec(v::Vec3, what::AbstractString)
    (isfinite(v.x) && isfinite(v.y) && isfinite(v.z)) || _dae_error("$what is not finite")
    return v
end

# object.matrix.copy(m); object.matrix.decompose(position, quaternion, scale).
function _dae_set_matrix!(obj::AbstractObject3D, m::Mat4{Float64}, what::AbstractString)
    position, quaternion, scale = mat4_decompose(m)
    obj.position = _dae_finite_vec(position, "$what position")
    obj.scale = _dae_finite_vec(scale, "$what scale")
    rotation = euler_from_quaternion(quaternion)
    (isfinite(rotation.x) && isfinite(rotation.y) && isfinite(rotation.z)) ||
        _dae_error("$what rotation is not finite")
    obj.rotation = rotation
    return obj
end

# ------------------------------ library data ------------------------------

struct _DAESource
    array::Vector{Float64}
    names::Vector{String}
    is_names::Bool      # the last array child was a Name_array
    stride::Float64
end

function _dae_float_array(source::_DAESource, what::AbstractString)
    source.is_names && _dae_error("$what is a Name_array where numbers are needed")
    return source.array
end

struct _DAEComponent
    times::Vector{Float64}
    values::Vector{Float64}
    stride::Float64
    array_syntax::Bool
    indices::Union{Nothing,Vector{Float64}}
    interpolation::Union{Nothing,Vector{String}}
    in_tangent::Union{Nothing,Vector{Float64}}
    out_tangent::Union{Nothing,Vector{Float64}}
    in_tangent_stride::Float64
    out_tangent_stride::Float64
end

struct _DAEChannel
    id::String
    sid::String
    member::Union{Nothing,String}
    array_syntax::Bool
    indices::Union{Nothing,Vector{Float64}}
    sampler::String
end

mutable struct _DAEAnimation
    sources::Dict{String,_DAESource}
    samplers::Dict{String,_DAEObj{String}}
    channels::_DAEObj{_DAEChannel}
    build::Union{Nothing,Vector{AbstractKeyframeTrack}}
end

mutable struct _DAEClip
    name::String
    start::Float64
    stop::Float64
    animations::Vector{String}
    build::Union{Nothing,AnimationClip}
end

mutable struct _DAESkinData
    bind_shape::Union{Nothing,Vector{Float64}}
    sources::Dict{String,_DAESource}
    joints::Union{Nothing,_DAEObj{String}}
    weight_inputs::Union{Nothing,_DAEObj{Tuple{String,Float64}}}
    vcount::Union{Nothing,Vector{Float64}}
    v::Union{Nothing,Vector{Float64}}
end

struct _DAESkinBuild
    indices::Vector{Float64}             # four per source vertex
    weights::Vector{Float64}
    bind_matrix::Mat4{Float64}
    joint_names::Vector{Union{Nothing,String}}
    joint_inverses::Vector{Mat4{Float64}}
end

mutable struct _DAEController
    id::Union{Nothing,String}
    skin::Union{Nothing,_DAESkinData}
    built::Bool
    build::Union{Nothing,_DAESkinBuild}
end

struct _DAETexRef
    id::String
    technique::_DAEObj{Float64}
end

struct _DAEParam
    color::Union{Nothing,Vector{Float64}}
    float::Union{Nothing,Float64}
    texture::Union{Nothing,_DAETexRef}
    opaque::String                       # for <transparent>
end

mutable struct _DAEEffect
    has_profile::Bool
    surfaces::Dict{String,Union{Nothing,String}}
    samplers::Dict{String,Union{Nothing,String}}
    has_technique::Bool
    type::Union{Nothing,String}
    parameters::Union{Nothing,_DAEObj{_DAEParam}}
    double_sided::Union{Nothing,Float64}
    has_bump::Bool
    bump::Union{Nothing,_DAETexRef}
end

mutable struct _DAEMaterial
    url::Union{Nothing,String}
    build::Union{Nothing,AbstractMaterial}
    name::String          # ColladaParser parseMaterial `name` attribute
end

mutable struct _DAECamera
    name::String
    has_optics::Bool
    technique::Union{Nothing,String}
    parameters::Dict{String,Float64}
    build::Union{Nothing,AbstractObject3D}
end

mutable struct _DAELight
    technique::Union{Nothing,String}
    color::Union{Nothing,Vector{Float64}}
    falloff::Union{Nothing,Float64}
    distance::Union{Nothing,Float64}
    build::Union{Nothing,AbstractObject3D}
end

mutable struct _DAEPrimitive
    type::String
    material::Union{Nothing,String}
    inputs::_DAEObj{Tuple{String,Float64}}
    stride::Float64
    has_uv::Bool
    vcount::Union{Nothing,Vector{Float64}}
    p::Union{Nothing,Vector{Float64}}
end

mutable struct _DAEGeometryBuild
    geometry::BufferGeometry
    type::String
    material_keys::Vector{String}
    groups::Vector{NTuple{3,Int}}        # (first vertex, vertex count, material index), 0-based
    skin_indices::Vector{NTuple{4,Int}}  # 1-based, empty unless skinned
    skin_weights::Vector{NTuple{4,Float64}}
    parts::Union{Nothing,Vector{Tuple{BufferGeometry,UnitRange{Int}}}}
end

mutable struct _DAEGeometry
    name::Union{Nothing,String}
    sources::Dict{String,_DAESource}
    vertices::_DAEObj{String}
    primitives::Vector{_DAEPrimitive}
    skin::Union{Nothing,_DAESkinBuild}
    build::Union{Nothing,_DAEObj{_DAEGeometryBuild}}
end

struct _DAETransform
    type::String
    values::Vector{Float64}
end

struct _DAEInstance
    id::String
    materials::Dict{String,String}
    skeletons::Vector{String}
end

mutable struct _DAENode
    name::String
    type::Union{Nothing,String}
    id::String
    sid::Union{Nothing,String}
    matrix::Mat4{Float64}
    nodes::Vector{String}
    instance_cameras::Vector{String}
    instance_controllers::Vector{_DAEInstance}
    instance_lights::Vector{String}
    instance_geometries::Vector{_DAEInstance}
    instance_nodes::Vector{String}
    transforms::_DAEObj{String}
    transform_data::Dict{String,_DAETransform}
    transform_order::Vector{String}
    build::Union{Nothing,AbstractObject3D}
    building::Bool
    size::Int
end

mutable struct _DAEVisualScene
    name::String
    children::Vector{_DAENode}
    build::Union{Nothing,Group}
end

"""
    ColladaJoint

A joint of a COLLADA kinematics model: the `<revolute>` or `<prismatic>`
element of a `<joint>`, as three.js r186
`ColladaParser.parseKinematicsJointParameter` reads it. Fields:

- `sid::Union{Nothing,String}`, `name::String`: that element's attributes
  (`name` is `""` when absent);
- `type::String`: `"revolute"` (values are angles in degrees) or
  `"prismatic"` (values are distances along the axis);
- `axis::Vec3{Float64}`: the `<axis>` as written, not normalised (a missing
  component is `NaN`, as three.js's `undefined` is in arithmetic);
- `limits::@NamedTuple{min::Float64, max::Float64}`: the `<limits>` `min` and
  `max` (both 0 without `<limits>`);
- `static::Bool`: `limits.min >= limits.max`, a joint that cannot move;
- `zero_position::Float64`: 0, the value the joint starts at;
- `middle_position::Float64`: `(limits.min + limits.max) / 2`.
"""
struct ColladaJoint
    sid::Union{Nothing,String}
    name::String
    type::String
    axis::Vec3{Float64}
    limits::@NamedTuple{min::Float64, max::Float64}
    static::Bool
    zero_position::Float64
    middle_position::Float64
end

# A transform child of a node as buildTransformList reads it: `values` are
# parseFloats of its text, a missing number being NaN.
struct _DAEKinTransform
    sid::Union{Nothing,String}
    type::String
    values::Vector{Float64}
end

# jointMap[jointIndex] of setupKinematics without its position.
struct _DAEJointBinding
    object::AbstractObject3D
    transforms::Vector{_DAEKinTransform}
    joint::ColladaJoint
end

"""
    ColladaKinematics

The kinematics of a COLLADA asset (the `kinematics` field of a
[`ColladaAsset`](@ref)), as three.js r186 `ColladaComposer.setupKinematics`
builds it from the first `<kinematics_model>` and the first
`<instance_kinematics_scene>`. Fields:

- `joints::Dict{String,Union{Nothing,ColladaJoint}}`: the model's joints by
  `sid` (`nothing` for an `<instance_joint>` of an undefined joint or a
  `<joint>` without `<revolute>`/`<prismatic>`), three.js `kinematics.joints`;
- `joint_names::Vector{String}`: their keys in JavaScript object key order.

Read and drive the joints bound to the visual scene with
[`collada_joint_value`](@ref) and [`collada_set_joint_value!`](@ref).
"""
struct ColladaKinematics
    joints::Dict{String,Union{Nothing,ColladaJoint}}
    joint_names::Vector{String}
    bindings::Dict{String,_DAEJointBinding}
    positions::Dict{String,Float64}
end

struct _DAEKinematicsModel
    joints::_DAEObj{Union{Nothing,ColladaJoint}}
end

# A bind_joint_axis: the sid it targets and the joint index from its axis param.
struct _DAEBindJointAxis
    target::String
    joint_index::String
end

mutable struct _DAEState
    doc::_XMLDoc
    base_path::String
    animations::_DAEObj{_DAEAnimation}
    clips::_DAEObj{_DAEClip}
    controllers::_DAEObj{_DAEController}
    images::_DAEObj{String}
    effects::_DAEObj{_DAEEffect}
    materials::_DAEObj{_DAEMaterial}
    cameras::_DAEObj{_DAECamera}
    lights::_DAEObj{_DAELight}
    geometries::_DAEObj{_DAEGeometry}
    nodes::_DAEObj{_DAENode}
    visual_scenes::_DAEObj{_DAEVisualScene}
    library_joints::_DAEObj{Union{Nothing,ColladaJoint}}
    kinematics_models::_DAEObj{_DAEKinematicsModel}
    kinematics_scenes::_DAEObj{Vector{_DAEBindJointAxis}}
    generated_ids::Int
    anonymous_animations::Int
    clip_list::Vector{AnimationClip}
    deferred::_DAEObj{_DAEObj{_DAEObj{_DAEComponent}}}
    transform_nodes::Dict{String,Dict{String,Group}}
    fallback::Union{Nothing,MeshBasicMaterial}
    images_decoded::Dict{String,Array{Float64,3}}
    objects::Int
    depth::Int
    work::Int
    # An image URL to its bytes, or nothing when it is not there; when this is
    # nothing images are files under base_path.
    image_bytes::Union{Nothing,Function}
    missing::Union{Nothing,_MissingTextures}   # missing_textures=:skip records, or nothing
end

function _dae_count!(st::_DAEState, n::Int)
    st.objects += n
    st.objects <= _DAE_MAX_OBJECTS ||
        _dae_error("the scene would have more than $_DAE_MAX_OBJECTS objects")
    return nothing
end

function _dae_work!(st::_DAEState, n::Int)
    st.work += n
    st.work <= _DAE_MAX_WORK ||
        _dae_error("building the scene needs more than $_DAE_MAX_WORK steps")
    return nothing
end

# ------------------------------ parsing ------------------------------
# ColladaParser.js: each function is named after the one it follows.

# parseSource (ColladaParser.js:1253-1293).
function _dae_parse_source(doc::_XMLDoc, node::Int)
    array = Float64[]
    names = String[]
    is_names = false
    stride = 3.0
    for c in _xml_children(doc, node)
        doc.kind[c] == _XML_ELEMENT || continue
        tag = _dae_tag(doc, c)
        if tag == "float_array"
            array = _dae_floats(doc, c)
            names = String[]
            is_names = false
        elseif tag == "Name_array"
            names = _dae_strings(doc, c)
            array = Float64[]
            is_names = true
        elseif tag == "technique_common"
            accessor = _xml_first_child_element(doc, c, "accessor")
            if accessor != 0
                value = _xml_attr(doc, accessor, "stride")
                # parseInt(null) makes the stride NaN; COLLADA 1.4.1 defaults it to 1.
                stride = value === nothing ? 1.0 : _js_parse_int(value; auto_hex=true)
            end
        end
    end
    return _DAESource(array, names, is_names, stride)
end

function _dae_input_map(doc::_XMLDoc, node::Int, what::String)
    inputs = _DAEObj{String}()
    for c in _xml_children(doc, node)
        (doc.kind[c] == _XML_ELEMENT && _dae_tag(doc, c) == "input") || continue
        _dae_set!(inputs, _dae_key(_xml_attr(doc, c, "semantic")),
                  _dae_ref(_xml_attr(doc, c, "source"), "an input of $what"))
    end
    return inputs
end

# parseAnimationChannel (ColladaParser.js:341-394): SID addressing syntax.
function _dae_parse_channel(doc::_XMLDoc, node::Int)
    target = _xml_attr(doc, node, "target")
    target === nothing && _dae_error("an animation channel has no target")
    slash = findfirst('/', target)
    slash === nothing && _dae_error("animation channel target \"$target\" has no SID")
    id = target[1:prevind(target, slash)]
    rest = target[nextind(target, slash):end]
    slash2 = findfirst('/', rest)
    sid = slash2 === nothing ? rest : rest[1:prevind(rest, slash2)]
    array_syntax = occursin('(', sid)
    member = nothing
    indices = nothing
    if occursin('.', sid)
        parts = split(sid, '.')
        sid = String(parts[1])
        member = String(parts[2])
    elseif array_syntax
        parts = split(sid, '(')
        sid = String(parts[1])
        indices = Float64[_js_parse_int(replace(parts[k], ")" => ""; count=1); auto_hex=true)
                   for k in 2:length(parts)]
    end
    sampler = _dae_ref(_xml_attr(doc, node, "source"), "animation channel $target")
    return _DAEChannel(id, sid, member, array_syntax, indices, sampler)
end

# parseAnimation (ColladaParser.js:256-311).
function _dae_parse_animation!(st::_DAEState, node::Int)
    doc = st.doc
    data = _DAEAnimation(Dict{String,_DAESource}(), Dict{String,_DAEObj{String}}(),
                         _DAEObj{_DAEChannel}(), nothing)
    has_children = false
    for c in _xml_children(doc, node)
        doc.kind[c] == _XML_ELEMENT || continue
        tag = _dae_tag(doc, c)
        if tag == "source"
            data.sources[_dae_key(_xml_attr(doc, c, "id"))] = _dae_parse_source(doc, c)
        elseif tag == "sampler"
            data.samplers[_dae_key(_xml_attr(doc, c, "id"))] = _dae_input_map(doc, c, "a sampler")
        elseif tag == "channel"
            _dae_set!(data.channels, _dae_key(_xml_attr(doc, c, "target")), _dae_parse_channel(doc, c))
        elseif tag == "animation"
            _dae_parse_animation!(st, c)
            has_children = true
        end
    end
    if !has_children
        id = _xml_attr(doc, node, "id")
        if id === nothing || isempty(id)
            # MathUtils.generateUUID(): a key no element id can equal (XML
            # names cannot contain a NUL character).
            st.anonymous_animations += 1
            id = "\0animation$(st.anonymous_animations)"
        end
        _dae_set!(st.animations, id, data)
    end
    return nothing
end

# parseAnimationClip (ColladaParser.js:398-425).
function _dae_parse_clip!(st::_DAEState, node::Int)
    doc = st.doc
    id = _xml_attr(doc, node, "id")
    attr_float(name) = (v = _xml_attr(doc, node, name); v === nothing || isempty(v) ? 0.0 : _js_parse_float(v))
    clip = _DAEClip(id === nothing || isempty(id) ? "default" : id, attr_float("start"),
                    attr_float("end"), String[], nothing)
    for c in _xml_children(doc, node)
        (doc.kind[c] == _XML_ELEMENT && _dae_tag(doc, c) == "instance_animation") || continue
        push!(clip.animations, _dae_ref(_xml_attr(doc, c, "url"), "an instance_animation"))
    end
    _dae_set!(st.clips, _dae_key(id), clip)
    return nothing
end

# parseController, parseSkin, parseJoints, parseVertexWeights
# (ColladaParser.js:429-562).
function _dae_parse_controller!(st::_DAEState, node::Int)
    doc = st.doc
    controller = _DAEController(nothing, nothing, false, nothing)
    for c in _xml_children(doc, node)
        doc.kind[c] == _XML_ELEMENT || continue
        tag = _dae_tag(doc, c)
        (tag == "skin" || tag == "morph") || continue
        controller.id = _dae_ref(_xml_attr(doc, c, "source"), "a controller $tag")
        tag == "skin" || continue
        skin = _DAESkinData(nothing, Dict{String,_DAESource}(), nothing, nothing, nothing, nothing)
        for s in _xml_children(doc, c)
            doc.kind[s] == _XML_ELEMENT || continue
            stag = _dae_tag(doc, s)
            if stag == "bind_shape_matrix"
                skin.bind_shape = _dae_floats(doc, s)
            elseif stag == "source"
                skin.sources[_dae_key(_xml_attr(doc, s, "id"))] = _dae_parse_source(doc, s)
            elseif stag == "joints"
                skin.joints = _dae_input_map(doc, s, "the skin joints")
            elseif stag == "vertex_weights"
                inputs = _DAEObj{Tuple{String,Float64}}()
                skin.vcount = nothing
                skin.v = nothing
                for w in _xml_children(doc, s)
                    doc.kind[w] == _XML_ELEMENT || continue
                    wtag = _dae_tag(doc, w)
                    if wtag == "input"
                        _dae_set!(inputs, _dae_key(_xml_attr(doc, w, "semantic")),
                                  (_dae_ref(_xml_attr(doc, w, "source"), "a vertex_weights input"),
                                   _dae_attr_int(doc, w, "offset")))
                    elseif wtag == "vcount"
                        skin.vcount = _dae_ints(doc, w)
                    elseif wtag == "v"
                        skin.v = _dae_ints(doc, w)
                    end
                end
                skin.weight_inputs = inputs
            end
        end
        controller.skin = skin
    end
    _dae_set!(st.controllers, _dae_key(_xml_attr(doc, node, "id")), controller)
    return nothing
end

# parseImage (ColladaParser.js:566-574).
function _dae_parse_image!(st::_DAEState, node::Int)
    init = _xml_first_child_element(st.doc, node, "init_from")
    init == 0 && _dae_error("image \"$(_dae_key(_xml_attr(st.doc, node, "id")))\" has no init_from")
    _dae_set!(st.images, _dae_key(_xml_attr(st.doc, node, "id")), _dae_text(st.doc, init))
    return nothing
end

# parseEffectParameterTexture and its extra technique (ColladaParser.js:811-903).
function _dae_parse_texture(doc::_XMLDoc, node::Int)
    technique = _DAEObj{Float64}()
    for e in _xml_children(doc, node)
        (doc.kind[e] == _XML_ELEMENT && _dae_tag(doc, e) == "extra") || continue
        for t in _xml_children(doc, e)
            (doc.kind[t] == _XML_ELEMENT && _dae_tag(doc, t) == "technique") || continue
            for p in _xml_children(doc, t)
                doc.kind[p] == _XML_ELEMENT || continue
                tag = _dae_tag(doc, p)
                if tag in ("repeatU", "repeatV", "offsetU", "offsetV")
                    _dae_set!(technique, tag, _js_parse_float(_dae_text(doc, p)))
                elseif tag == "wrapU" || tag == "wrapV"
                    text = uppercase(_dae_text(doc, p))
                    _dae_set!(technique, tag, text == "TRUE" ? 1.0 : text == "FALSE" ? 0.0 :
                                              _js_parse_int(_dae_text(doc, p); auto_hex=true))
                end
            end
        end
    end
    return _DAETexRef(_dae_key(_xml_attr(doc, node, "texture")), technique)
end

# parseEffectParameter (ColladaParser.js:779-809).
function _dae_parse_parameter(doc::_XMLDoc, node::Int, opaque::String)
    color = nothing
    value = nothing
    texture = nothing
    for c in _xml_children(doc, node)
        doc.kind[c] == _XML_ELEMENT || continue
        tag = _dae_tag(doc, c)
        if tag == "color"
            color = _dae_floats(doc, c)
        elseif tag == "float"
            value = _js_parse_float(_dae_text(doc, c))
        elseif tag == "texture"
            texture = _dae_parse_texture(doc, c)
        end
    end
    return _DAEParam(color, value, texture, opaque)
end

# parseEffectExtra / parseEffectExtraTechnique (ColladaParser.js:905-979).
function _dae_parse_effect_extra!(effect::_DAEEffect, doc::_XMLDoc, node::Int)
    found = false
    double_sided = nothing
    has_bump = false
    bump = nothing
    for t in _xml_children(doc, node)
        (doc.kind[t] == _XML_ELEMENT && _dae_tag(doc, t) == "technique") || continue
        # data.technique = ...: the last technique replaces the others.
        found = true
        double_sided = nothing
        has_bump = false
        bump = nothing
        for p in _xml_children(doc, t)
            doc.kind[p] == _XML_ELEMENT || continue
            tag = _dae_tag(doc, p)
            if tag == "double_sided"
                double_sided = _js_parse_int(_dae_text(doc, p); auto_hex=true)
            elseif tag == "bump"
                # parseEffectExtraTechniqueBump: the last <texture> child.
                has_bump = true
                bump = nothing
                for q in _xml_children(doc, p)
                    (doc.kind[q] == _XML_ELEMENT && _dae_tag(doc, q) == "texture") || continue
                    bump = _dae_parse_texture(doc, q)
                end
            end
        end
    end
    # technique.extra = parseEffectExtra(child): a later <extra> without a
    # technique clears the earlier one's values.
    effect.double_sided = found ? double_sided : nothing
    effect.has_bump = found && has_bump
    effect.bump = found ? bump : nothing
    return nothing
end

# parseEffect, parseEffectProfileCOMMON, parseEffectNewparam, parseEffectSurface,
# parseEffectSampler, parseEffectTechnique, parseEffectParameters
# (ColladaParser.js:578-777).
function _dae_parse_effect!(st::_DAEState, node::Int)
    doc = st.doc
    effect = _DAEEffect(false, Dict{String,Union{Nothing,String}}(),
                        Dict{String,Union{Nothing,String}}(), false, nothing, nothing,
                        nothing, false, nothing)
    for profile in _xml_children(doc, node)
        (doc.kind[profile] == _XML_ELEMENT && _dae_tag(doc, profile) == "profile_COMMON") || continue
        # data.profile = ...: the last profile_COMMON replaces the others.
        effect.has_profile = true
        empty!(effect.surfaces)
        empty!(effect.samplers)
        effect.has_technique = false
        effect.type = nothing
        effect.parameters = nothing
        effect.double_sided = nothing
        effect.has_bump = false
        effect.bump = nothing
        for c in _xml_children(doc, profile)
            doc.kind[c] == _XML_ELEMENT || continue
            tag = _dae_tag(doc, c)
            if tag == "newparam"
                sid = _dae_key(_xml_attr(doc, c, "sid"))
                for p in _xml_children(doc, c)
                    doc.kind[p] == _XML_ELEMENT || continue
                    ptag = _dae_tag(doc, p)
                    (ptag == "surface" || ptag == "sampler2D") || continue
                    field = ptag == "surface" ? "init_from" : "source"
                    value = nothing
                    for q in _xml_children(doc, p)
                        (doc.kind[q] == _XML_ELEMENT && _dae_tag(doc, q) == field) || continue
                        value = _dae_text(doc, q)
                    end
                    (ptag == "surface" ? effect.surfaces : effect.samplers)[sid] = value
                end
            elseif tag == "technique"
                effect.has_technique = true
                effect.type = nothing
                effect.parameters = nothing
                effect.double_sided = nothing
                effect.has_bump = false
                effect.bump = nothing
                for t in _xml_children(doc, c)
                    doc.kind[t] == _XML_ELEMENT || continue
                    ttag = _dae_tag(doc, t)
                    if ttag in ("constant", "lambert", "blinn", "phong")
                        effect.type = ttag
                        params = _DAEObj{_DAEParam}()
                        for p in _xml_children(doc, t)
                            doc.kind[p] == _XML_ELEMENT || continue
                            ptag = _dae_tag(doc, p)
                            if ptag in ("emission", "diffuse", "specular", "bump", "ambient",
                                        "shininess", "transparency")
                                _dae_set!(params, ptag, _dae_parse_parameter(doc, p, ""))
                            elseif ptag == "transparent"
                                opaque = _xml_attr(doc, p, "opaque")
                                _dae_set!(params, ptag, _dae_parse_parameter(
                                    doc, p, opaque === nothing ? "A_ONE" : opaque))
                            end
                        end
                        effect.parameters = params
                    elseif ttag == "extra"
                        _dae_parse_effect_extra!(effect, doc, t)
                    end
                end
            end
        end
    end
    _dae_set!(st.effects, _dae_key(_xml_attr(doc, node, "id")), effect)
    return nothing
end

# parseMaterial (ColladaParser.js:983-1007).
function _dae_parse_material!(st::_DAEState, node::Int)
    doc = st.doc
    name = _xml_attr(doc, node, "name")
    material = _DAEMaterial(nothing, nothing, name === nothing ? "" : name)
    for c in _xml_children(doc, node)
        (doc.kind[c] == _XML_ELEMENT && _dae_tag(doc, c) == "instance_effect") || continue
        material.url = _dae_ref(_xml_attr(doc, c, "url"), "an instance_effect")
    end
    _dae_set!(st.materials, _dae_key(_xml_attr(doc, node, "id")), material)
    return nothing
end

# parseCamera, parseCameraOptics, parseCameraTechnique, parseCameraParameters
# (ColladaParser.js:1011-1108).
function _dae_parse_camera!(st::_DAEState, node::Int)
    doc = st.doc
    name = _xml_attr(doc, node, "name")
    camera = _DAECamera(name === nothing ? "" : name, false, nothing, Dict{String,Float64}(), nothing)
    for c in _xml_children(doc, node)
        (doc.kind[c] == _XML_ELEMENT && _dae_tag(doc, c) == "optics") || continue
        camera.has_optics = true
        camera.technique = nothing
        empty!(camera.parameters)
        common = _xml_first_child_element(doc, c, "technique_common")
        common == 0 && continue
        for t in _xml_children(doc, common)
            doc.kind[t] == _XML_ELEMENT || continue
            ttag = _dae_tag(doc, t)
            (ttag == "perspective" || ttag == "orthographic") || continue
            camera.technique = ttag
            empty!(camera.parameters)
            for p in _xml_children(doc, t)
                doc.kind[p] == _XML_ELEMENT || continue
                ptag = _dae_tag(doc, p)
                ptag in ("xfov", "yfov", "xmag", "ymag", "znear", "zfar", "aspect_ratio") || continue
                camera.parameters[ptag] = _js_parse_float(_dae_text(doc, p))
            end
        end
    end
    _dae_set!(st.cameras, _dae_key(_xml_attr(doc, node, "id")), camera)
    return nothing
end

# parseLight, parseLightTechnique, parseLightParameters (ColladaParser.js:1112-1198).
function _dae_parse_light!(st::_DAEState, node::Int)
    doc = st.doc
    light = _DAELight(nothing, nothing, nothing, nothing, nothing)
    for c in _xml_children(doc, node)
        (doc.kind[c] == _XML_ELEMENT && _dae_tag(doc, c) == "technique_common") || continue
        light = _DAELight(nothing, nothing, nothing, nothing, nothing)
        for t in _xml_children(doc, c)
            doc.kind[t] == _XML_ELEMENT || continue
            ttag = _dae_tag(doc, t)
            ttag in ("directional", "point", "spot", "ambient") || continue
            light.technique = ttag
            light.color = nothing
            light.falloff = nothing
            light.distance = nothing
            for p in _xml_children(doc, t)
                doc.kind[p] == _XML_ELEMENT || continue
                ptag = _dae_tag(doc, p)
                if ptag == "color"
                    light.color = _dae_floats(doc, p)
                elseif ptag == "falloff_angle"
                    light.falloff = _js_parse_float(_dae_text(doc, p))
                elseif ptag == "quadratic_attenuation"
                    f = _js_parse_float(_dae_text(doc, p))
                    light.distance = _dae_truthy(f) ? sqrt(1 / f) : 0.0
                end
            end
        end
    end
    _dae_set!(st.lights, _dae_key(_xml_attr(doc, node, "id")), light)
    return nothing
end

# parseGeometryPrimitive (ColladaParser.js:1313-1363). Each <p> of a
# <polygons> element is one polygon (COLLADA 1.4.1 section 8): three.js keeps
# only the last <p> and so drops the other polygons.
function _dae_parse_primitive(doc::_XMLDoc, node::Int, label::String)
    type = _dae_tag(doc, node)
    prim = _DAEPrimitive(type, _xml_attr(doc, node, "material"), _DAEObj{Tuple{String,Float64}}(),
                         0.0, false, nothing, nothing)
    polygons = Vector{Float64}[]
    for c in _xml_children(doc, node)
        doc.kind[c] == _XML_ELEMENT || continue
        tag = _dae_tag(doc, c)
        if tag == "input"
            semantic = _xml_attr(doc, c, "semantic")
            offset = _dae_attr_int(doc, c, "offset")
            set = _dae_attr_int(doc, c, "set")
            name = _dae_key(semantic)
            set > 0 && (name *= _fmt_number(set))
            _dae_set!(prim.inputs, name, (_dae_ref(_xml_attr(doc, c, "source"), "an input of $label"), offset))
            # Math.max(stride, offset + 1): NaN once any offset is NaN.
            prim.stride = (isnan(prim.stride) || isnan(offset)) ? NaN : max(prim.stride, offset + 1)
            semantic == "TEXCOORD" && (prim.has_uv = true)
        elseif tag == "vcount"
            prim.vcount = _dae_ints(doc, c)
        elseif tag == "p"
            prim.p = _dae_ints(doc, c)
            type == "polygons" && push!(polygons, prim.p)
        end
    end
    if type == "polygons"
        isempty(polygons) && _dae_error("$label <polygons> has no <p> element")
        prim.p = reduce(vcat, polygons)
        prim.vcount = [length(q) / prim.stride for q in polygons]
    end
    return prim
end

# parseGeometry and parseGeometryVertices (ColladaParser.js:1202-1311).
function _dae_parse_geometry!(st::_DAEState, node::Int)
    doc = st.doc
    id = _xml_attr(doc, node, "id")
    mesh = _xml_first_child_element(doc, node, "mesh")
    # convex_mesh, spline and brep are not read: the geometry is not registered.
    mesh == 0 && return nothing
    label = "geometry \"$(_dae_key(id))\""
    geometry = _DAEGeometry(_xml_attr(doc, node, "name"), Dict{String,_DAESource}(),
                            _DAEObj{String}(), _DAEPrimitive[], nothing, nothing)
    for c in _xml_children(doc, mesh)
        doc.kind[c] == _XML_ELEMENT || continue
        tag = _dae_tag(doc, c)
        if tag == "source"
            geometry.sources[_dae_key(_xml_attr(doc, c, "id"))] = _dae_parse_source(doc, c)
        elseif tag == "vertices"
            vertices = _DAEObj{String}()
            for v in _xml_children(doc, c)
                doc.kind[v] == _XML_ELEMENT || continue
                _dae_set!(vertices, _dae_key(_xml_attr(doc, v, "semantic")),
                          _dae_ref(_xml_attr(doc, v, "source"), "a vertices input of $label"))
            end
            geometry.vertices = vertices
        elseif tag in ("polygons", "lines", "linestrips", "polylist", "triangles")
            push!(geometry.primitives, _dae_parse_primitive(doc, c, label))
        end
    end
    _dae_set!(st.geometries, _dae_key(id), geometry)
    return nothing
end

function _dae_transform_values(doc::_XMLDoc, node::Int, n::Int, label::String)
    values = _dae_floats(doc, node)
    length(values) >= n && all(isfinite, view(values, 1:n)) ||
        _dae_error("$label <$(_dae_tag(doc, node))> needs $n finite numbers")
    return values
end

# parseNodeInstance (ColladaParser.js:1902-1944).
function _dae_parse_instance(doc::_XMLDoc, node::Int, label::String)
    materials = Dict{String,String}()
    skeletons = String[]
    for c in _xml_children(doc, node)
        doc.kind[c] == _XML_ELEMENT || continue
        tag = _dae_tag(doc, c)
        if tag == "bind_material"
            for m in _xml_descendants(doc, c, "instance_material")
                materials[_dae_key(_xml_attr(doc, m, "symbol"))] =
                    _dae_ref(_xml_attr(doc, m, "target"), "an instance_material of $label")
            end
        elseif tag == "skeleton"
            push!(skeletons, _dae_ref(_dae_text(doc, c), "a skeleton"))
        end
    end
    return _DAEInstance(_dae_ref(_xml_attr(doc, node, "url"), "an instance in $label"),
                        materials, skeletons)
end

# parseNode (ColladaParser.js:1764-1900).
function _dae_parse_node!(st::_DAEState, node::Int)
    doc = st.doc
    name = _xml_attr(doc, node, "name")
    id = _dae_key(_xml_attr(doc, node, "id"))
    label = "node \"$id\""
    data = _DAENode(name === nothing ? "" : name, _xml_attr(doc, node, "type"), id,
                    _xml_attr(doc, node, "sid"), Mat4(), String[], String[], _DAEInstance[],
                    String[], _DAEInstance[], String[], _DAEObj{String}(),
                    Dict{String,_DAETransform}(), String[], nothing, false, 0)
    for c in _xml_children(doc, node)
        doc.kind[c] == _XML_ELEMENT || continue
        tag = _dae_tag(doc, c)
        if tag == "node"
            push!(data.nodes, _dae_key(_xml_attr(doc, c, "id")))
            _dae_parse_node!(st, c)
        elseif tag == "instance_camera"
            push!(data.instance_cameras, _dae_ref(_xml_attr(doc, c, "url"), "an instance_camera in $label"))
        elseif tag == "instance_controller"
            push!(data.instance_controllers, _dae_parse_instance(doc, c, label))
        elseif tag == "instance_light"
            push!(data.instance_lights, _dae_ref(_xml_attr(doc, c, "url"), "an instance_light in $label"))
        elseif tag == "instance_geometry"
            push!(data.instance_geometries, _dae_parse_instance(doc, c, label))
        elseif tag == "instance_node"
            push!(data.instance_nodes, _dae_ref(_xml_attr(doc, c, "url"), "an instance_node in $label"))
        elseif tag in ("matrix", "translate", "rotate", "scale")
            n = tag == "matrix" ? 16 : tag == "rotate" ? 4 : 3
            values = _dae_transform_values(doc, c, n, label)
            m = tag == "matrix" ? _dae_rows(values, 0, "$label matrix") :
                tag == "translate" ? _dae_translation(values[1], values[2], values[3]) :
                tag == "scale" ? _dae_scaling(values[1], values[2], values[3]) :
                _dae_rotation(values[1], values[2], values[3], values[4] * _DAE_DEG2RAD)
            data.matrix = data.matrix * m
            sid = _dae_key(_xml_attr(doc, c, "sid"))
            _dae_set!(data.transforms, sid, tag)
            data.transform_data[sid] = _DAETransform(tag, values)
            push!(data.transform_order, sid)
        end
    end
    if _dae_get(st.nodes, id) === nothing
        _dae_set!(st.nodes, id, data)
    end
    return data
end

# parseVisualScene and prepareNodes (ColladaParser.js:1744-1762, 1948-1967).
function _dae_parse_visual_scene!(st::_DAEState, node::Int)
    doc = st.doc
    for element in _xml_descendants(doc, node, "node")
        _xml_has_attr(doc, element, "id") && continue
        _xml_set_attr!(doc, element, "id", "three_default_$(st.generated_ids)")
        st.generated_ids += 1
    end
    name = _xml_attr(doc, node, "name")
    scene = _DAEVisualScene(name === nothing ? "" : name, _DAENode[], nothing)
    for c in _xml_child_elements(doc, node, "node")
        push!(scene.children, _dae_parse_node!(st, c))
    end
    _dae_set!(st.visual_scenes, _dae_key(_xml_attr(doc, node, "id")), scene)
    return nothing
end

# parseKinematicsJointParameter (ColladaParser.js:1454-1508).
function _dae_parse_joint_parameter(doc::_XMLDoc, node::Int)
    axis = Vec3(0.0, 0.0, 0.0)
    lo = 0.0
    hi = 0.0
    for c in _xml_children(doc, node)
        doc.kind[c] == _XML_ELEMENT || continue
        tag = _dae_tag(doc, c)
        if tag == "axis"
            # Vector3.fromArray: a component past the array is undefined (NaN).
            a = _dae_floats(doc, c)
            at(i) = i <= length(a) ? a[i] : NaN
            axis = Vec3(at(1), at(2), at(3))
        elseif tag == "limits"
            max_node = _xml_descendants(doc, c, "max"; first_only=true)
            min_node = _xml_descendants(doc, c, "min"; first_only=true)
            (isempty(max_node) || isempty(min_node)) &&
                _dae_error("joint limits need both <min> and <max>")
            hi = _js_parse_float(_dae_text(doc, max_node[1]))
            lo = _js_parse_float(_dae_text(doc, min_node[1]))
        end
    end
    name = _xml_attr(doc, node, "name")
    return ColladaJoint(_xml_attr(doc, node, "sid"), name === nothing ? "" : name, _dae_tag(doc, node),
                        axis, (min=lo, max=hi), lo >= hi, 0.0, (lo + hi) / 2.0)
end

# parseKinematicsJoint (ColladaParser.js:1429-1452): the last <prismatic> or
# <revolute>, or nothing (undefined).
function _dae_parse_kinematics_joint(doc::_XMLDoc, node::Int)
    joint = nothing
    for c in _xml_children(doc, node)
        doc.kind[c] == _XML_ELEMENT || continue
        tag = _dae_tag(doc, c)
        (tag == "prismatic" || tag == "revolute") && (joint = _dae_parse_joint_parameter(doc, c))
    end
    return joint
end

# parseLibraryJoint (ColladaParser.js:1367-1371).
function _dae_parse_library_joint!(st::_DAEState, node::Int)
    _dae_set!(st.library_joints, _dae_key(_xml_attr(st.doc, node, "id")),
              _dae_parse_kinematics_joint(st.doc, node))
    return nothing
end

# parseKinematicsLink and parseKinematicsAttachment (ColladaParser.js:1510-1577):
# their transforms are never used, so only what makes three.js throw is
# checked (an attachment_full without a joint attribute).
function _dae_check_kinematics_link(doc::_XMLDoc, node::Int)
    for c in _xml_children(doc, node)
        (doc.kind[c] == _XML_ELEMENT && _dae_tag(doc, c) == "attachment_full") || continue
        _xml_attr(doc, c, "joint") === nothing && _dae_error("a kinematics attachment_full has no joint")
        for l in _xml_children(doc, c)
            (doc.kind[l] == _XML_ELEMENT && _dae_tag(doc, l) == "link") && _dae_check_kinematics_link(doc, l)
        end
    end
    return nothing
end

# parseKinematicsModel and parseKinematicsTechniqueCommon (ColladaParser.js:1373-1427).
function _dae_parse_kinematics_model!(st::_DAEState, node::Int)
    doc = st.doc
    joints = _DAEObj{Union{Nothing,ColladaJoint}}()
    for t in _xml_children(doc, node)
        (doc.kind[t] == _XML_ELEMENT && _dae_tag(doc, t) == "technique_common") || continue
        for c in _xml_children(doc, t)
            doc.kind[c] == _XML_ELEMENT || continue
            tag = _dae_tag(doc, c)
            if tag == "joint"
                _dae_set!(joints, _dae_key(_xml_attr(doc, c, "sid")), _dae_parse_kinematics_joint(doc, c))
            elseif tag == "instance_joint"
                url = _dae_ref(_xml_attr(doc, c, "url"), "an instance_joint")
                _dae_set!(joints, _dae_key(_xml_attr(doc, c, "sid")), _dae_get(st.library_joints, url))
            elseif tag == "link"
                _dae_check_kinematics_link(doc, c)
            end
        end
    end
    _dae_set!(st.kinematics_models, _dae_key(_xml_attr(doc, node, "id")), _DAEKinematicsModel(joints))
    return nothing
end

# The joint index of a bind_joint_axis axis param (ColladaParser.js:1727-1732):
# the text after the last "inst_", before the first "axis", without its last
# UTF-16 code unit.
function _dae_joint_index(text::String)
    r = findlast("inst_", text)
    s = r === nothing ? text : text[nextind(text, last(r)):end]
    r = findfirst("axis", s)
    r === nothing || (s = s[1:prevind(s, first(r))])
    isempty(s) && return ""
    c = s[end]
    UInt32(c) > 0xffff &&
        _dae_error("the joint index of axis \"$text\" would end in half a UTF-16 surrogate pair")
    return s[1:prevind(s, lastindex(s))]
end

# parseKinematicsScene and parseKinematicsBindJointAxis (ColladaParser.js:1687-1742).
function _dae_parse_kinematics_scene!(st::_DAEState, node::Int)
    doc = st.doc
    axes = _DAEBindJointAxis[]
    for c in _xml_children(doc, node)
        (doc.kind[c] == _XML_ELEMENT && _dae_tag(doc, c) == "bind_joint_axis") || continue
        target = _xml_attr(doc, c, "target")
        target === nothing && _dae_error("a bind_joint_axis has no target")
        slash = findlast('/', target)
        slash === nothing || (target = target[nextind(target, slash):end])
        # jointIndex stays undefined without an <axis>: the key "undefined".
        joint_index = "undefined"
        for a in _xml_children(doc, c)
            (doc.kind[a] == _XML_ELEMENT && _dae_tag(doc, a) == "axis") || continue
            param = _xml_descendants(doc, a, "param"; first_only=true)
            isempty(param) && _dae_error("the axis of bind_joint_axis \"$target\" has no <param>")
            joint_index = _dae_joint_index(_dae_text(doc, param[1]))
        end
        push!(axes, _DAEBindJointAxis(target, joint_index))
    end
    _dae_set!(st.kinematics_scenes, _dae_ref(_xml_attr(doc, node, "url"), "instance_kinematics_scene"), axes)
    return nothing
end

# parseLibrary (ColladaParser.js:236-252).
function _dae_parse_library!(f, st::_DAEState, collada::Int, library::String, element::String)
    lib = _xml_first_child_element(st.doc, collada, library)
    lib == 0 && return nothing
    for c in _xml_child_elements(st.doc, lib, element)
        try
            f(st, c)
        catch err
            # Number-parsing errors come without the loader's context.
            (err isa ArgumentError && !startswith(err.msg, _DAE_CONTEXT)) || rethrow()
            id = _xml_has_attr(st.doc, c, "id") ? " \"$(_xml_attr(st.doc, c, "id"))\"" : ""
            _dae_error("<$element>$id: $(err.msg)")
        end
    end
    return nothing
end

# ------------------------------ composing ------------------------------
# ColladaComposer.js: each function is named after the one it follows.

# buildSkin (ColladaComposer.js:980-1092).
function _dae_build_skin(skin::_DAESkinData, label::String)
    inputs = skin.weight_inputs
    inputs === nothing && _dae_error("$label has no vertex_weights")
    joint_input = _dae_get(inputs, "JOINT")
    weight_input = _dae_get(inputs, "WEIGHT")
    (joint_input === nothing || weight_input === nothing) &&
        _dae_error("$label vertex_weights need JOINT and WEIGHT inputs")
    joint_offset = _dae_int(joint_input[2], "$label JOINT offset")
    weight_offset = _dae_int(weight_input[2], "$label WEIGHT offset")
    skin.joints === nothing && _dae_error("$label has no joints")
    joint_id = _dae_get(skin.joints, "JOINT")
    joint_source = get(skin.sources, joint_id === nothing ? "undefined" : joint_id, nothing)
    joint_source === nothing && _dae_error("$label joints refer to a JOINT source that is not defined")
    weight_source = get(skin.sources, weight_input[1], nothing)
    weight_source === nothing && _dae_error("$label WEIGHT source \"$(weight_input[1])\" is not defined")
    weights = _dae_float_array(weight_source, "$label WEIGHT source")
    vcount = skin.vcount
    vcount === nothing && _dae_error("$label vertex_weights have no vcount")
    v = skin.v
    indices = Vector{Float64}(undef, 4 * length(vcount))
    out_weights = Vector{Float64}(undef, 4 * length(vcount))
    buffer_index = Float64[]
    buffer_weight = Float64[]
    stride = 0
    for (k, jc) in enumerate(vcount)
        count = _dae_int(jc, "$label vcount entry")
        count >= 0 || _dae_error("$label vcount entry $count is negative")
        empty!(buffer_index)
        empty!(buffer_weight)
        for _ in 1:count
            v === nothing && _dae_error("$label vertex_weights have no <v>")
            j = stride + joint_offset
            w = stride + weight_offset
            (0 <= j < length(v) && 0 <= w < length(v)) ||
                _dae_error("$label <v> ends before the weights of vertex $(k - 1)")
            weight_id = v[w + 1]
            (isinteger(weight_id) && 0 <= weight_id < length(weights)) ||
                _dae_error("$label weight index $(_fmt_number(weight_id)) is outside the " *
                           "$(length(weights)) weights")
            weight = weights[Int(weight_id) + 1]
            isnan(weight) && _dae_error("$label weight $(Int(weight_id)) is not a number")
            # vertexSkinData.sort(descending) is stable: insert after equal weights.
            pos = length(buffer_weight) + 1
            while pos > 1 && buffer_weight[pos - 1] < weight
                pos -= 1
            end
            insert!(buffer_index, pos, v[j + 1])
            insert!(buffer_weight, pos, weight)
            stride += 2
        end
        for j in 1:4
            indices[4(k - 1) + j] = j <= length(buffer_index) ? buffer_index[j] : 0.0
            out_weights[4(k - 1) + j] = j <= length(buffer_weight) ? buffer_weight[j] : 0.0
        end
    end
    bind = skin.bind_shape === nothing ? Mat4() : _dae_rows(skin.bind_shape, 0, "$label bind_shape_matrix")
    names = Union{Nothing,String}[]
    inverses = Mat4{Float64}[]
    njoints = joint_source.is_names ? length(joint_source.names) : length(joint_source.array)
    if njoints > 0
        inverse_id = _dae_get(skin.joints, "INV_BIND_MATRIX")
        inverse_source = get(skin.sources, inverse_id === nothing ? "undefined" : inverse_id, nothing)
        inverse_source === nothing && _dae_error("$label joints refer to an INV_BIND_MATRIX source that is not defined")
        inverse_array = _dae_float_array(inverse_source, "$label INV_BIND_MATRIX source")
        inverse_stride = _dae_stride(inverse_source.stride, "$label INV_BIND_MATRIX source")
        for i in 1:njoints
            # A joint name that is a number never equals a bone name.
            push!(names, joint_source.is_names ? joint_source.names[i] : nothing)
            push!(inverses, _dae_rows(inverse_array, (i - 1) * inverse_stride,
                                      "$label inverse bind matrix $(i - 1)"))
        end
    end
    return _DAESkinBuild(indices, out_weights, bind, names, inverses)
end

# getController / buildController (ColladaComposer.js:957-978, 1094-1098).
function _dae_build_controller!(st::_DAEState, key::String, controller::_DAEController)
    controller.built = true
    controller.build = nothing
    skin = controller.skin
    skin === nothing && return nothing
    geometry = _dae_get(st.geometries, controller.id === nothing ? "undefined" : controller.id)
    geometry === nothing &&
        _dae_error("controller \"$key\" skins geometry \"$(controller.id)\", which is not defined")
    build = _dae_build_skin(skin, "controller \"$key\" skin")
    geometry.skin = build
    controller.build = build
    return build
end

function _dae_get_controller(st::_DAEState, id::String)
    controller = _dae_get(st.controllers, id)
    controller === nothing && _dae_error("instance_controller refers to controller \"$id\", which is not defined")
    controller.built || _dae_build_controller!(st, id, controller)
    return controller
end

# getImage (ColladaComposer.js:1109-1123): nothing for an unknown image.
_dae_get_image(st::_DAEState, id::String) = _dae_get(st.images, id)

# An init_from URI as a path: a file:// scheme is dropped and %XX escapes are
# decoded, as a browser does when it requests the URL.
function _dae_uri_path(uri::String)
    s = startswith(uri, "file://") ? uri[8:end] : uri
    occursin('%', s) || return s
    bytes = codeunits(s)
    out = UInt8[]
    i = 1
    while i <= length(bytes)
        b = bytes[i]
        if b == UInt8('%') && i + 2 <= length(bytes)
            hex = tryparse(UInt8, String(bytes[(i + 1):(i + 2)]); base=16)
            if hex !== nothing
                push!(out, hex)
                i += 3
                continue
            end
        end
        push!(out, b)
        i += 1
    end
    decoded = String(out)
    isvalid(decoded) || _dae_error("image path \"$uri\" decodes to invalid UTF-8")
    return decoded
end

# getTextureLoader (ColladaComposer.js:1139-1159) and TextureLoader/TGALoader
# load: the image file is read and decoded when the material is built.
# With missing_textures=:skip an image that is not there is nothing (three.js's
# TextureLoader fails and the texture stays empty), recorded for `slot`.
function _dae_load_image(st::_DAEState, image::String, slot::Symbol)
    # The loader's LoadingManager is handed the URL itself (KMZLoader's URL
    # modifier); a file is looked up under base_path.
    path = st.image_bytes === nothing ? joinpath(st.base_path, _dae_uri_path(image)) : image
    cached = get(st.images_decoded, path, nothing)
    cached === nothing || return cached
    dot = findlast('.', image)
    extension = dot === nothing ? "" : lowercase(image[nextind(image, dot):end])
    bytes = if st.image_bytes === nothing
        if !isfile(path) && st.missing !== nothing
            _record_missing_texture!(st.missing, slot, image, path)
            return nothing
        end
        isfile(path) || _dae_error("image \"$image\" was not found at $path")
        try
            read(path)
        catch err
            err isa SystemError || rethrow()
            _dae_error("image \"$image\" could not be read: $(sprint(showerror, err))")
        end
    else
        found = st.image_bytes(image)
        if found === nothing && st.missing !== nothing
            _record_missing_texture!(st.missing, slot, image, image)
            return nothing
        end
        found === nothing && _dae_error("image \"$image\" is not in the archive")
        found
    end
    decoded = if extension == "tga"
        _fmt_rethrow_as_argument(() -> _decode_tga(bytes), "$_DAE_CONTEXT: image \"$image\"")
    else
        # TextureLoader decodes through the browser's image decoder; Diff3D
        # decodes PNG and JPEG.
        (_is_png_bytes(bytes) || _is_jpeg_bytes(bytes)) ||
            _dae_error("image \"$image\" is not a PNG, JPEG or TGA image")
        _fmt_rethrow_as_argument(() -> _decode_image_bytes(bytes, path), "$_DAE_CONTEXT: image \"$image\"")
    end
    st.images_decoded[path] = decoded
    return decoded
end

# getTexture inside buildMaterial (ColladaComposer.js:1189-1261).
function _dae_texture(st::_DAEState, effect::_DAEEffect, ref::_DAETexRef, colorspace::Symbol,
                      label::String, slot::Symbol)
    image = if haskey(effect.samplers, ref.id)
        source = effect.samplers[ref.id]
        surface_id = source === nothing ? "undefined" : source
        haskey(effect.surfaces, surface_id) ||
            _dae_error("$label sampler \"$(ref.id)\" uses surface \"$surface_id\", which is not defined")
        init = effect.surfaces[surface_id]
        _dae_get_image(st, init === nothing ? "undefined" : init)
    else
        # "Undefined sampler. Access image directly (see #12530)."
        _dae_get_image(st, ref.id)
    end
    image === nothing && return nothing
    data = _dae_load_image(st, image, slot)
    data === nothing && return nothing
    technique = ref.technique
    wrap_s, wrap_t = :repeat, :repeat
    offset = Vec2(0.0, 0.0)
    repeat = Vec2(1.0, 1.0)
    if !isempty(technique)
        value(k) = _dae_get(technique, k)
        wrap_s = _dae_truthy(value("wrapU")) ? :repeat : :clamp
        wrap_t = _dae_truthy(value("wrapV")) ? :repeat : :clamp
        pick(k, default) = _dae_truthy(value(k)) ? value(k) : default
        offset = Vec2(pick("offsetU", 0.0), pick("offsetV", 0.0))
        repeat = Vec2(pick("repeatU", 1.0), pick("repeatV", 1.0))
    end
    # A texture's defaults: LinearMipmapLinearFilter minification with mipmaps.
    texture = _fmt_with_context(
        () -> Texture(data; wrap_s=wrap_s, wrap_t=wrap_t, filter=:bilinear,
                      min_filter=:linear_mipmap_linear, mag_filter=:linear,
                      colorspace=colorspace, offset=offset, repeat=repeat),
        "$_DAE_CONTEXT: $label texture \"$image\"")
    generate_mipmaps!(texture)
    return texture
end

# buildMaterial (ColladaComposer.js:1161-1397).
function _dae_build_material(st::_DAEState, key::String, material::_DAEMaterial)
    label = "material \"$key\""
    url = material.url === nothing ? "undefined" : material.url
    effect = _dae_get(st.effects, url)
    effect === nothing && _dae_error("$label uses effect \"$url\", which is not defined")
    effect.has_profile || _dae_error("$label effect \"$url\" has no profile_COMMON")
    effect.has_technique || _dae_error("$label effect \"$url\" has no technique")
    params = effect.parameters
    params === nothing &&
        _dae_error("$label effect \"$url\" has no constant, lambert, blinn or phong technique")
    type = effect.type
    kind = (type == "phong" || type == "blinn") ? :phong : type == "lambert" ? :lambert : :basic
    color = Color3(1.0, 1.0, 1.0)
    # MeshPhongMaterial's default specular, new Color(0x111111), in linear values.
    specular = Color3(0.005605391621829108, 0.005605391621829108, 0.005605391621829108)
    emissive = Color3(0.0, 0.0, 0.0)
    shininess = 30.0
    map = specular_map = normal_map = light_map = emissive_map = nothing
    tex(ref, colorspace, slot) = _dae_texture(st, effect, ref, colorspace, label, slot)
    raw(values, what) = (length(values) >= 3 && all(isfinite, view(values, 1:3))) ?
        Color3(values[1], values[2], values[3]) : _dae_error("$label $what needs three finite colour components")
    for k in _dae_keys(params)
        p = params.dict[k]
        if k == "diffuse"
            p.color === nothing || (color = raw(p.color, "diffuse"))
            p.texture === nothing || (map = tex(p.texture, :srgb, :map))
        elseif k == "specular"
            (p.color !== nothing && kind == :phong) && (specular = raw(p.color, "specular"))
            # Diff3D's Lambert and Basic materials have no specular map.
            p.texture === nothing || (specular_map = tex(p.texture, :linear, :specular_map))
        elseif k == "bump"
            p.texture === nothing || (normal_map = tex(p.texture, :linear, :normal_map))
        elseif k == "ambient"
            p.texture === nothing || (light_map = tex(p.texture, :srgb, :light_map))
        elseif k == "shininess"
            (_dae_truthy(p.float) && kind == :phong) && (shininess = p.float)
        elseif k == "emission"
            (p.color !== nothing && kind != :basic) && (emissive = raw(p.color, "emission"))
            p.texture === nothing || (emissive_map = tex(p.texture, :srgb, :emissive_map))
        end
    end
    # ColorManagement.colorSpaceToWorking(..., SRGBColorSpace) on every colour
    # the material has, defaults included.
    srgb(c) = Color3(_dae_srgb(c.r), _dae_srgb(c.g), _dae_srgb(c.b))
    color = srgb(color)
    specular = srgb(specular)
    emissive = srgb(emissive)
    transparent_param = _dae_get(params, "transparent")
    transparency = _dae_get(params, "transparency")
    transparency_float = transparency === nothing ? 1.0 : transparency.float
    opacity = 1.0
    transparent = false
    if transparent_param !== nothing || transparency !== nothing
        opaque = transparent_param === nothing ? "A_ONE" : transparent_param.opaque
        if transparent_param !== nothing && transparent_param.texture !== nothing
            # "we do not set an alpha map (see #13792)"
            transparent = true
        else
            c = transparent_param === nothing ? [1.0, 1.0, 1.0, 1.0] : transparent_param.color
            c === nothing && _dae_error("$label <transparent> has neither a colour nor a texture")
            f = transparency_float === nothing ? NaN : transparency_float
            component(i) = i <= length(c) ? c[i] : NaN
            if opaque == "A_ONE"
                opacity = component(4) * f
            elseif opaque == "RGB_ZERO"
                opacity = 1 - component(1) * f
            elseif opaque == "A_ZERO"
                opacity = 1 - component(4) * f
            elseif opaque == "RGB_ONE"
                opacity = component(1) * f
            end
            isnan(opacity) && _dae_error("$label opacity is not a number")
            opacity < 1 && (transparent = true)
            # Opacity outside [0, 1] renders as its nearest bound in WebGL;
            # Diff3D materials accept only [0, 1].
            opacity = clamp(opacity, 0.0, 1.0)
        end
    end
    side = :front
    if effect.double_sided !== nothing
        side = effect.double_sided == 1 ? :double : :front
    end
    if effect.has_bump
        effect.bump === nothing && _dae_error("$label extra bump has no texture")
        normal_map = tex(effect.bump, :linear)
    end
    context = "$_DAE_CONTEXT: $label"
    return _fmt_with_context(context) do
        if kind == :phong
            MeshPhongMaterial(; color=color, specular=specular, emissive=emissive,
                              shininess=shininess, opacity=opacity, transparent=transparent,
                              side=side, map=map, specular_map=specular_map,
                              normal_map=normal_map, light_map=light_map,
                              emissive_map=emissive_map, name=material.name)
        elseif kind == :lambert
            MeshLambertMaterial(; color=color, emissive=emissive, opacity=opacity,
                                transparent=transparent, side=side, map=map,
                                normal_map=normal_map, light_map=light_map,
                                emissive_map=emissive_map, name=material.name)
        else
            MeshBasicMaterial(; color=color, opacity=opacity, transparent=transparent,
                              side=side, map=map, light_map=light_map, name=material.name)
        end
    end
end

function _dae_get_material(st::_DAEState, id::String)
    material = _dae_get(st.materials, id)
    material === nothing && _dae_error("instance_material binds material \"$id\", which is not defined")
    material.build === nothing && (material.build = _dae_build_material(st, id, material))
    return material.build
end

# buildCamera (ColladaComposer.js:1406-1449). three.js cameras sit at the
# origin; Diff3D's constructors place them at (0, 0, 5).
function _dae_build_camera(key::String, camera::_DAECamera)
    camera.has_optics || _dae_error("camera \"$key\" has no optics")
    p = camera.parameters
    near = get(p, "znear", 0.1)
    far = get(p, "zfar", 2000.0)
    obj = _fmt_with_context("$_DAE_CONTEXT: camera \"$key\"") do
        if camera.technique == "orthographic"
            ymag = get(p, "ymag", nothing)
            xmag = get(p, "xmag", nothing)
            aspect = get(p, "aspect_ratio", NaN)
            x = xmag === nothing ? (ymag === nothing ? NaN : ymag) * aspect : xmag
            y = ymag === nothing ? x / aspect : ymag
            x *= 0.5
            y *= 0.5
            OrthographicCamera(; left=-x, right=x, top=y, bottom=-y, near=near, far=far,
                               name=camera.name)
        elseif camera.technique == "perspective"
            PerspectiveCamera(; fov=get(p, "yfov", 50.0) * _DAE_DEG2RAD,
                              aspect=get(p, "aspect_ratio", 1.0), near=near, far=far,
                              name=camera.name)
        else
            PerspectiveCamera(; fov=50.0 * _DAE_DEG2RAD, aspect=1.0, near=0.1, far=2000.0,
                              name=camera.name)
        end
    end
    obj.position = Vec3(0.0, 0.0, 0.0)
    return obj
end

function _dae_get_camera(st::_DAEState, id::String)
    camera = _dae_get(st.cameras, id)
    camera === nothing && return nothing   # "Couldn't find camera with ID"
    camera.build === nothing && (camera.build = _dae_build_camera(id, camera))
    return camera.build
end

# buildLight (ColladaComposer.js:1468-1498).
function _dae_build_light(key::String, light::_DAELight)
    technique = light.technique
    technique === nothing && _dae_error("light \"$key\" has no directional, point, spot or ambient technique")
    color = light.color === nothing ? Color3(1.0, 1.0, 1.0) : _dae_rgb(light.color, "light \"$key\" colour")
    distance = _dae_truthy(light.distance) ? light.distance : 0.0
    return _fmt_with_context("$_DAE_CONTEXT: light \"$key\"") do
        if technique == "directional"
            DirectionalLight(; color=color, name="")
        elseif technique == "point"
            PointLight(; color=color, distance=distance, name="")
        elseif technique == "spot"
            angle = _dae_truthy(light.falloff) ? light.falloff * _DAE_DEG2RAD : π / 3
            SpotLight(; color=color, distance=distance, angle=angle, name="")
        else
            AmbientLight(; color=color, name="")
        end
    end
end

function _dae_get_light(st::_DAEState, id::String)
    light = _dae_get(st.lights, id)
    light === nothing && return nothing    # "Couldn't find light with ID"
    light.build === nothing && (light.build = _dae_build_light(id, light))
    return light.build
end

function _dae_prim_stride(prim::_DAEPrimitive, label::String)
    (isfinite(prim.stride) && isinteger(prim.stride) && prim.stride >= 1) ||
        _dae_error("$label <$(prim.type)> input offsets are missing or invalid")
    return Int(prim.stride)
end

function _dae_input_offset(offset::Float64, label::String)
    (isfinite(offset) && isinteger(offset) && 0 <= offset <= 2.0^31) ||
        _dae_error("$label input offset $(_fmt_number(offset)) is not a non-negative integer")
    return Int(offset)
end

function _dae_source(geometry::_DAEGeometry, id::String, label::String)
    source = get(geometry.sources, id, nothing)
    source === nothing && _dae_error("$label refers to source \"$id\", which is not defined")
    return source
end

# The source index stored in <p> at 0-based position k.
@inline function _dae_p_index(p::Vector{Float64}, k::Int, nitems::Int, label::String)
    k < length(p) || _dae_error("$label <p> ends before index position $k")
    v = @inbounds p[k + 1]
    (isinteger(v) && 0 <= v < nitems) ||
        _dae_error("$label index $(_fmt_number(v)) is outside the $nitems items of its source")
    return Int(v)
end

# The polygon-with-more-than-four-corners branch of buildGeometryData
# (ColladaComposer.js:1860-1962). The triangulation is computed from the
# POSITION data of the polygon once and used for every attribute; three.js
# computes it from each attribute's own source read at input offset 0, so
# its normals, colours and uvs of such a polygon need not follow its positions.
function _dae_triangulate!(corners::Vector{Int}, prim::_DAEPrimitive, index::Int, stride::Int,
                           count::Int, position::Union{Nothing,Tuple{Vector{Float64},Int,Int}},
                           label::String)
    position === nothing &&
        _dae_error("$label: a polygon with more than four vertices needs POSITION data")
    data, sstride, offset = position
    p = prim.p
    nitems = length(data) ÷ sstride
    point(k) = (i = _dae_p_index(p, index + stride * k + offset, nitems, label) * sstride;
                Vec3(data[i + 1], sstride >= 2 ? data[i + 2] : 0.0, sstride >= 3 ? data[i + 3] : 0.0))
    a, b, c = point(0), point(1), point(2)
    # Triangle.getNormal: (c - b) x (a - b); normalising does not change the comparisons.
    u = c - b
    w = a - b
    n = Vec3(u.y * w.z - u.z * w.y, u.z * w.x - u.x * w.z, u.x * w.y - u.y * w.x)
    points = Vector{Vec2{Float64}}(undef, count)
    for k in 0:(count - 1)
        q = point(k)
        points[k + 1] = (abs(n.x) > abs(n.y) && abs(n.x) > abs(n.z)) ? Vec2(q.y, q.z) :
                        abs(n.y) > abs(n.z) ? Vec2(q.x, q.z) : Vec2(q.x, q.y)
    end
    clockwise = _shape_utils_is_clockwise(points)
    clockwise && reverse!(points)
    faces = _shape_utils_triangulate!(points, Vector{Vec2{Float64}}[])
    for t in 1:3:(length(faces) - 2)
        f0, f1, f2 = faces[t], faces[t + 1], faces[t + 2]
        i0, i1, i2 = clockwise ? (count - 1 - f0, count - 1 - f2, count - 1 - f1) : (f0, f1, f2)
        push!(corners, index + stride * i0, index + stride * i1, index + stride * i2)
    end
    return corners
end

# The order in which buildGeometryData visits <p>: 0-based positions of the
# first index of each corner, quads split as (a, b, d), (b, c, d).
function _dae_corners(prim::_DAEPrimitive, position, label::String)
    p = prim.p
    p === nothing && _dae_error("$label <$(prim.type)> has no <p> element")
    stride = _dae_prim_stride(prim, label)
    np = length(p)
    corners = Int[]
    if prim.vcount === nothing
        sizehint!(corners, cld(np, stride))
        for i in 0:stride:(np - 1)
            push!(corners, i)
        end
        return corners
    end
    index = 0
    for vc in prim.vcount
        count = _dae_int(vc, "$label vcount entry")
        count >= 0 || _dae_error("$label vcount entry $count is negative")
        Int128(index) + Int128(stride) * count <= np ||
            _dae_error("$label vcount needs more indices than <p> holds")
        if count == 4
            push!(corners, index, index + stride, index + 3stride,
                  index + stride, index + 2stride, index + 3stride)
        elseif count == 3
            push!(corners, index, index + stride, index + 2stride)
        elseif count > 4
            _dae_triangulate!(corners, prim, index, stride, count, position, label)
        end
        index += stride * count
    end
    return corners
end

# pushVector of buildGeometryData for every corner: `ncomp` values per corner,
# a source with fewer components padded with zeros as WebGL reads a short
# attribute; `srgb` converts the first three from sRGB to linear.
function _dae_push!(out::Vector{Float64}, prim::_DAEPrimitive, corners::Vector{Int}, offset::Int,
                    data::Vector{Float64}, sstride::Int, ncomp::Int, srgb::Bool, label::String)
    p = prim.p
    nitems = length(data) ÷ sstride
    copied = min(sstride, ncomp)
    for a in corners
        base = _dae_p_index(p, a + offset, nitems, label) * sstride
        for c in 1:copied
            x = @inbounds data[base + c]
            isfinite(x) || _dae_error("$label source value $x is not finite")
            push!(out, srgb && c <= 3 ? _dae_srgb(x) : x)
        end
        for _ in (copied + 1):ncomp
            push!(out, 0.0)
        end
    end
    return out
end

mutable struct _DAEAttribute
    data::Vector{Float64}
    ncomp::Int
end

function _dae_push_source!(attr::_DAEAttribute, geometry::_DAEGeometry, prim::_DAEPrimitive,
                           corners::Vector{Int}, id::String, offset::Float64, kind::Symbol,
                           srgb::Bool, label::String)
    source = _dae_source(geometry, id, label)
    data = _dae_float_array(source, "$label source \"$id\"")
    sstride = _dae_stride(source.stride, "$label source \"$id\"")
    ncomp = kind === :color ? (sstride == 4 ? 4 : 3) : kind === :uv ? 2 : 3
    # Float32BufferAttribute(array, stride) takes the last stride for the
    # whole attribute; colours of different widths cannot share it.
    (attr.ncomp == 0 || attr.ncomp == ncomp) ||
        _dae_error("$label colour sources have different numbers of components")
    attr.ncomp = ncomp
    _dae_push!(attr.data, prim, corners, _dae_input_offset(offset, label), data, sstride,
               ncomp, srgb, "$label source \"$id\"")
    return nothing
end

# buildGeometryType (ColladaComposer.js:1592-1791) with buildGeometryData.
function _dae_build_geometry_type(geometry::_DAEGeometry, prims::Vector{_DAEPrimitive},
                                  uvs_need_fix::Bool, label::String)
    position = _DAEAttribute(Float64[], 3)
    normal = _DAEAttribute(Float64[], 3)
    uv = _DAEAttribute(Float64[], 2)
    uv1 = _DAEAttribute(Float64[], 2)
    color = _DAEAttribute(Float64[], 0)
    skin_index = Float64[]
    skin_weight = Float64[]
    skin = geometry.skin
    keys = String[]
    groups = NTuple{3,Int}[]
    start = 0
    for (pi, prim) in enumerate(prims)
        plabel = "$label <$(prim.type)> $(pi - 1)"
        # The POSITION data a polygon is triangulated with.
        vertex = _dae_get(prim.inputs, "VERTEX")
        position_id = _dae_get(geometry.vertices, "POSITION")
        position_data = if vertex !== nothing && position_id !== nothing
            source = _dae_source(geometry, position_id, plabel)
            (_dae_float_array(source, "$plabel source \"$position_id\""),
             _dae_stride(source.stride, "$plabel source \"$position_id\""),
             _dae_input_offset(vertex[2], plabel))
        else
            nothing
        end
        corners = _dae_corners(prim, position_data, plabel)
        position_start = length(position.data)
        (prim.material === nothing || isempty(prim.material)) || push!(keys, prim.material)
        for name in _dae_keys(prim.inputs)
            id, offset = prim.inputs.dict[name]
            if name == "VERTEX"
                for key in _dae_keys(geometry.vertices)
                    vid = geometry.vertices.dict[key]
                    if key == "POSITION"
                        before = length(position.data)
                        _dae_push_source!(position, geometry, prim, corners, vid, offset, :position, false, plabel)
                        if skin !== nothing
                            o = _dae_input_offset(offset, plabel)
                            _dae_push!(skin_index, prim, corners, o, skin.indices, 4, 4, false, "$plabel skin")
                            _dae_push!(skin_weight, prim, corners, o, skin.weights, 4, 4, false, "$plabel skin")
                        end
                        if !prim.has_uv && uvs_need_fix
                            # "fill missing uv coordinates" (#3803)
                            for _ in 1:((length(position.data) - before) ÷ 3)
                                push!(uv.data, 0.0, 0.0)
                            end
                        end
                    elseif key == "NORMAL"
                        _dae_push_source!(normal, geometry, prim, corners, vid, offset, :normal, false, plabel)
                    elseif key == "COLOR"
                        # No sRGB conversion for colours given through <vertices>.
                        _dae_push_source!(color, geometry, prim, corners, vid, offset, :color, false, plabel)
                    elseif key == "TEXCOORD"
                        _dae_push_source!(uv, geometry, prim, corners, vid, offset, :uv, false, plabel)
                    elseif key == "TEXCOORD1"
                        _dae_push_source!(uv1, geometry, prim, corners, vid, offset, :uv, false, plabel)
                    end
                end
            elseif name == "NORMAL"
                _dae_push_source!(normal, geometry, prim, corners, id, offset, :normal, false, plabel)
            elseif name == "COLOR"
                _dae_push_source!(color, geometry, prim, corners, id, offset, :color, true, plabel)
            elseif name == "TEXCOORD"
                _dae_push_source!(uv, geometry, prim, corners, id, offset, :uv, false, plabel)
            elseif name == "TEXCOORD1"
                _dae_push_source!(uv1, geometry, prim, corners, id, offset, :uv, false, plabel)
            end
        end
        # The group covers the vertices this primitive added: none when it
        # has no POSITION data (three.js then has no position attribute).
        count = (length(position.data) - position_start) ÷ 3
        push!(groups, (start, count, pi - 1))
        start += count
    end
    n = length(position.data) ÷ 3
    check(attr, what) = (isempty(attr.data) || length(attr.data) == attr.ncomp * n) ||
        _dae_error("$label: the $what data cover $(length(attr.data) ÷ max(attr.ncomp, 1)) " *
                   "vertices, the positions $n")
    check(normal, "NORMAL")
    check(uv, "TEXCOORD")
    check(uv1, "TEXCOORD1")
    check(color, "COLOR")
    type = prims[1].type
    triangles = !(type == "lines" || type == "linestrips")
    triangles && n % 3 != 0 && _dae_error("$label: $n vertices do not form whole triangles")
    type == "lines" && isodd(n) && _dae_error("$label: $n vertices do not form whole line segments")
    attributes = Dict{Symbol,BufferAttribute}()
    isempty(color.data) || (attributes[:color] = BufferAttribute(color.data, color.ncomp))
    # three.js r186 'uv1' is Diff3D's :uv2, the second uv set.
    isempty(uv1.data) || (attributes[:uv2] = BufferAttribute(uv1.data, 2))
    geo = _fmt_with_context("$_DAE_CONTEXT: $label") do
        BufferGeometry(position.data, normal.data, uv.data, triangles ? collect(1:n) : Int[],
                       n, triangles ? n ÷ 3 : 0, attributes)
    end
    skin_indices = NTuple{4,Int}[]
    skin_weights = NTuple{4,Float64}[]
    if !isempty(skin_index)
        sizehint!(skin_indices, n)
        sizehint!(skin_weights, n)
        for v in 1:n
            o = 4(v - 1)
            idx = ntuple(j -> _dae_int(skin_index[o + j], "$label joint index") + 1, 4)
            all(>=(1), idx) || _dae_error("$label joint index $(minimum(idx) - 1) is negative")
            w = ntuple(j -> skin_weight[o + j], 4)
            # SkinnedMesh.normalizeSkinWeights
            total = abs(w[1]) + abs(w[2]) + abs(w[3]) + abs(w[4])
            scale = 1 / total
            push!(skin_indices, idx)
            push!(skin_weights, scale != Inf ? w .* scale : (1.0, 0.0, 0.0, 0.0))
        end
    end
    return _DAEGeometryBuild(geo, type, keys, groups, skin_indices, skin_weights, nothing)
end

# buildGeometry (ColladaComposer.js:1559-1590) with groupPrimitives and
# checkUVCoordinates.
function _dae_build_geometry(key::String, geometry::_DAEGeometry)
    out = _DAEObj{_DAEGeometryBuild}()
    isempty(geometry.primitives) && return out
    grouped = _DAEObj{Vector{_DAEPrimitive}}()
    for prim in geometry.primitives
        list = _dae_get(grouped, prim.type)
        list === nothing && (list = _dae_set!(grouped, prim.type, _DAEPrimitive[]))
        push!(list, prim)
    end
    for type in _dae_keys(grouped)
        prims = grouped.dict[type]
        nuv = count(p -> p.has_uv, prims)
        _dae_set!(out, type, _dae_build_geometry_type(geometry, prims, 0 < nuv < length(prims),
                                                      "geometry \"$key\""))
    end
    return out
end

function _dae_get_geometry(st::_DAEState, id::String)
    geometry = _dae_get(st.geometries, id)
    geometry === nothing && _dae_error("an instance refers to geometry \"$id\", which is not defined")
    geometry.build === nothing && (geometry.build = _dae_build_geometry(id, geometry))
    return geometry.build
end

# The vertices first:last (1-based) of a non-indexed geometry.
function _dae_geometry_part(geo::BufferGeometry, range::UnitRange{Int}, triangles::Bool)
    pick(data, k) = data[(k * (first(range) - 1) + 1):(k * last(range))]
    n = length(range)
    attributes = Dict{Symbol,BufferAttribute}(
        name => BufferAttribute(pick(a.data, a.item_size), a.item_size) for (name, a) in geo.attributes)
    return BufferGeometry(pick(geo.positions, 3), isempty(geo.normals) ? Float64[] : pick(geo.normals, 3),
                          isempty(geo.uvs) ? Float64[] : pick(geo.uvs, 2),
                          triangles ? collect(1:n) : Int[], n, triangles ? n ÷ 3 : 0, attributes)
end

# Diff3D materials for lines: three.js swaps Phong and Lambert materials for
# a LineBasicMaterial with their colour, opacity and transparency
# (ColladaComposer.js:2672-2698); Diff3D's line renderers take only line
# materials, so a constant (MeshBasicMaterial) one is swapped too.
_dae_line_material(m::LineBasicMaterial) = m
_dae_line_material(m::Union{MeshPhongMaterial,MeshLambertMaterial,MeshBasicMaterial}) =
    LineBasicMaterial(; color=m.color, opacity=m.opacity)

function _dae_object(build::_DAEGeometryBuild, geo::BufferGeometry, material,
                     skin_range::Union{Nothing,UnitRange{Int}}, skin_bind)
    type = build.type
    type == "lines" && return LineSegments(geo, material; name="")
    type == "linestrips" && return LineObject(geo, material; name="")
    if skin_bind !== nothing && !isempty(build.skin_indices)
        skeleton, bind_matrix, label = skin_bind
        range = skin_range === nothing ? eachindex(build.skin_indices) : skin_range
        return _fmt_with_context("$_DAE_CONTEXT: $label") do
            SkinnedMesh(geo, material, skeleton, build.skin_indices[range],
                        build.skin_weights[range]; name="", bind_matrix=bind_matrix)
        end
    end
    return Mesh(geo, material; name="")
end

# buildObjects and resolveMaterialBinding (ColladaComposer.js:2606-2745). A
# geometry of one primitive type bound to several materials is a Mesh with a
# material array and draw groups in three.js; Diff3D draws one material per
# mesh, so it becomes a Group with one object per group (as Diff3D's OBJ
# loader does), skipping groups whose material index has no material, which
# three.js does not draw.
function _dae_build_objects(st::_DAEState, geometries::_DAEObj{_DAEGeometryBuild},
                            bindings::Dict{String,String}, skin_bind)
    objects = AbstractObject3D[]
    size = 0
    for type in _dae_keys(geometries)
        build = geometries.dict[type]
        materials = AbstractMaterial[]
        for key in build.material_keys
            id = get(bindings, key, nothing)
            if id === nothing
                # "Material with key %s not found. Apply fallback material."
                st.fallback === nothing && (st.fallback = MeshBasicMaterial(; color=Color3(1.0, 0.0, 1.0)))
                push!(materials, st.fallback)
            else
                push!(materials, _dae_get_material(st, id))
            end
        end
        lines = type == "lines" || type == "linestrips"
        isempty(materials) && push!(materials, lines ? LineBasicMaterial() : MeshPhongMaterial())
        lines && (materials = AbstractMaterial[_dae_line_material(m) for m in materials])
        if length(materials) == 1
            push!(objects, _dae_object(build, build.geometry, materials[1], nothing, skin_bind))
            size += 1
            continue
        end
        if build.parts === nothing
            build.parts = Tuple{BufferGeometry,UnitRange{Int}}[]
            for (first, count, _) in build.groups
                range = (first + 1):(first + count)
                push!(build.parts, (_dae_geometry_part(build.geometry, range, !lines), range))
            end
        end
        holder = Group(name="")
        size += 1
        for (k, (_, count, index)) in enumerate(build.groups)
            (count > 0 && index < length(materials)) || continue
            geo, range = build.parts[k]
            add!(holder, _dae_object(build, geo, materials[index + 1], range, skin_bind))
            size += 1
        end
        push!(objects, holder)
    end
    _dae_count!(st, size)
    return objects, size
end

# Object3D.traverse order: the object, then each child's subtree.
function _dae_bones(st::_DAEState, root::AbstractObject3D, out::Vector{Bone})
    stack = AbstractObject3D[root]
    while !isempty(stack)
        obj = pop!(stack)
        _dae_work!(st, 1)
        obj isa Bone && push!(out, obj)
        children = get_children(obj)
        for k in length(children):-1:1
            push!(stack, children[k])
        end
    end
    return out
end

# buildSkeleton and buildBoneHierarchy (ColladaComposer.js:2254-2399).
function _dae_build_skeleton(st::_DAEState, skeletons::Vector{String}, skin::_DAESkinBuild, label::String)
    bones = Bone[]
    for id in skeletons
        if _dae_get(st.nodes, id) !== nothing
            _dae_bones(st, _dae_get_node(st, id, label), bones)
        elseif (scene = _dae_get(st.visual_scenes, id)) !== nothing
            # "handle case where the skeleton refers to the visual scene (#13335)"
            for child in scene.children
                child.type == "JOINT" && _dae_bones(st, _dae_get_node(st, child.id, label), bones)
            end
        end
        # three.js logs "Unable to find root bone of skeleton" and goes on.
    end
    # The first joint of each name gives a bone its inverse; the first bone of
    # each name takes a joint's place.
    joint_of = Dict{String,Int}()
    for (i, name) in enumerate(skin.joint_names)
        name === nothing || haskey(joint_of, name) || (joint_of[name] = i)
    end
    bone_of = Dict{String,Int}()
    for (j, bone) in enumerate(bones)
        haskey(bone_of, bone.name) || (bone_of[bone.name] = j)
    end
    _dae_work!(st, length(skin.joint_names) + length(bones))
    processed = falses(length(bones))
    order = Int[]
    for name in skin.joint_names
        j = name === nothing ? nothing : get(bone_of, name, nothing)
        j === nothing && _dae_error("$label: joint \"$(something(name, ""))\" has no bone in the skeleton")
        push!(order, j)
        processed[j] = true
    end
    for j in eachindex(bones)
        processed[j] || push!(order, j)
    end
    inverse(bone) = (i = get(joint_of, bone.name, nothing); i === nothing ? Mat4() : skin.joint_inverses[i])
    return Skeleton(Bone[bones[j] for j in order], Mat4{Float64}[inverse(bones[j]) for j in order])
end

const _DAE_PIVOT_SIDS = ("rotatePivot", "rotatePivotInverse", "rotatePivotTranslation",
                         "scalePivot", "scalePivotInverse", "scalePivotTranslation")
_dae_has_pivot(node::_DAENode) = any(sid -> haskey(node.transforms.dict, sid), _DAE_PIVOT_SIDS)

# wrapWithTransformHierarchy (ColladaComposer.js:2542-2604).
function _dae_wrap_transforms(st::_DAEState, object::AbstractObject3D, node::_DAENode)
    nodes = st.transform_nodes[node.id] = Dict{String,Group}()
    root = Group(name=node.name)
    parent = root
    for sid in node.transform_order
        info = node.transform_data[sid]
        v = info.values
        group = Group(name=node.name * "_" * sid)
        if info.type == "translate"
            group.position = Vec3(v[1], v[2], v[3])
        elseif info.type == "rotate"
            group.rotation = euler_from_quaternion(_dae_axis_angle(v[1], v[2], v[3], v[4] * _DAE_DEG2RAD))
        elseif info.type == "scale"
            group.scale = Vec3(v[1], v[2], v[3])
        else
            _dae_set_matrix!(group, _dae_rows(v, 0, "node \"$(node.id)\" matrix"), "node \"$(node.id)\" $sid")
        end
        nodes[sid] = group
        add!(parent, group)
        parent = group
    end
    add!(parent, object)
    _dae_count!(st, length(node.transform_order) + 1)
    return root, length(node.transform_order) + 1
end

# getNode with getBuild: a node is built once; a node that contains itself
# (through child nodes, instance_node or a skeleton) recurses without end in
# three.js and raises here.
function _dae_get_node(st::_DAEState, id::String, what::String)
    node = _dae_get(st.nodes, id)
    node === nothing && _dae_error("$what refers to node \"$id\", which is not defined")
    node.build === nothing || return node.build
    node.building && _dae_error("node \"$id\" contains itself")
    st.depth < _DAE_MAX_DEPTH || _dae_error("nodes are nested deeper than $_DAE_MAX_DEPTH levels")
    node.building = true
    st.depth += 1
    object = _dae_build_node(st, node)
    st.depth -= 1
    node.building = false
    node.build = object
    return object
end

# buildNode (ColladaComposer.js:2401-2540).
function _dae_build_node(st::_DAEState, node::_DAENode)
    label = "node \"$(node.id)\""
    objects = AbstractObject3D[]
    size = 0
    for id in node.nodes
        push!(objects, _dae_get_node(st, id, label))
        size += _dae_get(st.nodes, id).size
    end
    for id in node.instance_cameras
        camera = _dae_get_camera(st, id)
        camera === nothing && continue
        push!(objects, clone(camera))
        size += 1
        _dae_count!(st, 1)
    end
    for instance in node.instance_controllers
        controller = _dae_get_controller(st, instance.id)
        geometries = _dae_get_geometry(st, controller.id === nothing ? "undefined" : controller.id)
        skin = controller.build
        skin === nothing && _dae_error("$label instances controller \"$(instance.id)\", which has no skin")
        clabel = "$label controller \"$(instance.id)\""
        skeleton = _dae_build_skeleton(st, instance.skeletons, skin, clabel)
        built, n = _dae_build_objects(st, geometries, instance.materials,
                                      (skeleton, skin.bind_matrix, clabel))
        append!(objects, built)
        size += n
    end
    for id in node.instance_lights
        light = _dae_get_light(st, id)
        light === nothing && continue
        push!(objects, clone(light))
        size += 1
        _dae_count!(st, 1)
    end
    for instance in node.instance_geometries
        # A skinned geometry instanced without a controller has no skeleton:
        # three.js makes an unbound SkinnedMesh, Diff3D a Mesh.
        built, n = _dae_build_objects(st, _dae_get_geometry(st, instance.id), instance.materials, nothing)
        append!(objects, built)
        size += n
    end
    for id in node.instance_nodes
        source = _dae_get_node(st, id, label)
        n = _dae_get(st.nodes, id).size
        _dae_count!(st, n)
        push!(objects, clone(source))
        size += n
    end
    joint = node.type == "JOINT"
    object = if isempty(node.nodes) && length(objects) == 1
        objects[1]
    else
        holder = joint ? Bone(name="") : Group(name="")
        _dae_count!(st, 1)
        size += 1
        for o in objects
            add!(holder, o)
        end
        holder
    end
    object.name = joint ? something(node.sid, "") : node.name
    if !joint && _dae_has_pivot(node)
        wrapped, n = _dae_wrap_transforms(st, object, node)
        node.size = size + n
        return wrapped
    end
    _dae_set_matrix!(object, node.matrix, label)
    node.size = size
    return object
end

# buildVisualScene (ColladaComposer.js:2760-2777).
function _dae_build_visual_scene(st::_DAEState, scene::_DAEVisualScene)
    group = Group(name=scene.name)
    _dae_count!(st, 1)
    for child in scene.children
        add!(group, _dae_get_node(st, child.id, "visual scene \"$(scene.name)\""))
    end
    return group
end

# ------------------------------ animation ------------------------------

function _dae_component(sources::Dict{String,_DAESource}, sampler::_DAEObj{String},
                        channel::_DAEChannel, label::String)
    source(id, what) = (s = get(sources, id === nothing ? "undefined" : id, nothing);
                        s === nothing ? _dae_error("$label $what source \"$(something(id, "undefined"))\" is not defined") : s)
    optional(semantic) = (id = _dae_get(sampler, semantic);
                          (id === nothing || isempty(id)) ? nothing : get(sources, id, nothing))
    input = source(_dae_get(sampler, "INPUT"), "INPUT")
    output = source(_dae_get(sampler, "OUTPUT"), "OUTPUT")
    interpolation = optional("INTERPOLATION")
    in_tangent = optional("IN_TANGENT")
    out_tangent = optional("OUT_TANGENT")
    # An INTERPOLATION array of numbers matches no interpolation name, which
    # is the same as none.
    names = (interpolation === nothing || !interpolation.is_names) ? nothing : interpolation.names
    tangent(s, what) = s === nothing ? nothing : _dae_float_array(s, "$label $what source")
    return _DAEComponent(_dae_float_array(input, "$label INPUT source"),
                         _dae_float_array(output, "$label OUTPUT source"), output.stride,
                         channel.array_syntax, channel.indices, names,
                         tangent(in_tangent, "IN_TANGENT"), tangent(out_tangent, "OUT_TANGENT"),
                         in_tangent === nothing ? 0.0 : in_tangent.stride,
                         out_tangent === nothing ? 0.0 : out_tangent.stride)
end

const _DAEChannels = _DAEObj{_DAEComponent}

# aggregateAnimationChannels (ColladaComposer.js:258-307): node id, then sid,
# then member.
function _dae_aggregate(anim::_DAEAnimation, label::String)
    aggregated = _DAEObj{_DAEObj{_DAEChannels}}()
    for target in _dae_keys(anim.channels)
        channel = anim.channels.dict[target]
        sampler = get(anim.samplers, channel.sampler, nothing)
        sampler === nothing && _dae_error("$label channel \"$target\" uses sampler \"$(channel.sampler)\", which is not defined")
        by_sid = _dae_get(aggregated, channel.id)
        by_sid === nothing && (by_sid = _dae_set!(aggregated, channel.id, _DAEObj{_DAEChannels}()))
        members = _dae_get(by_sid, channel.sid)
        members === nothing && (members = _dae_set!(by_sid, channel.sid, _DAEChannels()))
        member = (channel.member === nothing || isempty(channel.member)) ? "default" : channel.member
        _dae_set!(members, member, _dae_component(anim.sources, sampler, channel, "$label channel \"$target\""))
    end
    return aggregated
end

function _dae_check_sorted(component::_DAEComponent, label::String)
    times = component.times
    for i in eachindex(times)
        isnan(times[i]) && _dae_error("$label input times contain NaN")
        i > 1 && times[i] < times[i - 1] && _dae_error("$label input times are not in increasing order")
    end
    return nothing
end

# evaluateBezierComponent (ColladaComposer.js:612-672); a tangent outside its
# array reads undefined, which is NaN.
function _dae_bezier(c::_DAEComponent, i0::Int, i1::Int, t0::Float64, t1::Float64, time::Float64)
    at(a, i) = 1 <= i <= length(a) ? a[i] : NaN
    v0 = at(c.values, i0)
    v1 = at(c.values, i1)
    tangent_stride = _dae_truthy(c.in_tangent_stride) ? c.in_tangent_stride : 1.0
    if tangent_stride == 2
        c0x = at(c.out_tangent, 2(i0 - 1) + 1)
        c0y = at(c.out_tangent, 2(i0 - 1) + 2)
        c1x = at(c.in_tangent, 2(i1 - 1) + 1)
        c1y = at(c.in_tangent, 2(i1 - 1) + 2)
    else
        c0x = t0 + (t1 - t0) / 3
        c0y = at(c.out_tangent, i0)
        c1x = t1 - (t1 - t0) / 3
        c1y = at(c.in_tangent, i1)
    end
    s = (time - t0) / (t1 - t0)
    for _ in 1:8
        s2 = s * s
        s3 = s2 * s
        m = 1 - s
        m2 = m * m
        m3 = m2 * m
        bx = m3 * t0 + 3 * m2 * s * c0x + 3 * m * s2 * c1x + s3 * t1
        dbx = 3 * m2 * (c0x - t0) + 6 * m * s * (c1x - c0x) + 3 * s2 * (t1 - c1x)
        abs(dbx) < 1e-10 && break
        err = bx - time
        abs(err) < 1e-10 && break
        s = s - err / dbx
        # Math.max(0, Math.min(1, s)) passes NaN through.
        s = isnan(s) ? s : max(0.0, min(1.0, s))
    end
    s2 = s * s
    s3 = s2 * s
    m = 1 - s
    m2 = m * m
    m3 = m2 * m
    return m3 * v0 + 3 * m2 * s * c0y + 3 * m * s2 * c1y + s3 * v1
end

# getValueAtTime (ColladaComposer.js:556-610) on times checked to be in
# increasing order, where the first index whose time is not below `time` is
# the one its linear scan stops at.
function _dae_value_at(c::Union{Nothing,_DAEComponent}, time::Float64, default::Float64)
    c === nothing && return default
    times = c.times
    values = c.values
    at(i) = 1 <= i <= length(values) ? values[i] : NaN
    k = searchsortedfirst(times, time)
    k > length(times) && return at(length(values))
    times[k] == time && return at(k)
    k == 1 && return at(1)
    i0 = k - 1
    t0 = times[i0]
    t1 = times[k]
    interp = c.interpolation === nothing ? "LINEAR" :
             i0 <= length(c.interpolation) ? c.interpolation[i0] : ""
    interp == "STEP" && return at(i0)
    interp == "BEZIER" && c.in_tangent !== nothing && c.out_tangent !== nothing &&
        return _dae_bezier(c, i0, k, t0, t1, time)
    t = (time - t0) / (t1 - t0)
    return at(i0) + t * (at(k) - at(i0))
end

const _DAE_AXES = ("X", "Y", "Z", "ANGLE", "default")

# getInterpolationInfo and applyInterpolation (ColladaComposer.js:674-734):
# :step when every keyframe is STEP; :bezier for a whole-value track (`whole`,
# where three.js passes channelData) whose keyframes are all BEZIER and whose
# default component has both tangent arrays, which three.js gives to
# InterpolateBezier as track.settings (the component's in_tangent and
# out_tangent); otherwise :linear.
function _dae_interpolation(channels::_DAEChannels, whole::Bool)
    type = nothing
    uniform = true
    for axis in _DAE_AXES
        c = _dae_get(channels, axis)
        (c === nothing || c.interpolation === nothing) && continue
        for s in c.interpolation
            if type === nothing
                type = s
            elseif s != type
                uniform = false
            end
        end
    end
    uniform && type == "STEP" && return :step
    if whole && uniform && type == "BEZIER"
        d = _dae_get(channels, "default")
        d !== nothing && d.in_tangent !== nothing && d.out_tangent !== nothing && return :bezier
    end
    return :linear
end

# applyInterpolation's InterpolateBezier (ColladaComposer.js:712-734): the
# default component's tangent arrays become the track's settings, which
# BezierInterpolant reads as one (time, value) pair per component and key
# (BezierInterpolant.js:13-16, 50-66), so they need 2 * 3 numbers per key.
# Shorter arrays make three.js read past their end and sample NaN; the track
# stays linear then. Extra numbers are never read, as in three.js.
function _dae_bezier_tangents(d::_DAEComponent, n::Int)
    m = 6n
    tin, tout = d.in_tangent, d.out_tangent
    (tin === nothing || tout === nothing || length(tin) < m || length(tout) < m) &&
        return nothing
    return (tin[1:m], tout[1:m])
end

# getTimesForAllAxes (ColladaComposer.js:540-554).
function _dae_all_times(channels::_DAEChannels)
    times = Float64[]
    for axis in _DAE_AXES
        c = _dae_get(channels, axis)
        c === nothing || append!(times, c.times)
    end
    for i in eachindex(times)
        times[i] == 0 && (times[i] = 0.0)   # new Set treats -0 and +0 as one value
    end
    return sort!(unique!(times))
end

function _dae_vec3s(values::Vector{Float64}, n::Int, label::String)
    length(values) == 3n || _dae_error("$label has $(length(values)) values for $n keyframes")
    return Vec3{Float64}[Vec3(values[3k - 2], values[3k - 1], values[3k]) for k in 1:n]
end

_dae_track(label, f) = _fmt_with_context(f, "$_DAE_CONTEXT: $label")

# buildTranslateTrack / buildScaleTrack and their transform-hierarchy forms
# (ColladaComposer.js:354-402, 490-538, 2901-2944, 2997-3040).
function _dae_vector_track!(tracks, target::AbstractObject3D, property::Symbol,
                            channels::_DAEChannels, info::_DAETransform, label::String)
    d = _dae_get(channels, "default")
    if d !== nothing && d.stride == 3
        times = copy(d.times)
        values = _dae_vec3s(d.values, length(times), label)
        mode = _dae_interpolation(channels, true)
        tangents = mode === :bezier ? _dae_bezier_tangents(d, length(times)) : nothing
        if tangents === nothing
            mode = mode === :bezier ? :linear : mode
            push!(tracks, _dae_track(label, () -> KeyframeTrack(target, property, times, values, mode)))
        else
            push!(tracks, _dae_track(label, () -> KeyframeTrack(target, property, times, values,
                                                               :bezier, tangents...)))
        end
        return tracks
    end
    step = _dae_interpolation(channels, false)
    times = _dae_all_times(channels)
    isempty(times) && return tracks
    for axis in ("X", "Y", "Z")
        c = _dae_get(channels, axis)
        c === nothing || _dae_check_sorted(c, label)
    end
    v = info.values
    values = Vec3{Float64}[Vec3(_dae_value_at(_dae_get(channels, "X"), t, v[1]),
                                _dae_value_at(_dae_get(channels, "Y"), t, v[2]),
                                _dae_value_at(_dae_get(channels, "Z"), t, v[3])) for t in times]
    push!(tracks, _dae_track(label, () -> KeyframeTrack(target, property, times, values, step)))
    return tracks
end

function _dae_quaternion_track!(tracks, target, times, quaternions, channels, label)
    interpolation = _dae_interpolation(channels, false) === :step ? :step : :slerp
    push!(tracks, _dae_track(label, () -> QuaternionKeyframeTrack(target, :rotation, times,
                                                                 quaternions, interpolation)))
    return tracks
end

_dae_qdot(a::Quaternion, b::Quaternion) = a.x * b.x + a.y * b.y + a.z * b.z + a.w * b.w
_dae_qneg(q::Quaternion) = Quaternion(-q.x, -q.y, -q.z, -q.w)

# buildRotateTrack (ColladaComposer.js:404-488): every rotate of the node,
# the animated one at its value at each time.
function _dae_rotate_track!(st::_DAEState, tracks, target::AbstractObject3D, sid::String,
                            channels::_DAEChannels, node::_DAENode, label::String)
    angle = _dae_get(channels, "ANGLE")
    angle === nothing && (angle = _dae_get(channels, "default"))
    angle === nothing && return tracks
    times = copy(angle.times)
    isempty(times) && return tracks
    _dae_check_sorted(angle, label)
    rotations = Tuple{String,_DAETransform}[]
    for rsid in node.transform_order
        _dae_get(node.transforms, rsid) == "rotate" && push!(rotations, (rsid, node.transform_data[rsid]))
    end
    _dae_work!(st, length(times) * (length(rotations) + 1))
    quaternions = Vector{Quaternion{Float64}}(undef, length(times))
    previous = Quaternion()
    for (i, time) in enumerate(times)
        q = Quaternion()
        for (rsid, info) in rotations
            v = info.values
            degrees = rsid == sid ? _dae_value_at(angle, time, v[4]) : v[4]
            q = _dae_qmul(q, _dae_axis_angle(v[1], v[2], v[3], degrees * _DAE_DEG2RAD))
        end
        i > 1 && _dae_qdot(previous, q) < 0 && (q = _dae_qneg(q))
        previous = q
        quaternions[i] = q
    end
    return _dae_quaternion_track!(tracks, target, times, quaternions, channels, label)
end

# buildHierarchyRotateTrack (ColladaComposer.js:2946-2995).
function _dae_hierarchy_rotate_track!(tracks, target::Group, channels::_DAEChannels,
                                      info::_DAETransform, label::String)
    angle = _dae_get(channels, "ANGLE")
    angle === nothing && (angle = _dae_get(channels, "default"))
    angle === nothing && return tracks
    times = copy(angle.times)
    isempty(times) && return tracks
    _dae_check_sorted(angle, label)
    v = info.values
    quaternions = Vector{Quaternion{Float64}}(undef, length(times))
    previous = Quaternion()
    for (i, time) in enumerate(times)
        q = _dae_axis_angle(v[1], v[2], v[3], _dae_value_at(angle, time, v[4]) * _DAE_DEG2RAD)
        i > 1 && _dae_qdot(previous, q) < 0 && (q = _dae_qneg(q))
        previous = q
        quaternions[i] = q
    end
    return _dae_quaternion_track!(tracks, target, times, quaternions, channels, label)
end

# buildMatrixTracks with prepareAnimationData, transformAnimationData,
# createMissingKeyframes and createKeyframeTracks (ColladaComposer.js:309-352,
# 736-923). Keyframes are keyed by time as JavaScript object keys are
# (String(time): -0 and 0 are one key); a value read outside its array is
# undefined and counts as missing.
function _dae_matrix_tracks!(tracks, target::AbstractObject3D, channels::_DAEChannels,
                             node::_DAENode, label::String)
    slot = Dict{Float64,Int}()
    times = Float64[]
    values = Float64[]     # 16 per keyframe, row by row
    present = Bool[]
    # data[time][j] = values[offset]: an offset outside the array (or not a
    # whole number) reads undefined.
    function assign!(k, j, source, offset)
        defined = isinteger(offset) && 0 <= offset < length(source)
        present[16(k - 1) + j + 1] = defined
        defined && (values[16(k - 1) + j + 1] = source[Int(offset) + 1])
        return nothing
    end
    for member in _dae_keys(channels)
        c = channels.dict[member]
        c.array_syntax && c.indices === nothing &&
            _dae_error("$label combines member and array selection")
        stride = c.stride
        # for (j = 0; j < stride; j++): elements past the 16th are never read.
        nloop = (isnan(stride) || stride <= 0) ? 0 : stride >= 16 ? 16 : Int(ceil(stride))
        for (i, t) in enumerate(c.times)
            isnan(t) && _dae_error("$label input times contain NaN")
            key = t == 0 ? 0.0 : t
            k = get(slot, key, 0)
            if k == 0
                push!(times, key)
                append!(values, ntuple(_ -> 0.0, 16))
                append!(present, ntuple(_ -> false, 16))
                k = slot[key] = length(times)
            end
            offset = (i - 1) * stride
            if c.array_syntax
                i0 = length(c.indices) >= 1 ? c.indices[1] : NaN
                i1 = length(c.indices) >= 2 ? c.indices[2] : NaN
                index = i0 + 4 * i1
                (isinteger(index) && 0 <= index <= 15) && assign!(k, Int(index), c.values, offset)
            else
                for j in 0:(nloop - 1)
                    assign!(k, j, c.values, offset + j)
                end
            end
        end
    end
    nk = length(times)
    nk == 0 && return tracks
    order = sortperm(times; alg=MergeSort)
    times = times[order]
    sorted_values = Vector{Float64}(undef, 16nk)
    sorted_present = Vector{Bool}(undef, 16nk)
    for (new, old) in enumerate(order)
        for j in 1:16
            sorted_values[16(new - 1) + j] = values[16(old - 1) + j]
            sorted_present[16(new - 1) + j] = present[16(old - 1) + j]
        end
    end
    # defaultMatrix = nodeData.matrix transposed: its elements row by row.
    m = node.matrix
    next_present = Vector{Int}(undef, nk)
    for j in 0:15
        default = mat4_get(m, j ÷ 4 + 1, j % 4 + 1)
        idx(k) = 16(k - 1) + j + 1
        if !any(k -> sorted_present[idx(k)], 1:nk)
            for k in 1:nk
                sorted_values[idx(k)] = default
            end
            continue
        end
        following = 0
        for k in nk:-1:1
            sorted_present[idx(k)] && (following = k)
            next_present[k] = following
        end
        for k in 1:nk
            sorted_present[idx(k)] && continue
            # getPrev finds keyframe k - 1, which is present or already filled.
            next = next_present[k]
            if k == 1
                sorted_values[idx(k)] = sorted_values[idx(next)]
            elseif next == 0
                sorted_values[idx(k)] = sorted_values[idx(k - 1)]
            else
                pt, nt = times[k - 1], times[next]
                pv, nv = sorted_values[idx(k - 1)], sorted_values[idx(next)]
                sorted_values[idx(k)] = nt - pt == 0 ? pv : (times[k] - pt) * (nv - pv) / (nt - pt) + pv
            end
        end
    end
    positions = Vector{Vec3{Float64}}(undef, nk)
    quaternions = Vector{Quaternion{Float64}}(undef, nk)
    scales = Vector{Vec3{Float64}}(undef, nk)
    for k in 1:nk
        position, quaternion, scale = mat4_decompose(_dae_rows(sorted_values, 16(k - 1), "$label keyframe"))
        positions[k] = position
        quaternions[k] = quaternion
        scales[k] = scale
    end
    push!(tracks, _dae_track(label, () -> KeyframeTrack(target, :position, copy(times), positions, :linear)))
    push!(tracks, _dae_track(label, () -> QuaternionKeyframeTrack(target, :rotation, copy(times), quaternions, :slerp)))
    push!(tracks, _dae_track(label, () -> KeyframeTrack(target, :scale, copy(times), scales, :linear)))
    return tracks
end

# buildAnimation (ColladaComposer.js:134-201) with collectDeferredPivotAnimation.
function _dae_build_animation(st::_DAEState, key::String, anim::_DAEAnimation)
    tracks = AbstractKeyframeTrack[]
    label = "animation \"$(replace(key, '\0' => ""))\""
    aggregated = _dae_aggregate(anim, label)
    for node_id in _dae_keys(aggregated)
        node = _dae_get(st.nodes, node_id)
        node === nothing && continue
        by_sid = aggregated.dict[node_id]
        if _dae_has_pivot(node)
            deferred = _dae_get(st.deferred, node_id)
            deferred === nothing && (deferred = _dae_set!(st.deferred, node_id, _DAEObj{_DAEChannels}()))
            for sid in _dae_keys(by_sid)
                members = _dae_get(deferred, sid)
                members === nothing && (members = _dae_set!(deferred, sid, _DAEChannels()))
                for member in _dae_keys(by_sid.dict[sid])
                    _dae_set!(members, member, by_sid.dict[sid].dict[member])
                end
            end
            continue
        end
        object = _dae_get_node(st, node_id, label)
        rotation_built = false
        for sid in _dae_keys(by_sid)
            type = _dae_get(node.transforms, sid)
            channels = by_sid.dict[sid]
            tlabel = "$label node \"$node_id\" $sid"
            if type == "matrix"
                _dae_matrix_tracks!(tracks, object, channels, node, tlabel)
            elseif type == "translate"
                _dae_vector_track!(tracks, object, :position, channels, node.transform_data[sid], tlabel)
            elseif type == "rotate"
                rotation_built || _dae_rotate_track!(st, tracks, object, sid, channels, node, tlabel)
                rotation_built = true
            elseif type == "scale"
                _dae_vector_track!(tracks, object, :scale, channels, node.transform_data[sid], tlabel)
            end
        end
    end
    return tracks
end

function _dae_get_animation(st::_DAEState, id::String)
    anim = _dae_get(st.animations, id)
    anim === nothing && _dae_error("an animation clip instances animation \"$id\", which is not defined")
    anim.build === nothing && (anim.build = _dae_build_animation(st, id, anim))
    return anim.build
end

# new AnimationClip(name, duration, tracks): a negative duration is reset
# from the tracks (AnimationClip.js constructor).
function _dae_clip(name::String, duration::Float64, tracks::Vector{AbstractKeyframeTrack})
    return _fmt_with_context("$_DAE_CONTEXT: animation clip \"$name\"") do
        duration < 0 ? AnimationClip(name, tracks) : AnimationClip(name, duration, tracks)
    end
end

# buildAnimationClip (ColladaComposer.js:926-948).
function _dae_build_clip(st::_DAEState, clip::_DAEClip)
    tracks = AbstractKeyframeTrack[]
    for id in clip.animations
        append!(tracks, _dae_get_animation(st, id))
    end
    duration = clip.stop - clip.start
    return _dae_clip(clip.name, _dae_truthy(duration) ? duration : -1.0, tracks)
end

# buildDeferredPivotAnimationTracks and buildTransformHierarchyTracks
# (ColladaComposer.js:2846-2899).
function _dae_deferred_tracks!(st::_DAEState, tracks)
    for node_id in _dae_keys(st.deferred)
        node = _dae_get(st.nodes, node_id)
        node === nothing && continue
        groups = get(st.transform_nodes, node_id, nothing)
        groups === nothing && continue   # "Transform hierarchy not found for node"
        by_sid = st.deferred.dict[node_id]
        for sid in _dae_keys(by_sid)
            target = get(groups, sid, nothing)
            target === nothing && continue
            type = _dae_get(node.transforms, sid)
            channels = by_sid.dict[sid]
            label = "node \"$node_id\" $sid"
            if type == "translate"
                _dae_vector_track!(tracks, target, :position, channels, node.transform_data[sid], label)
            elseif type == "rotate"
                _dae_hierarchy_rotate_track!(tracks, target, channels, node.transform_data[sid], label)
            elseif type == "scale"
                _dae_vector_track!(tracks, target, :scale, channels, node.transform_data[sid], label)
            end
        end
    end
    return tracks
end

# setupAnimations (ColladaComposer.js:952-1000 region, 805-846).
function _dae_setup_animations!(st::_DAEState)
    if isempty(st.clips)
        isempty(st.animations) && return nothing
        tracks = AbstractKeyframeTrack[]
        for id in _dae_keys(st.animations)
            append!(tracks, _dae_get_animation(st, id))
        end
        _dae_deferred_tracks!(st, tracks)
        push!(st.clip_list, _dae_clip("default", -1.0, tracks))
    else
        for id in _dae_keys(st.clips)
            clip = st.clips.dict[id]
            clip.build === nothing && (clip.build = _dae_build_clip(st, clip))
            push!(st.clip_list, clip.build)
        end
    end
    return nothing
end

# ------------------------------ kinematics ------------------------------

# The value querySelector('[attr="' + value + '"]') matches: the CSS string
# token with its escapes decoded (CSS Syntax 3, "consume a string token" and
# "consume an escaped code point"). A quote or line break that is not escaped
# leaves the selector invalid (three.js throws a SyntaxError).
function _dae_css_string(value::String, what::String)
    occursin('\\', value) || any(c -> c == '"' || c == '\n' || c == '\r' || c == '\f', value) ||
        return value
    out = IOBuffer()
    s = collect(value)
    i = 1
    n = length(s)
    ishex(c) = ('0' <= c <= '9') || ('a' <= c <= 'f') || ('A' <= c <= 'F')
    while i <= n
        c = s[i]
        if c == '"' || c == '\n' || c == '\r' || c == '\f'
            _dae_error("$what \"$value\" makes an invalid CSS attribute selector")
        elseif c != '\\'
            write(out, c)
            i += 1
            continue
        end
        if i == n
            # The final backslash escapes the closing quote: the string runs
            # on to the end of the selector, which closes it.
            write(out, "\"]")
            break
        end
        d = s[i + 1]
        if d == '\n' || d == '\f'
            i += 2                                   # an escaped newline is dropped
        elseif d == '\r'
            i += (i + 2 <= n && s[i + 2] == '\n') ? 3 : 2
        elseif ishex(d)
            j = i + 1
            code = UInt32(0)
            while j <= n && j <= i + 6 && ishex(s[j])
                code = code * UInt32(16) + UInt32(parse(Int, s[j]; base=16))
                j += 1
            end
            # one whitespace after the digits belongs to the escape
            if j <= n && (s[j] == ' ' || s[j] == '\t' || s[j] == '\n' || s[j] == '\f')
                j += 1
            elseif j <= n && s[j] == '\r'
                j += (j + 1 <= n && s[j + 1] == '\n') ? 2 : 1
            end
            write(out, (code == 0 || 0xd800 <= code <= 0xdfff || code > 0x10ffff) ? '�' : Char(code))
            i = j
        else
            write(out, d)
            i += 2
        end
    end
    return String(take!(out))
end

# The first element under the root, in document order, for each value of
# attribute `name` (collada.querySelector('[name="value"]')).
function _dae_attr_index(doc::_XMLDoc, name::String)
    index = Dict{String,Int}()
    for node in eachindex(doc.kind)
        (doc.kind[node] == _XML_ELEMENT && node != doc.root) || continue
        value = _xml_attr(doc, node, name)
        value === nothing || haskey(index, value) || (index[value] = node)
    end
    return index
end

# buildTransformList (ColladaComposer.js:2196-2251) of the element whose id
# querySelector('[id="' + node.id + '"]') finds.
function _dae_transform_list(st::_DAEState, ids::Dict{String,Int}, element::Int)
    doc = st.doc
    id = something(_xml_attr(doc, element, "id"), "")
    xml = get(ids, _dae_css_string(id, "the id of an element bound to a joint"), 0)
    xml == 0 && _dae_error("no element has the id \"$id\" of an element bound to a joint")
    transforms = _DAEKinTransform[]
    for c in _xml_children(doc, xml)
        doc.kind[c] == _XML_ELEMENT || continue
        tag = _dae_tag(doc, c)
        tag in ("matrix", "translate", "scale", "rotate") || continue
        push!(transforms, _DAEKinTransform(_xml_attr(doc, c, "sid"), tag, _dae_floats(doc, c)))
    end
    _dae_work!(st, length(transforms) + 1)
    return transforms
end

# setupKinematics (ColladaComposer.js:2015-2076): the first kinematics model
# and kinematics scene (JavaScript key order), joints connected to the objects
# of the first visual scene named like the element that holds each
# bind_joint_axis target (the last such object in traversal order).
function _dae_setup_kinematics(st::_DAEState)
    (isempty(st.kinematics_models) || isempty(st.kinematics_scenes)) && return nothing
    model = st.kinematics_models.dict[first(_dae_keys(st.kinematics_models))]
    axes = st.kinematics_scenes.dict[first(_dae_keys(st.kinematics_scenes))]
    isempty(st.visual_scenes) && _dae_error("the document has kinematics but no visual scene")
    visual = st.visual_scenes.dict[first(_dae_keys(st.visual_scenes))]
    bindings = Dict{String,_DAEJointBinding}()
    positions = Dict{String,Float64}()
    if !isempty(axes)
        doc = st.doc
        sids = _dae_attr_index(doc, "sid")
        ids = _dae_attr_index(doc, "id")
        named = Dict{String,AbstractObject3D}()
        traverse(visual.build, o -> (named[o.name] = o; _dae_work!(st, 1)))
        for axis in axes
            target = get(sids, _dae_css_string(axis.target, "bind_joint_axis target"), 0)
            target == 0 && continue
            element = doc.parent[target]
            name = _xml_attr(doc, element, "name")
            joint = _dae_get(model.joints, axis.joint_index)
            transforms = _dae_transform_list(st, ids, element)
            object = name === nothing ? nothing : get(named, name, nothing)
            object === nothing && continue
            joint === nothing &&
                _dae_error("bind_joint_axis \"$(axis.target)\" binds joint \"$(axis.joint_index)\", " *
                           "which the kinematics model does not define")
            bindings[axis.joint_index] = _DAEJointBinding(object, transforms, joint)
            positions[axis.joint_index] = joint.zero_position
        end
    end
    joints = Dict{String,Union{Nothing,ColladaJoint}}(k => model.joints.dict[k] for k in model.joints.keys)
    return ColladaKinematics(joints, _dae_keys(model.joints), bindings, positions)
end

"""
    ColladaAsset

What [`parse_collada`](@ref) and [`load_collada`](@ref) return, as three.js
`ColladaLoader.parse` does:

- `scene`: the visual scene that the document's `<scene>` instantiates, a [`Group`](@ref)
  named after it, rotated by (-π/2, 0, 0) for a `Z_UP` asset and scaled by
  the asset's `unit meter` (an empty [`Scene`](@ref) for empty text);
- `animations`: a vector of [`AnimationClip`](@ref), one per
  `<animation_clip>`, or a single clip named `"default"` holding every
  animation when the document has animations but no clips;
- `kinematics`: a [`ColladaKinematics`](@ref) when the document has a
  `<kinematics_model>` and an `<instance_kinematics_scene>` (three.js
  `kinematics`), otherwise `nothing` (three.js returns an empty object);
- `missing_textures`: the [`MissingTexture`](@ref) records of the images
  left out under `missing_textures=:skip` (empty otherwise).

`ColladaAsset(scene, animations)` makes an asset without kinematics, and
`ColladaAsset(scene, animations, kinematics)` one without missing textures.
"""
struct ColladaAsset
    scene::AbstractObject3D
    animations::Vector{AnimationClip}
    kinematics::Union{Nothing,ColladaKinematics}
    missing_textures::Vector{MissingTexture}
end
# Untyped, as the two- and three-field default constructors were: the
# arguments are converted to the field types.
ColladaAsset(scene, animations) = ColladaAsset(scene, animations, nothing)
ColladaAsset(scene, animations, kinematics) = ColladaAsset(scene, animations, kinematics, MissingTexture[])

function _dae_binding(asset::ColladaAsset, joint::Union{AbstractString,Integer})
    kinematics = asset.kinematics
    kinematics === nothing && _dae_error("the asset has no kinematics")
    # A JavaScript object key: an integer is its decimal string.
    key = String(string(joint))
    binding = get(kinematics.bindings, key, nothing)
    binding === nothing && _dae_error("joint \"$key\" is not bound to an object of the visual scene")
    return kinematics, key, binding
end

"""
    collada_joint_value(asset::ColladaAsset, joint) -> Float64

The value of kinematics joint `joint` of a loaded COLLADA asset, three.js
r186 `kinematics.getJointValue(jointIndex)`: the joint's `zero_position` (0)
until [`collada_set_joint_value!`](@ref) sets it. `joint` is the joint's key
in [`ColladaKinematics`](@ref)`.joints` (its `sid`, the joint index of a
`bind_joint_axis`); an integer is converted to its decimal string, as a
JavaScript object key is.

Raises an `ArgumentError` when the asset has no kinematics or no
`bind_joint_axis` connected that joint to an object of the visual scene
(three.js warns and returns `undefined`).
"""
function collada_joint_value(asset::ColladaAsset, joint::Union{AbstractString,Integer})
    kinematics, key, _ = _dae_binding(asset, joint)
    return kinematics.positions[key]
end

"""
    collada_set_joint_value!(asset::ColladaAsset, joint, value::Real) -> ColladaAsset

Move kinematics joint `joint` of a loaded COLLADA asset to `value`, as
three.js r186 `kinematics.setJointValue(jointIndex, value)` does: the object
bound to the joint gets the product, in document order, of the transforms
of its COLLADA node, where each transform whose `sid` contains `joint`
becomes the joint's motion (a rotation by `value` degrees about the joint
axis for a revolute joint, a translation by `value` times the axis for a
prismatic one), decomposed into its position, rotation (in the object's
Euler order) and scale. `joint` is a key as in
[`collada_joint_value`](@ref), which returns `value` afterwards. Only that
object's `position`, `rotation` and `scale` change.

Where the product is not a rotation times a scale (a joint or `<rotate>`
axis that is not unit length, or a non-uniform scale under a rotation),
`Matrix4.decompose` gives three.js a quaternion that is not unit length,
which it keeps and composes; Diff3D stores the rotation as Euler angles, a
pure rotation, so the object's matrix then differs from three.js's by an
amount that grows with the departure from a rotation (about `6e-8` for an
axis of length 0.97). For a unit axis it matches three.js to rounding.

Where three.js warns and changes nothing, an `ArgumentError` is raised: a
joint that is not bound, a value outside the joint's limits, or a static
joint. A value that is not finite, or transforms that give a matrix that is
not finite, raise too; the object is not changed when an error is raised.
"""
function collada_set_joint_value!(asset::ColladaAsset, joint::Union{AbstractString,Integer}, value::Real)
    kinematics, key, binding = _dae_binding(asset, joint)
    j = binding.joint
    v = Float64(value)
    isfinite(v) || _dae_error("joint \"$key\" value $v is not finite")
    (v > j.limits.max || v < j.limits.min) &&
        _dae_error("joint \"$key\" value $v is outside of its limits " *
                   "(min: $(_fmt_number(j.limits.min)), max: $(_fmt_number(j.limits.max)))")
    j.static && _dae_error("joint \"$key\" is static")
    m = Mat4{Float64}()
    for t in binding.transforms
        a = t.values
        at(i) = i <= length(a) ? a[i] : NaN
        if t.sid !== nothing && !isempty(t.sid) && occursin(key, t.sid)
            axis = j.axis
            m = m * (j.type == "revolute" ? _dae_rotation(axis.x, axis.y, axis.z, v * _DAE_DEG2RAD) :
                     _dae_translation(axis.x * v, axis.y * v, axis.z * v))
        elseif t.type == "matrix"
            # Matrix4.fromArray(array).transpose(): the values row by row.
            m = m * Mat4{Float64}(ntuple(k -> at(4 * ((k - 1) % 4) + (k - 1) ÷ 4 + 1), 16))
        elseif t.type == "translate"
            m = m * _dae_translation(at(1), at(2), at(3))
        elseif t.type == "scale"
            m = m * _dae_scaling(at(1), at(2), at(3))
        else
            m = m * _dae_rotation(at(1), at(2), at(3), at(4) * _DAE_DEG2RAD)
        end
    end
    # object.matrix.decompose(position, quaternion, scale), checked before
    # anything is changed. Setting the quaternion updates the rotation in the
    # object's own Euler order (Object3D's onChange: rotation.setFromQuaternion).
    object = binding.object
    position, quaternion, scale = mat4_decompose(m)
    rotation = euler_from_quaternion(quaternion, get_rotation(object).order)
    all(isfinite, (position.x, position.y, position.z, scale.x, scale.y, scale.z,
                   rotation.x, rotation.y, rotation.z)) ||
        _dae_error("joint \"$key\" value $v gives a transform that is not finite")
    object.position = position
    object.rotation = rotation
    object.scale = scale
    kinematics.positions[key] = v
    return asset
end

"""
    parse_collada(text; base_path=".", missing_textures=:error, missing_texture_report=nothing) -> ColladaAsset

Read a COLLADA (`.dae`) document as three.js r186 `ColladaLoader.parse`
does, returning a [`ColladaAsset`](@ref). Read, in three.js's order and with
its defaults:

- `<asset>`: `unit meter` scales the scene and `up_axis` `Z_UP` rotates it;
- `library_geometries`: `<triangles>`, `<polylist>`, `<polygons>`, `<lines>`
  and `<linestrips>` with any number of inputs at shared or separate offsets
  (`VERTEX` with `POSITION`, `NORMAL`, `COLOR`, `TEXCOORD` and `TEXCOORD1`,
  `set` numbers appended to the semantic), as non-indexed geometry; quads are
  split into two triangles and larger polygons are ear-clipped;
  `TEXCOORD1` becomes the `:uv2` attribute;
- `library_effects` / `library_materials` (`profile_COMMON`): `constant`
  gives a [`MeshBasicMaterial`](@ref), `lambert` a
  [`MeshLambertMaterial`](@ref), `phong` and `blinn` a
  [`MeshPhongMaterial`](@ref); colours are converted from sRGB; diffuse,
  specular, bump, ambient and emission textures through samplers and
  surfaces or image ids; `transparent`/`transparency` with the `A_ONE`,
  `RGB_ZERO`, `A_ZERO` and `RGB_ONE` modes; `double_sided` and the texture
  `extra` wrap, offset and repeat;
- `library_images`: `init_from` paths are resolved against `base_path`
  (`file://` dropped, `%XX` escapes decoded); PNG and JPEG files, and TGA
  files by extension, are decoded into a [`Texture`](@ref) with mipmaps;
- `library_cameras` (perspective `yfov`, orthographic `xmag`/`ymag`) and
  `library_lights` (directional, point, spot, ambient; colour,
  `quadratic_attenuation` as distance, `falloff_angle`);
- `library_visual_scenes` / `library_nodes`: node `matrix`, `translate`,
  `rotate` and `scale` (`lookat` and `skew` are ignored, as in three.js),
  `instance_geometry` with `bind_material`, `instance_node`,
  `instance_camera`, `instance_light`, and `instance_controller` with skin
  controllers, which give [`SkinnedMesh`](@ref)es bound to a
  [`Skeleton`](@ref) of the `JOINT` nodes under its `<skeleton>` roots, four
  weights per vertex, normalised; Maya pivot transforms (`rotatePivot` and
  similar sids) become a chain of groups;
- `library_animations` / `library_animation_clips`: tracks for animated
  `matrix`, `translate`, `rotate` and `scale` transforms (whole values, `X`,
  `Y`, `Z` and `ANGLE` members, matrix elements by index), with `STEP`
  interpolation kept, whole-value `BEZIER` translate and scale tracks
  `:bezier` with their `IN_TANGENT`/`OUT_TANGENT` control points (three.js
  `InterpolateBezier`), and `BEZIER` evaluated where three.js resamples.

Where three.js would throw, return `null`, recurse without end or produce NaN
data, an `ArgumentError` is raised: malformed XML or a `parsererror` element,
a root that is not `<COLLADA>`, a missing `<asset>` or `<scene>`, references
to undefined sources, materials, effects, geometries, controllers, nodes or
visual scenes, indices outside their source, non-integer counts or offsets,
non-finite numbers, a node that contains itself, nesting deeper than 512
levels or more than 250000 objects. Other differences from three.js:

- each `<p>` of a `<polygons>` element is a polygon (three.js reads only the
  last one); `<linestrips>` keep only their last `<p>`, as in three.js;
- polygons with more than four corners are triangulated from their positions
  for every attribute; vertex colours of a `COLOR` input are converted from
  sRGB per colour (three.js converts the components one place early);
  `TEXCOORD1` in `<vertices>` uses its own stride; an accessor without a
  `stride` has stride 1 (the COLLADA default);
- a primitive type bound to several materials becomes a [`Group`](@ref) of
  one object per material group instead of one mesh with a material array;
- line primitives get [`LineBasicMaterial`](@ref)s for constant materials
  too; material names and specular maps of Lambert and constant materials
  are not kept; opacities are clamped to [0, 1];
- a skinned geometry under `instance_geometry` is a [`Mesh`](@ref); images
  that cannot be decoded raise instead of leaving an empty texture, and so do
  image files that do not exist, unless `missing_textures=:skip`.

With `missing_textures=:skip` an image file that does not exist (for a KMZ
model, an image that is not in the archive) leaves its material slot (`map`,
`specular_map`, `normal_map`, `light_map` or `emissive_map`) empty, as three.js
ends up with a texture whose image failed to load, and is recorded as a
[`MissingTexture`](@ref) in the asset's `missing_textures` (and appended to
`missing_texture_report` when that is a vector). The default,
`missing_textures=:error`, raises an `ArgumentError`; any other value raises
one too.

Kinematics are read as three.js reads them: `library_joints`,
`library_kinematics_models` (`<joint>` and `<instance_joint>` with
`<revolute>` or `<prismatic>`, `axis` and `limits`) and the
`<instance_kinematics_scene>` of `<scene>`, whose `bind_joint_axis` elements
connect joints to visual-scene objects; the result is the asset's
`kinematics` (a [`ColladaKinematics`](@ref)), driven with
[`collada_joint_value`](@ref) and [`collada_set_joint_value!`](@ref).
Kinematics links and `library_physics_models`, which three.js parses but
never uses, are not returned. Targets and ids are matched as three.js's
`querySelector('[sid="…"]')` matches them, CSS escapes decoded; one that
makes the selector invalid (an unescaped quote or line break), an element
bound to a joint whose id no element has, and a joint bound to an object
but not defined by the model raise an `ArgumentError`.

Morph controllers are not built, as in three.js r186 (`ColladaParser` warns
"Morph target animation not supported yet"): an `instance_controller` of a
morph controller raises an `ArgumentError` where three.js throws a
`TypeError`.

Whole-value `BEZIER` translate and scale tracks are `:bezier`
[`KeyframeTrack`](@ref)s whose `in_tangents` and `out_tangents` are the
first `6 * length(times)` numbers of the `IN_TANGENT` and `OUT_TANGENT`
sources, one `(time, value)` pair per component and key, as three.js gives
them to `InterpolateBezier` (ColladaComposer.js:712-734). Tangent sources
with fewer numbers (for example one value per component) make three.js sample
NaN; Diff3D keeps such a track linear, as earlier versions built every
whole-value track. Tracks three.js resamples (separate `X`, `Y`, `Z` members,
rotations, matrices) and tracks whose keys mix interpolations stay linear in
both, and three.js stores the tangents as `Float32` where Diff3D keeps them as
parsed.
"""
function parse_collada(text::AbstractString; base_path::AbstractString=".", missing_textures=:error,
                       missing_texture_report::Union{Nothing,Vector{MissingTexture}}=nothing)
    missing = _missing_textures_context(missing_textures, missing_texture_report)
    return _parse_collada(text, String(base_path), nothing, missing)
end

# parse_collada with images read through `image_bytes` (see _DAEState).
function _parse_collada(text::AbstractString, base_path::String, image_bytes::Union{Nothing,Function},
                        missing::Union{Nothing,_MissingTextures}=nothing)
    if isempty(text)
        return ColladaAsset(Scene(; name=""), AnimationClip[])
    end
    doc = _xml_parse(text, _DAE_CONTEXT)
    root = doc.root
    (_dae_tag(doc, root) == "parsererror" || !isempty(_xml_descendants(doc, root, "parsererror"; first_only=true))) &&
        _dae_error("the document contains a parsererror element")
    _dae_tag(doc, root) == "COLLADA" || _dae_error("the root element is <$(_dae_tag(doc, root))>, not <COLLADA>")
    st = _DAEState(doc, base_path, _DAEObj{_DAEAnimation}(), _DAEObj{_DAEClip}(),
                   _DAEObj{_DAEController}(), _DAEObj{String}(), _DAEObj{_DAEEffect}(),
                   _DAEObj{_DAEMaterial}(), _DAEObj{_DAECamera}(), _DAEObj{_DAELight}(),
                   _DAEObj{_DAEGeometry}(), _DAEObj{_DAENode}(), _DAEObj{_DAEVisualScene}(),
                   _DAEObj{Union{Nothing,ColladaJoint}}(), _DAEObj{_DAEKinematicsModel}(),
                   _DAEObj{Vector{_DAEBindJointAxis}}(),
                   0, 0, AnimationClip[], _DAEObj{_DAEObj{_DAEChannels}}(),
                   Dict{String,Dict{String,Group}}(), nothing, Dict{String,Array{Float64,3}}(),
                   0, 0, 0, image_bytes, missing)
    # parseAsset (ColladaParser.js:205-232).
    asset = _xml_first_child_element(doc, root, "asset")
    asset == 0 && _dae_error("the document has no <asset> element")
    unit_node = _xml_first_child_element(doc, asset, "unit")
    unit = (unit_node != 0 && _xml_has_attr(doc, unit_node, "meter")) ?
           _js_parse_float(_xml_attr(doc, unit_node, "meter")) : 1.0
    isfinite(unit) || _dae_error("the asset unit meter is not a finite number")
    up_node = _xml_first_child_element(doc, asset, "up_axis")
    up_axis = up_node == 0 ? "Y_UP" : _dae_text(doc, up_node)
    # ColladaParser.parse (ColladaParser.js:150-164).
    _dae_parse_library!(_dae_parse_animation!, st, root, "library_animations", "animation")
    _dae_parse_library!(_dae_parse_clip!, st, root, "library_animation_clips", "animation_clip")
    _dae_parse_library!(_dae_parse_controller!, st, root, "library_controllers", "controller")
    _dae_parse_library!(_dae_parse_image!, st, root, "library_images", "image")
    _dae_parse_library!(_dae_parse_effect!, st, root, "library_effects", "effect")
    _dae_parse_library!(_dae_parse_material!, st, root, "library_materials", "material")
    _dae_parse_library!(_dae_parse_camera!, st, root, "library_cameras", "camera")
    _dae_parse_library!(_dae_parse_light!, st, root, "library_lights", "light")
    _dae_parse_library!(_dae_parse_geometry!, st, root, "library_geometries", "geometry")
    _dae_parse_library!(_dae_parse_node!, st, root, "library_nodes", "node")
    _dae_parse_library!(_dae_parse_visual_scene!, st, root, "library_visual_scenes", "visual_scene")
    _dae_parse_library!(_dae_parse_library_joint!, st, root, "library_joints", "joint")
    _dae_parse_library!(_dae_parse_kinematics_model!, st, root, "library_kinematics_models", "kinematics_model")
    # library_physics_models (parsePhysicsModel) is read without effect and
    # cannot make three.js throw.
    _dae_parse_library!(_dae_parse_kinematics_scene!, st, root, "scene", "instance_kinematics_scene")
    # ColladaComposer.compose (ColladaComposer.js:78-105): buildLibrary builds
    # every entry again, even one built on demand before.
    for id in _dae_keys(st.animations)
        st.animations.dict[id].build = _dae_build_animation(st, id, st.animations.dict[id])
    end
    for id in _dae_keys(st.clips)
        st.clips.dict[id].build = _dae_build_clip(st, st.clips.dict[id])
    end
    for id in _dae_keys(st.controllers)
        _dae_build_controller!(st, id, st.controllers.dict[id])
    end
    for id in _dae_keys(st.materials)
        st.materials.dict[id].build = _dae_build_material(st, id, st.materials.dict[id])
    end
    for id in _dae_keys(st.cameras)
        st.cameras.dict[id].build = _dae_build_camera(id, st.cameras.dict[id])
    end
    for id in _dae_keys(st.lights)
        st.lights.dict[id].build = _dae_build_light(id, st.lights.dict[id])
    end
    for id in _dae_keys(st.geometries)
        st.geometries.dict[id].build = _dae_build_geometry(id, st.geometries.dict[id])
    end
    for id in _dae_keys(st.visual_scenes)
        st.visual_scenes.dict[id].build = _dae_build_visual_scene(st, st.visual_scenes.dict[id])
    end
    _dae_setup_animations!(st)
    kinematics = _dae_setup_kinematics(st)
    # parseScene (ColladaComposer.js:2792-2797).
    scene_node = _xml_first_child_element(doc, root, "scene")
    scene_node == 0 && _dae_error("the document has no <scene> element")
    instance = _xml_first_child_element(doc, scene_node, "instance_visual_scene")
    instance == 0 && _dae_error("<scene> has no instance_visual_scene")
    url = _dae_ref(_xml_attr(doc, instance, "url"), "instance_visual_scene")
    visual = _dae_get(st.visual_scenes, url)
    visual === nothing && _dae_error("<scene> instances visual scene \"$url\", which is not defined")
    visual.build === nothing && (visual.build = _dae_build_visual_scene(st, visual))
    scene = visual.build
    up_axis == "Z_UP" && (scene.rotation = Euler(-π / 2, 0.0, 0.0))
    scene.scale = scene.scale * unit
    # ColladaLoader.js:124 attaches the clips to the scene.
    scene.animations = st.clip_list
    return ColladaAsset(scene, st.clip_list, kinematics, _missing_textures_list(missing))
end

"""
    load_collada(path; missing_textures=:error, missing_texture_report=nothing) -> ColladaAsset

Read the COLLADA file at `path` with [`parse_collada`](@ref), resolving
images against the file's directory (three.js `LoaderUtils.extractUrlBase`).
The keywords are those of `parse_collada`.
"""
function load_collada(path::AbstractString; missing_textures=:error,
                      missing_texture_report::Union{Nothing,Vector{MissingTexture}}=nothing)
    text = read(path, String)
    return parse_collada(text; base_path=dirname(abspath(path)), missing_textures=missing_textures,
                         missing_texture_report=missing_texture_report)
end

# ------------------------- three.js-named loaders -------------------------

"""
    VTKLoader(path) -> BufferGeometry

Load a `.vtk` or `.vtp` file with [`load_vtk`](@ref), matching three.js
`VTKLoader` naming; like `VTKLoader.load`, the result is the geometry alone,
to be wrapped in a `Mesh` with a material of your choice.
"""
VTKLoader(path::AbstractString) = load_vtk(path)

"""
    ThreeMFLoader(path) -> Group

Load a `.3mf` file with [`load_3mf`](@ref), matching three.js
`ThreeMFLoader` naming; the result is the Group of build items that
`ThreeMFLoader.load` returns.
"""
ThreeMFLoader(path::AbstractString) = load_3mf(path)

"""
    ColladaLoader(path; kwargs...) -> ColladaAsset

Load a `.dae` file with [`load_collada`](@ref) (taking its keywords), matching three.js
`ColladaLoader` naming; images resolve against the file's directory, as
`ColladaLoader.load` resolves them against the URL's base, and the result
holds the `scene` and `animations` three.js returns.
"""
ColladaLoader(path::AbstractString; kwargs...) = load_collada(path; kwargs...)
