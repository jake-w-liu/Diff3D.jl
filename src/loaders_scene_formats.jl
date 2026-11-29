# --------------------------------------------------------------------------
# Scene archive loaders (three.js r186 examples/jsm/loaders/KMZLoader.js), on
# the zip reader, XML document model and Collada loader of loaders_formats.jl.
# --------------------------------------------------------------------------

# ========================== KMZ ==========================

const _KMZ_CONTEXT = "KMZ"
@noinline _kmz_error(msg::AbstractString) = _fmt_error("$_KMZ_CONTEXT: $msg")

# KMZLoader's findFile: the first entry, in JavaScript key order of
# unzipSync's result, whose name ends with the URL (path.slice(-url.length)
# === url, so an empty URL matches only an entry with an empty name). Entry
# names are kept reversed in a trie whose nodes hold the first entry below
# them, so a lookup costs the URL's length however many entries there are.
struct _KMZIndex
    names::Vector{String}               # JavaScript key order
    edges::Dict{Tuple{Int,UInt8},Int}
    first::Vector{Int}                  # node => index into names
    empty::Int                          # index of the entry named "", or 0
end

function _KMZIndex(names::Vector{String})
    edges = Dict{Tuple{Int,UInt8},Int}()
    first = [0]
    empty = 0
    for (r, name) in enumerate(names)
        isempty(name) && empty == 0 && (empty = r)
        first[1] == 0 && (first[1] = r)
        node = 1
        bytes = codeunits(name)
        for k in length(bytes):-1:1
            next = get(edges, (node, bytes[k]), 0)
            if next == 0
                push!(first, r)
                next = length(first)
                edges[(node, bytes[k])] = next
            end
            node = next
        end
    end
    return _KMZIndex(names, edges, first, empty)
end

# Byte suffixes and UTF-16 suffixes agree: both strings are valid UTF-8 and a
# URL starts on a character boundary.
function _kmz_find(index::_KMZIndex, url::String)
    isempty(url) && return index.empty == 0 ? nothing : index.names[index.empty]
    node = 1
    bytes = codeunits(url)
    for k in length(bytes):-1:1
        node = get(index.edges, (node, bytes[k]), 0)
        node == 0 && return nothing
    end
    return index.names[index.first[node]]
end

# new TextDecoder().decode(bytes): a leading byte order mark is dropped and
# malformed UTF-8 becomes U+FFFD (the XML parser replaces it).
function _kmz_decode(bytes::Vector{UInt8})
    start = length(bytes) >= 3 && bytes[1] == 0xef && bytes[2] == 0xbb && bytes[3] == 0xbf ? 4 : 1
    return String(bytes[start:end])
end

# xml.querySelector('Placemark Model Link href'): the first href element in
# document order with a Link ancestor, a Model above that and a Placemark
# above that, matched by local name in any namespace (type selectors in an XML
# document). For descendant combinators the nearest match at each step is
# enough.
function _kmz_model_href(doc::_XMLDoc)
    chain = (_xml_id(doc, "Link"), _xml_id(doc, "Model"), _xml_id(doc, "Placemark"))
    any(==(0), chain) && return 0
    for h in _xml_descendants(doc, doc.root, "href"; local_name=true)
        p = doc.parent[h]
        for (k, want) in enumerate(chain)
            while p != 0 && doc.lname[p] != want
                p = doc.parent[p]
            end
            p == 0 && break
            k == length(chain) && return h
            p = doc.parent[p]
        end
    end
    return 0
end

"""
    parse_kmz(bytes; missing_textures=:error, missing_texture_report=nothing) -> ColladaAsset

Read a KMZ archive (the bytes of a `.kmz` zip file) as three.js r186
`KMZLoader.parse` does: the `.dae` model that `doc.kml` names in its first
`Placemark Model Link href` is read with [`parse_collada`](@ref), and its
images are the archive entries whose names end with the image URL (the first
such entry in the archive's key order), as KMZLoader's URL modifier resolves
them. Without a `doc.kml` the first entry whose name has the extension `dae`
(any case) is read instead. When there is no model to read the result is an
empty `Group` with no animations, as three.js returns `{ scene: new Group() }`;
an `href` that names no entry reads an empty document, which is an empty
`Scene`, as in three.js.

The href text is used exactly as written (no whitespace is trimmed). A PNG,
JPEG or TGA image that is not in the archive raises an `ArgumentError` (three.js
requests the URL from the network and leaves the texture empty when that
fails); with `missing_textures=:skip` its material slot is left empty and it
is recorded in the asset's `missing_textures`, as for [`parse_collada`](@ref),
with the image URL as both `reference` and `path`. Clipping, network links, ground overlays and the rest of KML are not
read, as in three.js.

An `ArgumentError` is raised, where three.js throws, for a malformed or
truncated archive, encrypted entries or a compression other than stored and
deflate, an entry that inflates to more or less than its declared size or past
$(_TMF_MAX_INFLATED) bytes in total, a malformed `doc.kml` (three.js's DOMParser
gives an error document instead), an `href` naming an `Object.prototype` key
such as `constructor` that is not an entry, and an entry named `__proto__`,
which unzipSync stores as the result's prototype. Errors in the model are
those of [`parse_collada`](@ref). Entries that are not read are not
decompressed.
"""
function parse_kmz(data::AbstractVector{UInt8}; missing_textures=:error,
                   missing_texture_report::Union{Nothing,Vector{MissingTexture}}=nothing)
    missing = _missing_textures_context(missing_textures, missing_texture_report)
    zip = _zip_relabel(() -> _zip_archive(data), _KMZ_CONTEXT)
    haskey(zip.entries, "__proto__") &&
        _kmz_error("the archive has an entry named __proto__, which unzipSync stores as the result's prototype")
    budget = Ref(_TMF_MAX_INFLATED)
    read_entry(name) = _zip_relabel(() -> _zip_read(zip, name, budget), _KMZ_CONTEXT)
    index = _KMZIndex(_js_key_order(zip.names))
    images(url::String) = (found = _kmz_find(index, url); found === nothing ? nothing : read_entry(found))
    collada(name) = _parse_collada(_kmz_decode(read_entry(name)), ".", images, missing)
    if haskey(zip.entries, "doc.kml")
        doc = _xml_parse(_kmz_decode(read_entry("doc.kml")), "$_KMZ_CONTEXT doc.kml")
        href = _kmz_model_href(doc)
        if href != 0
            name = _xml_text(doc, href, "$_KMZ_CONTEXT doc.kml")
            haskey(zip.entries, name) && return collada(name)
            # zip[name] is undefined, and TextDecoder reads it as "".
            name in _JS_OBJECT_PROTOTYPE_KEYS &&
                _kmz_error("doc.kml names \"$name\", an Object.prototype key, which KMZLoader cannot decode")
            return parse_collada("")
        end
    else
        # path.split('.').pop().toLowerCase() === 'dae'
        for name in index.names
            dot = findlast('.', name)
            extension = dot === nothing ? name : name[nextind(name, dot):end]
            lowercase(extension) == "dae" && return collada(name)
        end
    end
    return ColladaAsset(Group(; name=""), AnimationClip[])
end

"""
    load_kmz(path; missing_textures=:error, missing_texture_report=nothing) -> ColladaAsset

Read the `.kmz` file at `path` with [`parse_kmz`](@ref), which takes the
keywords.
"""
load_kmz(path::AbstractString; missing_textures=:error,
         missing_texture_report::Union{Nothing,Vector{MissingTexture}}=nothing) =
    parse_kmz(read(path); missing_textures=missing_textures, missing_texture_report=missing_texture_report)

"""
    KMZLoader(path; kwargs...) -> ColladaAsset

Load a `.kmz` file with [`load_kmz`](@ref) (taking its keywords), matching three.js `KMZLoader`
naming; the result holds the `scene` and `animations` of the Collada model.
"""
KMZLoader(path::AbstractString; kwargs...) = load_kmz(path; kwargs...)

# ========================== LWO ==========================
# three.js LWOLoader (examples/jsm/loaders/LWOLoader.js) with lwo/IFFParser.js,
# lwo/LWO2Parser.js and lwo/LWO3Parser.js. IFFParser builds a tree of plain
# JavaScript objects: every chunk writes into a "current form" that FORMs and
# some chunks move, and that falls back to a "parent form" once the reader
# passes the form's end. The tree is kept here as the same objects
# (JavaScript-ordered maps), so chunks land where three.js puts them, and the
# scene is then built from it as LWOTreeParser builds it.

const _LWO_CONTEXT = "LWO"
@noinline _lwo_error(msg::AbstractString) = _fmt_error("$_LWO_CONTEXT: $msg")

# Values in the tree: JavaScript undefined, numbers (Float64), booleans,
# strings, objects (_LWObj), arrays (Vector{Any}) and typed arrays for bulk
# data (Vector{Int}, Vector{Float64}).
struct _LWUndef end
const _LW_UNDEF = _LWUndef()
const _LWObj = _DAEObj{Any}
_lw_obj() = _LWObj()
function _lw_obj(pairs::Pair{String}...)
    o = _LWObj()
    for (k, v) in pairs
        _dae_set!(o, k, v)
    end
    return o
end

# The numbers the built geometry of a file may hold (positions, normals, uvs
# and morph targets over every layer), so a small file that reuses one large
# point list in many layers or morph maps cannot ask for unbounded memory.
const _LWO_MAX_VALUES = 1 << 27

# A name from the file used as a property key. Object.prototype keys would be
# looked up through the prototype in three.js.
function _lw_key(key::String)
    key in _JS_OBJECT_PROTOTYPE_KEYS &&
        _lwo_error("the name $(repr(key)) is an Object.prototype key, which LWOLoader reads through the prototype")
    return key
end

# `o[key]`: undefined for a missing key and for the properties strings,
# numbers and arrays do not have; reading from undefined is a TypeError.
function _lw_get(o, key::String)
    if o isa _LWObj
        v = _dae_get(o, key)
        return v === nothing ? _LW_UNDEF : v
    end
    o === _LW_UNDEF && _lwo_error("a chunk reads \"$key\" of undefined")
    return _LW_UNDEF
end

