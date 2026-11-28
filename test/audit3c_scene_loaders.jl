using Test, Diff3D, Base64

# Oracle: three.js r186 examples/jsm/loaders/VTKLoader.js, 3MFLoader.js and
# ColladaLoader.js (with collada/ColladaParser.js and ColladaComposer.js) run
# under Node 26 on the same bytes as the fixtures below, with a small XML DOM
# standing in for the browser's DOMParser. The numbers marked "three.js" are
# what those loaders returned. Float32 equality reflects that three.js stores
# attributes as 32-bit floats.

const _SL_TITLE = "Diff3D VTK oracle fixture"

_sl_f32(v) = Float32.(v)

# Every call either returns or throws an ArgumentError.
function _sl_returns_or_argument_error(f, data)
    try
        f(data)
        return true
    catch err
        err isa ArgumentError && return true
        @info "non-ArgumentError" typeof(err) sprint(showerror, err)
        return false
    end
end

# A fixed-seed generator (Knuth's MMIX linear congruential constants), so the
# mutations do not depend on the Random stdlib's stream.
mutable struct _SLRng
    state::UInt64
end
function _sl_next!(rng::_SLRng, n::Int)
    rng.state = rng.state * 0x5851f42d4c957f2d + 0x14057b7ef767814f
    return Int((rng.state >> 33) % UInt64(n)) + 1
end
_sl_rand(rng::_SLRng, r::UnitRange{Int}) = first(r) + _sl_next!(rng, length(r)) - 1
_sl_rand(rng::_SLRng, v::AbstractVector) = v[_sl_next!(rng, length(v))]
_sl_rand(rng::_SLRng, ::Type{UInt8}) = UInt8(_sl_next!(rng, 256) - 1)

function _sl_fuzz(f, seeds::Vector{Vector{UInt8}}, n::Int, seed::Int)
    rng = _SLRng(UInt64(seed))
    alphabet = UInt8.(collect("0123456789 -.e<>/\"=&;_"))
    for _ in 1:n
        b = copy(seeds[_sl_rand(rng, 1:length(seeds))])
        for _ in 1:_sl_rand(rng, 1:4)
            isempty(b) && break
            k = _sl_rand(rng, 1:length(b))
            op = _sl_rand(rng, 1:4)
            if op == 1
                b[k] = _sl_rand(rng, UInt8)
            elseif op == 2
                resize!(b, k - 1)
            elseif op == 3
                insert!(b, k, _sl_rand(rng, alphabet))
            else
                deleteat!(b, k)
            end
        end
        _sl_returns_or_argument_error(f, b) || return false
    end
    return true
end

_sl_be(xs, T) = reduce(vcat, [reinterpret(UInt8, [hton(T(x))]) for x in xs]; init=UInt8[])

# ---------------------------------------------------------------- VTK fixtures

const _SL_VTK_ASCII_POLY = """# vtk DataFile Version 3.0
$_SL_TITLE
ASCII
DATASET POLYDATA
POINTS 5 float
0 0 0 1 0 0 1 1 0
0 1 0 0.5 1.5 0.25
POLYGONS 2 9
4 0 1 2 3
3 3 2 4
POINT_DATA 5
COLOR_SCALARS rgb 3
1 0 0 0 1 0
0 0 1 0.5 0.5 0.5
0.2 0.7 0.1
NORMALS Normals float
0 0 1 0 0 1 0 0 1
0 0 1 0.1 0.2 0.97
"""

const _SL_VTK_ASCII_STRIP = """# vtk DataFile Version 3.0
$_SL_TITLE
ASCII
DATASET POLYDATA
POINTS 6 float
0 0 0
1 0 0
0 1 0
1 1 0
0 2 0.5
1 2 -0.5
TRIANGLE_STRIPS 1 7
6 0 1 2 3 4 5
CELL_DATA 1
COLOR_SCALARS cell 3
0.25 0.5 0.75
0.9 0.1 0.3
0.6 0.6 0.2
0.05 0.95 0.5
"""

const _SL_VTK_PTS = [0, 0, 0, 1, 0, 0, 1, 1, 0, 0, 1, 0, 0.5, 0.5, 1]
const _SL_VTK_NRM = [0, 0, 1, 0, 0, 1, 0, 0.6, 0.8, 0.6, 0, 0.8, 0, 0, -1]

function _sl_vtk_binary(cells_header::String, cells::Vector{Int})
    head = "# vtk DataFile Version 3.0\n$_SL_TITLE\nBINARY\nDATASET POLYDATA\nPOINTS 5 float\n"
    return vcat(Vector{UInt8}(head), _sl_be(_SL_VTK_PTS, Float32), UInt8['\n'],
                Vector{UInt8}(cells_header * "\n"), _sl_be(cells, Int32), UInt8['\n'],
                Vector{UInt8}("POINT_DATA 5\nNORMALS Normals float\n"),
                _sl_be(_SL_VTK_NRM, Float32), UInt8['\n'])
end

function _sl_vtp(piece_attrs::String, body::String; root_attrs::String="header_type=\"UInt32\"",
                 appended::String="")
    return """<?xml version="1.0"?>
<VTKFile type="PolyData" version="1.0" byte_order="LittleEndian" $root_attrs>
  <PolyData>
    <Piece $piece_attrs>
$body
    </Piece>
  </PolyData>$appended
</VTKFile>
"""
end

const _SL_VTP_POINTS = "0 0 0 1 0 0 1 1 0 0 1 0 0.5 0.5 1.25"
const _SL_VTP_ASCII = _sl_vtp("NumberOfPoints=\"5\" NumberOfVerts=\"0\" NumberOfPolys=\"3\"", """
      <PointData Normals="Normals">
        <DataArray type="Float32" Name="Normals" NumberOfComponents="3" format="ascii">0 0 1 0 0 1 0 0.6 0.8 0.6 0 0.8 0 0 -1</DataArray>
      </PointData>
      <Points>
        <DataArray type="Float32" Name="Points" NumberOfComponents="3" format="ascii">
          $_SL_VTP_POINTS
        </DataArray>
      </Points>
      <Polys>
        <DataArray type="Int32" Name="connectivity" format="ascii">0 1 2 3 0 1 4 1 2 4</DataArray>
        <DataArray type="Int32" Name="offsets" format="ascii">4 7 10</DataArray>
      </Polys>""")

# Inline base64 binary: UInt32 header, Float32 normals and points, Int64 cells
# (generated with Python's struct/base64 from the values of _SL_VTP_ASCII).
const _SL_VTP_BINARY = _sl_vtp("NumberOfPoints=\"5\" NumberOfPolys=\"3\"", """
      <PointData Normals="N">
        <DataArray type="Float32" Name="Scalars" format="ascii">1 2 3 4 5</DataArray>
        <DataArray type="Float32" Name="N" NumberOfComponents="3" format="binary">PAAAAAAAAAAAAAAAAACAPwAAAAAAAAAAAACAPwAAAACamRk/zcxMP5qZGT8AAAAAzcxMPwAAAAAAAAAAAACAvw==</DataArray>
      </PointData>
      <Points>
        <DataArray type="Float32" Name="Points" NumberOfComponents="3" format="binary">PAAAAAAAAAAAAAAAAAAAAAAAgD8AAAAAAAAAAAAAgD8AAIA/AAAAAAAAAAAAAIA/AAAAAAAAAD8AAAA/AACgPw==</DataArray>
      </Points>
      <Polys>
        <DataArray type="Int64" Name="connectivity" format="binary">UAAAAAAAAAAAAAAAAQAAAAAAAAACAAAAAAAAAAMAAAAAAAAAAAAAAAAAAAABAAAAAAAAAAQAAAAAAAAAAQAAAAAAAAACAAAAAAAAAAQAAAAAAAAA</DataArray>
        <DataArray type="Int64" Name="offsets" format="binary">GAAAAAQAAAAAAAAABwAAAAAAAAAKAAAAAAAAAA==</DataArray>
      </Polys>""")

# zlib-compressed blocks of 24 bytes behind a UInt64 header (header and data
# base64-encoded separately, as VTK writes them); offsets stay ascii.
const _SL_VTP_COMPRESSED = _sl_vtp("NumberOfPoints=\"5\" NumberOfPolys=\"3\"", """
      <Points>
        <DataArray type="Float32" Name="Points" NumberOfComponents="3" format="binary">AwAAAAAAAAAYAAAAAAAAAAwAAAAAAAAADwAAAAAAAAARAAAAAAAAABAAAAAAAAAAeJxjYEAGDfYwFgAHTwDAeJxjYGiwZwBjGICwASGtAj54nGNgYLBnAOMF9gAE/QFe</DataArray>
      </Points>
      <Polys>
        <DataArray type="Int32" Name="connectivity" format="binary">AgAAAAAAAAAYAAAAAAAAABAAAAAAAAAAFgAAAAAAAAATAAAAAAAAAA==eJxjYGBgYARiJiBmZoAAEB8AAHQACHicY2FgYGAEYiYgZgFiAAB8AAw=</DataArray>
        <DataArray type="Int32" Name="offsets" format="ascii">4 7 10</DataArray>
      </Polys>"""; root_attrs="header_type=\"UInt64\" compressor=\"vtkZLibDataCompressor\"")

const _SL_VTP_APPENDED_DATA = "PAAAAAAAAAAAAAAAAAAAAAAAgD8AAAAAAAAAAAAAgD8AAIA/AAAAAAAAAAAAAIA/AAAAAAAAAD8AAAA/AACgPw==KAAAAAAAAAABAAAAAgAAAAMAAAAAAAAAAQAAAAQAAAABAAAAAgAAAAQAAAA=DAAAAAQAAAAHAAAACgAAAA=="
const _SL_VTP_APPENDED = _sl_vtp("NumberOfPoints=\"5\" NumberOfPolys=\"3\"", """
      <Points>
        <DataArray type="Float32" Name="Points" NumberOfComponents="3" format="appended" offset="0"/>
      </Points>
      <Polys>
        <DataArray type="Int32" Name="connectivity" format="appended" offset="88"/>
        <DataArray type="Int32" Name="offsets" format="appended" offset="148"/>
      </Polys>"""; appended="""
  <AppendedData encoding="base64">
   _$_SL_VTP_APPENDED_DATA
  </AppendedData>""")

_sl_vtp_strips(n, conn, offsets) = _sl_vtp("NumberOfPoints=\"5\" NumberOfStrips=\"$n\"", """
      <Points>
        <DataArray type="Float32" Name="Points" NumberOfComponents="3" format="ascii">$_SL_VTP_POINTS</DataArray>
      </Points>
      <Strips>
        <DataArray type="Int32" Name="connectivity" format="ascii">$conn</DataArray>
        <DataArray type="Int32" Name="offsets" format="ascii">$offsets</DataArray>
      </Strips>""")

# Faces as 0-based index triples, the form three.js reports.
_sl_faces(g) = g.indices .- 1

@testset "VTK legacy ASCII matches VTKLoader" begin
    g = Diff3D.parse_vtk(_SL_VTK_ASCII_POLY)
    # three.js: index [0,1,2, 0,2,3, 3,2,4] (fan of the quad, then the triangle)
    @test _sl_faces(g) == [0, 1, 2, 0, 2, 3, 3, 2, 4]
    @test g.n_vertices == 5 && g.n_faces == 3
    @test _sl_f32(g.positions) == Float32[0, 0, 0, 1, 0, 0, 1, 1, 0, 0, 1, 0, 0.5, 1.5, 0.25]
    @test _sl_f32(g.normals) == Float32[0, 0, 1, 0, 0, 1, 0, 0, 1, 0, 0, 1, 0.1, 0.2, 0.97]
    # three.js colour (one per point, Color.setRGB(..., SRGBColorSpace))
    @test isapprox(g.attributes[:color].data,
                   [1, 0, 0, 0, 1, 0, 0, 0, 1, 0.21404114365577698, 0.21404114365577698,
                    0.21404114365577698, 0.03310476616024971, 0.4479884207248688,
                    0.010022825561463833]; atol=1e-7)
    @test Diff3D.load_vtk(let p = tempname(); write(p, _SL_VTK_ASCII_POLY); p end).indices == g.indices

    # A strip with one colour per triangle: VTKLoader.js:372-393 de-indexes the
    # geometry and decodes each cell colour from sRGB twice.
    s = Diff3D.parse_vtk(_SL_VTK_ASCII_STRIP)
    @test s.n_faces == 4 && s.n_vertices == 12 && s.indices == collect(1:12)
    @test _sl_f32(s.positions) == Float32[0, 0, 0, 1, 0, 0, 0, 1, 0, 1, 0, 0, 1, 1, 0, 0, 1, 0,
                                          0, 1, 0, 1, 1, 0, 0, 2, 0.5, 1, 1, 0, 1, 2, -0.5, 0, 2, 0.5]
    c = s.attributes[:color].data
    # three.js colour of each triangle's three vertices
    oracle = [0.0040152170695364475, 0.037649478763341904, 0.23548203706741333,
              0.5827112197875977, 0.000775760505348444, 0.00635977927595377,
              0.08276030421257019, 0.08276030421257019, 0.0025622884277254343,
              0.00030463928123936057, 0.7677792906761169, 0.037649478763341904]
    @test isapprox(c, reduce(vcat, [repeat(oracle[3t-2:3t], 3) for t in 1:4]); atol=1e-7)
end

@testset "VTK legacy binary matches VTKLoader" begin
    g = Diff3D.parse_vtk(_sl_vtk_binary("POLYGONS 2 9", [4, 0, 1, 2, 3, 3, 0, 1, 4]))
    # three.js: index [0,1,2, 0,2,3, 0,1,4]; positions and normals as stored
    @test _sl_faces(g) == [0, 1, 2, 0, 2, 3, 0, 1, 4]
    @test _sl_f32(g.positions) == Float32.(_SL_VTK_PTS)
    @test _sl_f32(g.normals) == Float32.(_SL_VTK_NRM)
    s = Diff3D.parse_vtk(_sl_vtk_binary("TRIANGLE_STRIPS 1 6", [5, 0, 1, 3, 2, 4]))
    # three.js: index [0,1,3, 1,2,3, 3,2,4] (odd strip triangles swap winding)
    @test _sl_faces(s) == [0, 1, 3, 1, 2, 3, 3, 2, 4]
    @test !haskey(s.attributes, :color)
end

@testset "VTK XML PolyData matches VTKLoader" begin
    expected_faces = [0, 1, 2, 0, 2, 3, 0, 1, 4, 1, 2, 4]   # three.js index
    expected_points = Float32[0, 0, 0, 1, 0, 0, 1, 1, 0, 0, 1, 0, 0.5, 0.5, 1.25]
    # three.js normal attribute, read as Float32
    expected_normals = Float32[0, 0, 1, 0, 0, 1, 0, 0.6, 0.8, 0.6, 0, 0.8, 0, 0, -1]
    for (label, text, normals) in (("ascii", _SL_VTP_ASCII, true),
                                   ("inline binary, Int64 cells", _SL_VTP_BINARY, true),
                                   ("zlib blocks, UInt64 header", _SL_VTP_COMPRESSED, false),
                                   ("appended base64", _SL_VTP_APPENDED, false))
        g = Diff3D.parse_vtk(text)
        @test _sl_faces(g) == expected_faces
        @test _sl_f32(g.positions) == expected_points
        @test normals ? _sl_f32(g.normals) == expected_normals : isempty(g.normals)
    end
    # One strip: three.js index [0,1,3, 1,2,3, 3,2,4].
    @test _sl_faces(Diff3D.parse_vtk(_sl_vtp_strips(1, "0 1 3 2 4", "5"))) ==
          [0, 1, 3, 1, 2, 3, 3, 2, 4]
    # Two strips: three.js reads the first strip's indices again for the
    # second (VTKLoader.js:1148-1153 pushes connectivity[s] from 0) and
    # returns [..., 0,1,3]; the second strip's own triangle is (1,2,4).
    @test _sl_faces(Diff3D.parse_vtk(_sl_vtp_strips(2, "0 1 3 2 4 1 2 4", "5 8"))) ==
          [0, 1, 3, 1, 2, 3, 3, 2, 4, 1, 2, 4]
    # byte_order="BigEndian": three.js views the bytes as little-endian;
    # here the declared order is honoured (header and values big-endian).
    be_points = base64encode(vcat(reinterpret(UInt8, [hton(UInt32(60))]),
                                          _sl_be(parse.(Float64, split(_SL_VTP_POINTS)), Float32)))
    be = replace(_SL_VTP_ASCII, "LittleEndian" => "BigEndian",
                 r"format=\"ascii\">\s*0 0 0 1 0 0 1 1 0 0 1 0 0\.5 0\.5 1\.25\s*<" =>
                 "format=\"binary\">$be_points<")
    @test occursin("BigEndian", be) && occursin(be_points, be)
    @test _sl_f32(Diff3D.parse_vtk(be).positions) == expected_points
    # Without header_type the VTK default UInt32 header is read (three.js
    # reads no header then).
    @test _sl_faces(Diff3D.parse_vtk(replace(_SL_VTP_BINARY, "header_type=\"UInt32\"" => ""))) ==
          expected_faces
