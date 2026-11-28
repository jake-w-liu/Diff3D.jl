using Test, Diff3D, SHA, Base64

# FBXLoader (three.js r186 examples/jsm/loaders/FBXLoader.js). No FBX tools
# exist on this machine, so a small FBX writer below emits binary and ASCII
# fixtures; three.js was run under Node on the same bytes for every oracle.

# A minimal FBX writer (binary 7.x and ASCII) for fixtures.
struct FName        # an object name: binary "name\0\1class", ASCII "class::name"
    class::String
    name::String
end
struct FRaw
    bytes::Vector{UInt8}
end
struct FZ           # a zlib-compressed array (stored DEFLATE blocks)
    data::AbstractVector
end
struct FNodeT
    name::String
    props::Vector{Any}
    children::Vector{FNodeT}
end
FNode(name, props...; children=FNodeT[]) = FNodeT(name, Any[props...], FNodeT[children...])

# P: "name", "type", "type2", "flag", values...
FP(name, type, type2, flag, values...) = FNodeT("P", Any[name, type, type2, flag, values...], FNodeT[])
P70(ps...) = FNodeT("Properties70", Any[], FNodeT[ps...])
FA(name, values) = FNodeT(name, Any[values], FNodeT[])            # array node
FC(kind, a, b) = FNodeT("C", Any[kind, Int64(a), Int64(b)], FNodeT[])
FC(kind, a, b, prop) = FNodeT("C", Any[kind, Int64(a), Int64(b), prop], FNodeT[])

function adler32(data)
    a = UInt32(1); b = UInt32(0)
    for x in data
        a = (a + x) % 65521; b = (b + a) % 65521
    end
    return (b << 16) | a
end
function zlib_stored(raw::Vector{UInt8})
    out = UInt8[0x78, 0x01]
    i = 1
    n = length(raw)
    while true
        chunk = min(65535, n - i + 1)
        final = i + chunk > n
        push!(out, final ? 0x01 : 0x00)
        append!(out, reinterpret(UInt8, [htol(UInt16(chunk))]))
        append!(out, reinterpret(UInt8, [htol(~UInt16(chunk))]))
        append!(out, raw[i:(i + chunk - 1)])
        i += chunk
        final && break
    end
    ad = adler32(raw)
    append!(out, UInt8[(ad >> 24) & 0xff, (ad >> 16) & 0xff, (ad >> 8) & 0xff, ad & 0xff])
    return out
end

le(x) = reinterpret(UInt8, [htol(x)])

function array_code(v::AbstractVector)
    T = eltype(v)
    T === Float64 ? 'd' : T === Float32 ? 'f' : T === Int32 ? 'i' : T === Int64 ? 'l' :
    T === Bool ? 'b' : error("array type $T")
end
array_bytes(v::AbstractVector{Bool}) = UInt8[x ? 0x01 : 0x00 for x in v]
array_bytes(v::AbstractVector) = reduce(vcat, [le(x) for x in v]; init=UInt8[])

function prop_bytes(p)
    if p isa FName
        s = Vector{UInt8}(codeunits(p.name)); append!(s, [0x00, 0x01]); append!(s, codeunits(p.class))
        return vcat(UInt8['S'], le(UInt32(length(s))), s)
    elseif p isa String
        s = Vector{UInt8}(codeunits(p))
        return vcat(UInt8['S'], le(UInt32(length(s))), s)
    elseif p isa FRaw
        return vcat(UInt8['R'], le(UInt32(length(p.bytes))), p.bytes)
    elseif p isa Bool
        return UInt8['C', p ? 0x01 : 0x00]
    elseif p isa Int16
        return vcat(UInt8['Y'], le(p))
    elseif p isa Int32
        return vcat(UInt8['I'], le(p))
    elseif p isa Int64
        return vcat(UInt8['L'], le(p))
    elseif p isa Float32
        return vcat(UInt8['F'], le(p))
    elseif p isa Float64
        return vcat(UInt8['D'], le(p))
    elseif p isa FZ
        raw = array_bytes(p.data)
        z = zlib_stored(raw)
        return vcat(UInt8[array_code(p.data)], le(UInt32(length(p.data))), le(UInt32(1)), le(UInt32(length(z))), z)
    elseif p isa AbstractVector
        raw = array_bytes(p)
        return vcat(UInt8[array_code(p)], le(UInt32(length(p))), le(UInt32(0)), le(UInt32(length(raw))), raw)
    end
    error("prop type $(typeof(p))")
end

function write_node!(out::Vector{UInt8}, node::FNodeT, wide::Bool)
    props = reduce(vcat, [prop_bytes(p) for p in node.props]; init=UInt8[])
    head = wide ? 25 : 13
    pos = length(out)
    append!(out, zeros(UInt8, head))   # placeholder
    append!(out, codeunits(node.name))
    append!(out, props)
    for c in node.children
        write_node!(out, c, wide)
    end
    if !isempty(node.children) || isempty(node.props)
        append!(out, zeros(UInt8, head))
    end
    hdr = UInt8[]
    push_h(x) = append!(hdr, wide ? le(UInt64(x)) : le(UInt32(x)))
    push_h(length(out)); push_h(length(node.props)); push_h(length(props))
    push!(hdr, UInt8(ncodeunits(node.name)))
    out[(pos + 1):(pos + head)] .= hdr
    return out
end

function fbx_binary(nodes::Vector{FNodeT}; version::Integer=7400)
    wide = version >= 7500
    out = Vector{UInt8}(codeunits("Kaydara FBX Binary  \0"))
    append!(out, UInt8[0x1a, 0x00])
    append!(out, le(UInt32(version)))
    for n in nodes
        write_node!(out, n, wide)
    end
    append!(out, zeros(UInt8, wide ? 25 : 13))
    # footer
    append!(out, UInt8[0xfa, 0xbc, 0xab, 0x09, 0xd0, 0xc8, 0xd4, 0x66, 0xb1, 0x76, 0xfb, 0x83, 0x1c, 0xf7, 0x26, 0x7e])
    pad = 16 - (length(out) % 16)
    append!(out, zeros(UInt8, pad == 0 ? 16 : pad))
    append!(out, zeros(UInt8, 4))
    append!(out, le(UInt32(version)))
    append!(out, zeros(UInt8, 120))
    append!(out, UInt8[0xf8, 0x5a, 0x8c, 0x6a, 0xde, 0xf5, 0xd9, 0x7e, 0xec, 0xe9, 0x0c, 0xe3, 0x75, 0x8f, 0x29, 0x0b])
    return out
end

# ASCII
fmtnum(x::Bool) = x ? "1" : "0"
fmtnum(x::Integer) = string(x)
fmtnum(x::AbstractFloat) = (y = Float64(x); isinteger(y) && abs(y) < 1e15 ? string(Int64(y)) : repr(y))
function ascii_prop(p)
    p isa FName && return "\"" * p.class * "::" * p.name * "\""
    p isa String && return "\"" * p * "\""
    p isa Bool && return p ? "Y" : "N"
    p isa Number && return fmtnum(p)
    p isa FRaw && return "\"" * base64encode(p.bytes) * "\""
    error("ascii prop $(typeof(p))")
end
function write_ascii!(io, node::FNodeT, depth::Int; wrap::Int=0)
    tabs = "\t"^depth
    if length(node.props) == 1 && (node.props[1] isa AbstractVector || node.props[1] isa FZ)
        v = node.props[1] isa FZ ? node.props[1].data : node.props[1]
        print(io, tabs, node.name, ": *", length(v), " {\n")
        items = [fmtnum(x) for x in v]
        if wrap > 0 && length(items) > wrap
            print(io, tabs, "\ta: ", join(items[1:wrap], ","), ",\n")
            rest = items[(wrap + 1):end]
            while !isempty(rest)
                k = min(wrap, length(rest))
                print(io, join(rest[1:k], ","), k < length(rest) ? ",\n" : "\n")
                rest = rest[(k + 1):end]
            end
        else
            print(io, tabs, "\ta: ", join(items, ","), "\n")
        end
        print(io, tabs, "}\n")
        return
    end
    if node.name == "P" || node.name == "C"
        parts = [ascii_prop(p) for p in node.props]
        # P: "a", "b", "c", "d",v1,v2 ; C: "OO",1,2 ; C: "OP",1,2, "prop"
        if node.name == "P"
            print(io, tabs, "P: ", join(parts[1:min(4, end)], ", "))
            length(parts) > 4 && print(io, ",", join(parts[5:end], ","))
        else
            print(io, tabs, "C: ", join(parts[1:min(3, end)], ","))
            length(parts) > 3 && print(io, ", ", join(parts[4:end], ", "))
        end
        print(io, "\n")
        return
    end
    pstr = join([ascii_prop(p) for p in node.props], ", ")
    if isempty(node.children) && !isempty(node.props)
        print(io, tabs, node.name, ": ", pstr, "\n")
    else
        print(io, tabs, node.name, ": ", pstr, " {\n")
        for c in node.children
            write_ascii!(io, c, depth + 1; wrap=wrap)
        end
        print(io, tabs, "}\n")
    end
end
function fbx_ascii(nodes::Vector{FNodeT}; version::Integer=7400, wrap::Int=0)
    io = IOBuffer()
    print(io, "; FBX 7.4.0 project file\n; ----------------------------------------------------\n\n")
    print(io, "FBXHeaderExtension:  {\n\tFBXHeaderVersion: 1003\n\tFBXVersion: ", version, "\n}\n\n")
    for n in nodes
        write_ascii!(io, n, 0; wrap=wrap)
    end
    return take!(io)
end

# JSON.stringify of a Diff3D FBX tree, byte for byte as three.js prints its
# FBXTree (Number::toString numbers, undefined members skipped, ArrayBuffer
# as {}), so a SHA-256 of three.js's output pins the whole tree.
function js_json_string(io, s::AbstractString)
    print(io, '"')
    for c in s
        if c == '"'
            print(io, "\\\"")
        elseif c == '\\'
            print(io, "\\\\")
        elseif c == '\b'
            print(io, "\\b")
        elseif c == '\f'
            print(io, "\\f")
        elseif c == '\n'
            print(io, "\\n")
        elseif c == '\r'
            print(io, "\\r")
        elseif c == '\t'
            print(io, "\\t")
        elseif c < ' '
            print(io, "\\u", string(UInt16(c); base=16, pad=4))
        else
            print(io, c)
        end
    end
    print(io, '"')
end
function js_json(io, v)
    D = Diff3D
    if v isa D._FBXObj
        print(io, '{')
        first = true
        for k in D._fbx_keys(v)
            x = v.vals[v.index[k]]
            x === D._JS_UNDEF && continue
            first || print(io, ',')
            first = false
            js_json_string(io, k)
            print(io, ':')
            js_json(io, x)
        end
        print(io, '}')
    elseif v isa D._FBXBuffer
        print(io, "{}")
    elseif v isa AbstractString
        js_json_string(io, v)
    elseif v isa Bool
        print(io, v ? "true" : "false")
    elseif v isa Real
        print(io, isfinite(v) ? D._fbx_js_number_string(Float64(v)) : "null")
    elseif v isa AbstractVector
        print(io, '[')
        for (i, x) in enumerate(v)
            i > 1 && print(io, ',')
            x === D._JS_UNDEF ? print(io, "null") : js_json(io, x)
        end
        print(io, ']')
    else
        error("unexpected tree value $(typeof(v))")
    end
end
js_json(v) = (io = IOBuffer(); js_json(io, v); String(take!(io)))