# `o[key] = value`: a TypeError on undefined and (in module code) on strings
# and numbers; three.js would add a named property to an array, which is
# refused here.
function _lw_set!(o, key::String, value)
    o isa _LWObj && return _dae_set!(o, _lw_key(key), value)
    o === _LW_UNDEF && _lwo_error("a chunk sets \"$key\" on undefined")
    _lwo_error("a chunk sets \"$key\" on a $(o isa AbstractVector ? "list" : "string or number")")
end

_lw_truthy(v) = v === _LW_UNDEF ? false : v isa Bool ? v : v isa Real ? !(iszero(v) || isnan(v)) :
                v isa AbstractString ? !isempty(v) : true

# ---- DataViewReader (IFFParser.js:908-1107) ----

mutable struct _LWOReader
    b::Vector{UInt8}
    off::Int            # 0-based
end

# A DataView or Uint8Array read outside the buffer is a RangeError.
@inline function _lwo_need(r::_LWOReader, n::Int)
    (r.off >= 0 && n >= 0 && r.off + n <= length(r.b)) ||
        _lwo_error("reading $n bytes at byte $(r.off) runs past the end of the $(length(r.b))-byte file")
    return nothing
end
function _lwo_u8(r::_LWOReader)
    _lwo_need(r, 1)
    v = r.b[r.off + 1]
    r.off += 1
    return Int(v)
end
function _lwo_u16(r::_LWOReader)
    _lwo_need(r, 2)
    v = Int(r.b[r.off + 1]) << 8 | Int(r.b[r.off + 2])
    r.off += 2
    return v
end
function _lwo_word(r::_LWOReader)
    _lwo_need(r, 4)
    o = r.off
    v = UInt32(r.b[o + 1]) << 24 | UInt32(r.b[o + 2]) << 16 | UInt32(r.b[o + 3]) << 8 | UInt32(r.b[o + 4])
    r.off += 4
    return v
end
_lwo_u32(r::_LWOReader) = Int(_lwo_word(r))
_lwo_i32(r::_LWOReader) = Int(reinterpret(Int32, _lwo_word(r)))
_lwo_f32(r::_LWOReader) = Float64(reinterpret(Float32, _lwo_word(r)))
function _lwo_f64(r::_LWOReader)
    _lwo_need(r, 8)
    hi = UInt64(_lwo_word(r))
    return reinterpret(Float64, hi << 32 | UInt64(_lwo_word(r)))
end
# getUint64: the low word first.
function _lwo_u64(r::_LWOReader)
    low = _lwo_u32(r)
    return _lwo_u32(r) * 4294967296.0 + low
end
# VX: two bytes, or four when the first is 0xFF (its low three bytes).
function _lwo_vx(r::_LWOReader)
    first = _lwo_u8(r)
    first == 255 && return _lwo_u8(r) * 65536 + _lwo_u8(r) * 256 + _lwo_u8(r)
    return first * 256 + _lwo_u8(r)
end

# The number of records a `while ( offset < finalOffset )` loop of a chunk
# reads from the reader's offset, each `nvx` VX values and then `nbytes` more
# bytes, without moving the reader; reading past the file raises as the loop
# would. The loop then fills arrays of exactly that size.
function _lwo_count_records(r::_LWOReader, final::Int, nvx::Int, nbytes::Int)
    s = _LWOReader(r.b, r.off)
    count = 0
    while s.off < final
        for _ in 1:nvx
            # the VX's first byte, then one or three more
            wide = _lwo_u8(s) == 255
            s.off += wide ? 3 : 1
        end
        s.off += nbytes
        _lwo_need(s, 0)
        count += 1
    end
    return count
end

# The polygons and vertex indices of a POLS chunk (parsePolygonList's loop).
function _lwo_count_polygons(r::_LWOReader, final::Int)
    s = _LWOReader(r.b, r.off)
    polygons = 0
    indices = 0
    while s.off < final
        nv = _lwo_u16(s) & 1023
        for _ in 1:nv
            # the VX's first byte, then one or three more
            wide = _lwo_u8(s) == 255
            s.off += wide ? 3 : 1
        end
        _lwo_need(s, 0)
        polygons += 1
        indices += nv
    end
    return polygons, indices
end

# TextDecoder().decode: a leading byte order mark is dropped and malformed
# UTF-8 becomes U+FFFD.
function _lwo_decode(b::Vector{UInt8}, start::Int, len::Int)
    a = start + 1
    len >= 3 && b[a] == 0xef && b[a + 1] == 0xbb && b[a + 2] == 0xbf && (a += 3)
    s = String(b[a:(start + len)])
    return isvalid(s) ? s : _utf8_replace_invalid(s)
end

# String.length counts UTF-16 code units; stringOffset (IFFParser.js:1203).
_lwo_utf16_length(s::String) = sum(c -> UInt32(c) > 0xffff ? 2 : 1, s; init=0)
_lwo_string_offset(s::String) = (n = _lwo_utf16_length(s); n + 1 + (n + 1) % 2)

# getString(size): undefined for size 0.
function _lwo_string(r::_LWOReader, size::Int)
    size == 0 && return _LW_UNDEF
    _lwo_need(r, size)
    s = _lwo_decode(r.b, r.off, size)
    r.off += size
    return s
end
# getString(): up to the next zero byte, padded to an even length.
function _lwo_string(r::_LWOReader)
    start = r.off
    k = 0 <= start < length(r.b) ? findnext(==(0x00), r.b, start + 1) : nothing
    k === nothing && _lwo_error("the string at byte $start has no terminating zero byte")
    len = k - 1 - start
    s = _lwo_decode(r.b, start, len)
    len += 1
    len += len % 2
    r.off += len
    return s
end
_lwo_id(r::_LWOReader) = _lwo_string(r, 4)::String

# setOffset: an offset outside (0, size) is refused with a console error.
_lwo_set_offset!(r::_LWOReader, o::Int) = (0 < o < length(r.b) && (r.off = o); nothing)

# ---- IFFParser (IFFParser.js:38-905) ----

mutable struct _LWOState
    r::_LWOReader
    tree::_LWObj
    lwo3::Bool
    layer::Any          # currentLayer
    form::Any           # currentForm
    parent::Any         # parentForm
    form_end::Float64   # currentFormEnd (NaN while undefined)
    surface::Any        # currentSurface
    node::Any           # currentNode
    points::Any         # currentPoints
end

const _LWO_SKIPPED_FORMS = Set(["ISEQ", "ANIM", "STCC", "VPVL", "VPRM", "NROT", "WRPW", "WRPH", "FUNC",
    "FALL", "OPAC", "GRAD", "ENVS", "VMOP", "VMBG", "OMAX", "STEX", "CKBG", "CKEY", "VMLA", "VMLB"])
const _LWO_OPEN_FORMS = Set(["META", "NNDS", "NODS", "NDTA", "ADAT", "AOVS", "BLOK", "IBGC", "IOPC",
    "IIMG", "TXTR"])
const _LWO_TEXTURE_ATTRIBUTE_FORMS = Dict("ISCL" => "scale", "IPOS" => "position", "IROT" => "rotation",
    "IFAL" => "falloff", "IBMP" => "amplitude", "IUTD" => "uTiles", "IVTD" => "vTiles")
const _LWO_COMMON_SKIPPED_CHUNKS = ["ICON", "VMPA", "BBOX", "NORM", "PRE ", "POST", "KEY ", "SPAN",
    "TIME", "CLRS", "CLRA", "FILT", "DITH", "CONT", "BRIT", "SATR", "HUE ", "GAMM", "NEGA", "IFLT",
    "PFLT", "PROJ", "AXIS", "AAST", "PIXB", "STCK", "VALU", "PNAM", "INAM", "GRST", "GREN", "GRPT",
    "FKEY", "IKEY", "CSYS", "OPAQ", "CMAP", "NLOC", "NZOM", "NVER", "NSRV", "NCRD", "NMOD", "NSEL",
    "NPRW", "NPLA", "VERS", "ENUM", "TAG ", "CGMD", "CGTY", "CGST", "CGEN", "CGTS", "CGTE", "OSMP",
    "OMDE", "OUTR", "FLAG", "TRNL", "GLOW", "SHRP", "RFOP", "RSAN", "TROP", "RBLR", "TBLR", "CLRH",
    "CLRF", "ADTR", "LINE", "ALPH", "VCOL", "ENAB"]
const _LWO3_SKIPPED_CHUNKS = Set(_LWO_COMMON_SKIPPED_CHUNKS)
const _LWO2_SKIPPED_CHUNKS = Set(vcat(_LWO_COMMON_SKIPPED_CHUNKS,
    ["AUVO", "PROC", "FUNC", "NVSK", "WRPW", "WRPH", "NODS", "OPAC", "GVAL"]))
const _LWO_TEXTURE_NODE_CHUNKS = Set(["IPIX", "IMIP", "IMOD", "AMOD", "IINV", "INCR", "IAXS", "IFOT",
    "ITIM", "IWRL", "IUTI", "IINX", "IINY", "IINZ", "IREF"])
const _LWO_SURFACE_VALUES = Dict("LUMI" => "Luminosity", "SPEC" => "Specular", "DIFF" => "Diffuse",
    "REFL" => "Reflection", "GLOS" => "Glossiness")
const _LWO_FORM_STRINGS = Dict("DESC" => "description", "TEXT" => "comment", "CMNT" => "comment",
    "NCOM" => "comment", "NAME" => "channelName", "OREF" => "referenceObject", "NRNM" => "realName",
    "FNAM" => "fileName")
const _LWO_FORM_LISTS = Dict("INME" => "nodeName", "IINN" => "inputNodeName", "IINM" => "inputName",
    "IONM" => "inputOutputName")

_lwo_list(st::_LWOState, key::String) = _lw_get(st.tree, key)::Vector{Any}

# setupForm
function _lwo_setup_form!(st::_LWOState, type::String, len::Int)
    _lw_key(type)
    _lw_truthy(st.form) || (st.form = st.node)
    st.form_end = st.r.off + len
    st.parent = st.form
    existing = _lw_get(st.form, type)
    if _lw_truthy(existing)
        st.form = existing          # "form already exists on parent"
    else
        o = _lw_obj()
        _lw_set!(st.form, type, o)
        st.form = o
    end
    return nothing
end

