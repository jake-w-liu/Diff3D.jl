# --------------------------------------------------------------------------
# VRML 2.0 loader: a port of three.js r186 examples/jsm/loaders/VRMLLoader.js.
# The chevrotain lexer and parser it builds (VRMLLoader.js:158-285, 3348-3600)
# are reproduced by hand, token order and `longer_alt` rules included; the
# node builders work on mutable intermediate records so that objects three.js
# shares (a material reused by clones, a geometry named by USE) are shared,
# and Diff3D objects are made from their final state.
# --------------------------------------------------------------------------

# Nesting of nodes in the file.
const _VRML_MAX_DEPTH = 256
# Nodes being built inside one another: nesting plus chains of USE that name
# nodes further on in the file.
const _VRML_MAX_BUILD_DEPTH = 1024
# Objects made, clones of USE included.
const _VRML_MAX_NODES = 1 << 20
# Floats in the vertex data built from ElevationGrid and Extrusion nodes,
# whose size is a product of the file's numbers, over the whole load.
const _VRML_MAX_VALUES = 1 << 26
# Pixels of one PixelTexture.
const _VRML_MAX_PIXELS = 1 << 24
# Normal comparisons of creaseAngle smoothing and colour comparisons of
# Background painting (both quadratic in three.js), over the whole load.
const _VRML_MAX_WORK = 1 << 28

_vrml_error(msg::AbstractString) = throw(ArgumentError("VRML: " * msg))

# ---------------------------------------------------------------- lexer ---

const _VT_NODENAME = 0x01
const _VT_DEF = 0x02
const _VT_USE = 0x03
const _VT_ROUTE = 0x04
const _VT_TO = 0x05
const _VT_TRUE = 0x06
const _VT_FALSE = 0x07
const _VT_NULL = 0x08
const _VT_VERSION = 0x09
const _VT_IDENTIFIER = 0x0a
const _VT_ROUTE_IDENTIFIER = 0x0b
const _VT_STRING = 0x0c
const _VT_HEX = 0x0d
const _VT_NUMBER = 0x0e
const _VT_LSQUARE = 0x0f
const _VT_RSQUARE = 0x10
const _VT_LCURLY = 0x11
const _VT_RCURLY = 0x12
const _VT_EOF = 0x13

struct _VRToken
    kind::UInt8
    image::String
end

# VRMLLoader.js:181-194, in the order of the NodeName alternation (the first
# alternative that matches wins, so `Color` is matched in `ColorInterpolator`).
const _VRML_NODE_TYPES = (
    "Anchor", "Billboard", "Collision", "Group", "Transform",
    "Inline", "LOD", "Switch",
    "PerspectiveCamera", "OrthographicCamera",
    "AudioClip", "DirectionalLight", "PointLight", "Script", "Shape", "Sound", "SpotLight", "WorldInfo",
    "CylinderSensor", "PlaneSensor", "ProximitySensor", "SphereSensor", "TimeSensor", "TouchSensor",
    "VisibilitySensor",
    "Box", "Cone", "Cylinder", "ElevationGrid", "Extrusion", "IndexedFaceSet", "IndexedLineSet",
    "PointSet", "Sphere",
    "Color", "Coordinate", "Normal", "TextureCoordinate",
    "Appearance", "FontStyle", "ImageTexture", "Material", "MovieTexture", "PixelTexture",
    "TextureTransform",
    "ColorInterpolator", "CoordinateInterpolator", "NormalInterpolator", "OrientationInterpolator",
    "PositionInterpolator", "ScalarInterpolator",
    "Background", "Fog", "NavigationInfo", "Viewpoint",
    "Text")

# JavaScript `\s` (WhiteSpace and LineTerminator code points).
@inline _vr_js_space(c::Char) =
    c == ' ' || ('\t' <= c <= '\r') || c == ' ' || c == ' ' || (' ' <= c <= ' ') ||
    c == ' ' || c == ' ' || c == ' ' || c == ' ' || c == '　' || c == '﻿'

@inline _vr_line_end(c::Char) = c == '\n' || c == '\r' || c == ' ' || c == ' '

# The character classes of Identifier and RouteIdentifier (VRMLLoader.js:167-168).
@inline _vr_excluded(c::Char) =
    c <= ' ' || c == '"' || c == '\'' || c == '#' || c == '+' || c == ',' || c == '.' ||
    c == '[' || c == ']' || c == '\\' || c == '{' || c == '}'
@inline _vr_id_start(c::Char) = !('0' <= c <= '9') && !_vr_excluded(c) && c != '-'
@inline _vr_id_cont(c::Char) = !_vr_excluded(c)
@inline _vr_route_cont(c::Char) = !_vr_excluded(c) && c != '-'

# Each matcher returns the index after the match, or 0.
function _vr_match_identifier(s::String, i::Int)
    n = ncodeunits(s)
    (i <= n && _vr_id_start(s[i])) || return 0
    j = nextind(s, i)
    while j <= n && _vr_id_cont(s[j])
        j = nextind(s, j)
    end
    return j
end

function _vr_match_route_identifier(s::String, i::Int)
    n = ncodeunits(s)
    (i <= n && _vr_id_start(s[i])) || return 0
    j = nextind(s, i)
    while j <= n && _vr_route_cont(s[j])
        j = nextind(s, j)
    end
    (j <= n && s[j] == '.') || return 0
    j += 1
    (j <= n && _vr_id_start(s[j])) || return 0
    j = nextind(s, j)
    while j <= n && _vr_route_cont(s[j])
        j = nextind(s, j)
    end
    return j
end

@inline function _vr_match_literal(s::String, i::Int, lit::String)
    n = ncodeunits(lit)
    i + n - 1 <= ncodeunits(s) || return 0
    @inbounds for k in 1:n
        codeunit(s, i + k - 1) == codeunit(lit, k) || return 0
    end
    return i + n
end

# /"(?:[^\\"]|\\[bfnrtv"\\/]|\\u[0-9a-fA-F]{4})*"/
function _vr_match_string(s::String, i::Int)
    n = ncodeunits(s)
    (i <= n && codeunit(s, i) == UInt8('"')) || return 0
    j = i + 1
    while j <= n
        b = codeunit(s, j)
        if b == UInt8('"')
            return j + 1
        elseif b == UInt8('\\')
            j + 1 <= n || return 0
            e = codeunit(s, j + 1)
            if e in (UInt8('b'), UInt8('f'), UInt8('n'), UInt8('r'), UInt8('t'), UInt8('v'), UInt8('"'),
                     UInt8('\\'), UInt8('/'))
                j += 2
            elseif e == UInt8('u')
                j + 5 <= n || return 0
                for k in 2:5
                    isxdigit(Char(codeunit(s, j + k))) || return 0
                end
                j += 6
            else
                return 0
            end
        else
            j = nextind(s, j)
        end
    end
    return 0
end

_vr_digit(s::String, j::Int) = j <= ncodeunits(s) && UInt8('0') <= codeunit(s, j) <= UInt8('9')

# /0[xX][0-9a-fA-F]+/
function _vr_match_hex(s::String, i::Int)
    n = ncodeunits(s)
    (i + 2 <= n && codeunit(s, i) == UInt8('0') && codeunit(s, i + 1) in (UInt8('x'), UInt8('X')) &&
     isxdigit(Char(codeunit(s, i + 2)))) || return 0
    j = i + 3
    while j <= n && isxdigit(Char(codeunit(s, j)))
        j += 1
    end
    return j
end

# /[-+]?[0-9]*\.?[0-9]+([eE][-+]?[0-9]+)?/ with the regex's backtracking.
function _vr_match_number(s::String, i::Int)
    n = ncodeunits(s)
    j = i
    j <= n && codeunit(s, j) in (UInt8('-'), UInt8('+')) && (j += 1)
    k = j
    while _vr_digit(s, k)
        k += 1
    end
    if k <= n && codeunit(s, k) == UInt8('.') && _vr_digit(s, k + 1)
        k += 1
        while _vr_digit(s, k)
            k += 1
        end
    elseif k == j
        return 0
    end
    if k <= n && codeunit(s, k) in (UInt8('e'), UInt8('E'))
        m = k + 1
        m <= n && codeunit(s, m) in (UInt8('-'), UInt8('+')) && (m += 1)
        if _vr_digit(s, m)
            while _vr_digit(s, m)
                m += 1
            end
            k = m
        end
    end
    return k
end

function _vr_line_rest(s::String, i::Int)
    n = ncodeunits(s)
    j = i
    while j <= n && !_vr_line_end(s[j])
        j = nextind(s, j)
    end
    return j
end

# A keyword with `longer_alt: Identifier`.
function _vr_keyword(s::String, i::Int, lit::String)
    j = _vr_match_literal(s, i, lit)
    j == 0 && return (0, _VT_EOF)
    k = _vr_match_identifier(s, i)
    return k > j ? (k, _VT_IDENTIFIER) : (j, _VT_EOF)
end

# chevrotain's Lexer.tokenize for the token list of VRMLLoader.js:247-268.
function _vr_lex(s::String)
    tokens = _VRToken[]
    n = ncodeunits(s)
    i = 1
    while i <= n
        c = s[i]
        if c == ',' || _vr_js_space(c)
            i = nextind(s, i)
            continue
        end
        j = 0
        kind = _VT_EOF
        # NodeName (longer_alt Identifier)
        for name in _VRML_NODE_TYPES
            e = _vr_match_literal(s, i, name)
            if e != 0
                k = _vr_match_identifier(s, i)
                j, kind = k > e ? (k, _VT_IDENTIFIER) : (e, _VT_NODENAME)
                break
            end
        end
        if j == 0
            for (lit, tk) in (("DEF", _VT_DEF), ("USE", _VT_USE), ("ROUTE", _VT_ROUTE), ("TO", _VT_TO))
                e, alt = _vr_keyword(s, i, lit)
                if e != 0
                    j, kind = e, alt == _VT_IDENTIFIER ? _VT_IDENTIFIER : tk
                    break
                end
            end
        end
        if j == 0
            for (lit, tk) in (("TRUE", _VT_TRUE), ("FALSE", _VT_FALSE), ("NULL", _VT_NULL))
                e = _vr_match_literal(s, i, lit)
                if e != 0
                    j, kind = e, tk
                    break
                end
            end
        end
        if j == 0 && _vr_match_literal(s, i, "#VRML") != 0
            j, kind = _vr_line_rest(s, i), _VT_VERSION
        end
        if j == 0
            e = _vr_match_identifier(s, i)
            if e != 0
                k = _vr_match_route_identifier(s, i)
                j, kind = k > e ? (k, _VT_ROUTE_IDENTIFIER) : (e, _VT_IDENTIFIER)
            end
        end
        if j == 0
            e = _vr_match_string(s, i)
            e != 0 && ((j, kind) = (e, _VT_STRING))
        end
        if j == 0
            e = _vr_match_hex(s, i)
            e != 0 && ((j, kind) = (e, _VT_HEX))
        end
        if j == 0
            e = _vr_match_number(s, i)
            e != 0 && ((j, kind) = (e, _VT_NUMBER))
        end
        if j == 0
            kind = c == '[' ? _VT_LSQUARE : c == ']' ? _VT_RSQUARE : c == '{' ? _VT_LCURLY :
                   c == '}' ? _VT_RCURLY : _VT_EOF
            kind != _VT_EOF && (j = i + 1)
        end
        if j == 0 && c == '#'
            i = _vr_line_rest(s, i)              # Comment: skipped
            continue
        end
        if j == 0
            line = count(==('\n'), SubString(s, 1, prevind(s, i))) + 1
            _vrml_error("unexpected character $(repr(c)) at line $line (three.js: \"Lexing errors detected.\")")
        end
        push!(tokens, _VRToken(kind, String(SubString(s, i, prevind(s, j)))))
        i = j
    end
    return tokens