# ---- stage 1 fixtures: every property type and tree shape the readers distinguish ----
function fbx_sample_nodes()
    FNodeT[
        FNode("FBXHeaderExtension"; children=[FNode("FBXHeaderVersion", Int32(1003)), FNode("FBXVersion", Int32(7400)),
              FNode("Creator", "fixture writer ü")]),
        FNode("GlobalSettings"; children=[FNode("Version", Int32(1000)),
              P70(FP("UpAxis", "int", "Integer", "", Int32(1)), FP("UnitScaleFactor", "double", "Number", "", 2.5),
                  FP("AmbientColor", "ColorRGB", "Color", "", 0.1, 0.2, 0.3))]),
        FNode("Objects"; children=[
            FNode("Model", Int64(1001), FName("Model", "Cube"), "Mesh"; children=[
                FNode("Version", Int32(232)),
                P70(FP("Lcl Translation", "Lcl Translation", "", "A", 1.0, 2.0, 3.0),
                    FP("Lcl Rotation", "Lcl Rotation", "", "A", 10.0, 20.0, 30.0),
                    FP("RotationOrder", "enum", "", "", Int32(4)),
                    FP("Vec", "Vector", "", "A", 1.0, 2.0),
                    FP("Name", "KString", "", "", "hello"),
                    FP("Flag", "bool", "", "", Int32(1)),
                    FP("Big", "ULongLong", "", "", Int64(123456789012)),
                    FP("Single", "double", "Number", ""),
                ),
                FNode("Shading", true), FNode("Culling", "CullingOff"),
                FNode("Short", Int16(-7)), FNode("Flt", Float32(0.1)),
                FNode("Raw", FRaw(UInt8[1, 2, 3, 250])),
                FNode("Multi", Int32(1), Int32(2), "x"),
            ]),
            FNode("Model", Int64(5000000000), FName("Model", "Big"), "Null"),
            FNode("Model", Int64(7), FName("Model", "Seven"), "LimbNode"),
            FNode("Geometry", Int64(2001), FName("Geometry", "CubeGeo"), "Mesh"; children=[
                FA("Vertices", Float64[0, 0, 0, 1, 0, 0, 1, 1, 0, 0, 1, 0]),
                FA("PolygonVertexIndex", Int32[0, 1, 2, -4]),
                FA("Edges", FZ(Int32[0, 1, 2, 3])),
                FA("Floats", Float32[0.5, -1.25]),
                FA("Longs", Int64[-1, 2^40]),
                FA("Bools", Bool[true, false, true]),
                FA("ZFloats", FZ(Float64[1.5, 2.5, 3.5])),
                FNode("LayerElementNormal", Int32(0); children=[FNode("Version", Int32(101)),
                      FNode("Name", ""), FNode("MappingInformationType", "ByPolygonVertex"),
                      FNode("ReferenceInformationType", "Direct"),
                      FA("Normals", Float64[0, 0, 1, 0, 0, 1, 0, 0, 1, 0, 0, 1])]),
                FNode("LayerElementNormal", Int32(1); children=[FNode("Version", Int32(101))]),
                FNode("LayerElementUV", Int32(0); children=[FA("UV", Float64[0, 0, 1, 0, 1, 1, 0, 1]),
                      FA("UVIndex", Int32[0, 1, 2, 3]), FNode("MappingInformationType", "ByPolygonVertex"),
                      FNode("ReferenceInformationType", "IndexToDirect")]),
                FNode("Layer", Int32(0); children=[FNode("Version", Int32(100)),
                      FNode("LayerElement"; children=[FNode("Type", "LayerElementNormal"), FNode("TypedIndex", Int32(0))])]),
            ]),
            FNode("Pose", Int64(3001), FName("Pose", "BindPose"), "BindPose"; children=[
                FNode("Type", "BindPose"), FNode("Version", Int32(100)), FNode("NbPoseNodes", Int32(2)),
                FNode("PoseNode"; children=[FNode("Node", Int64(1001)), FA("Matrix", Float64[1,0,0,0, 0,1,0,0, 0,0,1,0, 1,2,3,1])]),
                FNode("PoseNode"; children=[FNode("Node", Int64(7)), FA("Matrix", Float64[2,0,0,0, 0,2,0,0, 0,0,2,0, 0,0,0,1])]),
            ]),
            FNode("Material", Int64(4001), FName("Material", "Mat"), ""; children=[
                FNode("ShadingModel", "phong"),
                P70(FP("DiffuseColor", "Color", "", "A", 0.8, 0.5, 0.2))]),
            FNode("Video", Int64(6001), FName("Video", "Img"), "Clip"; children=[
                FNode("Type", "Clip"), FNode("RelativeFilename", "tex\\img.png"),
                FNode("Content", FRaw(UInt8[0x89, 0x50, 0x4e, 0x47]))]),
        ]),
        FNode("Connections"; children=[FC("OO", 1001, 0), FC("OO", 2001, 1001), FC("OP", 6001, 4001, "DiffuseColor"),
              FNode("C", "OO")]),
        FNode("Takes"; children=[FNode("Current", "")]),
    ]
end

# ASCII tokenizer corner cases: comments, wrong indentation (ignored), the
# nbsp and tab separators, quoted names with "::", string and missing ids,
# PoseNode lists with Node, array continuation lines, base64 Content.
const FBX_ASCII_EDGES = """
; FBX 7.3.0 project file
  ; indented comment
FBXHeaderExtension:  {
\tFBXVersion: 7300
\tCreationTimeStamp:  {
\t\tVersion: 1000
\t}
}
Objects:  {
\tModel: 12, "Model::A::B", "Mesh" {
\t\tProperties70:  {
\t\t\tP: "Lcl Scaling", "Lcl Scaling", "", "A",1,2,3
\t\t\tP: "Number of things", "Number", "", "A+",2.5
\t\t\tP: "Str", "KString", "", "", "a,b"
\t\t\tP: "Vec", "Vector", "", "A",1,2,3
\t\t\tP: "Nan", "double", "Number", "", "x"
\t\t}
\t\tShading: Y
\t\t\tWrong: indent ignored
\t\tName: "quoted"
\t\tEmpty: value with nbsp
\t\tTabbed:\tvalue
\t}
\tModel: 13, "Model::C" {
\t}
\tModel: "str", "Model::D", "Null" {
\t}
\tModel: , "Model::E", "Null" {
\t}
\tPose: 99, "Pose::P", "BindPose" {
\t\tNbPoseNodes: 2
\t\tPoseNode:  {
\t\t\tNode: 12
\t\t\tMatrix: *16 {
\t\t\t\ta: 1,0,0,0,0,1,0,0,0,0,1,0,0,0,0,1
\t\t\t}
\t\t}
\t\tPoseNode:  {
\t\t\tNode: 13
\t\t\tMatrix: *16 {
\t\t\t\ta: 1,0,0,0,0,1,
0,0,0,0,1,0,
0,0,0,1
\t\t\t}
\t\t}
\t}
\tVideo: 77, "Video::V", "Clip" {
\t\tContent: ,
\t\t "iVBORw0KGgo="
\t}
\tGeometry: 5, "Geometry::G", "Mesh" {
\t\tVertices: *3 {
\t\t\ta: 1.5e2,-0.25,.5
\t\t}
\t\tPolygonVertexIndex: *3 {
\t\t\ta: 0,1,-3
\t\t}
\t}
}
Connections:  {
\t;Model::A, Model::RootNode
\tC: "OO",12,0
\tC: "OP",77,12, "DiffuseColor"
\tC: "OO",13,12
}
"""

fbx_dups_nodes() = FNodeT[FNode("Objects"; children=[
    FNode("Thing", "a", "b"), FNode("Thing", "c", "d"), FNode("Map", Int64(1), "x"), FNode("Map", Int64(1), "y"),
    FNode("Map", Int64(2), "z"), FNode("Dbl", 1.5, "f"), FNode("Neg", Int64(-3), "n"), FNode("Neg", Int64(4), "m"),
    FNode("Prop70Num"; children=[P70(FP("0", "int", "", "", Int32(5)), FP("b", "int", "", "", Int32(6)))]),
    FNode("Single", Int32(5))])]

fbx_tree_sha(bytes) = bytes2hex(sha256(js_json(Diff3D._fbx_parse_tree(Vector{UInt8}(bytes)))))


# ---- stage 2 fixtures: models, transforms, cameras, lights, global settings ----
FModel(id, name, type, props...; children=FNodeT[]) =
    FNode("Model", Int64(id), FName("Model", name), type;
          children=FNodeT[FNode("Version", Int32(232)), P70(props...), children...])
FAttr(id, name, type, props...) =
    FNode("NodeAttribute", Int64(id), FName("NodeAttribute", name), type;
          children=FNodeT[FNode("TypeFlags", type), P70(props...)])
FV(name, x, y, z) = FP(name, name, "", "A", Float64(x), Float64(y), Float64(z))   # "Lcl Translation" etc.
FD(name, x) = FP(name, "double", "Number", "", Float64(x))
FI(name, x) = FP(name, "int", "Integer", "", Int32(x))
FE(name, x) = FP(name, "enum", "", "", Int32(x))
FCol(name, r, g, b) = FP(name, "Color", "", "A", Float64(r), Float64(g), Float64(b))
FV3(name, x, y, z) = FP(name, "Vector3D", "Vector", "", Float64(x), Float64(y), Float64(z))

function fbx_file(objects::Vector{FNodeT}, conns::Vector{FNodeT}; globals=FNodeT[], extra=FNodeT[])
    FNodeT[FNode("FBXHeaderExtension"; children=[FNode("FBXHeaderVersion", Int32(1003)), FNode("FBXVersion", Int32(7400))]),
           FNode("GlobalSettings"; children=[FNode("Version", Int32(1000)), P70(globals...)]),
           FNode("Objects"; children=objects), FNode("Connections"; children=conns), extra...]
end

# Every transform property of generateTransform on a three-level hierarchy,
# with each RotationOrder and InheritType (a fixed 64-bit LCG picks the values). Uniform scales keep every local
# matrix free of shear (see the shear test below).
function fbx_transform_scene(seed::Int; uniform::Bool=true)
    rng = Ref(UInt64(seed))
    unit() = (rng[] = rng[] * 0x5851f42d4c957f2d + 0x14057b7ef767814f; Float64(rng[] >> 11) / 2.0^53)
    r(a) = round(a * (2 * unit() - 1); digits=3)
    objects = FNodeT[]
    conns = FNodeT[]
    for i in 1:9
        props = FNodeT[FV("Lcl Translation", r(5), r(5), r(5)), FV("Lcl Rotation", r(170), r(170), r(170)),
                       (u = 0.5 + unit(); uniform ? FV("Lcl Scaling", u, u, u) : FV("Lcl Scaling", u, 0.5 + unit(), 0.5 + unit())),
                       FE("RotationOrder", (i + seed) % 7), FE("InheritType", (i + 2seed) % 3)]
        if isodd(i + seed)
            append!(props, [FV3("PreRotation", r(90), r(90), r(90)), FV3("PostRotation", r(90), r(90), r(90)),
                            FV3("RotationOffset", r(2), r(2), r(2)), FV3("RotationPivot", r(2), r(2), r(2)),
                            FV3("ScalingOffset", r(2), r(2), r(2)), FV3("ScalingPivot", r(2), r(2), r(2))])
        end
        push!(objects, FModel(100 + i, "Node $i.x", i % 4 == 0 ? "LimbNode" : "Null", props...))
        push!(conns, FC("OO", 100 + i, i <= 3 ? 0 : 100 + (i - 1) ÷ 3))
    end
    return fbx_file(objects, conns)
