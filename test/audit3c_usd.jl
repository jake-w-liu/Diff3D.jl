using Test, Diff3D

# USD loader and USDZ exporter: three.js r186 examples/jsm/loaders/USDLoader.js,
# usd/USDAParser.js, usd/USDCParser.js, usd/USDComposer.js and
# examples/jsm/exporters/USDZExporter.js. The oracle strings are the canonical
# text (`_usdt_canon`) of what three.js r186 returns under Node for the same
# bytes.

# Canonical text of the parsers' JavaScript data model: U undefined, N null,
# T/F booleans, n<Number::toString>, JSON strings, [arrays],
# <TypedArray:items>, {objects in key order}.
function _usdt_jstr(s::String)
    io = IOBuffer()
    write(io, '"')
    for c in s
        if c == '"'
            write(io, "\\\"")
        elseif c == '\\'
            write(io, "\\\\")
        elseif c == '\n'
            write(io, "\\n")
        elseif c == '\r'
            write(io, "\\r")
        elseif c == '\t'
            write(io, "\\t")
        elseif c == '\b'
            write(io, "\\b")
        elseif c == '\f'
            write(io, "\\f")
        elseif UInt32(c) < 0x20
            write(io, "\\u", lpad(string(UInt32(c), base=16), 4, '0'))
        else
            write(io, c)
        end
    end
    write(io, '"')
    return String(take!(io))
end

_usdt_numstr(x) = (x == 0 && signbit(Float64(x))) ? "-0" : Diff3D._usd_num_string(Float64(x))

_usdt_typedname(::Vector{Float32}) = "Float32Array"
_usdt_typedname(::Vector{Float64}) = "Float64Array"
_usdt_typedname(::Vector{Int32}) = "Int32Array"
_usdt_typedname(::Vector{UInt32}) = "Uint32Array"
_usdt_typedname(::Vector{UInt16}) = "Uint16Array"

function _usdt_canon(v)
    v isa Diff3D._USDUndefined && return "U"
    v === nothing && return "N"
    v === true && return "T"
    v === false && return "F"
    v isa Float64 && return "n" * _usdt_numstr(v)
    v isa String && return _usdt_jstr(v)
    (v isa Vector{Any} || v isa Diff3D._USDNums) && return "[" * join((_usdt_canon(x) for x in v), ",") * "]"
    Diff3D._usd_is_typed_array(v) &&
        return "<" * _usdt_typedname(v) * ":" * join((_usdt_numstr(x) for x in v), ",") * ">"
    v isa Diff3D._USDObj &&
        return "{" * join((_usdt_jstr(k) * ":" * _usdt_canon(v[k]) for k in Diff3D._usd_keys(v)), ",") * "}"
    error("no canonical form for $(typeof(v))")
end

_usdt_canon_data(specs) = "{\"specsByPath\":" * _usdt_canon(specs) * "}"
_usdt_usda(text::String) = _usdt_canon_data(Diff3D._usda_parse_data(text))

# A fixed-seed generator for the mutation fuzz.
mutable struct _UsdtRng
    s::UInt64
end
_usdt_next!(r::_UsdtRng, n::Int) =
    (r.s = r.s * 0x5851f42d4c957f2d + 0x14057b7ef767814f; Int((r.s >> 33) % UInt64(n)) + 1)

function _usdt_mutate(r::_UsdtRng, s::Vector{UInt8}, alphabet::Vector{UInt8})
    b = copy(s)
    for _ in 1:_usdt_next!(r, 4)
        op = _usdt_next!(r, 5)
        isempty(b) && (push!(b, 0x78); continue)
        k = _usdt_next!(r, length(b))
        if op == 1
            b[k] = alphabet[_usdt_next!(r, length(alphabet))]
        elseif op == 2
            deleteat!(b, k)
        elseif op == 3
            insert!(b, k, alphabet[_usdt_next!(r, length(alphabet))])
        elseif op == 4
            j = _usdt_next!(r, length(b))
            b = vcat(b[1:min(k, j) - 1], b[max(k, j):end])   # cut a span
        else
            b = b[1:k]                                        # truncate
        end
    end
    return b
end

# :ok, :argerr, or the unexpected exception.
function _usdt_outcome(f)
    try
        f()
        return :ok
    catch err
        err isa ArgumentError && return :argerr
        return err
    end
end

const _USDT_U1 = """#usda 1.0
(
    defaultPrim = "World"
    upAxis = "Z"
    metersPerUnit = 0.01
    framesPerSecond = 24
    timeCodesPerSecond = 48
)

def Xform "World" (
    variants = {
        string look = "red"
    }
)
{
    double3 xformOp:translate = (1, -2.5, 3e2)
    quatf xformOp:orient = (0.7071068, 0, 0.7071068, 0)
    uniform token[] xformOpOrder = ["xformOp:translate", "xformOp:orient"]
    float3 xformOp:scale.timeSamples = {
        0: (1, 1, 1),
        12.5: (2, 0.5, 2)
    }
    rel material:binding = </World/Looks/Red> (
        bindMaterialAs = "strongerThanDescendants"
    )

    def Mesh "Tri" (
        prepend references = @./parts.usda@</Part>
    )
    {
        point3f[] points = [(0, 0, 0), (1, 0, 0), (0, 1, 0), (1, 1, 0)]
        int[] faceVertexCounts = [3, 3]
        int[] faceVertexIndices = [0, 1, 2, 2, 1, 3]
        normal3f[] normals = [(0, 0, 1), (0, 0, 1), (0, 0, 1), (0, 0, 1)]
        texCoord2f[] primvars:st = [(0, 0), (1, 0), (0, 1), (1, 1)]
        int[] primvars:st:indices = [0, 1, 2, 3]
        quatf[] rots = [(1, 0, 0, 0), (0.5, 0.5, -0.5, 0.25)]
        matrix4d xformOp:transform = ( (1, 0, 0, 0), (0, 1, 0, 0), (0, 0, 1, 0), (5, 6, 7, 1) )
        matrix4d[] bindTransforms = [( (1, 0, 0, 0), (0, 1, 0, 0), (0, 0, 1, 0), (0, 0, 0, 1) )]
        token[] joints = ["root", "root/arm"]
        int[] primvars:skel:jointIndices = [0, 1, 0, 1, 0, 1, 0, 1]
        float[] primvars:skel:jointWeights = [0.75, 0.25, 1, 0, 0.5, 0.5, 1, 0]
        float value = -0.125
        string label = "tri"
        token purpose = "render"
    }

    def Scope "Looks"
    {
        def Material "Red"
        {
            token outputs:surface.connect = </World/Looks/Red/Surface.outputs:surface>

            def Shader "Surface"
            {
                uniform token info:id = "UsdPreviewSurface"
                color3f inputs:diffuseColor = (0.8, 0.1, 0.05)
                float inputs:roughness = 0.4
                color3f inputs:emissiveColor.connect = </World/Looks/Red/Tex.outputs:rgb>
            }

            def Shader "Tex"
            {
                uniform token info:id = "UsdUVTexture"
                asset inputs:file = @textures/red.png@
                token inputs:wrapS = "repeat"
            }
        }
    }

    def Xform "Lazy" (
        payload = @./lazy.usda@
    )
    {
    }
}
"""