end

# --------------------------------------------------------------- parser ---

struct _VRUse
    name::String
end

struct _VRHex
    image::String
end

struct _VRField
    name::String
    type::Symbol                 # :node :use :string :number :hex :boolean :null, or :none
    values::Vector{Any}
end

const _VR_UNBUILT = :__vrml_unbuilt__

mutable struct _VRNode
    name::String
    def::Union{Nothing,String}
    fields::Vector{_VRField}
    build::Any
    building::Bool
end

mutable struct _VRParser
    tokens::Vector{_VRToken}
    pos::Int
    depth::Int
end

@inline _vr_peek(P::_VRParser) = P.pos <= length(P.tokens) ? P.tokens[P.pos].kind : _VT_EOF

function _vr_parse_error(P::_VRParser, what::String)
    found = P.pos <= length(P.tokens) ? repr(P.tokens[P.pos].image) : "the end of the file"
    _vrml_error("expected $what but found $found (three.js: \"Parsing errors detected.\")")
end

function _vr_consume!(P::_VRParser, kind::UInt8, what::String)
    _vr_peek(P) == kind || _vr_parse_error(P, what)
    t = P.tokens[P.pos]
    P.pos += 1
    return t
end

@inline _vr_node_start(k::UInt8) = k == _VT_DEF || k == _VT_NODENAME

function _vr_parse_vrml(P::_VRParser)
    _vr_consume!(P, _VT_VERSION, "the #VRML header")
    _vr_node_start(_vr_peek(P)) || _vr_parse_error(P, "a node")
    nodes = _VRNode[]
    while _vr_node_start(_vr_peek(P))
        push!(nodes, _vr_parse_node(P))
    end
    while _vr_peek(P) == _VT_ROUTE
        P.pos += 1
        _vr_consume!(P, _VT_ROUTE_IDENTIFIER, "a route field")
        _vr_consume!(P, _VT_TO, "TO")
        _vr_consume!(P, _VT_ROUTE_IDENTIFIER, "a route field")
    end
    _vr_peek(P) == _VT_EOF || _vr_parse_error(P, "the end of the file")
    return nodes
end

function _vr_parse_name!(P::_VRParser)
    k = _vr_peek(P)
    (k == _VT_IDENTIFIER || k == _VT_NODENAME) || _vr_parse_error(P, "a name")
    P.pos += 1
    return P.tokens[P.pos - 1].image
end

function _vr_parse_node(P::_VRParser)
    P.depth += 1
    P.depth > _VRML_MAX_DEPTH && _vrml_error("nodes are nested more than $_VRML_MAX_DEPTH deep")
    def = nothing
    if _vr_peek(P) == _VT_DEF
        P.pos += 1
        def = _vr_parse_name!(P)
    end
    name = _vr_consume!(P, _VT_NODENAME, "a node type").image
    _vr_consume!(P, _VT_LCURLY, "'{'")
    fields = _VRField[]
    while _vr_peek(P) == _VT_IDENTIFIER
        push!(fields, _vr_parse_field(P))
    end
    _vr_consume!(P, _VT_RCURLY, "'}'")
    P.depth -= 1
    return _VRNode(name, def, fields, _VR_UNBUILT, false)
end

# processField (VRMLLoader.js:427-560): the values of each kind, kind by kind.
const _VR_KIND_ORDER = (:node, :use, :string, :number, :hex, :true_literal, :false_literal, :null)

function _vr_parse_field(P::_VRParser)
    name = P.tokens[P.pos].image
    P.pos += 1
    k = _vr_peek(P)
    multi = k == _VT_LSQUARE
    if multi
        P.pos += 1
    elseif !(k in (_VT_DEF, _VT_NODENAME, _VT_USE, _VT_STRING, _VT_HEX, _VT_NUMBER, _VT_TRUE, _VT_FALSE,
                   _VT_NULL))
        _vr_parse_error(P, "a field value")
    end
    groups = Dict{Symbol,Vector{Any}}()
    add_value!(kind, v) = push!(get!(() -> Any[], groups, kind), v)
    while true
        k = _vr_peek(P)
        if _vr_node_start(k)
            add_value!(:node, _vr_parse_node(P))
        elseif k == _VT_USE
            P.pos += 1
            add_value!(:use, _VRUse(_vr_parse_name!(P)))
        elseif k == _VT_STRING
            add_value!(:string, replace(P.tokens[P.pos].image, r"'|\"" => ""))
            P.pos += 1
        elseif k == _VT_NUMBER
            img = P.tokens[P.pos].image
            add_value!(:number, _js_parse_float(img, 1, ncodeunits(img)))
            P.pos += 1
        elseif k == _VT_HEX
            add_value!(:hex, _VRHex(P.tokens[P.pos].image))
            P.pos += 1
        elseif !multi && k == _VT_TRUE
            add_value!(:true_literal, true)
            P.pos += 1
        elseif !multi && k == _VT_FALSE
            add_value!(:false_literal, false)
            P.pos += 1
        elseif k == _VT_NULL
            add_value!(:null, nothing)
            P.pos += 1
        else
            break
        end
    end
    multi && _vr_consume!(P, _VT_RSQUARE, "']'")
    values = Any[]
    type = :none
    for kind in _VR_KIND_ORDER
        haskey(groups, kind) || continue
        append!(values, groups[kind])
        type = kind === :true_literal || kind === :false_literal ? :boolean : kind
    end
    return _VRField(name, type, values)
end

# ------------------------------------------------------ build records -----

# A three.js material (MeshPhongMaterial, MeshBasicMaterial, PointsMaterial,
# LineBasicMaterial) as the loader leaves it.
mutable struct _VRMat
    kind::Symbol                  # :phong :basic :points :line
    name::String
    color::Color3{Float64}
    emissive::Color3{Float64}
    specular::Color3{Float64}
    shininess::Float64
    opacity::Float64
    transparent::Bool
    side::Symbol
    vertex_colors::Bool
    depth_write::Bool
    depth_test::Bool
    fog::Bool
    map::Any                      # _VRTex or nothing
end

_VRMat(kind::Symbol; name="", color=Color3(1.0, 1.0, 1.0), opacity=1.0, transparent=false) =
    _VRMat(kind, name, color, Color3(0.0, 0.0, 0.0),
           Color3(0.005605391621829108, 0.005605391621829108, 0.005605391621829108),   # 0x111111
           30.0, opacity, transparent, :front, false, true, true, true, nothing)

_vr_copy(m::_VRMat) = _VRMat(m.kind, m.name, m.color, m.emissive, m.specular, m.shininess, m.opacity,
                             m.transparent, m.side, m.vertex_colors, m.depth_write, m.depth_test, m.fog, m.map)

mutable struct _VRTex
    texture::Texture
    type::Int                     # TEXTURE_TYPE of a PixelTexture (0: none)
end

mutable struct _VRTextureTransform
    center::NTuple{2,Float64}
    rotation::Union{Nothing,Float64}      # nothing: three.js's default Vector2
    scale::NTuple{2,Float64}
    translation::NTuple{2,Float64}
end

# buildMaterialNode's materialData.
mutable struct _VRMaterialData
    diffuse::Union{Nothing,Color3{Float64}}
    emissive::Union{Nothing,Color3{Float64}}
    specular::Union{Nothing,Color3{Float64}}
    shininess::Any
    transparency::Any
end

# A BufferGeometry: `geometry` is nothing for one without a position
# attribute; `type` is three.js's `_type` (:mesh, :line, :points, or :none
# for the primitive geometries), `solid` its `_solid`.
mutable struct _VRGeo
    geometry::Union{Nothing,BufferGeometry}
    type::Symbol
    solid::Union{Nothing,Bool}
end

mutable struct _VRObj
    kind::Symbol                  # :group :object :mesh :lines :points :perspective :orthographic
    name::String
    position::Vec3{Float64}
    quaternion::NTuple{4,Float64}
    scale::Vec3{Float64}
    visible::Bool
    render_order::Float64
    children::Vector{_VRObj}
    geometry::Union{Nothing,_VRGeo}
    material::Union{Nothing,_VRMat}
    camera::Dict{String,Float64}
end

_VRObj(kind::Symbol; geometry=nothing, material=nothing) =
    _VRObj(kind, "", Vec3(0.0, 0.0, 0.0), (0.0, 0.0, 0.0, 1.0), Vec3(1.0, 1.0, 1.0), true, 0.0, _VRObj[],
           geometry, material, Dict{String,Float64}())

mutable struct _VRLoad
    nodemap::Dict{String,_VRNode}
    warnings::Vector{String}
    base_path::String
    missing::Union{Nothing,_MissingTextures}
    images::Dict{String,Array{Float64,3}}
    nodes::Int
    values::Int
    work::Int
    depth::Int
end

function _vr_count_nodes!(L::_VRLoad, n::Int)
    L.nodes += n
    L.nodes <= _VRML_MAX_NODES || _vrml_error("the file makes more than $_VRML_MAX_NODES objects")
    return nothing
end

function _vr_count_values!(L::_VRLoad, n::Real)
    L.values += n <= _VRML_MAX_VALUES ? Int(n) : _VRML_MAX_VALUES + 1
    L.values <= _VRML_MAX_VALUES || _vrml_error("the file's geometry holds more than $_VRML_MAX_VALUES values")
    return nothing
end

function _vr_count_work!(L::_VRLoad, n::Int)
    L.work += n
    L.work <= _VRML_MAX_WORK ||
        _vrml_error("creaseAngle smoothing and Background painting take more than $_VRML_MAX_WORK steps")
    return nothing
end

_vr_warn!(L::_VRLoad, msg::String) = push!(L.warnings, msg)
_vr_unknown_field!(L::_VRLoad, name::String) = _vr_warn!(L, "Unknown field: " * name)

# ----------------------------------------------------- value accessors ---

# fieldValues[ k ] of a field read as a number, a boolean or a node.
function _vr_float(f::_VRField, k::Int=1)
    k <= length(f.values) || _vrml_error("field $(f.name) needs $k value$(k == 1 ? "" : "s")")
    v = f.values[k]
    v isa Float64 || _vrml_error("field $(f.name) holds $(repr(_vr_show(v))) where a number is expected")
    return v
end

function _vr_bool(f::_VRField)
    isempty(f.values) && _vrml_error("field $(f.name) has no value")
    v = f.values[1]
    v isa Bool || _vrml_error("field $(f.name) holds $(repr(_vr_show(v))) where TRUE or FALSE is expected")
    return v
end

_vr_show(v) = v isa _VRNode ? v.name : v isa _VRUse ? "USE " * v.name : v isa _VRHex ? v.image :
              v === nothing ? "NULL" : v

