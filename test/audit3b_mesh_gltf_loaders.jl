using Test, Diff3D

const _A3B_DIR = mktempdir()
_a3b_counter = Ref(0)

function _a3b_file(content, ext::String)
    _a3b_counter[] += 1
    path = joinpath(_A3B_DIR, "f$(_a3b_counter[])$ext")
    write(path, content)
    return path
end

_a3b_srgb_to_linear(c) = c <= 0.04045 ? c / 12.92 : ((c + 0.055) / 1.055)^2.4

# In-memory glTF builder (as in test/audit3_loaders_gltf.jl): every accessor
# gets its own buffer view in buffer 0, and documents go through the internal
# entry points load_gltf uses after reading the buffers.
mutable struct A3BGLTF
    bin::Vector{UInt8}
    views::Vector{Any}
    accessors::Vector{Any}
end
A3BGLTF() = A3BGLTF(UInt8[], Any[], Any[])

const _A3B_CTYPES = Dict(Float32 => 5126, Int8 => 5120, UInt8 => 5121,
                         Int16 => 5122, UInt16 => 5123, UInt32 => 5125)
const _A3B_NCOMP = Dict("SCALAR" => 1, "VEC2" => 2, "VEC3" => 3, "VEC4" => 4, "MAT4" => 16)

function _a3b_accessor!(b::A3BGLTF, data::Vector{T}, type::String;
                        minmax::Bool=false) where {T}
    while length(b.bin) % 4 != 0
        push!(b.bin, 0x00)
    end
    push!(b.views, Dict{String,Any}("buffer" => 0, "byteOffset" => length(b.bin),
                                    "byteLength" => sizeof(data)))
    append!(b.bin, reinterpret(UInt8, data))
    n = _A3B_NCOMP[type]
    acc = Dict{String,Any}("bufferView" => length(b.views) - 1,
                           "componentType" => _A3B_CTYPES[T],
                           "count" => length(data) ÷ n, "type" => type)
    if minmax
        acc["min"] = [Float64(minimum(data[k:n:end])) for k in 1:n]
        acc["max"] = [Float64(maximum(data[k:n:end])) for k in 1:n]
    end
    push!(b.accessors, acc)
    return length(b.accessors) - 1
end

function _a3b_doc(b::A3BGLTF, doc::Dict{String,Any})
    doc["asset"] = Dict{String,Any}("version" => "2.0")
    doc["accessors"] = b.accessors
    doc["bufferViews"] = b.views
    doc["buffers"] = [Dict{String,Any}("byteLength" => length(b.bin))]
    Diff3D._gltf_validate_document(doc)
    return doc, [copy(b.bin)]
end

function _a3b_objects(root)
    out = Any[]
    traverse(root, o -> push!(out, o))
    return out
end

_a3b_meshes(root) = filter(o -> o isa Mesh, _a3b_objects(root))

# One OBJ exercising every record load_obj and load_obj_groups share: a
# backslash continuation, `v x y z r g b` colours, an inline `#` comment after
# a coloured vertex, a face with normals and a face without them.
const _A3B_MIXED_OBJ = """
# mixed features
v 0 0 0 1 0.5 0
v 1 0 0 0 1 0.25
v 0 1 0 0.2 0.4 1 # trailing comment
v 1 1 0.5 0.9 0.1 0.3
vt 0 0
vt 1 0
vt 0 1
vn 0 0.6 0.8
usemtl a
f 1/1/1 2/2/1 \\
3/3/1
usemtl b
f 2/2 4/1 3/3
"""

@testset "load_obj_groups produces load_obj's geometry (three.js OBJLoader)" begin
    path = _a3b_file(_A3B_MIXED_OBJ, ".obj")
    geo = load_obj(path)
    grouped, face_mtl, mats = load_obj_groups(path)
    @test grouped.positions == geo.positions
    @test grouped.normals == geo.normals
    @test grouped.uvs == geo.uvs
    @test grouped.indices == geo.indices
    @test get_attribute(grouped, :color).data == get_attribute(geo, :color).data
    @test face_mtl == ["a", "b"]
    @test isempty(mats)
    # three.js r186 OBJLoader.parse of the same text (Float32 attributes):
    # one mesh, normal from `vn` on face 1 and addFaceNormal on face 2,
    # colours setRGB(..., SRGBColorSpace) (OBJLoader.js:520-535).
    @test geo.positions == [0.0, 0, 0, 1, 0, 0, 0, 1, 0, 1, 0, 0, 1, 1, 0.5, 0, 1, 0]
    @test isapprox(geo.normals,
                   [0, 0.6000000238418579, 0.800000011920929,
                    0, 0.6000000238418579, 0.800000011920929,
                    0, 0.6000000238418579, 0.800000011920929,
                    -0.40824830532073975, -0.40824830532073975, 0.8164966106414795,
                    -0.40824830532073975, -0.40824830532073975, 0.8164966106414795,
                    -0.40824830532073975, -0.40824830532073975, 0.8164966106414795];
                   atol=1e-7)
    @test isapprox(get_attribute(grouped, :color).data,
                   [1, 0.21404114365577698, 0, 0, 1, 0.05087608844041824,
                    0.03310476616024971, 0.13286831974983215, 1,
                    0, 1, 0.05087608844041824,
                    0.7874122858047485, 0.010022825561463833, 0.07323895394802094,
                    0.03310476616024971, 0.13286831974983215, 1]; atol=1e-7)
    @test geo.uvs == [0.0, 0, 1, 0, 0, 1, 1, 0, 0, 0, 0, 1]

    # A continuation that previously split the face record in load_obj_groups.
    cont = _a3b_file("v 0 0 0\nv 1 0 0\nv 0 1 0\nf 1 2 \\\n3\n", ".obj")
    @test load_obj_groups(cont)[1].indices == load_obj(cont).indices == [1, 2, 3]
    # A coloured vertex followed by an inline comment keeps its colour.
    @test has_attribute(load_obj_groups(_a3b_file(
        "v 0 0 0 1 0 0\nv 1 0 0 0 1 0\nv 0 1 0 0 0 1 # c\nf 1 2 3\n", ".obj"))[1], :color)
    # Malformed input raises the same errors from both entry points.
    for (text, msg) in ("v 0 0 0\nv 1 0 0\nf 1 2 \\\n" => "OBJ face requires at least 3 vertices",
                        "v 0 0 0 1 x 0\n" => "OBJ v green must be a number",
                        "v 0 0 0\nv 1 0 0\nv 0 1 0\nf 1 2 9\n" =>
                            "OBJ vertex index 9 out of bounds for 3 vertices")
        p = _a3b_file(text, ".obj")
        @test_throws msg load_obj(p)
        @test_throws msg load_obj_groups(p)
    end
end

@testset "PLY colours are sRGB and stored linear (three.js PLYLoader)" begin
    header = "ply\nformat ascii 1.0\nelement vertex 3\nproperty float x\n" *
             "property float y\nproperty float z\n"
    face = "element face 1\nproperty list uchar int vertex_indices\nend_header\n"
    # Float channels: PLYLoader.js:629-643 setRGB(..., SRGBColorSpace) and
    # keeps the linear float. three.js r186 output (Float32):
    floats = load_ply(_a3b_file(header * "property float red\nproperty float green\n" *
                                "property float blue\n" * face *
                                "0 0 0 0.5 0.25 1\n1 0 0 0.1 0.04 0.9\n" *
                                "0 1 0 0.75 0 0.3\n3 0 1 2\n", ".ply"))
    @test isapprox(get_attribute(floats, :color).data,
                   [0.21404114365577698, 0.05087608844041824, 1,
                    0.010022825561463833, 0.0030959751456975937, 0.7874122858047485,
                    0.5225215554237366, 0, 0.07323895394802094]; atol=1e-7)
    # uchar channels: c/255 read as sRGB. three.js stores the result back in a
    # normalized Uint8 attribute (Math.round(linear * 255)); Diff3D keeps the
    # unrounded linear value, within half a step of three.js r186's output.
    bytes = load_ply(_a3b_file(header * "property uchar red\nproperty uchar green\n" *
                               "property uchar blue\n" * face *
                               "0 0 0 128 64 255\n1 0 0 26 10 230\n" *
                               "0 1 0 191 0 77\n3 0 1 2\n", ".ply"))
    col = get_attribute(bytes, :color).data
    @test col == _a3b_srgb_to_linear.([128, 64, 255, 26, 10, 230, 191, 0, 77] ./ 255)
    @test maximum(abs.(col .- [0.21568627450980393, 0.050980392156862744, 1,
                               0.011764705882352941, 0.00392156862745098, 0.792156862745098,
                               0.5215686274509804, 0, 0.07450980392156863])) <= 0.5 / 255
    # save_ply writes sRGB like PLYExporter, so colours now round-trip.
    box = BoxGeometry()
    set_attribute!(box, :color, [mod(0.37i, 1.0) for i in 1:3box.n_vertices], 3)
    for kw in ((;), (binary=true,), (binary=true, little_endian=true))
        back = load_ply(Diff3D.save_ply(_a3b_file("", ".ply"), box; kw...))
        @test isapprox(get_attribute(back, :color).data,
                       get_attribute(box, :color).data; atol=1e-14)
    end
