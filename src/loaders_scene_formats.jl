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
    parse_kmz(bytes) -> ColladaAsset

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
fails). Clipping, network links, ground overlays and the rest of KML are not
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
function parse_kmz(data::AbstractVector{UInt8})
    zip = _zip_relabel(() -> _zip_archive(data), _KMZ_CONTEXT)
    haskey(zip.entries, "__proto__") &&
        _kmz_error("the archive has an entry named __proto__, which unzipSync stores as the result's prototype")
    budget = Ref(_TMF_MAX_INFLATED)
    read_entry(name) = _zip_relabel(() -> _zip_read(zip, name, budget), _KMZ_CONTEXT)
    index = _KMZIndex(_js_key_order(zip.names))
    images(url::String) = (found = _kmz_find(index, url); found === nothing ? nothing : read_entry(found))
    collada(name) = _parse_collada(_kmz_decode(read_entry(name)), ".", images)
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
    load_kmz(path) -> ColladaAsset

Read the `.kmz` file at `path` with [`parse_kmz`](@ref).
"""
load_kmz(path::AbstractString) = parse_kmz(read(path))

"""
    KMZLoader(path) -> ColladaAsset

Load a `.kmz` file with [`load_kmz`](@ref), matching three.js `KMZLoader`
naming; the result holds the `scene` and `animations` of the Collada model.
"""
KMZLoader(path::AbstractString) = load_kmz(path)