# A field's values as numbers (Float32BufferAttribute and arithmetic on them).
function _vr_numbers(f::_VRField)
    out = Vector{Float64}(undef, length(f.values))
    for (k, v) in enumerate(f.values)
        v isa Float64 || _vrml_error("field $(f.name) holds $(repr(_vr_show(v))) where numbers are expected")
        out[k] = v
    end
    return out
end

function _vr_numbers(values::Vector{Any}, what::String)
    out = Vector{Float64}(undef, length(values))
    for (k, v) in enumerate(values)
        v isa Float64 || _vrml_error("$what holds $(repr(_vr_show(v))) where numbers are expected")
        out[k] = v
    end
    return out
end

# array[ k ] of a JavaScript array (undefined, read as NaN, outside it).
@inline function _vr_at(a::Vector{Float64}, k::Float64)
    (isinteger(k) && 0 <= k < length(a)) || return NaN
    return @inbounds a[Int(k) + 1]
end
@inline _vr_at(a::Vector{Float64}, k::Int) = 0 <= k < length(a) ? (@inbounds a[k + 1]) : NaN

# Color.setRGB( r, g, b, SRGBColorSpace ).
_vr_srgb(r, g, b) = Color3(_threejs_srgb_to_linear(Float64(r)), _threejs_srgb_to_linear(Float64(g)),
                           _threejs_srgb_to_linear(Float64(b)))

function _vr_rgb_field(f::_VRField)
    return _vr_srgb(_vr_float(f, 1), _vr_float(f, 2), _vr_float(f, 3))
end

# Quaternion.setFromAxisAngle( axis, angle ) (Quaternion.js), axis as given.
function _vr_axis_angle(x::Float64, y::Float64, z::Float64, angle::Float64)
    half = angle / 2
    s = sin(half)
    return (x * s, y * s, z * s, cos(half))
end

# Vector3.normalize: divideScalar( length() || 1 ), which multiplies by 1 / s.
function _vr_normalize(x::Float64, y::Float64, z::Float64)
    len = sqrt(x * x + y * y + z * z)
    r = 1 / ((len == 0 || isnan(len)) ? 1.0 : len)
    return (x * r, y * r, z * r)
end

# -------------------------------------------------------- node graph ----

function _vr_build_node_map!(L::_VRLoad, node::_VRNode)
    node.def === nothing || (L.nodemap[node.def] = node)
    for f in node.fields
        f.type === :node || continue
        for v in f.values
            _vr_build_node_map!(L, v::_VRNode)
        end
    end
    return nothing
end

# getNode (VRMLLoader.js:631-647).
function _vr_get_node(L::_VRLoad, v)
    v isa _VRUse && return _vr_resolve_use(L, v.name)
    v isa _VRNode || _vrml_error("a field holds $(repr(_vr_show(v))) where a node is expected")
    v.build === _VR_UNBUILT || return v.build
    v.building && _vrml_error("$(v.def === nothing ? v.name : v.def) contains a USE of itself " *
                              "(three.js recurses until the stack overflows)")
    L.depth < _VRML_MAX_BUILD_DEPTH ||
        _vrml_error("nodes and the nodes their USE statements name are nested more than $_VRML_MAX_BUILD_DEPTH deep")
    v.building = true
    L.depth += 1
    build = _vr_build_node(L, v)
    L.depth -= 1
    v.building = false
    # node.build = buildNode( node ): undefined builds again next time.
    build === nothing || (v.build = build)
    return build
end

# resolveUSE (VRMLLoader.js:2831-2842): objects and materials are cloned.
function _vr_resolve_use(L::_VRLoad, name::String)
    node = get(L.nodemap, name, nothing)
    node === nothing && _vrml_error("USE $name has no DEF")
    build = _vr_get_node(L, node)
    build === nothing && _vrml_error("USE $name names a $(node.name) node, which three.js builds as undefined")
    build isa _VRObj && return _vr_clone(L, build)
    build isa _VRMat && return _vr_copy(build)
    return build
end

# Object3D.clone( true ): geometry and material shared.
function _vr_clone(L::_VRLoad, o::_VRObj)
    _vr_count_nodes!(L, 1)
    c = _VRObj(o.kind, o.name, o.position, o.quaternion, o.scale, o.visible, o.render_order, _VRObj[],
               o.geometry, o.material, copy(o.camera))
    for child in o.children
        push!(c.children, _vr_clone(L, child))
    end
    return c
end

const _VR_IGNORED_NODES = Set(["Billboard", "Inline", "LOD", "Switch", "AudioClip", "DirectionalLight",
    "PointLight", "Script", "Sound", "SpotLight", "CylinderSensor", "PlaneSensor", "ProximitySensor",
    "SphereSensor", "TimeSensor", "TouchSensor", "VisibilitySensor", "Text", "FontStyle", "MovieTexture",
    "ColorInterpolator", "CoordinateInterpolator", "NormalInterpolator", "OrientationInterpolator",
    "PositionInterpolator", "ScalarInterpolator", "Fog", "NavigationInfo", "Viewpoint"])

# buildNode (VRMLLoader.js:651-798).
function _vr_build_node(L::_VRLoad, node::_VRNode)
    n = node.name
    build = if n in ("Anchor", "Group", "Transform", "Collision")
        _vr_build_grouping(L, node)
    elseif n == "Background"
        _vr_build_background(L, node)
    elseif n == "Shape"
        _vr_build_shape(L, node)
    elseif n == "Appearance"
        _vr_build_appearance(L, node)
    elseif n == "Material"
        _vr_build_material(L, node)
    elseif n == "ImageTexture"
        _vr_build_image_texture(L, node)
    elseif n == "PixelTexture"
        _vr_build_pixel_texture(L, node)
    elseif n == "TextureTransform"
        _vr_build_texture_transform(L, node)
    elseif n == "IndexedFaceSet"
        _vr_build_indexed_face_set(L, node)
    elseif n == "IndexedLineSet"
        _vr_build_indexed_line_set(L, node)
    elseif n == "PointSet"
        _vr_build_point_set(L, node)
    elseif n == "Box"
        _vr_build_box(L, node)
    elseif n == "Cone"
        _vr_build_cone(L, node)
    elseif n == "Cylinder"
        _vr_build_cylinder(L, node)
    elseif n == "Sphere"
        _vr_build_sphere(L, node)
    elseif n == "ElevationGrid"
        _vr_build_elevation_grid(L, node)
    elseif n == "Extrusion"
        _vr_build_extrusion(L, node)
    elseif n in ("Color", "Coordinate", "Normal", "TextureCoordinate")
        isempty(node.fields) && _vrml_error("a $n node has no field")
        node.fields[1].values
    elseif n == "WorldInfo"
        _vr_build_world_info(L, node)
    elseif n in ("OrthographicCamera", "PerspectiveCamera")
        _vr_build_camera(L, node)
    else
        n in _VR_IGNORED_NODES || _vrml_error("unknown node $n")
        nothing
    end
    # `build.hasOwnProperty( 'name' )`: objects, materials, geometries, textures.
    if build !== nothing && node.def !== nothing
        if build isa _VRObj || build isa _VRMat
            build.name = node.def
        elseif build isa _VRGeo && build.geometry !== nothing
            build.geometry.name = node.def
        elseif build isa _VRGeo
            # BufferGeometry() of an IndexedFaceSet without coordIndex: named,
            # but it has no vertex data and is drawn as nothing.
        elseif build isa _VRTex
            build.texture.name = node.def
        end
    end
    return build
end

function _vr_children!(L::_VRLoad, owner::_VRObj, values::Vector{Any})
    for v in values
        o = _vr_get_node(L, v)
        o isa _VRObj && push!(owner.children, o)
    end
    return owner
end

# buildGroupingNode (VRMLLoader.js:800-880).
function _vr_build_grouping(L::_VRLoad, node::_VRNode)
    _vr_count_nodes!(L, 1)
    obj = _VRObj(:group)
    for f in node.fields
        if f.name in ("bboxCenter", "bboxSize", "center", "description", "collide", "parameter",
                      "scaleOrientation", "proxy", "url")
        elseif f.name == "children"
            _vr_children!(L, obj, f.values)
        elseif f.name == "rotation"
            ax = _vr_normalize(_vr_float(f, 1), _vr_float(f, 2), _vr_float(f, 3))
            obj.quaternion = _vr_axis_angle(ax..., _vr_float(f, 4))
        elseif f.name == "scale"
            obj.scale = Vec3(_vr_float(f, 1), _vr_float(f, 2), _vr_float(f, 3))
        elseif f.name == "translation"
            obj.position = Vec3(_vr_float(f, 1), _vr_float(f, 2), _vr_float(f, 3))
        else
            _vr_unknown_field!(L, f.name)
        end
    end
    return obj
end

# The geometry of `SphereGeometry( radius, 32, 16, 0, 2π, thetaStart, thetaLength )`.
_vr_background_sphere(theta_start::Float64, theta_length::Float64) =
    SphereGeometry(radius=10000.0, width_segments=32, height_segments=16, phi_start=0.0,
                   phi_length=2π, theta_start=theta_start, theta_length=theta_length)

# paintFaces (VRMLLoader.js:3251-3330): a colour per vertex of the sphere's
# index, interpolated in sRGB along y between the angles' thresholds.
function _vr_paint_faces!(L::_VRLoad, geo::BufferGeometry, theta_start::Float64, theta_length::Float64,
                          angles::Union{Nothing,Vector{Float64}}, colors::Vector{Float64}, top_down::Bool)
    radius = 10000.0
    ncolors = cld(length(colors), 3)              # toColorArray: one per started triple
    ncolors > 1 && angles === nothing && _vrml_error("Background has several colours but no angles")
    ncolors > 1 || _vrml_error("Background ground has a single colour (three.js reads colors[ undefined ])")
    start_angle = top_down ? 0.0 : Float64(π)
    thresholds = Vector{Float64}(undef, ncolors)
    for i in 0:ncolors-1
        angle = i == 0 ? 0.0 : _vr_at(angles, i - 1)
        angle = top_down ? angle : start_angle - angle
        thresholds[i + 1] = cos(angle) * radius   # Vector3.setFromSphericalCoords: y
    end
    color(k) = (_vr_at(colors, 3k), _vr_at(colors, 3k + 1), _vr_at(colors, 3k + 2))
    # SphereGeometry vertex (ix, iy): y = radius * cos( thetaStart + v * thetaLength ), as Float32.
    out = zeros(Float64, 3 * geo.n_vertices)
    painted = falses(geo.n_vertices)
    _vr_count_work!(L, geo.n_vertices * ncolors)
    for idx in geo.indices
        painted[idx] && continue
        painted[idx] = true
        y = Float64(Float32(geo.positions[3idx - 1]))
        a = b = 0
        t = 1.0
        for j in 1:ncolors-1
            a, b = j - 1, j
            ya, yb = thresholds[a + 1], thresholds[b + 1]
            if top_down ? (y <= ya && y > yb) : (y >= ya && y < yb)
                t = abs(ya - y) / abs(ya - yb)
                break
            end
        end
        ca, cb = color(a), color(b)
        # Color.lerp, then ColorManagement.colorSpaceToWorking( color, SRGB )
        rgb = ntuple(k -> _threejs_srgb_to_linear(ca[k] + (cb[k] - ca[k]) * t), 3)
        for k in 1:3
            out[3(idx - 1) + k] = Float64(Float32(rgb[k]))
        end
    end
    all(isfinite, out) || _vrml_error("Background colours or angles are missing or not finite")
    geo.attributes[:color] = BufferAttribute(out, 3)
    return geo