end

@testset "VTK sections VTKLoader misreads" begin
    head = "# vtk DataFile Version 3.0\nshort\nASCII\nDATASET POLYDATA\n"
    # Data shorter than 250 bytes (three.js throws a RangeError reading 250).
    g = Diff3D.parse_vtk(head * "POINTS 3 float\n0 0 0 1 0 0 0 1 0\nPOLYGONS 1 4\n3 0 1 2\n")
    @test _sl_faces(g) == [0, 1, 2]
    # A point cloud keeps its points (three.js's cell branch empties it).
    p = Diff3D.parse_vtk(head * "POINTS 2 float\n0 0 0 1 2 3\n")
    @test p.n_vertices == 2 && p.positions == [0, 0, 0, 1, 2, 3] && p.n_faces == 0
    # LINES values are not appended to the points before them, and strips and
    # polygons both stay.
    l = Diff3D.parse_vtk(head * "POINTS 4 float\n0 0 0 1 0 0 0 1 0 1 1 0\nLINES 1 3\n2 0 3\n" *
                         "POLYGONS 1 4\n3 0 1 2\nTRIANGLE_STRIPS 1 5\n4 0 1 2 3\n")
    @test l.n_vertices == 4
    @test _sl_faces(l) == [0, 1, 2, 0, 1, 2, 1, 3, 2]
    # A SCALARS section after the colours is not read as colours.
    c = Diff3D.parse_vtk(head * "POINTS 3 float\n0 0 0 1 0 0 0 1 0\nPOLYGONS 1 4\n3 0 1 2\n" *
                         "POINT_DATA 3\nCOLOR_SCALARS c 3\n1 1 1 1 1 1 1 1 1\n" *
                         "SCALARS s float 1\nLOOKUP_TABLE default\n0.5 0.5 0.5\n")
    @test c.attributes[:color].data == ones(9)
    # Strips and polygons of an XML file are both kept (three.js keeps Polys).
    both = replace(_sl_vtp_strips(1, "0 1 3 2 4", "5"), "NumberOfStrips=\"1\"" =>
                   "NumberOfStrips=\"1\" NumberOfPolys=\"1\"")
    both = replace(both, "</Strips>" => "</Strips><Polys><DataArray type=\"Int32\" Name=\"connectivity\" format=\"ascii\">0 1 2</DataArray><DataArray type=\"Int32\" Name=\"offsets\" format=\"ascii\">3</DataArray></Polys>")
    @test _sl_faces(Diff3D.parse_vtk(both)) == [0, 1, 3, 1, 2, 3, 3, 2, 4, 0, 1, 2]
end

@testset "VTK hostile input raises ArgumentError" begin
    head = "# vtk DataFile Version 3.0\nh\nASCII\nDATASET POLYDATA\n"
    bad = Any[
        head * "POINTS 3 float\n0 0 0 1 0 0 0 1 0\nPOLYGONS 1 4\n3 0 1 7\n",      # index past points
        head * "POINTS 3 float\n0 0 0 1 0 0 0 1 0\nPOLYGONS 1 4\n3 0 1\n",        # count exceeds data
        head * "POINTS 3 float\n0 0 0 1 0 0 0 1 0\nPOLYGONS 1 4\n99999999999999999999 0 1 2\n",
        head * "POINTS 1 float\n0 nan 0\n",                                         # NaN coordinate
        head * "POINTS 1 float\n0 1e999 0\n",                                       # infinite coordinate
        "# vtk DataFile Version 3.0\nh\nASCII\nDATASET UNSTRUCTURED_GRID\n",
        head * "POLYGONS 1 4\nOFFSETS vtktypeint64\n0 3\nCONNECTIVITY vtktypeint64\n0 1 2\n",
        "# vtk\n",
        _sl_vtk_binary("POLYGONS 2 9", [4, 0, 1, 2, 3, 3, 0, 1, 9]),               # index past points
        _sl_vtk_binary("POLYGONS 2 9", [4, 0, 1, 2, 3, -3, 0, 1, 4]),              # negative count
        _sl_vtk_binary("POLYGONS 2 9", [4, 0, 1, 2, 3, 30, 0, 1, 4]),              # count past data
        _sl_vtk_binary("POLYGONS 2 9", [4, 0, 1, 2, 3, 3, 0, 1, 4])[1:150],        # truncated
        Vector{UInt8}("# vtk DataFile Version 3.0\nh\nBINARY\nDATASET POLYDATA\nPOINTS 99999999999 float\n\0\0\0\0"),
        Vector{UInt8}("# vtk DataFile Version 3.0\nh\nBINARY\nDATASET POLYDATA\nPOINTS x float\n"),
        Vector{UInt8}("# vtk DataFile Version 3.0\nh\nBINARY\nDATASET POLYDATA\nPOINTS 1 double\n" * "\0"^24),
        replace(_SL_VTP_ASCII, "0 1 2 3 0 1 4 1 2 4" => "0 1 2 3 0 1 4 1 2 -1"),
        replace(_SL_VTP_ASCII, "0 1 2 3 0 1 4 1 2 4" => "0 1 2 3 0 1 4 1 2 5"),
        replace(_SL_VTP_ASCII, "4 7 10" => "4 7 11"),                              # offsets past data
        replace(_SL_VTP_ASCII, "4 7 10" => "4 3 10"),                              # decreasing offsets
        replace(_SL_VTP_ASCII, "NumberOfPoints=\"5\"" => "NumberOfPoints=\"6\""),  # too few points
        replace(_SL_VTP_ASCII, "type=\"Float32\" Name=\"Points\"" => "type=\"Float64\" Name=\"Points\""),
        replace(_SL_VTP_ASCII, "</Polys>" => "</Polys"),                            # malformed XML
        replace(_SL_VTP_BINARY, "AACgPw==" => "AACgPw="),                           # base64 length
        replace(_SL_VTP_BINARY, "PAAAAAAAAAAAAAAAAAAAAAAAgD8" => "PAAAAAAAAA!AAAAAAAAAAAAAgD8"),
        replace(_SL_VTP_COMPRESSED, "zlib" => "lz4", "vtkZLibDataCompressor" => "vtkLZ4DataCompressor"),
        # zip bomb: a header that declares 2^40-byte blocks is refused before inflating
        replace(_SL_VTP_COMPRESSED, "AwAAAAAAAAAYAAAAAAAAAAwAAAAAAAAADwAAAAAAAAARAAAAAAAAABAAAAAAAAAA" =>
                base64encode(reinterpret(UInt8, UInt64[3, 2^40, 2^40, 15, 17, 16]))[1:64]),
        replace(_SL_VTP_APPENDED, "offset=\"148\"" => "offset=\"60\""),
        replace(_SL_VTP_APPENDED, "_PAAAA" => "PAAAA"),
        "<?xml version=\"1.0\"?>\n" * "<a>"^600 * "</a>"^600,                      # deep nesting
        "<?xml version=\"1.0\"?>\n<!DOCTYPE x [<!ENTITY a \"aaaa\">]><VTKFile>&a;</VTKFile>",
        "<?xml version=\"1.0\"?>\n<VTKFile type=\"UnstructuredGrid\"><UnstructuredGrid/></VTKFile>",
    ]
    for (k, data) in enumerate(bad)
        @test_throws ArgumentError Diff3D.parse_vtk(data)
    end
    seeds = Vector{UInt8}[Vector{UInt8}(_SL_VTK_ASCII_POLY), Vector{UInt8}(_SL_VTK_ASCII_STRIP),
                          _sl_vtk_binary("POLYGONS 2 9", [4, 0, 1, 2, 3, 3, 0, 1, 4]),
                          Vector{UInt8}(_SL_VTP_BINARY), Vector{UInt8}(_SL_VTP_COMPRESSED),
                          Vector{UInt8}(_SL_VTP_APPENDED)]
    @test _sl_fuzz(Diff3D.parse_vtk, seeds, 3000, 20261128)
end

function _sl_vtk_grid(m)
    io = IOBuffer()
    np = (m + 1)^2
    print(io, "# vtk DataFile Version 3.0\ngrid\nASCII\nDATASET POLYDATA\nPOINTS $np float\n")
    for j in 0:m, i in 0:m
        println(io, i, " ", j, " 0")
    end
    println(io, "POLYGONS $(m^2) $(5m^2)")
    for j in 0:(m - 1), i in 0:(m - 1)
        a = j * (m + 1) + i
        println(io, "4 ", a, " ", a + 1, " ", a + m + 2, " ", a + m + 1)
    end
    return take!(io)
end

function _sl_allocations(f, data)
    f(data)
    return @allocations f(data)
end

@testset "VTK parsing allocates no memory per vertex" begin
    small = _sl_vtk_grid(16)
    large = _sl_vtk_grid(128)     # 64 times the cells
    @test Diff3D.parse_vtk(large).n_faces == 2 * 128^2
    # Growth of the output vectors is logarithmic in their length.
    @test _sl_allocations(Diff3D.parse_vtk, large) - _sl_allocations(Diff3D.parse_vtk, small) < 80
end

# ---------------------------------------------------------------- 3MF fixtures
# Zip archives are written here from XML strings: stored entries, raw DEFLATE
# made of stored blocks, and a fixed-Huffman literal encoder (RFC 1951 3.2.6),
# so the compressed path is read without a compressor dependency.

_sl_le16(x) = UInt8[x & 0xff, (x >> 8) & 0xff]
_sl_le32(x) = UInt8[x & 0xff, (x >> 8) & 0xff, (x >> 16) & 0xff, (x >> 24) & 0xff]

function _sl_deflate_stored(data::Vector{UInt8})
    out = UInt8[]
    chunks = isempty(data) ? [UInt8[]] : [data[i:min(i + 65534, end)] for i in 1:65535:length(data)]
    for (k, c) in enumerate(chunks)
        n = length(c)
        append!(out, UInt8[k == length(chunks) ? 0x01 : 0x00], _sl_le16(n), _sl_le16(0xffff ⊻ n), c)
    end
    return out
end

mutable struct _SLBits
    out::Vector{UInt8}
    acc::UInt32
    n::Int
end
_SLBits() = _SLBits(UInt8[], 0, 0)
function _sl_put!(w::_SLBits, value::Integer, nbits::Int)       # LSB first
    for k in 0:(nbits - 1)
        w.acc |= UInt32((value >> k) & 1) << w.n
        w.n += 1
        if w.n == 8
            push!(w.out, UInt8(w.acc)); w.acc = 0; w.n = 0
        end
    end
end
_sl_code!(w::_SLBits, code::Integer, nbits::Int) =               # Huffman codes MSB first
    for k in (nbits - 1):-1:0
        _sl_put!(w, (code >> k) & 1, 1)
    end
function _sl_literal!(w::_SLBits, b::UInt8)
    b < 144 ? _sl_code!(w, 0x30 + b, 8) : _sl_code!(w, 0x190 + (b - 144), 9)
end
_sl_flush(w::_SLBits) = (w.n > 0 && push!(w.out, UInt8(w.acc)); w.out)

# One final fixed-Huffman block of literals.
function _sl_deflate_fixed(data::Vector{UInt8})
    w = _SLBits()
    _sl_put!(w, 1, 1); _sl_put!(w, 1, 2)
    foreach(b -> _sl_literal!(w, b), data)
    _sl_code!(w, 0, 7)                                           # end of block (256)
    return _sl_flush(w)
end

# A zero then `copies` matches of length 258 at distance 1: 1 + 258 copies
# bytes from about 1.6 bytes per copy.
function _sl_deflate_zeros(copies::Int)
    w = _SLBits()
    _sl_put!(w, 1, 1); _sl_put!(w, 1, 2)
    _sl_literal!(w, 0x00)
    for _ in 1:copies
        _sl_code!(w, 0xc5, 8)                                    # length 258 (285)
        _sl_code!(w, 0, 5)                                       # distance 1
    end
    _sl_code!(w, 0, 7)
    return _sl_flush(w)
end

# (name, data, method, payload, declared uncompressed size)
_sl_stored(name, data) = (name, Vector{UInt8}(data), 0, Vector{UInt8}(data), sizeof(data))
_sl_deflated(name, data) =
    (name, Vector{UInt8}(data), 8, _sl_deflate_stored(Vector{UInt8}(data)), sizeof(data))
_sl_huffman(name, data) =
    (name, Vector{UInt8}(data), 8, _sl_deflate_fixed(Vector{UInt8}(data)), sizeof(data))

_sl_le64(x) = vcat(_sl_le32(x & 0xffffffff), _sl_le32(x >> 32))

# APPNOTE 4.3: local headers, central directory, end record; with `zip64`
# the sizes and offsets move to zip64 extra fields and records (4.3.14-16, 4.5.3).
function _sl_zip(entries; zip64::Bool=false)
    out = UInt8[]
    central = UInt8[]
    for (name, data, method, payload, usize) in entries
        offset = length(out)
        crc = Diff3D._crc32(data)
        fn = Vector{UInt8}(name)
        extra = zip64 ? vcat(_sl_le16(1), _sl_le16(24), _sl_le64(usize), _sl_le64(length(payload)),
                             _sl_le64(offset)) : UInt8[]
        sizes = zip64 ? vcat(_sl_le32(0xffffffff), _sl_le32(0xffffffff)) :
                        vcat(_sl_le32(length(payload)), _sl_le32(usize))
        common = vcat(_sl_le16(zip64 ? 45 : 20), _sl_le16(0x0800), _sl_le16(method), _sl_le16(0),
                      _sl_le16(0), _sl_le32(crc), sizes, _sl_le16(length(fn)), _sl_le16(length(extra)))
        append!(out, _sl_le32(0x04034b50), common, fn, extra, payload)
        append!(central, _sl_le32(0x02014b50), _sl_le16(45), common, _sl_le16(0), _sl_le16(0),
                _sl_le16(0), _sl_le32(0), _sl_le32(zip64 ? 0xffffffff : offset), fn, extra)
    end
    cd_offset = length(out)
    append!(out, central)
    if zip64
        record = length(out)
        append!(out, _sl_le32(0x06064b50), _sl_le64(44), _sl_le16(45), _sl_le16(45), _sl_le32(0),
                _sl_le32(0), _sl_le64(length(entries)), _sl_le64(length(entries)),
                _sl_le64(length(central)), _sl_le64(cd_offset))
        append!(out, _sl_le32(0x07064b50), _sl_le32(0), _sl_le64(record), _sl_le32(1))
    end
    append!(out, _sl_le32(0x06054b50), _sl_le16(0), _sl_le16(0),
            _sl_le16(zip64 ? 0xffff : length(entries)), _sl_le16(zip64 ? 0xffff : length(entries)),
            _sl_le32(zip64 ? 0xffffffff : length(central)), _sl_le32(zip64 ? 0xffffffff : cd_offset),
            _sl_le16(0))
    return out
end

const _SL_CONTENT_TYPES = """<?xml version="1.0" encoding="UTF-8"?>
<Types xmlns="http://schemas.openxmlformats.org/package/2006/content-types"><Default Extension="rels" ContentType="application/vnd.openxmlformats-package.relationships+xml"/><Default Extension="model" ContentType="application/vnd.ms-package.3dmanufacturing-3dmodel+xml"/><Default Extension="png" ContentType="image/png"/></Types>"""

_sl_rels(target) = """<?xml version="1.0" encoding="UTF-8"?>
<Relationships xmlns="http://schemas.openxmlformats.org/package/2006/relationships"><Relationship Target="$target" Id="rel0" Type="http://schemas.microsoft.com/3dmanufacturing/2013/01/3dmodel"/></Relationships>"""

const _SL_TMF_NS = "xmlns=\"http://schemas.microsoft.com/3dmanufacturing/core/2015/02\" " *
                   "xmlns:m=\"http://schemas.microsoft.com/3dmanufacturing/material/2015/02\""

_sl_model(resources, build) = """<?xml version="1.0" encoding="UTF-8"?>
<model unit="millimeter" xml:lang="en-US" $_SL_TMF_NS>
 <metadata name="Title">Diff3D fixture</metadata>
 <resources>
$resources
 </resources>
 <build>
$build
 </build>
</model>"""