# USDAParser.parseData(_USDT_U1) under three.js r186, verbatim.
const _USDT_U1_THREE =
    "{\"specsByPath\":{\"/\":{\"specType\":n6,\"fields\":{\"upAxis\":\"Z\",\"defaultPrim\":\"World\",\"metersPerUnit\":n0.01," *
    "\"framesPerSecond\":n24,\"timeCodesPerSecond\":n48,\"primChildren\":[\"World\"]}},\"/World.xformOp:translate\":{\"specType\":n1," *
    "\"fields\":{\"default\":[n1,n-2.5,n300],\"typeName\":\"double3\"}},\"/World.xformOp:orient\":{\"specType\":n1,\"fields\":{\"default\":[n0," *
    "n0.7071068,n0,n0.7071068],\"typeName\":\"quatf\"}},\"/World.xformOp:scale\":{\"specType\":n1,\"fields\":{\"timeSamples\":{\"times\":[n0," *
    "n12.5],\"values\":[[n1,n1,n1,nNaN],[n2,n0.5,n2]]},\"typeName\":\"float3\"}},\"/World.material:binding\":{\"specType\":n8," *
    "\"fields\":{\"targetPaths\":[\"/World/Looks/Red\"],\"bindMaterialAs\":\"strongerThanDescendants\"}},\"/World\":{\"specType\":n6," *
    "\"fields\":{\"typeName\":\"Xform\",\"variantSelection\":{\"look\":\"red\"},\"xformOpOrder\":[\"xformOp:translate\",\"xformOp:orient\"]," *
    "\"primChildren\":[\"Tri\",\"Looks\",\"Lazy\"]}},\"/World/Tri.points\":{\"specType\":n1,\"fields\":{\"default\":[n0,n0," *
    "n0,n1,n0,n0,n0,n1,n0,n1,n1,n0],\"typeName\":\"point3f[]\"}},\"/World/Tri.faceVertexCounts\":{\"specType\":n1," *
    "\"fields\":{\"default\":[n3,n3],\"typeName\":\"int[]\"}},\"/World/Tri.faceVertexIndices\":{\"specType\":n1,\"fields\":{\"default\":[n0," *
    "n1,n2,n2,n1,n3],\"typeName\":\"int[]\"}},\"/World/Tri.normals\":{\"specType\":n1,\"fields\":{\"default\":[n0,n0,n1," *
    "n0,n0,n1,n0,n0,n1,n0,n0,n1],\"typeName\":\"normal3f[]\"}},\"/World/Tri.primvars:st\":{\"specType\":n1,\"fields\":{\"default\":[n0," *
    "n0,n1,n0,n0,n1,n1,n1],\"typeName\":\"texCoord2f[]\"}},\"/World/Tri.primvars:st:indices\":{\"specType\":n1,\"fields\":{\"default\":[n0," *
    "n1,n2,n3],\"typeName\":\"int[]\"}},\"/World/Tri.rots\":{\"specType\":n1,\"fields\":{\"default\":[n0,n0,n0,n1,n0.5," *
    "n-0.5,n0.25,n0.5],\"typeName\":\"quatf[]\"}},\"/World/Tri.xformOp:transform\":{\"specType\":n1,\"fields\":{\"default\":[n1," *
    "n0,n0,n0,n0,n1,n0,n0,n0,n0,n1,n0,n5,n6,n7,n1],\"typeName\":\"matrix4d\"}},\"/World/Tri.bindTransforms\":{\"specType\":n1," *
    "\"fields\":{\"default\":[[n1,n0,n0,n0],[n0,n1,n0,n0],[n0,n0,n1,n0],[n0,n0,n0,n1]],\"typeName\":\"matrix4d[]\"}}," *
    "\"/World/Tri.joints\":{\"specType\":n1,\"fields\":{\"default\":[\"root\",\"root/arm\"],\"typeName\":\"token[]\"}},\"/World/Tri.primvars:skel:jointIndices\":{\"specType\":n1," *
    "\"fields\":{\"default\":[n0,n1,n0,n1,n0,n1,n0,n1],\"typeName\":\"int[]\",\"elementSize\":n2}},\"/World/Tri.primvars:skel:jointWeights\":{\"specType\":n1," *
    "\"fields\":{\"default\":[n0.75,n0.25,n1,n0,n0.5,n0.5,n1,n0],\"typeName\":\"float[]\",\"elementSize\":n2}},\"/World/Tri.value\":{\"specType\":n1," *
    "\"fields\":{\"default\":n-0.125,\"typeName\":\"float\"}},\"/World/Tri.label\":{\"specType\":n1,\"fields\":{\"default\":\"tri\"," *
    "\"typeName\":\"string\"}},\"/World/Tri.purpose\":{\"specType\":n1,\"fields\":{\"default\":\"render\",\"typeName\":\"token\"}}," *
    "\"/World/Tri\":{\"specType\":n6,\"fields\":{\"typeName\":\"Mesh\",\"references\":[\"@./parts.usda@</Part>\"]}},\"/World/Looks\":{\"specType\":n6," *
    "\"fields\":{\"typeName\":\"Scope\",\"primChildren\":[\"Red\"]}},\"/World/Looks/Red.outputs:surface\":{\"specType\":n1," *
    "\"fields\":{\"typeName\":\"token\",\"connectionPaths\":[\"/World/Looks/Red/Surface.outputs:surface\"]}},\"/World/Looks/Red\":{\"specType\":n6," *
    "\"fields\":{\"typeName\":\"Material\",\"primChildren\":[\"Surface\",\"Tex\"]}},\"/World/Looks/Red/Surface.info:id\":{\"specType\":n1," *
    "\"fields\":{\"default\":\"UsdPreviewSurface\",\"typeName\":\"token\"}},\"/World/Looks/Red/Surface.inputs:diffuseColor\":{\"specType\":n1," *
    "\"fields\":{\"default\":[n0.8,n0.1,n0.05],\"typeName\":\"color3f\"}},\"/World/Looks/Red/Surface.inputs:roughness\":{\"specType\":n1," *
    "\"fields\":{\"default\":n0.4,\"typeName\":\"float\"}},\"/World/Looks/Red/Surface.inputs:emissiveColor\":{\"specType\":n1," *
    "\"fields\":{\"typeName\":\"color3f\",\"connectionPaths\":[\"/World/Looks/Red/Tex.outputs:rgb\"]}},\"/World/Looks/Red/Surface\":{\"specType\":n6," *
    "\"fields\":{\"typeName\":\"Shader\"}},\"/World/Looks/Red/Tex.info:id\":{\"specType\":n1,\"fields\":{\"default\":\"UsdUVTexture\"," *
    "\"typeName\":\"token\"}},\"/World/Looks/Red/Tex.inputs:file\":{\"specType\":n1,\"fields\":{\"default\":\"textures/red.png\"," *
    "\"typeName\":\"asset\"}},\"/World/Looks/Red/Tex.inputs:wrapS\":{\"specType\":n1,\"fields\":{\"default\":\"repeat\"," *
    "\"typeName\":\"token\"}},\"/World/Looks/Red/Tex\":{\"specType\":n6,\"fields\":{\"typeName\":\"Shader\"}},\"/World/Lazy\":{\"specType\":n6," *
    "\"fields\":{\"typeName\":\"Xform\",\"payload\":\"@./lazy.usda@\"}}}}"

