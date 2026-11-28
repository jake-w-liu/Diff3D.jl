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
