# --------------------------------------------------------------------------
# LDraw loader: a port of three.js r186 examples/jsm/loaders/LDrawLoader.js.
# The asynchronous fetch chain becomes a synchronous resolver (a directory or
# a function), and the three.js object tree is built in an intermediate form
# (`_LDNode`, `_LDObj`) whose colour-code placeholders are resolved exactly
# where LDrawLoader resolves them, before Diff3D objects are made.
# --------------------------------------------------------------------------

# Nesting of sub-files being processed at once (models and primitives).
const _LDRAW_MAX_DEPTH = 128
# Faces and line segments copied while merging primitives into their parents,
# over the whole load (three.js copies every primitive instance).
const _LDRAW_MAX_ELEMENTS = 1 << 22
# Groups and objects made while instancing sub-models.
const _LDRAW_MAX_NODES = 1 << 20
# Bytes of sub-file text read from the library over the whole load.
const _LDRAW_MAX_BYTES = 1 << 30

const _LD_MAIN_COLOUR_CODE = "16"
const _LD_MAIN_EDGE_COLOUR_CODE = "24"
# LDrawLoader.js:93: hashMultiplier.
const _LD_HASH_MUL = (1 + 1e-10) * 1e2

_ldraw_error(msg::AbstractString) = throw(ArgumentError("LDraw: " * msg))

# An error LDrawLoader throws (or a promise it rejects): it is caught where
# LDrawLoader catches it (a non-primitive sub-file that fails is skipped with
# a warning) and becomes an ArgumentError otherwise.
struct _LDrawThrow <: Exception
    msg::String
end

# ---------------------------------------------------------------- materials

# An edge material (LineBasicMaterial) and its conditional-edge material.
mutable struct _LDEdge
    name::String
    color::Color3{Float64}
    opacity::Float64
    transparent::Bool
    cond_name::String
    missing::Bool
end

# A material of parseColorMetaDirective (a MeshStandardMaterial) with its edge
# material (edgeMaterialCache).
mutable struct _LDMat
    name::String
    code::Union{Nothing,String}
    color::Color3{Float64}
    emissive::Color3{Float64}
    roughness::Float64
    metalness::Float64
    opacity::Float64
    transparent::Bool
    missing::Bool
    edge::_LDEdge
end

# A conditional-edge material, identified by its edge material.
struct _LDCond
    edge::_LDEdge
end

# ------------------------------------------------------------- parsed files

struct _LDSub
    material::Union{Nothing,_LDMat}
    code::String
    m::NTuple{16,Float64}            # Matrix4 elements, column-major
    file_name::String
    inverted::Bool
    starting_step::Bool
end

struct _LDFaceRec
    code::String
    material::Union{Nothing,_LDMat}
    nv::Int
    v::NTuple{4,NTuple{3,Float64}}
    double_sided::Bool
end

struct _LDSegRec
    code::String
    material::Union{Nothing,_LDMat}
    v0::NTuple{3,Float64}
    v1::NTuple{3,Float64}
end

# LDrawParsedCache.parse result.
struct _LDInfo
    faces::Vector{_LDFaceRec}
    lines::Vector{_LDSegRec}
    conds::Vector{_LDSegRec}
    type::String
    category::Union{Nothing,String}
    keywords::Union{Nothing,Vector{String}}
    author::Union{Nothing,String}
    subobjects::Vector{_LDSub}
    total_faces::Int
    materials::Dict{String,_LDMat}
    file_name::Union{Nothing,String}
end

# A face being merged and smoothed (the cloned face objects of
# LDrawParsedCache.cloneResult and processIntoMesh).
mutable struct _LDFace
    code::String
    material::Union{Nothing,_LDMat}
    nv::Int
    v::NTuple{4,NTuple{3,Float64}}
    double_sided::Bool
    has_fn::Bool
    fn::NTuple{3,Float64}
    w::NTuple{4,Int}                 # normal wrappers, 0 = null
end

mutable struct _LDSeg
    code::String
    material::Union{Nothing,_LDMat}
    v0::NTuple{3,Float64}
    v1::NTuple{3,Float64}
end

# ----------------------------------------------------------- built objects

# The geometry createObject makes: kind 3 (Mesh), 2 (LineSegments) or 5
# (ConditionalLineSegments).
struct _LDPrim
    kind::Int
    positions::Vector{Float32}
    normals::Vector{Float32}
    groups::Vector{NTuple{2,Int}}    # (first vertex, vertex count), 0-based
end

# An object of the tree: its geometry (shared by clones, as Object3D.clone
# shares it) and its material array (copied by clones).
mutable struct _LDObj
    prim::_LDPrim
    materials::Vector{Any}           # String placeholder, _LDMat, _LDEdge, _LDCond
end

# A Group of the tree.
mutable struct _LDNode
    name::String
    matrix::Union{Nothing,NTuple{16,Float64}}
    user::Dict{String,Any}
    children::Vector{Any}            # _LDNode or _LDObj
end

# A processed primitive (processInfoSubobjects of a primitive sub-file),
# before its parent transforms and recolours it.
struct _LDPrimitive
    faces::Vector{_LDFace}
    lines::Vector{_LDSeg}
    conds::Vector{_LDSeg}
    total_faces::Int
    group::_LDNode
    face_codes::Set{String}
    materials::Dict{String,_LDMat}
end

mutable struct _LDLoader
    materials::Vector{_LDMat}
    library::Dict{String,_LDMat}
    cache::Dict{String,Any}          # lowercased name -> _LDInfo or _LDrawThrow
    resolve::Any
    file_map::Dict{String,String}
    smooth::Bool
    missing::_LDMat
    models::Dict{String,Any}         # processed non-primitive sub-files
    primitives::Dict{String,Any}     # processed primitive sub-files
    stack::Vector{String}
    elements::Int
    nodes::Int
    bytes::Int
    warnings::Vector{String}
    embedded::Int                    # FILE sections being parsed inside one another
end

function _LDLoader(resolve, file_map::Dict{String,String}, smooth::Bool)
    magenta = Color3(1.0, 0.0, 1.0)
    edge = _LDEdge("__DEFAULT", magenta, 1.0, false, "__DEFAULT", true)
    missing = _LDMat("__DEFAULT", nothing, magenta, Color3(0.0, 0.0, 0.0), 0.3, 0.0, 1.0, false,
                     true, edge)
    return _LDLoader(_LDMat[], Dict{String,_LDMat}(), Dict{String,Any}(), resolve, file_map, smooth,
                     missing, Dict{String,Any}(), Dict{String,Any}(), String[], 0, 0, 0, String[], 0)
end

# Names that are Object.prototype keys read inherited functions from
# LDrawLoader's plain-object maps (materials, the parse cache, the file map).
# File names are also looked up lowercased (the parse cache).
function _ld_check_key(s::AbstractString, what::String; lowered::Bool=false)
    (s in _JS_OBJECT_PROTOTYPE_KEYS || (lowered && lowercase(s) in _JS_OBJECT_PROTOTYPE_KEYS)) &&
        _ldraw_error("$what $(repr(s)) is an Object.prototype key, which LDrawLoader reads as an inherited property")
    return s
end

# String comparison of `<` on JavaScript strings (UTF-16 code units).
function _ld_code_less(a::String, b::String)
    isascii(a) && isascii(b) && return a < b
    return transcode(UInt16, a) < transcode(UInt16, b)
end

# ------------------------------------------------------------- LineParser

mutable struct _LDLineParser
    line::String
    n::Int
    i::Int                           # currentCharIndex (0-based)
    line_number::Int
end

_LDLineParser(line::AbstractString, line_number::Int) =
    _LDLineParser(String(line), ncodeunits(line), 0, line_number)

@inline _ld_is_space(b::UInt8) = b == 0x20 || b == 0x09

function _ld_seek!(lp::_LDLineParser)
    while lp.i < lp.n
        _ld_is_space(codeunit(lp.line, lp.i + 1)) || return
        lp.i += 1
    end
end

# getToken: the byte range (first, last) of the token, empty when first > last.
function _ld_token_range!(lp::_LDLineParser)
    p0 = lp.i
    lp.i += 1
    while lp.i < lp.n
        _ld_is_space(codeunit(lp.line, lp.i + 1)) && break
        lp.i += 1
    end
    p1 = lp.i
    _ld_seek!(lp)
    return min(p0, lp.n) + 1, min(p1, lp.n)