end

function fbx_camera_light_scene()
    objects = FNodeT[
        FModel(1, "Cam", "Camera", FV("Lcl Translation", 1, 2, 3), FV("Lcl Rotation", 10, 20, 30), FP("LookAtProperty", "object", "", "")),
        FAttr(11, "CamAttr", "Camera", FD("NearPlane", 10), FD("FarPlane", 4000), FD("AspectWidth", 1920), FD("AspectHeight", 1080),
              FP("FieldOfView", "FieldOfView", "", "A", 60.0), FD("FocalLength", 35)),
        FModel(2, "Target", "Null", FV("Lcl Translation", 4, 0, -2)),
        FModel(3, "Cam2", "Camera", FV("Lcl Translation", -1, 0, 0)),
        FAttr(13, "Cam2Attr", "Camera", FP("FieldOfView", "FieldOfView", "", "A", 30.0)),
        FModel(4, "OrthoCam", "Camera"),
        FAttr(14, "OrthoAttr", "Camera", FE("CameraProjectionType", 1)),
        FModel(5, "Point", "Light", FV("Lcl Translation", 0, 5, 0)),
        FAttr(15, "PointAttr", "Light", FCol("Color", 1, 0.5, 0.25), FD("Intensity", 150), FD("FarAttenuationEnd", 20), FE("CastShadows", 1)),
        FModel(6, "Sun", "Light", FV("Lcl Rotation", -45, 30, 0), FP("LookAtProperty", "object", "", "")),
        FAttr(16, "SunAttr", "Light", FE("LightType", 1), FD("Intensity", 80), FE("CastLightOnObject", 1)),
        FModel(7, "Spot", "Light", FV("Lcl Translation", 2, 4, 1)),
        FAttr(17, "SpotAttr", "Light", FE("LightType", 2), FD("OuterAngle", 50), FD("InnerAngle", 30),
              FD("FarAttenuationEnd", 9), FE("EnableFarAttenuation", 0)),
        FModel(8, "Spot2", "Light"),
        FAttr(18, "Spot2Attr", "Light", FE("LightType", 2), FD("InnerAngle", 40), FE("CastLightOnObject", 0)),
        FModel(9, "Odd", "Light"),
        FAttr(19, "OddAttr", "Light", FE("LightType", 5), FD("Intensity", 50)),
        FModel(10, "Bare", "Light"),
        FModel(20, "Group[1]: a.b/c", "Null", FV("Lcl Scaling", 2, 2, 2)),
        FModel(21, "Bone A", "LimbNode", FV("Lcl Translation", 0, 1, 0)),
        FModel(22, "Bone B", "LimbNode", FV("Lcl Translation", 0, 1, 0), FV("Lcl Rotation", 0, 0, 45)),
        FModel(23, "Root", "Root"),
        FNode("Pose", Int64(30), FName("Pose", "BindPose"), "BindPose"; children=[
            FNode("Type", "BindPose"), FNode("NbPoseNodes", Int32(2)),
            FNode("PoseNode"; children=[FNode("Node", Int64(21)), FA("Matrix", Float64[1,0,0,0, 0,1,0,0, 0,0,1,0, 3,4,5,1])]),
            FNode("PoseNode"; children=[FNode("Node", Int64(22)), FA("Matrix", Float64[0,1,0,0, -1,0,0,0, 0,0,1,0, 3,6,5,1])])]),
    ]
    conns = FNodeT[FC("OO", 1, 0), FC("OO", 11, 1), FC("OP", 2, 1, "LookAtProperty"), FC("OO", 2, 0),
                   FC("OO", 3, 20), FC("OO", 13, 3), FC("OO", 4, 0), FC("OO", 14, 4),
                   FC("OO", 5, 20), FC("OO", 15, 5), FC("OO", 6, 0), FC("OO", 16, 6), FC("OP", 2, 6, "LookAtProperty"),
                   FC("OO", 7, 0), FC("OO", 17, 7), FC("OO", 8, 0), FC("OO", 18, 8), FC("OO", 9, 0), FC("OO", 19, 9),
                   FC("OO", 10, 0), FC("OO", 20, 0), FC("OO", 21, 20), FC("OO", 22, 21), FC("OO", 23, 0)]
    return fbx_file(objects, conns;
                    globals=FNodeT[FI("UpAxis", 2), FD("UnitScaleFactor", 2.54), FP("AmbientColor", "ColorRGB", "Color", "", 0.2, 0.4, 0.6)])
end

# A single top-level Null: three.js returns that group itself.
fbx_single_group_scene(up) = fbx_file(FNodeT[FModel(1, "Only", "Null", FV("Lcl Rotation", 0, 90, 0)), FModel(2, "Kid", "Null")],
                                      FNodeT[FC("OO", 1, 0), FC("OO", 2, 1)];
                                      globals=FNodeT[FI("UpAxis", up), FD("UnitScaleFactor", 100)])