end

# Face texcoord lists and face colours, PLYLoader.js:660-710 and 545-563.
const _A3B_FACE_PLY = """
ply
format ascii 1.0
element vertex 4
property float x
property float y
property float z
property float diffuse_red
property float diffuse_green
property float diffuse_blue
property float quality
property float conf
element face 2
property list uchar int vertex_indices
property list uchar float texcoord
property uchar red
property uchar green
property uchar blue
end_header
0 0 0 0.5 0.25 1 7 8
1 0 0 0.1 0.2 0.3 9 10
0 1 0 1 0 0.04 11 12
1 1 0 0.9 0.8 0.7 13 14
3 0 1 2 6 0 0 1 0 0 1 200 100 50
3 1 3 2 6 1 0 1 1 0 1 10 128 255
"""

@testset "PLY face texcoords, face colours and property mappings (PLYLoader)" begin
    geo = load_ply(_a3b_file(_A3B_FACE_PLY, ".ply"))
    # three.js r186 PLYLoader.parse: toNonIndexed geometry, uv from texcoord,
    # colour from the face (replacing the vertex colours).
    @test geo.indices == 1:6 && geo.n_vertices == 6 && geo.n_faces == 2
    @test geo.positions == [0.0, 0, 0, 1, 0, 0, 0, 1, 0, 1, 0, 0, 1, 1, 0, 0, 1, 0]
    @test geo.uvs == [0.0, 0, 1, 0, 0, 1, 1, 0, 1, 1, 0, 1]
    # three.js truncates linear * 255 into a Uint8 attribute
    # ([147, 32, 8] and [0, 55, 255] / 255); Diff3D keeps the float.
    face1 = _a3b_srgb_to_linear.([200, 100, 50] ./ 255)
    face2 = _a3b_srgb_to_linear.([10, 128, 255] ./ 255)
    @test get_attribute(geo, :color).data == vcat(face1, face1, face1, face2, face2, face2)
    @test maximum(abs.(vcat(face1, face2) .- [147, 32, 8, 0, 55, 255] ./ 255)) < 1 / 255
    # Smooth normals are computed on the indexed mesh before de-indexing.
    @test geo.normals == repeat([0.0, 0, 1], 6)

    # setPropertyNameMapping renames file properties; setCustomPropertyNameMapping
    # adds attributes. three.js r186 output for the qc values: [7,8, 9,10, ...];
    # here the custom attribute is also expanded with the corners.
    mapped = load_ply(_a3b_file(replace(_A3B_FACE_PLY, "texcoord" => "tc"), ".ply");
                      property_name_mapping=Dict("diffuse_red" => "r0"),
                      custom_property_mapping=Dict(:qc => ["quality", "conf"]))
    qc = get_attribute(mapped, :qc)
    @test qc.item_size == 2
    @test qc.data == [7.0, 8, 9, 10, 11, 12, 9, 10, 13, 14, 11, 12]
    # Without the texcoord list only the face colours de-index the mesh.
    @test isempty(mapped.uvs)
    # Mapping diffuse_red away leaves the vertex colour incomplete; with no
    # face colours there is then no colour attribute at all.
    nofacecol = replace(_A3B_FACE_PLY, "property uchar red\nproperty uchar green\n" *
                        "property uchar blue\n" => "",
                        " 200 100 50" => "", " 10 128 255" => "")
    plain = load_ply(_a3b_file(nofacecol, ".ply"))
    # The texcoord list still de-indexes the mesh: corners (0,1,2), (1,3,2)
    # carry the Float32 vertex colours, read as sRGB.
    vcol = _a3b_srgb_to_linear.(Float64.(Float32[0.5, 0.25, 1, 0.1, 0.2, 0.3,
                                                 1, 0, 0.04, 0.9, 0.8, 0.7]))
    @test plain.indices == 1:6
    @test get_attribute(plain, :color).data == vcol[vcat(1:3, 4:6, 7:9, 4:6, 10:12, 7:9)]
    renamed = load_ply(_a3b_file(nofacecol, ".ply");
                       property_name_mapping=Dict("diffuse_red" => "r0"))
    @test !has_attribute(renamed, :color)
    rerouted = load_ply(_a3b_file(replace(nofacecol, "diffuse_red" => "weird"), ".ply");
                        property_name_mapping=Dict("weird" => "red"))
    @test has_attribute(rerouted, :color)

    # Quads and larger polygons carry their texcoords through the split.
    quad = """
    ply
    format ascii 1.0
    element vertex 5
    property float x
    property float y
    property float z
    element face 1
    property list uchar int vertex_indices
    property list uchar float texcoord
    end_header
    0 0 0
    1 0 0
    1 1 0
    0 1 0
    -1 0.5 0
    5 0 1 2 3 4 10 0 0 1 0 1 1 0 1 -1 0.5
    """
    g = load_ply(_a3b_file(quad, ".ply"))
    @test g.n_faces == 3
    @test g.uvs == [0.0, 0, 1, 0, 1, 1, 0, 0, 1, 1, 0, 1, 0, 0, 0, 1, -1, 0.5]

    # Binary little-endian with the same face data.
    io = IOBuffer()
    write(io, "ply\nformat binary_little_endian 1.0\nelement vertex 3\n" *
              "property float x\nproperty float y\nproperty float z\n" *
              "element face 1\nproperty list uchar int vertex_indices\n" *
              "property list uchar float texcoord\nproperty float red\n" *
              "property float green\nproperty float blue\nend_header\n")
    foreach(x -> write(io, htol(Float32(x))), (0, 0, 0, 1, 0, 0, 0, 1, 0))
    write(io, UInt8(3), htol.(Int32[0, 1, 2])...)
    write(io, UInt8(6), htol.(Float32[0, 0, 1, 0, 0, 1])...)
    write(io, htol.(Float32[0.5, 0.25, 1])...)
    bin = load_ply(_a3b_file(take!(io), ".ply"))
    @test bin.uvs == [0.0, 0, 1, 0, 0, 1]
    @test get_attribute(bin, :color).data == repeat(_a3b_srgb_to_linear.([0.5, 0.25, 1]), 3)
end

@testset "PLY face data and mappings reject malformed input" begin
    base = "ply\nformat ascii 1.0\nelement vertex 3\nproperty float x\n" *
           "property float y\nproperty float z\nelement face 1\n" *
           "property list uchar int vertex_indices\n"
    verts = "0 0 0\n1 0 0\n0 1 0\n"
    @test_throws "PLY face row 1 texcoord has 4 values; expected 6" load_ply(_a3b_file(
        base * "property list uchar float texcoord\nend_header\n" * verts *
        "3 0 1 2 4 0 0 1 0\n", ".ply"))
    @test_throws "PLY face row 1 property texcoord item 2 must be a number" load_ply(_a3b_file(
        base * "property list uchar float texcoord\nend_header\n" * verts *
        "3 0 1 2 6 0 x 1 0 0 1\n", ".ply"))
    @test_throws "PLY face row 1 color channel red is outside the non-negative i8 range" load_ply(
        _a3b_file(base * "property char red\nproperty uchar green\nproperty uchar blue\n" *
                  "end_header\n" * verts * "3 0 1 2 -1 0 0\n", ".ply"))
    # A binary NaN face colour is an error rather than a NaN attribute.
    io = IOBuffer()
    write(io, replace(base, "ascii" => "binary_little_endian") *
              "property float red\nproperty float green\nproperty float blue\nend_header\n")
    foreach(x -> write(io, htol(Float32(x))), (0, 0, 0, 1, 0, 0, 0, 1, 0))
    write(io, UInt8(3), htol.(Int32[0, 1, 2])..., htol.(Float32[NaN, 0, 0])...)
    @test_throws "PLY face row 1 color channel red must be finite" load_ply(
        _a3b_file(take!(io), ".ply"))
    # A truncated binary texcoord list is reported, not read past the end.
    io = IOBuffer()
    write(io, replace(base, "ascii" => "binary_little_endian") *
              "property list uint float texcoord\nend_header\n")
    foreach(x -> write(io, htol(Float32(x))), (0, 0, 0, 1, 0, 0, 0, 1, 0))
    write(io, UInt8(3), htol.(Int32[0, 1, 2])..., htol(UInt32(1_000_000_000)))
    @test_throws "PLY binary element data is truncated" load_ply(_a3b_file(take!(io), ".ply"))

    plain = _a3b_file(base * "end_header\n" * verts * "3 0 1 2\n", ".ply")
    @test_throws "PLY vertex element has no property q for custom attribute a" load_ply(
        plain; custom_property_mapping=Dict(:a => ["q"]))
    @test_throws "cannot replace the position attribute" load_ply(
        plain; custom_property_mapping=Dict(:position => ["x"]))
    @test_throws "non-empty list of property names" load_ply(
        plain; custom_property_mapping=Dict(:a => String[]))
    @test_throws "must map property names to property names" load_ply(
        plain; property_name_mapping=Dict("x" => 1))
    @test_throws "PLY vertex property idx must be scalar" load_ply(_a3b_file(
        "ply\nformat ascii 1.0\nelement vertex 1\nproperty float x\nproperty float y\n" *
        "property float z\nproperty list uchar int idx\nend_header\n0 0 0 1 5\n", ".ply");
        custom_property_mapping=Dict(:a => ["idx"]))