end

_ld_bytes_string(s::String, a::Int, b::Int) = a > b ? "" : String(codeunits(s)[a:b])

function _ld_token!(lp::_LDLineParser)
    a, b = _ld_token_range!(lp)
    return _ld_bytes_string(lp.line, a, b)
end

_ld_remaining(lp::_LDLineParser) =
    lp.i >= lp.n ? "" : String(codeunits(lp.line)[(lp.i + 1):lp.n])
_ld_at_end(lp::_LDLineParser) = lp.i >= lp.n
_ld_line_string(lp::_LDLineParser) = lp.line_number >= 0 ? " at line $(lp.line_number)" : ""

# parseFloat( getToken() ), read in place (no string per number).
function _ld_number!(lp::_LDLineParser, file::String)
    a, b = _ld_token_range!(lp)
    x = a > b ? NaN : _js_parse_float(lp.line, a, b)
    isfinite(x) ||
        _ldraw_error("the number $(repr(_ld_bytes_string(lp.line, a, b)))$(_ld_line_string(lp)) of $file is not finite " *
                     "(three.js builds NaN or infinite data)")
    return x
end

_ld_vector!(lp::_LDLineParser, file::String) =
    (_ld_number!(lp, file), _ld_number!(lp, file), _ld_number!(lp, file))

# String.prototype.trim (JavaScript whitespace).
function _ld_trim(s::String)
    i, j = _js_trim_range(codeunits(s), 1, ncodeunits(s))
    return i > j ? "" : String(codeunits(s)[i:j])
end

# --------------------------------------------------------------- colours

# Color.setStyle(style, SRGBColorSpace) for the '#' styles LDraw writes
# (Color.js:286-420); a style it does not read leaves `current` unchanged,
# as three.js warns and keeps the colour.
function _ld_style_color(L, style::String, current::Color3{Float64})
    bytes = codeunits(style)
    n = length(bytes)
    hex = n >= 2 && bytes[1] == UInt8('#')
    for k in 2:n
        b = bytes[k]
        hex &= UInt8('0') <= b <= UInt8('9') || UInt8('a') <= (b | 0x20) <= UInt8('f')
    end
    if !hex
        push!(L.warnings, "Color: Unknown color $style")
        return current
    end
    hexval(b) = UInt8('0') <= b <= UInt8('9') ? Int(b - UInt8('0')) : Int((b | 0x20) - UInt8('a')) + 10
    if n - 1 == 3
        return _color_to_working(Color3(hexval(bytes[2]) / 15, hexval(bytes[3]) / 15, hexval(bytes[4]) / 15),
                                 :srgb)
    elseif n - 1 == 6
        v = 0
        for k in 2:7
            v = 16v + hexval(bytes[k])
        end
        return _color_to_working(Color3(((v >> 16) & 255) / 255, ((v >> 8) & 255) / 255, (v & 255) / 255),
                                 :srgb)
    end
    push!(L.warnings, "Color: Invalid hex color $style")
    return current
end

# parseColorMetaDirective (LDrawLoader.js:2259-2470).
function _ld_parse_color!(L::_LDLoader, lp::_LDLineParser)
    code = nothing
    fill = "#FF00FF"
    edge_color = "#FF00FF"
    alpha = 1.0
    transparent = false
    luminance = 0.0
    finish = 0
    edge = nothing
    name = _ld_token!(lp)
    isempty(name) && throw(_LDrawThrow("Material name was expected after \"!COLOUR tag$(_ld_line_string(lp))."))
    function parse_luminance(token::String)
        lum = startswith(token, "LUMINANCE") ? _js_parse_int(token[10:end]; auto_hex=true) :
              _js_parse_int(token; auto_hex=true)
        isnan(lum) && return false
        luminance = max(0.0, min(1.0, lum / 255))
        return true
    end
    while true
        token = _ld_token!(lp)
        isempty(token) && break
        parse_luminance(token) && continue
        t = uppercase(token)
        if t == "CODE"
            code = _ld_check_key(_ld_token!(lp), "the colour code")
        elseif t == "VALUE"
            fill = _ld_token!(lp)
            if startswith(fill, "0x")
                fill = "#" * fill[3:end]
            elseif !startswith(fill, "#")
                throw(_LDrawThrow("Invalid color while parsing material$(_ld_line_string(lp))."))
            end
        elseif t == "EDGE"
            edge_color = _ld_token!(lp)
            if startswith(edge_color, "0x")
                edge_color = "#" * edge_color[3:end]
            elseif !startswith(edge_color, "#")
                _ld_check_key(edge_color, "the edge colour code")
                m = _ld_get_material(L, edge_color)
                m === nothing &&
                    throw(_LDrawThrow("Invalid edge color while parsing material$(_ld_line_string(lp))."))
                edge = m.edge
            end
        elseif t == "ALPHA"
            a = _js_parse_int(_ld_token!(lp); auto_hex=true)
            isnan(a) && throw(_LDrawThrow("Invalid alpha value in material definition$(_ld_line_string(lp))."))
            alpha = max(0.0, min(1.0, a / 255))
            alpha < 1 && (transparent = true)
        elseif t == "LUMINANCE"
            parse_luminance(_ld_token!(lp)) ||
                throw(_LDrawThrow("Invalid luminance value in material definition$(_ld_line_string(lp))."))
        elseif t == "CHROME"
            finish = 1
        elseif t == "PEARLESCENT"
            finish = 2
        elseif t == "RUBBER"
            finish = 3
        elseif t == "MATTE_METALLIC"
            finish = 4
        elseif t == "METAL"
            finish = 5
        elseif t == "MATERIAL"
            lp.i = lp.n
        else
            throw(_LDrawThrow("Unknown token \"$token\" while parsing material$(_ld_line_string(lp))."))
        end
    end
    # LDrawLoader.js:2390-2432: the finish's roughness and metalness.
    roughness, metalness = finish == 0 ? (0.3, 0.0) : finish == 2 ? (0.3, 0.25) :
                           finish == 1 ? (0.0, 1.0) : finish == 3 ? (0.9, 0.0) :
                           finish == 4 ? (0.8, 0.4) : (0.2, 0.85)
    white = Color3(1.0, 1.0, 1.0)
    color = _ld_style_color(L, fill, white)
    emissive = Color3(0.0, 0.0, 0.0)
    if luminance != 0
        e = _ld_style_color(L, fill, emissive)
        emissive = Color3(e.r * luminance, e.g * luminance, e.b * luminance)
    end
    if edge === nothing
        edge = _LDEdge(name * " - Edge", _ld_style_color(L, edge_color, white), alpha, transparent,
                       name * " - Conditional Edge", false)
        # the conditional-edge material reads the style again (and warns again)
        _ld_style_color(L, edge_color, white)
    end
    mat = _LDMat(name, code, color, emissive, roughness, metalness, alpha, transparent, false, edge)
    _ld_add_material!(L, mat)
    return mat
end

_ld_key(code::Union{Nothing,String}) = code === nothing ? "null" : code

# addMaterial: the first material of a code joins the library.
function _ld_add_material!(L::_LDLoader, mat::_LDMat)
    key = _ld_key(mat.code)
    if !haskey(L.library, key)
        push!(L.materials, mat)
        L.library[key] = mat
    end
    return L
end

# LDrawLoader.getMaterial: a direct colour (0x2RRGGBB) or a library material.
function _ld_get_material(L::_LDLoader, code::String)
    if startswith(code, "0x2")
        c = code[4:end]
        return _ld_parse_color!(L, _LDLineParser("Direct_Color_$c CODE -1 VALUE #$c EDGE #$c", -1))
    end
    return get(L.library, code, nothing)
end

# addDefaultMaterials (LDrawLoader.js:1952-1960).
function _ld_add_default_materials!(L::_LDLoader)
    _ld_add_material!(L, _ld_parse_color!(L, _LDLineParser("Main_Colour CODE 16 VALUE #FF8080 EDGE #333333", -1)))
    _ld_add_material!(L, _ld_parse_color!(L, _LDLineParser("Edge_Colour CODE 24 VALUE #A0A0A0 EDGE #333333", -1)))
    return L
end