# three.js r186 output (scene.mjs) for the fixtures above.
const FBX_SCENE_ORACLE = Dict{String,Vector{Pair{String,Any}}}(
    "transform_1.fbx" => Pair{String,Any}[
        "\$.animations#" => 0.0,
        "\$.scene.children#" => 3.0,
        "\$.scene.children[0].children#" => 3.0,
        "\$.scene.children[0].children[0].children#" => 0.0,
        "\$.scene.children[0].children[0].matrix" => Float64[-0.6902563370082809, -0.08638005774256084, 0.36975697589677853, 0.0, 0.0024170410490281556, 0.7661336609757116, 0.18349092024552507, 0.0, -0.3797050085428245, 0.16190505095386676, -0.6710040293047042, 0.0, 1.9947090728795187, -7.063485324450224, 4.984778233232582, 1.0],
        "\$.scene.children[0].children[0].name" => "Node_4x",
        "\$.scene.children[0].children[0].type" => "Bone",
        "\$.scene.children[0].children[0].userData.originalName" => "Node 4.x",
        "\$.scene.children[0].children[1].children#" => 0.0,
        "\$.scene.children[0].children[1].matrix" => Float64[0.4742302623865728, 0.6116604856381744, -0.6347704202982556, 0.0, 0.3347485885671836, 0.5418460581011274, 0.772206325869283, 0.0, 0.8154786438828612, -0.5781268697864955, 0.05215632024815272, 0.0, 1.5939999999999994, -4.112, 0.31600000000000006, 1.0],
        "\$.scene.children[0].children[1].name" => "Node_5x",
        "\$.scene.children[0].children[1].type" => "Group",
        "\$.scene.children[0].children[1].userData.originalName" => "Node 5.x",
        "\$.scene.children[0].children[2].children#" => 0.0,
        "\$.scene.children[0].children[2].matrix" => Float64[-0.12558373986345897, 0.8070397770474588, 0.0844357338519969, 0.0, -0.6240423601775619, -0.15066879973714545, 0.5119413209497905, 0.0, 0.5186653329382592, 0.014127337151286985, 0.6363965441130934, 0.0, -5.730665528381885, -1.3507532983479358, 7.009870877392498, 1.0],
        "\$.scene.children[0].children[2].name" => "Node_6x",
        "\$.scene.children[0].children[2].type" => "Group",
        "\$.scene.children[0].children[2].userData.originalName" => "Node 6.x",
        "\$.scene.children[0].matrix" => Float64[-0.19119535757936953, -0.6642473980922885, -0.7956126414236483, 0.0, -0.003200662815767399, 0.8094112179086745, -0.674998505114292, 0.0, 1.0364428767776015, -0.1200359124454588, -0.14885324560032057, 0.0, -0.768, 0.094, 1.484, 1.0],
        "\$.scene.children[0].name" => "Node_1x",
        "\$.scene.children[0].type" => "Group",
        "\$.scene.children[0].userData.originalName" => "Node 1.x",
        "\$.scene.children[1].children#" => 3.0,
        "\$.scene.children[1].children[0].children#" => 0.0,
        "\$.scene.children[1].children[0].matrix" => Float64[-0.2462505565907573, -1.1894758892884907, 0.09985683153902561, 0.0, 0.9470054170252434, -0.2567490252810983, -0.7229967446447951, 0.0, 0.726639537961228, -0.0684884037153529, 0.976098322431165, 0.0, -1.3629999999999995, 3.596000000000001, 2.0329999999999995, 1.0],
        "\$.scene.children[1].children[0].name" => "Node_7x",
        "\$.scene.children[1].children[0].type" => "Group",
        "\$.scene.children[1].children[0].userData.originalName" => "Node 7.x",
        "\$.scene.children[1].children[1].children#" => 0.0,
        "\$.scene.children[1].children[1].matrix" => Float64[0.11637628772606665, 0.665503629509479, 0.40988631678504, 0.0, 0.6860253818446788, 0.11160152840138739, -0.37597817522581434, 0.0, -0.37452776805299587, 0.41121202790164196, -0.5613189227070978, 0.0, 2.901577860482349, 0.7360730162209679, 0.4972219404996272, 1.0],
        "\$.scene.children[1].children[1].name" => "Node_8x",
        "\$.scene.children[1].children[1].type" => "Bone",
        "\$.scene.children[1].children[1].userData.originalName" => "Node 8.x",
        "\$.scene.children[1].children[2].children#" => 0.0,
        "\$.scene.children[1].children[2].matrix" => Float64[-0.1753830657162591, 1.1932817160562654, -0.4861410217181511, 0.0, -1.1249673068592194, 0.09741294630811222, 0.6449595669504223, 0.0, 0.6282538542414757, 0.5075460871967928, 1.0191700695238963, 0.0, -3.4139999999999997, -1.4439999999999982, 3.548000000000001, 1.0],
        "\$.scene.children[1].children[2].name" => "Node_9x",
        "\$.scene.children[1].children[2].type" => "Group",
        "\$.scene.children[1].children[2].userData.originalName" => "Node 9.x",
        "\$.scene.children[1].matrix" => Float64[0.15813467346021798, 0.7637755007077749, 0.24333131757154386, 0.0, 0.35833590868414505, -0.28921462383390917, 0.6749222165931453, 0.0, 0.7170484796302299, -0.02390829191062805, -0.3909470449827929, 0.0, -2.3083905551858686, 5.513623216403699, -3.233026152188593, 1.0],
        "\$.scene.children[1].name" => "Node_2x",
        "\$.scene.children[1].type" => "Group",
        "\$.scene.children[1].userData.originalName" => "Node 2.x",
        "\$.scene.children[2].children#" => 0.0,
        "\$.scene.children[2].matrix" => Float64[0.5136149866429076, -0.03792560433835578, 0.04970763495774699, 0.0, 0.04895107189631791, -0.01199065312857851, -0.5149461833429471, 0.0, 0.03889721066765146, 0.515875399408459, -0.008314699583012123, 0.0, -1.792, 0.472, 0.394, 1.0],
        "\$.scene.children[2].name" => "Node_3x",
        "\$.scene.children[2].type" => "Group",
        "\$.scene.children[2].userData.originalName" => "Node 3.x",
        "\$.scene.matrix" => Float64[1.0, 0.0, 0.0, 0.0, 0.0, 1.0, 0.0, 0.0, 0.0, 0.0, 1.0, 0.0, 0.0, 0.0, 0.0, 1.0],
        "\$.scene.name" => "",
        "\$.scene.type" => "Group",
    ],
    "transform_2.fbx" => Pair{String,Any}[
        "\$.animations#" => 0.0,
        "\$.scene.children#" => 3.0,
        "\$.scene.children[0].children#" => 3.0,
        "\$.scene.children[0].children[0].children#" => 0.0,
        "\$.scene.children[0].children[0].matrix" => Float64[-0.6444111052246285, -0.8892384070221865, 0.33723751194992735, 0.0, 0.9452306142911263, -0.5539055811207271, 0.3456406364079465, 0.0, -0.10494365057664698, 0.47136336218072183, 1.0423738137173697, 0.0, 2.1329999999999996, -3.66, 1.876, 1.0],
        "\$.scene.children[0].children[0].name" => "Node_4x",
        "\$.scene.children[0].children[0].type" => "Bone",
        "\$.scene.children[0].children[0].userData.originalName" => "Node 4.x",
        "\$.scene.children[0].children[1].children#" => 0.0,
        "\$.scene.children[0].children[1].matrix" => Float64[-0.316543042077175, 0.24290905964306772, -0.6821873127192901, 0.0, -0.5453292672141958, -0.569811709904142, 0.05014423152333027, 0.0, -0.47644551756887643, 0.4908091710418186, 0.3958407063315825, 0.0, -1.6943193220456774, 3.452840899275892, -3.144704203676143, 1.0],
        "\$.scene.children[0].children[1].name" => "Node_5x",
        "\$.scene.children[0].children[1].type" => "Group",
        "\$.scene.children[0].children[1].userData.originalName" => "Node 5.x",
        "\$.scene.children[0].children[2].children#" => 0.0,
        "\$.scene.children[0].children[2].matrix" => Float64[0.13029038695019696, 0.5561136604207537, -0.01203392371027882, 0.0, 0.33643791589631133, -0.06894368059558784, 0.456551312791176, 0.0, 0.44296359599156737, -0.11120777471665576, -0.3432184246611116, 0.0, -3.1959999999999997, 3.3049999999999993, 4.6, 1.0],
        "\$.scene.children[0].children[2].name" => "Node_6x",
        "\$.scene.children[0].children[2].type" => "Group",
        "\$.scene.children[0].children[2].userData.originalName" => "Node 6.x",
        "\$.scene.children[0].matrix" => Float64[-0.3417940445333088, -0.3435763861665087, 0.21147016122006373, 0.0, -0.07476721423579155, 0.32630106974232354, 0.4092981879468193, 0.0, -0.39645204740686724, 0.2346708542829566, -0.25950509696945384, 0.0, 0.7462447934823835, 1.0831246500054128, -1.0764999647900075, 1.0],
        "\$.scene.children[0].name" => "Node_1x",
        "\$.scene.children[0].type" => "Group",
        "\$.scene.children[0].userData.originalName" => "Node 1.x",
        "\$.scene.children[1].children#" => 3.0,
        "\$.scene.children[1].children[0].children#" => 0.0,
        "\$.scene.children[1].children[0].matrix" => Float64[1.5183918893578083, -0.5763129754640711, 1.1948149790931477, 0.0, 1.326120883342132, 0.6135760527707756, -1.3893024292252951, 0.0, 0.033509442214018116, 1.8321084005590849, 0.8411238526546027, 0.0, 2.8600562910920297, 2.9363499018331805, 4.491001983627784, 1.0],
        "\$.scene.children[1].children[0].name" => "Node_7x",
        "\$.scene.children[1].children[0].type" => "Group",
        "\$.scene.children[1].children[0].userData.originalName" => "Node 7.x",
        "\$.scene.children[1].children[1].children#" => 0.0,
        "\$.scene.children[1].children[1].matrix" => Float64[-0.25457171972828607, -0.31472739396165755, -0.8584252732529106, 0.0, 0.8559025396656951, 0.23132489357188313, -0.3386350232365489, 0.0, 0.32152468779713306, -0.8649794817559016, 0.2217801028787197, 0.0, 3.583000000000002, 0.5120000000000013, -0.9979999999999998, 1.0],
        "\$.scene.children[1].children[1].name" => "Node_8x",
        "\$.scene.children[1].children[1].type" => "Bone",
        "\$.scene.children[1].children[1].userData.originalName" => "Node 8.x",
        "\$.scene.children[1].children[2].children#" => 0.0,
        "\$.scene.children[1].children[2].matrix" => Float64[-1.238201100438456, 0.7626314594229004, -0.13498451844666715, 0.0, 0.7706879343788073, 1.1880958636878358, -0.3569843900502788, 0.0, -0.07660072404820639, -0.3738863517636592, -1.409720132965738, 0.0, -1.5702610983944414, 8.344564863133145, -1.2112647145693596, 1.0],
        "\$.scene.children[1].children[2].name" => "Node_9x",
        "\$.scene.children[1].children[2].type" => "Group",
        "\$.scene.children[1].children[2].userData.originalName" => "Node 9.x",
        "\$.scene.children[1].matrix" => Float64[0.511062924392133, 0.3568770616030815, 0.3747561736035546, 0.0, -0.3876225222489115, -0.0849674528544517, 0.6095228064982351, 0.0, 0.3428588732960244, -0.6280191352957673, 0.13049328774003574, 0.0, -3.767, -4.97, 1.752, 1.0],
        "\$.scene.children[1].name" => "Node_2x",
        "\$.scene.children[1].type" => "Group",
        "\$.scene.children[1].userData.originalName" => "Node 2.x",
        "\$.scene.children[2].children#" => 0.0,
        "\$.scene.children[2].matrix" => Float64[0.2778839534449594, 0.11906563613996791, 0.9820670188919317, 0.0, -0.6487364407748775, -0.7481754855671366, 0.2742739872718966, 0.0, 0.7468422093825745, -0.6941963439646348, -0.1271609106509977, 0.0, 4.706339603434785, 1.651224925193584, -3.0629996440545897, 1.0],
        "\$.scene.children[2].name" => "Node_3x",
        "\$.scene.children[2].type" => "Group",
        "\$.scene.children[2].userData.originalName" => "Node 3.x",
        "\$.scene.matrix" => Float64[1.0, 0.0, 0.0, 0.0, 0.0, 1.0, 0.0, 0.0, 0.0, 0.0, 1.0, 0.0, 0.0, 0.0, 0.0, 1.0],
        "\$.scene.name" => "",
        "\$.scene.type" => "Group",
    ],
    "transform_ascii.fbx" => Pair{String,Any}[
        "\$.animations#" => 0.0,
        "\$.scene.children#" => 3.0,
        "\$.scene.children[0].children#" => 3.0,
        "\$.scene.children[0].children[0].children#" => 0.0,
        "\$.scene.children[0].children[0].matrix" => Float64[-0.33382888229353963, 0.8405846570350942, 0.117759931862508, 0.0, -0.6935361015234438, -0.3430813446662577, 0.4829022226849652, 0.0, 0.48934409476229845, 0.08720272442767467, 0.7647416110177879, 0.0, 3.4824533172670034, -2.1378175988133727, 4.519320490093964, 1.0],
        "\$.scene.children[0].children[0].name" => "Node_4x",
        "\$.scene.children[0].children[0].type" => "Bone",
        "\$.scene.children[0].children[0].userData.originalName" => "Node 4.x",
        "\$.scene.children[0].children[1].children#" => 0.0,
        "\$.scene.children[0].children[1].matrix" => Float64[0.0347272146134442, -0.5753236587501748, -0.03710382013379845, 0.0, 0.27326829188822493, -0.016303635249920265, 0.508565253774918, 0.0, -0.5076400756783301, -0.04813381743605054, 0.27122808557623457, 0.0, 4.158000000000001, 3.4950000000000006, 3.221000000000001, 1.0],
        "\$.scene.children[0].children[1].name" => "Node_5x",
        "\$.scene.children[0].children[1].type" => "Group",
        "\$.scene.children[0].children[1].userData.originalName" => "Node 5.x",
        "\$.scene.children[0].children[2].children#" => 0.0,
        "\$.scene.children[0].children[2].matrix" => Float64[0.5108203745839038, -0.05684271673580305, -0.28344531249174054, 0.0, -0.28723434050558355, -0.034716439032628575, -0.5106867897299705, 0.0, 0.03269209772666224, 0.5831581853360833, -0.058030615464971, 0.0, -4.461551800312693, -0.8213225486806919, -5.831905608267188, 1.0],
        "\$.scene.children[0].children[2].name" => "Node_6x",
        "\$.scene.children[0].children[2].type" => "Group",
        "\$.scene.children[0].children[2].userData.originalName" => "Node 6.x",
        "\$.scene.children[0].matrix" => Float64[0.9145800893033184, -0.4014732179481685, -0.0977043307017512, 0.0, 0.1093761053852084, 0.46407859002256147, -0.8830920396940716, 0.0, 0.39845168908952877, 0.7941246364838547, 0.4666754052965377, 0.0, -3.868, -1.752, 2.344, 1.0],
        "\$.scene.children[0].name" => "Node_1x",
        "\$.scene.children[0].type" => "Group",
        "\$.scene.children[0].userData.originalName" => "Node 1.x",
        "\$.scene.children[1].children#" => 3.0,
        "\$.scene.children[1].children[0].children#" => 0.0,
        "\$.scene.children[1].children[0].matrix" => Float64[0.023368998170986463, 0.6966278263784683, -0.15522744342140501, 0.0, -0.7024647402310855, -0.005014557117240046, -0.1282581018900617, 0.0, -0.12621084108747535, 0.1568965375130343, 0.6851177255478532, 0.0, -1.854999999999999, -2.027, -3.075, 1.0],
        "\$.scene.children[1].children[0].name" => "Node_7x",
        "\$.scene.children[1].children[0].type" => "Group",
        "\$.scene.children[1].children[0].userData.originalName" => "Node 7.x",
        "\$.scene.children[1].children[1].children#" => 0.0,
        "\$.scene.children[1].children[1].matrix" => Float64[-0.12475561841518279, -0.6630898916837074, -0.38077386660519624, 0.0, 0.725297793311552, 0.01954204921818132, -0.2716654663340278, 0.0, 0.24211578420246785, -0.4002134557058027, 0.6176164207505984, 0.0, -1.8075577411030328, 1.3813749583898143, -3.3360094128159994, 1.0],
        "\$.scene.children[1].children[1].name" => "Node_8x",
        "\$.scene.children[1].children[1].type" => "Bone",
        "\$.scene.children[1].children[1].userData.originalName" => "Node 8.x",
        "\$.scene.children[1].children[2].children#" => 0.0,
        "\$.scene.children[1].children[2].matrix" => Float64[-0.06510390705532844, 0.7564994292361361, -0.4005189412714441, 0.0, -0.026907035298544824, 0.3996685861848681, 0.7592669887029848, 0.0, 0.8555599454177609, 0.07013531384442552, -0.00659886462733682, 0.0, 1.065, 1.311, -0.671, 1.0],
        "\$.scene.children[1].children[2].name" => "Node_9x",
        "\$.scene.children[1].children[2].type" => "Group",
        "\$.scene.children[1].children[2].userData.originalName" => "Node 9.x",
        "\$.scene.children[1].matrix" => Float64[1.094921800354042, -0.23603963374649248, -0.5694851618689238, 0.0, 0.6086343590031598, 0.22949517665875166, 1.0750711549054652, 0.0, -0.0979401619810052, -1.2126413576856845, 0.3143095122326787, 0.0, -1.2455574436864023, -1.5559190748978775, 4.361873094550855, 1.0],
        "\$.scene.children[1].name" => "Node_2x",
        "\$.scene.children[1].type" => "Group",
        "\$.scene.children[1].userData.originalName" => "Node 2.x",
        "\$.scene.children[2].children#" => 0.0,
        "\$.scene.children[2].matrix" => Float64[-0.5057931149237392, 0.12100078394275311, 0.13652388206422847, 0.0, 0.16635717916040504, 0.1407884228729233, 0.49153895483435994, 0.0, 0.07486821108081239, 0.5046226961434663, -0.16987442626647725, 0.0, 1.423, -2.163, -2.295, 1.0],
        "\$.scene.children[2].name" => "Node_3x",
        "\$.scene.children[2].type" => "Group",
        "\$.scene.children[2].userData.originalName" => "Node 3.x",
        "\$.scene.matrix" => Float64[1.0, 0.0, 0.0, 0.0, 0.0, 1.0, 0.0, 0.0, 0.0, 0.0, 1.0, 0.0, 0.0, 0.0, 0.0, 1.0],
        "\$.scene.name" => "",
        "\$.scene.type" => "Group",
    ],
    "transform_shear.fbx" => Pair{String,Any}[
        "\$.animations#" => 0.0,
        "\$.scene.children#" => 3.0,
        "\$.scene.children[0].children#" => 3.0,
        "\$.scene.children[0].children[0].children#" => 0.0,
        "\$.scene.children[0].children[0].matrix" => Float64[1.0010596008797574, -0.49201542913801033, -0.814527131498383, 0.0, 0.9787932549645058, 0.18406244965527405, 1.0917608335125164, 0.0, -0.10948085302210274, -0.5343919398185593, 0.1882469160792406, 0.0, 2.0173181557970454, 5.948704141162461, -0.10438240754644101, 1.0],
        "\$.scene.children[0].children[0].name" => "Node_4x",
        "\$.scene.children[0].children[0].type" => "Bone",
        "\$.scene.children[0].children[0].userData.originalName" => "Node 4.x",
        "\$.scene.children[0].children[1].children#" => 0.0,
        "\$.scene.children[0].children[1].matrix" => Float64[-0.440754829619999, -0.6042703113002842, 0.5494056317656315, 0.0, 0.4782462179357621, -0.06583374439841151, 0.3099855420429279, 0.0, -0.3389924711363225, 0.8776902080500866, 0.6890004606286115, 0.0, 1.706, -3.0500000000000007, 0.973000000000001, 1.0],
        "\$.scene.children[0].children[1].name" => "Node_5x",
        "\$.scene.children[0].children[1].type" => "Group",
        "\$.scene.children[0].children[1].userData.originalName" => "Node 5.x",
        "\$.scene.children[0].children[2].children#" => 0.0,
        "\$.scene.children[0].children[2].matrix" => Float64[-0.24320200590790605, 0.021692064717257164, 0.6802868379695453, 0.0, -0.3745544950373121, -0.731894617382226, -0.11119145435668834, 0.0, 1.1402369382077033, -0.6476656876134106, 0.4326529924973667, 0.0, 0.10773312086917608, -3.721422232789135, -3.7002778992021623, 1.0],
        "\$.scene.children[0].children[2].name" => "Node_6x",
        "\$.scene.children[0].children[2].type" => "Group",
        "\$.scene.children[0].children[2].userData.originalName" => "Node 6.x",
        "\$.scene.children[0].matrix" => Float64[0.9145800893033184, -0.4014732179481684, -0.09770433070175123, 0.0, 0.10727418347719767, 0.45516021656273015, -0.8661213265891788, 0.0, 0.41830541563911305, 0.8336936327028566, 0.4899285276646351, 0.0, -3.868, -1.752, 2.344, 1.0],
        "\$.scene.children[0].name" => "Node_1x",
        "\$.scene.children[0].type" => "Group",
        "\$.scene.children[0].userData.originalName" => "Node 1.x",
        "\$.scene.children[1].children#" => 3.0,
        "\$.scene.children[1].children[0].children#" => 0.0,
        "\$.scene.children[1].children[0].matrix" => Float64[0.3103331585532623, 0.686012482564873, 0.26793433885511997, 0.0, -0.3885285500309715, 0.43987819986237175, -0.6762427114372098, 0.0, -0.433237935493871, 0.07875872217030908, 0.3001430527749614, 0.0, -1.1820000000000004, -0.2649999999999999, -3.8610000000000007, 1.0],
        "\$.scene.children[1].children[0].name" => "Node_7x",
        "\$.scene.children[1].children[0].type" => "Group",
        "\$.scene.children[1].children[0].userData.originalName" => "Node 7.x",
        "\$.scene.children[1].children[1].children#" => 0.0,
        "\$.scene.children[1].children[1].matrix" => Float64[0.2786560419884359, 0.08391073891492731, -0.5590682134411933, 0.0, 0.40228145712722435, 0.31372943872935966, 0.1298903077387595, 0.0, 0.6379568365915725, -1.256663199583244, 0.3087674107126099, 0.0, 3.9074949304706017, 6.79212950971466, 5.1433428243826, 1.0],
        "\$.scene.children[1].children[1].name" => "Node_8x",
        "\$.scene.children[1].children[1].type" => "Bone",
        "\$.scene.children[1].children[1].userData.originalName" => "Node 8.x",
        "\$.scene.children[1].children[2].children#" => 0.0,
        "\$.scene.children[1].children[2].matrix" => Float64[0.652974000236576, -0.1503752215778279, 1.159487230109328, 0.0, 0.5927966257370322, -0.9696549429960001, -0.43422460167244253, 0.0, 0.7287776160347538, 0.5434988211129369, -0.25045153211473564, 0.0, -0.12800000000000056, 4.139000000000001, 4.575, 1.0],
        "\$.scene.children[1].children[2].name" => "Node_9x",
        "\$.scene.children[1].children[2].type" => "Group",
        "\$.scene.children[1].children[2].userData.originalName" => "Node 9.x",
        "\$.scene.children[1].matrix" => Float64[0.45219866131800995, -0.2213956782660192, -1.257293547754658, 0.0, 0.7036603661555402, 0.012262606529620596, 0.25091943569705044, 0.0, -0.05025259512894944, -1.2498083701004077, 0.2020037532280575, 0.0, 0.04927661253021798, 4.5418735296078045, 3.2679350169163106, 1.0],
        "\$.scene.children[1].name" => "Node_2x",
        "\$.scene.children[1].type" => "Group",
        "\$.scene.children[1].userData.originalName" => "Node 2.x",
        "\$.scene.children[2].children#" => 0.0,
        "\$.scene.children[2].matrix" => Float64[-0.35986613869711215, 0.973836930526767, -0.086085429345625, 0.0, -0.7320440457924537, -0.17400142702607482, 1.0918090230558737, 0.0, 0.924811817876911, 0.4022297662654283, 0.684177839075808, 0.0, -4.861, -0.396, -4.623, 1.0],
        "\$.scene.children[2].name" => "Node_3x",
        "\$.scene.children[2].type" => "Group",
        "\$.scene.children[2].userData.originalName" => "Node 3.x",
        "\$.scene.matrix" => Float64[1.0, 0.0, 0.0, 0.0, 0.0, 1.0, 0.0, 0.0, 0.0, 0.0, 1.0, 0.0, 0.0, 0.0, 0.0, 1.0],
        "\$.scene.name" => "",
        "\$.scene.type" => "Group",
    ],
    "camlight.fbx" => Pair{String,Any}[
        "\$.animations#" => 0.0,
        "\$.scene.children#" => 10.0,
        "\$.scene.children[0].aspect" => 1.7777777777777777,
        "\$.scene.children[0].children#" => 0.0,
        "\$.scene.children[0].far" => 4.0,
        "\$.scene.children[0].fov" => 31.41727565803149,
        "\$.scene.children[0].matrix" => Float64[0.7025020303029255, 0.22624666958077577, 0.6747616926914827, 0.0, -0.44096961052988237, 0.8825641192593856, 0.16317591116653485, 0.0, -0.5586024525629937, -0.4121808097176678, 0.7197709914209494, 0.0, 1.0, 2.0, 3.0, 1.0],
        "\$.scene.children[0].name" => "Cam",
        "\$.scene.children[0].near" => 0.01,
        "\$.scene.children[0].type" => "PerspectiveCamera",
        "\$.scene.children[0].userData.originalName" => "Cam",
        "\$.scene.children[1].children#" => 0.0,
        "\$.scene.children[1].matrix" => Float64[1.0, 0.0, 0.0, 0.0, 0.0, 1.0, 0.0, 0.0, 0.0, 0.0, 1.0, 0.0, 0.0, 0.0, 0.0, 1.0],
        "\$.scene.children[1].name" => "OrthoCam",
        "\$.scene.children[1].type" => "Object3D",
        "\$.scene.children[1].userData.originalName" => "OrthoCam",
        "\$.scene.children[2].castShadow" => false,
        "\$.scene.children[2].children#" => 1.0,
        "\$.scene.children[2].children[0].children#" => 0.0,
        "\$.scene.children[2].children[0].matrix" => Float64[0.9999999999999998, 5.5511151231257815e-17, -7.703719777548942e-34, 0.0, -5.551115123125783e-17, 1.0, -2.7755575615628914e-17, 0.0, -7.703719777548943e-34, 2.7755575615628914e-17, 1.0, 0.0, 4.0, 0.0, -1.9999999999999998, 1.0],
        "\$.scene.children[2].children[0].name" => "Target",
        "\$.scene.children[2].children[0].type" => "Group",
        "\$.scene.children[2].children[0].userData.originalName" => "Target",
        "\$.scene.children[2].color" => Float64[1.0, 1.0, 1.0],
        "\$.scene.children[2].intensity" => 0.8,
        "\$.scene.children[2].matrix" => Float64[0.8660254037844386, -2.7755575615628914e-17, -0.4999999999999999, 0.0, -0.35355339059327373, 0.7071067811865476, -0.6123724356957945, 0.0, 0.35355339059327373, 0.7071067811865475, 0.6123724356957946, 0.0, -0.3535533905932737, 0.7071067811865476, -0.6123724356957945, 1.0],
        "\$.scene.children[2].name" => "Sun",
        "\$.scene.children[2].target" => Float64[4.0, -2.0, -4.440892098500626e-16],
        "\$.scene.children[2].type" => "DirectionalLight",
        "\$.scene.children[2].userData.originalName" => "Sun",
        "\$.scene.children[3].angle" => 0.8726646259971648,
        "\$.scene.children[3].castShadow" => false,
        "\$.scene.children[3].children#" => 0.0,
        "\$.scene.children[3].color" => Float64[1.0, 1.0, 1.0],
        "\$.scene.children[3].decay" => 1.0,
        "\$.scene.children[3].distance" => 0.0,
        "\$.scene.children[3].intensity" => 1.0,
        "\$.scene.children[3].matrix" => Float64[1.0, 0.0, 0.0, 0.0, 0.0, 1.0, 0.0, 0.0, 0.0, 0.0, 1.0, 0.0, 2.0, 5.0, 1.0, 1.0],
        "\$.scene.children[3].name" => "Spot",
        "\$.scene.children[3].penumbra" => 0.4,
        "\$.scene.children[3].target" => Float64[0.0, 0.0, 0.0],
        "\$.scene.children[3].type" => "SpotLight",
        "\$.scene.children[3].userData.originalName" => "Spot",
        "\$.scene.children[4].angle" => 0.6981317007977318,
        "\$.scene.children[4].castShadow" => false,
        "\$.scene.children[4].children#" => 0.0,
        "\$.scene.children[4].color" => Float64[1.0, 1.0, 1.0],
        "\$.scene.children[4].decay" => 1.0,
        "\$.scene.children[4].distance" => 0.0,
        "\$.scene.children[4].intensity" => 0.0,
        "\$.scene.children[4].matrix" => Float64[1.0, 0.0, 0.0, 0.0, 0.0, 1.0, 0.0, 0.0, 0.0, 0.0, 1.0, 0.0, 0.0, 1.0, 0.0, 1.0],
        "\$.scene.children[4].name" => "Spot2",
        "\$.scene.children[4].penumbra" => 0.0,
        "\$.scene.children[4].target" => Float64[0.0, 0.0, 0.0],
        "\$.scene.children[4].type" => "SpotLight",
        "\$.scene.children[4].userData.originalName" => "Spot2",
        "\$.scene.children[5].castShadow" => false,
        "\$.scene.children[5].children#" => 0.0,
        "\$.scene.children[5].color" => Float64[1.0, 1.0, 1.0],
        "\$.scene.children[5].decay" => 2.0,
        "\$.scene.children[5].distance" => 0.0,
        "\$.scene.children[5].intensity" => 0.5,
        "\$.scene.children[5].matrix" => Float64[1.0, 0.0, 0.0, 0.0, 0.0, 1.0, 0.0, 0.0, 0.0, 0.0, 1.0, 0.0, 0.0, 0.0, 0.0, 1.0],
        "\$.scene.children[5].name" => "Odd",
        "\$.scene.children[5].type" => "PointLight",
        "\$.scene.children[5].userData.originalName" => "Odd",
        "\$.scene.children[6].children#" => 0.0,
        "\$.scene.children[6].matrix" => Float64[1.0, 0.0, 0.0, 0.0, 0.0, 1.0, 0.0, 0.0, 0.0, 0.0, 1.0, 0.0, 0.0, 0.0, 0.0, 1.0],
        "\$.scene.children[6].name" => "Bare",
        "\$.scene.children[6].type" => "Object3D",
        "\$.scene.children[6].userData.originalName" => "Bare",
        "\$.scene.children[7].children#" => 3.0,
        "\$.scene.children[7].children[0].aspect" => 1.0,
        "\$.scene.children[7].children[0].children#" => 0.0,
        "\$.scene.children[7].children[0].far" => 1000.0,
        "\$.scene.children[7].children[0].fov" => 30.0,
        "\$.scene.children[7].children[0].matrix" => Float64[1.0, 0.0, 0.0, 0.0, 0.0, 1.0, 0.0, 0.0, 0.0, 0.0, 1.0, 0.0, -1.0, 0.0, 0.0, 1.0],
        "\$.scene.children[7].children[0].name" => "Cam2",
        "\$.scene.children[7].children[0].near" => 1.0,
        "\$.scene.children[7].children[0].type" => "PerspectiveCamera",
        "\$.scene.children[7].children[0].userData.originalName" => "Cam2",
        "\$.scene.children[7].children[1].castShadow" => true,
        "\$.scene.children[7].children[1].children#" => 0.0,
        "\$.scene.children[7].children[1].color" => Float64[1.0, 0.2140411404715882, 0.050876088164650994],
        "\$.scene.children[7].children[1].decay" => 1.0,
        "\$.scene.children[7].children[1].distance" => 20.0,
        "\$.scene.children[7].children[1].intensity" => 1.5,
        "\$.scene.children[7].children[1].matrix" => Float64[1.0, 0.0, 0.0, 0.0, 0.0, 1.0, 0.0, 0.0, 0.0, 0.0, 1.0, 0.0, 0.0, 5.0, 0.0, 1.0],
        "\$.scene.children[7].children[1].name" => "Point",
        "\$.scene.children[7].children[1].type" => "PointLight",
        "\$.scene.children[7].children[1].userData.originalName" => "Point",
        "\$.scene.children[7].children[2].children#" => 1.0,
        "\$.scene.children[7].children[2].children[0].children#" => 0.0,
        "\$.scene.children[7].children[2].children[0].matrix" => Float64[2.220446049250313e-16, 1.0, 0.0, 0.0, -1.0, 2.220446049250313e-16, 0.0, 0.0, 0.0, 0.0, 1.0, 0.0, 0.0, 2.0, 0.0, 1.0],
        "\$.scene.children[7].children[2].children[0].name" => "Bone_B",
        "\$.scene.children[7].children[2].children[0].type" => "Bone",
        "\$.scene.children[7].children[2].children[0].userData.originalName" => "Bone B",
        "\$.scene.children[7].children[2].matrix" => Float64[0.5, 0.0, 0.0, 0.0, 0.0, 0.5, 0.0, 0.0, 0.0, 0.0, 0.5, 0.0, 1.5, 2.0, 2.5, 1.0],
        "\$.scene.children[7].children[2].name" => "Bone_A",
        "\$.scene.children[7].children[2].type" => "Bone",
        "\$.scene.children[7].children[2].userData.originalName" => "Bone A",
        "\$.scene.children[7].matrix" => Float64[2.0, 0.0, 0.0, 0.0, 0.0, 2.0, 0.0, 0.0, 0.0, 0.0, 2.0, 0.0, 0.0, 0.0, 0.0, 1.0],
        "\$.scene.children[7].name" => "Group1_abc",
        "\$.scene.children[7].type" => "Group",
        "\$.scene.children[7].userData.originalName" => "Group[1]: a.b/c",
        "\$.scene.children[8].children#" => 0.0,
        "\$.scene.children[8].matrix" => Float64[1.0, 0.0, 0.0, 0.0, 0.0, 1.0, 0.0, 0.0, 0.0, 0.0, 1.0, 0.0, 0.0, 0.0, 0.0, 1.0],
        "\$.scene.children[8].name" => "Root",
        "\$.scene.children[8].type" => "Bone",
        "\$.scene.children[8].userData.originalName" => "Root",
        "\$.scene.children[9].castShadow" => false,
        "\$.scene.children[9].children#" => 0.0,
        "\$.scene.children[9].color" => Float64[0.033104766565152086, 0.13286832154414627, 0.31854677811435356],
        "\$.scene.children[9].intensity" => 1.0,
        "\$.scene.children[9].matrix" => Float64[1.0, 0.0, 0.0, 0.0, 0.0, 1.0, 0.0, 0.0, 0.0, 0.0, 1.0, 0.0, 0.0, 0.0, 0.0, 1.0],
        "\$.scene.children[9].name" => "",
        "\$.scene.children[9].type" => "AmbientLight",
        "\$.scene.matrix" => Float64[1.0, 0.0, 0.0, 0.0, 0.0, 2.220446049250313e-16, -1.0, 0.0, 0.0, 1.0, 2.220446049250313e-16, 0.0, 0.0, 0.0, 0.0, 1.0],
        "\$.scene.name" => "",
        "\$.scene.type" => "Group",
        "\$.scene.userData.unitScaleFactor" => 2.54,
    ],
    "single_up1.fbx" => Pair{String,Any}[
        "\$.animations#" => 0.0,
        "\$.scene.children#" => 1.0,
        "\$.scene.children[0].children#" => 0.0,
        "\$.scene.children[0].matrix" => Float64[1.0, 0.0, 0.0, 0.0, 0.0, 1.0, 0.0, 0.0, 0.0, 0.0, 1.0, 0.0, 0.0, 0.0, 0.0, 1.0],
        "\$.scene.children[0].name" => "Kid",
        "\$.scene.children[0].type" => "Group",
        "\$.scene.children[0].userData.originalName" => "Kid",
        "\$.scene.matrix" => Float64[2.220446049250313e-16, 0.0, -1.0, 0.0, 0.0, 1.0, 0.0, 0.0, 1.0, 0.0, 2.220446049250313e-16, 0.0, 0.0, 0.0, 0.0, 1.0],
        "\$.scene.name" => "Only",
        "\$.scene.type" => "Group",
        "\$.scene.userData.originalName" => "Only",
        "\$.scene.userData.unitScaleFactor" => 100.0,
    ],
    "single_up2.fbx" => Pair{String,Any}[
        "\$.animations#" => 0.0,
        "\$.scene.children#" => 1.0,
        "\$.scene.children[0].children#" => 0.0,
        "\$.scene.children[0].matrix" => Float64[1.0, 0.0, 0.0, 0.0, 0.0, 1.0, 0.0, 0.0, 0.0, 0.0, 1.0, 0.0, 0.0, 0.0, 0.0, 1.0],
        "\$.scene.children[0].name" => "Kid",
        "\$.scene.children[0].type" => "Group",
        "\$.scene.children[0].userData.originalName" => "Kid",
        "\$.scene.matrix" => Float64[1.0, 0.0, 0.0, 0.0, 0.0, 2.220446049250313e-16, -1.0, 0.0, 0.0, 1.0, 2.220446049250313e-16, 0.0, 0.0, 0.0, 0.0, 1.0],
        "\$.scene.name" => "Only",
        "\$.scene.type" => "Group",
        "\$.scene.userData.originalName" => "Only",
        "\$.scene.userData.unitScaleFactor" => 100.0,
    ],
    "twoparents.fbx" => Pair{String,Any}[
        "\$.animations#" => 0.0,
        "\$.scene.children#" => 2.0,
        "\$.scene.children[0].children#" => 0.0,
        "\$.scene.children[0].matrix" => Float64[1.0, 0.0, 0.0, 0.0, 0.0, 1.0, 0.0, 0.0, 0.0, 0.0, 1.0, 0.0, 0.0, 0.0, 0.0, 1.0],
        "\$.scene.children[0].name" => "A",
        "\$.scene.children[0].type" => "Group",
        "\$.scene.children[0].userData.originalName" => "A",
        "\$.scene.children[1].children#" => 1.0,
        "\$.scene.children[1].children[0].children#" => 0.0,
        "\$.scene.children[1].children[0].matrix" => Float64[1.0, 0.0, 0.0, 0.0, 0.0, 1.0, 0.0, 0.0, 0.0, 0.0, 1.0, 0.0, 0.0, 0.0, 0.0, 1.0],
        "\$.scene.children[1].children[0].name" => "C",
        "\$.scene.children[1].children[0].type" => "Group",
        "\$.scene.children[1].children[0].userData.originalName" => "C",
        "\$.scene.children[1].matrix" => Float64[1.0, 0.0, 0.0, 0.0, 0.0, 1.0, 0.0, 0.0, 0.0, 0.0, 1.0, 0.0, 0.0, 0.0, 0.0, 1.0],
        "\$.scene.children[1].name" => "B",
        "\$.scene.children[1].type" => "Group",
        "\$.scene.children[1].userData.originalName" => "B",
        "\$.scene.matrix" => Float64[1.0, 0.0, 0.0, 0.0, 0.0, 1.0, 0.0, 0.0, 0.0, 0.0, 1.0, 0.0, 0.0, 0.0, 0.0, 1.0],
        "\$.scene.name" => "",
        "\$.scene.type" => "Group",
    ],
    "zeroscale.fbx" => Pair{String,Any}[
        "\$.animations#" => 0.0,
        "\$.scene.children#" => 0.0,
        "\$.scene.matrix" => Float64[1.0, 0.0, 0.0, 0.0, 0.0, 1.0, 0.0, 0.0, 0.0, 0.0, 1.0, 0.0, 0.0, 0.0, 0.0, 1.0],
        "\$.scene.name" => "A",
        "\$.scene.type" => "Group",
        "\$.scene.userData.originalName" => "A",
    ],
    "inf_scale_parent.fbx" => Pair{String,Any}[
        "\$.animations#" => 0.0,
        "\$.scene.children#" => 1.0,
        "\$.scene.children[0].children#" => 0.0,
        "\$.scene.children[0].matrix" => Float64[1.0, 0.0, 0.0, 0.0, 0.0, 1.0, 0.0, 0.0, 0.0, 0.0, 1.0, 0.0, 1.0, 2.0, 3.0, 1.0],
        "\$.scene.children[0].name" => "B",
        "\$.scene.children[0].type" => "Group",
        "\$.scene.children[0].userData.originalName" => "B",
        "\$.scene.matrix" => Float64[1.0, 0.0, 0.0, 0.0, 0.0, 1.0, 0.0, 0.0, 0.0, 0.0, 1.0, 0.0, 0.0, 0.0, 0.0, 1.0],
        "\$.scene.name" => "A",
        "\$.scene.type" => "Group",
        "\$.scene.userData.originalName" => "A",
    ],
    "upaxis_string.fbx" => Pair{String,Any}[
        "\$.animations#" => 0.0,
        "\$.scene.children#" => 0.0,
        "\$.scene.matrix" => Float64[1.0, 0.0, 0.0, 0.0, 0.0, 1.0, 0.0, 0.0, 0.0, 0.0, 1.0, 0.0, 0.0, 0.0, 0.0, 1.0],
        "\$.scene.name" => "A",
        "\$.scene.type" => "Group",
        "\$.scene.userData.originalName" => "A",
    ],
)