end

@testset "MTL colours are sRGB and the last map statement wins (MTLLoader)" begin
    dir = mktempdir()
    save_png(joinpath(dir, "second.png"), fill(0.75, 1, 1, 3))
    write(joinpath(dir, "m.mtl"),
          "newmtl a\nKd 0.5 0.25 1\nKs 0.2 0.04 0.9\nKe 0.1 0.6 0.0\nNs 12\n" *
          "map_Kd -s 2 3 first_missing.png\nmap_Kd second.png\nd 0.4\n" *
          "norm missing_normal.png\nnorm second.png\nnewmtl e\nd 1.5\nTr -0.5\n")
    mats = load_mtl(joinpath(dir, "m.mtl"))
    a = mats["a"]
    # three.js r186 MTLLoader.parse(...).create("a"), MTLLoader.js:395-409.
    @test isapprox(collect((a.color.r, a.color.g, a.color.b)),
                   [0.2140411404715882, 0.050876088164650994, 1]; rtol=1e-9)
    @test isapprox(collect((a.specular.r, a.specular.g, a.specular.b)),
                   [0.033104766565152086, 0.003095975232, 0.7874122893910657]; rtol=1e-9)
    @test isapprox(collect((a.emissive.r, a.emissive.g, a.emissive.b)),
                   [0.01002282557165656, 0.31854677811435356, 0]; rtol=1e-9)
    @test a.shininess == 12 && a.opacity == 0.4 && a.transparent
    # MTLLoader.js:150 `info[key] = value`: only the last map_Kd / norm is
    # used, so the missing first files are never opened.
    @test sample_texture(a.map, 0.5, 0.5).r ≈ 0.75 atol=1/255
    @test a.map.repeat == Vec2(1.0, 1.0)
    @test a.normal_map isa Texture
    # Without Ks the MeshPhongMaterial default specular is kept unchanged.
    e = mats["e"]
    @test e.specular == MeshPhongMaterial().specular
    # d above 1 and Tr below 0 are ignored, as in MTLLoader (opacity 1, opaque).
    @test e.opacity == 1.0 && !e.transparent
    # A malformed earlier map statement is still reported.
    @test_throws "MTL map_Kd requires a texture path" load_mtl(_a3b_file(
        "newmtl x\nmap_Kd -s 1 1\nmap_Kd second.png\n", ".mtl"))
    # MTLLoader would produce a negative opacity; Diff3D raises instead.
    @test_throws "MTL material b: Tr 1.5 gives a negative opacity" load_mtl(
        _a3b_file("newmtl b\nTr 1.5\n", ".mtl"))
    @test_throws "MTL material c: d -0.5 gives a negative opacity" load_mtl(
        _a3b_file("newmtl c\nd -0.5\n", ".mtl"))
end

@testset "glTF primitives without NORMAL are flat-shaded (GLTFLoader)" begin
    # A folded pair of triangles sharing the edge (0,1). glTF 2.0 §3.7.2.1
    # asks for flat normals; three.js r186 keeps the index and sets
    # material.flatShading = true (GLTFLoader.js:3559, oracle: flatShading
    # true, index [0,1,2,1,0,3]), so each fragment uses its face normal.
    # Diff3D gives every triangle its own corners and face normal, which all
    # its renderers and the browser export draw flat.
    b = A3BGLTF()
    pos = _a3b_accessor!(b, Float32[0, 0, 0, 1, 0, 0, 0, 1, 0, 0, 1, 1e-4], "VEC3")
    idx = _a3b_accessor!(b, UInt16[0, 1, 2, 1, 0, 3], "SCALAR")
    doc, bufs = _a3b_doc(b, Dict{String,Any}(
        "scene" => 0, "scenes" => [Dict("nodes" => [0])], "nodes" => [Dict("mesh" => 0)],
        "meshes" => [Dict("primitives" => [Dict("attributes" => Dict("POSITION" => pos),
                                                "indices" => idx)])]))
    mesh = only(_a3b_meshes(Diff3D._gltf_build_scene(doc, bufs)))
    geo = mesh.geometry
    @test geo.indices == 1:6 && geo.n_faces == 2
    @test geo.positions == Float64.(Float32[0, 0, 0, 1, 0, 0, 0, 1, 0, 1, 0, 0, 0, 0, 0, 0, 1, 1e-4])
    # Face normals: cross(b - a, c - a) normalised.
    z = Float64(1f-4)
    n2 = [0.0, z, -1.0] ./ hypot(z, 1.0)
    @test geo.normals[1:9] == repeat([0.0, 0, 1], 3)
    @test isapprox(geo.normals[10:18], repeat(n2, 3); atol=1e-15)

    # A skinned primitive without NORMAL keeps its joints per corner.
    b = A3BGLTF()
    pos = _a3b_accessor!(b, Float32[0, 0, 0, 1, 0, 0, 0, 1, 0, 1, 1, 0], "VEC3")
    idx = _a3b_accessor!(b, UInt16[0, 1, 2, 1, 3, 2], "SCALAR")
    joints = _a3b_accessor!(b, UInt8[0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0], "VEC4")
    weights = _a3b_accessor!(b, Float32[1, 0, 0, 0, 1, 0, 0, 0, 1, 0, 0, 0, 1, 0, 0, 0], "VEC4")
    doc, bufs = _a3b_doc(b, Dict{String,Any}(
        "scene" => 0, "scenes" => [Dict("nodes" => [0, 1])],
        "nodes" => [Dict("mesh" => 0, "skin" => 0), Dict("name" => "joint")],
        "skins" => [Dict("joints" => [1])],
        "meshes" => [Dict("primitives" => [Dict(
            "attributes" => Dict("POSITION" => pos, "JOINTS_0" => joints,
                                 "WEIGHTS_0" => weights), "indices" => idx)])]))
    skinned = only(filter(o -> o isa SkinnedMesh, _a3b_objects(Diff3D._gltf_build_scene(doc, bufs))))
    @test skinned.geometry.n_vertices == 6
    @test skinned.geometry.normals == repeat([0.0, 0, 1], 6)
end

@testset "glTF weights channels need morph targets; KHR_materials_ior 0" begin
    # three.js gives only meshes with morph attributes morphTargetInfluences
    # and so creates no track for a weights channel on a mesh without targets
    # (oracle: zero tracks). glTF requires such a mesh to have targets; Diff3D
    # reports the channel instead of writing influences the mesh cannot use.
    b = A3BGLTF()
    pos = _a3b_accessor!(b, Float32[0, 0, 0, 1, 0, 0, 0, 1, 0], "VEC3")
    t = _a3b_accessor!(b, Float32[0, 1], "SCALAR"; minmax=true)
    w = _a3b_accessor!(b, Float32[0, 1], "SCALAR")
    doc, bufs = _a3b_doc(b, Dict{String,Any}(
        "scene" => 0, "scenes" => [Dict("nodes" => [0])], "nodes" => [Dict("mesh" => 0)],
        "meshes" => [Dict("primitives" => [Dict("attributes" => Dict("POSITION" => pos))])],
        "animations" => [Dict("samplers" => [Dict("input" => t, "output" => w)],
                              "channels" => [Dict("sampler" => 0,
                                                  "target" => Dict("node" => 0, "path" => "weights"))])]))
    @test_throws "glTF weights animation targets node 0, which has no morph-target primitives" Diff3D._gltf_build_asset(doc, bufs)

    # KHR_materials_ior: ior 0 is the spec's infinite index of refraction;
    # three.js GLTFLoader.js:1277 stores it as 1000 (oracle: ior 1000).
    function ior_material(ior)
        b = A3BGLTF()
        pos = _a3b_accessor!(b, Float32[0, 0, 0, 1, 0, 0, 0, 1, 0], "VEC3")
        nrm = _a3b_accessor!(b, Float32[0, 0, 1, 0, 0, 1, 0, 0, 1], "VEC3")
        doc, bufs = _a3b_doc(b, Dict{String,Any}(
            "scene" => 0, "scenes" => [Dict("nodes" => [0])], "nodes" => [Dict("mesh" => 0)],
            "materials" => [Dict("extensions" => Dict("KHR_materials_ior" => Dict("ior" => ior)))],
            "meshes" => [Dict("primitives" => [Dict("attributes" => Dict("POSITION" => pos, "NORMAL" => nrm),
                                                    "material" => 0)])]))
        return only(_a3b_meshes(Diff3D._gltf_build_scene(doc, bufs))).material
    end
    @test ior_material(0.0).ior == 1000.0
    @test ior_material(1.7).ior == 1.7
    @test_throws "glTF KHR_materials_ior ior must be 0 or at least 1" ior_material(0.5)

    # A texture on TEXCOORD_2 or TEXCOORD_3 (three.js uv2/uv3) is reported by
    # the loader rather than as a generic Texture argument error.
    @test_throws "glTF texture texCoord 2 is not supported" Diff3D._gltf_texture_transform(
        Dict{String,Any}("index" => 0, "texCoord" => 2))