# preloadMaterials: the `0 !COLOUR` lines of an LDConfig file.
function _ld_preload_materials!(L::_LDLoader, text::String)
    for line in split(text, ('\n', '\r'))
        startswith(line, "0 !COLOUR") || continue
        # LineParser( directive ) reads from the directive's first character.
        _ld_parse_color!(L, _LDLineParser(SubString(line, 10), -1))
    end
    return L
end

# ----------------------------------------------------------------- parse

# LDrawParsedCache.parse (LDrawLoader.js:637-1065).
function _ld_parse(L::_LDLoader, text::String, file_name::Union{Nothing,String})
    label = file_name === nothing ? "the model" : repr(file_name)
    faces = _LDFaceRec[]
    lines = _LDSegRec[]
    conds = _LDSegRec[]
    subobjects = _LDSub[]
    materials = Dict{String,_LDMat}()
    type = "Model"
    category = nothing
    keywords = nothing
    author = nothing
    total_faces = 0
    occursin("\r\n", text) && (text = replace(text, "\r\n" => "\n"))
    all_lines = split(text, '\n')
    embedded = false
    embedded_name = ""
    embedded_text = IOBuffer()
    bfc_certified = false
    bfc_ccw = true
    bfc_inverted = false
    bfc_cull = true
    starting_step = false
    local_material(code) = get(materials, code, nothing)
    code_token!(lp) = _ld_check_key(_ld_token!(lp), "the colour code")
    for (index, line) in enumerate(all_lines)
        isempty(line) && continue
        if embedded
            if startswith(line, "0 FILE ")
                _ld_set_data!(L, embedded_name, String(take!(embedded_text)))
                embedded_name = String(SubString(line, 8))
            else
                write(embedded_text, line, '\n')
            end
            continue
        end
        lp = _LDLineParser(line, index)
        _ld_seek!(lp)
        _ld_at_end(lp) && continue
        line_type = _ld_token!(lp)
        if line_type == "0"
            meta = _ld_token!(lp)
            isempty(meta) && continue
            if meta == "!LDRAW_ORG"
                type = _ld_token!(lp)
            elseif meta == "!COLOUR"
                mat = _ld_parse_color!(L, lp)
                materials[_ld_key(mat.code)] = mat
            elseif meta == "!CATEGORY"
                category = _ld_token!(lp)
            elseif meta == "!KEYWORDS"
                keywords === nothing && (keywords = String[])
                for k in split(_ld_remaining(lp), ',')
                    push!(keywords, _ld_trim(String(k)))
                end
            elseif meta == "FILE"
                if index > 1
                    embedded = true
                    embedded_name = _ld_remaining(lp)
                    bfc_certified = false
                    bfc_ccw = true
                end
            elseif meta == "BFC"
                while !_ld_at_end(lp)
                    token = _ld_token!(lp)
                    if token == "CERTIFY" || token == "NOCERTIFY"
                        bfc_certified = token == "CERTIFY"
                        bfc_ccw = true
                    elseif token == "CW" || token == "CCW"
                        bfc_ccw = token == "CCW"
                    elseif token == "INVERTNEXT"
                        bfc_inverted = true
                    elseif token == "CLIP" || token == "NOCLIP"
                        bfc_cull = token == "CLIP"
                    else
                        push!(L.warnings, "BFC directive \"$token\" is unknown.")
                    end
                end
            elseif meta == "STEP"
                starting_step = true
            elseif meta == "Author:"
                author = _ld_token!(lp)
            end
        elseif line_type == "1"
            code = code_token!(lp)
            mat = local_material(code)
            px = _ld_number!(lp, label); py = _ld_number!(lp, label); pz = _ld_number!(lp, label)
            m0 = _ld_number!(lp, label); m1 = _ld_number!(lp, label); m2 = _ld_number!(lp, label)
            m3 = _ld_number!(lp, label); m4 = _ld_number!(lp, label); m5 = _ld_number!(lp, label)
            m6 = _ld_number!(lp, label); m7 = _ld_number!(lp, label); m8 = _ld_number!(lp, label)
            # Matrix4.set( m0, m1, m2, posX, m3, ... ): row-major arguments.
            matrix = (m0, m3, m6, 0.0, m1, m4, m7, 0.0, m2, m5, m8, 0.0, px, py, pz, 1.0)
            name = replace(_ld_trim(_ld_remaining(lp)), '\\' => '/')
            _ld_check_key(name, "the file name"; lowered=true)
            mapped = get(L.file_map, name, "")
            if !isempty(mapped)
                name = mapped
            elseif startswith(name, "s/")
                name = "parts/" * name
            elseif startswith(name, "48/")
                name = "p/" * name
            end
            _ld_check_key(name, "the file name"; lowered=true)
            push!(subobjects, _LDSub(mat, code, matrix, name, bfc_inverted, starting_step))
            starting_step = false
            bfc_inverted = false
        elseif line_type == "2"
            code = code_token!(lp)
            v0 = _ld_vector!(lp, label); v1 = _ld_vector!(lp, label)
            push!(lines, _LDSegRec(code, local_material(code), v0, v1))
        elseif line_type == "5"
            code = code_token!(lp)
            v0 = _ld_vector!(lp, label); v1 = _ld_vector!(lp, label)
            _ld_vector!(lp, label); _ld_vector!(lp, label)    # control points
            push!(conds, _LDSegRec(code, local_material(code), v0, v1))
        elseif line_type == "3" || line_type == "4"
            code = code_token!(lp)
            double = !bfc_certified || !bfc_cull
            nv = line_type == "3" ? 3 : 4
            a = _ld_vector!(lp, label); b = _ld_vector!(lp, label); c = _ld_vector!(lp, label)
            d = nv == 4 ? _ld_vector!(lp, label) : (0.0, 0.0, 0.0)
            v = if bfc_ccw
                (a, b, c, d)
            else
                nv == 3 ? (c, b, a, d) : (d, c, b, a)
            end
            push!(faces, _LDFaceRec(code, local_material(code), nv, v, double))
            total_faces += (nv == 3 ? 1 : 2) * (double ? 2 : 1)
        else
            throw(_LDrawThrow("Unknown line type \"$line_type\"$(_ld_line_string(lp)) in $label."))
        end
    end
    embedded && _ld_set_data!(L, embedded_name, String(take!(embedded_text)))
    return _LDInfo(faces, lines, conds, type, category, keywords, author, subobjects, total_faces,
                   materials, file_name)
end

# setData: an embedded file joins the parse cache.
function _ld_set_data!(L::_LDLoader, name::String, text::String)
    _ld_check_key(name, "the embedded file name"; lowered=true)
    # A FILE line the splitter does not see ("0  FILE", two spaces) opens a
    # FILE section inside the one being parsed, which three.js parses
    # recursively until its stack overflows.
    L.embedded < _LDRAW_MAX_DEPTH ||
        _ldraw_error("FILE sections are nested more than $_LDRAW_MAX_DEPTH deep")
    L.embedded += 1
    # parsed while its MPD is parsed: an error fails that file's parse
    info = try
        _ld_parse(L, text, name)
    finally
        L.embedded -= 1
    end
    L.cache[lowercase(name)] = info
    return L
end

# A parse whose LDrawLoader error is kept in the cache, as the rejected
# promise is.
function _ld_parse_cached(L::_LDLoader, text::String, name::String)
    try
        return _ld_parse(L, text, name)
    catch err
        err isa _LDrawThrow || rethrow()
        return err
    end
end

# FileLoader's decoding of a fetched file (TextDecoder: BOM dropped,
# malformed UTF-8 replaced).
function _ld_decode(data)
    if data isa AbstractString
        # JavaScript strings hold no malformed UTF-8: TextDecoder replaced it.
        text = String(data)
        return isvalid(text) ? text : _utf8_replace_invalid(text)
    end
    data isa AbstractVector{UInt8} ||
        _ldraw_error("the library function returned a $(typeof(data)); it must return a String, bytes or nothing")
    text = String(_strip_utf8_bom(Vector{UInt8}(data)))
    return isvalid(text) ? text : _utf8_replace_invalid(text)
end

