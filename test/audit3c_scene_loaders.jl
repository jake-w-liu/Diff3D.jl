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
        _sl_3mf(replace(good_model, "Diff3D fixture" => "\xff\xfe")),                        # not UTF-8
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