end

@testset "load_obj_scene builds OBJLoader's objects, lines and points" begin
    text = "v 0 0 0 1 0 0\nv 1 0 0 0 1 0\nv 0 1 0 0 0 1\nv 1 1 0 0.5 0.5 0.5\n" *
           "o tri\nf 1 2 3\no wire\nl 1 2\nl 2 4\no cloud\np 1 3 4\n"
    root = Diff3D.load_obj_scene(_a3b_file(text, ".obj"))
    # three.js r186 OBJLoader.parse of the same text: Mesh "tri",
    # LineSegments "wire", Points "cloud" (OBJLoader.js:812-860).
    @test [typeof(c) for c in root.children] == [Mesh, LineSegments, PointsObject]
    @test [c.name for c in root.children] == ["tri", "wire", "cloud"]
    tri, wire, cloud = root.children
    @test tri.geometry.positions == [0.0, 0, 0, 1, 0, 0, 0, 1, 0]
    @test tri.geometry.normals == [0.0, 0, 1, 0, 0, 1, 0, 0, 1]
    @test get_attribute(tri.geometry, :color).data == [1.0, 0, 0, 0, 1, 0, 0, 0, 1]
    @test tri.material isa MeshPhongMaterial && tri.material.vertex_colors
    @test wire.geometry.positions == [0.0, 0, 0, 1, 0, 0, 1, 0, 0, 1, 1, 0]
    @test wire.material isa LineBasicMaterial
    @test cloud.geometry.positions == [0.0, 0, 0, 0, 1, 0, 1, 1, 0]
    @test isapprox(get_attribute(cloud.geometry, :color).data,
                   [1, 0, 0, 0, 0, 1, 0.21404114365577698, 0.21404114365577698,
                    0.21404114365577698]; atol=1e-7)
    @test cloud.material isa PointsMaterial && cloud.material.size == 1.0 &&
          !cloud.material.size_attenuation

    # A polyline is its consecutive segments (three.js would pair the
    # vertices of `l 1 2 3` as 1-2 only); negative indices are relative.
    @test_throws "OBJ uv index 1 out of bounds for 0 texture coordinates" Diff3D.load_obj_scene(
        _a3b_file("v 0 0 0\nv 1 0 0\nl 1/1 2\n", ".obj"))
    poly = Diff3D.load_obj_scene(_a3b_file("v 0 0 0\nv 1 0 0\nv 1 1 0\nl 1 -2 -1\n", ".obj"))
    @test only(poly.children).geometry.positions == [0.0, 0, 0, 1, 0, 0, 1, 0, 0, 1, 1, 0]

    # Objects with several materials get one mesh per material; library
    # colours reach lines and points (size 10 with a library material).
    dir = mktempdir()
    write(joinpath(dir, "m.mtl"), "newmtl red\nKd 1 0 0\nnewmtl blue\nKd 0 0 1\n")
    write(joinpath(dir, "s.obj"),
          "mtllib m.mtl\nv 0 0 0\nv 1 0 0\nv 0 1 0\nv 1 1 0\ng part\nusemtl red\n" *
          "f 1 2 3\nusemtl blue\nf 2 4 3\nusemtl red\nf 1 2 4\nl 1 4\np 2\n")
    scene = Diff3D.load_obj_scene(joinpath(dir, "s.obj"))
    flat = load_obj(joinpath(dir, "s.obj"))
    meshes = filter(c -> c isa Mesh, scene.children)
    @test [m.material.color for m in meshes] == [Color3(1.0, 0, 0), Color3(0.0, 0, 1)]
    @test meshes[1].geometry.positions == flat.positions[vcat(1:9, 19:27)]
    @test meshes[2].geometry.normals == flat.normals[10:18]
    @test all(c -> c.name == "part", scene.children)
    line = only(filter(c -> c isa LineSegments, scene.children))
    @test line.material.color == Color3(1.0, 0, 0)
    pts = only(filter(c -> c isa PointsObject, scene.children))
    @test pts.material.color == Color3(1.0, 0, 0) && pts.material.size == 10.0

    # With a library, three.js r186 OBJLoader.setMaterials(MTLLoader.parse(...))
    # (oracle): line and point materials copy the library opacity and
    # transparency, vertex colours stay off for meshes and points, and an
    # unknown name gets a default Phong material (points of size 10).
    write(joinpath(dir, "g.mtl"), "newmtl glass\nKd 0.5 0.25 1\nd 0.5\n")
    write(joinpath(dir, "g.obj"),
          "mtllib g.mtl\nv 0 0 0 1 0 0\nv 1 0 0 0 1 0\nv 0 1 0 0 0 1\nv 1 1 0 0.5 0.5 0.5\n" *
          "o tri\nusemtl glass\nf 1 2 3\no wire\nl 1 2 4\no cloud\np 1 3 4\n" *
          "o other\nusemtl nomat\np 2\n")
    tri, wire, cloud, other = Diff3D.load_obj_scene(joinpath(dir, "g.obj")).children
    glass = Color3(0.2140411404715882, 0.050876088164650994, 1.0)
    @test tri.material.opacity == 0.5 && tri.material.transparent && !tri.material.vertex_colors
    @test isapprox(wire.material.color.r, glass.r; atol=1e-9) && wire.material.opacity == 0.5
    @test cloud.material.opacity == 0.5 && cloud.material.transparent &&
          cloud.material.size == 10.0 && !has_attribute(cloud.geometry, :color)
    @test isapprox(cloud.material.color.b, glass.b; atol=1e-9)
    @test other.material.color == Color3(1.0, 1.0, 1.0) && other.material.size == 10.0 &&
          other.material.opacity == 1.0 && !has_attribute(other.geometry, :color)

    # Only vertices: one point cloud (OBJLoader.js:870-890).
    cloud_only = Diff3D.load_obj_scene(_a3b_file("v 0 0 0\nv 1 2 3\n", ".obj"))
    @test only(cloud_only.children) isa PointsObject
    @test only(cloud_only.children).geometry.positions == [0.0, 0, 0, 1, 2, 3]
    # The fallback Points is unnamed even after an `o` declaration (oracle).
    @test only(Diff3D.load_obj_scene(_a3b_file("o named\nv 0 0 0\n", ".obj")).children).name == ""
    @test isempty(Diff3D.load_obj_scene(_a3b_file("# nothing\n", ".obj")).children)

    # Malformed primitive records.
    @test_throws "OBJ line requires at least 2 vertices" Diff3D.load_obj_scene(
        _a3b_file("v 0 0 0\nl 1\n", ".obj"))
    @test_throws "OBJ point requires at least 1 vertex" Diff3D.load_obj_scene(
        _a3b_file("v 0 0 0\np\n", ".obj"))
    @test_throws "OBJ vertex index 5 out of bounds for 1 vertices" Diff3D.load_obj_scene(
        _a3b_file("v 0 0 0\np 5\n", ".obj"))
    @test_throws "OBJ vertex index must be an integer" Diff3D.load_obj_scene(
        _a3b_file("v 0 0 0\nl 1 x\n", ".obj"))
    # load_obj keeps ignoring l and p records.
    @test load_obj(_a3b_file("v 0 0 0\nv 1 0 0\nv 0 1 0\nf 1 2 3\nl 1 9\n", ".obj")).n_faces == 1
end