end

# buildBackgroundNode (VRMLLoader.js:882-996).
function _vr_build_background(L::_VRLoad, node::_VRNode)
    _vr_count_nodes!(L, 1)
    group = _VRObj(:group)
    ground_angle = ground_color = sky_angle = sky_color = nothing
    for f in node.fields
        if f.name == "groundAngle"
            ground_angle = _vr_numbers(f)
        elseif f.name == "groundColor"
            ground_color = _vr_numbers(f)
        elseif f.name in ("backUrl", "bottomUrl", "frontUrl", "leftUrl", "rightUrl", "topUrl")
        elseif f.name == "skyAngle"
            sky_angle = _vr_numbers(f)
        elseif f.name == "skyColor"
            sky_color = _vr_numbers(f)
        else
            _vr_unknown_field!(L, f.name)
        end
    end
    if sky_color !== nothing
        _vr_count_nodes!(L, 1)
        geo = _vr_background_sphere(0.0, Float64(π))
        mat = _VRMat(:basic)
        mat.fog = false
        mat.side = :back
        mat.depth_write = false
        mat.depth_test = false
        if length(sky_color) > 3
            _vr_paint_faces!(L, geo, 0.0, Float64(π), sky_angle, sky_color, true)
            mat.vertex_colors = true
        else
            mat.color = _vr_srgb(_vr_at(sky_color, 0), _vr_at(sky_color, 1), _vr_at(sky_color, 2))
        end
        push!(group.children, _VRObj(:mesh; geometry=_VRGeo(geo, :none, nothing), material=mat))
    end
    if ground_color !== nothing && !isempty(ground_color)
        _vr_count_nodes!(L, 1)
        geo = _vr_background_sphere(0.5π, 1.5π)
        mat = _VRMat(:basic)
        mat.fog = false
        mat.side = :back
        mat.vertex_colors = true
        mat.depth_write = false
        mat.depth_test = false
        _vr_paint_faces!(L, geo, 0.5π, 1.5π, ground_angle, ground_color, false)
        ground = _VRObj(:mesh; geometry=_VRGeo(geo, :none, nothing), material=mat)
        # three.js draws the ground over the sky because its material was made
        # later (painterSortStable compares material.id before z,
        # WebGLRenderLists.js:1-29); Diff3D materials have no id, and the
        # ground's bounding-sphere centre is nearer, so a render order keeps
        # three.js's order.
        ground.render_order = 1.0
        push!(group.children, ground)
    end
    group.render_order = -Inf
    return group
end

# buildShapeNode (VRMLLoader.js:998-1140).
function _vr_build_shape(L::_VRLoad, node::_VRNode)
    _vr_count_nodes!(L, 1)
    material = _VRMat(:basic; name="__DEFAULT", color=Color3(0.0, 0.0, 0.0))
    geometry = nothing
    for f in node.fields
        if f.name == "appearance"
            v = isempty(f.values) ? :undefined : f.values[1]
            if v !== nothing
                m = _vr_get_node(L, v === :undefined ? nothing : v)
                m isa _VRMat || _vrml_error("Shape appearance is a $(_vr_kind(m)), not an Appearance")
                material = m
            end
        elseif f.name == "geometry"
            v = isempty(f.values) ? :undefined : f.values[1]
            if v !== nothing
                g = _vr_get_node(L, v === :undefined ? nothing : v)
                g isa _VRGeo || _vrml_error("Shape geometry is a $(_vr_kind(g)), not a geometry node")
                geometry = g
            end
        else
            _vr_unknown_field!(L, f.name)
        end
    end
    if geometry !== nothing && geometry.geometry !== nothing
        geo = geometry.geometry
        colored = haskey(geo.attributes, :color)
        if geometry.type === :points
            pm = _VRMat(:points; name="__DEFAULT", opacity=material.opacity, transparent=material.transparent)
            colored ? (pm.vertex_colors = true) : material.kind === :phong && (pm.color = material.emissive)
            return _VRObj(:points; geometry=geometry, material=pm)
        elseif geometry.type === :line
            lm = _VRMat(:line; name="__DEFAULT", opacity=material.opacity, transparent=material.transparent)
            colored ? (lm.vertex_colors = true) : material.kind === :phong && (lm.color = material.emissive)
            return _VRObj(:lines; geometry=geometry, material=lm)
        end
        geometry.solid === nothing || (material.side = geometry.solid ? :front : :double)
        colored && (material.vertex_colors = true)
        return _VRObj(:mesh; geometry=geometry, material=material)
    end
    obj = _VRObj(:object)
    obj.visible = false
    return obj
end

_vr_kind(x) = x === nothing ? "undefined" : x isa _VRObj ? "object" : x isa _VRMat ? "material" :
              x isa _VRGeo ? "geometry" : x isa _VRTex ? "texture" : x isa _VRMaterialData ? "Material" :
              x isa _VRTextureTransform ? "TextureTransform" : "value list"

# buildAppearanceNode (VRMLLoader.js:1142-1263).
function _vr_build_appearance(L::_VRLoad, node::_VRNode)
    material = _VRMat(:phong)
    transform = nothing
    for f in node.fields
        v = isempty(f.values) ? :undefined : f.values[1]
        if f.name == "material"
            if v !== nothing
                data = _vr_get_node(L, v === :undefined ? nothing : v)
                data isa _VRMaterialData ||
                    _vrml_error("Appearance material is a $(_vr_kind(data)), not a Material")
                data.diffuse === nothing || (material.color = data.diffuse)
                data.emissive === nothing || (material.emissive = data.emissive)
                _vr_truthy(data.shininess) && (material.shininess = data.shininess)
                data.specular === nothing || (material.specular = data.specular)
                _vr_truthy(data.transparency) && (material.opacity = 1 - data.transparency)
                data.transparency isa Float64 && data.transparency > 0 && (material.transparent = true)
            else
                material = _VRMat(:basic; name="__DEFAULT", color=Color3(0.0, 0.0, 0.0))
            end
        elseif f.name == "texture"
            v === :undefined && _vrml_error("Appearance texture has no value")
            # A USE has no `name`: three.js takes it for a MovieTexture and ignores it.
            if v isa _VRNode && (v.name == "ImageTexture" || v.name == "PixelTexture")
                material.map = _vr_get_node(L, v)
            end
        elseif f.name == "textureTransform"
            if v !== nothing
                t = _vr_get_node(L, v === :undefined ? nothing : v)
                transform = t
            end
        else
            _vr_unknown_field!(L, f.name)
        end
    end
    tex = material.map
    if tex !== nothing
        tex isa _VRTex || _vrml_error("Appearance texture is not a texture")
        # respect VRML lighting model
        if tex.type == 2                       # INTENSITY_ALPHA
            material.opacity = 1.0
        elseif tex.type == 3                   # RGB
            material.color = Color3(1.0, 1.0, 1.0)
        elseif tex.type == 4                   # RGBA
            material.color = Color3(1.0, 1.0, 1.0)
            material.opacity = 1.0
        end
        tex.type = 0
        if transform !== nothing
            transform isa _VRTextureTransform ||
                _vrml_error("Appearance textureTransform is a $(_vr_kind(transform)), not a TextureTransform")
            transform.rotation === nothing &&
                _vrml_error("TextureTransform without rotation: three.js sets the texture's rotation " *
                            "to a Vector2, which makes its uv transform NaN")
            t = tex.texture
            t.center = Vec2(transform.center...)
            t.rotation = transform.rotation
            t.repeat = Vec2(transform.scale...)
            t.offset = Vec2(transform.translation...)
            texture_update_matrix!(t)
        end
    end
    return material
end

_vr_truthy(x) = x isa Float64 ? !(x == 0 || isnan(x)) : x isa Bool ? x : x isa String ? !isempty(x) :
                x !== nothing

# buildMaterialNode (VRMLLoader.js:1265-1313).
function _vr_build_material(L::_VRLoad, node::_VRNode)
    data = _VRMaterialData(nothing, nothing, nothing, nothing, nothing)
    for f in node.fields
        if f.name == "ambientIntensity"
        elseif f.name == "diffuseColor"
            data.diffuse = _vr_rgb_field(f)
        elseif f.name == "emissiveColor"
            data.emissive = _vr_rgb_field(f)
        elseif f.name == "shininess"
            data.shininess = _vr_float(f)
        elseif f.name == "specularColor"
            data.specular = _vr_rgb_field(f)
        elseif f.name == "transparency"
            data.transparency = _vr_float(f)
        else
            _vr_unknown_field!(L, f.name)
        end
    end
    return data
end

# parseInt( '0x' + hex.substring( a, b ) ), stored in a Uint8Array.
function _vr_hex_byte(hex::String, a::Int, b::Int)
    n = ncodeunits(hex)
    a >= n && return 0x00                        # parseInt( '0x' ) is NaN
    digits = hex[a+1:min(b, n)]
    v = parse(UInt64, digits; base=16)           # at most two hex digits
    return UInt8(v & 0xff)
end

# parseHexColor (VRMLLoader.js:1315-1359).
function _vr_parse_hex_color(v, type::Int)
    if type == 1
        # parseInt( hex ): a hex literal, or a number in its decimal form
        # (a Number, rounded from the hex digits, then ToUint8)
        x = v isa _VRHex ? BigInt(Float64(parse(BigInt, v.image[3:end]; base=16))) :
            v isa Float64 ? _vr_parse_int_number(v) : _vrml_error("PixelTexture pixel $(repr(_vr_show(v)))")
        b = x === nothing ? 0x00 : UInt8(mod(x, 256))
        return (b, b, b, 0x01)
    end
    v isa _VRHex || _vrml_error("PixelTexture pixel $(repr(_vr_show(v))) is not a hexadecimal number " *
                                "(three.js calls substring on it)")
    hex = v.image
    if type == 2
        i = _vr_hex_byte(hex, 2, 4)
        return (i, i, i, _vr_hex_byte(hex, 4, 6))
    elseif type == 3
        return (_vr_hex_byte(hex, 2, 4), _vr_hex_byte(hex, 4, 6), _vr_hex_byte(hex, 6, 8), 0x01)
    else
        return (_vr_hex_byte(hex, 2, 4), _vr_hex_byte(hex, 4, 6), _vr_hex_byte(hex, 6, 8),
                _vr_hex_byte(hex, 8, 10))
    end
end

# parseInt( number ): the integer part of its decimal string, or NaN.
function _vr_parse_int_number(x::Float64)
    isfinite(x) || return nothing
    abs(x) < 1e21 || _vrml_error("PixelTexture pixel $x is written in exponent form by JavaScript")
    if abs(x) < 1e-6 && x != 0
        # String( 1e-7 ) is "1e-7": parseInt reads 1
        return BigInt(sign(x) * parse(Int, string(abs(x))[1:1]))
    end
    return BigInt(trunc(x))
end