@testset "USDA data model matches three.js USDAParser" begin
    # USDAParser.js:440 parseData: every spec, field, value and key order of
    # the fixture is three.js's, except one deviation: a timeSamples entry
    # line keeps its trailing ',' (USDAParser.js:81), so three.js splits
    # "(1, 1, 1)," into four numbers and appends NaN (USDAParser.js:815);
    # Diff3D reads the tuple's three numbers.
    @test occursin("[n1,n1,n1,nNaN]", _USDT_U1_THREE)
    @test _usdt_usda(_USDT_U1) == replace(_USDT_U1_THREE, "[n1,n1,n1,nNaN]" => "[n1,n1,n1]")
    # Comments and Windows line ends change nothing.
    commented = replace(_USDT_U1, "\n" => "  # note\r\n")
    commented = replace(commented, "def Scope" => "/* block\n comment */ def Scope"; count=1)
    @test _usdt_usda(commented) == _usdt_usda(_USDT_U1)
end

@testset "USDA follows USD where three.js USDAParser misreads valid text" begin
    # USDAParser.js:118: a line ending in ')' pops the stack, so empty prim
    # metadata `def Xform "A" ()` closes the enclosing block and three.js
    # throws "Cannot read properties of undefined" on the next line. A tuple
    # spread over lines is one value (three.js keeps its first line); bool,
    # half and int64 are typed values (three.js keeps "true" and "0.5" as
    # strings, USDAParser.js:861, and reads int64 as a vector because the
    # name holds a 4, USDAParser.js:810); an attribute with metadata but no
    # value has no spec; `over` and `class` blocks define no prim (three.js
    # stores them as attributes valued "[object Object]").
    text = """#usda 1.0
    def Xform "A" ()
    {
        matrix4d xformOp:transform = ( (1, 0, 0, 0),
            (0, 1, 0, 0), (0, 0, 1, 0), (5, 6, 7, 1) )
        uniform token[] xformOpOrder = ["xformOp:transform"]
        float inputs:frame (
            doc = "no value"
        )
        bool b = true
        half h = 0.5
        int64 big = 5
        def Xform "B" ()
        {
        }
    }
    over "O"
    {
        def Xform "Hidden"
        {
        }
    }
    class "C"
    {
    }
    """
    @test _usdt_usda(text) ==
        "{\"specsByPath\":{\"/\":{\"specType\":n6,\"fields\":{\"primChildren\":[\"A\"]}}," *
        "\"/A.xformOp:transform\":{\"specType\":n1,\"fields\":{\"default\":[n1,n0,n0,n0,n0,n1,n0,n0,n0,n0,n1,n0,n5,n6,n7,n1],\"typeName\":\"matrix4d\"}}," *
        "\"/A.b\":{\"specType\":n1,\"fields\":{\"default\":T,\"typeName\":\"bool\"}}," *
        "\"/A.h\":{\"specType\":n1,\"fields\":{\"default\":n0.5,\"typeName\":\"half\"}}," *
        "\"/A.big\":{\"specType\":n1,\"fields\":{\"default\":n5,\"typeName\":\"int64\"}}," *
        "\"/A\":{\"specType\":n6,\"fields\":{\"typeName\":\"Xform\",\"xformOpOrder\":[\"xformOp:transform\"],\"primChildren\":[\"B\"]}}," *
        "\"/A/B\":{\"specType\":n6,\"fields\":{\"typeName\":\"Xform\"}}}}"

    # Variant sets: three.js reads only the selection (USDAParser.js:598) and
    # stores the `variantSet` block as an attribute; Diff3D writes the variant
    # specs USDCParser reads from the crate of the same layer (usdcat output
    # read by three.js gives these paths and fields).
    vtext = """#usda 1.0
    def Xform "W" (
        variants = {
            string shading = "red"
        }
        prepend variantSets = "shading"
    )
    {
        variantSet "shading" = {
            "blue" {
                def Xform "B"
                {
                    float x = 1
                }
            }
            "red" {
                float y = 2
            }
        }
    }
    """
    specs = Diff3D._usda_parse_data(vtext)
    @test Diff3D._usd_keys(specs) == ["/", "/W", "/W/{shading=}", "/W/{shading=blue}", "/W/{shading=blue}/B.x",
                                      "/W/{shading=blue}/B", "/W/{shading=red}", "/W/{shading=red}.y"]
    @test _usdt_canon(specs["/W"]["fields"]) ==
        "{\"typeName\":\"Xform\",\"variantSelection\":{\"shading\":\"red\"},\"variantSetChildren\":[\"shading\"]}"
    @test _usdt_canon(specs["/W/{shading=}"]) == "{\"specType\":n11,\"fields\":{\"variantChildren\":[\"blue\",\"red\"]}}"
    @test _usdt_canon(specs["/W/{shading=blue}"]) == "{\"specType\":n10,\"fields\":{\"primChildren\":[\"B\"]}}"
    @test _usdt_canon(specs["/W/{shading=red}.y"]) == "{\"specType\":n1,\"fields\":{\"default\":n2,\"typeName\":\"float\"}}"

    # List-edited references: three.js reads only `prepend references`
    # (USDAParser.js:581); explicit and appended references count too,
    # relative targets resolve against the owning prim, `delete` removes.
    rtext = """#usda 1.0
    def Xform "R" (
        references = [@a.usda@</X>, @b.usda@]
    )
    {
        rel target = <../Other>
        delete rel gone = </R>
    }
    def Xform "Other" (
        append references = </R>
    )
    {
    }
    """
    specs = Diff3D._usda_parse_data(rtext)
    @test specs["/R"]["fields"]["references"] == Any["[@a.usda@</X>, @b.usda@]"]
    @test specs["/Other"]["fields"]["references"] == Any["</R>"]
    @test specs["/R.target"]["fields"]["targetPaths"] == Any["/Other"]
    @test !haskey(specs, "/R.gone")
end