const _SL_TETRA_VERTICES = """<vertices><vertex x="0" y="0" z="0"/><vertex x="1" y="0" z="0"/><vertex x="0" y="1" z="0"/><vertex x="0" y="0" z="1.5"/></vertices>"""

_sl_tri(v1, v2, v3; attrs="") = "<triangle v1=\"$v1\" v2=\"$v2\" v3=\"$v3\" $attrs/>"
_sl_tetra_triangles(a=("", "", "", "")) = "<triangles>" * _sl_tri(0, 2, 1; attrs=a[1]) *
    _sl_tri(0, 1, 3; attrs=a[2]) * _sl_tri(1, 2, 3; attrs=a[3]) * _sl_tri(0, 3, 2; attrs=a[4]) *
    "</triangles>"
_sl_tetra_object(id; attrs="", tri_attrs=("", "", "", "")) =
    "<object id=\"$id\" type=\"model\" $attrs><mesh>$_SL_TETRA_VERTICES$(_sl_tetra_triangles(tri_attrs))</mesh></object>"

function _sl_3mf(model::String; rels=_sl_rels("/3D/3dmodel.model"), extra=Any[], pack=_sl_stored,
                 zip64::Bool=false)
    return _sl_zip(Any[_sl_stored("[Content_Types].xml", _SL_CONTENT_TYPES),
                       pack("_rels/.rels", rels), pack("3D/3dmodel.model", model), extra...]; zip64)
end

const _SL_TMF_BASIC = _sl_3mf(_sl_model(_sl_tetra_object(1; attrs="name=\"tetra\""),
    "  <item objectid=\"1\" transform=\"2 0 0 0 0 2 0 -2 0 10 20 30\"/>"))

const _SL_TMF_MATERIALS = _sl_3mf(_sl_model("""
  <basematerials id="5"><base name="red" displaycolor="#FF0000"/><base name="halfblue" displaycolor="#0000FF80"/></basematerials>
  <m:pbmetallicdisplayproperties id="8"><m:pbmetallic name="a" metallicness="0.25" roughness="0.75"/></m:pbmetallicdisplayproperties>
  <basematerials id="6"><base name="metal" displaycolor="#808080" displaypropertiesid="8"/></basematerials>
  <m:colorgroup id="7"><m:color color="#FF8000"/><m:color color="#00FF00FF"/><m:color color="#3366CC"/></m:colorgroup>
  <object id="2" type="model" pid="5" pindex="1" name="painted"><mesh>
   <vertices><vertex x="0" y="0" z="0"/><vertex x="1" y="0" z="0"/><vertex x="0" y="1" z="0"/><vertex x="0" y="0" z="1.5"/><vertex x="0.5" y="0.5" z="0.5"/></vertices>
   <triangles>$(_sl_tri(0, 2, 1))$(_sl_tri(0, 1, 3; attrs="p1=\"0\""))$(_sl_tri(1, 2, 3; attrs="pid=\"7\" p1=\"0\" p2=\"1\" p3=\"2\""))$(_sl_tri(0, 3, 2; attrs="pid=\"7\" p1=\"2\""))$(_sl_tri(0, 1, 4; attrs="pid=\"6\" p1=\"0\""))$(_sl_tri(1, 2, 4; attrs="pid=\"99\""))</triangles>
  </mesh></object>
  $(_sl_tetra_object(3; attrs="name=\"mixed\"", tri_attrs=("", "pid=\"7\" p1=\"1\"", "", "")))""",
    "  <item objectid=\"2\"/><item objectid=\"3\"/>"))

const _SL_TMF_COMPONENTS = _sl_3mf(_sl_model("""
  $(_sl_tetra_object(1; attrs="name=\"leaf\""))
  <object id="2" type="model" name="pair"><components><component objectid="1" transform="1 0 0 0 1 0 0 0 1 1 0 0"/><component objectid="1" transform="0 2 0 -2 0 0 0 0 2 0 0 0"/></components></object>
  <object id="3" type="model"><components><component objectid="2" transform="1 0 0 0 1 0 0 0 1 0 0 5"/><component objectid="1"/></components></object>""",
    "  <item objectid=\"3\" transform=\"0.5 0 0 0 0.5 0 0 0 0.5 -1 -2 -3\"/><item objectid=\"1\"/>"))

# Rows are 1:1 with the image as stored (row 1 is the top row of the PNG).
const _SL_TMF_PNG = Diff3D._png_encode_bytes(cat([1.0 0.0; 0.0 1.0], [0.0 1.0; 0.0 0.0],
                                                 [0.0 0.0; 1.0 0.0]; dims=3))

const _SL_TMF_TEXTURE = _sl_3mf(_sl_model("""
  <m:texture2d id="20" path="/3D/Texture/tex.png" contenttype="image/png" tilestyleu="mirror" tilestylev="clamp" filter="nearest"/>
  <m:texture2dgroup id="21" texid="20"><m:tex2coord u="0" v="0"/><m:tex2coord u="1" v="0"/><m:tex2coord u="0.25" v="0.75"/></m:texture2dgroup>
  <m:texture2d id="22" path="/3D/Texture/tex.png" contenttype="image/png"/>
  <m:texture2dgroup id="23" texid="22"><m:tex2coord u="0.5" v="0.5"/><m:tex2coord u="2" v="-1"/></m:texture2dgroup>
  $(_sl_tetra_object(1; attrs="pid=\"21\"", tri_attrs=("p1=\"0\" p2=\"1\" p3=\"2\"", "p1=\"2\" p2=\"1\" p3=\"0\"", "p1=\"1\" p2=\"1\" p3=\"1\"", "p1=\"0\" p2=\"0\" p3=\"2\"")))
  $(_sl_tetra_object(4; tri_attrs=("pid=\"23\" p1=\"0\" p2=\"1\" p3=\"0\"", "pid=\"23\" p1=\"1\" p2=\"0\" p3=\"1\"", "pid=\"23\" p1=\"0\" p2=\"0\" p3=\"0\"", "pid=\"23\" p1=\"1\" p2=\"1\" p3=\"1\"")))""",
    "  <item objectid=\"1\"/><item objectid=\"4\"/>");
    extra=Any[_sl_stored("3D/_rels/3dmodel.model.rels", _sl_rels("/3D/Texture/tex.png")),
              _sl_stored("3D/Texture/tex.png", _SL_TMF_PNG)])

const _SL_TMF_SUB_MODEL = _sl_model(_sl_tetra_object(7; attrs="name=\"sub\""), "")
const _SL_TMF_SUBMODEL = _sl_3mf(_sl_model("""
  <object id="8" type="model" name="assembly"><components><component objectid="7" transform="1 0 0 0 0 1 0 -1 0 0 0 2"/></components></object>""",
    "  <item objectid=\"8\" transform=\"1 0 0 0 1 0 0 0 1 3 0 0\"/>"); pack=_sl_huffman,
    extra=Any[_sl_deflated("3D/Objects/part.model", _SL_TMF_SUB_MODEL)])

const _SL_TMF_FIXTURES = ["basic.3mf" => _SL_TMF_BASIC, "materials.3mf" => _SL_TMF_MATERIALS,
                          "components.3mf" => _SL_TMF_COMPONENTS, "texture.3mf" => _SL_TMF_TEXTURE,
                          "submodel.3mf" => _SL_TMF_SUBMODEL]

_sl_rgb(m) = [m.color.r, m.color.g, m.color.b]
_sl_xyz(v) = [v.x, v.y, v.z]

# Edge cases of 3MFLoader's own logic, also run through three.js.
const _SL_TMF_EDGE = [
    # Objects share one id map across parts and are built in ascending id
    # order: root object 9 replaces the sub model's 9 before object 10 uses it.
    "collide.3mf" => _sl_3mf(_sl_model("""
      <object id="10" type="model" name="ten"><components><component objectid="9"/><component objectid="5"/></components></object>
      $(_sl_tetra_object(9; attrs="name=\"rootnine\""))""", "  <item objectid=\"10\"/><item objectid=\"9\"/>");
        extra=Any[_sl_stored("3D/Objects/a.model", _sl_model(_sl_tetra_object(9; attrs="name=\"subnine\"") *
                                                             _sl_tetra_object(5; attrs="name=\"subfive\""), ""))]),
    # The last file matching each pattern wins; a root model that is not the
    # last match is never read.
    "patterns.3mf" => _sl_zip(Any[_sl_stored("_rels/.rels", _sl_rels("/3D/missing.model")),
        _sl_stored("3D/a.model", "not xml <"),
        _sl_stored("3D/3dmodel.model", _sl_model(_sl_tetra_object(1), "  <item objectid=\"1\"/>")),
        _sl_stored("extra/_rels/.rels", _sl_rels("/3D/3dmodel.model"))]),
    # Mirror, singular, shear and general transforms (Matrix4.decompose).
    "transforms.3mf" => _sl_3mf(_sl_model(_sl_tetra_object(1), join([
        "  <item objectid=\"1\" transform=\"-1 0 0 0 1 0 0 0 1 0 0 0\"/>",
        "  <item objectid=\"1\" transform=\"0 0 0 0 1 0 0 0 1 1 2 3\"/>",
        "  <item objectid=\"1\" transform=\"1 0 0 0.5 1 0 0 0 1 0 0 0\"/>",
        "  <item objectid=\"1\" transform=\"0.36 0.48 -0.8 -0.8 0.6 0 0.48 0.64 0.6 7 -8 9\"/>"], "\n"))),
    # A texture group whose texid names no texture2d has no map; a repeated
    # object id keeps the last object.
    "nomap.3mf" => _sl_3mf(_sl_model("""
      <m:texture2dgroup id="3" texid="404"><m:tex2coord u="0" v="0"/></m:texture2dgroup>
      $(_sl_tetra_object(2; attrs="pid=\"3\" pindex=\"0\" name=\"textured\""))
      $(_sl_tetra_object(1; attrs="name=\"first\""))
      $(_sl_tetra_object(1; attrs="name=\"second\""))""", "  <item objectid=\"1\"/><item objectid=\"2\"/>")),
    "zip64.3mf" => _sl_3mf(_sl_model(_sl_tetra_object(1; attrs="name=\"z\""), "  <item objectid=\"1\"/>");
                           pack=_sl_deflated, zip64=true),
]

_sl_tmf(resources, build="  <item objectid=\"1\"/>"; kwargs...) = _sl_3mf(_sl_model(resources, build); kwargs...)
_sl_pose(o) = (_sl_xyz(o.position), [o.rotation.x, o.rotation.y, o.rotation.z], _sl_xyz(o.scale))
const _SL_TETRA_POINTS = Float32[0, 0, 0, 1, 0, 0, 0, 1, 0, 0, 0, 1.5]
const _SL_TETRA_FACES = [0, 2, 1, 0, 1, 3, 1, 2, 3, 0, 3, 2]

# three.js: an object without properties is a Group holding one indexed Mesh
# with a white, flat-shaded MeshPhongMaterial (3MFLoader.js:1282-1298).
function _sl_is_default_tetra(m)
    return m isa Mesh && _sl_faces(m.geometry) == _SL_TETRA_FACES &&
           _sl_f32(m.geometry.positions) == _SL_TETRA_POINTS && m.material isa MeshPhongMaterial &&
           _sl_rgb(m.material) == [1, 1, 1] && m.flat_shading === true && isempty(m.children)
end

@testset "3MF objects, transforms and components match ThreeMFLoader" begin
    s = Diff3D.parse_3mf(_SL_TMF_BASIC)
    @test s isa Group && s.name == "" && length(s.children) == 1
    item = s.children[1]
    # three.js: Group "tetra" at (10,20,30), rotation (π/2,0,0), scale 2
    @test item isa Group && item.name == "tetra"
    pos, rot, scl = _sl_pose(item)
    @test pos == [10, 20, 30] && isapprox(rot, [1.5707963267948966, 0, 0]; atol=1e-15) && scl == [2, 2, 2]
    @test length(item.children) == 1 && _sl_is_default_tetra(item.children[1])
    @test item.children[1].name == "tetra"
    path = tempname() * ".3mf"
    write(path, _SL_TMF_BASIC)
    @test Diff3D.load_3mf(path).children[1].name == "tetra"

    c = Diff3D.parse_3mf(_SL_TMF_COMPONENTS)
    # three.js tree: [Group "" (-1,-2,-3) scale 0.5 [pair (0,0,5) [leaf (1,0,0),
    # leaf rot z π/2 scale 2], leaf], leaf]
    @test length(c.children) == 2
    outer, leaf = c.children
    @test outer.name == "" && _sl_pose(outer) == ([-1, -2, -3], [0, 0, 0], [0.5, 0.5, 0.5])
    @test leaf.name == "leaf" && _sl_pose(leaf) == ([0, 0, 0], [0, 0, 0], [1, 1, 1])
    pair, inner_leaf = outer.children
    @test pair.name == "pair" && _sl_pose(pair) == ([0, 0, 5], [0, 0, 0], [1, 1, 1])
    @test inner_leaf.name == "leaf" && _sl_is_default_tetra(only(inner_leaf.children))
    a, b = pair.children
    @test _sl_pose(a) == ([1, 0, 0], [0, 0, 0], [1, 1, 1])
    pos, rot, scl = _sl_pose(b)
    @test pos == [0, 0, 0] && isapprox(rot, [0, 0, 1.5707963267948966]; atol=1e-15) &&
          isapprox(scl, [2, 2, 2]; atol=1e-15)
    @test all(_sl_is_default_tetra ∘ only, (a.children, b.children, leaf.children))
    # Clones share the geometry (Object3D.clone keeps references).
    @test only(a.children).geometry === only(leaf.children).geometry

    # Sub-model parts (fixed-Huffman deflated) are read before the root model.
    sub = Diff3D.parse_3mf(_SL_TMF_SUBMODEL)
    assembly = only(sub.children)
    @test assembly.name == "assembly" && _sl_pose(assembly) == ([3, 0, 0], [0, 0, 0], [1, 1, 1])
    part = only(assembly.children)
    pos, rot, scl = _sl_pose(part)
    @test part.name == "sub" && pos == [0, 0, 2] && isapprox(rot, [1.5707963267948966, 0, 0]; atol=1e-15)
    @test _sl_is_default_tetra(only(part.children))

    # Edge cases, each with its three.js result.
    edge = Dict(_SL_TMF_EDGE)
    collide = Diff3D.parse_3mf(edge["collide.3mf"])
    # three.js: [ten [rootnine, subfive], rootnine] (ids in ascending order,
    # one id map for every part: 3MFLoader.js:1709-1757)
    @test [o.name for o in collide.children] == ["ten", "rootnine"]
    @test [o.name for o in collide.children[1].children] == ["rootnine", "subfive"]
    # three.js: the last _rels/.rels names the model; 3D/a.model (not the
    # last root-model match) is never parsed.
    @test _sl_is_default_tetra(only(only(Diff3D.parse_3mf(edge["patterns.3mf"]).children).children))
    t = Diff3D.parse_3mf(edge["transforms.3mf"]).children
    # three.js Matrix4.decompose: a negative determinant negates scale x; a
    # singular matrix keeps the translation with identity rotation and scale.
    @test _sl_pose(t[1]) == ([0, 0, 0], [0, 0, 0], [-1, 1, 1])
    @test _sl_pose(t[2]) == ([1, 2, 3], [0, 0, 0], [1, 1, 1])
    pos, rot, scl = _sl_pose(t[3])
    @test isapprox(rot, [0, 0, -0.22559329524797242]; atol=1e-14) &&
          isapprox(scl, [1, 1.118033988749895, 1]; atol=1e-14)
    pos, rot, scl = _sl_pose(t[4])
    @test pos == [7, -8, 9] &&
          isapprox(rot, [-0.8176450458327025, 0.5006547124045883, 1.147942400661956]; atol=1e-14) &&
          isapprox(scl, [1, 1, 1]; atol=1e-14)
    nomap = Diff3D.parse_3mf(edge["nomap.3mf"])
    # three.js: the repeated id 1 keeps the last object ("second"); a texid
    # naming no texture2d gives a material without a map (3MFLoader.js:1080-1084).
    @test [o.name for o in nomap.children] == ["second", "textured"]
    textured = only(nomap.children[2].children)
    @test textured.material isa MeshPhongMaterial && textured.material.map === nothing
    @test only(Diff3D.parse_3mf(edge["zip64.3mf"]).children).name == "z"
end