# buildPixelTextureNode (VRMLLoader.js:1391-1462).
function _vr_build_pixel_texture(L::_VRLoad, node::_VRNode)
    texture = nothing
    wrap_s = wrap_t = :repeat
    for f in node.fields
        if f.name == "image"
            w = _vr_float(f, 1)
            h = _vr_float(f, 2)
            (isinteger(w) && isinteger(h) && w >= 1 && h >= 1) ||
                _vrml_error("PixelTexture image is $(w)x$(h); width and height must be positive integers")
            w * h <= _VRML_MAX_PIXELS || _vrml_error("PixelTexture image has more than $_VRML_MAX_PIXELS pixels")
            W, H = Int(w), Int(h)
            ncomp = _vr_float(f, 3)
            type = ncomp in (1.0, 2.0, 3.0, 4.0) ? Int(ncomp) : 0
            bytes = zeros(UInt8, 4 * W * H)
            for j in 4:length(f.values)
                k = j - 4
                px = type == 0 ? (0x00, 0x00, 0x00, 0x00) : _vr_parse_hex_color(f.values[j], type)
                k < W * H || continue              # writes past a Uint8Array are dropped
                for c in 1:4
                    bytes[4k + c] = px[c]
                end
            end
            # DataTexture rows run from the bottom (v = 0); Diff3D's first row is the top.
            data = Array{Float64,3}(undef, H, W, 4)
            for y in 0:H-1, x in 0:W-1, c in 1:4
                data[H - y, x + 1, c] = bytes[4(y * W + x) + c] / 255
            end
            texture = _VRTex(Texture(data; filter=:nearest, min_filter=:nearest, mag_filter=:nearest,
                                     colorspace=:srgb), type)
        elseif f.name == "repeatS"
            _vr_bool(f) === false && (wrap_s = :clamp)
        elseif f.name == "repeatT"
            _vr_bool(f) === false && (wrap_t = :clamp)
        else
            _vr_unknown_field!(L, f.name)
        end
    end
    if texture !== nothing
        texture.texture.wrap_s = wrap_s
        texture.texture.wrap_t = wrap_t
    end
    return texture
end

# buildImageTextureNode (VRMLLoader.js:1464-1511): TextureLoader reads
# `base_path * url`.
function _vr_build_image_texture(L::_VRLoad, node::_VRNode)
    texture = nothing
    wrap_s = wrap_t = :repeat
    for f in node.fields
        if f.name == "url"
            url = isempty(f.values) ? nothing : f.values[1]
            if _vr_truthy(url)
                url isa String || _vrml_error("ImageTexture url $(repr(_vr_show(url))) is not a string")
                texture = _vr_load_image(L, url)
            end
        elseif f.name == "repeatS"
            _vr_bool(f) === false && (wrap_s = :clamp)
        elseif f.name == "repeatT"
            _vr_bool(f) === false && (wrap_t = :clamp)
        else
            _vr_unknown_field!(L, f.name)
        end
    end
    if texture !== nothing
        texture.texture.wrap_s = wrap_s
        texture.texture.wrap_t = wrap_t
    end
    return texture
end

function _vr_load_image(L::_VRLoad, url::String)
    startswith(url, "data:") && _vrml_error("ImageTexture url is a data: URI, which Diff3D does not read")
    path = L.base_path * url
    data = get(L.images, path, nothing)
    if data === nothing
        if !isfile(path)
            if L.missing !== nothing
                _record_missing_texture!(L.missing, :map, url, path)
                return nothing
            end
            _vrml_error("ImageTexture \"$url\" was not found at $path")
        end
        bytes = read(path)
        (_is_png_bytes(bytes) || _is_jpeg_bytes(bytes)) ||
            _vrml_error("ImageTexture \"$url\" is not a PNG or JPEG image")
        data = _fmt_rethrow_as_argument(() -> _decode_image_bytes(bytes, path), "VRML: ImageTexture \"$url\"")
        L.images[path] = data
    end
    tex = Texture(data; filter=:bilinear, min_filter=:linear_mipmap_linear, mag_filter=:linear,
                  colorspace=:srgb)
    generate_mipmaps!(tex)
    return _VRTex(tex, 0)
end

# buildTextureTransformNode (VRMLLoader.js:1513-1558).
function _vr_build_texture_transform(L::_VRLoad, node::_VRNode)
    t = _VRTextureTransform((0.0, 0.0), nothing, (0.0, 0.0), (0.0, 0.0))
    for f in node.fields
        if f.name == "center"
            t.center = (_vr_float(f, 1), _vr_float(f, 2))
        elseif f.name == "rotation"
            t.rotation = _vr_float(f, 1)
        elseif f.name == "scale"
            t.scale = (_vr_float(f, 1), _vr_float(f, 2))
        elseif f.name == "translation"
            t.translation = (_vr_float(f, 1), _vr_float(f, 2))
        else
            _vr_unknown_field!(L, f.name)
        end
    end
    return t
end

# buildWorldInfoNode (VRMLLoader.js:1566-1598).
function _vr_build_world_info(L::_VRLoad, node::_VRNode)
    info = Dict{String,Any}()
    for f in node.fields
        if f.name == "title"
            info["title"] = isempty(f.values) ? nothing : f.values[1]
        elseif f.name == "info"
            info["info"] = copy(f.values)
        else
            _vr_unknown_field!(L, f.name)
        end
    end
    return info
end

# buildCamera (VRMLLoader.js:1600-1666), with `window` undefined (aspect 1)
# as under Node.
function _vr_build_camera(L::_VRLoad, node::_VRNode)
    _vr_count_nodes!(L, 1)
    persp = node.name == "PerspectiveCamera"
    cam = _VRObj(persp ? :perspective : :orthographic)
    cam.camera = persp ? Dict("fov" => 50.0, "aspect" => 1.0, "near" => 0.1, "far" => 2000.0) :
                 Dict("left" => -1.0, "right" => 1.0, "top" => 1.0, "bottom" => -1.0, "near" => 0.1,
                      "far" => 2000.0)
    for f in node.fields
        if f.name == "position"
            # three.js sets ( x, y, x )
            cam.position = Vec3(_vr_float(f, 1), _vr_float(f, 2), _vr_float(f, 1))
        elseif f.name == "orientation"
            ax = _vr_normalize(_vr_float(f, 1), _vr_float(f, 2), _vr_float(f, 3))
            cam.quaternion = _vr_axis_angle(ax..., _vr_float(f, 4))
        elseif f.name == "focalDistance"
            cam.camera["focalDistance"] = _vr_float(f, 1)
        elseif f.name == "heightAngle"
            cam.camera["fov"] = rad2deg(_vr_float(f, 1))
            cam.camera["aspect"] = 1.0
        elseif f.name == "height"
            half = _vr_float(f, 1) / 2
            cam.camera["left"] = -half
            cam.camera["right"] = half
            cam.camera["top"] = half
            cam.camera["bottom"] = -half
        else
            _vr_unknown_field!(L, f.name)
        end
    end
    return cam
end

# A Coordinate/Color/Normal/TextureCoordinate field of a geometry node.
function _vr_data_field(L::_VRLoad, f::_VRField, what::String)
    v = isempty(f.values) ? :undefined : f.values[1]
    v === nothing && return nothing
    data = _vr_get_node(L, v === :undefined ? nothing : v)
    data isa Vector{Any} || _vrml_error("$what is a $(_vr_kind(data)), not a list of values")
    return _vr_numbers(data, what)
end

_vr_index_field(f::_VRField) = _vr_numbers(f)

# triangulateFaceIndex (VRMLLoader.js:2856-2886).
function _vr_triangulate_face_index(index::Vector{Float64}, ccw::Bool)
    out = Float64[]
    sizehint!(out, 3 * length(index))
    l = length(index)
    start = 0
    i = 0
    while i < l
        push!(out, _vr_at(index, start), _vr_at(index, i + (ccw ? 1 : 2)), _vr_at(index, i + (ccw ? 2 : 1)))
        if _vr_at(index, i + 3) == -1 || i + 3 >= l
            i += 3
            start = i + 1
        end
        i += 1
    end
    return out
end

# triangulateFaceData (VRMLLoader.js:2888-2917).
function _vr_triangulate_face_data(data::Vector{Float64}, index::Vector{Float64})
    out = Float64[]
    l = length(index)
    start = 0
    i = 0
    while i < l
        stride = start * 3
        push!(out, _vr_at(data, stride), _vr_at(data, stride + 1), _vr_at(data, stride + 2))
        if _vr_at(index, i + 3) == -1 || i + 3 >= l
            i += 3
            start += 1
        end
        i += 1
    end
    return out
end

# flattenData (VRMLLoader.js:2919-2939).
function _vr_flatten_data(data::Vector{Float64}, index::Vector{Float64})
    out = Float64[]
    for i1 in index
        stride = i1 * 3
        push!(out, _vr_at(data, stride), _vr_at(data, stride + 1), _vr_at(data, stride + 2))
    end
    return out
end

# expandLineIndex (VRMLLoader.js:2941-2964).
function _vr_expand_line_index(index::Vector{Float64})
    out = Float64[]
    l = length(index)
    i = 0
    while i < l
        push!(out, _vr_at(index, i), _vr_at(index, i + 1))
        if _vr_at(index, i + 2) == -1 || i + 2 >= l
            i += 2
        end
        i += 1
    end
    return out
end

# expandLineData (VRMLLoader.js:2966-3003).
function _vr_expand_line_data(data::Vector{Float64}, index::Vector{Float64})
    out = Float64[]
    l = length(index)
    start = 0
    i = 0
    while i < l
        stride = start * 3
        push!(out, _vr_at(data, stride), _vr_at(data, stride + 1), _vr_at(data, stride + 2))
        if _vr_at(index, i + 2) == -1 || i + 2 >= l
            i += 2
            start += 1
        end
        i += 1
    end
    return out
end

_vr_f32(x::Float64) = Float64(Float32(x))

# computeAttributeFromIndexedData (VRMLLoader.js:3005-3043).
function _vr_attribute_from_indexed_data(coord_index::Vector{Float64}, index::Vector{Float64},
                                         data::Vector{Float64}, item::Int)
    out = Float64[]
    l = length(coord_index)
    for i in 0:3:l-1
        for k in 0:2
            base = _vr_at(index, i + k) * item
            for c in 0:item-1
                push!(out, _vr_f32(_vr_at(data, base + c)))
            end
        end
    end
    return out
end

# computeAttributeFromFaceData (VRMLLoader.js:3045-3061).
function _vr_attribute_from_face_data(index::Vector{Float64}, face::Vector{Float64})
    out = Float64[]
    j = 0
    for _ in 0:3:length(index)-1
        x, y, z = _vr_f32(_vr_at(face, 3j)), _vr_f32(_vr_at(face, 3j + 1)), _vr_f32(_vr_at(face, 3j + 2))
        push!(out, x, y, z, x, y, z, x, y, z)
        j += 1
    end
    return out
end

# computeAttributeFromLineData (VRMLLoader.js:3063-3078).
function _vr_attribute_from_line_data(index::Vector{Float64}, line::Vector{Float64})
    out = Float64[]
    j = 0
    for _ in 0:2:length(index)-1
        x, y, z = _vr_f32(_vr_at(line, 3j)), _vr_f32(_vr_at(line, 3j + 1)), _vr_f32(_vr_at(line, 3j + 2))
        push!(out, x, y, z, x, y, z)
        j += 1
    end
    return out
end