@testset "USDA hostile input raises ArgumentError" begin
    bad = ["#usda 1.0\ndef Xform \"A\" {", "def Xform \"A\" { float x = (1, 2",
           "def \"A\" { string x = \"open }", "def \"A\" { /* never closed", "def \"A\" { asset a = @x }",
           "def \"A\" { rel r = </x }", "def \"A\" { float x = 1 } }",
           "def \"A\" { float3[] v = [(1, 2), (1, 2, 3)] x }", "def \"A\" { quatf q = (1, 2, 3) }",
           "def \"A\" { float x = \"s\" }", "def \"A\" { float x.timeSamples = { 1: 2, 3 } }",
           "def \"A\" { } def \"A\" { }", "def \"A/B\" { }", "def \"A\" { float x = 1 ] }",
           "( metersPerUnit = \"m\" ) def \"A\" { }", "def \"A\" { uniform token[] xformOpOrder = [1] }",
           "\u0001", "def"]
    for text in bad
        @test_throws ArgumentError Diff3D._usda_parse_data(text)
    end
    # Nesting past the depth limit raises instead of overflowing the stack.
    @test_throws ArgumentError Diff3D._usda_parse_data("def \"A\" { float[] x = " * "["^100_000 * "]"^100_000 * " }")
    @test_throws ArgumentError Diff3D._usda_parse_data(repeat("def \"A\" { ", 10_000))
    # Fixed-seed mutation fuzz: every mutant parses or raises ArgumentError.
    alphabet = Vector{UInt8}("{}()[]<>@\"'#=:,.\n /*\\0123456789-eaxdfX_")
    r = _UsdtRng(0x5eed)
    seed = Vector{UInt8}(_USDT_U1)
    outcomes = [_usdt_outcome(() -> Diff3D._usda_parse_data(Diff3D._utf8_replace_invalid(String(_usdt_mutate(r, seed, alphabet)))))
                for _ in 1:2000]
    @test all(o -> o === :ok || o === :argerr, outcomes)
    @test count(==(:ok), outcomes) > 50
end

# A minimal USDC crate writer (version 0.8.0, compressed sections) for test
# fixtures: LZ4 blocks of literals and Usd_IntegerCompression deltas.

mutable struct _UsdtCrate
    data::Vector{UInt8}               # header + out-of-line values
    tokens::Vector{String}
    token_index::Dict{String,Int}
    strings::Vector{Int}              # string index -> token index
    reps::Vector{UInt64}
    field_tokens::Vector{Int}
    specs::Vector{Tuple{String,Int,Vector{Int}}}   # path, spec type, field indices
end
# Token 0 is "" so that no property element has the index 0 (a property's
# element index is stored negated).
_UsdtCrate() = _UsdtCrate(zeros(UInt8, 88), String[""], Dict{String,Int}("" => 0), Int[], UInt64[], Int[], [])

function _usdt_tok!(w::_UsdtCrate, s::String)
    get!(w.token_index, s) do
        push!(w.tokens, s)
        length(w.tokens) - 1
    end
end
_usdt_str!(w::_UsdtCrate, s::String) = (push!(w.strings, _usdt_tok!(w, s)); length(w.strings) - 1)

_usdt_le(x) = reinterpret(UInt8, [x])
_usdt_put!(w::_UsdtCrate, xs...) = (for x in xs; append!(w.data, x isa AbstractVector{UInt8} ? x : _usdt_le(x)); end; w)

# A value rep: type, flags, 48-bit payload.
_usdt_rep(t::Int, payload::Integer; array=false, inlined=false, compressed=false) =
    UInt64(payload) | (UInt64(t) << 48) | (array ? 0x8000000000000000 : 0x0) |
    (inlined ? 0x4000000000000000 : 0x0) | (compressed ? 0x2000000000000000 : 0x0)

_usdt_inline(t::Int, bits::Integer) = _usdt_rep(t, UInt32(bits); inlined=true)

# Out-of-line bytes at the end of the data; returns the rep.
function _usdt_out!(w::_UsdtCrate, t::Int, bytes::Vector{UInt8}; array=false, compressed=false)
    at = length(w.data)
    append!(w.data, bytes)
    return _usdt_rep(t, at; array, compressed)
end

_usdt_bytes(xs...) = reduce(vcat, (x isa AbstractVector{UInt8} ? x : _usdt_le(x) for x in xs); init=UInt8[])

# An uncompressed array: u64 count then the items.
_usdt_array!(w::_UsdtCrate, t::Int, n::Int, items::Vector{UInt8}) =
    _usdt_out!(w, t, _usdt_bytes(UInt64(n), items); array=true)

# LZ4 block of literals only, with TfFastCompression's single-chunk byte.
function _usdt_lz4(src::Vector{UInt8})
    out = UInt8[0x00]
    n = length(src)
    if n < 15
        push!(out, UInt8(n << 4))
    else
        push!(out, 0xf0)
        rest = n - 15
        while rest >= 255
            push!(out, 0xff)
            rest -= 255
        end
        push!(out, UInt8(rest))
    end
    append!(out, src)
    return out
end

# Usd_IntegerCompression of 32-bit (W=4) or 64-bit (W=8) integers.
function _usdt_int_encode(values::Vector{<:Integer}, W::Int)
    T = W == 4 ? Int32 : Int64
    S = W == 4 ? (Int8, Int16, Int32) : (Int16, Int32, Int64)
    deltas = T[]
    prev = zero(T)
    for v in values
        x = v isa Unsigned ? reinterpret(T, (W == 4 ? UInt32 : UInt64)(v)) : T(v)
        push!(deltas, x - prev)
        prev = x
    end
    counts = Dict{T,Int}()
    for d in deltas
        counts[d] = get(counts, d, 0) + 1
    end
    common = isempty(deltas) ? zero(T) : argmax(d -> (counts[d], -abs(Int128(d))), collect(keys(counts)))
    codes = zeros(UInt8, (2 * length(deltas) + 7) >> 3)
    vints = UInt8[]
    for (i, d) in enumerate(deltas)
        code = d == common ? 0 : typemin(S[1]) <= d <= typemax(S[1]) ? 1 : typemin(S[2]) <= d <= typemax(S[2]) ? 2 : 3
        codes[((i - 1) >> 2) + 1] |= UInt8(code << (2 * ((i - 1) & 3)))
        code > 0 && append!(vints, _usdt_le(S[code](d)))
    end
    return _usdt_bytes(common, codes, vints)
end

# u64 compressed size + compressed integer buffer.
function _usdt_compressed_ints(values::Vector{<:Integer}, W::Int=4)
    c = _usdt_lz4(_usdt_int_encode(values, W))
    return _usdt_bytes(UInt64(length(c)), c)
end

function _usdt_field!(w::_UsdtCrate, name::String, rep::UInt64)
    push!(w.field_tokens, _usdt_tok!(w, name))
    push!(w.reps, rep)
    return length(w.reps) - 1
end

_usdt_spec!(w::_UsdtCrate, path::String, spec_type::Int, fields::Vector{Int}) =
    push!(w.specs, (path, spec_type, fields))

