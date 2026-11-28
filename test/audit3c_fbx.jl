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