# parseSurfaceForm (LWO3) and parseSurfaceLwo2.
function _lwo_surface!(st::_LWOState, len::Int, lwo3::Bool)
    r = st.r
    lwo3 && (r.off += 8)
    name = _lwo_string(r)
    s = _lw_obj("attributes" => _lw_obj(), "connections" => _lw_obj(), "name" => name)
    lwo3 && _dae_set!(s, "inputName", name)
    _dae_set!(s, "nodes", _lw_obj())
    _dae_set!(s, "source", _lwo_string(r))
    materials = _lw_get(st.tree, "materials")
    _lw_set!(materials, name, s)
    st.surface = s
    st.parent = materials
    st.form = s
    st.form_end = r.off + len
    return nothing
end

function _lwo_xval!(st::_LWOState, type::String, len::Int, three::Bool)
    r = st.r
    end_offset = r.off + len - 4
    r.off += 8
    value = three ? _lw_obj("x" => _lwo_f32(r), "y" => _lwo_f32(r), "z" => _lwo_f32(r)) : _lwo_f32(r)
    _lw_set!(st.form, type, value)
    _lwo_set_offset!(r, end_offset)
    return nothing
end

# parseForm (IFFParser.js:130-307).
function _lwo_form!(st::_LWOState, len::Int)
    r = st.r
    type = _lwo_id(r)
    if type in _LWO_SKIPPED_FORMS || type == "ENVL"
        r.off += len - 4
    elseif type in _LWO_OPEN_FORMS
        # sub-chunks and forms go into the current form
    elseif haskey(_LWO_TEXTURE_ATTRIBUTE_FORMS, type)
        r.off += 48
        key = _LWO_TEXTURE_ATTRIBUTE_FORMS[type]
        value = type in ("ISCL", "IPOS", "IROT", "IFAL") ? Any[_lwo_f32(r), _lwo_f32(r), _lwo_f32(r)] : _lwo_f32(r)
        _lw_set!(st.node, key, value)
        r.off += 2
    elseif type == "CLIP"
        if !st.lwo3
            _lwo_form!(st, len)
        elseif _lwo_id(r) == "FORM"
            # a clip inside a surface node
            r.off += 16
            _lw_set!(st.node, "fileName", _lwo_string(r))
        else
            _lwo_set_offset!(r, r.off - 4)
            st.form_end = r.off + len
            st.parent = st.form
            r.off += 8
            texture = _lw_obj("index" => Float64(_lwo_u32(r)))
            push!(_lwo_list(st, "textures"), texture)
            st.form = texture
        end
    elseif type == "STIL"
        r.off += 8
        _lw_set!(st.form, "fileName", _lwo_string(r))
    elseif type == "XREF"
        r.off += 8
        index = Float64(_lwo_u32(r))
        _lw_set!(st.form, "referenceTexture", _lw_obj("index" => index, "refName" => _lwo_string(r)))
    elseif type == "IMST"
        r.off += 8
        _lw_set!(st.form, "mipMapLevel", _lwo_f32(r))
    elseif type == "SURF"
        _lwo_surface!(st, len, true)
    elseif type == "VALU"
        r.off += 8
        kind = _lwo_string(r)
        if kind == "double"
            _lw_set!(st.form, "value", _lwo_u64(r))
        elseif kind == "int"
            _lw_set!(st.form, "value", Float64(_lwo_u32(r)))
        elseif kind == "vparam"
            r.off += 24
            _lw_set!(st.form, "value", _lwo_f64(r))
        elseif kind == "vparam3"
            r.off += 24
            _lw_set!(st.form, "value", Any[_lwo_f64(r), _lwo_f64(r), _lwo_f64(r)])
        end
    elseif type == "NTAG"
        r.off += 8
        node = _lw_obj("name" => _lwo_string(r))
        st.form = node
        st.node = node
        st.form_end = r.off + len
    elseif type == "ATTR" || type == "SATR"
        _lwo_setup_form!(st, "attributes", len)
    elseif type == "NCON"
        st.form_end = r.off + len
        st.parent = st.form
        st.form = _lw_get(st.surface, "connections")
    elseif type == "SSHA"
        st.parent = st.form
        st.form = st.surface
        _lwo_setup_form!(st, "surfaceShader", len)
    elseif type == "SSHD"
        _lwo_setup_form!(st, "surfaceShaderData", len)
    elseif type == "ENTR"
        r.off += 8
        name = _lwo_string(r)
        st.form = _lw_get(st.node, "attributes")
        _lwo_setup_form!(st, name, len)
    elseif type == "IMAP"
        st.form_end = r.off + len
        st.parent = st.form
        maps = _lw_get(st.form, "maps")
        if !_lw_truthy(maps)
            maps = Any[]
            _lw_set!(st.form, "maps", maps)
        end
        maps isa Vector{Any} || _lwo_error("an IMAP form adds to maps, which is not a list")
        map = _lw_obj()
        push!(maps, map)
        st.form = map
        r.off += 10
    elseif type == "TAMP"
        _lwo_xval!(st, "amplitude", len, false)
    elseif type == "TMAP"
        _lwo_setup_form!(st, "textureMap", len)
    elseif type == "CNTR" || type == "SIZE" || type == "ROTA"
        _lwo_xval!(st, type == "CNTR" ? "center" : type == "SIZE" ? "scale" : "rotation", len, true)
    else
        # parseUnknownForm: printBuffer views length - 4 bytes.
        n = len - 4
        (n >= 0 && r.off >= 0 && r.off + n <= length(r.b)) ||
            _lwo_error("the unknown FORM $(repr(type)) before byte $(r.off) has a length of $len bytes, which does not fit in the file")
        r.off += n
    end
    return nothing
end

# parseVertexMapping, parseUVMapping, parseMorphTargets (IFFParser.js:699-812).
function _lwo_vertex_map!(st::_LWOState, len::Int, discontinuous::Bool)
    r = st.r
    final = r.off + len
    channel = _lwo_string(r)
    if r.off == final
        _lw_set!(st.form, "UVChannel", channel)
        return nothing
    end
    _lwo_set_offset!(r, r.off - _lwo_string_offset(channel))
    type = _lwo_id(r)
    _lwo_u16(r)
    name = _lwo_string(r)
    remaining = len - 6 - _lwo_string_offset(name)
    if type == "TXUV"
        n = _lwo_count_records(r, final, discontinuous ? 2 : 1, 8)
        indices = Vector{Int}(undef, n)
        polys = Vector{Int}(undef, discontinuous ? n : 0)
        uvs = Vector{Float64}(undef, 2n)
        for k in 1:n
            indices[k] = _lwo_vx(r)
            discontinuous && (polys[k] = _lwo_vx(r))
            uvs[2k - 1] = _lwo_f32(r)
            uvs[2k] = _lwo_f32(r)
        end
        key = discontinuous ? "discontinuousUVs" : "uvs"
        maps = _lw_get(st.layer, key)
        _lw_truthy(maps) || (maps = _lw_set!(st.layer, key, _lw_obj()))
        entry = discontinuous ? _lw_obj("uvIndices" => indices, "polyIndices" => polys, "uvs" => uvs) :
                                _lw_obj("uvIndices" => indices, "uvs" => uvs)
        _lw_set!(maps, name, entry)
    elseif type == "MORF" || type == "SPOT"
        n = _lwo_count_records(r, final, 1, 12)
        indices = Vector{Int}(undef, n)
        points = Vector{Float64}(undef, 3n)
        for k in 1:n
            indices[k] = _lwo_vx(r)
            points[3k - 2] = _lwo_f32(r)
            points[3k - 1] = _lwo_f32(r)
            points[3k] = -_lwo_f32(r)           # "z -> -z to match three.js right handed coords"
        end
        targets = _lw_get(st.layer, "morphTargets")
        _lw_truthy(targets) || (targets = _lw_set!(st.layer, "morphTargets", _lw_obj()))
        _lw_set!(targets, name, _lw_obj("indices" => indices, "points" => points,
                                        "type" => type == "MORF" ? "relative" : "absolute"))
    else
        # APSL, NORM, WGHT, MNVW, PICK, RGB, RGBA and unknown maps are skipped.
        r.off += remaining
    end
    return nothing
end