# Path tree in depth-first order: (path, parent, element, is_property).
function _usdt_path_tree(paths::Vector{String})
    all = Set{String}(["/"])
    for p in paths
        q = p
        while q != "/"
            push!(all, q)
            i = something(findlast(c -> c == '.' || c == '/', q), 1)
            q = i == 1 ? "/" : q[1:i - 1]
        end
    end
    children = Dict{String,Vector{String}}()
    for p in all
        p == "/" && continue
        i = something(findlast(c -> c == '.' || c == '/', p), 1)
        parent = i == 1 ? "/" : p[1:i - 1]
        push!(get!(children, parent, String[]), p)
    end
    for v in values(children)
        sort!(v)
    end
    order = String[]
    visit(p) = (push!(order, p); foreach(visit, get(children, p, String[])))
    visit("/")
    return order, children
end

function _usdt_crate_bytes(w::_UsdtCrate)
    data = copy(w.data)
    data[1:8] = codeunits("PXR-USDC")
    data[9:11] = [0x00, 0x08, 0x00]
    sections = Tuple{String,Int,Int}[]
    section!(name, bytes) = (push!(sections, (name, length(data), length(bytes))); append!(data, bytes))
    # Specs need every path in the table.
    order, children = _usdt_path_tree(String[s[1] for s in w.specs])
    index = Dict(p => i - 1 for (i, p) in enumerate(order))
    # Path element tokens must exist before the tokens are written.
    elements = Int[]
    for p in order
        if p == "/"
            push!(elements, 0)
            continue
        end
        i = findlast(c -> c == '.' || c == '/', p)
        prop = p[i] == '.'
        push!(elements, prop ? -_usdt_tok!(w, p[i + 1:end]) : _usdt_tok!(w, p[i + 1:end]))
    end
    blob = UInt8[]
    for t in w.tokens
        append!(blob, codeunits(t))
        push!(blob, 0x00)
    end
    lz = _usdt_lz4(blob)
    section!("TOKENS", _usdt_bytes(UInt64(length(w.tokens)), UInt64(length(blob)), UInt64(length(lz)), lz))
    section!("STRINGS", _usdt_bytes(UInt64(length(w.strings)), UInt32.(w.strings)...))
    reps = reduce(vcat, (_usdt_le(r) for r in w.reps); init=UInt8[])
    lzr = _usdt_lz4(reps)
    section!("FIELDS", _usdt_bytes(UInt64(length(w.reps)), _usdt_compressed_ints(w.field_tokens),
                                   UInt64(length(lzr)), lzr))
    sets = Int[]
    starts = Int[]
    for (_, _, fs) in w.specs
        push!(starts, length(sets))
        append!(sets, fs)
        push!(sets, -1)
    end
    section!("FIELDSETS", _usdt_bytes(UInt64(length(sets)), _usdt_compressed_ints(sets)))
    # Jumps: -2 leaf, -1 child only, 0 sibling only, k > 0 child and sibling k ahead.
    parent_of = Dict{String,String}()
    for (p, cs) in children, c in cs
        parent_of[c] = p
    end
    subtree(p) = 1 + sum((subtree(c) for c in get(children, p, String[])); init=0)
    jumps = Int[]
    for p in order
        has_child = !isempty(get(children, p, String[]))
        sibs = p == "/" ? ["/"] : children[parent_of[p]]
        has_sibling = sibs[end] != p
        push!(jumps, has_child && has_sibling ? subtree(p) : has_child ? -1 : has_sibling ? 0 : -2)
    end
    n = length(order)
    section!("PATHS", _usdt_bytes(UInt64(n), UInt64(n), _usdt_compressed_ints(collect(0:(n - 1))),
                                  _usdt_compressed_ints(elements), _usdt_compressed_ints(jumps)))
    section!("SPECS", _usdt_bytes(UInt64(length(w.specs)), _usdt_compressed_ints([index[s[1]] for s in w.specs]),
                                  _usdt_compressed_ints(starts), _usdt_compressed_ints([s[2] for s in w.specs])))
    toc = length(data)
    append!(data, _usdt_le(UInt64(length(sections))))
    for (name, start, size) in sections
        nb = zeros(UInt8, 16)
        nb[1:ncodeunits(name)] = codeunits(name)
        append!(data, nb)
        append!(data, _usdt_bytes(UInt64(start), UInt64(size)))
    end
    data[17:24] = _usdt_le(UInt64(toc))
    return data
end