# fetchData (LDrawLoader.js:550-635): the LDraw library folders, as is,
# relative to itself, then the same in lower case.
function _ld_fetch(L::_LDLoader, file_name::String)
    L.resolve === nothing && throw(_LDrawThrow("Subobject \"$file_name\" could not be loaded."))
    name = file_name
    lowered = false
    state = 0
    while state != 6
        url = name
        if state == 3
            state += 1
        elseif state == 0
            url = "parts/" * url
            state += 1
        elseif state == 1
            url = "p/" * url
            state += 1
        elseif state == 2
            url = "models/" * url
            state += 1
        elseif state == 4
            k = findlast('/', name)
            url = (k === nothing ? "" : name[1:k]) * url
            state += 1
        elseif state == 5
            if lowered
                state = 6
            else
                name = lowercase(name)
                url = name
                lowered = true
                state = 0
            end
        end
        data = L.resolve(url)
        if data !== nothing
            text = _ld_decode(data)
            L.bytes += sizeof(text)
            L.bytes <= _LDRAW_MAX_BYTES ||
                _ldraw_error("the library's sub-files hold more than $_LDRAW_MAX_BYTES bytes")
            return text
        end
    end
    throw(_LDrawThrow("Subobject \"$name\" could not be loaded."))
end

# ensureDataLoaded + getData( name, false ).
function _ld_ensure!(L::_LDLoader, name::String)
    key = lowercase(name)
    entry = get(L.cache, key, nothing)
    if entry === nothing
        entry = try
            _ld_parse_cached(L, _ld_fetch(L, name), name)
        catch err
            err isa _LDrawThrow || rethrow()
            err
        end
        L.cache[key] = entry
    end
    entry isa _LDrawThrow && throw(entry)
    return entry::_LDInfo
end

_ld_is_primitive(type::String) = occursin(r"primitive"i, type) || type == "Subpart"
_ld_is_part(type::String) = type == "Part" || type == "Unofficial_Part"

# ----------------------------------------------------------- vector math

@inline _ld_sub(a, b) = (a[1] - b[1], a[2] - b[2], a[3] - b[3])
@inline _ld_add(a, b) = (a[1] + b[1], a[2] + b[2], a[3] + b[3])
@inline _ld_dot(a, b) = a[1] * b[1] + a[2] * b[2] + a[3] * b[3]
@inline _ld_cross(a, b) = (a[2] * b[3] - a[3] * b[2], a[3] * b[1] - a[1] * b[3], a[1] * b[2] - a[2] * b[1])
# Vector3.normalize: divideScalar( length() || 1 ), a multiply by 1 / length.
@inline function _ld_normalize(a)
    l = sqrt(a[1] * a[1] + a[2] * a[2] + a[3] * a[3])
    s = 1 / (l == 0 || isnan(l) ? 1.0 : l)
    return (a[1] * s, a[2] * s, a[3] * s)
end

# Vector3.applyMatrix4 with an affine matrix (w = 1).
@inline function _ld_transform(e::NTuple{16,Float64}, v::NTuple{3,Float64}, file::String)
    x, y, z = v
    w = 1 / (e[4] * x + e[8] * y + e[12] * z + e[16])
    r = ((e[1] * x + e[5] * y + e[9] * z + e[13]) * w,
         (e[2] * x + e[6] * y + e[10] * z + e[14]) * w,
         (e[3] * x + e[7] * y + e[11] * z + e[15]) * w)
    all(isfinite, r) ||
        _ldraw_error("placing $file overflows to a non-finite vertex (three.js builds NaN data)")
    return r
end

# Matrix4.determinant (Matrix4.js:626-648).
function _ld_determinant(te::NTuple{16,Float64})
    n11, n12, n13, n14 = te[1], te[5], te[9], te[13]
    n21, n22, n23, n24 = te[2], te[6], te[10], te[14]
    n31, n32, n33, n34 = te[3], te[7], te[11], te[15]
    n41, n42, n43, n44 = te[4], te[8], te[12], te[16]
    t11 = n23 * n34 - n24 * n33
    t12 = n22 * n34 - n24 * n32
    t13 = n22 * n33 - n23 * n32
    t21 = n21 * n34 - n24 * n31
    t22 = n21 * n33 - n23 * n31
    t23 = n21 * n32 - n22 * n31
    return n11 * (n42 * t11 - n43 * t12 + n44 * t13) -
           n12 * (n41 * t11 - n43 * t21 + n44 * t22) +
           n13 * (n41 * t12 - n42 * t21 + n44 * t23) -
           n14 * (n41 * t13 - n42 * t22 + n43 * t23)
end

# ------------------------------------------------------------- materials

# getMaterialFromCode (LDrawLoader.js:1150-1161).
function _ld_material_from_code(code::String, parent::String, hierarchy::Dict{String,_LDMat},
                                for_edge::Bool)
    passthrough = (!for_edge && code == _LD_MAIN_COLOUR_CODE) || (for_edge && code == _LD_MAIN_EDGE_COLOUR_CODE)
    passthrough && (code = parent)
    return get(hierarchy, code, nothing)
end

# applyMaterialsToMesh (LDrawLoader.js:2083-2170).
function _ld_apply_materials!(L::_LDLoader, node::_LDNode, parent::String, hierarchy::Dict{String,_LDMat},
                              final::Bool=false)
    for child in node.children
        if child isa _LDNode
            _ld_apply_materials!(L, child, parent, hierarchy, final)
        else
            obj = child::_LDObj
            for i in eachindex(obj.materials)
                m = obj.materials[i]
                m isa String && (obj.materials[i] = _ld_resolve_material(L, obj.prim.kind, m, parent, hierarchy, final))
            end
        end
    end
    return node
end

function _ld_resolve_material(L::_LDLoader, kind::Int, code::String, parent::String,
                              hierarchy::Dict{String,_LDMat}, final::Bool)
    parent == _LD_MAIN_COLOUR_CODE && !haskey(hierarchy, code) && !final && return code
    for_edge = kind != 3
    passthrough = (!for_edge && code == _LD_MAIN_COLOUR_CODE) || (for_edge && code == _LD_MAIN_EDGE_COLOUR_CODE)
    passthrough && (code = parent)
    mat = if haskey(hierarchy, code)
        hierarchy[code]
    elseif final
        m = _ld_get_material(L, code)
        if m === nothing
            push!(L.warnings, "Material properties for code $code not available.")
            m = L.missing
        end
        m
    else
        return code
    end
    kind == 3 && return mat
    return kind == 2 ? mat.edge : _LDCond(mat.edge)
end

# ----------------------------------------------------------- smoothNormals

@inline function _ld_toint32(x::Float64)
    isfinite(x) || return Int32(0)
    return reinterpret(Int32, UInt32(mod(trunc(x), 4294967296.0)))
end

@inline _ld_hash_vertex(v) =
    (_ld_toint32(v[1] * _LD_HASH_MUL), _ld_toint32(v[2] * _LD_HASH_MUL), _ld_toint32(v[3] * _LD_HASH_MUL))
@inline _ld_hash_edge(a, b) = (_ld_hash_vertex(a)..., _ld_hash_vertex(b)...)

# toNormalizedRay: (origin, direction).
@inline function _ld_normalized_ray(v0, v1)
    d = _ld_normalize(_ld_sub(v1, v0))
    s = _ld_dot(v0, d)
    return (v0[1] + d[1] * -s, v0[2] + d[2] * -s, v0[3] + d[3] * -s), d
end

# The segment intervals of a hard-edge ray, sorted by start with the running
# maximum of their ends, so "some interval holds [d0, d1]" is one search
# (the loop of LDrawLoader.js:228-238 tries every interval).
struct _LDRayIntervals
    direction::NTuple{3,Float64}
    starts::Vector{Float64}
    max_ends::Vector{Float64}
end

function _ld_intervals(direction, distances::Vector{Float64})
    pairs = Tuple{Float64,Float64}[]
    for i in 1:2:length(distances)
        a, b = distances[i], distances[i + 1]
        (isnan(a) || isnan(b)) || push!(pairs, (a, b))
    end
    sort!(pairs; by=first)
    starts = first.(pairs)
    ends = last.(pairs)
    for i in 2:length(ends)
        ends[i] = max(ends[i], ends[i - 1])
    end
    return _LDRayIntervals(direction, starts, ends)
end