# Oracle: three.js r186 BinaryParser/TextParser (FBXLoader.js:3452-4348) run
# under Node on the same bytes; each hash is SHA-256 of JSON.stringify(FBXTree).
@testset "FBX binary and ASCII readers build three.js's FBXTree" begin
    sample = fbx_sample_nodes()
    sha_binary = "c87e7cc69d4cb5f7a6d5f811a83bf9070d60bf7d5ed00868213f6aad64612bd6"
    sha_ascii = "bb37c520a6e9dedd3a6e1f186cc70ec4494721dbb37723b46a60ffd3f56400ac"
    for version in (6400, 7400, 7500, 7700)   # 32-bit node headers below 7500, 64-bit from 7500
        @test fbx_tree_sha(fbx_binary(sample; version)) == sha_binary
    end
    @test fbx_tree_sha(fbx_ascii(sample)) == sha_ascii
    @test fbx_tree_sha(fbx_ascii(sample; wrap=2)) == sha_ascii       # array continuation lines
    @test fbx_tree_sha(codeunits(replace(String(fbx_ascii(sample; wrap=3)), "\n" => "\r\n"))) == sha_ascii
    @test fbx_tree_sha(codeunits(FBX_ASCII_EDGES)) == "745abcd97cc1bc6cfa589f761325f5c10bd680e2aef11b6673752900e97e99de"
    @test fbx_tree_sha(fbx_binary(fbx_dups_nodes())) == "52d0117b1d1ca8af340704ec1a89c82c384d6ed468c194ed96d250e7fab08d6d"
    @test fbx_tree_sha(fbx_binary([FNode("", Int32(1), Int32(2)), FNode("Objects"; children=[FNode("", Int32(3), Int32(4))])])) ==
          "79c6ce9226526cc0b087c9136fb97a61598334175aa32b139c040b795ef34127"
    @test fbx_tree_sha(fbx_binary([FNode("Objects"; children=[FA("Z", FZ(Float64[1, 2, 3]))])])) ==
          "780c0cea3203d500dac173d833559de18c01f445a0784ab7ada8f3145486dbd4"
    bom = "﻿; c\nFBXHeaderExtension:  {\n\tFBXVersion: 7400\n}\nObjects:  {\n\tModel: 1, \"Model::Ünï\", \"Null\" {\n\t}\n}\n"
    @test fbx_tree_sha(codeunits(bom)) == "76e049af7668cc6d341395eb73f74df7ef367c3087ca24e9499df712fd112650"
    # endOfContent (FBXLoader.js:3815-3835) stops 176 bytes before the end of a short file.
    @test fbx_tree_sha(fbx_binary(sample)[1:300]) == "29952ae7665e90971162544922289696723e50fd434bfcc65065ee01484fcf46"

    # Readable spot checks of the same trees (values printed by three.js).
    t = Diff3D._fbx_parse_tree(fbx_binary(sample))
    models = Diff3D._fbx_get(Diff3D._fbx_get(t, "Objects"), "Model")
    @test Diff3D._fbx_keys(models) == ["7", "1001", "5000000000"]      # array-index keys first
    cube = Diff3D._fbx_get(models, "1001")
    @test Diff3D._fbx_get(Diff3D._fbx_get(cube, "Lcl_Translation"), "value") == Any[1.0, 2.0, 3.0]
    @test Diff3D._fbx_get(cube, "Flt") === 0.10000000149011612        # an F property as a double
    @test Diff3D._fbx_get(cube, "Short") === Int64(-7)
    @test Diff3D._fbx_get(cube, "attrName") == "Cube"                  # "Cube\0\1Model" up to the NUL
    e = Diff3D._fbx_parse_tree(Vector{UInt8}(codeunits(FBX_ASCII_EDGES)))
    a = Diff3D._fbx_get(Diff3D._fbx_get(Diff3D._fbx_get(e, "Objects"), "Model"), "12")
    @test Diff3D._fbx_get(a, "attrName") == "A::B"
    @test Diff3D._fbx_get(Diff3D._fbx_get(a, "Number_of things"), "value") === 2.5
    @test Diff3D._fbx_get(Diff3D._fbx_get(a, "Vec"), "value") == "1,2,3"   # "Vector" stays text in ASCII
    @test isnan(Diff3D._fbx_get(Diff3D._fbx_get(a, "Nan"), "value"))
    @test Diff3D._fbx_get(a, "Empty") == "value with nbsp"
    geo = Diff3D._fbx_get(Diff3D._fbx_get(Diff3D._fbx_get(e, "Objects"), "Geometry"), "5")
    @test Diff3D._fbx_get(Diff3D._fbx_get(geo, "Vertices"), "a") == [150.0, -0.25, 0.5]