# parseBlock of LWO2Parser.js and LWO3Parser.js.
function _lwo_block!(st::_LWOState)
    r = st.r
    lwo3 = st.lwo3
    id = _lwo_id(r)
    len = _lwo_u32(r)
    if !lwo3 && len > length(r.b) - r.off
        r.off -= 4
        len = _lwo_u16(r)
    end
    surface_attributes() = _lw_get(st.surface, "attributes")
    if id == "FORM"
        _lwo_form!(st, len)
    elseif id in (lwo3 ? _LWO3_SKIPPED_CHUNKS : _LWO2_SKIPPED_CHUNKS)
        r.off += len
    elseif !lwo3 && id == "SURF"
        _lwo_surface!(st, len, false)
    elseif !lwo3 && id == "CLIP"
        # parseClipLwo2: STIL is looked for in the following sub-chunk headers.
        texture = _lw_obj("index" => Float64(_lwo_u32(r)), "fileName" => "")
        while true
            tag = _lwo_id(r)
            n = _lwo_u16(r)
            if tag == "STIL"
                _dae_set!(texture, "fileName", _lwo_string(r))
                break
            end
            n >= len && break
        end
        push!(_lwo_list(st, "textures"), texture)
        st.form = texture
    elseif id in _LWO_TEXTURE_NODE_CHUNKS
        len == 4 ? _lw_set!(st.node, id, Float64(_lwo_i32(r))) : (r.off += len)
    elseif id == "OTAG"
        tags = _lw_get(st.tree, "objectTags")
        _lw_truthy(tags) || (tags = _lw_set!(st.tree, "objectTags", _lw_obj()))
        key = _lwo_id(r)
        _lw_set!(tags, key, _lw_obj("tagString" => _lwo_string(r)))
    elseif id == "LAYR"
        number = Float64(_lwo_u16(r))
        flags = Float64(_lwo_u16(r))
        pivot = (_lwo_f32(r), _lwo_f32(r), _lwo_f32(r))
        name = _lwo_string(r)
        layer = _lw_obj("number" => number, "flags" => flags, "pivot" => Any[-pivot[1], pivot[2], pivot[3]],
                        "name" => name)
        push!(_lwo_list(st, "layers"), layer)
        st.layer = layer
        # index (2) + flags (2) + pivot (12) + the name, in UTF-16 units
        _dae_set!(layer, "parent", 16 + _lwo_string_offset(name) < len ? Float64(_lwo_u16(r)) : -1.0)
    elseif id == "PNTS"
        # for ( i = 0; i < length / 4; i += 3 ): ceil(length / 12) points
        n = cld(len, 12)
        _lwo_need(r, 12n)
        points = Vector{Float64}(undef, 3n)
        for k in 1:n
            points[3k - 2] = -_lwo_f32(r)       # "x -> -x to match three.js right handed coords"
            points[3k - 1] = _lwo_f32(r)
            points[3k] = _lwo_f32(r)
        end
        st.points = points
    elseif id == "VMAP" || id == "VMAD"
        _lwo_vertex_map!(st, len, id == "VMAD")
    elseif !lwo3 && (id == "AUVU" || id == "AUVN")
        r.off += len - 1
        _lwo_vx(r)
    elseif id == "POLS"
        final = r.off + len
        type = _lwo_id(r)
        npolygons, nindices = _lwo_count_polygons(r, final)
        indices = Vector{Int}(undef, nindices)
        dims = Vector{Int}(undef, npolygons)
        k = 0
        for p in 1:npolygons
            nv = _lwo_u16(r) & 1023             # the low ten bits; the six flag bits are ignored
            dims[p] = nv
            for _ in 1:nv
                k += 1
                indices[k] = _lwo_vx(r)
            end
        end
        # "assuming that all polys will be lines or points if the first is"
        if !isempty(dims) && dims[1] == 1
            type = "points"
        elseif !isempty(dims) && dims[1] == 2
            type = "lines"
        end
        _lw_set!(st.layer, "geometry", _lw_obj("type" => type, "vertexIndices" => indices,
                                               "polygonDimensions" => dims, "points" => st.points))
    elseif id == "TAGS"
        s = _lwo_string(r, len)
        s === _LW_UNDEF && _lwo_error("a TAGS chunk is empty (three.js splits undefined)")
        _dae_set!(st.tree, "tags", Any[String(t) for t in split(s, '\0') if !isempty(t)])
    elseif id == "PTAG"
        final = r.off + len
        if _lwo_id(r) == "SURF"
            geometry = _lw_get(st.layer, "geometry")
            n = _lwo_count_records(r, final, 1, 2)
            pairs = Vector{Int}(undef, 2n)
            _lw_set!(geometry, "materialIndices", pairs)
            for k in 1:n
                pairs[2k - 1] = _lwo_vx(r)
                pairs[2k] = _lwo_u16(r)
            end
        else
            r.off += len - 4                    # PART, SMGP, COLR are not read
        end
    elseif haskey(_LWO_FORM_STRINGS, id)
        _lw_set!(st.form, _LWO_FORM_STRINGS[id], _lwo_string(r))
    elseif id == "WRAP"
        w = Float64(_lwo_u16(r))
        _lw_set!(st.form, "wrap", _lw_obj("w" => w, "h" => Float64(_lwo_u16(r))))
    elseif id == "IMAG"
        _lw_set!(st.form, "imageIndex", Float64(_lwo_vx(r)))
    elseif id == "ROID"
        _lw_set!(st.form, "referenceObjectID", Float64(_lwo_u32(r)))
    elseif id == "SSHN" || id == "AOVN"
        _lw_set!(st.surface, id == "SSHN" ? "surfaceShaderName" : "surfaceCustomAOVName", _lwo_string(r))
    elseif id == "NSTA"
        _lw_set!(st.form, "disabled", Float64(_lwo_u16(r)))
    elseif id == "NNME"
        _lw_set!(st.form, "refName", _lwo_string(r))
        nodes = _lw_get(st.surface, "nodes")
        _lw_set!(nodes, _lw_get(st.form, "refName")::String, st.form)
    elseif haskey(_LWO_FORM_LISTS, id)
        key = _LWO_FORM_LISTS[id]
        list = _lw_get(st.form, key)
        _lw_truthy(list) || (list = _lw_set!(st.form, key, Any[]))
        list isa Vector{Any} || _lwo_error("a $id chunk adds to $key, which is not a list")
        push!(list, _lwo_string(r))
    elseif id == "CHAN"
        len == 4 ? _lw_set!(st.form, "textureChannel", _lwo_id(r)) : (r.off += len)
    elseif id == "SMAN"
        angle = _lwo_f32(r)
        _lw_set!(surface_attributes(), "smooth", !(angle < 0))
    elseif id == "COLR"
        attributes = surface_attributes()
        _lw_set!(attributes, "Color", _lw_obj("value" => Any[_lwo_f32(r), _lwo_f32(r), _lwo_f32(r)]))
        r.off += 2                              # VX envelope
    elseif haskey(_LWO_SURFACE_VALUES, id)
        attributes = surface_attributes()
        _lw_set!(attributes, _LWO_SURFACE_VALUES[id], _lw_obj("value" => _lwo_f32(r)))
        r.off += 2
    elseif id == "TRAN" || id == "BUMP" || id == "RIND"
        attributes = surface_attributes()
        _lw_set!(attributes, id == "TRAN" ? "opacity" : id == "BUMP" ? "bumpStrength" : "refractiveIndex", _lwo_f32(r))
        r.off += 2
    elseif id == "SIDE"
        _lw_set!(surface_attributes(), "side", Float64(_lwo_u16(r)))
    elseif id == "RIMG" || id == "TIMG"
        attributes = surface_attributes()
        _lw_set!(attributes, id == "RIMG" ? "reflectionMap" : "refractionMap", Float64(_lwo_vx(r)))
    elseif id == "IMAP"
        if lwo3
            attributes = surface_attributes()
            _lw_set!(attributes, "imageMapIndex", Float64(_lwo_u32(r)))
        else
            r.off += 2
        end
    elseif !lwo3 && id == "TMAP"
        r.off += len
    elseif id == "IUVI"
        _lw_set!(st.node, "UVChannel", _lwo_string(r, len))
    elseif id == "IUTL" || id == "IVTL"
        _lw_set!(st.node, id == "IUTL" ? "widthWrappingMode" : "heightWrappingMode", Float64(_lwo_u32(r)))
    elseif !lwo3 && id == "BLOK"
        # read into the current form
    else
        # parseUnknownCHUNK
        _lw_set!(st.form, id, _lwo_string(r, len))
    end
    r.off >= st.form_end && (st.form = st.parent)
    return nothing
end

# IFFParser.parse: the top FORM, then blocks to the end of the buffer.
function _lwo_tree(bytes::Vector{UInt8})
    r = _LWOReader(bytes, 0)
    tree = _lw_obj("materials" => _lw_obj(), "layers" => Any[], "tags" => Any[], "textures" => Any[])
    # Without a FORM of type LWO2 or LWO3, IFFParser.parse returns undefined
    # and LWOTreeParser reads its materials: a TypeError.
    _lwo_id(r) == "FORM" || _lwo_error("the file does not start with a FORM chunk")
    _lwo_u32(r)
    format = _lwo_id(r)
    (format == "LWO2" || format == "LWO3") || _lwo_error("the FORM type is $(repr(format)), not LWO2 or LWO3")
    _dae_set!(tree, "format", format)
    st = _LWOState(r, tree, format == "LWO3", tree, tree, _LW_UNDEF, NaN, _LW_UNDEF, _LW_UNDEF, _LW_UNDEF)
    while r.off < length(bytes)
        _lwo_block!(st)
    end
    return tree, st.lwo3
end

# ---- MaterialParser (LWOLoader.js:278-775) ----

# A texture as LWOLoader configures it; its image is read only when a material
# uses it (three.js loads it in the background and only warns on failure).
mutable struct _LWOTexture
    path::String
    wrap_s::Symbol
    wrap_t::Symbol
    srgb::Bool
end
_LWOTexture(path::String) = _LWOTexture(path, :clamp, :clamp, false)   # Texture defaults

struct _LWOContext
    base_path::String
    textures::Dict{Float64,Any}          # texture index => fileName of the last texture with it
    images::Dict{String,Array{Float64,3}}
    budget::Base.RefValue{Int}
    missing::Union{Nothing,_MissingTextures}   # missing_textures=:skip records, or nothing
end

# getWrappingType: 0 Reset (clamped, with a warning), 1 Repeat, 2 Mirror, 3 Edge.
function _lwo_wrap(value, what::String)
    value isa Real && value in (0, 3) && return :clamp
    value isa Real && value == 1 && return :repeat
    value isa Real && value == 2 && return :mirror
    _lwo_error("$what wrapping mode $(value === _LW_UNDEF ? "undefined" : repr(value)) is not 0, 1, 2 or 3 (three.js sets an undefined wrap)")
end

# A number for a material parameter; undefined is kept (Material.setValues
# skips it), anything else that is not a number raises.
function _lwo_param(v, what::String)
    v === _LW_UNDEF && return v
    v isa Real && !(v isa Bool) || _lwo_error("$what is not a number")
    return Float64(v)
end
# A number used in arithmetic: undefined gives NaN in three.js.
function _lwo_number(v, what::String)
    x = _lwo_param(v, what)
    x === _LW_UNDEF && _lwo_error("$what is undefined")
    isfinite(x) || _lwo_error("$what is not a finite number")
    return x
end
# `attribute.value > 0`
_lwo_positive(v, what::String) = v === _LW_UNDEF ? false : _lwo_number(v, what) > 0
# Color.fromArray
function _lwo_color(v, what::String)
    (v isa AbstractVector && length(v) >= 3) || _lwo_error("$what is not a list of three numbers")
    return Color3(_lwo_number(v[1], what), _lwo_number(v[2], what), _lwo_number(v[3], what))
end
_lwo_value(attributes, name::String) = _lw_get(_lw_get(attributes, name), "value")

# getNodeByRefName: the first node, in key order, whose refName is `ref`, from
# an index of the surface's nodes.
function _lwo_node_index(nodes)
    index = Dict{String,Any}()
    nodes isa _LWObj || return index
    for name in _dae_keys(nodes)
        node = nodes.dict[name]
        ref = node isa _LWObj ? _lw_get(node, "refName") : _LW_UNDEF
        ref isa String && !haskey(index, ref) && (index[ref] = node)
    end
    return index