# A crate holding every value type, built with the writer above.
function _usdt_fixture_crate()
    w = _UsdtCrate()
    f(name, rep) = _usdt_field!(w, name, rep)
    tk(s) = _usdt_tok!(w, s)
    st(s) = _usdt_str!(w, s)
    root = [f("defaultPrim", _usdt_inline(11, tk("W"))), f("upAxis", _usdt_inline(11, tk("Z"))),
            f("metersPerUnit", _usdt_inline(9, reinterpret(UInt32, 0.25f0))),
            f("primChildren", _usdt_out!(w, 41, _usdt_bytes(UInt64(1), UInt32(tk("W")))))]
    _usdt_spec!(w, "/", 7, root)
    prim = [f("specifier", _usdt_inline(42, 0)), f("typeName", _usdt_inline(11, tk("Xform"))),
            f("variantSelection", _usdt_out!(w, 45, _usdt_bytes(UInt64(1), UInt32(st("look")), UInt32(st("red"))))),
            f("apiSchemas", _usdt_out!(w, 32, _usdt_bytes(UInt8(0x20), UInt64(1), UInt32(tk("SkelBindingAPI"))))),
            f("references", _usdt_out!(w, 35, _usdt_bytes(UInt8(0x20), UInt64(1), UInt32(st("./a.usda")), UInt32(0),
                                                          0.0, 1.0, UInt64(0)))),
            f("payload", _usdt_out!(w, 47, _usdt_bytes(UInt32(st("./p.usda")), UInt32(0), 0.0, 1.0))),
            f("customData", _usdt_out!(w, 31, _usdt_bytes(UInt64(0)))),
            f("xformOpOrder", _usdt_array!(w, 11, 2, _usdt_bytes(UInt32(tk("xformOp:translate")), UInt32(tk("xformOp:orient"))))),
            f("primChildren", _usdt_out!(w, 41, _usdt_bytes(UInt64(0))))]
    _usdt_spec!(w, "/W", 6, prim)
    attr(name, rep; t="float") = _usdt_spec!(w, "/W." * name, 1, [f("typeName", _usdt_inline(11, tk(t))), f("default", rep)])
    # Inlined scalars.
    attr("b", _usdt_inline(1, 1); t="bool")
    attr("uc", _usdt_inline(2, 200); t="uchar")
    attr("i", _usdt_inline(3, reinterpret(UInt32, Int32(-5))); t="int")
    attr("u", _usdt_inline(4, 4000000000); t="uint")
    attr("i64", _usdt_inline(5, reinterpret(UInt32, Int32(-7))); t="int64")
    attr("h", _usdt_inline(7, reinterpret(UInt16, Float16(-1.5))); t="half")
    attr("f", _usdt_inline(8, reinterpret(UInt32, 0.1f0)))
    attr("d", _usdt_inline(9, reinterpret(UInt32, 0.5f0)); t="double")
    attr("s", _usdt_inline(10, st("str")); t="string")
    attr("tok", _usdt_inline(11, tk("tk")); t="token")
    attr("a", _usdt_inline(12, tk("./t.png")); t="asset")
    attr("v3f", _usdt_inline(24, 0x00fe0201); t="float3")
    attr("v3d", _usdt_inline(23, 0x00030201); t="double3")
    attr("v2h", _usdt_inline(21, UInt32(reinterpret(UInt16, Float16(0.5))) | UInt32(reinterpret(UInt16, Float16(2))) << 16); t="half2")
    attr("m4", _usdt_inline(15, 0x04030201); t="matrix4d")
    # Out-of-line scalars.
    attr("i64o", _usdt_out!(w, 5, _usdt_bytes(Int64(-9000000000))); t="int64")
    attr("do", _usdt_out!(w, 9, _usdt_bytes(0.1)); t="double")
    attr("so", _usdt_out!(w, 10, _usdt_bytes(UInt32(st("outofline")))); t="string")
    attr("v3fo", _usdt_out!(w, 24, _usdt_bytes(1.5f0, -2.25f0, 3.0f0)); t="float3")
    attr("qf", _usdt_out!(w, 17, _usdt_bytes(0.0f0, 0.0f0, 0.7071068f0, 0.7071068f0)); t="quatf")
    attr("m4o", _usdt_out!(w, 15, _usdt_bytes((Float64(i) for i in 1:16)...)); t="matrix4d")
    attr("m2", _usdt_out!(w, 13, _usdt_bytes(1.0, 2.0, 3.0, 4.0)); t="matrix2d")
    attr("dict", _usdt_out!(w, 31, _usdt_bytes(UInt64(0))); t="dictionary")
    # Arrays, uncompressed.
    attr("ints", _usdt_array!(w, 3, 3, _usdt_bytes(Int32(1), Int32(-2), Int32(3))); t="int[]")
    attr("floats", _usdt_array!(w, 8, 2, _usdt_bytes(0.5f0, 0.25f0)); t="float[]")
    attr("points", _usdt_array!(w, 24, 2, _usdt_bytes(0f0, 1f0, 2f0, 3f0, 4f0, 5f0)); t="point3f[]")
    attr("uv", _usdt_array!(w, 20, 1, _usdt_bytes(0.25f0, 0.75f0)); t="texCoord2f[]")
    attr("quats", _usdt_array!(w, 17, 1, _usdt_bytes(0f0, 0f0, 0f0, 1f0)); t="quatf[]")
    attr("halves", _usdt_array!(w, 7, 2, _usdt_bytes(Float16(0.5), Float16(-2))); t="half[]")
    attr("h3s", _usdt_array!(w, 25, 1, _usdt_bytes(Float16(1), Float16(2), Float16(3))); t="half3[]")
    attr("mats", _usdt_array!(w, 15, 1, _usdt_bytes((Float64(i) for i in 1:16)...)); t="matrix4d[]")
    attr("toks", _usdt_array!(w, 11, 2, _usdt_bytes(UInt32(tk("a")), UInt32(tk("a/b")))); t="token[]")
    attr("d3s", _usdt_array!(w, 23, 1, _usdt_bytes(1.0, 2.0, 3.0)); t="double3[]")
    attr("bools", _usdt_array!(w, 1, 2, UInt8[1, 0]); t="bool[]")
    attr("strs", _usdt_array!(w, 10, 1, _usdt_bytes(UInt32(st("s1")))); t="string[]")
    attr("empty", _usdt_rep(3, 0; array=true); t="int[]")
    # Compressed arrays.
    attr("cints", _usdt_out!(w, 3, _usdt_bytes(UInt64(6), _usdt_compressed_ints([0, 1, 2, 3, 1000, -70000])); array=true, compressed=true); t="int[]")
    attr("cfloats", _usdt_out!(w, 8, _usdt_bytes(UInt64(4), UInt8(0x69), _usdt_compressed_ints([1, 2, 3, -4])); array=true, compressed=true))
    attr("lut", _usdt_out!(w, 8, _usdt_bytes(UInt64(4), UInt8(0x74), UInt32(2), 0.5f0, 0.25f0, _usdt_compressed_ints([0, 1, 1, 0])); array=true, compressed=true); t="float[]")
    attr("ci64", _usdt_out!(w, 5, _usdt_bytes(UInt64(3), _usdt_compressed_ints(Int64[1, 9000000000, -3], 8)); array=true, compressed=true); t="int64[]")
    # Time samples: times rep then values; relative offsets.
    times_rep = _usdt_out!(w, 48, _usdt_bytes(UInt64(2), 0.0, 10.0))
    v0 = _usdt_inline(24, 0x00000000)
    v1 = _usdt_out!(w, 24, _usdt_bytes(1.5f0, 2f0, 3f0))
    at = length(w.data)
    # int64 +8 -> times rep at at+8; int64 +8 after the rep -> count and reps.
    append!(w.data, _usdt_bytes(Int64(8), times_rep, Int64(8), UInt64(2), v0, v1))
    _usdt_spec!(w, "/W.xformOp:translate", 1, [f("typeName", _usdt_inline(11, tk("float3"))),
                                               f("timeSamples", _usdt_rep(46, at))])
    # Dictionary with entries: key, offset to the rep.
    d_at = length(w.data)
    val = _usdt_out!(w, 24, _usdt_bytes(1f0, 2f0, 3f0))
    d_at = length(w.data)
    append!(w.data, _usdt_bytes(UInt64(2), UInt32(st("k1")), Int64(8), _usdt_inline(3, 7),
                                UInt32(st("k2")), Int64(8), val))
    _usdt_spec!(w, "/W.meta", 1, [f("typeName", _usdt_inline(11, tk("float"))), f("customData", _usdt_rep(31, d_at))])
    # Relationship and connection (path list ops), prepended.
    _usdt_spec!(w, "/W.material:binding", 8, [f("targetPaths", _usdt_out!(w, 34, _usdt_bytes(UInt8(0x20), UInt64(1), UInt32(1))))])
    _usdt_spec!(w, "/W.inputs:x", 1, [f("typeName", _usdt_inline(11, tk("float"))),
                                       f("connectionPaths", _usdt_out!(w, 34, _usdt_bytes(UInt8(0x03), UInt64(1), UInt32(1))))])
    return _usdt_crate_bytes(w)
end