function _ld_in_intervals(r::_LDRayIntervals, d0::Float64, d1::Float64)
    (isnan(d0) || isnan(d1)) && return false
    # JavaScript's `d0 >= start` holds for -0 against 0, so the search
    # compares with `<`, not `isless` (which orders -0 before 0).
    k = searchsortedlast(r.starts, d0; lt=<)
    return k >= 1 && r.max_ends[k] >= d1
end

function _ld_face_normals!(faces::Vector{_LDFace})
    for f in faces
        f.fn = _ld_normalize(_ld_cross(_ld_sub(f.v[2], f.v[1]), _ld_sub(f.v[3], f.v[2])))
        f.has_fn = true
    end
end

# smoothNormals (LDrawLoader.js:78-408). Normal vectors are `norms`, the
# `{ norm }` wrappers `wnorm` (wrapper -> vector).
function _ld_smooth_normals!(faces::Vector{_LDFace}, lines::Vector{_LDSeg}, check_sub::Bool,
                             norms::Vector{NTuple{3,Float64}}, wnorm::Vector{Int})
    Key = NTuple{6,Int32}
    hard = Set{Key}()
    ray_of = Dict{Key,Int}()
    ray_dirs = NTuple{3,Float64}[]
    ray_dist = Vector{Float64}[]
    for ls in lines
        push!(hard, _ld_hash_edge(ls.v0, ls.v1))
        push!(hard, _ld_hash_edge(ls.v1, ls.v0))
        if check_sub
            o, d = _ld_normalized_ray(ls.v0, ls.v1)
            rh1 = (_ld_hash_vertex(o)..., _ld_hash_vertex(d)...)
            if !haskey(ray_of, rh1)
                # the info keeps the ray of the second toNormalizedRay call
                o2, d2 = _ld_normalized_ray(ls.v1, ls.v0)
                rh2 = (_ld_hash_vertex(o2)..., _ld_hash_vertex(d2)...)
                push!(ray_dirs, d2)
                push!(ray_dist, Float64[])
                ray_of[rh1] = length(ray_dirs)
                ray_of[rh2] = length(ray_dirs)
            end
            k = ray_of[rh1]
            d0 = _ld_dot(ray_dirs[k], ls.v0)
            d1 = _ld_dot(ray_dirs[k], ls.v1)
            d0 > d1 && ((d0, d1) = (d1, d0))
            push!(ray_dist[k], d0, d1)
        end
    end
    intervals = [_ld_intervals(ray_dirs[k], ray_dist[k]) for k in eachindex(ray_dirs)]
    # halfEdgeList: an insertion-ordered map with deletion.
    order = Key[]
    entries = Tuple{Int,_LDFace}[]
    alive = Bool[]
    slot = Dict{Key,Int}()
    for tri in faces
        n = tri.nv
        for i2 in 0:(n - 1)
            v0 = tri.v[i2 + 1]
            v1 = tri.v[(i2 + 1) % n + 1]
            hash = _ld_hash_edge(v0, v1)
            hash in hard && continue
            if check_sub
                o, d = _ld_normalized_ray(v0, v1)
                k = get(ray_of, (_ld_hash_vertex(o)..., _ld_hash_vertex(d)...), 0)
                if k != 0
                    r = intervals[k]
                    d0 = _ld_dot(r.direction, v0)
                    d1 = _ld_dot(r.direction, v1)
                    d0 > d1 && ((d0, d1) = (d1, d0))
                    _ld_in_intervals(r, d0, d1) && continue
                end
            end
            s = get(slot, hash, 0)
            if s == 0
                push!(order, hash)
                push!(entries, (i2, tri))
                push!(alive, true)
                slot[hash] = length(order)
            else
                entries[s] = (i2, tri)
            end
        end
    end
    remove!(key) = (s = pop!(slot, key, 0); s == 0 || (alive[s] = false); nothing)
    new_wrapper!() = (push!(norms, (0.0, 0.0, 0.0)); push!(wnorm, length(norms)); length(wnorm))
    addto!(w, v) = (norms[wnorm[w]] = _ld_add(norms[wnorm[w]], v))
    cursor = 1
    queue = Tuple{Int,_LDFace}[]
    while true
        while cursor <= length(order) && !alive[cursor]
            cursor += 1
        end
        cursor > length(order) && break
        push!(queue, entries[cursor])
        while !isempty(queue)
            tri = pop!(queue)[2]
            n = tri.nv
            for index in 0:(n - 1)
                nxt = (index + 1) % n
                v0 = tri.v[index + 1]
                v1 = tri.v[nxt + 1]
                remove!(_ld_hash_edge(v0, v1))
                rev = _ld_hash_edge(v1, v0)
                s = get(slot, rev, 0)
                s == 0 && continue
                other_index, other = entries[s]
                abs(_ld_dot(other.fn, tri.fn)) < 0.25 && continue
                push!(queue, entries[s])
                remove!(rev)
                other_next = (other_index + 1) % other.nv
                for (a_i, b_i) in ((index, other_next), (nxt, other_index))
                    a = tri.w[a_i + 1]
                    b = other.w[b_i + 1]
                    if a != 0 && b != 0 && a != b
                        addto!(b, norms[wnorm[a]])
                        wnorm[a] = wnorm[b]
                    end
                    shared = a != 0 ? a : b
                    shared == 0 && (shared = new_wrapper!())
                    if tri.w[a_i + 1] == 0
                        tri.w = Base.setindex(tri.w, shared, a_i + 1)
                        addto!(shared, tri.fn)
                    end
                    if other.w[b_i + 1] == 0
                        other.w = Base.setindex(other.w, shared, b_i + 1)
                        addto!(shared, other.fn)
                    end
                end
            end
        end
    end
    for i in eachindex(norms)
        norms[i] = _ld_normalize(norms[i])
    end
    return nothing
end

# ------------------------------------------------------------ createObject

function _ld_create_object(faces_or_segs::Vector, kind::Int,
                           norms::Vector{NTuple{3,Float64}}, wnorm::Vector{Int})
    elements = sort(faces_or_segs; alg=MergeSort, lt=(a, b) -> _ld_code_less(a.code, b.code))
    total = 0
    for e in elements
        total += kind == 3 ? (e.nv == 4 ? 6 : 3) * (e.double_sided ? 2 : 1) : 2
    end
    positions = Vector{Float32}(undef, 3total)
    normals = kind == 3 ? Vector{Float32}(undef, 3total) : Float32[]
    groups = NTuple{2,Int}[]
    materials = Any[]
    prev = nothing
    index0 = 0
    count = 0
    offset = 0
    put!(buf, k, p) = (buf[k + 1] = Float32(p[1]); buf[k + 2] = Float32(p[2]); buf[k + 3] = Float32(p[3]))
    for e in elements
        if kind == 3
            f = e::_LDFace
            quad = f.nv == 4
            vs = quad ? (f.v[1], f.v[2], f.v[3], f.v[1], f.v[3], f.v[4]) : (f.v[1], f.v[2], f.v[3])
            sides = f.double_sided ? 2 : 1
            nvert = length(vs)
            for s in 0:(sides - 1), j in 0:(nvert - 1)
                put!(positions, offset + (s * nvert + j) * 3, vs[s == 0 ? j + 1 : nvert - j])
            end
            if !f.has_fn
                f.fn = _ld_normalize(_ld_cross(_ld_sub(vs[2], vs[1]), _ld_sub(vs[3], vs[2])))
                f.has_fn = true
            end
            ws = quad ? (f.w[1], f.w[2], f.w[3], f.w[1], f.w[3], f.w[4]) : (f.w[1], f.w[2], f.w[3])
            for s in 0:(sides - 1)
                sign = s == 0 ? 1.0 : -1.0
                for j in 0:(nvert - 1)
                    w = ws[s == 0 ? j + 1 : nvert - j]
                    n = w != 0 ? norms[wnorm[w]] : f.fn
                    put!(normals, offset + (s * nvert + j) * 3, (sign * n[1], sign * n[2], sign * n[3]))
                end
            end
            total_vert = nvert * sides
        else
            g = e::_LDSeg
            put!(positions, offset, g.v0)
            put!(positions, offset + 3, g.v1)
            total_vert = 2
        end
        if prev === nothing || prev != e.code
            prev === nothing || push!(groups, (index0, count))
            m = e.material
            push!(materials, m === nothing ? e.code : kind == 3 ? m : kind == 2 ? m.edge : _LDCond(m.edge))
            prev = e.code
            index0 = offset ÷ 3
            count = total_vert
        else
            count += total_vert
        end
        offset += 3total_vert
    end
    count > 0 && push!(groups, (index0, count))
    for x in positions
        isfinite(x) || _ldraw_error("a vertex does not fit a 32-bit float (three.js stores Infinity)")
    end
    for x in normals
        isfinite(x) || _ldraw_error("a vertex normal is not finite (three.js stores NaN)")
    end
    return _LDObj(_LDPrim(kind, positions, normals, groups), materials)