end

@testset "FBX readers reject what three.js cannot read" begin
    sample = fbx_binary(fbx_sample_nodes())
    rejects(bytes) = (try Diff3D._fbx_parse_tree(Vector{UInt8}(bytes)); false catch err; err isa ArgumentError end)
    # three.js: RangeError, unknown property type, unknown/unsupported format or version.
    @test rejects(sample[1:25])                                          # header cut before the version
    @test rejects(sample[1:20])                                          # short magic, not ASCII either
    v61 = copy(sample); v61[24:27] .= reinterpret(UInt8, [htol(UInt32(6100))])
    @test rejects(v61)                                                   # binary FileVersion < 6400
    beyond = copy(sample); beyond[28:31] .= reinterpret(UInt8, [htol(UInt32(length(sample) + 100))])
    @test rejects(beyond)                                                # end offset beyond the file
    badtype = copy(sample); badtype[60] = UInt8('Q')
    @test rejects(badtype)
    z = fbx_binary([FNode("Objects"; children=[FA("Z", FZ(Float64[1, 2, 3]))])])
    k = findfirst(i -> z[i] == 0x78 && z[i + 1] == 0x01, 1:(length(z) - 1))
    zb = copy(z); zb[k] = 0x79
    @test rejects(zb)                                                    # fflate: invalid zlib data
    al = fbx_binary([FNode("Objects"; children=[FA("A", Float64[1, 2])])])
    j = findfirst(i -> al[i] == UInt8('d') && al[i + 1] == 0x02, 1:(length(al) - 1))
    alb = copy(al); alb[(j + 1):(j + 4)] .= reinterpret(UInt8, [htol(UInt32(1000))])
    @test rejects(alb)                                                   # array longer than the data
    @test rejects(fbx_binary([FNode("Objects"; children=[FNode("Single", Int32(5)), FNode("Single", Int32(6), Int32(7))])]))
    head = "; FBX 7.4.0 project file\n"
    @test rejects(codeunits(head * "FBXHeaderExtension:  {\n\tFBXVersion: 6100\n}\n"))
    @test rejects(codeunits("FBXHeaderExtension:  {\n\tFBXVersion: 7400\n}\n"))   # isFbxFormatASCII: 'd' at offset 6
    @test rejects(codeunits(head * "Objects:  {\n}\n"))                  # no FBXVersion
    @test rejects(codeunits(head * "FBXHeaderExtension:  {\n\tFBXVersion: 7400\n}\nFoo: 1\n"))
    @test rejects(codeunits(head * "FBXHeaderExtension:  {\n\tFBXVersion: 7400\n}\nObjects:  {\n\tVideo: 1, \"Video::V\", \"Clip\" {\n\t\tContent: ,"))
    @test rejects(codeunits(head * "FBXHeaderExtension:  {\n\tFBXVersion: 7400\n}\nProperties70:  {\n\tP: \"A\", \"int\", \"\", \"\",1\n}\n"))
    # Diff3D-only: an unclosed node followed by a column-0 line (three.js
    # appends the line to an undefined array and reads NaN).
    @test rejects(codeunits(head * "FBXHeaderExtension:  {\n\tFBXVersion: 7400\n}\nObjects:  {\n\tModel: 1, \"Model::X\", \"Null\" {\n\t}\nStray: {\n}\n"))
    # 64-bit ids beyond 2^53 are kept exactly (three.js getInt64 rounds them, FBXLoader.js:4208-4245).
    big = Diff3D._fbx_parse_tree(fbx_binary([FNode("Objects"; children=[FNode("Model", Int64(2)^60 + 1, FName("Model", "M"), "Null")])]))
    @test Diff3D._fbx_keys(Diff3D._fbx_get(Diff3D._fbx_get(big, "Objects"), "Model")) == [string(Int64(2)^60 + 1)]