end

# parseConnections (LWOLoader.js:378-414).
function _lwo_connections(connections, nodes, label::String)
    input_name = _lw_get(connections, "inputName")
    input_name isa Vector{Any} || _lwo_error("$label has no node inputs (three.js reads inputName.forEach)")
    input_node = _lw_get(connections, "inputNodeName")
    node_name = _lw_get(connections, "nodeName")
    item(list, k) = (list === _LW_UNDEF && _lwo_error("$label reads inputNodeName of undefined");
                     list isa Vector{Any} && k <= length(list) ? list[k] : _LW_UNDEF)
    index = _lwo_node_index(nodes)
    lookup(ref) = ref isa String ? get(index, ref, _LW_UNDEF) : _LW_UNDEF
    attributes = _LW_UNDEF
    env_map = _LW_UNDEF
    material = _LW_UNDEF
    for (k, name) in enumerate(input_name)
        name == "Material" || continue
        ref = item(input_node, k)
        node = lookup(ref)
        attributes = _lw_get(node, "attributes")
        env_map = _lw_get(node, "fileName")
        material = ref
    end
    node_name isa Vector{Any} || _lwo_error("$label has no node names (three.js reads nodeName.forEach)")
    maps = _lw_obj()
    for (k, name) in enumerate(node_name)
        material isa String && name == material || continue
        key = k <= length(input_name) ? input_name[k] : "undefined"
        _lw_set!(maps, key isa String ? key : "undefined", lookup(item(input_node, k)))
    end
    return (attributes=attributes, env_map=env_map, maps=maps)
end

function _lwo_set_map!(maps::Dict{String,Any}, name::String, texture::_LWOTexture, amplitude, aoname::Bool)
    if name == "Color"
        texture.srgb = true
        maps["map"] = texture
    elseif aoname && name == "Diffuse"
        maps["aoMap"] = texture
    elseif name == "Roughness"
        maps["roughnessMap"] = texture
        maps["roughness"] = 1.0
    elseif name == "Specular"
        texture.srgb = true
        maps["specularMap"] = texture
        maps["specular"] = color_from_hex(0xffffff)
    elseif name == (aoname ? "Luminosity" : "Luminous")
        texture.srgb = true
        maps["emissiveMap"] = texture
        maps["emissive"] = color_from_hex(0x808080)
    elseif !aoname && name == "Luminous Color"
        maps["emissive"] = color_from_hex(0x808080)
    elseif name == "Metallic"
        maps["metalnessMap"] = texture
        maps["metalness"] = 1.0
    elseif name == "Transparency" || name == "Alpha"
        maps["alphaMap"] = texture
        maps["transparent"] = true
    elseif name == "Normal"
        maps["normalMap"] = texture
        amplitude === _LW_UNDEF || (maps["normalScale"] = _lwo_param(amplitude, "a normal map amplitude"))
    elseif name == "Bump"
        maps["bumpMap"] = texture
    end
    return nothing
end

# parseTextureNodes: nothing where three.js returns undefined (a node without
# a fileName), which makes Object.assign( maps, params ) throw.
function _lwo_texture_nodes(nodes::_LWObj, label::String)
    maps = Dict{String,Any}()
    for name in _dae_keys(nodes)
        node = nodes.dict[name]
        path = _lw_get(node, "fileName")
        _lw_truthy(path) || return nothing
        texture = _LWOTexture(string(path))
        w = _lw_get(node, "widthWrappingMode")
        w === _LW_UNDEF || (texture.wrap_s = _lwo_wrap(w, "$label $name width"))
        h = _lw_get(node, "heightWrappingMode")
        h === _LW_UNDEF || (texture.wrap_t = _lwo_wrap(h, "$label $name height"))
        _lwo_set_map!(maps, name, texture, _lw_get(node, "amplitude"), false)
    end
    haskey(maps, "roughnessMap") && haskey(maps, "specularMap") && delete!(maps, "specularMap")
    return maps
end

# `list[0]` of an attribute's maps.
_lwo_first(v) = v isa AbstractVector ? (isempty(v) ? _LW_UNDEF : v[1]) :
                v isa _LWObj ? _lw_get(v, "0") :
                v isa AbstractString ? (isempty(v) ? _LW_UNDEF : string(first(v))) : _LW_UNDEF

# parseAttributeImageMaps: maps on Standard (Phong) surface attributes.
function _lwo_attribute_maps!(ctx::_LWOContext, attributes, maps::Dict{String,Any}, label::String)
    attributes isa _LWObj || return nothing
    for name in _dae_keys(attributes)
        list = _lw_get(attributes.dict[name], "maps")
        _lw_truthy(list) || continue
        data = _lwo_first(list)
        index = _lw_get(data, "imageIndex")
        path = index isa Real ? get(ctx.textures, Float64(index), "") : ""
        _lw_truthy(path) || return nothing      # `if ( ! path ) return;`
        texture = _LWOTexture(string(path))
        wrap = _lw_get(data, "wrap")
        if wrap !== _LW_UNDEF
            texture.wrap_s = _lwo_wrap(_lw_get(wrap, "w"), "$label $name width")
            texture.wrap_t = _lwo_wrap(_lw_get(wrap, "h"), "$label $name height")
        end
        _lwo_set_map!(maps, name, texture, _LW_UNDEF, true)
    end
    return nothing
end

# parseAttributes with parsePhysicalAttributes, parseStandardAttributes and
# parsePhongAttributes (LWOLoader.js:560-679).
function _lwo_attributes(attributes, maps::Dict{String,Any}, label::String)
    p = Dict{String,Any}()
    has(name) = _lw_truthy(_lw_get(attributes, name))
    mapped(key) = _lw_truthy(get(maps, key, _LW_UNDEF))
    value(name) = _lwo_value(attributes, name)
    what(name) = "$label $name"
    color = has("Color") && !mapped("map") ? _lwo_color(value("Color"), what("Color")) : Color3(1.0, 1.0, 1.0)
    if has("Transparency") && !(value("Transparency") isa Real && value("Transparency") == 0)   # `!== 0`
        p["opacity"] = 1 - _lwo_number(value("Transparency"), what("Transparency"))
        p["transparent"] = true
    end
    has("Bump Height") && (p["bumpScale"] = _lwo_number(value("Bump Height"), what("Bump Height")) * 0.1)
    if has("Clearcoat") && _lwo_positive(value("Clearcoat"), what("Clearcoat"))
        p["clearcoat"] = value("Clearcoat")
        has("Clearcoat Gloss") &&
            (p["clearcoatRoughness"] = 0.5 * (1 - _lwo_number(value("Clearcoat Gloss"), what("Clearcoat Gloss"))))
    end
    if has("Luminous")
        p["emissiveIntensity"] = _lwo_param(value("Luminous"), what("Luminous"))
        p["emissive"] = has("Luminous Color") && !mapped("emissive") ?
                        _lwo_color(value("Luminous Color"), what("Luminous Color")) : color_from_hex(0x808080)
    end
    has("Roughness") && !mapped("roughnessMap") && (p["roughness"] = _lwo_param(value("Roughness"), what("Roughness")))
    has("Metallic") && !mapped("metalnessMap") && (p["metalness"] = _lwo_param(value("Metallic"), what("Metallic")))
    has("Refraction Index") &&
        (p["refractionRatio"] = 0.98 / _lwo_number(value("Refraction Index"), what("Refraction Index")))
    has("Diffuse") && (color = color * _lwo_number(value("Diffuse"), what("Diffuse")))
    if has("Reflection")
        p["reflectivity"] = _lwo_param(value("Reflection"), what("Reflection"))
        p["combine"] = :add
    end
    if has("Luminosity")
        p["emissiveIntensity"] = _lwo_param(value("Luminosity"), what("Luminosity"))
        p["emissive"] = !mapped("emissiveMap") && !mapped("map") ? color : color_from_hex(0x808080)
    end
    if !has("Roughness") && has("Specular") && !mapped("specularMap")
        s = _lwo_number(value("Specular"), what("Specular"))
        if has("Color Highlight")
            t = _lwo_number(value("Color Highlight"), what("Color Highlight"))
            a, b = Color3(s, s, s), color * s
            p["specular"] = Color3(a.r + (b.r - a.r) * t, a.g + (b.g - a.g) * t, a.b + (b.b - a.b) * t)
        else
            p["specular"] = Color3(s, s, s)
        end
    end
    haskey(p, "specular") && has("Glossiness") &&
        (p["shininess"] = 7 + 2.0^(_lwo_number(value("Glossiness"), what("Glossiness")) * 12 + 2))
    p["color"] = color
    return p
end

# getSide: the x -> -x flip swaps FrontSide and BackSide; a value other than
# 0-3 leaves the material's default (FrontSide).
function _lwo_side(attributes)
    side = _lw_get(attributes, "side")
    _lw_truthy(side) || return :back
    side isa Real && side == 1 && return :back
    side isa Real && side == 2 && return :front
    side isa Real && side == 3 && return :double
    return :front
end

# The texture of a material slot, or nothing for a file that does not exist
# under missing_textures=:skip (TextureLoader fails; the texture stays empty).
function _lwo_image(ctx::_LWOContext, texture::_LWOTexture, label::String, slot::Symbol)
    path = ctx.base_path * texture.path         # TextureLoader: this.path + url
    data = get(ctx.images, path, nothing)
    if data === nothing
        if ctx.missing !== nothing && !isfile(path)
            _record_missing_texture!(ctx.missing, slot, texture.path, path)
            return nothing
        end
        isfile(path) || _lwo_error("$label texture \"$(texture.path)\" was not found at $path")
        bytes = try
            read(path)
        catch err
            err isa SystemError || rethrow()
            _lwo_error("$label texture \"$(texture.path)\" could not be read: $(sprint(showerror, err))")
        end
        (_is_png_bytes(bytes) || _is_jpeg_bytes(bytes)) ||
            _lwo_error("$label texture \"$(texture.path)\" is not a PNG or JPEG image")
        data = _fmt_rethrow_as_argument(() -> _decode_image_bytes(bytes, path), "$_LWO_CONTEXT: $label texture \"$(texture.path)\"")
        ctx.images[path] = data
    end
    tex = _fmt_with_context(
        () -> Texture(data; wrap_s=texture.wrap_s, wrap_t=texture.wrap_t, filter=:bilinear,
                      min_filter=:linear_mipmap_linear, mag_filter=:linear,
                      colorspace=texture.srgb ? :srgb : :linear),
        "$_LWO_CONTEXT: $label texture \"$(texture.path)\"")
    generate_mipmaps!(tex)
    return tex