end

# --------------------------------------------------------- the object tree

function _ld_node!(L::_LDLoader, info::_LDInfo)
    _ld_count_nodes!(L, 1)
    user = Dict{String,Any}("category" => info.category,
                            "keywords" => info.keywords === nothing ? nothing : copy(info.keywords),
                            "author" => info.author, "type" => info.type, "fileName" => info.file_name)
    return _LDNode("", nothing, user, Any[])
end

function _ld_count_nodes!(L::_LDLoader, n::Int)
    L.nodes += n
    L.nodes <= _LDRAW_MAX_NODES ||
        _ldraw_error("the model makes more than $_LDRAW_MAX_NODES groups and objects")
    return L
end

function _ld_count_elements!(L::_LDLoader, n::Int)
    L.elements += n
    L.elements <= _LDRAW_MAX_ELEMENTS ||
        _ldraw_error("the model copies more than $_LDRAW_MAX_ELEMENTS faces and lines while merging primitives")
    return L
end

# Object3D.clone( true ): userData is copied (as JSON), geometry shared and
# material arrays copied.
function _ld_clone(L::_LDLoader, node::_LDNode)
    _ld_count_nodes!(L, 1)
    user = Dict{String,Any}(k => (v isa Vector{String} ? copy(v) : v) for (k, v) in node.user)
    children = Any[c isa _LDNode ? _ld_clone(L, c) : _LDObj(c.prim, copy(c.materials)) for c in node.children]
    _ld_count_nodes!(L, count(c -> c isa _LDObj, children))
    return _LDNode(node.name, node.matrix, user, children)
end

_ld_face(f::_LDFaceRec, keep_double::Bool) =
    _LDFace(f.code, f.material, f.nv, f.v, keep_double && f.double_sided, false, (0.0, 0.0, 0.0),
            (0, 0, 0, 0))
_ld_seg(s::_LDSegRec) = _LDSeg(s.code, s.material, s.v0, s.v1)

function _ld_enter!(L::_LDLoader, key::String, name::String)
    key in L.stack && _ldraw_error("$(repr(name)) includes itself (three.js never finishes loading it)")
    length(L.stack) >= _LDRAW_MAX_DEPTH &&
        _ldraw_error("sub-files are nested more than $_LDRAW_MAX_DEPTH deep")
    push!(L.stack, key)
    return nothing
end

# processInfoSubobjects (LDrawLoader.js:1180-1340) for `info` whose faces,
# lines and conditional lines are `faces`, `lines` and `conds`. Returns the
# group and the face total.
function _ld_process_subobjects!(L::_LDLoader, info::_LDInfo, faces::Vector{_LDFace},
                                 lines::Vector{_LDSeg}, conds::Vector{_LDSeg}, face_codes::Set{String})
    # Every sub-file is fetched and parsed first; a failure rejects the whole.
    for sub in info.subobjects
        _ld_ensure!(L, sub.file_name)
    end
    group = _ld_node!(L, info)
    total = info.total_faces
    for sub in info.subobjects
        subinfo = _ld_ensure!(L, sub.file_name)
        if !_ld_is_primitive(subinfo.type)
            child = _ld_load_model(L, sub.file_name)
            child === nothing && continue
            child.matrix = sub.m
            child.user["startingBuildingStep"] = sub.starting_step
            child.name = sub.file_name
            _ld_apply_materials!(L, child, sub.code, info.materials)
            child.user["colorCode"] = sub.code
            push!(group.children, child)
            continue
        end
        prim = _ld_primitive(L, sub.file_name, subinfo)
        pgroup = _ld_clone(L, prim.group)
        _ld_apply_materials!(L, pgroup, sub.code, prim.materials)
        pgroup.user["colorCode"] = sub.code
        union!(face_codes, prim.face_codes)
        isempty(pgroup.children) || push!(group.children, pgroup)
        _ld_count_elements!(L, length(prim.faces) + length(prim.lines) + length(prim.conds))
        m = sub.m
        label = repr(sub.file_name)
        inverted = (_ld_determinant(m) < 0) != sub.inverted
        code = sub.code
        line_code = code == _LD_MAIN_COLOUR_CODE ? _LD_MAIN_EDGE_COLOUR_CODE : code
        for s in prim.lines
            c = s.code == _LD_MAIN_EDGE_COLOUR_CODE ? line_code : s.code
            mat = s.material === nothing ? _ld_material_from_code(c, c, info.materials, true) : s.material
            push!(lines, _LDSeg(c, mat, _ld_transform(m, s.v0, label), _ld_transform(m, s.v1, label)))
        end
        for s in prim.conds
            c = s.code == _LD_MAIN_EDGE_COLOUR_CODE ? line_code : s.code
            mat = s.material === nothing ? _ld_material_from_code(c, c, info.materials, true) : s.material
            push!(conds, _LDSeg(c, mat, _ld_transform(m, s.v0, label), _ld_transform(m, s.v1, label)))
        end
        for f in prim.faces
            v = f.v
            v = (_ld_transform(m, v[1], label), _ld_transform(m, v[2], label), _ld_transform(m, v[3], label),
                 f.nv == 4 ? _ld_transform(m, v[4], label) : v[4])
            c = f.code == _LD_MAIN_COLOUR_CODE ? code : f.code
            mat = f.material === nothing ? _ld_material_from_code(c, code, info.materials, false) : f.material
            push!(face_codes, c)
            if inverted
                v = f.nv == 4 ? (v[4], v[3], v[2], v[1]) : (v[3], v[2], v[1], v[4])
            end
            push!(faces, _LDFace(c, mat, f.nv, v, f.double_sided, false, (0.0, 0.0, 0.0), (0, 0, 0, 0)))
        end
        total += prim.total_faces
    end
    return group, total
end

# A primitive sub-file processed once (three.js processes each instance the
# same way) and shared by every parent that merges it.
function _ld_primitive(L::_LDLoader, name::String, info::_LDInfo)
    key = lowercase(name)
    done = get(L.primitives, key, nothing)
    done isa _LDrawThrow && throw(done)
    done === nothing || return done::_LDPrimitive
    _ld_enter!(L, key, name)
    result = try
        faces = [_ld_face(f, false) for f in info.faces]
        lines = [_ld_seg(s) for s in info.lines]
        conds = [_ld_seg(s) for s in info.conds]
        _ld_count_elements!(L, length(faces) + length(lines) + length(conds))
        codes = Set{String}()
        group, total = _ld_process_subobjects!(L, info, faces, lines, conds, codes)
        _LDPrimitive(faces, lines, conds, total, group, codes, info.materials)
    catch err
        err isa _LDrawThrow || rethrow()
        err
    finally
        pop!(L.stack)
    end
    L.primitives[key] = result
    result isa _LDrawThrow && throw(result)
    return result
end

# processIntoMesh (LDrawLoader.js:1172-1385).
function _ld_process_into_mesh(L::_LDLoader, info::_LDInfo, keep_double::Bool)
    faces = [_ld_face(f, keep_double) for f in info.faces]
    lines = [_ld_seg(s) for s in info.lines]
    conds = [_ld_seg(s) for s in info.conds]
    _ld_count_elements!(L, length(faces) + length(lines) + length(conds))
    # The faces of `info` itself are not counted: the loop meant to add them
    # (LDrawLoader.js:1352) compares an index with the array and never runs.
    codes = Set{String}()
    group, _ = _ld_process_subobjects!(L, info, faces, lines, conds, codes)
    norms = NTuple{3,Float64}[]
    wnorm = Int[]
    if L.smooth
        _ld_face_normals!(faces)
        _ld_smooth_normals!(faces, lines, length(codes) > 1, norms, wnorm)
    end
    isempty(faces) || push!(group.children, _ld_create_object(faces, 3, norms, wnorm))
    isempty(lines) || push!(group.children, _ld_create_object(lines, 2, norms, wnorm))
    isempty(conds) || push!(group.children, _ld_create_object(conds, 5, norms, wnorm))
    _ld_count_nodes!(L, count(c -> c isa _LDObj, group.children))
    return group