@testset "STL colours and ASCII numbers match STLLoader" begin
    # Binary STL with a Materialise COLOR= header: facet 1 has its own 5-bit
    # colour (bit 15 clear), facet 2 uses the header default. three.js r186
    # STLLoader.parse output (Float32 colours, STLLoader.js:150-215).
    io = IOBuffer()
    head = zeros(UInt8, 80)
    head[1:8] = Vector{UInt8}("xxCOLOR=")
    head[9:12] = [200, 100, 50, 128]
    write(io, head, htol(UInt32(2)))
    for (k, attr) in enumerate((UInt16(31 | (10 << 5) | (3 << 10)), UInt16(0x8000)))
        write(io, htol.(Float32[0, 0, 1])..., htol.(Float32[0, 0, k, 1, 0, k, 0, 1, k])...,
              htol(attr))
    end
    geo = load_stl(_a3b_file(take!(io), ".stl"))
    @test isapprox(get_attribute(geo, :color).data,
                   vcat(repeat([1, 0.0849214568734169, 0.0095294788479805], 3),
                        repeat([0.577580451965332, 0.12743768095970154, 0.03189603239297867], 3));
                   atol=1e-7)
    @test geo.positions == [0.0, 0, 1, 1, 0, 1, 0, 1, 1, 0, 0, 2, 1, 0, 2, 0, 1, 2]
    # Number forms STLLoader's patternFloat accepts.
    ascii = load_stl(_a3b_file("solid t\n facet normal 0 0 +1.\n  outer loop\n" *
                               "   vertex .5 0 0 7\n   vertex 1.e0 0 0\n   vertex 0 1E0 -0\n" *
                               "  endloop\n endfacet\nendsolid t\n", ".stl"))
    @test ascii.positions == [0.5, 0, 0, 1, 0, 0, 0, 1, 0]
    @test ascii.normals == repeat([0.0, 0, 1], 3)
end

# The scene the save_gltf tests write: a vertex-coloured, morphing quad under
# a group, a translucent line, an unlit box and a hidden mesh.
function _a3b_export_scene()
    scene = Scene()
    scene.name = "world"
    geo = BufferGeometry([0.0, 0, 0, 1, 0, 0, 0, 1, 0, 1, 1, 0],
                         [0.0, 0, 1, 0, 0, 1, 0, 0, 2, 0, 0, 1],
                         [0.0, 0, 1, 0, 0, 1, 1, 1], [1, 2, 3, 2, 4, 3], 4, 2)
    set_attribute!(geo, :color, [1.0, 0, 0, 0, 1, 0, 0, 0, 1, 1, 1, 1], 3)
    set_attribute!(geo, :morphPosition0, [0.0, 0, 1, 0, 0, 1, 0, 0, 1, 0, 0, 1], 3)
    mat = MeshStandardMaterial(color=Color3(0.5, 0.25, 1.0), metalness=0.3, roughness=0.7,
                               emissive=Color3(0.1, 0, 0), emissive_intensity=2.0,
                               vertex_colors=true, side=:double)
    quad = Mesh(geo, mat; name="quad", morph_target_influences=[0.25],
                morph_target_names=["lift"])
    quad.position = Vec3(1.0, 2.0, 3.0)
    quad.rotation = Euler(0.1, 0.2, 0.3, :XYZ)
    quad.scale = Vec3(2.0, 2.0, 2.0)
    holder = Group(name="holder")
    add!(holder, quad)
    add!(scene, holder)
    line = LineSegments(BufferGeometry([0.0, 0, 0, 0, 0, 1], Float64[], Float64[], Int[], 2, 0),
                        LineBasicMaterial(color=Color3(0.0, 1, 0), opacity=0.5); name="seg")
    add!(holder, line)
    add!(scene, Mesh(BoxGeometry(), MeshBasicMaterial(color=Color3(0.2, 0.3, 0.4),
                                                     transparent=true, opacity=0.5); name="box"))
    hidden = Mesh(BoxGeometry(), MeshBasicMaterial(); name="hidden")
    hidden.visible = false
    add!(scene, hidden)
    clip = AnimationClip("move", Diff3D.AbstractKeyframeTrack[
        KeyframeTrack(holder, :position, [0.0, 1.0], [Vec3(0.0, 0, 0), Vec3(1.0, 0, 0)];
                      interpolation=:linear),
        QuaternionKeyframeTrack(quad, :rotation, [0.0, 2.0],
                                [Quaternion(0.0, 0, 0, 1),
                                 Quaternion(0.0, 0.7071067811865476, 0, 0.7071067811865476)]),
        MorphWeightsKeyframeTrack(quad, :morph_target_influences, [0.0, 0.5], [[0.0], [1.0]];
                                  interpolation=:step)])
    return scene, clip
end

@testset "save_gltf writes glTF that load_gltf and GLTFLoader read back" begin
    scene, clip = _a3b_export_scene()
    dir = mktempdir()
    for (file, load) in (("s.gltf", load_gltf_asset), ("s.glb", load_glb_asset))
        path = joinpath(dir, file)
        @test Diff3D.save_gltf(path, scene; animations=[clip]) == path
        asset = load(path)
        objs = _a3b_objects(asset.scene)
        # Each mesh node loads as a Group holding its primitive; the hidden
        # mesh is left out (GLTFExporter's default onlyVisible).
        @test [o.name for o in objs if o isa Group] == ["holder", "quad", "seg", "box"]
        quad_node = only(o for o in objs if o isa Group && o.name == "quad")
        m = only(quad_node.children)
        @test m.geometry.positions == [0.0, 0, 0, 1, 0, 0, 0, 1, 0, 1, 1, 0]
        @test m.geometry.normals == repeat([0.0, 0, 1], 4)  # normalised on export
        @test m.geometry.uvs == [0.0, 0, 1, 0, 0, 1, 1, 1]
        @test m.geometry.indices == [1, 2, 3, 2, 4, 3]
        @test get_attribute(m.geometry, :color).data == [1.0, 0, 0, 0, 1, 0, 0, 0, 1, 1, 1, 1]
        @test get_attribute(m.geometry, :morphPosition0).data == repeat([0.0, 0, 1], 4)
        @test m.morph_target_influences == [0.25] && m.morph_target_names == ["lift"]
        @test m.material isa MeshStandardMaterial
        @test m.material.color == Color3(0.5, 0.25, 1.0)
        @test (m.material.metalness, m.material.roughness) == (0.3, 0.7)
        @test m.material.emissive == Color3(0.1, 0.0, 0.0) && m.material.emissive_intensity == 2.0
        @test m.material.vertex_colors && m.material.side === :double
        @test quad_node.position == Vec3(1.0, 2.0, 3.0) && quad_node.scale == Vec3(2.0, 2.0, 2.0)
        r = quad_node.rotation
        @test isapprox([r.x, r.y, r.z], [0.1, 0.2, 0.3]; atol=1e-14)
        line = only(o for o in objs if o isa LineSegments)
        @test line.geometry.positions == [0.0, 0, 0, 0, 0, 1]
        @test line.material.color == Color3(0.0, 1.0, 0.0) && line.material.opacity == 0.5
        box = only(only(o for o in objs if o isa Group && o.name == "box").children)
        @test box.material isa MeshBasicMaterial && box.material.transparent &&
              box.material.opacity == 0.5
        anim = only(asset.animations)
        @test anim.name == "move" && anim.duration == 2.0
        @test [typeof(t) for t in anim.tracks] ==
              [KeyframeTrack, QuaternionKeyframeTrack, MorphWeightsKeyframeTrack]
        @test anim.tracks[1].target.name == "holder" && anim.tracks[1].values[2] == Vec3(1.0, 0, 0)
        @test anim.tracks[2].target === quad_node
        @test anim.tracks[3].target === m && anim.tracks[3].interpolation === :step
    end
    # three.js r186 GLTFLoader.parse of both files (oracle): node "quad" with
    # quaternion [0.06407134770607117, 0.09115754934299072, 0.1534393020242226,
    # 0.981856172866081] (= Quaternion.setFromEuler(0.1, 0.2, 0.3, 'XYZ')),
    # MeshStandardMaterial metalness 0.3, roughness 0.7, emissiveIntensity 2,
    # side DoubleSide, vertexColors true, morphTargetInfluences [0.25];
    # LineSegments LineBasicMaterial opacity 0.5 transparent; box
    # MeshBasicMaterial (KHR_materials_unlit) opacity 0.5; tracks
    # holder.position (linear), quad.quaternion (linear),
    # quad.morphTargetInfluences (discrete).
    text = read(joinpath(dir, "s.gltf"), String)
    rotation = match(r"\"rotation\":\[([^\]]*)\]", text)
    @test isapprox(parse.(Float64, split(rotation[1], ',')),
                   [0.06407134770607115, 0.09115754934299071, 0.15343930202422257,
                    0.9818561728660807]; atol=1e-15)
    @test occursin("\"KHR_materials_emissive_strength\":{\"emissiveStrength\":2.0}", text)
    @test occursin("\"KHR_materials_unlit\":{}", text)
    # GLTFExporter.js:2972-2973: unlit materials carry roughness 0.9.
    @test occursin("\"roughnessFactor\":0.9", text)
    bytes = read(joinpath(dir, "s.glb"))
    @test bytes[1:4] == b"glTF" && reinterpret(UInt32, bytes[9:12])[1] == length(bytes)
    @test length(bytes) % 4 == 0

    # Rotation orders other than XYZ, cubic splines and 32-bit indices.
    n = 65538
    big = BufferGeometry(repeat([0.0, 0, 0, 1, 0, 0, 0, 1, 0], n ÷ 3), Float64[], Float64[],
                         collect(1:n), n, n ÷ 3)
    obj = Mesh(big, MeshPhongMaterial(color=Color3(0.0, 0.5, 0.0)); name="big")
    obj.rotation = Euler(0.1, 0.2, 0.3, :ZYX)
    spline = AnimationClip("spline", Diff3D.AbstractKeyframeTrack[
        CubicSplineKeyframeTrack(obj, :position, [0.0, 1.0], [Vec3(0.0, 0, 0), Vec3(1.0, 2, 3)],
                                 [Vec3(0.0, 0, 0), Vec3(1.0, 0, 0)],
                                 [Vec3(0.0, 1, 0), Vec3(0.0, 0, 0)])])
    path = Diff3D.save_gltf(joinpath(dir, "big.glb"), obj; animations=[spline])
    asset = load_glb_asset(path)
    node = only(o for o in _a3b_objects(asset.scene) if o isa Group && o.name == "big")
    loaded = only(node.children)
    @test loaded.geometry.indices == 1:n
    # GLTFExporter.js:1680-1684: Phong exports as metallic 0, roughness 1.
    @test loaded.material isa MeshStandardMaterial
    @test (loaded.material.metalness, loaded.material.roughness) == (0.0, 1.0)
    @test loaded.material.color == Color3(0.0, 0.5, 0.0)
    # three.js Quaternion.setFromEuler(0.1, 0.2, 0.3, 'ZYX') (oracle).
    q = quat_from_euler(0.1, 0.2, 0.3; order=:ZYX)
    @test isapprox([q.x, q.y, q.z, q.w],
                   [0.03427079855048209, 0.10602051106179562, 0.1435721750273919,
                    0.9833474432563557]; atol=1e-15)
    rq = node.rotation
    q2 = quat_from_euler(rq.x, rq.y, rq.z; order=rq.order)
    @test isapprox(abs(q.x * q2.x + q.y * q2.y + q.z * q2.z + q.w * q2.w), 1.0; atol=1e-12)
    track = only(only(asset.animations).tracks)
    @test track isa CubicSplineKeyframeTrack && track.values == [Vec3(0.0, 0, 0), Vec3(1.0, 2, 3)]
    @test track.in_tangents[2] == Vec3(1.0, 0, 0) && track.out_tangents[1] == Vec3(0.0, 1, 0)