# toNonIndexedAttribute (VRMLLoader.js:3080-3106) of `new Float32BufferAttribute( data, item )`.
function _vr_non_indexed(indices::Vector{Float64}, data::Vector{Float64}, item::Int)
    out = Vector{Float64}(undef, item * length(indices))
    n = 0
    for x in indices
        base = x * item
        for c in 0:item-1
            n += 1
            out[n] = _vr_f32(_vr_at(data, base + c))
        end
    end
    return out
end

# computeNormalAttribute and weightedNormal (VRMLLoader.js:3108-3197).
function _vr_compute_normals(L::_VRLoad, index::Vector{Float64}, coord::Vector{Float64}, crease::Float64)
    nf = cld(length(index), 3)
    fnormal = Vector{NTuple{3,Float64}}(undef, nf)
    corners = Vector{NTuple{3,Float64}}(undef, nf)
    lists = Dict{Float64,Vector{Int}}()     # vertexNormals, keyed as JavaScript keys numbers
    key(x) = x + 0.0                         # String( -0 ) is "0"
    vec(a) = (_vr_at(coord, a * 3), _vr_at(coord, a * 3 + 1), _vr_at(coord, a * 3 + 2))
    for f in 1:nf
        i = 3(f - 1)
        a, b, c = _vr_at(index, i), _vr_at(index, i + 1), _vr_at(index, i + 2)
        vA, vB, vC = vec(a), vec(b), vec(c)
        cb = vC .- vB
        ab = vA .- vB
        cr = (cb[2] * ab[3] - cb[3] * ab[2], cb[3] * ab[1] - cb[1] * ab[3], cb[1] * ab[2] - cb[2] * ab[1])
        fnormal[f] = _vr_normalize(cr...)
        corners[f] = (a, b, c)
        for v in (a, b, c)
            push!(get!(() -> Int[], lists, key(v)), f)
        end
    end
    out = Vector{Float64}(undef, 9nf)
    for f in 1:nf
        for (k, v) in enumerate(corners[f])
            n = (0.0, 0.0, 0.0)
            if crease == 0
                n = fnormal[f]
            else
                list = lists[key(v)]
                _vr_count_work!(L, length(list))
                vx, vy, vz = fnormal[f]
                for g in list
                    m = fnormal[g]
                    # Vector3.angleTo
                    den = sqrt((m[1]^2 + m[2]^2 + m[3]^2) * (vx^2 + vy^2 + vz^2))
                    angle = den == 0 ? π / 2 :
                            acos(clamp((m[1] * vx + m[2] * vy + m[3] * vz) / den, -1.0, 1.0))
                    angle < crease && (n = n .+ m)
                end
            end
            n = _vr_normalize(n...)
            for c in 1:3
                out[9(f - 1) + 3(k - 1) + c] = _vr_f32(n[c])
            end
        end
    end
    return out
end

# convertColorsToLinearSRGB (VRMLLoader.js:3213-3229), in place.
function _vr_colors_to_linear!(colors::Vector{Float64})
    for i in eachindex(colors)
        colors[i] = _vr_f32(_threejs_srgb_to_linear(colors[i]))
    end
    return colors
end

# The Diff3D geometry of non-indexed attributes. Attribute values past the
# vertices three.js draws are left out; NaN or infinite drawn values raise.
function _vr_geometry(L::_VRLoad, what::String, positions::Vector{Float64}; normals=nothing, uvs=nothing,
                      colors=nothing, triangles::Bool=true)
    n = length(positions) ÷ 3
    resize!(positions, 3n)
    function fit(a, item, label)
        a === nothing && return Float64[]
        length(a) >= item * n || _vrml_error("$what has fewer $label than vertices")
        b = a[1:item*n]
        all(isfinite, b) || _vrml_error("$what has $label that are NaN or infinite (three.js reads " *
                                        "undefined values from the file's lists)")
        return b
    end
    all(isfinite, positions) || _vrml_error("$what has vertices that are NaN or infinite (three.js reads " *
                                            "undefined values from the file's lists)")
    nrm = fit(normals, 3, "normals")
    uv = fit(uvs, 2, "texture coordinates")
    col = colors === nothing ? nothing : fit(colors, 3, "colours")
    geo = triangles ? BufferGeometry(positions, nrm, uv, collect(1:n), n, n ÷ 3) :
          BufferGeometry(positions, nrm, uv, Int[], n, 0)
    col === nothing || (geo.attributes[:color] = BufferAttribute(col, 3))
    return geo
end

# buildIndexedFaceSetNode (VRMLLoader.js:1668-1928).
function _vr_build_indexed_face_set(L::_VRLoad, node::_VRNode)
    color = coord = normal = texcoord = nothing
    ccw = solid = true
    crease = 0.0
    color_index = coord_index = normal_index = texcoord_index = nothing
    color_per_vertex = normal_per_vertex = true
    for f in node.fields
        n = f.name
        if n == "color"
            color = _vr_data_field(L, f, "IndexedFaceSet color")
        elseif n == "coord"
            coord = _vr_data_field(L, f, "IndexedFaceSet coord")
        elseif n == "normal"
            normal = _vr_data_field(L, f, "IndexedFaceSet normal")
        elseif n == "texCoord"
            texcoord = _vr_data_field(L, f, "IndexedFaceSet texCoord")
        elseif n == "ccw"
            ccw = _vr_bool(f)
        elseif n == "colorIndex"
            color_index = _vr_index_field(f)
        elseif n == "colorPerVertex"
            color_per_vertex = _vr_bool(f)
        elseif n == "convex"
        elseif n == "coordIndex"
            coord_index = _vr_index_field(f)
        elseif n == "creaseAngle"
            crease = _vr_float(f)
        elseif n == "normalIndex"
            normal_index = _vr_index_field(f)
        elseif n == "normalPerVertex"
            normal_per_vertex = _vr_bool(f)
        elseif n == "solid"
            solid = _vr_bool(f)
        elseif n == "texCoordIndex"
            texcoord_index = _vr_index_field(f)
        else
            _vr_unknown_field!(L, n)
        end
    end
    if coord_index === nothing
        _vr_warn!(L, "Missing coordIndex.")
        return _VRGeo(nothing, :none, nothing)
    end
    coord === nothing && (coord = Float64[])
    tri = _vr_triangulate_face_index(coord_index, ccw)
    _vr_count_values!(L, 11 * length(tri))
    colors = nothing
    if color !== nothing
        if color_per_vertex
            colors = if color_index !== nothing && !isempty(color_index)
                _vr_attribute_from_indexed_data(tri, _vr_triangulate_face_index(color_index, ccw), color, 3)
            else
                _vr_non_indexed(tri, color, 3)
            end
        else
            face = color_index !== nothing && !isempty(color_index) ?
                   _vr_triangulate_face_data(_vr_flatten_data(color, color_index), coord_index) :
                   _vr_triangulate_face_data(color, coord_index)
            colors = _vr_attribute_from_face_data(tri, face)
        end
        _vr_colors_to_linear!(colors)
    end
    normals = if normal !== nothing
        if normal_per_vertex
            if normal_index !== nothing && !isempty(normal_index)
                _vr_attribute_from_indexed_data(tri, _vr_triangulate_face_index(normal_index, ccw), normal, 3)
            else
                _vr_non_indexed(tri, normal, 3)
            end
        else
            face = normal_index !== nothing && !isempty(normal_index) ?
                   _vr_triangulate_face_data(_vr_flatten_data(normal, normal_index), coord_index) :
                   _vr_triangulate_face_data(normal, coord_index)
            _vr_attribute_from_face_data(tri, face)
        end
    else
        _vr_compute_normals(L, tri, coord, crease)
    end
    uvs = nothing
    if texcoord !== nothing
        uvs = if texcoord_index !== nothing && !isempty(texcoord_index)
            _vr_attribute_from_indexed_data(tri, _vr_triangulate_face_index(texcoord_index, ccw), texcoord, 2)
        else
            _vr_non_indexed(tri, texcoord, 2)
        end
    end
    geo = _vr_geometry(L, "IndexedFaceSet", _vr_non_indexed(tri, coord, 3); normals=normals, uvs=uvs,
                       colors=colors)
    return _VRGeo(geo, :mesh, solid)
end

# buildIndexedLineSetNode (VRMLLoader.js:1930-2052).
function _vr_build_indexed_line_set(L::_VRLoad, node::_VRNode)
    color = coord = nothing
    color_index = coord_index = nothing
    color_per_vertex = true
    for f in node.fields
        n = f.name
        if n == "color"
            color = _vr_data_field(L, f, "IndexedLineSet color")
        elseif n == "coord"
            coord = _vr_data_field(L, f, "IndexedLineSet coord")
        elseif n == "colorIndex"
            color_index = _vr_index_field(f)
        elseif n == "colorPerVertex"
            color_per_vertex = _vr_bool(f)
        elseif n == "coordIndex"
            coord_index = _vr_index_field(f)
        else
            _vr_unknown_field!(L, n)
        end
    end
    coord_index === nothing && _vrml_error("IndexedLineSet has no coordIndex (three.js reads its length)")
    coord === nothing && (coord = Float64[])
    lines = _vr_expand_line_index(coord_index)
    _vr_count_values!(L, 6 * length(lines))
    colors = nothing
    if color !== nothing
        color_index === nothing && _vrml_error("IndexedLineSet has colours but no colorIndex " *
                                               "(three.js reads its length)")
        colors = if color_per_vertex
            isempty(color_index) ? _vr_non_indexed(lines, color, 3) :
            _vr_attribute_from_indexed_data(lines, _vr_expand_line_index(color_index), color, 3)
        else
            data = isempty(color_index) ? color : _vr_flatten_data(color, color_index)
            _vr_attribute_from_line_data(lines, _vr_expand_line_data(data, coord_index))
        end
        _vr_colors_to_linear!(colors)
    end
    geo = _vr_geometry(L, "IndexedLineSet", _vr_non_indexed(lines, coord, 3); colors=colors, triangles=false)
    return _VRGeo(geo, :line, nothing)
end

# buildPointSetNode (VRMLLoader.js:2054-2116).
function _vr_build_point_set(L::_VRLoad, node::_VRNode)
    color = coord = nothing
    for f in node.fields
        if f.name == "color"
            color = _vr_data_field(L, f, "PointSet color")
        elseif f.name == "coord"
            coord = _vr_data_field(L, f, "PointSet coord")
        else
            _vr_unknown_field!(L, f.name)
        end
    end
    coord === nothing && (coord = Float64[])
    positions = _vr_f32.(coord)
    colors = color === nothing ? nothing : _vr_colors_to_linear!(_vr_f32.(color))
    if colors !== nothing
        # a Float32BufferAttribute( color, 3 ) holds whole triples only
        resize!(colors, 3 * (length(colors) ÷ 3))
    end
    geo = _vr_geometry(L, "PointSet", positions; colors=colors, triangles=false)
    return _VRGeo(geo, :points, nothing)
end

# buildBoxNode, buildConeNode, buildCylinderNode, buildSphereNode
# (VRMLLoader.js:2118-2274): the three.js geometries.
function _vr_build_box(L::_VRLoad, node::_VRNode)
    size = (2.0, 2.0, 2.0)
    for f in node.fields
        if f.name == "size"
            size = (_vr_float(f, 1), _vr_float(f, 2), _vr_float(f, 3))
        else
            _vr_unknown_field!(L, f.name)
        end
    end
    return _VRGeo(BoxGeometry(width=size[1], height=size[2], depth=size[3]), :none, nothing)