@testset "3MF materials, colours and textures match ThreeMFLoader" begin
    s = Diff3D.parse_3mf(_SL_TMF_MATERIALS)
    painted, mixed = s.children
    @test painted.name == "painted" && length(painted.children) == 4
    @test all(m -> m.name == "painted" && m.flat_shading === true, painted.children)
    red, halfblue, metal, colours = painted.children
    # three.js order: basematerials 5 (index 0, then 1), basematerials 6,
    # colorgroup 7; pid 99 names no resource and is skipped.
    @test red.material isa MeshPhongMaterial && _sl_rgb(red.material) == [1, 0, 0]
    @test red.material.opacity == 1 && !red.material.transparent
    @test _sl_f32(red.geometry.positions) == Float32[0, 0, 0, 1, 0, 0, 0, 0, 1.5]
    @test _sl_faces(red.geometry) == [0, 1, 2]
    # three.js: opacity parseInt("80", 16) / 255 = 0.5019607843137255, not transparent
    @test _sl_rgb(halfblue.material) == [0, 0, 1] && halfblue.material.opacity == 0.5019607843137255
    @test !halfblue.material.transparent
    @test _sl_f32(halfblue.geometry.positions) == Float32[0, 0, 0, 0, 1, 0, 1, 0, 0]
    # three.js: MeshStandardMaterial color #808080 (sRGB) = 0.21586050010324417
    @test metal.material isa MeshStandardMaterial
    @test isapprox(_sl_rgb(metal.material), fill(0.21586050010324417, 3); atol=1e-15)
    @test metal.material.metalness == 0.25 && metal.material.roughness == 0.75
    @test _sl_f32(metal.geometry.positions) == Float32[0, 0, 0, 1, 0, 0, 0.5, 0.5, 0.5]
    @test colours.material isa MeshPhongMaterial && colours.material.vertex_colors
    @test _sl_f32(colours.geometry.positions) ==
          Float32[1, 0, 0, 0, 1, 0, 0, 0, 1.5, 0, 0, 0, 0, 0, 1.5, 0, 1, 0]
    # three.js color attribute (Float32): #FF8000, #00FF00 (alpha ignored),
    # #3366CC, then #3366CC for all corners of the triangle with p1 only.
    blue = [0.03310476616024971, 0.13286831974983215, 0.6038273572921753]
    @test isapprox(colours.geometry.attributes[:color].data,
                   vcat([1, 0.2158605009317398, 0], [0, 1, 0], blue, blue, blue, blue); atol=1e-7)
    # three.js: the colour mesh, then the default mesh of every triangle
    # (key "7" precedes "default", 3MFLoader.js:1407).
    @test mixed.name == "mixed" && length(mixed.children) == 2
    @test isapprox(mixed.children[1].geometry.attributes[:color].data, repeat([0, 1, 0], 3); atol=1e-15)
    @test _sl_f32(mixed.children[1].geometry.positions) == Float32[0, 0, 0, 1, 0, 0, 0, 0, 1.5]
    @test _sl_is_default_tetra(mixed.children[2])

    t = Diff3D.parse_3mf(_SL_TMF_TEXTURE)
    first_mesh = only(t.children[1].children)
    second_mesh = only(t.children[2].children)
    # three.js uv attribute
    @test _sl_f32(first_mesh.geometry.uvs) ==
          Float32[0, 0, 1, 0, 0.25, 0.75, 0.25, 0.75, 1, 0, 0, 0, 1, 0, 1, 0, 1, 0, 0, 0, 0, 0, 0.25, 0.75]
    @test _sl_f32(first_mesh.geometry.uvs) |> length == 2 * first_mesh.geometry.n_vertices
    @test _sl_f32(second_mesh.geometry.uvs) ==
          Float32[0.5, 0.5, 2, -1, 0.5, 0.5, 2, -1, 0.5, 0.5, 2, -1, 0.5, 0.5, 0.5, 0.5, 0.5, 0.5, 2, -1, 2, -1, 2, -1]
    @test _sl_f32(first_mesh.geometry.positions) ==
          Float32[0, 0, 0, 0, 1, 0, 1, 0, 0, 0, 0, 0, 1, 0, 0, 0, 0, 1.5, 1, 0, 0, 0, 1, 0, 0, 0, 1.5, 0, 0, 0, 0, 0, 1.5, 0, 1, 0]
    # three.js: wrapS MirroredRepeat (1002), wrapT ClampToEdge (1001), Nearest
    # filters (1003) without mipmaps; the default filter is Linear /
    # LinearMipmapLinear (1006/1008) with mipmaps and Repeat wrapping (1000).
    tex = first_mesh.material.map
    @test tex isa Texture && tex.wrap_s == :mirror && tex.wrap_t == :clamp
    @test tex.mag_filter == :nearest && tex.min_filter == :nearest && isempty(tex.mipmaps)
    @test tex.colorspace == :srgb
    tex2 = second_mesh.material.map
    @test tex2.wrap_s == :repeat && tex2.wrap_t == :repeat
    @test tex2.mag_filter == :linear && tex2.min_filter == :linear_mipmap_linear && !isempty(tex2.mipmaps)
    # TextureLoader (flipY): the decoded rows as Diff3D's TextureLoader keeps them.
    @test size(tex.data, 1) == 2 && size(tex.data, 2) == 2
    @test tex.data[1, 1, 1:3] == [1, 0, 0] && tex.data[1, 2, 1:3] == [0, 1, 0] &&
          tex.data[2, 1, 1:3] == [0, 0, 1]
end

@testset "3MF input ThreeMFLoader misreads" begin
    # A texture triangle without p1 takes the object's pindex: three.js reads
    # uvs[undefined] (3MFLoader.js:1187-1194) and stores NaN.
    tex = _sl_tmf("""
      <m:texture2d id="20" path="/3D/Texture/tex.png" contenttype="image/png"/>
      <m:texture2dgroup id="21" texid="20"><m:tex2coord u="0.1" v="0.2"/><m:tex2coord u="0.3" v="0.4"/></m:texture2dgroup>
      $(_sl_tetra_object(1; attrs="pid=\"21\" pindex=\"1\"", tri_attrs=("", "p1=\"0\"", "p1=\"0\" p2=\"1\"", "")))""";
        extra=Any[_sl_stored("3D/_rels/3dmodel.model.rels", _sl_rels("/3D/Texture/tex.png")),
                  _sl_stored("3D/Texture/tex.png", _SL_TMF_PNG)])
    uv = only(only(Diff3D.parse_3mf(tex).children).children).geometry.uvs
    @test _sl_f32(uv) == Float32[0.3, 0.4, 0.3, 0.4, 0.3, 0.4,   # pindex 1 for every corner
                                 0.1, 0.2, 0.1, 0.2, 0.1, 0.2,   # p1 for p2 and p3
                                 0.1, 0.2, 0.3, 0.4, 0.1, 0.2,
                                 0.3, 0.4, 0.3, 0.4, 0.3, 0.4]
    # Any whitespace separates transform values; three.js splits on one space
    # (3MFLoader.js:736) and builds NaN from "1  0".
    spaced = _sl_tmf(_sl_tetra_object(1), "  <item objectid=\"1\" transform=\" 1  0 0\t0 1 0 0 0 1 4 5 6 \"/>")
    @test _sl_pose(only(Diff3D.parse_3mf(spaced).children)) == ([4, 5, 6], [0, 0, 0], [1, 1, 1])
end

@testset "3MF hostile input raises ArgumentError" begin
    good_model = _sl_model(_sl_tetra_object(1), "  <item objectid=\"1\"/>")
    good = _sl_3mf(good_model)
    eocd = length(good) - 21
    bad = Any[
        UInt8[], Vector{UInt8}("PK\x03\x04"), UInt8.(1:100), good[1:(end ÷ 2)], good[1:(end - 1)],
        # central directory claiming more entries than it holds
        vcat(good[1:(eocd + 7)], _sl_le16(9), _sl_le16(9), good[(eocd + 12):end]),
        _sl_zip(Any[("_rels/.rels", Vector{UInt8}(_sl_rels("/3D/3dmodel.model")), 12, UInt8[1], 1)]),
        # a deflate stream that inflates past its declared size (zip bomb)
        _sl_zip(Any[_sl_stored("_rels/.rels", _sl_rels("/3D/3dmodel.model")),
            ("3D/3dmodel.model", UInt8[], 8, _sl_deflate_zeros(4000), 100)]),
        # a declared size past the archive limit is refused before inflating
        _sl_zip(Any[_sl_stored("_rels/.rels", _sl_rels("/3D/3dmodel.model")),
            ("3D/3dmodel.model", UInt8[], 8, _sl_deflate_zeros(10), 0xfffffff0)]),
        _sl_zip(Any[_sl_stored("3D/3dmodel.model", good_model)]),                           # no _rels/.rels
        _sl_zip(Any[_sl_stored("_rels/.rels", _sl_rels("/3D/3dmodel.model"))]),              # no root model
        _sl_3mf(good_model; rels=_sl_rels("/3D/other.model")),                               # missing target
        _sl_3mf(good_model; rels=_sl_rels("/3D/3dmodel.xml")),                               # no model target
        _sl_3mf(replace(good_model, "</model>" => "")),                                      # malformed XML
        _sl_3mf(replace(good_model, r"<build>.*</build>"s => "")),                           # no build
        _sl_tmf(_sl_tetra_object(1), "  <item objectid=\"2\"/>"),                            # undefined item
        _sl_tmf(_sl_tetra_object(1), "  <item/>"),
        _sl_tmf(replace(_sl_tetra_object(1), "v3=\"3\"" => "v3=\"4\"")),                      # vertex past end
        _sl_tmf(replace(_sl_tetra_object(1), "v3=\"3\"" => "v3=\"-1\"")),
        _sl_tmf(replace(_sl_tetra_object(1), "v3=\"3\"" => "v3=\"x\"")),
        _sl_tmf(replace(_sl_tetra_object(1), "v3=\"3\"" => "v3=\"99999999999999999999999\"")),
        _sl_tmf(replace(_sl_tetra_object(1), "z=\"1.5\"" => "z=\"abc\"")),                   # NaN coordinate
        _sl_tmf(replace(_sl_tetra_object(1), "z=\"1.5\"" => "")),
        _sl_tmf(replace(_sl_tetra_object(1), "id=\"1\"" => "")),                             # object without id
        _sl_tmf("<object id=\"1\" type=\"model\"/>"),                                        # no mesh or components
        _sl_tmf(_sl_tetra_object(1), "  <item objectid=\"1\" transform=\"1 0 0 0 1 0 0 0 1 0 0\"/>"),
        _sl_tmf(_sl_tetra_object(1), "  <item objectid=\"1\" transform=\"1 0 0 0 1 0 0 0 1 0 0 NaN\"/>"),
        _sl_tmf(_sl_tetra_object(1), "  <item objectid=\"1\" transform=\"1 0 0 0 1 0 0 0 1 0 0 0 1\"/>"),
        # property indices outside their groups, invalid colours and PBR values
        _sl_tmf("<basematerials id=\"5\"><base name=\"a\" displaycolor=\"#FF0000\"/></basematerials>" *
                _sl_tetra_object(1; attrs="pid=\"5\"", tri_attrs=("p1=\"1\"", "", "", ""))),
        _sl_tmf("<basematerials id=\"5\"><base name=\"a\" displaycolor=\"#FF0000\"/></basematerials>" *
                _sl_tetra_object(1; attrs="pid=\"5\"")),                                     # no p1, no pindex
        _sl_tmf("<basematerials id=\"5\"><base name=\"a\" displaycolor=\"#FF0000\"/></basematerials>" *
                _sl_tetra_object(1; attrs="pid=\"5\" pindex=\"00\"")),
        _sl_tmf("<basematerials id=\"5\"><base name=\"a\"/></basematerials>" *
                _sl_tetra_object(1; attrs="pid=\"5\" pindex=\"0\"")),                        # no displaycolor
        _sl_tmf("<basematerials id=\"5\"><base name=\"a\" displaycolor=\"#GG0000\"/></basematerials>" *
                _sl_tetra_object(1; attrs="pid=\"5\" pindex=\"0\"")),
        _sl_tmf("<basematerials id=\"5\"><base name=\"a\" displaycolor=\"#FF0000ZZ\"/></basematerials>" *
                _sl_tetra_object(1; attrs="pid=\"5\" pindex=\"0\"")),                        # NaN opacity
        _sl_tmf("<m:pbmetallicdisplayproperties id=\"8\"/><basematerials id=\"5\"><base name=\"a\" displaycolor=\"#FF0000\" displaypropertiesid=\"8\"/></basematerials>" *
                _sl_tetra_object(1; attrs="pid=\"5\" pindex=\"0\"")),
        _sl_tmf("<m:pbmetallicdisplayproperties id=\"8\"><m:pbmetallic name=\"a\" metallicness=\"0\" roughness=\"2\"/></m:pbmetallicdisplayproperties><basematerials id=\"5\"><base name=\"a\" displaycolor=\"#FF0000\" displaypropertiesid=\"8\"/></basematerials>" *
                _sl_tetra_object(1; attrs="pid=\"5\" pindex=\"0\"")),
        _sl_tmf("<m:colorgroup id=\"7\"><m:color color=\"#FF0000\"/></m:colorgroup>" *
                _sl_tetra_object(1; attrs="pid=\"7\"", tri_attrs=("p1=\"0\" p2=\"3\"", "", "", ""))),
        _sl_tmf("<m:colorgroup id=\"7\"><m:color color=\"nocolor\"/></m:colorgroup>" * _sl_tetra_object(1)),
        _sl_tmf("<m:colorgroup id=\"7\"><m:color/></m:colorgroup>" * _sl_tetra_object(1)),
        _sl_tmf("<m:texture2dgroup id=\"3\" texid=\"4\"><m:tex2coord u=\"0\"/></m:texture2dgroup>" * _sl_tetra_object(1)),
        # a texture the model relationships do not name, and one that is not an image
        _sl_tmf("<m:texture2d id=\"4\" path=\"/3D/Texture/t.png\"/><m:texture2dgroup id=\"3\" texid=\"4\"><m:tex2coord u=\"0\" v=\"0\"/></m:texture2dgroup>" *
                _sl_tetra_object(1; attrs="pid=\"3\" pindex=\"0\""); extra=Any[_sl_stored("3D/Texture/t.png", _SL_TMF_PNG)]),
        _sl_tmf("<m:texture2d id=\"4\" path=\"/3D/Texture/t.png\"/><m:texture2dgroup id=\"3\" texid=\"4\"><m:tex2coord u=\"0\" v=\"0\"/></m:texture2dgroup>" *
                _sl_tetra_object(1; attrs="pid=\"3\" pindex=\"0\"");
                extra=Any[_sl_stored("3D/_rels/3dmodel.model.rels", _sl_rels("/3D/Texture/t.png")),
                          _sl_stored("3D/Texture/t.png", _SL_TMF_PNG[1:40])]),
        # component cycles, undefined components, deep and exponential nesting
        _sl_tmf("<object id=\"1\" type=\"model\"><components><component objectid=\"1\"/></components></object>"),
        _sl_tmf("<object id=\"1\" type=\"model\"><components><component objectid=\"2\"/></components></object>" *
                "<object id=\"2\" type=\"model\"><components><component objectid=\"1\"/></components></object>"),
        _sl_tmf("<object id=\"1\" type=\"model\"><components><component objectid=\"3\"/></components></object>"),
        _sl_tmf("<object id=\"1\" type=\"model\"><components><component/></components></object>"),
        _sl_tmf(_sl_tetra_object(1) * join(["<object id=\"$k\" type=\"model\"><components><component objectid=\"$(k - 1)\"/></components></object>" for k in 2:300]),
                "  <item objectid=\"300\"/>"),
        _sl_tmf(join(["<object id=\"$k\" type=\"model\"><components><component objectid=\"$(k + 1)\"/></components></object>" for k in 1:299]) *
                _sl_tetra_object(300)),
        _sl_tmf(_sl_tetra_object(1) * join(["<object id=\"$k\" type=\"model\"><components><component objectid=\"$(k - 1)\"/><component objectid=\"$(k - 1)\"/></components></object>" for k in 2:60]),
                "  <item objectid=\"60\"/>"),
        _sl_tmf(_sl_tetra_object(1), repeat("<item objectid=\"1\"/>", 130_000)),
        _sl_tmf("<object id=\"1\" type=\"model\"><mesh>$_SL_TETRA_VERTICES<triangles/><b:beamlattice xmlns:b=\"http://schemas.microsoft.com/3dmanufacturing/beamlattice/2017/02\" radius=\"1\"/></mesh></object>"),
        _sl_tmf("<x>"^600 * "</x>"^600),
    ]
    for (k, data) in enumerate(bad)
        @test_throws ArgumentError Diff3D.parse_3mf(data)
    end
    # A beamlattice element in another namespace is not a beam lattice.
    other = _sl_tmf("<object id=\"1\" type=\"model\"><mesh>$_SL_TETRA_VERTICES$(_sl_tetra_triangles())<beamlattice/></mesh></object>")
    @test _sl_is_default_tetra(only(only(Diff3D.parse_3mf(other).children).children))
    seeds = Vector{UInt8}[_SL_TMF_BASIC, _SL_TMF_MATERIALS, _SL_TMF_COMPONENTS, _SL_TMF_TEXTURE,
                          _SL_TMF_SUBMODEL, last.(_SL_TMF_EDGE)...]
    @test _sl_fuzz(Diff3D.parse_3mf, seeds, 3000, 20261129)