end


# ---- stage 2: the scene graph three.js FBXLoader.parse returns ----
fbx_typename(o) = o isa Group ? "Group" : o isa Bone ? "Bone" : o isa PerspectiveCamera ? "PerspectiveCamera" :
    o isa PointLight ? "PointLight" : o isa DirectionalLight ? "DirectionalLight" : o isa SpotLight ? "SpotLight" :
    o isa AmbientLight ? "AmbientLight" : o isa Object3D ? "Object3D" : string(typeof(o))

# The dump scene.mjs printed from three.js: type, name, local matrix
# (compose(position, quaternion, scale)), userData and light and camera fields.
function fbx_scene_dump(o, asset)
    d = Dict{String,Any}("type" => fbx_typename(o), "name" => o.name, "matrix" => collect(Float64, compute_local_matrix(o).e))
    ud = Dict{String,Any}()
    for (k, v) in get(asset.user_data, o, Dict{String,Any}())
        ud[k] = v
    end
    d["userData"] = ud
    if o isa Diff3D.AbstractLight
        d["color"] = [o.color.r, o.color.g, o.color.b]
        d["intensity"] = o.intensity
        for k in (:distance, :decay, :angle, :penumbra)
            hasproperty(o, k) && (d[string(k)] = getproperty(o, k))
        end
        d["castShadow"] = hasproperty(o, :cast_shadow) ? o.cast_shadow : false
        hasproperty(o, :target) && (d["target"] = [o.target.x, o.target.y, o.target.z])
    end
    if o isa PerspectiveCamera
        d["fov"] = rad2deg(o.fov); d["aspect"] = o.aspect; d["near"] = o.near; d["far"] = o.far
    end
    d["children"] = Any[fbx_scene_dump(c, asset) for c in get_children(o)]
    return d