end

# loadModel with the `.catch` of processInfoSubobjects: a non-primitive
# sub-file, or `nothing` (with a warning) when LDrawLoader fails on it.
function _ld_load_model(L::_LDLoader, name::String)
    key = lowercase(name)
    done = get(L.models, key, nothing)
    if done === nothing
        _ld_enter!(L, key, name)
        done = try
            _ld_process_into_mesh(L, _ld_ensure!(L, name), false)
        catch err
            err isa _LDrawThrow || rethrow()
            err
        finally
            pop!(L.stack)
        end
        L.models[key] = done
    end
    if done isa _LDrawThrow
        push!(L.warnings, done.msg)
        return nothing
    end
    return _ld_clone(L, done::_LDNode)
end

# computeBuildingSteps (LDrawLoader.js:2472-2495).
function _ld_building_steps!(node::_LDNode, step::Int=0)
    get(node.user, "startingBuildingStep", false) === true && (step += 1)
    node.user["buildingStep"] = step
    for c in node.children
        c isa _LDNode && (step = _ld_building_steps!(c, step))
    end
    return step
end

# ------------------------------------------------------- Diff3D objects

mutable struct _LDBuild
    conditional_lines::Bool
    materials::IdDict{Any,AbstractMaterial}
    geometries::IdDict{_LDPrim,Vector{BufferGeometry}}
end

function _ld_material(B::_LDBuild, m)
    get!(B.materials, m) do
        if m isa _LDMat
            m.missing ? MeshStandardMaterial(; name=m.name, color=m.color, roughness=m.roughness,
                                             metalness=m.metalness) :
            MeshStandardMaterial(; name=m.name, color=m.color, emissive=m.emissive, roughness=m.roughness,
                                 metalness=m.metalness, opacity=m.opacity, transparent=m.transparent,
                                 depth_write=!m.transparent, polygon_offset=true, polygon_offset_factor=1.0)
        elseif m isa _LDEdge
            LineBasicMaterial(; name=m.name, color=m.color, opacity=m.opacity, depth_write=!m.transparent)
        else
            e = (m::_LDCond).edge
            LineBasicMaterial(; name=e.cond_name, color=e.color, opacity=e.opacity, depth_write=!e.transparent)
        end
    end
end

function _ld_geometries(B::_LDBuild, prim::_LDPrim)
    get!(B.geometries, prim) do
        whole = length(prim.groups) <= 1
        ranges = whole ? [(0, length(prim.positions) ÷ 3)] : prim.groups
        map(ranges) do (start, count)
            p = Float64.(view(prim.positions, (3start + 1):(3(start + count))))
            if prim.kind == 3
                n = Float64.(view(prim.normals, (3start + 1):(3(start + count))))
                BufferGeometry(p, n, Float64[], collect(1:count), count, count ÷ 3)
            else
                BufferGeometry(p, Float64[], Float64[], Int[], count, 0)
            end
        end
    end
end

function _ld_object(B::_LDBuild, obj::_LDObj, geo::BufferGeometry, m)
    mat = _ld_material(B, m)
    return obj.prim.kind == 3 ? Mesh(geo, mat; name="") : LineSegments(geo, mat; name="")
end

function _ld_build(B::_LDBuild, node::_LDNode)
    g = Group(; name=node.name)
    node.matrix === nothing || apply_matrix4!(g, Mat4(node.matrix))
    merge!(object_user_data(g), node.user)
    for c in node.children
        if c isa _LDNode
            add!(g, _ld_build(B, c))
            continue
        end
        obj = c::_LDObj
        obj.prim.kind == 5 && !B.conditional_lines && continue
        geos = _ld_geometries(B, obj.prim)
        if length(obj.materials) == 1
            add!(g, _ld_object(B, obj, geos[1], obj.materials[1]))
        else
            holder = Group(; name="")
            for (k, m) in enumerate(obj.materials)
                add!(holder, _ld_object(B, obj, geos[k], m))
            end
            add!(g, holder)
        end
    end
    return g
end

"""
    LDrawAsset

The result of [`parse_ldraw`](@ref) and [`load_ldraw`](@ref), the `Group`
three.js `LDrawLoader` returns with the loader state that goes with it:

- `scene::Group`: the model. Each group carries the `userData` LDrawLoader
  sets, in [`object_user_data`](@ref): `"category"`, `"keywords"`,
  `"author"`, `"type"` and `"fileName"` of its file (`nothing` when the file
  does not give them), `"colorCode"` and `"startingBuildingStep"` for a
  sub-file, `"buildingStep"` for every group and `"numBuildingSteps"` for the
  root;
- `materials::Vector{MeshStandardMaterial}`: the loader's material library
  (`LDrawLoader.materials`), in the order the colours were defined;
- `edge_materials::Vector{LineBasicMaterial}`: the edge material of each of
  `materials` (LDrawLoader's `edgeMaterialCache`);
- `codes::Vector{Union{Nothing,String}}`: the LDraw colour code of each of
  `materials` (`userData.code`);
- `num_building_steps::Int`: the number of building steps (`0 STEP`) plus one;
- `warnings::Vector{String}`: what three.js reports with `console.warn`:
  unknown BFC directives, colour codes without a material (drawn with the
  magenta `"__DEFAULT"` material) and sub-files left out because they could
  not be loaded.
"""
struct LDrawAsset
    scene::Group
    materials::Vector{MeshStandardMaterial}
    edge_materials::Vector{LineBasicMaterial}
    codes::Vector{Union{Nothing,String}}
    num_building_steps::Int
    warnings::Vector{String}
end

# A library resolver: a directory (files under it only) or a function.
function _ld_resolver(library)
    library === nothing && return nothing
    if library isa AbstractString
        root = abspath(String(library))
        isdir(root) || _ldraw_error("the library $(repr(library)) is not a directory")
        # The root with its trailing separator, in the form normpath gives the
        # resolved paths (backslashes on Windows), so the containment check holds there.
        prefix = normpath(joinpath(root, ""))
        return function (url::String)
            (isempty(url) || occursin('\0', url)) && return nothing
            path = normpath(joinpath(root, url))
            startswith(path, prefix) && isfile(path) || return nothing
            return read(path)
        end
    end
    library isa Base.Callable ||
        _ldraw_error("library must be nothing, a directory or a function, got $(typeof(library))")
    return library
end

function _ld_file_map(file_map)
    file_map isa AbstractDict ||
        _ldraw_error("file_map must be a dictionary of file names, got $(typeof(file_map))")
    out = Dict{String,String}()
    for (k, v) in file_map
        (k isa AbstractString && v isa AbstractString) ||
            _ldraw_error("file_map must map file names to file names, got $(repr(k)) => $(repr(v))")
        out[_ld_decode(k)] = _ld_decode(v)
    end
    return out
end