# USDCParser.parseData(_usdt_fixture_crate()) under three.js r186, verbatim.
const _USDT_W1_THREE =
    "{\"specsByPath\":{\"/\":{\"specType\":n7,\"fields\":{\"defaultPrim\":\"W\",\"upAxis\":\"Z\",\"metersPerUnit\":n0.25,\"primChildren\":[\"W\"]}}," *
    "\"/W\":{\"specType\":n6,\"fields\":{\"specifier\":n0,\"typeName\":\"Xform\",\"variantSelection\":{\"look\":\"red\"},\"apiSchemas\":N," *
    "\"references\":N,\"payload\":N,\"customData\":{},\"xformOpOrder\":[\"xformOp:translate\",\"xformOp:orient\"],\"primChildren\":[]}}," *
    "\"/W.b\":{\"specType\":n1,\"fields\":{\"typeName\":\"bool\",\"default\":T}},\"/W.uc\":{\"specType\":n1,\"fields\":{\"typeName\":\"uchar\"," *
    "\"default\":n200}},\"/W.i\":{\"specType\":n1,\"fields\":{\"typeName\":\"int\",\"default\":n4294967291}},\"/W.u\":{\"specType\":n1," *
    "\"fields\":{\"typeName\":\"uint\",\"default\":n4000000000}},\"/W.i64\":{\"specType\":n1,\"fields\":{\"typeName\":\"int64\"," *
    "\"default\":n4294967289}},\"/W.h\":{\"specType\":n1,\"fields\":{\"typeName\":\"half\",\"default\":n48640}},\"/W.f\":{\"specType\":n1," *
    "\"fields\":{\"typeName\":\"float\",\"default\":n0.10000000149011612}},\"/W.d\":{\"specType\":n1,\"fields\":{\"typeName\":\"double\"," *
    "\"default\":n0.5}},\"/W.s\":{\"specType\":n1,\"fields\":{\"typeName\":\"string\",\"default\":\"str\"}},\"/W.tok\":{\"specType\":n1," *
    "\"fields\":{\"typeName\":\"token\",\"default\":\"tk\"}},\"/W.a\":{\"specType\":n1,\"fields\":{\"typeName\":\"asset\",\"default\":\"./t.png\"}}," *
    "\"/W.v3f\":{\"specType\":n1,\"fields\":{\"typeName\":\"float3\",\"default\":[n1,n2,n-2]}},\"/W.v3d\":{\"specType\":n1," *
    "\"fields\":{\"typeName\":\"double3\",\"default\":n197121}},\"/W.v2h\":{\"specType\":n1,\"fields\":{\"typeName\":\"half2\"," *
    "\"default\":[n0.5,n2]}},\"/W.m4\":{\"specType\":n1,\"fields\":{\"typeName\":\"matrix4d\",\"default\":[n1,n0,n0,n0,n0," *
    "n2,n0,n0,n0,n0,n3,n0,n0,n0,n0,n4]}},\"/W.i64o\":{\"specType\":n1,\"fields\":{\"typeName\":\"int64\",\"default\":n-9000000000}}," *
    "\"/W.do\":{\"specType\":n1,\"fields\":{\"typeName\":\"double\",\"default\":n0.1}},\"/W.so\":{\"specType\":n1,\"fields\":{\"typeName\":\"string\"," *
    "\"default\":\"metersPerUnit\"}},\"/W.v3fo\":{\"specType\":n1,\"fields\":{\"typeName\":\"float3\",\"default\":[n1.5,n-2.25," *
    "n3]}},\"/W.qf\":{\"specType\":n1,\"fields\":{\"typeName\":\"quatf\",\"default\":[n0,n0,n0.7071068286895752,n0.7071068286895752]}}," *
    "\"/W.m4o\":{\"specType\":n1,\"fields\":{\"typeName\":\"matrix4d\",\"default\":[n1,n2,n3,n4,n5,n6,n7,n8,n9,n10,n11," *
    "n12,n13,n14,n15,n16]}},\"/W.m2\":{\"specType\":n1,\"fields\":{\"typeName\":\"matrix2d\",\"default\":N}},\"/W.dict\":{\"specType\":n1," *
    "\"fields\":{\"typeName\":\"dictionary\",\"default\":{}}},\"/W.ints\":{\"specType\":n1,\"fields\":{\"typeName\":\"int[]\"," *
    "\"default\":<Int32Array:1,-2,3>}},\"/W.floats\":{\"specType\":n1,\"fields\":{\"typeName\":\"float[]\",\"default\":<Float32Array:0.5," *
    "0.25>}},\"/W.points\":{\"specType\":n1,\"fields\":{\"typeName\":\"point3f[]\",\"default\":<Float32Array:0,1,2,3,4," *
    "5>}},\"/W.uv\":{\"specType\":n1,\"fields\":{\"typeName\":\"texCoord2f[]\",\"default\":<Float32Array:0.25,0.75>}}," *
    "\"/W.quats\":{\"specType\":n1,\"fields\":{\"typeName\":\"quatf[]\",\"default\":<Float32Array:0,0,0,1>}},\"/W.halves\":{\"specType\":n1," *
    "\"fields\":{\"typeName\":\"half[]\",\"default\":<Float32Array:0.5,-2>}},\"/W.h3s\":{\"specType\":n1,\"fields\":{\"typeName\":\"half3[]\"," *
    "\"default\":<Float32Array:1,2,3>}},\"/W.mats\":{\"specType\":n1,\"fields\":{\"typeName\":\"matrix4d[]\",\"default\":<Float64Array:1," *
    "2,3,4,5,6,7,8,9,10,11,12,13,14,15,16>}},\"/W.toks\":{\"specType\":n1,\"fields\":{\"typeName\":\"token[]\",\"default\":[\"a\"," *
    "\"a/b\"]}},\"/W.d3s\":{\"specType\":n1,\"fields\":{\"typeName\":\"double3[]\",\"default\":[]}},\"/W.bools\":{\"specType\":n1," *
    "\"fields\":{\"typeName\":\"bool[]\",\"default\":[]}},\"/W.strs\":{\"specType\":n1,\"fields\":{\"typeName\":\"string[]\"," *
    "\"default\":[]}},\"/W.empty\":{\"specType\":n1,\"fields\":{\"typeName\":\"int[]\",\"default\":[]}},\"/W.cints\":{\"specType\":n1," *
    "\"fields\":{\"typeName\":\"int[]\",\"default\":<Int32Array:0,1,2,3,1000,-70000>}},\"/W.cfloats\":{\"specType\":n1," *
    "\"fields\":{\"typeName\":\"float\",\"default\":<Float32Array:1,2,3,-4>}},\"/W.lut\":{\"specType\":n1,\"fields\":{\"typeName\":\"float[]\"," *
    "\"default\":<Float32Array:0.5,0.25,0.25,0.5>}},\"/W.ci64\":{\"specType\":n1,\"fields\":{\"typeName\":\"int64[]\"," *
    "\"default\":[]}},\"/W.xformOp:translate\":{\"specType\":n1,\"fields\":{\"typeName\":\"float3\",\"timeSamples\":{\"times\":[n0," *
    "n10],\"values\":[[n0,n0,n0],[n1.5,n2,n3]]}}},\"/W.meta\":{\"specType\":n1,\"fields\":{\"typeName\":\"float\",\"customData\":{}}}," *
    "\"/W.material:binding\":{\"specType\":n8,\"fields\":{\"targetPaths\":[\"/W\"]}},\"/W.inputs:x\":{\"specType\":n1,\"fields\":{\"typeName\":\"float\"," *
    "\"connectionPaths\":[\"/W\"]}}}}"