end

function _vr_build_cone(L::_VRLoad, node::_VRNode)
    radius, height, open = 1.0, 2.0, false
    for f in node.fields
        if f.name == "bottom"
            open = !_vr_bool(f)
        elseif f.name == "bottomRadius"
            radius = _vr_float(f)
        elseif f.name == "height"
            height = _vr_float(f)
        elseif f.name == "side"
        else
            _vr_unknown_field!(L, f.name)
        end
    end
    return _VRGeo(ConeGeometry(radius=radius, height=height, radial_segments=16, height_segments=1,
                               open_ended=open), :none, nothing)
end

function _vr_build_cylinder(L::_VRLoad, node::_VRNode)
    radius, height = 1.0, 2.0
    for f in node.fields
        if f.name in ("bottom", "side", "top")
        elseif f.name == "radius"
            radius = _vr_float(f)
        elseif f.name == "height"
            height = _vr_float(f)
        else
            _vr_unknown_field!(L, f.name)
        end
    end
    return _VRGeo(CylinderGeometry(radius_top=radius, radius_bottom=radius, height=height, radial_segments=16,
                                   height_segments=1), :none, nothing)
end

function _vr_build_sphere(L::_VRLoad, node::_VRNode)
    radius = 1.0
    for f in node.fields
        if f.name == "radius"
            radius = _vr_float(f)
        else
            _vr_unknown_field!(L, f.name)
        end
    end
    return _VRGeo(SphereGeometry(radius=radius, width_segments=16, height_segments=16), :none, nothing)
end

function _vr_dimension(f::_VRField)
    x = _vr_float(f)
    (isinteger(x) && 0 <= x <= _VRML_MAX_VALUES) ||
        _vrml_error("ElevationGrid $(f.name) is $x; it must be a whole number of at most $_VRML_MAX_VALUES")
    return Int(x)
end

# buildElevationGridNode (VRMLLoader.js:2276-2583), x and z as three.js
# swaps them.
function _vr_build_elevation_grid(L::_VRLoad, node::_VRNode)
    color = normal = texcoord = nothing
    height = Float64[]
    color_per_vertex = normal_per_vertex = solid = ccw = true
    crease = 0.0
    xdim = zdim = 2
    xspacing = zspacing = 1.0
    for f in node.fields
        n = f.name
        if n == "color"
            color = _vr_data_field(L, f, "ElevationGrid color")
        elseif n == "normal"
            normal = _vr_data_field(L, f, "ElevationGrid normal")
        elseif n == "texCoord"
            texcoord = _vr_data_field(L, f, "ElevationGrid texCoord")
        elseif n == "height"
            height = _vr_numbers(f)
        elseif n == "ccw"
            ccw = _vr_bool(f)
        elseif n == "colorPerVertex"
            color_per_vertex = _vr_bool(f)
        elseif n == "creaseAngle"
            crease = _vr_float(f)
        elseif n == "normalPerVertex"
            normal_per_vertex = _vr_bool(f)
        elseif n == "solid"
            solid = _vr_bool(f)
        elseif n == "xDimension"
            xdim = _vr_dimension(f)
        elseif n == "xSpacing"
            xspacing = _vr_float(f)
        elseif n == "zDimension"
            zdim = _vr_dimension(f)
        elseif n == "zSpacing"
            zspacing = _vr_float(f)
        else
            _vr_unknown_field!(L, n)
        end
    end
    quads = max(xdim - 1, 0) * max(zdim - 1, 0)
    _vr_count_values!(L, 11.0 * xdim * zdim + 66.0 * quads)
    vertices = Float64[]
    normals = Float64[]
    colors = Float64[]
    uvs = Float64[]
    for i in 0:zdim-1, j in 0:xdim-1
        index = i * xdim + j
        push!(vertices, xspacing * i, _vr_at(height, index), zspacing * j)
        if color !== nothing && color_per_vertex
            push!(colors, _vr_at(color, index * 3), _vr_at(color, index * 3 + 1), _vr_at(color, index * 3 + 2))
        end
        if normal !== nothing && normal_per_vertex
            push!(normals, _vr_at(normal, index * 3), _vr_at(normal, index * 3 + 1), _vr_at(normal, index * 3 + 2))
        end
        if texcoord !== nothing
            push!(uvs, _vr_at(texcoord, index * 2), _vr_at(texcoord, index * 2 + 1))
        else
            push!(uvs, i / (xdim - 1), j / (zdim - 1))
        end
    end
    indices = Float64[]
    for i in 0:xdim-2, j in 0:zdim-2
        a = i + j * xdim
        b = i + (j + 1) * xdim
        c = (i + 1) + (j + 1) * xdim
        d = (i + 1) + j * xdim
        ccw ? push!(indices, a, c, b, c, a, d) : push!(indices, a, b, c, c, d, a)
    end
    positions = _vr_non_indexed(indices, vertices, 3)
    uv = _vr_non_indexed(indices, uvs, 2)
    col = nothing
    if color !== nothing
        if !color_per_vertex
            for i in 0:xdim-2, j in 0:zdim-2
                index = i + j * (xdim - 1)
                r, g, b = _vr_at(color, index * 3), _vr_at(color, index * 3 + 1), _vr_at(color, index * 3 + 2)
                for _ in 1:6
                    push!(colors, r, g, b)
                end
            end
            col = _vr_f32.(colors)
        else
            col = _vr_non_indexed(indices, colors, 3)
        end
        _vr_colors_to_linear!(col)
    end
    nrm = if normal !== nothing
        if !normal_per_vertex
            for i in 0:xdim-2, j in 0:zdim-2
                index = i + j * (xdim - 1)
                x, y, z = _vr_at(normal, index * 3), _vr_at(normal, index * 3 + 1), _vr_at(normal, index * 3 + 2)
                for _ in 1:6
                    push!(normals, x, y, z)
                end
            end
            _vr_f32.(normals)
        else
            _vr_non_indexed(indices, normals, 3)
        end
    else
        _vr_compute_normals(L, indices, vertices, crease)
    end
    geo = _vr_geometry(L, "ElevationGrid", positions; normals=nrm, uvs=uv, colors=col)
    return _VRGeo(geo, :mesh, solid)
end

# buildExtrusionNode (VRMLLoader.js:2585-2829).
function _vr_build_extrusion(L::_VRLoad, node::_VRNode)
    cross = [1.0, 1.0, 1.0, -1.0, -1.0, -1.0, -1.0, 1.0, 1.0, 1.0]
    spine = [0.0, 0.0, 0.0, 0.0, 1.0, 0.0]
    scale = orientation = nothing
    begin_cap = ccw = end_cap = solid = true
    crease = 0.0
    for f in node.fields
        n = f.name
        if n == "beginCap"
            begin_cap = _vr_bool(f)
        elseif n == "ccw"
            ccw = _vr_bool(f)
        elseif n == "convex"
        elseif n == "creaseAngle"
            crease = _vr_float(f)
        elseif n == "crossSection"
            cross = _vr_numbers(f)
        elseif n == "endCap"
            end_cap = _vr_bool(f)
        elseif n == "orientation"
            orientation = _vr_numbers(f)
        elseif n == "scale"
            scale = _vr_numbers(f)
        elseif n == "solid"
            solid = _vr_bool(f)
        elseif n == "spine"
            spine = _vr_numbers(f)
        else
            _vr_unknown_field!(L, n)
        end
    end
    closed = _vr_at(cross, 0) == _vr_at(cross, length(cross) - 2) &&
             _vr_at(cross, 1) == _vr_at(cross, length(cross) - 1)
    nspine = cld(length(spine), 3)
    ncross = cld(length(cross), 2)
    _vr_count_values!(L, 3.0 * nspine * ncross + 36.0 * nspine * ncross + 18.0 * ncross)
    vertices = Float64[]
    for s in 0:nspine-1
        i, j, o = 3s, 2s, 4s
        sv = (_vr_at(spine, i), _vr_at(spine, i + 1), _vr_at(spine, i + 2))
        sx = scale === nothing ? 1.0 : _vr_at(scale, j)
        sz = scale === nothing ? 1.0 : _vr_at(scale, j + 1)
        ax = orientation === nothing ? (0.0, 0.0, 1.0) :
             (_vr_at(orientation, o), _vr_at(orientation, o + 1), _vr_at(orientation, o + 2))
        angle = orientation === nothing ? 0.0 : _vr_at(orientation, o + 3)
        qx, qy, qz, qw = _vr_axis_angle(ax..., angle)
        for k in 0:2:length(cross)-1
            vx = _vr_at(cross, k) * sx
            vy = 0.0 * 1.0
            vz = _vr_at(cross, k + 1) * sz
            # Vector3.applyQuaternion
            tx = 2 * (qy * vz - qz * vy)
            ty = 2 * (qz * vx - qx * vz)
            tz = 2 * (qx * vy - qy * vx)
            x = vx + qw * tx + qy * tz - qz * ty
            y = vy + qw * ty + qz * tx - qx * tz
            z = vz + qw * tz + qx * ty - qy * tx
            push!(vertices, x + sv[1], y + sv[2], z + sv[3])
        end
    end
    spine_count = length(spine) / 3
    cross_count = length(cross) / 2
    indices = Float64[]
    i = 0
    while i < spine_count - 1
        j = 0
        while j < cross_count - 1
            a = j + i * cross_count
            b = (j + 1) + i * cross_count
            c = j + (i + 1) * cross_count
            d = (j + 1) + (i + 1) * cross_count
            if j == cross_count - 2 && closed
                b = i * cross_count
                d = (i + 1) * cross_count
            end
            ccw ? push!(indices, a, b, c, c, b, d) : push!(indices, a, c, b, c, d, b)
            j += 1
        end
        i += 1
    end
    if begin_cap || end_cap
        all(isfinite, cross) || _vrml_error("Extrusion crossSection has values that are not finite")
        isodd(length(cross)) && _vrml_error("Extrusion crossSection has an odd number of values")
        contour = [Vec2(cross[k], cross[k + 1]) for k in 1:2:length(cross)]
        cap = isempty(contour) ? Int[] : _shape_utils_triangulate!(contour, Vector{Vec2{Float64}}[])
        if begin_cap
            for t in 1:3:length(cap)
                ccw ? push!(indices, cap[t], cap[t + 1], cap[t + 2]) : push!(indices, cap[t], cap[t + 2], cap[t + 1])
            end
        end
        if end_cap
            offset = cross_count * (spine_count - 1)
            for t in 1:3:length(cap)
                ccw ? push!(indices, offset + cap[t], offset + cap[t + 2], offset + cap[t + 1]) :
                      push!(indices, offset + cap[t], offset + cap[t + 1], offset + cap[t + 2])
            end
        end
    end
    positions = _vr_non_indexed(indices, vertices, 3)
    nrm = _vr_compute_normals(L, indices, vertices, crease)
    geo = _vr_geometry(L, "Extrusion", positions; normals=nrm)
    return _VRGeo(geo, :mesh, solid)
end

# ------------------------------------------------------- Diff3D objects ---

struct _VRConvert
    materials::IdDict{_VRMat,AbstractMaterial}
    uv_geometries::IdDict{BufferGeometry,BufferGeometry}
end

