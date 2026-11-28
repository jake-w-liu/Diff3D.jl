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