end

# `new materialType( params )`: the parameters the material type has, each
# undefined one left at its default (Material.setValues).
function _lwo_build_material(ctx::_LWOContext, type::Symbol, params::Dict{String,Any}, label::String)
    kw = Dict{Symbol,Any}()
    textures = Dict{_LWOTexture,Texture}()
    function image(t, slot)
        haskey(textures, t) && return textures[t]
        tex = _lwo_image(ctx, t, label, slot)
        tex === nothing || (textures[t] = tex)
        return tex
    end
    function put(key, kwname)
        v = get(params, key, _LW_UNDEF)
        v === _LW_UNDEF && return
        v = v isa _LWOTexture ? image(v, kwname) : v
        v === nothing || (kw[kwname] = v)
    end
    for (key, kwname) in (("color", :color), ("opacity", :opacity), ("transparent", :transparent),
                          ("side", :side), ("map", :map), ("alphaMap", :alpha_map), ("aoMap", :ao_map),
                          ("emissive", :emissive), ("emissiveIntensity", :emissive_intensity),
                          ("emissiveMap", :emissive_map), ("normalMap", :normal_map),
                          ("normalScale", :normal_scale), ("bumpMap", :bump_map), ("bumpScale", :bump_scale))
        put(key, kwname)
    end
    if type === :phong
        for (key, kwname) in (("specular", :specular), ("shininess", :shininess), ("specularMap", :specular_map),
                              ("reflectivity", :reflectivity), ("combine", :combine),
                              ("refractionRatio", :refraction_ratio))
            put(key, kwname)
        end
    else
        for (key, kwname) in (("roughness", :roughness), ("metalness", :metalness),
                              ("roughnessMap", :roughness_map), ("metalnessMap", :metalness_map))
            put(key, kwname)
        end
        if type === :physical
            put("clearcoat", :clearcoat)
            put("clearcoatRoughness", :clearcoat_roughness)
            # MeshPhysicalMaterial.reflectivity sets ior.
            r = get(params, "reflectivity", _LW_UNDEF)
            r === _LW_UNDEF || (kw[:ior] = (1 + 0.4 * r) / (1 - 0.4 * r))
        end
    end
    for (k, v) in kw
        v isa Real && !(v isa Bool) && !isfinite(v) && _lwo_error("$label $k is not a finite number")
    end
    constructor = type === :phong ? MeshPhongMaterial : type === :standard ? MeshStandardMaterial : MeshPhysicalMaterial
    return _fmt_with_context(() -> constructor(; kw...), "$_LWO_CONTEXT: $label")
end

# parseMaterial (LWO3) and parseMaterialLwo2; the material and its
# flatShading, which Diff3D keeps on the mesh.
function _lwo_material(ctx::_LWOContext, data, name::String, lwo3::Bool)
    label = "surface \"$name\""
    attributes = _lw_get(data, "attributes")
    side = _lwo_side(attributes)
    flat = !_lw_truthy(_lw_get(attributes, "smooth"))
    if !lwo3
        params = _lwo_attributes(attributes, Dict{String,Any}(), label)
        params["side"] = side
        return _lwo_build_material(ctx, :phong, params, label), flat
    end
    connections = _lwo_connections(_lw_get(data, "connections"), _lw_get(data, "nodes"), label)
    maps = _lwo_texture_nodes(connections.maps, label)
    maps === nothing && _lwo_error("$label has a texture node without a file name (three.js: Object.assign(undefined))")
    _lwo_attribute_maps!(ctx, connections.attributes, maps, label)
    attrs = _lwo_attributes(connections.attributes, maps, label)
    # parseEnvMap: an environment map node is not applied (Diff3D's Phong
    # and standard materials take cube maps only), but what it does to the
    # other parameters is.
    if _lw_truthy(connections.env_map)
        if _lw_truthy(get(attrs, "transparent", _LW_UNDEF)) && get(attrs, "opacity", 1.0) < 0.999
            delete!(attrs, "reflectivity")
            delete!(attrs, "combine")
            haskey(attrs, "metalness") && (attrs["metalness"] = 1.0)
            attrs["opacity"] = 1.0
        end
    end
    params = merge(maps, Dict{String,Any}("side" => side), attrs)
    node = connections.attributes
    type = _lw_truthy(_lw_get(node, "Clearcoat")) && _lwo_positive(_lwo_value(node, "Clearcoat"), "$label Clearcoat") ?
           :physical : _lw_truthy(_lw_get(node, "Roughness")) ? :standard : :phong
    return _lwo_build_material(ctx, type, params, label), flat
end

# ---- GeometryParser (LWOLoader.js:777-1036) ----

# The value of `tags[index]` (index -1 is undefined) as a property key.
function _lwo_tag(tags::Vector{Any}, index::Int)
    (0 <= index < length(tags)) || return _LW_UNDEF
    return tags[index + 1]
end
_lwo_tag_key(tag) = tag === _LW_UNDEF ? "undefined" : string(tag)

# `indexPairs[ key ]`: 0 (falsy) when missing; an Object.prototype key finds
# the prototype's function, which is truthy and is no material slot (-1).
_lwo_pair_index(pairs::Dict{String,Int}, key::String) =
    key in _JS_OBJECT_PROTOTYPE_KEYS ? -1 : get(pairs, key, 0)

# parseGroups: (start, count, materialIndex) groups in index entries and the
# material names of the slots, with three.js's arithmetic (a slot index of 0
# is falsy, so a run returning to the first material takes a new slot).
function _lwo_groups(dims::Vector{Int}, pairs, tags::Vector{Any}, type::String, label::String)
    if !isempty(dims) && pairs === _LW_UNDEF
        _lwo_error("$label has polygons but no PTAG SURF chunk (three.js reads materialIndices of undefined)")
    end
    tagged::Vector{Int} = pairs isa Vector{Int} ? pairs : Int[]
    elem = type == "lines" ? 2 : type == "points" ? 1 : 3
    pair(k) = 2k + 2 <= length(tagged) ? tagged[2k + 2] : -1
    names = Any[]
    slot!(k, v) = (k < length(names) ? (names[k + 1] = v) : push!(names, v))
    groups = NTuple{3,Int}[]
    index_pairs = Dict{String,Int}()
    number = 0
    prev = -1
    material = -1
    start = 0
    count = 0
    first = true
    # splitMaterialIndices: one entry per triangle three.js makes of a polygon
    for (i, dim) in enumerate(dims)
        material = pair(i - 1)
        for _ in 1:(dim <= 3 ? 1 : dim == 4 ? 2 : dim - 2)
            first && slot!(number, _lwo_tag(tags, material))
            first = false
            prev == -1 && (prev = material)
            if material != prev
                key = _lwo_tag_key(_lwo_tag(tags, prev))
                current = _lwo_pair_index(index_pairs, key)
                if current == 0
                    current = number
                    index_pairs[key] = number
                    slot!(number, _lwo_tag(tags, prev))
                    number += 1
                end
                push!(groups, (start, count, current))
                start += count
                prev = material
                count = 0
            end
            count += elem
        end
    end
    if !isempty(groups)
        key = _lwo_tag_key(_lwo_tag(tags, material))
        current = _lwo_pair_index(index_pairs, key)
        if current == 0
            current = number
            index_pairs[key] = number
            slot!(number, _lwo_tag(tags, material))
        end
        push!(groups, (start, count, current))
    end
    return groups, names
end

# Float32BufferAttribute stores what three.js computes rounded to float32.
@inline _lwo_f32r(x::Float64) = Float64(Float32(x))

# computeVertexNormals on the indexed geometry (BufferGeometry.js), with the
# normal attribute's float32 rounding after every accumulation.
function _lwo_normals(pos::Vector{Float64}, idx::Vector{Int})
    nrm = zeros(Float64, length(pos))
    @inbounds for t in 1:3:length(idx)
        a, b, c = idx[t], idx[t + 1], idx[t + 2]
        ax, ay, az = pos[3a + 1], pos[3a + 2], pos[3a + 3]
        bx, by, bz = pos[3b + 1], pos[3b + 2], pos[3b + 3]
        cx, cy, cz = pos[3c + 1], pos[3c + 2], pos[3c + 3]
        ux, uy, uz = cx - bx, cy - by, cz - bz      # cb = pC - pB
        vx, vy, vz = ax - bx, ay - by, az - bz      # ab = pA - pB
        nx, ny, nz = uy * vz - uz * vy, uz * vx - ux * vz, ux * vy - uy * vx
        for v in (a, b, c)
            nrm[3v + 1] = _lwo_f32r(nrm[3v + 1] + nx)
            nrm[3v + 2] = _lwo_f32r(nrm[3v + 2] + ny)
            nrm[3v + 3] = _lwo_f32r(nrm[3v + 3] + nz)
        end
    end
    @inbounds for k in 1:3:length(nrm)
        x, y, z = nrm[k], nrm[k + 1], nrm[k + 2]
        l = sqrt(x * x + y * y + z * z)
        s = 1 / (l == 0 || isnan(l) ? 1.0 : l)       # divideScalar( length() || 1 )
        nrm[k], nrm[k + 1], nrm[k + 2] = _lwo_f32r(x * s), _lwo_f32r(y * s), _lwo_f32r(z * s)
    end
    return nrm
end

# A geometry of the given index entries of the layer's vertex data: indexed
# over the vertices they use (meshes) or one vertex per entry (lines, points).
# The values of `src` (`w` per vertex) at the 0-based vertices `used`.
function _lwo_gather(src::Vector{Float64}, used::Vector{Int}, w::Int)
    out = Vector{Float64}(undef, w * length(used))
    @inbounds for (k, v) in enumerate(used), c in 1:w
        out[w * (k - 1) + c] = src[w * v + c]
    end
    return out
end