end

function _sl_tmf_grid(m)
    io = IOBuffer()
    for j in 0:m, i in 0:m
        print(io, "<vertex x=\"", i, "\" y=\"", j, "\" z=\"0\"/>")
    end
    vertices = String(take!(io))
    for j in 0:(m - 1), i in 0:(m - 1)
        a = j * (m + 1) + i
        print(io, _sl_tri(a, a + 1, a + m + 2), _sl_tri(a, a + m + 2, a + m + 1))
    end
    return _sl_tmf("<object id=\"1\" type=\"model\"><mesh><vertices>$vertices</vertices><triangles>$(String(take!(io)))</triangles></mesh></object>";
                   pack=_sl_deflated)
end

@testset "3MF parsing allocates no memory per vertex" begin
    small = _sl_tmf_grid(16)
    large = _sl_tmf_grid(128)
    @test only(only(Diff3D.parse_3mf(large).children).children).geometry.n_faces == 2 * 128^2
    # 16641 vertices and 32768 triangles more cost a few hundred allocations
    # (about 30 growing vectors doubling six more times), not one per element.
    @test _sl_allocations(Diff3D.parse_3mf, large) - _sl_allocations(Diff3D.parse_3mf, small) < 400
end

# ------------------------------- Collada -------------------------------

_sl_dae(body; asset="<unit meter=\"1\"/><up_axis>Y_UP</up_axis>", scene="vs") = """
    <?xml version="1.0" encoding="utf-8"?>
    <COLLADA xmlns="http://www.collada.org/2005/11/COLLADASchema" version="1.4.1">
    <asset>$asset</asset>
    $body
    <scene><instance_visual_scene url="#$scene"/></scene>
    </COLLADA>
    """

_sl_count(values) = length(split(values))
_sl_src(id, values, stride) =
    "<source id=\"$id\"><float_array id=\"$id-a\" count=\"$(_sl_count(values))\">$values</float_array>" *
    "<technique_common><accessor source=\"#$id-a\" count=\"$(_sl_count(values) ÷ stride)\" stride=\"$stride\"/>" *
    "</technique_common></source>"
_sl_names(id, values) =
    "<source id=\"$id\"><Name_array id=\"$id-a\" count=\"$(_sl_count(values))\">$values</Name_array>" *
    "<technique_common><accessor source=\"#$id-a\" count=\"$(_sl_count(values))\" stride=\"1\"/>" *
    "</technique_common></source>"
_sl_bind(pairs...) = "<bind_material><technique_common>" *
    join("<instance_material symbol=\"$s\" target=\"#$t\"/>" for (s, t) in pairs) *
    "</technique_common></bind_material>"
_sl_input(semantic, source, offset; set=nothing) =
    "<input semantic=\"$semantic\" source=\"#$source\" offset=\"$offset\"" *
    (set === nothing ? "" : " set=\"$set\"") * "/>"
_sl_effect(id, technique, params; extra="") =
    "<effect id=\"$id\"><profile_COMMON><technique sid=\"common\"><$technique>$params</$technique>$extra" *
    "</technique></profile_COMMON></effect>"
_sl_sampler(id, inputs...) =
    "<sampler id=\"$id\">" * join("<input semantic=\"$s\" source=\"#$src\"/>" for (s, src) in inputs) * "</sampler>"
_sl_channel(sampler, target) = "<channel source=\"#$sampler\" target=\"$target\"/>"
# One animation channel: times, values (and optional interpolation names).
function _sl_anim(id, target, times, values, stride; interpolation=nothing, tangents=nothing)
    body = _sl_src("$id-t", times, 1) * _sl_src("$id-v", values, stride)
    inputs = Any[("INPUT", "$id-t"), ("OUTPUT", "$id-v")]
    if interpolation !== nothing
        body *= _sl_names("$id-i", interpolation)
        push!(inputs, ("INTERPOLATION", "$id-i"))
    end
    if tangents !== nothing
        body *= _sl_src("$id-in", tangents[1], tangents[3]) * _sl_src("$id-out", tangents[2], tangents[3])
        push!(inputs, ("IN_TANGENT", "$id-in"), ("OUT_TANGENT", "$id-out"))
    end
    return "<animation id=\"$id\">" * body * _sl_sampler("$id-s", inputs...) * _sl_channel("$id-s", target) * "</animation>"
end

const _SL_DAE_SCENE = _sl_dae("""
    <library_cameras>
     <camera id="cam" name="Cam"><optics><technique_common><perspective><yfov>40</yfov><aspect_ratio>1.5</aspect_ratio><znear>0.5</znear><zfar>300</zfar></perspective></technique_common></optics></camera>
     <camera id="ortho"><optics><technique_common><orthographic><ymag>4</ymag><aspect_ratio>2</aspect_ratio><znear>1</znear><zfar>50</zfar></orthographic></technique_common></optics></camera>
    </library_cameras>
    <library_lights>
     <light id="sun"><technique_common><directional><color>1 0.5 0.25</color></directional></technique_common></light>
     <light id="bulb"><technique_common><point><color>0.2 0.4 0.6</color><quadratic_attenuation>0.04</quadratic_attenuation></point></technique_common></light>
     <light id="spot"><technique_common><spot><color>1 1 1</color><falloff_angle>30</falloff_angle></spot></technique_common></light>
     <light id="amb"><technique_common><ambient><color>0.1 0.1 0.1</color></ambient></technique_common></light>
    </library_lights>
    <library_effects>
     $(_sl_effect("red-fx", "phong", "<emission><color>0.1 0 0 1</color></emission><diffuse><color>0.8 0.1 0.1 1</color></diffuse><specular><color>0.5 0.5 0.5 1</color></specular><shininess><float>12</float></shininess><transparent opaque=\"A_ONE\"><color>1 1 1 0.5</color></transparent><transparency><float>1</float></transparency>";
                   extra="<extra><technique profile=\"GOOGLEEARTH\"><double_sided>1</double_sided></technique></extra>"))
     $(_sl_effect("green-fx", "lambert", "<diffuse><color>0.1 0.7 0.2 1</color></diffuse><emission><color>0 0.05 0 1</color></emission><transparent opaque=\"RGB_ZERO\"><color>0.25 0.25 0.25 1</color></transparent><transparency><float>0.8</float></transparency>"))
     $(_sl_effect("blue-fx", "constant", "<emission><color>0 0 1 1</color></emission><diffuse><color>0.2 0.3 0.9 1</color></diffuse>"))
    </library_effects>
    <library_materials>
     <material id="red" name="Red"><instance_effect url="#red-fx"/></material>
     <material id="green"><instance_effect url="#green-fx"/></material>
     <material id="blue"><instance_effect url="#blue-fx"/></material>
    </library_materials>
    <library_geometries>
     <geometry id="mesh1" name="Mesh1"><mesh>
      $(_sl_src("pos", "0 0 0 1 0 0 1 1 0 0 1 0 0.5 1.5 0 -0.5 0.5 0", 3))
      $(_sl_src("nrm", "0 0 1 0 0 -1", 3))
      $(_sl_src("tex", "0 0 1 0 1 1 0 1 0.5 1 0.25 0.5", 2))
      <vertices id="verts"><input semantic="POSITION" source="#pos"/></vertices>
      <triangles material="m0" count="2">$(_sl_input("VERTEX", "verts", 0))$(_sl_input("NORMAL", "nrm", 1))$(_sl_input("TEXCOORD", "tex", 2; set=0))
       <p>0 0 0 1 0 1 2 0 2  0 1 0 2 1 2 3 1 3</p></triangles>
      <polylist material="m1" count="2">$(_sl_input("VERTEX", "verts", 0))$(_sl_input("NORMAL", "nrm", 1))$(_sl_input("TEXCOORD", "tex", 2; set=0))
       <vcount>4 3</vcount><p>0 0 0 1 0 1 2 0 2 3 0 3  1 1 1 4 1 4 5 1 5</p></polylist>
     </mesh></geometry>
     <geometry id="wire"><mesh>
      $(_sl_src("wpos", "0 0 0 1 0 0 1 1 0 0 1 1", 3))
      <vertices id="wverts"><input semantic="POSITION" source="#wpos"/></vertices>
      <lines material="m0" count="2">$(_sl_input("VERTEX", "wverts", 0))<p>0 1 2 3</p></lines>
      <linestrips count="1">$(_sl_input("VERTEX", "wverts", 0))<p>0 1 2 3</p></linestrips>
     </mesh></geometry>
    </library_geometries>
    <library_nodes>
     <node id="lib-wire" name="LibWire"><instance_geometry url="#wire">$(_sl_bind(("m0", "green")))</instance_geometry></node>
    </library_nodes>
    <library_visual_scenes>
     <visual_scene id="vs" name="TheScene">
      <node id="n-mesh" name="MeshNode">
       <translate sid="location">1 2 3</translate><rotate sid="rotationZ">0 0 1 30</rotate>
       <rotate sid="rotationY">0 1 0 -45</rotate><scale sid="scale">2 2 2</scale>
       <instance_geometry url="#mesh1">$(_sl_bind(("m0", "red"), ("m1", "blue")))</instance_geometry>
      </node>
      <node id="n-cam" name="CamNode"><matrix>1 0 0 5  0 1 0 6  0 0 1 7  0 0 0 1</matrix><instance_camera url="#cam"/></node>
      <node name="NoId"><instance_camera url="#ortho"/><instance_light url="#sun"/>
       <node id="inner" name="Inner"><translate>0 1 0</translate><instance_light url="#bulb"/></node></node>
      <node id="n-lights" name="Lights"><instance_light url="#spot"/><instance_light url="#amb"/><instance_light url="#missing"/></node>
      <node id="n-inst" name="Instanced"><translate>0 0 -2</translate><instance_node url="#lib-wire"/></node>
      <node id="n-fallback" name="Fallback"><instance_geometry url="#mesh1"/></node>
     </visual_scene>
    </library_visual_scenes>"""; asset="<unit name=\"centimeter\" meter=\"0.01\"/><up_axis>Y_UP</up_axis>")

const _SL_DAE_IDENTITY = "1 0 0 0 0 1 0 0 0 0 1 0 0 0 0 1"

const _SL_DAE_ANIM = _sl_dae("""
    <library_animations>
     $(_sl_anim("a-bone1", "Bone1/transform", "0 0.5 1",
                "$_SL_DAE_IDENTITY  1 0 0 1 0 1 0 0 0 0 1 0 0 0 0 1  0 -1 0 2 1 0 0 0 0 0 1 0 0 0 0 1", 16))
     <animation id="a-bone2">
      $(_sl_anim("a-bone2-x", "Bone2/location.X", "0 1", "0 2", 1; interpolation="STEP STEP"))
      $(_sl_anim("a-bone2-y", "Bone2/location.Y", "0.5", "3", 1))
      $(_sl_anim("a-bone2-r", "Bone2/rotZ.ANGLE", "0 1", "0 90", 1))
     </animation>
     $(replace(_sl_anim("anon", "skinned/transform(3)(0)", "0 2", "5 6", 1), "<animation id=\"anon\">" => "<animation>"))
     $(_sl_anim("a-pivot-r", "pivot/rotateZ.ANGLE", "0 1", "0 45", 1))
     $(_sl_anim("a-pivot-t", "pivot/translate", "0 1", "0 0 0 1 2 3", 3))
     $(_sl_anim("a-ghost", "ghost/transform", "0", _SL_DAE_IDENTITY, 16))
    </library_animations>
    <library_controllers><controller id="ctrl"><skin source="#skinmesh">
     <bind_shape_matrix>1 0 0 0 0 1 0 0 0 0 1 0.5 0 0 0 1</bind_shape_matrix>
     $(_sl_names("joints", "Bone1 Bone2"))
     $(_sl_src("inv", "$_SL_DAE_IDENTITY 1 0 0 0 0 1 0 -1 0 0 1 0 0 0 0 1", 16))
     $(_sl_src("w", "1 0.6 0.2 0.5 0.2 0.3", 1))
     <joints><input semantic="JOINT" source="#joints"/><input semantic="INV_BIND_MATRIX" source="#inv"/></joints>
     <vertex_weights count="4">$(_sl_input("JOINT", "joints", 0))$(_sl_input("WEIGHT", "w", 1))
      <vcount>1 2 3 1</vcount><v>0 0  0 1 1 2  0 3 1 4 1 5  1 0</v></vertex_weights>
    </skin></controller></library_controllers>
    <library_effects>$(_sl_effect("skin-fx", "blinn", "<diffuse><color>0.5 0.5 0.5 1</color></diffuse>"))</library_effects>
    <library_materials><material id="skinmat"><instance_effect url="#skin-fx"/></material></library_materials>
    <library_geometries>
     <geometry id="skinmesh"><mesh>$(_sl_src("sp", "0 0 0 1 0 0 1 2 0 0 2 0", 3))
      <vertices id="sv"><input semantic="POSITION" source="#sp"/></vertices>
      <triangles material="mat" count="2">$(_sl_input("VERTEX", "sv", 0))<p>0 1 2 0 2 3</p></triangles></mesh></geometry>
     <geometry id="tri"><mesh>$(_sl_src("tp", "0 0 0 1 0 0 0 1 0", 3))
      <vertices id="tv"><input semantic="POSITION" source="#tp"/></vertices>
      <triangles count="1">$(_sl_input("VERTEX", "tv", 0))<p>0 1 2</p></triangles></mesh></geometry>
    </library_geometries>
    <library_visual_scenes>
     <visual_scene id="vs" name="AnimScene">
      <node id="Armature" name="Armature">
       <node id="Bone1" name="Bone1" sid="Bone1" type="JOINT"><matrix sid="transform">$_SL_DAE_IDENTITY</matrix>
        <node id="Bone2" name="Bone2" sid="Bone2" type="JOINT"><translate sid="location">0 1 0</translate>
         <rotate sid="rotZ">0 0 1 10</rotate><rotate sid="rotX">1 0 0 20</rotate></node>
        <node id="Bone3" name="Bone3" sid="Bone3" type="JOINT"/>
       </node>
      </node>
      <node id="skinned" name="Skinned"><matrix sid="transform">$_SL_DAE_IDENTITY</matrix>
       <instance_controller url="#ctrl"><skeleton>#Bone1</skeleton>$(_sl_bind(("mat", "skinmat")))</instance_controller>
      </node>
      <node id="pivot" name="Pivot"><translate sid="translate">1 0 0</translate><translate sid="rotatePivot">0 1 0</translate>
       <rotate sid="rotateZ">0 0 1 30</rotate><translate sid="rotatePivotInverse">0 -1 0</translate>
       <instance_geometry url="#tri"/></node>
     </visual_scene>
    </library_visual_scenes>"""; asset="<up_axis>Z_UP</up_axis>")

const _SL_DAE_CLIPS = _sl_dae("""
    <library_animations>
     $(_sl_anim("a1", "n1/location", "0 1", "0 0 0 1 1 1", 3))
     <animation id="a2">
      $(_sl_anim("a2x", "n1/size.X", "0 1", "1 3", 1; interpolation="BEZIER BEZIER", tangents=("0 2.5", "1.5 0", 1)))
      $(_sl_anim("a2y", "n1/size.Y", "0.5", "2", 1))
     </animation>
     $(_sl_anim("a3", "n2/transform(1)(3)", "0 1 2", "4 5 6", 1))
     $(_sl_anim("a4", "n2/transform", "1.5", "2 0 0 0 0 2 0 0 0 0 2 0 0 0 0 1", 16))
    </library_animations>
    <library_animation_clips>
     <animation_clip id="walk" start="0" end="2"><instance_animation url="#a1"/><instance_animation url="#a2x"/><instance_animation url="#a2y"/></animation_clip>
     <animation_clip id="run" start="1" end="1"><instance_animation url="#a3"/><instance_animation url="#a4"/></animation_clip>
    </library_animation_clips>
    <library_visual_scenes><visual_scene id="vs">
     <node id="n1" name="N1"><translate sid="location">0 0 0</translate><scale sid="size">1 1 1</scale></node>
     <node id="n2" name="N2"><matrix sid="transform">1 0 0 1 0 1 0 2 0 0 1 3 0 0 0 1</matrix></node>
    </visual_scene></library_visual_scenes>""")