_usdt_usdc(bytes) = _usdt_canon_data(Diff3D._usdc_parse_data(bytes))

@testset "USDC data model matches three.js USDCParser" begin
    crate = _usdt_fixture_crate()
    # USDCParser.parseData(crate) under three.js r186 reads every spec the
    # same except where it misreads the crate format; each pair is
    # (three.js, Diff3D).
    deviations = [
        # Prim metadata list ops: token, reference and payload list ops are
        # null in three.js (USDCParser.js:1476, 1557).
        "\"apiSchemas\":N,\"references\":N,\"payload\":N" =>
            "\"apiSchemas\":[\"SkelBindingAPI\"],\"references\":[\"@./a.usda@\"],\"payload\":\"@./p.usda@\"",
        # Inlined int and int64 are signed (USDCParser.js:1139 returns the
        # unsigned bits).
        "\"default\":n4294967291" => "\"default\":n-5",
        "\"default\":n4294967289" => "\"default\":n-7",
        # An inlined half is a half, not its bits (USDCParser.js:1229).
        "\"default\":n48640" => "\"default\":n-1.5",
        # An inlined double3 of small integers holds int8 components, as the
        # float3 case three.js handles (USDCParser.js:1185 vs 1229).
        "\"default\":n197121" => "\"default\":[n1,n2,n3]",
        # A non-inlined string indexes the string table (USDCParser.js:1331
        # indexes the token table).
        "\"default\":\"metersPerUnit\"" => "\"default\":\"outofline\"",
        # matrix2d, double3[], bool[], string[] and compressed int64[] values
        # (USDCParser.js:1557, 1721, 1797).
        "\"matrix2d\",\"default\":N" => "\"matrix2d\",\"default\":[n1,n2,n3,n4]",
        "\"double3[]\",\"default\":[]" => "\"double3[]\",\"default\":<Float64Array:1,2,3>",
        "\"bool[]\",\"default\":[]" => "\"bool[]\",\"default\":[T,F]",
        "\"string[]\",\"default\":[]" => "\"string[]\",\"default\":[\"s1\"]",
        "\"int64[]\",\"default\":[]" => "\"int64[]\",\"default\":[n1,n9000000000,n-3]",
        # Dictionaries (USDCParser.js:1424 reads `reader.position`, which
        # does not exist, and drops every entry).
        "\"float\",\"customData\":{}" => "\"float\",\"customData\":{\"k1\":n7,\"k2\":[n1,n2,n3]}"]
    for (js, jl) in deviations
        @test count(js, _USDT_W1_THREE) == 1
    end
    @test _usdt_usdc(crate) == replace(_USDT_W1_THREE, deviations...)
    # Values that three.js reads right: inlined vectors and matrices, out of
    # line scalars, compressed int/float/table arrays, time samples, path
    # list ops (prepended targets; explicit connections).
    specs = Diff3D._usdc_parse_data(crate)
    @test _usdt_canon(specs["/W.v3f"]["fields"]["default"]) == "[n1,n2,n-2]"
    @test _usdt_canon(specs["/W.m4"]["fields"]["default"]) == "[n1,n0,n0,n0,n0,n2,n0,n0,n0,n0,n3,n0,n0,n0,n0,n4]"
    @test _usdt_canon(specs["/W.cints"]["fields"]["default"]) == "<Int32Array:0,1,2,3,1000,-70000>"
    @test _usdt_canon(specs["/W.lut"]["fields"]["default"]) == "<Float32Array:0.5,0.25,0.25,0.5>"
    @test _usdt_canon(specs["/W.xformOp:translate"]["fields"]["timeSamples"]) ==
        "{\"times\":[n0,n10],\"values\":[[n0,n0,n0],[n1.5,n2,n3]]}"
    @test specs["/W.f"]["fields"]["default"] === Float64(0.1f0)
end

@testset "USDC hostile input raises ArgumentError" begin
    crate = _usdt_fixture_crate()
    # Every truncation, and a corrupted magic or TOC offset.
    for n in 0:7:(length(crate) - 1)
        @test _usdt_outcome(() -> Diff3D._usdc_parse_data(crate[1:n])) === :argerr
    end
    bad = copy(crate)
    bad[1] = UInt8('Q')
    @test_throws ArgumentError Diff3D._usdc_parse_data(bad)
    bad = copy(crate)
    bad[17:24] .= 0xff
    @test_throws ArgumentError Diff3D._usdc_parse_data(bad)
    # LZ4 blocks that overrun their output, reach before it, or have a zero
    # offset (three.js stops silently and reads zeros, USDCParser.js:118-167).
    out = UInt8[]
    r = Diff3D._USDCReader(UInt8[0x00, 0x40, 0x61, 0x62, 0x63, 0x64], 0, 8, 0, String[], UInt32[], Int32[],
                           UInt64[], UInt32[], String[], Dict{Int,Any}())
    @test Diff3D._usdc_decompress(r, 0, 6, 4, "t") == UInt8[0x61, 0x62, 0x63, 0x64]
    @test_throws ArgumentError Diff3D._usdc_decompress(r, 0, 6, 3, "t")
    for block in (UInt8[0x00, 0x14, 0x61, 0x02, 0x00], UInt8[0x00, 0x14, 0x61, 0x00, 0x00],
                  UInt8[0x00, 0xf0], UInt8[0x00, 0x50, 0x61])
        r.data = block
        @test_throws ArgumentError Diff3D._usdc_decompress(r, 0, length(block), 64, "t")
    end
    # Integer codes or deltas past the decoded bytes.
    @test_throws ArgumentError Diff3D._usdc_decode_ints(Int32, UInt8[0, 0, 0, 0], 8, "t")
    @test_throws ArgumentError Diff3D._usdc_decode_ints(Int32, UInt8[0, 0, 0, 0, 0x03], 1, "t")
    # Fixed-seed mutation fuzz over the crate bytes.
    rng = _UsdtRng(0xc0de)
    alphabet = UInt8[0x00, 0x01, 0x02, 0x08, 0x10, 0x20, 0x3f, 0x40, 0x7f, 0x80, 0xc0, 0xfe, 0xff]
    outcomes = [_usdt_outcome(() -> Diff3D._usdc_parse_data(_usdt_mutate(rng, crate, alphabet))) for _ in 1:3000]
    @test all(o -> o === :ok || o === :argerr, outcomes)
    @test count(==(:ok), outcomes) > 100
end