function _lwo_part(pos::Vector{Float64}, nrm::Union{Nothing,Vector{Float64}}, uv::Vector{Float64},
                   morphs::Vector{Vector{Float64}}, entries::Vector{Int}, indexed::Bool, remap::Vector{Int})
    used = entries
    idx = Int[]
    if indexed
        used = Int[]
        sizehint!(used, min(length(entries), length(remap)))
        idx = Vector{Int}(undef, length(entries))
        for (k, v) in enumerate(entries)
            if remap[v + 1] == 0
                push!(used, v)
                remap[v + 1] = length(used)
            end
            idx[k] = remap[v + 1]
        end
        for v in used
            remap[v + 1] = 0
        end
    end
    n = length(used)
    geo = BufferGeometry(_lwo_gather(pos, used, 3), nrm === nothing ? Float64[] : _lwo_gather(nrm, used, 3),
                         _lwo_gather(uv, used, 2), idx, n, indexed ? length(idx) ÷ 3 : 0)
    for (k, m) in enumerate(morphs)
        # the morph's relative positions at the gathered vertices
        delta = _lwo_gather(m, used, 3)
        delta .-= geo.positions
        set_attribute!(geo, Symbol("morphPosition", k - 1), delta, 3)
    end
    return geo
end

struct _LWOLayerGeometry
    positions::Vector{Float64}
    normals::Union{Nothing,Vector{Float64}}
    uvs::Vector{Float64}
    indices::Vector{Int}                 # 0-based index entries
    morphs::Vector{Vector{Float64}}      # absolute morph positions
    morph_names::Vector{String}
    groups::Vector{NTuple{3,Int}}
    names::Vector{Any}                   # matNames
    type::String
end

# GeometryParser.parse for one layer.
function _lwo_layer_geometry(ctx::_LWOContext, tree::_LWObj, layer, label::String)
    data = _lw_get(layer, "geometry")
    points = _lw_get(data, "points")
    n = points isa Vector{Float64} ? length(points) ÷ 3 : 0        # new Float32Array( undefined ) is empty
    type = string(_lw_get(data, "type"))
    vi = _lw_get(data, "vertexIndices")::Vector{Int}
    dims = _lw_get(data, "polygonDimensions")::Vector{Int}
    uvmaps = _lw_get(layer, "uvs")
    targets = _lw_get(layer, "morphTargets")
    ntargets = targets isa _LWObj ? length(targets.keys) : 0
    # Every layer copies the point list it was given (a file can reuse one
    # list in many layers and morph maps); triangles take at most three index
    # entries per vertex index.
    ctx.budget[] -= (8 + 3ntargets) * n + 3 * length(vi)
    ctx.budget[] >= 0 || _lwo_error("the layers would hold more than $_LWO_MAX_VALUES numbers")
    pos::Vector{Float64} = n == 0 ? Float64[] : copy(points::Vector{Float64})
    all(isfinite, pos) || _lwo_error("$label has a point that is not a finite number")
    # splitIndices: quads into two triangles, larger polygons fanned. POLS
    # stores exactly sum(dims) vertex indices.
    nidx = 0
    for dim in dims
        nidx += dim < 4 ? dim : dim == 4 ? 6 : 3 * (dim - 2)
    end
    idx = Vector{Int}(undef, nidx)
    i = 0
    j = 0
    for dim in dims
        if dim < 4
            for c in 1:dim
                idx[j + c] = vi[i + c]
            end
            j += dim
        elseif dim == 4
            idx[j + 1], idx[j + 2], idx[j + 3] = vi[i + 1], vi[i + 2], vi[i + 3]
            idx[j + 4], idx[j + 5], idx[j + 6] = vi[i + 1], vi[i + 3], vi[i + 4]
            j += 6
        else
            for k in 1:(dim - 2)
                idx[j + 1], idx[j + 2], idx[j + 3] = vi[i + 1], vi[i + k + 1], vi[i + k + 2]
                j += 3
            end
        end
        i += dim
    end
    for v in idx
        v < n || _lwo_error("$label refers to point $v of $n (three.js reads undefined coordinates)")
    end
    mesh = type != "lines" && type != "points"
    mesh && length(idx) % 3 != 0 &&
        _lwo_error("$label has $(length(idx)) triangle indices, not a multiple of three (three.js computes NaN normals)")
    tags = _lw_get(tree, "tags")
    tags isa Vector{Any} || _lwo_error("$label: the tag list is not a list")
    groups, names = _lwo_groups(dims, _lw_get(data, "materialIndices"), tags, type, label)
    nrm = mesh ? _lwo_normals(pos, idx) : nothing
    # parseUVs: zeros, then each map's values in key order (a point outside
    # the position list extends three.js's array past the vertices drawn).
    uv = zeros(Float64, 2n)
    if uvmaps isa _LWObj
        for name in _dae_keys(uvmaps)
            map = uvmaps.dict[name]
            ui = _lw_get(map, "uvIndices")::Vector{Int}
            values = _lw_get(map, "uvs")::Vector{Float64}
            for (j, v) in enumerate(ui)
                v < n || continue
                a, b = values[2j - 1], values[2j]
                (isfinite(a) && isfinite(b)) || _lwo_error("$label UV map \"$name\" has a value that is not a finite number")
                uv[2v + 1] = a
                uv[2v + 2] = b
            end
        end
    end
    # parseMorphTargets: absolute positions (morphTargetsRelative = false).
    morphs = Vector{Float64}[]
    morph_names = String[]
    if targets isa _LWObj
        for name in _dae_keys(targets)
            target = targets.dict[name]
            mi = _lw_get(target, "indices")::Vector{Int}
            mp = _lw_get(target, "points")::Vector{Float64}
            relative = _lw_get(target, "type") == "relative"
            out = copy(pos)
            for (j, v) in enumerate(mi)
                v < n || continue                   # outside the Float32Array: ignored
                for c in 1:3
                    x = relative ? _lwo_f32r(out[3v + c] + mp[3j - 3 + c]) : mp[3j - 3 + c]
                    isfinite(x) || _lwo_error("$label morph target \"$name\" has a value that is not a finite number")
                    out[3v + c] = x
                end
            end
            push!(morphs, out)
            push!(morph_names, name)
        end
    end
    return _LWOLayerGeometry(pos, nrm, uv, idx, morphs, morph_names, groups, names, type)
end

# A built object of a layer for a material: Mesh, LineSegments or Points.
function _lwo_object(g::_LWOLayerGeometry, entries, whole::Bool, material, flat::Bool, name::String,
                     remap::Vector{Int})
    mesh = g.type != "lines" && g.type != "points"
    # LineSegments draws whole pairs of index entries.
    g.type == "lines" && isodd(length(entries)) && (entries = entries[1:(end - 1)])
    geo = if whole && mesh
        # The layer's one object takes over its arrays: the indices become
        # 1-based and the absolute morph positions relative, in place.
        g.indices .+= 1
        out = BufferGeometry(g.positions, g.normals, g.uvs, g.indices, length(g.positions) ÷ 3,
                             length(g.indices) ÷ 3)
        for (k, m) in enumerate(g.morphs)
            m .-= g.positions
            set_attribute!(out, Symbol("morphPosition", k - 1), m, 3)
        end
        out
    else
        _lwo_part(g.positions, g.normals, g.uvs, g.morphs, entries, mesh, remap)
    end
    obj = if g.type == "points"
        PointsObject(geo, material; name=name)
    elseif g.type == "lines"
        LineSegments(geo, material; name=name)
    else
        Mesh(geo, material; name=name, flat_shading=flat)
    end
    if !isempty(g.morphs)
        obj.morph_target_names = copy(g.morph_names)
        obj.morph_target_influences = zeros(length(g.morphs))
    end
    return obj
end

# The index entries a group draws: [start, start + count) within the index,
# whole triangles or segments from its start.
function _lwo_group_entries!(out::Vector{Int}, idx::Vector{Int}, start::Int, count::Int, elem::Int)
    a = max(start, 0)
    b = min(length(idx), start + count)
    b > a || return out
    n = b - a
    n -= n % elem
    append!(out, @view idx[(a + 1):(a + n)])
    return out
end

"""
    LWOAsset

The result of [`parse_lwo`](@ref), as three.js `LWOLoader.parse` returns
`{ meshes, materials }`:

- `meshes::Vector{AbstractObject3D}`: one object per top-level layer, with the
  layers that name it as their parent as children;
- `materials::Vector{AbstractMaterial}`: one material per surface, in the
  file's surface order;
- `material_names::Vector{String}`: the surface name of each material
  (Diff3D materials have no name);
- `pivots::IdDict{AbstractObject3D,Vec3{Float64}}`: the layer pivot that three.js
  stores as `Object3D.pivot` (the `LAYR` pivot with x negated), keyed by the
  layer's object (the `Group` of a layer with several material slots), for
  each layer whose pivot is not zero. three.js's `updateMatrix` then uses the
  local matrix `T(position) * T(pivot) * R * S * T(-pivot)`; Diff3D objects
  have no pivot, so it is not applied: their matrix is
  `T(position) * R * S`. The two agree at the loaded identity rotation and
  unit scale; to rotate or scale a layer about its pivot as three.js does,
  set `position` to `position + pivot - R * S * pivot`;
- `missing_textures`: the [`MissingTexture`](@ref) records of the texture
  files left out under `missing_textures=:skip` (empty otherwise).
"""
struct LWOAsset
    meshes::Vector{AbstractObject3D}
    materials::Vector{AbstractMaterial}
    material_names::Vector{String}
    pivots::IdDict{AbstractObject3D,Vec3{Float64}}
    missing_textures::Vector{MissingTexture}
end
# The four-field constructor of Diff3D 2.0, without missing textures.
LWOAsset(meshes, materials, material_names, pivots) =
    LWOAsset(meshes, materials, material_names, pivots, MissingTexture[])