end

@testset "save_gltf reports what it cannot export" begin
    dir = mktempdir()
    out = joinpath(dir, "x.gltf")
    tri() = BufferGeometry([0.0, 0, 0, 1, 0, 0, 0, 1, 0], Float64[], Float64[], [1, 2, 3], 3, 1)
    # Lights, cameras, textures, physical materials and custom attributes are
    # exported since 2.1 (test/audit3c_loader_gaps.jl); these have no glTF form.
    scene = Scene()
    add!(scene, HemisphereLight())
    @test_throws "save_gltf: HemisphereLight objects cannot be exported" Diff3D.save_gltf(out, scene)
    tex = Texture(ones(2, 2, 3))
    @test_throws "save_gltf: MeshStandardMaterial.alpha_map is set; glTF has no slot for it" Diff3D.save_gltf(
        out, Mesh(tri(), MeshStandardMaterial(alpha_map=tex)))
    @test_throws "save_gltf: MeshToonMaterial cannot be exported" Diff3D.save_gltf(
        out, Mesh(tri(), MeshToonMaterial()))
    @test_throws "save_gltf: back-side materials cannot be exported" Diff3D.save_gltf(
        out, Mesh(tri(), MeshStandardMaterial(side=:back)))
    @test_throws "save_gltf: wireframe materials cannot be exported" Diff3D.save_gltf(
        out, Mesh(tri(), MeshBasicMaterial(wireframe=true)))
    g = tri()
    set_attribute!(g, :texcoord_2, [1.0, 2.0, 3.0, 4.0, 5.0, 6.0], 2)
    @test_throws "save_gltf: geometry attribute :texcoord_2 would be written as the glTF semantic TEXCOORD_2" Diff3D.save_gltf(
        out, Mesh(g, MeshStandardMaterial()))
    g = tri()
    g.positions[2] = NaN
    @test_throws "save_gltf: POSITION value NaN is not a finite 32-bit float" Diff3D.save_gltf(
        out, Mesh(g, MeshStandardMaterial()))
    g = tri()
    g.positions[2] = 1e39
    @test_throws "is not a finite 32-bit float" Diff3D.save_gltf(out, Mesh(g, MeshStandardMaterial()))
    g = tri()
    g.normals = [0.0, 0, 1, 0, 0, 0, 0, 0, 1]
    @test_throws "save_gltf: geometry normal 2 is zero or not finite" Diff3D.save_gltf(
        out, Mesh(g, MeshStandardMaterial()))
    g = tri()
    g.indices = [1, 2, 4]
    @test_throws "save_gltf: geometry index 4 is out of bounds for 3 vertices" Diff3D.save_gltf(
        out, Mesh(g, MeshStandardMaterial()))
    m = Mesh(tri(), MeshStandardMaterial(); morph_target_influences=[0.5])
    @test_throws "save_gltf: 1 morph influences for 0 morph targets" Diff3D.save_gltf(out, m)
    m = Mesh(tri(), MeshStandardMaterial())
    m.flat_shading = true
    @test_throws "save_gltf: flat_shading=true cannot be exported" Diff3D.save_gltf(out, m)
    m = Mesh(tri(), MeshStandardMaterial(); name="m")
    other = Group()
    @test_throws "save_gltf: animation \"a\" has no tracks" Diff3D.save_gltf(
        out, m; animations=[AnimationClip("a", 1.0, Diff3D.AbstractKeyframeTrack[])])
    @test_throws "save_gltf: animation \"b\" targets an object that is not exported" Diff3D.save_gltf(
        out, m; animations=[AnimationClip("b", Diff3D.AbstractKeyframeTrack[
            KeyframeTrack(other, :position, [0.0, 1.0], [Vec3(), Vec3(1.0, 0, 0)])])])
    @test_throws "save_gltf: smooth (:cubic) KeyframeTracks cannot be exported" Diff3D.save_gltf(
        out, m; animations=[AnimationClip("c", Diff3D.AbstractKeyframeTrack[
            KeyframeTrack(m, :position, [0.0, 1.0], [Vec3(), Vec3(1.0, 0, 0)];
                          interpolation=:cubic)])])
    @test_throws "save_gltf: a morph weights track targets an object without morph targets" Diff3D.save_gltf(
        out, m; animations=[AnimationClip("d", Diff3D.AbstractKeyframeTrack[
            MorphWeightsKeyframeTrack(m, :morph_target_influences, [0.0, 1.0], [[0.0], [1.0]])])])
    # Nothing is written when export fails.
    @test !isfile(out)
    # An empty scene is a valid document without buffers.
    Diff3D.save_gltf(out, Scene())
    @test isempty(load_gltf(out).children)
    @test !occursin("buffers", read(out, String))
    # Names are JSON-escaped.
    q = Mesh(tri(), MeshStandardMaterial(); name="a\"b\\c\nd\u01")
    Diff3D.save_gltf(out, q)
    @test only(o for o in _a3b_objects(load_gltf(out)) if o isa Group).name == "a\"b\\c\nd\u01"
end

@testset "glTF extras require finite numbers and acyclic containers" begin
    mktempdir() do dir
        node = Group(; name="metadata")
        data = object_user_data(node)
        shared = Any[big"1.5", floatmax(Float64), nextfloat(0.0)]
        data["shared"] = Any[shared, shared]
        vector_cycle = Any[]
        push!(vector_cycle, vector_cycle)
        dict_cycle = Dict{String,Any}()
        dict_cycle["back"] = Any[dict_cycle]

        for (ext, load) in (("gltf", load_gltf), ("glb", load_glb))
            path = joinpath(dir, "metadata.$ext")
            @test save_gltf(path, node) == path
            original = read(path)
            loaded = only(load(path).children)
            @test object_user_data(loaded)["shared"] == [Float64.(shared), Float64.(shared)]

            for invalid in (big"1e1000", big(10)^1000, Inf, NaN)
                data["invalid"] = invalid
                @test_throws "numbers must be finite Float64 values" save_gltf(path, node)
                @test read(path) == original
            end
            for invalid in (data, vector_cycle, dict_cycle)
                data["invalid"] = invalid
                @test_throws "circular reference" save_gltf(path, node)
                @test read(path) == original
            end
            delete!(data, "invalid")
        end
    end