const _SL_DAE_MULTIMAT = _sl_dae("""
    <library_effects>$(_sl_effect("r-fx", "phong", "<diffuse><color>1 0 0 1</color></diffuse>"))$(_sl_effect("b-fx", "lambert", "<diffuse><color>0 0 1 1</color></diffuse>"))</library_effects>
    <library_materials><material id="r"><instance_effect url="#r-fx"/></material><material id="b"><instance_effect url="#b-fx"/></material></library_materials>
    <library_geometries><geometry id="g"><mesh>$(_sl_src("p", "0 0 0 1 0 0 0 1 0 1 1 0", 3))
     <vertices id="v"><input semantic="POSITION" source="#p"/></vertices>
     <triangles material="first" count="1">$(_sl_input("VERTEX", "v", 0))<p>0 1 2</p></triangles>
     <triangles material="second" count="1">$(_sl_input("VERTEX", "v", 0))<p>1 3 2</p></triangles>
     <triangles count="1">$(_sl_input("VERTEX", "v", 0))<p>0 3 2</p></triangles>
    </mesh></geometry></library_geometries>
    <library_visual_scenes><visual_scene id="vs"><node id="n" name="Multi"><instance_geometry url="#g">$(_sl_bind(("first", "r"), ("second", "b")))</instance_geometry></node></visual_scene></library_visual_scenes>""")

const _SL_DAE_TEXTURE = _sl_dae("""
    <library_images><image id="img1"><init_from>tex%20one.png</init_from></image><image id="img2"><init_from>sub/two.TGA</init_from></image></library_images>
    <library_effects>
     <effect id="tex-fx"><profile_COMMON>
      <newparam sid="surf"><surface type="2D"><init_from>img1</init_from></surface></newparam>
      <newparam sid="samp"><sampler2D><source>surf</source></sampler2D></newparam>
      <technique sid="common"><blinn>
       <diffuse><texture texture="samp" texcoord="UVMap"><extra><technique profile="MAYA"><wrapU>TRUE</wrapU><wrapV>0</wrapV><repeatU>2</repeatU><offsetV>0.25</offsetV></technique></extra></texture></diffuse>
       <specular><texture texture="img2" texcoord="UVMap"/></specular>
       <bump><texture texture="img2" texcoord="UVMap"/></bump>
       <ambient><texture texture="img1" texcoord="UVMap"/></ambient>
       <emission><texture texture="nosuch" texcoord="UVMap"/></emission>
      </blinn></technique></profile_COMMON></effect>
    </library_effects>
    <library_materials><material id="tm"><instance_effect url="#tex-fx"/></material></library_materials>
    <library_geometries><geometry id="g"><mesh>$(_sl_src("p", "0 0 0 1 0 0 0 1 0", 3))$(_sl_src("t", "0 0 1 0 0 1", 2))
     <vertices id="v"><input semantic="POSITION" source="#p"/></vertices>
     <triangles material="m" count="1">$(_sl_input("VERTEX", "v", 0))$(_sl_input("TEXCOORD", "t", 0; set=0))<p>0 1 2</p></triangles>
    </mesh></geometry></library_geometries>
    <library_visual_scenes><visual_scene id="vs"><node id="n" name="Textured"><instance_geometry url="#g">$(_sl_bind(("m", "tm")))</instance_geometry></node></visual_scene></library_visual_scenes>""")

# A 2x2 PNG and a 2x2 top-left-origin 24-bit TGA for the texture fixture.
const _SL_DAE_PNG = _SL_TMF_PNG
const _SL_DAE_TGA = UInt8[0, 0, 2, 0, 0, 0, 0, 0, 0, 0, 0, 0, 2, 0, 2, 0, 24, 0x20,
                          0, 0, 255, 0, 255, 0, 255, 0, 0, 255, 255, 255]

const _SL_DAE_MISREAD = _sl_dae("""
    <library_geometries>
     <geometry id="poly"><mesh>$(_sl_src("pp", "0 0 0 1 0 0 1 1 0 0 1 0 2 0 0 2 1 0", 3))
      <vertices id="pv"><input semantic="POSITION" source="#pp"/></vertices>
      <polygons count="2">$(_sl_input("VERTEX", "pv", 0))<p>0 1 2 3</p><p>1 4 5 2</p></polygons></mesh></geometry>
     <geometry id="pent"><mesh>$(_sl_src("ep", "0 0 0 1 0 0 1 1 0 0.5 1.5 0 -0.5 0.5 0", 3))$(_sl_src("en", "0 0 1", 3))
      <vertices id="ev"><input semantic="POSITION" source="#ep"/></vertices>
      <polylist count="1">$(_sl_input("VERTEX", "ev", 0))$(_sl_input("NORMAL", "en", 1))<vcount>5</vcount><p>0 0 1 0 2 0 3 0 4 0</p></polylist></mesh></geometry>
     <geometry id="colors"><mesh>$(_sl_src("cp", "0 0 0 1 0 0 0 1 0", 3))$(_sl_src("cc", "1 0.5 0.25 0.2 0.4 0.8", 3))$(_sl_src("cu", "0 0 1 0 0 1", 2))
      <vertices id="cv"><input semantic="POSITION" source="#cp"/><input semantic="TEXCOORD1" source="#cu"/></vertices>
      <triangles count="1">$(_sl_input("VERTEX", "cv", 0))$(_sl_input("COLOR", "cc", 1))<p>0 0 1 1 2 0</p></triangles></mesh></geometry>
    </library_geometries>
    <library_visual_scenes><visual_scene id="vs">
     <node id="a" name="Polygons"><instance_geometry url="#poly"/></node>
     <node id="b" name="Pentagon"><instance_geometry url="#pent"/></node>
     <node id="c" name="Colors"><instance_geometry url="#colors"/></node>
    </visual_scene></library_visual_scenes>""")

const _SL_DAE_FIXTURES = [("scene.dae", Vector{UInt8}(_SL_DAE_SCENE)),
                          ("anim.dae", Vector{UInt8}(_SL_DAE_ANIM)),
                          ("clips.dae", Vector{UInt8}(_SL_DAE_CLIPS)),
                          ("multimat.dae", Vector{UInt8}(_SL_DAE_MULTIMAT)),
                          ("texture.dae", Vector{UInt8}(_SL_DAE_TEXTURE)),
                          ("misread.dae", Vector{UInt8}(_SL_DAE_MISREAD))]
# Hostile Collada documents: each one raises an ArgumentError.
_sl_dae_tri(p; extra_src="", inputs=_sl_input("VERTEX", "v", 0), prim="triangles", vcount="", pos="0 0 0 1 0 0 0 1 0") =
    _sl_dae("""<library_geometries><geometry id="g"><mesh>$(_sl_src("p", pos, 3))$extra_src
        <vertices id="v"><input semantic="POSITION" source="#p"/></vertices>
        <$prim count="1">$inputs$vcount<p>$p</p></$prim></mesh></geometry></library_geometries>
        <library_visual_scenes><visual_scene id="vs"><node id="n"><instance_geometry url="#g"/></node></visual_scene></library_visual_scenes>""")
_sl_dae_nodes(lib, scene) = _sl_dae("<library_nodes>$lib</library_nodes><library_visual_scenes><visual_scene id=\"vs\">$scene</visual_scene></library_visual_scenes>")
_sl_dae_skin(vcount, v; joints="Bone1", inv=_SL_DAE_IDENTITY, weights="1") = _sl_dae("""
    <library_controllers><controller id="c"><skin source="#g">$(_sl_names("j", joints))$(_sl_src("i", inv, 16))$(_sl_src("w", weights, 1))
     <joints><input semantic="JOINT" source="#j"/><input semantic="INV_BIND_MATRIX" source="#i"/></joints>
     <vertex_weights count="3">$(_sl_input("JOINT", "j", 0))$(_sl_input("WEIGHT", "w", 1))<vcount>$vcount</vcount><v>$v</v></vertex_weights>
    </skin></controller></library_controllers>
    <library_geometries><geometry id="g"><mesh>$(_sl_src("p", "0 0 0 1 0 0 0 1 0", 3))
     <vertices id="v"><input semantic="POSITION" source="#p"/></vertices><triangles count="1">$(_sl_input("VERTEX", "v", 0))<p>0 1 2</p></triangles></mesh></geometry></library_geometries>
    <library_visual_scenes><visual_scene id="vs"><node id="Bone1" sid="Bone1" type="JOINT"/>
     <node id="s"><instance_controller url="#c"><skeleton>#Bone1</skeleton></instance_controller></node></visual_scene></library_visual_scenes>""")
_sl_dae_anim(anim) = _sl_dae("<library_animations>$anim</library_animations>" *
    "<library_visual_scenes><visual_scene id=\"vs\"><node id=\"n1\"><translate sid=\"location\">0 0 0</translate>" *
    "<matrix sid=\"transform\">$_SL_DAE_IDENTITY</matrix></node></visual_scene></library_visual_scenes>")
_sl_dae_image(uri) = replace(_SL_DAE_TEXTURE, "tex%20one.png" => uri)

const _SL_DAE_HOSTILE = Any[
    # malformed or truncated XML and missing top-level parts
    "<COLLADA", _SL_DAE_SCENE[1:(end ÷ 2)], _SL_DAE_ANIM[1:(end - 12)], "<foo/>", "plain text",
    replace(_SL_DAE_SCENE, r"<asset>.*?</asset>"s => ""),
    replace(_SL_DAE_SCENE, r"<scene>.*?</scene>"s => ""),
    replace(_SL_DAE_SCENE, "url=\"#vs\"" => "url=\"#nosuch\""),
    replace(_SL_DAE_SCENE, "<instance_visual_scene url=\"#vs\"/>" => ""),
    replace(_SL_DAE_SCENE, "<unit name=\"centimeter\" meter=\"0.01\"/>" => "<unit meter=\"abc\"/>"),
    # indices past the source, negative, non-numeric and overflowing
    _sl_dae_tri("0 1 3"), _sl_dae_tri("0 1 -1"), _sl_dae_tri("0 1 x"), _sl_dae_tri("0 1 99999999999999999999999"),
    _sl_dae_tri("0 1"), _sl_dae_tri("0 1 2"; pos="0 0 0 1 0 0 0 1 abc"), _sl_dae_tri("0 1 2"; pos="0 0 0 1 0 0 0 1 1e999"),
    _sl_dae_tri("0 1 2 3"; prim="polylist", vcount="<vcount>4</vcount>"),
    _sl_dae_tri("0 1 2"; prim="polylist", vcount="<vcount>1000000000</vcount>"),
    _sl_dae_tri("0 1 2"; prim="polylist", vcount="<vcount>-3</vcount>"),
    _sl_dae_tri("0 0 1 1 2 2"; inputs=_sl_input("VERTEX", "v", 0) * _sl_input("NORMAL", "nosuch", 1)),
    _sl_dae_tri("0 1 2"; inputs=_sl_input("VERTEX", "v", -1)),
    _sl_dae_tri("0 1 2"; inputs=_sl_input("VERTEX", "v", 99999999999)),
    replace(_sl_dae_tri("0 1 2"), "stride=\"3\"" => "stride=\"0\""),
    replace(_sl_dae_tri("0 1 2"), "stride=\"3\"" => "stride=\"-3\""),
    replace(_sl_dae_tri("0 1 2"), "stride=\"3\"" => "stride=\"99999999999\""),
    replace(_sl_dae_tri("0 1 2"), "<instance_geometry url=\"#g\"/>" => "<instance_geometry url=\"#nosuch\"/>"),
    replace(_SL_DAE_SCENE, "<matrix>1 0 0 5  0 1 0 6  0 0 1 7  0 0 0 1</matrix>" => "<matrix>1 0 0 5</matrix>"),
    replace(_SL_DAE_SCENE, "<translate sid=\"location\">1 2 3</translate>" => "<translate sid=\"location\">1 NaN 3</translate>"),
    replace(_SL_DAE_SCENE, "<rotate sid=\"rotationZ\">0 0 1 30</rotate>" => "<rotate sid=\"rotationZ\">0 0 1</rotate>"),
    replace(_SL_DAE_SCENE, "<yfov>40</yfov>" => "<yfov>abc</yfov>"),
    # skin weights and joints outside their sources
    _sl_dae_skin("1 1 1", "0 0 0 0 1 0"), _sl_dae_skin("1 1 1", "0 0 0 0 0 1"), _sl_dae_skin("1 1", "0 0 0 0"),
    _sl_dae_skin("1 1 1", "0 0 0 0 0"), _sl_dae_skin("1 1 -1", "0 0 0 0"), _sl_dae_skin("1 1 1", "0 0 0 0 0 0"; inv="1 0 0"),
    _sl_dae_skin("1 1 1", "0 0 0 0 0 0"; weights="NaN"),
    replace(_sl_dae_skin("1 1 1", "0 0 0 0 0 0"), "<skin source=\"#g\">" => "<skin source=\"#nosuch\">"),
    # animation samplers with bad times or values
    _sl_dae_anim(_sl_anim("a", "n1/location", "0 1", "0 0 0", 3)),
    _sl_dae_anim(_sl_anim("a", "n1/location", "1 0", "0 0 0 1 1 1", 3)),
    _sl_dae_anim(_sl_anim("a", "n1/location", "0 NaN", "0 0 0 1 1 1", 3)),
    _sl_dae_anim(_sl_anim("a", "n1/location.X", "1 0", "0 1", 1)),
    _sl_dae_anim(replace(_sl_anim("a", "n1/location", "0 1", "0 0 0 1 1 1", 3), "source=\"#a-s\"" => "source=\"#nosuch\"")),
    # images that are missing or not images
    _sl_dae_image("missing.png"), _sl_dae_image("sub/../../../nonexistent/x.png"), _sl_dae_image("sub/two.TGA.txt"),
    # node cycles, undefined nodes, deep chains and an exponential instance_node bomb
    _sl_dae_nodes("<node id=\"a\"><instance_node url=\"#a\"/></node>", "<node><instance_node url=\"#a\"/></node>"),
    _sl_dae_nodes("<node id=\"a\"><instance_node url=\"#b\"/></node><node id=\"b\"><node><instance_node url=\"#a\"/></node></node>",
                  "<node><instance_node url=\"#a\"/></node>"),
    _sl_dae_nodes("", "<node id=\"top\"><instance_node url=\"#top\"/></node>"),
    _sl_dae_nodes("", "<node><instance_node url=\"#nosuch\"/></node>"),
    _sl_dae_nodes("<node id=\"n0\"/>" * join("<node id=\"n$k\"><instance_node url=\"#n$(k - 1)\"/></node>" for k in 1:2000),
                  "<node><instance_node url=\"#n2000\"/></node>"),
    _sl_dae_nodes("<node id=\"n0\"/>" * join("<node id=\"n$k\"><instance_node url=\"#n$(k - 1)\"/><instance_node url=\"#n$(k - 1)\"/></node>" for k in 1:60),
                  "<node><instance_node url=\"#n60\"/></node>"),
    _sl_dae_nodes("", "<node>"^2000 * "</node>"^2000),
    "<x>"^2000 * "</x>"^2000,
]

_sl_rot(o) = [o.rotation.x, o.rotation.y, o.rotation.z]
# three.js converts sRGB inputs to linear: Color.setRGB(..., SRGBColorSpace).
const _SL_SRGB_01 = 0.01002282557165656      # 0.1
const _SL_SRGB_05 = 0.2140411404715882       # 0.5