"""
    parse_lwo(bytes; base_path="", model_name="undefined", missing_textures=:error,
              missing_texture_report=nothing) -> LWOAsset

Read a LightWave object (`.lwo`, LWO2 or LWO3) as three.js r186
`LWOLoader.parse(buffer, path, modelName)` does, returning an
[`LWOAsset`](@ref).

Each layer (`LAYR`) becomes an object named after the layer, or
`"\$(model_name)_layer_\$(number)"` when the layer has no name, added to the
object of its parent layer. Its points (`PNTS`, with x negated) and polygons
(`POLS`: triangles, quads split in two, larger polygons fanned) give an
indexed mesh with three.js's vertex normals and a `uv` attribute from the
layer's `TXUV` vertex maps (zero where no map gives a value; `VMAD` maps are
read but not used, as in three.js); a layer whose first polygon has one or two
points is a `PointsObject` or `LineSegments` of those points instead, with one
vertex per polygon point. `MORF` (relative) and `SPOT` (absolute) vertex maps
become morph targets (`:morphPosition0`, ... with their names in
`morph_target_names`), with three.js's sign convention (z negated, x not).
Surfaces (`SURF`) become materials: LWO2 surfaces a `MeshPhongMaterial` from
`COLR`, `DIFF`, `LUMI`, `SPEC`, `REFL`, `GLOS` and `SIDE`; LWO3 node surfaces
a `MeshPhongMaterial`, `MeshStandardMaterial` (with `Roughness`) or
`MeshPhysicalMaterial` (with `Clearcoat`), with the colour, transparency,
bump height, luminosity, roughness, metalness, refraction index, reflection,
specular and glossiness rules of three.js's `MaterialParser`, and texture
nodes and attribute image maps as `map`, `roughness_map`, `specular_map`,
`emissive_map`, `metalness_map`, `alpha_map`, `normal_map`, `bump_map` and
`ao_map`, with their wrapping modes. Polygons take their surface from the
`PTAG SURF` chunk; flat shading (no `SMAN` smoothing) is set on the mesh.

Texture file names are appended to `base_path` (three.js `TextureLoader`
`path + url`) and must be PNG or JPEG files; a texture file that does not
exist raises an `ArgumentError` (three.js warns and leaves the texture empty)
unless `missing_textures=:skip`, which leaves that material slot empty and
records a [`MissingTexture`](@ref) in the asset's `missing_textures` (and in
`missing_texture_report` when that is a vector); any other value of
`missing_textures` raises an `ArgumentError`. Textures three.js loads but does
not use are not read.

Differences from three.js: a layer whose polygons use several material slots
becomes a `Group` named after the layer with one object per slot that has a
material and draws something (Diff3D draws one material per object), holding
what three.js draws with that slot's geometry groups, followed by the child
layers; a layer whose slots have no material is an empty `Group` (three.js
draws nothing); lines and points
are not indexed and carry no normals; equirectangular environment maps of
LWO3 surfaces are not applied (their effect on opacity, reflectivity and
metalness is); the layer pivot is returned in `pivots`, not applied; `RGB`
and `RGBA` vertex maps are skipped, as in three.js, so there are no vertex
colours.

An `ArgumentError` is raised where three.js throws or builds NaN or undefined
data, and for material values Diff3D's materials do not accept (such as an
opacity outside 0-1 from a `Transparency` above 1):
reads past the end of the file, a file that is not a `FORM` of type `LWO2` or
`LWO3`, a string without its terminating zero, an empty `TAGS` chunk,
polygons without a `PTAG SURF` chunk, a `PTAG` before any `POLS`, a layer
without polygons, a parent layer that does not exist yet, point indices
outside the layer's points, non-finite points, UVs or morph values, a mesh
whose triangle indices are not a multiple of three, LWO3 surfaces without node
connections or whose material node is missing, a texture node without a file
name, a wrapping mode other than 0-3, a point or line layer with a missing
surface, non-numeric or non-finite material values, chunks that write to an
undefined form or a string, names that are `Object.prototype` keys, and
layers that would hold more than $_LWO_MAX_VALUES numbers in all.
"""
function parse_lwo(data::AbstractVector{UInt8}; base_path::AbstractString="",
                   model_name::AbstractString="undefined", missing_textures=:error,
                   missing_texture_report::Union{Nothing,Vector{MissingTexture}}=nothing)
    # Checked before the file is read, as the other loaders check it.
    missing = _missing_textures_context(missing_textures, missing_texture_report)
    tree, lwo3 = _lwo_tree(Vector{UInt8}(data))
    textures = Dict{Float64,Any}()
    for t in _lw_get(tree, "textures")::Vector{Any}
        index = _lw_get(t, "index")
        index isa Real && (textures[Float64(index)] = _lw_get(t, "fileName"))
    end
    ctx = _LWOContext(String(base_path), textures, Dict{String,Array{Float64,3}}(), Ref(_LWO_MAX_VALUES),
                      missing)
    # MaterialParser.parse: one material per surface, in key order.
    surfaces = _lw_get(tree, "materials")
    materials = AbstractMaterial[]
    names = String[]
    flats = Bool[]
    by_name = Dict{String,Int}()
    for name in _dae_keys(surfaces)
        material, flat = _lwo_material(ctx, surfaces.dict[name], name, lwo3)
        push!(materials, material)
        push!(names, name)
        push!(flats, flat)
        haskey(by_name, name) || (by_name[name] = length(materials))
    end
    # parseLayers
    meshes = AbstractObject3D[]
    by_number = Dict{Float64,AbstractObject3D}()
    pivots = IdDict{AbstractObject3D,Vec3{Float64}}()
    remap = Int[]
    for layer in _lw_get(tree, "layers")::Vector{Any}
        number = _lw_get(layer, "number")::Float64
        layer_name = _lw_get(layer, "name")
        name = _lw_truthy(layer_name) ? string(layer_name) : "$(model_name)_layer_$(_fmt_number(number))"
        label = "layer $(_fmt_number(number))"
        g = _lwo_layer_geometry(ctx, tree, layer, label)
        length(remap) < length(g.positions) ÷ 3 && resize!(remap, length(g.positions) ÷ 3)
        fill!(remap, 0)
        # getMaterials
        slots = Any[(n isa String && haskey(by_name, n)) ? by_name[n] : _LW_UNDEF for n in g.names]
        lines_or_points = g.type == "lines" || g.type == "points"
        slot_materials = Any[]
        for s in slots
            if lines_or_points
                s === _LW_UNDEF && _lwo_error("$label uses a surface that is not defined (three.js reads its color)")
                m = materials[s]
                push!(slot_materials, g.type == "points" ? PointsMaterial(; color=m.color, size=0.1, map=m.map) :
                                                         LineBasicMaterial(; color=m.color))
            else
                push!(slot_materials, s === _LW_UNDEF ? _LW_UNDEF : materials[s])
            end
        end
        defined = findall(m -> m !== _LW_UNDEF, slot_materials)
        flat_of(k) = slots[k] === _LW_UNDEF ? true : flats[slots[k]]
        obj = if length(defined) == 1
            _lwo_object(g, g.indices, true, slot_materials[defined[1]], flat_of(defined[1]), name, remap)
        else
            # A material array: what the geometry groups draw, per material.
            holder = Group(; name=name)
            elem = g.type == "lines" ? 2 : g.type == "points" ? 1 : 3
            by_slot = [NTuple{3,Int}[] for _ in slot_materials]
            for group in g.groups
                0 <= group[3] < length(by_slot) && push!(by_slot[group[3] + 1], group)
            end
            for (k, m) in enumerate(slot_materials)
                m === _LW_UNDEF && continue
                entries = Int[]
                # each group's count of entries, up to the whole index
                sizehint!(entries, min(length(g.indices), sum(group -> max(group[2], 0), by_slot[k]; init=0)))
                for (start, count, _) in by_slot[k]
                    _lwo_group_entries!(entries, g.indices, start, count, elem)
                end
                isempty(entries) && continue
                add!(holder, _lwo_object(g, entries, false, m, flat_of(k), name, remap))
            end
            holder
        end
        pivot = _lw_get(layer, "pivot")::Vector{Any}
        any(p -> p != 0, pivot) && (pivots[obj] = Vec3{Float64}(pivot[1], pivot[2], pivot[3]))
        by_number[number] = obj
        parent = _lw_get(layer, "parent")::Float64
        if parent == -1
            push!(meshes, obj)
        else
            target = get(by_number, parent, nothing)
            target === nothing && _lwo_error("$label has parent layer $(_fmt_number(parent)), which is not defined before it")
            # Object3D.add refuses the object itself (a console error).
            target === obj || add!(target, obj)
        end
    end
    return LWOAsset(meshes, materials, names, pivots, _missing_textures_list(ctx.missing))
end

# LWOLoader.load: the model name and texture path from the URL.
function _lwo_url_parts(path::String)
    k = findfirst("Objects", path)
    base = k === nothing ? "./" : path[1:prevind(path, first(k))]
    # url.split( path ).pop().split( '.' )[ 0 ]: the text after the last
    # separator of a left-to-right, non-overlapping split
    tail = if isempty(base)
        isempty(path) ? "" : string(last(path))
    else
        from = 1
        while (j = findnext(base, path, from)) !== nothing
            from = nextind(path, last(j))
        end
        path[from:end]
    end
    dot = findfirst('.', tail)
    return base, dot === nothing ? tail : tail[1:prevind(tail, dot)]
end

"""
    load_lwo(path; missing_textures=:error, missing_texture_report=nothing) -> LWOAsset

Read the `.lwo` file at `path` with [`parse_lwo`](@ref), with the model name
and texture path `LWOLoader.load` takes from the URL: textures resolve against
the part of `path` before its first `Objects` (the LightWave content
directory) or, when it has none, against the file's directory (three.js uses
the page's URL), and the model name is the text after that part up to its
first dot. The keywords are those of `parse_lwo`.
"""
function load_lwo(path::AbstractString; missing_textures=:error,
                  missing_texture_report::Union{Nothing,Vector{MissingTexture}}=nothing)
    p = String(path)
    base, model = _lwo_url_parts(p)
    occursin("Objects", p) || (base = dirname(abspath(p)) * "/")
    return parse_lwo(read(p); base_path=base, model_name=model, missing_textures=missing_textures,
                     missing_texture_report=missing_texture_report)
end

"""
    LWOLoader(path; kwargs...) -> LWOAsset

Load a `.lwo` file with [`load_lwo`](@ref) (taking its keywords), matching three.js `LWOLoader`
naming; the result holds the `meshes` and `materials` three.js returns.
"""
LWOLoader(path::AbstractString; kwargs...) = load_lwo(path; kwargs...)