end

@testset "glTF export round-trips complete draw entries and finite normal directions" begin
    mktempdir() do dir
        positions = [0.0, 0, 0, 1, 0, 0, 0, 1, 0]
        line_geo(p, indices=Int[]) = BufferGeometry(p, Float64[], Float64[], indices,
                                                    length(p) ÷ 3, length(indices) ÷ 3)
        unindexed = line_geo(positions)
        indexed = line_geo(positions, [3, 1, 2])
        ranged = line_geo(positions, [2, 1, 3])
        set_draw_range!(ranged, 2, 2)
        even = line_geo(positions[1:6])
        singleton = line_geo(positions[1:3])
        invalid = line_geo(positions, [1, 2, 4])
        line_material = LineBasicMaterial()
        mesh_material = MeshBasicMaterial()
        for (file, load) in (("draw.gltf", load_gltf), ("draw.glb", load_glb))
            path = joinpath(dir, file)
            for (geometry, expected) in ((unindexed, positions[1:6]),
                                         (indexed, positions[[7, 8, 9, 1, 2, 3]]),
                                         (ranged, positions[[1, 2, 3, 7, 8, 9]]),
                                         (even, positions[1:6]))
                save_gltf(path, LineSegments(geometry, line_material))
                obj = only(o for o in _a3b_objects(load(path)) if o isa LineSegments)
                @test obj.geometry.positions == expected
            end
            saved = read(path)
            for kind in (LineSegments, LineLoop, LineObject)
                @test_throws ArgumentError save_gltf(path, kind(singleton, line_material))
                @test read(path) == saved
            end
            @test_throws ArgumentError save_gltf(path, LineSegments(invalid, line_material))
            @test read(path) == saved

            normals = [3e200, 4e200, 0.0, -1e-200, 2e-200, -2e-200,
                       floatmax(Float64), floatmax(Float64), 0.0]
            geo = BufferGeometry(positions, copy(normals), Float64[], [1, 2, 3], 3, 1)
            save_gltf(path, Mesh(geo, mesh_material))
            obj = only(o for o in _a3b_objects(load(path)) if o isa Mesh)
            unit = [0.6, 0.8, 0, -1/3, 2/3, -2/3, inv(sqrt(2.0)), inv(sqrt(2.0)), 0]
            @test obj.geometry.normals ≈ unit atol=eps(Float32)
            @test geo.normals == normals
        end
    end
end

@testset "glTF material export validates factors and preserves HDR emission" begin
    mktempdir() do dir
        geo = PlaneGeometry()
        hdr = MeshStandardMaterial(emissive=Color3(2.0, 0.25, 0.5),
                                   emissive_intensity=1.5,
                                   emissive_map=Texture(fill(1.0, 1, 1, 3)))
        dimmed = MeshStandardMaterial(emissive=Color3(4.0, 2.0, 1.0),
                                      emissive_intensity=0.125)
        pbr = MeshPhysicalMaterial(sheen=0.5, sheen_color=Color3(1.5, 0.5, 0.0),
                                   specular_color=Color3(1.5, 0.5, 0.0))
        ldr = MeshStandardMaterial(color=Color3(0.0, 0.5, 1.0),
                                  emissive=Color3(0.25, 0.5, 1.0),
                                  emissive_intensity=0.5)
        strength_name = "KHR_materials_emissive_strength"
        for (file, load) in (("material.gltf", load_gltf), ("material.glb", load_glb))
            path = joinpath(dir, file)
            material_json() = only((endswith(path, ".glb") ?
                                    Diff3D._parse_glb(path)[1] :
                                    Diff3D._json_parse(read(path)))["materials"])

            save_gltf(path, Mesh(geo, hdr))
            def = material_json()
            @test def["emissiveFactor"] == [1.0, 0.125, 0.25]
            @test def["extensions"][strength_name]["emissiveStrength"] == 3.0
            @test haskey(def, "emissiveTexture")
            loaded = only(_a3b_meshes(load(path))).material
            @test loaded.emissive * loaded.emissive_intensity == hdr.emissive * hdr.emissive_intensity
            @test loaded.emissive_map.data == hdr.emissive_map.data

            save_gltf(path, Mesh(geo, dimmed))
            def = material_json()
            @test def["emissiveFactor"] == [0.5, 0.25, 0.125]
            @test !haskey(def, "extensions")

            save_gltf(path, Mesh(geo, pbr))
            loaded = only(_a3b_meshes(load(path))).material
            @test loaded.sheen_color * loaded.sheen == pbr.sheen_color * pbr.sheen
            @test loaded.specular_color == pbr.specular_color

            save_gltf(path, Mesh(geo, ldr))
            def = material_json()
            @test def["pbrMetallicRoughness"]["baseColorFactor"] == [0.0, 0.5, 1.0, 1.0]
            @test def["emissiveFactor"] == [0.25, 0.5, 1.0]
            @test def["extensions"][strength_name]["emissiveStrength"] == 0.5
            original = read(path)

            for (invalid, diagnostic) in (
                (MeshBasicMaterial(color=Color3(1.5, 0.25, 0.5)), "baseColorFactor"),
                (MeshStandardMaterial(color=Color3(1.0, -0.25, 0.5)), "baseColorFactor"),
                (MeshStandardMaterial(emissive=Color3(0.25, -0.5, 0.0)), "emissiveFactor"),
                (MeshStandardMaterial(emissive_intensity=-0.5), "emissive_intensity"),
                (MeshStandardMaterial(emissive=Color3(2.0, 1.0, 0.0),
                                      emissive_intensity=floatmax(Float64)), "emissiveStrength"),
                (MeshStandardMaterial(emissive=Color3(2.0, nextfloat(0.0), 0.0)), "emissiveFactor"),
                (MeshPhysicalMaterial(specular_color=Color3(0.25, 0.5, -1.0)), "specularColorFactor"),
                (MeshPhysicalMaterial(sheen=0.75, sheen_color=Color3(2.0, 0.0, 0.0)), "sheenColorFactor"))
                @test_throws diagnostic save_gltf(path, Mesh(geo, invalid))
                @test read(path) == original
            end
        end
    end
end

@testset "glTF export checks morph semantics against the primitive" begin
    mktempdir() do dir
        for (ext, load) in (("gltf", load_gltf), ("glb", load_glb))
            path = joinpath(dir, "morph.$ext")
            geo = PlaneGeometry()
            mesh = Mesh(geo, MeshStandardMaterial())
            n = geo.n_vertices
            set_attribute!(geo, :morphPosition0, fill(0.125, 3n), 3)
            set_attribute!(geo, :morphNormal0, zeros(3n), 3)
            set_attribute!(geo, :morphTangent0, zeros(3n), 3)
            set_attribute!(geo, :tangent, repeat([1.0, 0, 0, 1], n), 4)
            save_gltf(path, mesh)
            saved = read(path)
            result = only(_a3b_meshes(load(path))).geometry
            for name in (:morphPosition0, :morphNormal0, :morphTangent0)
                @test get_attribute(result, name).data == get_attribute(geo, name).data
                alias = Symbol(name, "0")
                set_attribute!(geo, alias, fill(0.75, 3n), 3)
                @test_throws "duplicate morph target 0" save_gltf(path, mesh)
                delete_attribute!(geo, alias)
                @test read(path) == saved
            end
            for name in (:normal, :tangent)
                invalid = deepcopy(geo)
                delete_attribute!(invalid, name)
                @test_throws "requires a base" save_gltf(path, Mesh(invalid, mesh.material))
                @test read(path) == saved
            end
        end
    end
end

function _a3b_geometry_allocations(writer, geo)
    empty!(writer.bin)
    empty!(writer.accessors)
    empty!(writer.buffer_views)
    return @allocated Diff3D._gltfx_geometry!(writer, geo, 4, false, false)
end