@testset "Collada scene, cameras, lights and materials match ColladaLoader" begin
    r = Diff3D.parse_collada(_SL_DAE_SCENE)
    @test r isa Diff3D.ColladaAsset && isempty(r.animations)
    s = r.scene
    # three.js: the visual scene Group, scaled by the asset unit (ColladaLoader.js:134-135)
    @test s isa Group && s.name == "TheScene" && _sl_xyz(s.scale) == fill(0.01, 3)
    @test [c.name for c in s.children] == ["MeshNode", "CamNode", "NoId", "Lights", "Instanced", "Fallback"]
    mesh_node, cam, noid, lights, inst, fallback = s.children
    # translate, rotate Z 30, rotate Y -45, scale 2, composed by parseNode (ColladaParser.js:1764) and decomposed (ColladaComposer.js:2536)
    @test _sl_xyz(mesh_node.position) == [1, 2, 3]
    @test isapprox(_sl_rot(mesh_node), [0.463647609001, -0.659058035826, 0.684719203002]; atol=1e-11)
    @test isapprox(_sl_xyz(mesh_node.scale), [2, 2, 2]; atol=1e-14)
    phong, basic = mesh_node.children
    # three.js MeshPhongMaterial from the phong effect: sRGB colours made linear,
    # A_ONE opacity = alpha 0.5 * transparency 1, double_sided extra -> DoubleSide
    m = phong.material
    @test m isa MeshPhongMaterial
    @test isapprox(_sl_rgb(m), [0.6038273388475408, _SL_SRGB_01, _SL_SRGB_01]; atol=1e-15)
    @test isapprox([m.specular.r, m.specular.g, m.specular.b], fill(_SL_SRGB_05, 3); atol=1e-15)
    @test isapprox([m.emissive.r, m.emissive.g, m.emissive.b], [_SL_SRGB_01, 0, 0]; atol=1e-15)
    @test m.shininess == 12 && m.opacity == 0.5 && m.transparent && m.side == :double
    # three.js triangles group: position, normal and uv attributes
    @test _sl_f32(phong.geometry.positions) == Float32[0, 0, 0, 1, 0, 0, 1, 1, 0, 0, 0, 0, 1, 1, 0, 0, 1, 0]
    @test _sl_f32(phong.geometry.normals) == Float32[0, 0, 1, 0, 0, 1, 0, 0, 1, 0, 0, -1, 0, 0, -1, 0, 0, -1]
    @test _sl_f32(phong.geometry.uvs) == Float32[0, 0, 1, 0, 1, 1, 0, 0, 1, 1, 0, 1]
    # polylist "4 3": the quad as a b d, b c d, then the triangle (ColladaComposer.js:1842-1858)
    @test basic.material isa MeshBasicMaterial && basic.geometry.n_vertices == 9
    @test isapprox(_sl_rgb(basic.material), [0.033104766565152086, 0.07323895587043372, 0.7874122893910657]; atol=1e-15)
    @test _sl_f32(basic.geometry.positions) ==
          Float32[0, 0, 0, 1, 0, 0, 0, 1, 0, 1, 0, 0, 1, 1, 0, 0, 1, 0, 1, 0, 0, 0.5, 1.5, 0, -0.5, 0.5, 0]
    @test _sl_f32(basic.geometry.uvs) == Float32[0, 0, 1, 0, 0, 1, 1, 0, 1, 1, 0, 1, 1, 0, 0.5, 1, 0.25, 0.5]
    # three.js PerspectiveCamera(40, 1.5, 0.5, 300) at the node matrix's translation
    @test cam isa PerspectiveCamera && cam.name == "CamNode" && _sl_xyz(cam.position) == [5, 6, 7]
    @test cam.fov ≈ deg2rad(40) && cam.aspect == 1.5 && cam.near == 0.5 && cam.far == 300
    @test noid.name == "NoId" && noid isa Group
    point, ortho, sun = noid.children
    # three.js PointLight: distance sqrt(1 / 0.04) = 5 (ColladaParser.js:1187-1189), decay 2; the Inner node
    # holds one light only, so the light takes the node's place (ColladaComposer.js:2511-2513)
    @test point isa PointLight && point.name == "Inner" && _sl_xyz(point.position) == [0, 1, 0]
    @test isapprox(_sl_rgb(point), [0.033104766565152086, 0.13286832154414627, 0.31854677811435356]; atol=1e-15)
    @test point.distance ≈ 5 && point.decay == 2
    # three.js OrthographicCamera: ymag 4 and aspect 2 give left -4, right 4, top 2, bottom -2
    @test ortho isa OrthographicCamera && (ortho.left, ortho.right, ortho.top, ortho.bottom) == (-4, 4, 2, -2)
    @test ortho.near == 1 && ortho.far == 50 && _sl_xyz(ortho.position) == [0, 0, 0]
    # three.js DirectionalLight at its default position (0, 1, 0)
    @test sun isa DirectionalLight && _sl_xyz(sun.position) == [0, 1, 0]
    @test isapprox(_sl_rgb(sun), [1, _SL_SRGB_05, 0.050876088164650994]; atol=1e-15)
    spot, amb = lights.children        # the missing light is skipped with a warning
    @test spot isa SpotLight && spot.angle ≈ π / 6 && spot.distance == 0 && spot.decay == 2
    @test amb isa AmbientLight && isapprox(_sl_rgb(amb), fill(_SL_SRGB_01, 3); atol=1e-15)
    # instance_node of a library node; lines take a LineBasicMaterial and RGB_ZERO
    # opacity is 1 - 0.25 * 0.8 = 0.8 (ColladaComposer.js:1344-1349)
    @test _sl_xyz(inst.position) == [0, 0, -2]
    seg, strip = inst.children
    @test seg isa LineSegments && seg.material isa LineBasicMaterial
    @test isapprox(_sl_rgb(seg.material), [_SL_SRGB_01, 0.4479884124320571, 0.033104766565152086]; atol=1e-15)
    @test seg.material.opacity ≈ 0.8
    @test strip isa LineObject && _sl_rgb(strip.material) == [1, 1, 1]
    @test _sl_f32(strip.geometry.positions) == Float32[0, 0, 0, 1, 0, 0, 1, 1, 0, 0, 1, 1]
    # no bind_material: the magenta fallback MeshBasicMaterial (ColladaComposer.js:2606-2642)
    @test all(c -> c.material isa MeshBasicMaterial && _sl_rgb(c.material) == [1, 0, 1], fallback.children)
    # an empty document is an empty scene (ColladaLoader.js:89-93)
    @test isempty(Diff3D.parse_collada("").scene.children)
end

@testset "Collada skin and animation match ColladaLoader" begin
    r = Diff3D.parse_collada(_SL_DAE_ANIM)
    s = r.scene
    # three.js: Z_UP rotates the scene by -pi/2 about x (ColladaLoader.js:127-131)
    @test _sl_rot(s) ≈ [-π / 2, 0, 0]
    armature, skinned, pivot = s.children
    bone1 = only(armature.children)
    bone2, bone3 = bone1.children
    @test bone1 isa Bone && bone2 isa Bone && bone3 isa Bone
    @test _sl_xyz(bone2.position) == [0, 1, 0]
    @test isapprox(_sl_rot(bone2), [0.344174502591, 0.059426145348, 0.164201335016]; atol=1e-11)
    @test skinned isa SkinnedMesh && skinned.name == "Skinned"
    @test _sl_f32(skinned.geometry.positions) == Float32[0, 0, 0, 1, 0, 0, 1, 2, 0, 0, 0, 0, 1, 2, 0, 0, 2, 0]
    # three.js skinIndex/skinWeight (0-based; Diff3D's are 1-based): the
    # strongest four influences, sorted (ColladaComposer.js:1034-1056), normalised (:2457)
    @test [collect(t) .- 1 for t in skinned.skin_indices] ==
          [[0, 0, 0, 0], [0, 1, 0, 0], [0, 1, 1, 0], [0, 0, 0, 0], [0, 1, 1, 0], [1, 0, 0, 0]]
    @test isapprox(reduce(vcat, collect.(skinned.skin_weights)),
                   [1, 0, 0, 0, 0.75, 0.25, 0, 0, 0.5, 0.3, 0.2, 0, 1, 0, 0, 0, 0.5, 0.3, 0.2, 0, 1, 0, 0, 0]; atol=1e-7)
    # bindMatrix = bind_shape_matrix; bones Bone1, Bone2 and the unused Bone3
    # with an identity inverse (ColladaComposer.js:1061-1063, 2254-2352)
    @test collect(skinned.bind_matrix.e) == [1, 0, 0, 0, 0, 1, 0, 0, 0, 0, 1, 0, 0, 0, 0.5, 1]
    @test skinned.skeleton.bones[1] === bone1 && skinned.skeleton.bones[2] === bone2 &&
          skinned.skeleton.bones[3] === bone3
    @test collect(skinned.skeleton.bind_inverses[2].e) == [1, 0, 0, 0, 0, 1, 0, 0, 0, 0, 1, 0, 0, -1, 0, 1]
    @test collect(skinned.skeleton.bind_inverses[3].e) == [1, 0, 0, 0, 0, 1, 0, 0, 0, 0, 1, 0, 0, 0, 0, 1]
    # blinn -> MeshPhongMaterial with three.js's default shininess 30
    @test skinned.material isa MeshPhongMaterial && skinned.material.shininess == 30
    @test isapprox(_sl_rgb(skinned.material), fill(_SL_SRGB_05, 3); atol=1e-15)
    # a pivot node becomes nested Groups, one per transform (ColladaComposer.js:2542-2604)
    names = String[]
    o = pivot
    while !isempty(o.children)
        o = only(o.children)
        push!(names, o.name)
    end
    @test names == ["Pivot_translate", "Pivot_rotatePivot", "Pivot_rotateZ", "Pivot_rotatePivotInverse", "Pivot"]
    @test o isa Mesh && only(only(pivot.children).children).position.y == 1
    @test _sl_rot(only(only(only(pivot.children).children).children)) ≈ [0, 0, π / 6]
    # three.js scene.animations: one "default" clip of 11 tracks, duration 2
    clip = only(r.animations)
    @test clip.name == "default" && clip.duration == 2 && length(clip.tracks) == 11
    t = clip.tracks
    target(k) = t[k].target
    @test [target(k) for k in 1:11] == [bone1, bone1, bone1, bone2, bone2, bone2, skinned, skinned, skinned,
                                       only(only(only(pivot.children).children).children), only(pivot.children)]
    @test [t[k].property for k in 1:11] ==
          [:position, :rotation, :scale, :position, :position, :rotation, :position, :rotation, :scale, :rotation, :position]
    # three.js keyframe values are Float32, hence atol 1e-7 for quaternions.
    # Bone1/transform: matrices at 0, 0.5, 1 decomposed (ColladaComposer.js:309-352, 781)
    @test t[1].times == [0, 0.5, 1] && _sl_xyz.(t[1].values) == [[0, 0, 0], [1, 0, 0], [2, 0, 0]]
    q = t[2].values[3]
    @test isapprox([q.x, q.y, q.z, q.w], [0, 0, 0.707106769, 0.707106769]; atol=1e-7)
    # location.X with STEP keeps its interpolation; location.Y at a single time;
    # missing components come from the node's default (ColladaComposer.js:375-391, 556)
    @test t[4].times == [0, 1] && t[4].interpolation === :step && _sl_xyz.(t[4].values) == [[0, 1, 0], [2, 1, 0]]
    @test t[5].times == [0.5] && _sl_xyz(only(t[5].values)) == [0, 3, 0]
    q0, q1 = t[6].values
    @test isapprox([q0.x, q0.y, q0.z, q0.w, q1.x, q1.y, q1.z, q1.w],
                   [0.173648179, 0, 0, 0.98480773, 0.122787803, 0.122787803, 0.696364224, 0.696364224]; atol=1e-7)
    # transform(3)(0) sets row-major element 3 + 4 * 0 (ColladaComposer.js:331): the x translation
    @test t[7].times == [0, 2] && _sl_xyz.(t[7].values) == [[5, 0, 0], [6, 0, 0]]
    q = t[10].values[2]
    @test isapprox([q.x, q.y, q.z, q.w], [0, 0, 0.382683426, 0.923879504]; atol=1e-7)
    @test t[11].times == [0, 1] && _sl_xyz.(t[11].values) == [[0, 0, 0], [1, 2, 3]]
end

@testset "Collada animation clips match ColladaLoader" begin
    r = Diff3D.parse_collada(_SL_DAE_CLIPS)
    n1, n2 = r.scene.children
    @test _sl_xyz(n2.position) == [1, 2, 3]
    walk, run = r.animations
    # three.js: duration = end - start, and 0 becomes -1, which resets it from the
    # tracks (ColladaComposer.js:931)
    @test walk.name == "walk" && walk.duration == 2 && length(walk.tracks) == 3
    @test run.name == "run" && run.duration == 2 && length(run.tracks) == 6
    @test all(t -> t.target === n1, walk.tracks) && all(t -> t.target === n2, run.tracks)
    @test _sl_xyz.(walk.tracks[1].values) == [[0, 0, 0], [1, 1, 1]]
    # BEZIER size.X: three.js keeps only the keyframe values (Diff3D interpolates
    # linearly) and size.Y comes as its own track at its own time
    @test walk.tracks[2].property == :scale && _sl_xyz.(walk.tracks[2].values) == [[1, 1, 1], [3, 1, 1]]
    @test walk.tracks[3].times == [0.5] && _sl_xyz(only(walk.tracks[3].values)) == [1, 2, 1]
    # transform(1)(3) sets row-major element 1 + 4 * 3 = 13 (ColladaComposer.js:331),
    # in the bottom row, which decomposition ignores: the position stays 1 2 3
    @test run.tracks[1].times == [0, 1, 2] && _sl_xyz.(run.tracks[1].values) == [[1, 2, 3], [1, 2, 3], [1, 2, 3]]
    @test run.tracks[4].times == [1.5] && _sl_xyz(only(run.tracks[6].values)) == [2, 2, 2]
end

@testset "Collada multi-material and textures match ColladaLoader" begin
    multi = only(Diff3D.parse_collada(_SL_DAE_MULTIMAT).scene.children)
    # three.js: one Mesh with groups 0-3, 3-6, 6-9 and two materials; the
    # third group has no material. Diff3D: a Group of one Mesh per group.
    @test multi isa Group && multi.name == "Multi" && length(multi.children) == 2
    a, b = multi.children
    @test a.material isa MeshPhongMaterial && _sl_rgb(a.material) == [1, 0, 0]
    @test b.material isa MeshLambertMaterial && _sl_rgb(b.material) == [0, 0, 1]
    @test _sl_f32(a.geometry.positions) == Float32[0, 0, 0, 1, 0, 0, 0, 1, 0]
    @test _sl_f32(b.geometry.positions) == Float32[1, 0, 0, 1, 1, 0, 0, 1, 0]
    # the default Phong specular 0x111111 converted from sRGB once more (0.0004338538406710807)
    @test isapprox(a.material.specular.r, 0.0004338538406710807; atol=1e-15)

    mktempdir() do dir
        mkpath(joinpath(dir, "sub"))
        write(joinpath(dir, "tex one.png"), _SL_DAE_PNG)
        write(joinpath(dir, "sub", "two.TGA"), _SL_DAE_TGA)
        write(joinpath(dir, "model.dae"), _SL_DAE_TEXTURE)
        for asset in (Diff3D.parse_collada(_SL_DAE_TEXTURE; base_path=dir), Diff3D.load_collada(joinpath(dir, "model.dae")))
            m = only(asset.scene.children).material
            # three.js: diffuse -> map (TextureLoader "tex%20one.png", sRGB) with the
            # MAYA extra wrapU TRUE, wrapV 0, repeatU 2, offsetV 0.25 (ColladaComposer.js:1224-1228)
            @test m.map isa Texture && m.map.wrap_s == :repeat && m.map.wrap_t == :clamp
            @test (m.map.offset.x, m.map.offset.y) == (0, 0.25) && (m.map.repeat.x, m.map.repeat.y) == (2, 1)
            @test m.map.colorspace == :srgb && size(m.map.data)[1:2] == (2, 2)
            # specular and bump take the TGA (TGALoader, no colour space), ambient
            # the PNG as lightMap; the unknown emission texture gives no map
            @test m.specular_map isa Texture && m.specular_map.colorspace == :linear
            @test m.normal_map isa Texture && m.normal_map.colorspace == :linear
            @test m.light_map isa Texture && m.light_map.colorspace == :srgb
            @test m.emissive_map === nothing
            @test m.specular_map.data[1, 1, 1:3] == [1, 0, 0] && m.specular_map.data[1, 2, 1:3] == [0, 1, 0]
        end
    end
end