function _vr_material(C::_VRConvert, m::_VRMat)
    get!(C.materials, m) do
        tex = m.map === nothing ? nothing : (m.map::_VRTex).texture
        if m.kind === :phong
            MeshPhongMaterial(color=m.color, specular=m.specular, emissive=m.emissive, shininess=m.shininess,
                              opacity=m.opacity, transparent=m.transparent, side=m.side, map=tex,
                              vertex_colors=m.vertex_colors, name=m.name)
        elseif m.kind === :basic
            MeshBasicMaterial(color=m.color, opacity=m.opacity, transparent=m.transparent, side=m.side, map=tex,
                              vertex_colors=m.vertex_colors, depth_write=m.depth_write, depth_test=m.depth_test,
                              fog=m.fog, name=m.name)
        elseif m.kind === :points
            PointsMaterial(color=m.color, size=1.0, opacity=m.opacity, transparent=m.transparent, name=m.name)
        else
            LineBasicMaterial(color=m.color, opacity=m.opacity, name=m.name)
        end
    end
end

# A mesh whose material has a map but whose geometry has no uv attribute:
# WebGL reads the attribute's default (0, 0) at every vertex.
function _vr_mesh_geometry(C::_VRConvert, geo::BufferGeometry, mat::_VRMat)
    (mat.map === nothing || length(geo.uvs) >= 2geo.n_vertices) && return geo
    get!(C.uv_geometries, geo) do
        g = BufferGeometry(copy(geo.positions), copy(geo.normals), zeros(2geo.n_vertices), copy(geo.indices),
                           geo.n_vertices, geo.n_faces)
        for (k, a) in geo.attributes
            g.attributes[k] = a
        end
        g.groups = copy(geo.groups)
        g.name = geo.name
        g
    end
end

function _vr_object(C::_VRConvert, o::_VRObj)
    obj = if o.kind === :group || o.kind === :object
        Group(; name=o.name)
    elseif o.kind === :mesh
        mat = o.material::_VRMat
        Mesh(_vr_mesh_geometry(C, o.geometry.geometry, mat), _vr_material(C, mat); name=o.name)
    elseif o.kind === :lines
        LineSegments(o.geometry.geometry, _vr_material(C, o.material); name=o.name)
    elseif o.kind === :points
        PointsObject(o.geometry.geometry, _vr_material(C, o.material); name=o.name)
    elseif o.kind === :perspective
        c = o.camera
        cam = PerspectiveCamera(fov=deg2rad(c["fov"]), aspect=c["aspect"], near=c["near"], far=c["far"],
                                name=o.name, rotation_driven=true)
        haskey(c, "focalDistance") && (object_user_data(cam)["focalDistance"] = c["focalDistance"])
        cam
    else
        c = o.camera
        cam = OrthographicCamera(left=c["left"], right=c["right"], bottom=c["bottom"], top=c["top"],
                                 near=c["near"], far=c["far"], name=o.name, rotation_driven=true)
        haskey(c, "focalDistance") && (object_user_data(cam)["focalDistance"] = c["focalDistance"])
        cam
    end
    all(isfinite, (o.position.x, o.position.y, o.position.z, o.scale.x, o.scale.y, o.scale.z, o.quaternion...)) ||
        _vrml_error("a Transform has a translation, rotation or scale that is not finite")
    obj.position = o.position
    obj.rotation = euler_from_quaternion(Quaternion(o.quaternion...))
    obj.scale = o.scale
    obj.visible = o.visible
    obj.render_order = o.render_order
    for child in o.children
        add!(obj, _vr_object(C, child))
    end
    return obj
end

"""
    VRMLAsset

What [`parse_vrml`](@ref) returns: `scene` is the `Scene` three.js
`VRMLLoader.parse` returns (its children the file's top-level objects),
`world_info` the `title` and `info` of the last top-level `WorldInfo` node
(three.js `scene.userData.worldInfo`) or `nothing`, `warnings` the messages
three.js writes with `console.warn` (without the `THREE.VRMLLoader: ` prefix),
and `missing_textures` the [`MissingTexture`](@ref) records of
`missing_textures=:skip`.
"""
struct VRMLAsset
    scene::Scene
    world_info::Union{Nothing,Dict{String,Any}}
    warnings::Vector{String}
    missing_textures::Vector{MissingTexture}
end

"""
    parse_vrml(text; base_path="", missing_textures=:error,
               missing_texture_report=nothing) -> VRMLAsset

Parse VRML 2.0 (VRML97) `text` (a string or UTF-8 bytes) as three.js r186
`VRMLLoader.parse` does, returning a [`VRMLAsset`](@ref). Image textures are
read from `base_path * url`, as `TextureLoader` with the loader's path does
(PNG or JPEG; a file that does not exist raises, or under
`missing_textures=:skip` is left out and recorded).

Supported nodes, as three.js builds them:

- `Transform`, `Group`, `Anchor` and `Collision` become groups (`translation`,
  `rotation`, `scale` and `children`; `center` and `scaleOrientation` are
  ignored).
- `Shape` becomes a `Mesh`, `LineSegments` or `PointsObject`, or an invisible
  group when it has no geometry. Without an `Appearance` its material is a
  black `MeshBasicMaterial`.
- `Appearance` becomes a `MeshPhongMaterial` whose `shininess` is the VRML
  value itself, `Material` gives its colours (sRGB), `transparency` its
  opacity. A texture's components replace the colour or opacity as three.js
  does. `ImageTexture` and `PixelTexture` (sRGB, nearest filtering) are maps;
  a texture given by `USE` is ignored, as three.js takes it for a
  `MovieTexture`. `TextureTransform` sets the map's `center`, `rotation`,
  `repeat` (from `scale`, (0, 0) when not given) and `offset`.
- `IndexedFaceSet` (fan triangulation of each face, `ccw`, `solid`,
  `colorPerVertex`, `normalPerVertex`, the index fields, normals from
  `creaseAngle`), `IndexedLineSet`, `PointSet`, `ElevationGrid` (with
  three.js's x and z) and `Extrusion` (no texture coordinates) become
  non-indexed geometry. `Box`, `Cone`, `Cylinder` and `Sphere` are Diff3D's
  generators with three.js's segment counts (16 around; a `Cylinder` always has
  both caps); the caps of `Cone` and `Cylinder` share one centre vertex (see
  the compatibility notes), so their vertex lists differ from three.js's while
  the surfaces match. Vertex colours are converted from sRGB.
- `Background` becomes a group drawn first (`render_order = -Inf`) of a sky
  sphere and a ground sphere of radius 10000, painted from `skyColor`/`skyAngle`
  and `groundColor`/`groundAngle`; the URL fields are ignored. The ground has
  `render_order = 1` so that it is drawn after the sky, as three.js draws it
  (by material creation order, which Diff3D materials do not record).
- `PerspectiveCamera` and `OrthographicCamera` become cameras (their
  `position` is three.js's `(x, y, x)`, the aspect 1).
- `WorldInfo` sets `world_info`.
- `DEF`/`USE`: a used object or material is copied (sharing its geometry and
  material), anything else shared; `ROUTE` statements are read and ignored.

Ignored nodes (three.js builds nothing for them, and nothing inside them is
drawn): `Billboard`, `Inline`, `LOD`, `Switch`, `AudioClip`, `DirectionalLight`,
`PointLight`, `SpotLight`, `Script`, `Sound`, the sensors, `Text`,
`FontStyle`, `MovieTexture`, the interpolators, `Fog`, `NavigationInfo` and
`Viewpoint`. The lexer is three.js's: `ColorInterpolator`,
`CoordinateInterpolator` and `NormalInterpolator` are lexed as identifiers, so
a file that uses them does not parse, in three.js and here.

Differences from three.js: a mesh with a map but no texture coordinates gets
uv (0, 0) at every vertex, which WebGL reads for the missing attribute; image
textures are drawn whatever their loading state. An `ArgumentError` is raised
where three.js throws (a missing `#VRML V2.0` header, lexing and parsing
errors, a `USE` without a `DEF`) and where it would build NaN data, run out of
stack or never finish: a field whose values are of the wrong kind or missing,
an index past the data it reads, a `USE` inside the node it names, a
`TextureTransform` without `rotation` on a texture (three.js makes its
transform NaN), a `PixelTexture` whose size is not whole and positive or
exceeds $_VRML_MAX_PIXELS pixels, a `data:` texture URL, nodes nested more than
$_VRML_MAX_DEPTH deep or, following `USE` statements that name nodes further on,
built $_VRML_MAX_BUILD_DEPTH deep, more than $_VRML_MAX_NODES objects, more than
$_VRML_MAX_VALUES values in `ElevationGrid` and `Extrusion` data, and more than
$_VRML_MAX_WORK steps of `creaseAngle` smoothing and `Background` painting.
"""
function parse_vrml(text::AbstractString; base_path::AbstractString="", missing_textures=:error,
                    missing_texture_report::Union{Nothing,Vector{MissingTexture}}=nothing)
    missing = _missing_textures_context(missing_textures, missing_texture_report)
    s = String(text)
    s = isvalid(s) ? s : _utf8_replace_invalid(s)
    occursin("#VRML V2.0", s) || _vrml_error("Version of VRML asset not supported (no \"#VRML V2.0\" header).")
    P = _VRParser(_vr_lex(s), 1, 0)
    nodes = _vr_parse_vrml(P)
    L = _VRLoad(Dict{String,_VRNode}(), String[], String(base_path), missing, Dict{String,Array{Float64,3}}(),
                0, 0, 0, 0)
    foreach(n -> _vr_build_node_map!(L, n), nodes)
    roots = _VRObj[]
    world = nothing
    for n in nodes
        o = _vr_get_node(L, n)
        o isa _VRObj && push!(roots, o)
        if n.name == "WorldInfo"
            o isa Dict{String,Any} || _vrml_error("WorldInfo is used as a $(_vr_kind(o))")
            world = o
        end
    end
    scene = Scene(; name="")
    C = _VRConvert(IdDict{_VRMat,AbstractMaterial}(), IdDict{BufferGeometry,BufferGeometry}())
    for o in roots
        add!(scene, _vr_object(C, o))
    end
    world === nothing || (object_user_data(scene)["worldInfo"] = world)
    return VRMLAsset(scene, world, L.warnings, _missing_textures_list(missing))
end

parse_vrml(data::AbstractVector{UInt8}; kwargs...) =
    parse_vrml(String(_strip_utf8_bom(Vector{UInt8}(data))); kwargs...)

"""
    load_vrml(path; kwargs...) -> VRMLAsset

Read the VRML 2.0 file at `path` as three.js `VRMLLoader.load` does (decoded
as UTF-8, textures read relative to the file's directory) and parse it with
[`parse_vrml`](@ref), whose keywords it takes.
"""
function load_vrml(path::AbstractString; kwargs...)
    dir = dirname(abspath(String(path)))
    return parse_vrml(read(String(path)); base_path=dir * "/", kwargs...)
end

"""
    VRMLLoader(path; kwargs...) -> VRMLAsset

Load a VRML 2.0 file with [`load_vrml`](@ref) (taking its keywords), matching
three.js `VRMLLoader` naming; the asset's `scene` is the `Scene` three.js
returns.
"""
VRMLLoader(path::AbstractString; kwargs...) = load_vrml(path; kwargs...)