"""
    parse_ldraw(text; library=nothing, file_map=Dict(), smooth_normals=true,
                conditional_lines=false, default_materials=false, ldconfig=nothing,
                file_name="") -> LDrawAsset

Read an LDraw model or part (`.ldr`, `.dat`, `.mpd`; a `String`, or bytes
decoded as UTF-8) as three.js r186 `LDrawLoader.parse` does, returning an
[`LDrawAsset`](@ref) whose `scene` is the group three.js returns. Malformed
UTF-8, in the text or in what `library` returns, is replaced with U+FFFD, as
`TextDecoder` replaces it for three.js.

The file's lines are read as LDrawLoader reads them: type 1 references a
sub-file with a colour and a 3x4 matrix, types 2 and 5 are edge and
conditional lines, 3 and 4 triangles and quads, and type 0 carries the meta
commands `!LDRAW_ORG` (the file type), `!COLOUR` (a material), `!CATEGORY`,
`!KEYWORDS`, `Author:`, `BFC` (`CERTIFY`, `NOCERTIFY`, `CW`, `CCW`,
`INVERTNEXT`, `CLIP`, `NOCLIP`), `STEP` and `FILE` (the files of a multi-part
`.mpd` model, which later references find first). Other meta commands are
ignored, as in three.js (`!DATA`, `!TEXMAP` and the `MATERIAL` finishes among
them).

Sub-files come from the embedded `FILE`s or from `library`: a directory, or a
function `name -> String | bytes | nothing` (three.js fetches
`partsLibraryPath + name`). Each name is tried as LDrawLoader's fetch chain
tries it: `parts/`, `p/` and `models/` before it, as written, prefixed with its
own directory, and then all of these in lower case. A directory library only
reads regular files inside it. `file_map` (a dictionary of strings) maps names
as written in the file to names to load (`setFileMap`); otherwise `s/` names are read from `parts/s/` and
`48/` names from `p/48/`.

Primitives (a `!LDRAW_ORG` type containing `primitive`, or `Subpart`) are
merged into the geometry of the file that uses them, transformed by the
reference's matrix, with colour 16 (24 for lines) taking the reference's
colour and the winding reversed when the matrix mirrors or the reference
follows `BFC INVERTNEXT`. Other sub-files become child groups named after the
file, placed by the matrix (decomposed into position, rotation and scale).
Each file's faces become one `Mesh` and its edge lines one `LineSegments`,
sorted by colour code; where three.js gives such an object an array of
materials, Diff3D makes a `Group` named `""` holding one object per material
group, in order. Faces that are not certified (`BFC CERTIFY` with `CLIP`) are
drawn from both sides by repeating them reversed, but only in the file being
parsed: three.js drops the flag when it copies a sub-file's faces, so those are
drawn from their front only. With `smooth_normals` (three.js
`smoothNormals`), vertex normals are averaged across edges that are not edge
lines and whose faces meet at less than about 75.5 degrees (|cos| >= 0.25),
as LDrawLoader computes them; positions and normals are 32-bit values, as in
three.js's `Float32Array`s.

Colours are `!COLOUR` materials: a `MeshStandardMaterial` with the colour's
sRGB `VALUE`, its `ALPHA` as opacity (transparent, without depth writes, below
255), its `LUMINANCE` as emissive colour, roughness and metalness from the
finish (default 0.3/0, `CHROME` 0/1, `PEARLESCENT` 0.3/0.25, `RUBBER` 0.9/0,
`MATTE_METALLIC` 0.8/0.4, `METAL` 0.2/0.85) and a polygon offset of factor 1,
and a `LineBasicMaterial` for its edges from `EDGE` (a colour, or the edge
material of another code). Codes resolve as LDrawLoader resolves them: in the
file that defines the colour, then in the files that use it, then in the
loader's library (every colour defined anywhere, the first definition of a code
winning, `ldconfig`'s colours first); `0x2RRGGBB` codes are direct colours.
A code that stays unresolved uses a magenta `MeshStandardMaterial` (and
`LineBasicMaterial`) named `"__DEFAULT"` and is reported in the asset's
`warnings`. `default_materials=true` first adds LDrawLoader's colours 16 and 24
(`addDefaultMaterials`, which `LDrawLoader.load` calls and `parse` does not).
`ldconfig` is the path of an `LDConfig.ldr` whose `0 !COLOUR` lines are read
first (`preloadMaterials`). `file_name` is the root's `"fileName"`.

A sub-file that cannot be found, or that fails to parse, fails the load when
the file being parsed references it directly or through primitives; deeper in
a sub-model, that sub-model is left out and reported in `warnings`, as three.js
leaves it out with a warning.

Differences from three.js: conditional lines (type 5) are left out unless
`conditional_lines=true`, which adds them as `LineSegments` drawn in full:
three.js draws them with `LDrawConditionalLineMaterial`, a shader that shows a
segment only where it is a silhouette, which Diff3D's renderers do not have
(their control points are read and checked but not kept); a conditional line
without a colour gets the magenta material (three.js leaves it without one). The
vertex buffer of a mesh ends after its last vertex (three.js sizes it for
two-sided sub-file faces it no longer draws, leaving zero vertices at the
end). Sub-files from `library` are read and parsed depth-first, in the order
the file references them; three.js fetches them concurrently and parses each
when its fetch completes, an order set by the network. A `!COLOUR` in such a
sub-file joins the loader's library when the sub-file is parsed, so where two
library sub-files define the same code differently, which definition wins (the
first), the order of `materials` and the order of `warnings` can differ from a
three.js load (the `FILE`s of a packed `.mpd` are parsed in file order by
both). Names are lower-cased with Julia's `lowercase`, which
differs from JavaScript's for `İ` and a final capital sigma.

An `ArgumentError` is raised where three.js throws (an unknown line type, a
malformed `!COLOUR`, a missing sub-file referenced from the file being parsed),
and where it would build NaN or infinite data or never finish: numbers that
are missing or not finite, vertices that overflow when placed, codes and file
names that are `Object.prototype` keys, a file that includes itself, sub-files
nested more than $_LDRAW_MAX_DEPTH deep, `FILE` sections nested more than
$_LDRAW_MAX_DEPTH deep (a `0  FILE` line, which the `.mpd` splitter does not
see, opens a section inside the one being read), more than $_LDRAW_MAX_ELEMENTS faces
and lines copied from primitives, more than $_LDRAW_MAX_NODES groups and
objects, and more than $_LDRAW_MAX_BYTES bytes of sub-file text.
"""
function parse_ldraw(text::AbstractString; library=nothing, file_map=Dict{String,String}(),
                     smooth_normals::Bool=true, conditional_lines::Bool=false,
                     default_materials::Bool=false, ldconfig::Union{Nothing,AbstractString}=nothing,
                     file_name::AbstractString="")
    L = _LDLoader(_ld_resolver(library), _ld_file_map(file_map), smooth_normals)
    try
        if ldconfig !== nothing
            _ld_preload_materials!(L, _ld_decode(read(String(ldconfig))))
        end
        default_materials && _ld_add_default_materials!(L)
        # parseModel: the text is parsed outside the cache.
        info = _ld_parse(L, _ld_decode(text), nothing)
        root = _ld_process_into_mesh(L, info, true)
        _ld_apply_materials!(L, root, _LD_MAIN_COLOUR_CODE, L.library, true)
        steps = _ld_building_steps!(root) + 1
        root.user["numBuildingSteps"] = steps
        root.user["fileName"] = String(file_name)
        B = _LDBuild(conditional_lines, IdDict{Any,AbstractMaterial}(), IdDict{_LDPrim,Vector{BufferGeometry}}())
        scene = _ld_build(B, root)
        mats = MeshStandardMaterial[_ld_material(B, m) for m in L.materials]
        edges = LineBasicMaterial[_ld_material(B, m.edge) for m in L.materials]
        return LDrawAsset(scene, mats, edges, Union{Nothing,String}[m.code for m in L.materials], steps,
                          L.warnings)
    catch err
        err isa _LDrawThrow && _ldraw_error(err.msg)
        rethrow()
    end
end

parse_ldraw(data::AbstractVector{UInt8}; kwargs...) = parse_ldraw(_ld_decode(data); kwargs...)

"""
    load_ldraw(path; library=dirname(path), default_materials=true, kwargs...) -> LDrawAsset

Read the LDraw file at `path` as three.js `LDrawLoader.load` does: the file is
decoded as UTF-8, LDrawLoader's colours 16 and 24 are added unless the model or
`ldconfig` defines them (`addDefaultMaterials`), sub-files are looked up in
`library` (by default the file's directory, standing in for three.js's parts
library path) and the root's `"fileName"` is `path`. The other keywords are
those of [`parse_ldraw`](@ref).
"""
function load_ldraw(path::AbstractString; library=dirname(abspath(String(path))), default_materials::Bool=true,
                    kwargs...)
    return parse_ldraw(_ld_decode(read(String(path))); library=library, default_materials=default_materials,
                       file_name=String(path), kwargs...)
end

"""
    LDrawLoader(path; kwargs...) -> LDrawAsset

Load an LDraw file with [`load_ldraw`](@ref) (taking its keywords), matching
three.js `LDrawLoader` naming; the asset's `scene` is the group three.js
returns.
"""
LDrawLoader(path::AbstractString; kwargs...) = load_ldraw(path; kwargs...)