end

# Mirrors flatten() of the oracle generator: sorted keys, numeric arrays as
# leaves, other arrays as a "#" count plus their elements.
function fbx_flatten!(out, v, path)
    if v isa Dict
        for k in sort!(collect(keys(v)))
            fbx_flatten!(out, v[k], path * "." * k)
        end
    elseif v isa AbstractVector
        if !isempty(v) && all(x -> x isa Real && !(x isa Bool), v)
            out[path] = Float64.(v)
        else
            out[path * "#"] = Float64(length(v))
            for (i, x) in enumerate(v)
                fbx_flatten!(out, x, "$path[$(i - 1)]")
            end
        end
    else
        out[path] = v
    end
    return out
end

function fbx_scene_flat(bytes)
    asset = Diff3D.parse_fbx(bytes)
    return fbx_flatten!(Dict{String,Any}(), Dict{String,Any}("scene" => fbx_scene_dump(asset.scene, asset), "animations" => Any[]), "\$")
end

fbx_close(a::Bool, b::Bool) = a === b
fbx_close(a::Real, b::Real) = !(a isa Bool) && !(b isa Bool) && abs(a - b) <= 1e-9 * max(1.0, abs(a), abs(b))
fbx_close(a::AbstractVector, b::AbstractVector) = length(a) == length(b) && all(fbx_close.(a, b))
fbx_close(a, b) = a === b || (a isa AbstractString && b isa AbstractString && a == b)

# The first oracle entry the Diff3D scene does not reproduce, or nothing.
function fbx_oracle_mismatch(bytes, oracle)
    flat = fbx_scene_flat(bytes)
    keys_jl = sort!(collect(keys(flat)))
    keys_js = sort!(first.(oracle))
    keys_jl == keys_js || return "keys: only Diff3D $(setdiff(keys_jl, keys_js)), only three.js $(setdiff(keys_js, keys_jl))"
    for (k, v) in oracle
        fbx_close(flat[k], v) || return "$k: $(flat[k]) vs three.js $v"
    end
    return nothing
end

fbx_scene_rejects(bytes) = (try Diff3D.parse_fbx(bytes); false catch err; err isa ArgumentError end)

# Oracle: scene.mjs ran three.js r186 FBXLoader.parse (FBXLoader.js:902-1045)
# under Node on the same bytes; the values are its output, to 1e-9.
@testset "FBX models, transforms, cameras and lights match three.js" begin
    # generateTransform (FBXLoader.js:4466-4581) with every RotationOrder
    # (getEulerOrder, 4585-4608; 6 "SphericXYZ" reads as ZYX) and InheritType.
    for seed in (1, 2)
        @test fbx_oracle_mismatch(fbx_binary(fbx_transform_scene(seed)), FBX_SCENE_ORACLE["transform_$seed.fbx"]) === nothing
    end
    @test fbx_oracle_mismatch(fbx_ascii(fbx_transform_scene(3)), FBX_SCENE_ORACLE["transform_ascii.fbx"]) === nothing
    # createCamera (1152-1241), createLight (1244-1368), setLookAtProperties
    # (1514-1550), parsePoseNodes (1617-1653) applied at 962-1005,
    # addGlobalSceneSettings (1655-1686: ambient light, unitScaleFactor) and
    # UpAxis 2 (1031-1041).
    cl = fbx_camera_light_scene()
    @test fbx_oracle_mismatch(fbx_binary(cl), FBX_SCENE_ORACLE["camlight.fbx"]) === nothing
    @test fbx_oracle_mismatch(fbx_ascii(cl), FBX_SCENE_ORACLE["camlight.fbx"]) === nothing
    # A lone top-level group becomes the result (1017-1023).
    @test fbx_oracle_mismatch(fbx_binary(fbx_single_group_scene(1)), FBX_SCENE_ORACLE["single_up1.fbx"]) === nothing
    @test fbx_oracle_mismatch(fbx_binary(fbx_single_group_scene(2)), FBX_SCENE_ORACLE["single_up2.fbx"]) === nothing
    # The last parent connection wins (parseScene, 916-929).
    @test fbx_oracle_mismatch(fbx_binary(fbx_file(FNodeT[FModel(1, "A", "Null"), FModel(2, "B", "Null"), FModel(3, "C", "Null")],
                                                  FNodeT[FC("OO", 1, 0), FC("OO", 2, 0), FC("OO", 3, 1), FC("OO", 3, 2)])),
                              FBX_SCENE_ORACLE["twoparents.fbx"]) === nothing
    @test fbx_oracle_mismatch(fbx_binary(fbx_file(FNodeT[FModel(1, "A", "Null", FV("Lcl Scaling", 0, 1, 1))], FNodeT[FC("OO", 1, 0)])),
                              FBX_SCENE_ORACLE["zeroscale.fbx"]) === nothing
    @test fbx_oracle_mismatch(fbx_binary(fbx_file(FNodeT[FModel(1, "A", "Null", FV("Lcl Scaling", 0, 0, 0)), FModel(2, "B", "Null", FV("Lcl Translation", 1, 2, 3))],
                                                  FNodeT[FC("OO", 1, 0), FC("OO", 2, 1)])),
                              FBX_SCENE_ORACLE["inf_scale_parent.fbx"]) === nothing
    # A KString UpAxis "2" is not the number 2 (=== in 1035).
    @test fbx_oracle_mismatch(fbx_binary(fbx_file(FNodeT[FModel(1, "A", "Null")], FNodeT[FC("OO", 1, 0)];
                                                  globals=FNodeT[FP("UpAxis", "KString", "", "", "2")])),
                              FBX_SCENE_ORACLE["upaxis_string.fbx"]) === nothing

    # Readable spot checks of the camlight values three.js printed.
    asset = Diff3D.parse_fbx(fbx_binary(cl))
    @test asset isa Diff3D.FBXAsset && isempty(asset.animations)
    root = asset.scene
    @test asset.user_data[root]["unitScaleFactor"] == 2.54
    @test root.rotation.x ≈ -π / 2                                    # UpAxis 2
    cam = get_children(root)[1]
    @test cam isa PerspectiveCamera && cam.near == 0.01 && cam.far == 4.0 && cam.aspect ≈ 1920 / 1080
    @test rad2deg(cam.fov) ≈ 31.41727565803149                         # setFocalLength(35), 1222
    sun = get_children(root)[3]
    @test sun isa DirectionalLight && sun.intensity ≈ 0.8               # Intensity / 100, 1288
    @test [sun.target.x, sun.target.y, sun.target.z] ≈ [4.0, -2.0, 0.0] atol = 1e-12   # look-at target under the Z-up root
    amb = get_children(root)[end]
    @test amb isa AmbientLight && amb.intensity == 1.0
    @test (amb.color.r, amb.color.g, amb.color.b) == (0.033104766565152086, 0.13286832154414627, 0.31854677811435356)   # SRGBToLinear

    # Sheared local matrices: three.js keeps the non-unit quaternion that
    # Matrix4.decompose returns for them (|q| = 0.9826 on node "Node 5.x",
    # applyMatrix4 in parseScene 949) and composes a matrix that is not a
    # rotation times a scale; Diff3D keeps a rotation. The translations agree.
    sheared = fbx_scene_flat(fbx_binary(fbx_transform_scene(3; uniform=false)))
    for (k, v) in FBX_SCENE_ORACLE["transform_shear.fbx"]
        if endswith(k, ".matrix")
            @test fbx_close(sheared[k][13:15], v[13:15])
            m = reshape(sheared[k], 4, 4)[1:3, 1:3]
            r = m ./ sqrt.(sum(abs2, m; dims=1))
            @test r' * r ≈ [1 0 0; 0 1 0; 0 0 1] atol = 1e-12
        end
    end

    # load_fbx and FBXLoader read a file and resolve paths against its directory.
    path = tempname() * ".fbx"
    write(path, fbx_binary(fbx_single_group_scene(1)))
    try
        for f in (Diff3D.load_fbx, Diff3D.FBXLoader)
            a = f(path)
            @test a isa Diff3D.FBXAsset && a.scene.name == "Only" && get_children(a.scene)[1].name == "Kid"
        end
    finally
        rm(path; force=true)
    end
end

@testset "FBX scene graph rejects what three.js cannot build" begin
    one(objects, conns; kw...) = fbx_binary(fbx_file(objects, conns; kw...))
    # Diff3D-only: three.js adds both to each other and drops them (parseScene 916-929).
    @test fbx_scene_rejects(one(FNodeT[FModel(1, "A", "Null"), FModel(2, "B", "Null")], FNodeT[FC("OO", 1, 2), FC("OO", 2, 1)]))
    # Diff3D-only: three.js logs "can't be added as a child of itself" and keeps going.
    @test fbx_scene_rejects(one(FNodeT[FModel(1, "A", "Null")], FNodeT[FC("OO", 1, 1)]))
    # three.js: TypeError reading 'parents' of a model without connections (916).
    @test fbx_scene_rejects(one(FNodeT[FModel(1, "A", "Null"), FModel(2, "B", "Null")], FNodeT[FC("OO", 1, 0)]))
    # Diff3D-only: getEulerOrder(9) is undefined and three.js falls back to XYZ (4606).
    @test fbx_scene_rejects(one(FNodeT[FModel(1, "A", "Null", FE("RotationOrder", 9), FV("Lcl Rotation", 1, 2, 3))], FNodeT[FC("OO", 1, 0)]))
    # three.js: TypeError, no Connections records (parseConnections 226-228).
    @test fbx_scene_rejects(one(FNodeT[], FNodeT[]))
    # three.js: TypeError, the look-at target is not a model (1526).
    @test fbx_scene_rejects(one(FNodeT[FModel(1, "C", "Null", FP("LookAtProperty", "object", "", ""))],
                                FNodeT[FC("OO", 1, 0), FC("OP", 77, 1, "LookAtProperty")]))
    # Diff3D-only: three.js builds NaN matrices from these.
    @test fbx_scene_rejects(one(FNodeT[FModel(1, "A", "Null", FV("Lcl Translation", NaN, 0, 0))], FNodeT[FC("OO", 1, 0)]))
    @test fbx_scene_rejects(one(FNodeT[FModel(1, "C", "Camera"), FAttr(2, "A", "Camera", FP("NearPlane", "KString", "", "", "abc"))],
                                FNodeT[FC("OO", 1, 0), FC("OO", 2, 1)]))
    @test fbx_scene_rejects(one(FNodeT[FModel(1, "B", "LimbNode"),
        FNode("Pose", Int64(30), FName("Pose", "BindPose"), "BindPose"; children=[FNode("Type", "BindPose"), FNode("NbPoseNodes", Int32(1)),
            FNode("PoseNode"; children=[FNode("Node", Int64(1)), FA("Matrix", Float64[1, 0, 0])])])], FNodeT[FC("OO", 1, 0)]))
    # three.js: TypeError, a camera with children and no NodeAttribute section (1159).
    @test fbx_scene_rejects(one(FNodeT[FModel(1, "C", "Camera"), FModel(2, "K", "Null")], FNodeT[FC("OO", 1, 0), FC("OO", 2, 1)]))
    # ...but a camera with no children is an Object3D, as in three.js (1169-1171).
    a = Diff3D.parse_fbx(one(FNodeT[FModel(1, "C", "Camera")], FNodeT[FC("OO", 1, 0)]))
    @test fbx_typename(get_children(a.scene)[1]) == "Object3D"
    @test fbx_scene_rejects(UInt8[])
end