@testset "Collada input ColladaLoader misreads" begin
    polygons, pentagon, colors = Diff3D.parse_collada(_SL_DAE_MISREAD).scene.children
    # every <p> of <polygons> is a polygon; three.js keeps only the last one
    # (ColladaParser.js:1347-1359)
    @test _sl_f32(polygons.geometry.positions) ==
          Float32[0, 0, 0, 1, 0, 0, 0, 1, 0, 1, 0, 0, 1, 1, 0, 0, 1, 0, 1, 0, 0, 2, 0, 0, 1, 1, 0, 2, 0, 0, 2, 1, 0, 1, 1, 0]
    # a pentagon is triangulated with the corners' own normal indices; three.js
    # reads every source with the POSITION index (ColladaComposer.js:1866-1876)
    # and loses the normals. three.js positions:
    @test _sl_f32(pentagon.geometry.positions) ==
          Float32[0.5, 1.5, 0, -0.5, 0.5, 0, 0, 0, 0, 0, 0, 0, 1, 0, 0, 1, 1, 0, 1, 1, 0, 0.5, 1.5, 0, 0, 0, 0]
    @test pentagon.geometry.normals == repeat([0.0, 0.0, 1.0], 9)
    # COLOR converts each colour; three.js starts one element early
    # (ColladaComposer.js:1815) and leaves the last blue at 0.25
    @test isapprox(colors.geometry.attributes[:color].data,
                   [1, _SL_SRGB_05, 0.050876088164650994, 0.033104766565152086, 0.13286832154414627,
                    0.6038273388475408, 1, _SL_SRGB_05, 0.050876088164650994]; atol=1e-15)
    # TEXCOORD1 in <vertices> keeps its stride; three.js gives uv1 item size 0
    # (ColladaComposer.js:1736 sets uv.stride)
    @test colors.geometry.attributes[:uv2].data == [0, 0, 1, 0, 0, 1] && colors.geometry.attributes[:uv2].item_size == 2
end

@testset "Collada hostile input raises ArgumentError" begin
    mktempdir() do dir
        mkpath(joinpath(dir, "sub"))
        write(joinpath(dir, "sub", "two.TGA"), _SL_DAE_TGA)
        write(joinpath(dir, "sub", "two.TGA.txt"), "not an image")
        for text in _SL_DAE_HOSTILE
            @test_throws ArgumentError Diff3D.parse_collada(text; base_path=dir)
        end
    end
    # a number three.js reads as Infinity names its element
    err = try
        Diff3D.parse_collada(_sl_dae_tri("0 1 2"; pos="0 0 0 1 0 0 0 1 1e999"))
    catch e
        e
    end
    @test err isa ArgumentError && startswith(err.msg, "Collada: <geometry> \"g\"")
    # three.js keeps these: a polylist polygon of 2 corners is skipped
    # (ColladaComposer.js:1842-1860 has no branch for it), and a transform
    # sampler too short for its stride decomposes to the identity
    # (three.js tracks position 0 0 0, quaternion 0 0 0 1, scale 1 1 1)
    empty = only(Diff3D.parse_collada(_sl_dae_tri("0 1 2"; prim="polylist", vcount="<vcount>2</vcount>")).scene.children)
    @test empty isa Mesh && empty.geometry.n_vertices == 0
    short = only(Diff3D.parse_collada(_sl_dae_anim(_sl_anim("a", "n1/transform", "0", "1 0 0", 16))).animations)
    @test [t.property for t in short.tracks] == [:position, :rotation, :scale]
    @test _sl_xyz(only(short.tracks[1].values)) == [0, 0, 0] && _sl_xyz(only(short.tracks[3].values)) == [1, 1, 1]
    # <vertices> without POSITION: three.js builds a mesh with no position
    # attribute (ColladaComposer.js:1776); every material group is empty
    nopos = only(Diff3D.parse_collada(replace(_SL_DAE_MULTIMAT, "semantic=\"POSITION\"" => "semantic=\"PLACE\"")).scene.children)
    @test nopos isa Group && isempty(nopos.children)
    seeds = Vector{UInt8}[last.(_SL_DAE_FIXTURES)...]
    @test _sl_fuzz(b -> Diff3D.parse_collada(String(b)), seeds, 3000, 20261130)
end

function _sl_dae_grid(m)
    io = IOBuffer()
    for j in 0:m, i in 0:m
        print(io, i, ' ', j, " 0 ")
    end
    positions = String(take!(io))
    for j in 0:(m - 1), i in 0:(m - 1)
        a = j * (m + 1) + i
        print(io, a, ' ', a + 1, ' ', a + m + 2, ' ', a, ' ', a + m + 2, ' ', a + m + 1, ' ')
    end
    return _sl_dae("""<library_geometries><geometry id="g"><mesh>$(_sl_src("p", positions, 3))
        <vertices id="v"><input semantic="POSITION" source="#p"/></vertices>
        <triangles count="$(2 * m^2)">$(_sl_input("VERTEX", "v", 0))<p>$(String(take!(io)))</p></triangles></mesh></geometry></library_geometries>
        <library_visual_scenes><visual_scene id="vs"><node id="n"><instance_geometry url="#g"/></node></visual_scene></library_visual_scenes>""")
end

@testset "Collada parsing allocates no memory per vertex" begin
    small = _sl_dae_grid(16)
    large = _sl_dae_grid(128)     # 64 times the triangles
    @test only(Diff3D.parse_collada(large).scene.children).geometry.n_faces == 2 * 128^2
    # 16384 more triangles of three corners cost a few hundred allocations
    # (growing vectors doubling six more times), not one per element.
    @test _sl_allocations(Diff3D.parse_collada, large) - _sl_allocations(Diff3D.parse_collada, small) < 400
end

# ---------------------------- loader wrappers ----------------------------

@testset "VTKLoader, ThreeMFLoader and ColladaLoader load files like three.js" begin
    mktempdir() do dir
        vtk = joinpath(dir, "poly.vtk")
        write(vtk, _SL_VTK_ASCII_POLY)
        # three.js VTKLoader.load hands the parsed BufferGeometry to onLoad
        g = Diff3D.VTKLoader(vtk)
        @test g isa BufferGeometry
        @test g.positions == Diff3D.parse_vtk(_SL_VTK_ASCII_POLY).positions
        @test g.indices == Diff3D.parse_vtk(_SL_VTK_ASCII_POLY).indices
        tmf = joinpath(dir, "basic.3mf")
        write(tmf, _SL_TMF_BASIC)
        # three.js ThreeMFLoader.load hands the build Group to onLoad
        group = Diff3D.ThreeMFLoader(tmf)
        @test group isa Group
        @test _sl_is_default_tetra(only(only(group.children).children))
        mkpath(joinpath(dir, "sub"))
        write(joinpath(dir, "tex one.png"), _SL_DAE_PNG)
        write(joinpath(dir, "sub", "two.TGA"), _SL_DAE_TGA)
        dae = joinpath(dir, "model.dae")
        write(dae, _SL_DAE_TEXTURE)
        # ColladaLoader.load resolves images against the file's directory
        asset = Diff3D.ColladaLoader(dae)
        @test asset isa Diff3D.ColladaAsset
        @test only(asset.scene.children).material.map.wrap_t == :clamp
        @test_throws SystemError Diff3D.ColladaLoader(joinpath(dir, "missing.dae"))
    end
end

# ------------------------------ review fixes ------------------------------
# Expectations below were read from three.js r186 (VTKLoader, ThreeMFLoader,
# ColladaLoader) and DOMParser in headless Chromium on the same bytes.

const _SLR_DAE_HEAD = "<?xml version=\"1.0\"?><COLLADA xmlns=\"http://www.collada.org/2005/11/COLLADASchema\" version=\"1.4.1\"><asset/>"
_slr_dae(float_text, p_text; node_attrs="", geometry_attrs="", extra="") = _SLR_DAE_HEAD *
    "<library_geometries><geometry id=\"g\"$geometry_attrs><mesh><source id=\"p\"><float_array id=\"pa\" count=\"9\">$float_text</float_array>" *
    "<technique_common><accessor source=\"#pa\" count=\"3\" stride=\"3\"/></technique_common></source>" *
    "<vertices id=\"v\"><input semantic=\"POSITION\" source=\"#p\"/></vertices><triangles count=\"1\">" *
    "<input semantic=\"VERTEX\" source=\"#v\" offset=\"0\"/><p>$p_text</p></triangles></mesh></geometry></library_geometries>" *
    "<library_visual_scenes><visual_scene id=\"s\"><node$node_attrs>$extra<instance_geometry url=\"#g\"/></node></visual_scene>" *
    "</library_visual_scenes><scene><instance_visual_scene url=\"#s\"/></scene></COLLADA>"
_slr_vtk_title = "Diff3D review fixture" * " pad"^45

@testset "JavaScript whitespace separates numbers as split(/\\s+/) does" begin
    nb = "\u00a0"
    vtk = "# vtk DataFile Version 3.0\n$_slr_vtk_title\nASCII\nDATASET POLYDATA\nPOINTS 4 float\n0 0 0$(nb)1 0 0\n" *
          "1 1 0 0$(nb)1$(nb)0\nPOLYGONS 1 5\n4 0 1$(nb)2 3\n"
    for text in (vtk, replace(vtk, nb => "\u2003"), replace(vtk, nb => "\u3000"),
                 replace(replace(vtk, nb => " "), "\n1 1 0 0" => "\n\u00a01 1 0 0\ufeff"))
        g = Diff3D.parse_vtk(text)
        @test g.positions == [0, 0, 0, 1, 0, 0, 1, 1, 0, 0, 1, 0]
        @test _sl_faces(g) == [0, 1, 2, 0, 2, 3]
    end
    # &#160; and a literal U+00A0 inside <float_array> and <p>
    asset = Diff3D.parse_collada(_slr_dae("0 0 0&#160;1 0 0$(nb)0 1 0", "0$(nb)1 2"))
    @test only(asset.scene.children).geometry.positions == [0, 0, 0, 1, 0, 0, 0, 1, 0]
    # U+200B is not JavaScript whitespace
    @test_throws ArgumentError Diff3D.parse_vtk(replace(vtk, nb => "\u200b"))
end

@testset "VTK declared counts do not reserve memory the data cannot fill" begin
    vtp(piece, format, text; extra="") = _sl_vtp(piece, """
        <Points><DataArray type="Float32" NumberOfComponents="3" format="$format">$text</DataArray></Points>
        <Polys><DataArray type="Int32" Name="connectivity" format="ascii">0 0 0</DataArray>
        <DataArray type="Int32" Name="offsets" format="ascii">3</DataArray></Polys>"""; root_attrs="header_type=\"UInt32\"$extra")
    le32(xs) = reduce(vcat, _sl_le32.(xs))
    cases = [
        vtp("NumberOfPoints=\"1099511627776\" NumberOfPolys=\"1\"", "ascii", "0 0 0"),
        vtp("NumberOfPoints=\"8589934592\" NumberOfPolys=\"1\"", "ascii", "0 0 0"),
        vtp("NumberOfPoints=\"1\" NumberOfPolys=\"1000000000000\"", "ascii", "0 0 0"),
        # a self-consistent zlib header declaring one 4 GiB block of 8 bytes
        vtp("NumberOfPoints=\"357913941\" NumberOfPolys=\"1\"", "binary",
            base64encode(vcat(le32([1, 4294967292, 0, 8]), UInt8[0x78, 0x9c, 0x03, 0x00, 0x00, 0x00, 0x00, 0x01]));
            extra=" compressor=\"vtkZLibDataCompressor\""),
    ]
    for text in cases
        @test_throws ArgumentError Diff3D.parse_vtk(text)
        @test (@allocated try Diff3D.parse_vtk(text) catch end) < 10_000_000
    end
end

@testset "XML well-formedness follows DOMParser" begin
    # DOMParser reports a parsererror for each: ColladaLoader returns null,
    # VTKLoader and ThreeMFLoader throw.
    malformed = [
        "<!-- a -- b -->", "<!-- a --->", "<a x=\"1\"y=\"2\"/>", "t ]]> u", "t \0 u", "t \v u", "t \f u",
        "&#1;", "&#xFFFE;", "&# 65;", "&#+65;", "&#x;", "&bogus;", "&nbsp;", "<a x=\"&nbsp;\"/>", "<1a/>",
        "<a!b/>", "<a 1x=\"1\"/>", "<p:a:b xmlns:p=\"u\"/>", "<p:a/>", "<a p:x=\"1\"/>",
        "<a xmlns:p=\"\"/>", "<a xmlns:p=\"u\" xmlns:q=\"u\" p:x=\"1\" q:x=\"2\"/>", "<a xmlns:xml=\"u\"/>",
        "<b xmlns:p=\"u\"/><p:c/>", "<?xml version=\"1.0\"?>", "<? x?>", "<a x=\"\x01\"/>",
        "<!-- \x02 -->", "<![CDATA[\x03]]>", "\ufffe",
    ]
    for frag in malformed
        @test_throws ArgumentError Diff3D.parse_collada(_slr_dae("0 0 0 1 0 0 0 1 0", "0 1 2"; extra="<extra>$frag</extra>"))
    end
    @test_throws ArgumentError Diff3D.parse_collada(" " * _slr_dae("0 0 0 1 0 0 0 1 0", "0 1 2"))
    # well-formed edge cases DOMParser reads
    fine = [
        "<!---->", "<!--->x-->", "<?pi?>", "<?p q?>", "<?xml-stylesheet href=\"s\"?>", "]] ]> ]]x",
        "&#x10FFFF;&#0000065;&#xd;&#9;&#xFFFD;", "<b xml:lang=\"en\"/>",
        "<p:b xmlns:p=\"u1\"><p:c xmlns:p=\"u2\" p:x=\"1\"/><p:d p:y=\"2\"/></p:b>",
        "<b xmlns:p=\"u1\" xmlns:q=\"u2\" p:x=\"1\" q:x=\"2\" x=\"3\"/>", "<b\tc=\"1\"\n d='2'\r\n/>",
        "<é ü=\"1\"><日本/></é>", "<b xmlns=\"u\"><c xmlns=\"\"/></b>",
    ]
    for frag in fine
        asset = Diff3D.parse_collada(_slr_dae("0 0 0 1 0 0 0 1 0", "0 1 2"; extra="<extra>$frag</extra>"))
        @test only(asset.scene.children).geometry.positions == [0, 0, 0, 1, 0, 0, 0, 1, 0]
    end
    # A CR inside CDATA is normalised as everywhere else in the document.
    asset = Diff3D.parse_collada(_slr_dae("0 0 0 1 0 0 0 1 0", "0 1 2"; node_attrs=" name=\"n\"",
                                          geometry_attrs=" name=\"g\""))
    @test only(asset.scene.children).name == "n"
    doc = Diff3D._xml_parse("<a><![CDATA[l1\r\nl2\rl3]]></a>", "XML")
    @test Diff3D._xml_text(doc, doc.root) == "l1\nl2\nl3"
end

@testset "malformed UTF-8 is decoded as TextDecoder does" begin
    # each maximal ill-formed subsequence becomes one U+FFFD
    rep(bytes) = Diff3D._utf8_replace_invalid(String(copy(bytes)))
    @test rep(UInt8[0x61, 0xe9, 0x62]) == "a\ufffdb"
    @test rep(UInt8[0xc0, 0x80]) == "\ufffd\ufffd"
    @test rep(UInt8[0xe0, 0x80, 0x80]) == "\ufffd\ufffd\ufffd"
    @test rep(UInt8[0xed, 0xa0, 0x80]) == "\ufffd\ufffd\ufffd"
    @test rep(UInt8[0xf4, 0x90, 0x80, 0x80]) == "\ufffd"^4
    @test rep(UInt8[0xe6, 0x97, 0x41]) == "\ufffdA"
    @test rep(UInt8[0xf0, 0x9f, 0x98]) == "\ufffd"
    @test rep(UInt8[0xe6, 0x97, 0xa5, 0xff]) == "日\ufffd"
    # three.js reads these documents; names keep the replacement characters
    dae = Vector{UInt8}(codeunits(_slr_dae("0 0 0 1 0 0 0 1 0", "0 1 2"; node_attrs=" name=\"n\xe9\xff\"")))
    asset = Diff3D.parse_collada(String(dae))
    @test only(asset.scene.children).name == "n\ufffd\ufffd"
    model = _sl_model("<basematerials id=\"5\"><base name=\"r\xe9d\" displaycolor=\"#FF0000\"/></basematerials>" *
                      _sl_tetra_object(1; attrs="name=\"n\xc0\x80m\" pid=\"5\" pindex=\"0\""), "  <item objectid=\"1\"/>")
    object = only(Diff3D.parse_3mf(_sl_3mf(model)).children)
    @test object.name == "n\ufffd\ufffdm"
    @test only(object.children).name == "n\ufffd\ufffdm"
    vtp = replace(_SL_VTP_ASCII, "<PolyData>" => "<!-- caf\xe9 --><PolyData>")
    @test Diff3D.parse_vtk(vtp).positions == Diff3D.parse_vtk(_SL_VTP_ASCII).positions
end