@testset "glTF mesh accessors write aligned data without full-size staging arrays" begin
    w = Diff3D._GLTFExportWriter(true)
    push!(w.bin, 0xab)
    for (n, T, component) in ((65535, UInt16, 5123), (65536, UInt32, 5125))
        indices = [0, n, 1, 2, 0]
        idx = Diff3D._gltfx_index_accessor!(w, view(indices, 2:4), n)
        acc = w.accessors[idx + 1]
        @test acc["componentType"] == component
        @test acc["count"] == 3
        v = w.buffer_views[acc["bufferView"] + 1]
        @test v["target"] == 34963
        @test v["byteOffset"] % 4 == 0
        @test v["byteLength"] == 3sizeof(T)
        @test w.bin[v["byteOffset"]+1:end] == reinterpret(UInt8, htol.(T[n - 1, 0, 1]))
        @test_throws ArgumentError Diff3D._gltfx_index_accessor!(w, [1, 2, n + 1], n)
    end
    @test w.bin[1:4] == [0xab, 0x00, 0x00, 0x00]
    if Base.JLOptions().opt_level > 0
        geo = SphereGeometry(width_segments=128, height_segments=64)
        _a3b_geometry_allocations(w, geo)
        # The output buffer is warm. Either a normal or an index copy alone
        # would allocate over 90 KiB for this geometry.
        @test _a3b_geometry_allocations(w, geo) < 64 * 1024
    end
end

@testset "glTF joint indices use checked zero-based codes" begin
    mktempdir() do dir
        geo = PlaneGeometry()
        mesh = Mesh(geo, MeshStandardMaterial())
        weights = repeat([0.5, 0.25, 0.125, 0.125], geo.n_vertices)
        set_attribute!(geo, :skinWeight, weights, 4)
        path = joinpath(dir, "joints.glb")
        @test_throws "both :skinIndex and :skinWeight" save_glb(path, mesh)
        for (maxjoint, component) in ((255, 5121), (256, 5123), (65535, 5123))
            indices = repeat([0, maxjoint, 1, 2], geo.n_vertices)
            set_attribute!(geo, :skinIndex, indices, 4)
            save_glb(path, mesh)
            doc, _, _ = Diff3D._parse_glb(path)
            attrs = only(only(doc["meshes"])["primitives"])["attributes"]
            @test doc["accessors"][Int(attrs["JOINTS_0"]) + 1]["componentType"] == component
            result = only(_a3b_meshes(load_glb(path))).geometry
            @test get_attribute(result, :skinIndex).data == indices
            @test get_attribute(result, :skinWeight).data == weights
            w = Diff3D._GLTFExportWriter()
            Diff3D._gltfx_joint_accessor!(w, indices .+ 1, 1)
            @test only(w.accessors)["componentType"] == component
            @test Int.(ltoh.(reinterpret(component == 5121 ? UInt8 : UInt16, w.bin))) == indices
        end
        saved = read(path)
        for bad in (-1, 65536, 1e100, typemax(UInt64), 0.5, NaN, Inf, true)
            set_attribute!(geo, :skinIndex, fill(bad, 4geo.n_vertices), 4)
            @test_throws ArgumentError save_glb(path, mesh)
            @test read(path) == saved
        end
        set_attribute!(geo, :skinIndex, zeros(4geo.n_vertices), 4)
        delete_attribute!(geo, :skinWeight)
        @test_throws "both :skinIndex and :skinWeight" save_glb(path, mesh)
        @test read(path) == saved
    end
end

@testset "glTF vertex colours respect the unit range when exported" begin
    mktempdir() do dir
        path = joinpath(dir, "colour.glb")
        geo = PlaneGeometry()
        mesh = Mesh(geo, MeshStandardMaterial(vertex_colors=true))
        for ncomp in (3, 4)
            data = repeat([0.0, 1.0, 0.5, 0.25][1:ncomp], geo.n_vertices)
            set_attribute!(geo, :color, data, ncomp)
            save_glb(path, mesh)
            loaded = only(_a3b_meshes(load_glb(path)))
            @test get_attribute(loaded.geometry, :color).data == data
            saved = read(path)
            for bad in (-0.01, nextfloat(1.0), NaN, Inf)
                data[end] = bad
                @test_throws "COLOR_0" save_glb(path, mesh)
                @test read(path) == saved
            end
            save_glb(path, Mesh(geo, MeshStandardMaterial()))
            @test !has_attribute(only(_a3b_meshes(load_glb(path))).geometry, :color)
        end
    end
end

@testset "glTF tangent directions are unit vectors with a handedness sign" begin
    mktempdir() do dir
        geo = PlaneGeometry()
        mesh = Mesh(geo, MeshStandardMaterial())
        source = [3e200, 4e200, 0, 1, -3e-200, 4e-200, 0, -1,
                  floatmax(Float64), 0, 0, 1, 0, nextfloat(0.0), 0, -1]
        unit = [0.6, 0.8, 0, 1, -0.6, 0.8, 0, -1, 1, 0, 0, 1, 0, 1, 0, -1]
        for (ext, load) in (("gltf", load_gltf), ("glb", load_glb))
            path = joinpath(dir, "frames.$ext")
            set_attribute!(geo, :tangent, copy(source), 4)
            save_gltf(path, mesh)
            @test get_attribute(geo, :tangent).data == source
            saved = read(path)
            result = only(_a3b_meshes(load(path))).geometry
            @test get_attribute(result, :tangent).data ≈ unit atol=eps(Float32)
            for bad in ([0.0, 0, 0, 1], [0.0, NaN, 1, -1], [Inf, 0, 0, 1],
                        [1.0, 0, 0, 0], [1.0, 0, 0, 2], [1.0, 0, 0, NaN],
                        Any[true, 0, 0, 1], Any[1, 0, 0, true], Any[1, "0", 0, 1])
                set_attribute!(geo, :tangent, repeat(bad, geo.n_vertices), 4)
                @test_throws "geometry tangent" save_gltf(path, mesh)
                @test read(path) == saved
            end
        end
    end
end

@testset "glTF combines active weights for repeated joint references" begin
    mktempdir() do dir
        geo = PlaneGeometry()
        bones = [Bone(), Bone()]
        joints = [(1, 1, 1, 1), (1, 2, 1, 2), (1, 1, 2, 1), (1, 1, 1, 1)]
        weights = [(0.125, 0.25, 0.125, 0.5), (0.125, 0.25, 0.125, 0.5),
                   (0.0, 0.5, 0.25, 0.25), (0.0, 0.0, 0.0, 1.0)]
        obj = SkinnedMesh(geo, MeshStandardMaterial(), Skeleton(bones), copy(joints), copy(weights))
        foreach(bone -> add!(obj, bone), bones)
        for (ext, load) in (("gltf", load_gltf), ("glb", load_glb))
            path = joinpath(dir, "skin.$ext")
            save_gltf(path, obj)
            result = only(o for o in _a3b_objects(load(path)) if o isa SkinnedMesh)
            @test result.skin_indices == joints
            @test result.skin_weights == [(1.0, 0.0, 0.0, 0.0), (0.25, 0.75, 0.0, 0.0),
                                          (0.0, 0.75, 0.25, 0.0), (0.0, 0.0, 0.0, 1.0)]
            @test obj.skin_indices == joints
            @test obj.skin_weights == weights
        end
    end
end

@testset "glTF primitives supply continuous UV sets for their material" begin
    mktempdir() do dir
        tex = Texture(reshape([0.5, 0.25, 1.0], 1, 1, 3); colorspace=:srgb, tex_coord=1)
        mapped = MeshStandardMaterial(map=tex)
        plain = MeshStandardMaterial()
        for (ext, load) in (("gltf", load_gltf), ("glb", load_glb))
            path = joinpath(dir, "coords.$ext")
            geo = PlaneGeometry()
            uv = copy(geo.uvs)
            scene = Scene()
            for mat in (mapped, plain, mapped)
                add!(scene, Mesh(geo, mat))
            end
            save_gltf(path, scene)
            doc = ext == "gltf" ? Diff3D._json_parse(read(path, String)) : first(Diff3D._parse_glb(path))
            attrs = [only(m["primitives"])["attributes"] for m in doc["meshes"]]
            @test attrs[1]["TEXCOORD_1"] == attrs[1]["TEXCOORD_0"] == attrs[2]["TEXCOORD_0"]
            @test attrs[3] == attrs[1]
            @test !haskey(attrs[2], "TEXCOORD_1")
            @test !has_attribute(geo, :uv2)
            @test get_attribute(first(_a3b_meshes(load(path))).geometry, :uv2).data == uv

            set_attribute!(geo, :uv2, uv, 2)
            delete_attribute!(geo, :uv)
            save_gltf(path, Mesh(geo, mapped))
            result = only(_a3b_meshes(load(path))).geometry
            @test isempty(geo.uvs)
            @test result.uvs == zeros(length(uv))
            @test get_attribute(result, :uv2).data == uv
            saved = read(path)
            delete_attribute!(geo, :uv2)
            @test_throws "requires geometry with :uv or :uv2" save_gltf(path, Mesh(geo, mapped))
            @test read(path) == saved
            set_attribute!(geo, :uv999999999, uv, 2)
            @test_throws "supply consecutive sets" save_gltf(path, Mesh(geo, plain))
            @test read(path) == saved
        end
    end
end
