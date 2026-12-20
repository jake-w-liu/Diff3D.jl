using Test, Diff3D
using Base64: base64encode

# Regression tests for the loader issues found by the real-file audit
# (three.js r186 examples/jsm/loaders as the oracle). Every fixture is built
# here; none is a downloaded file.

# ------------------------------------------------------------------------
# Fixture builders
# ------------------------------------------------------------------------

_ldf_le16(x) = UInt8[x & 0xff, (x >> 8) & 0xff]
_ldf_le32(x) = UInt8[x & 0xff, (x >> 8) & 0xff, (x >> 16) & 0xff, (x >> 24) & 0xff]

# A zip archive of stored entries (APPNOTE 4.3).
function _ldf_zip(entries)
    out = UInt8[]
    central = UInt8[]
    for (name, contents) in entries
        data = Vector{UInt8}(contents)
        offset = length(out)
        fn = Vector{UInt8}(name)
        common = vcat(_ldf_le16(20), _ldf_le16(0x0800), _ldf_le16(0), _ldf_le16(0), _ldf_le16(0),
                      _ldf_le32(Diff3D._crc32(data)), _ldf_le32(length(data)), _ldf_le32(length(data)),
                      _ldf_le16(length(fn)), _ldf_le16(0))
        append!(out, _ldf_le32(0x04034b50), common, fn, data)
        append!(central, _ldf_le32(0x02014b50), _ldf_le16(20), common, _ldf_le16(0), _ldf_le16(0),
                _ldf_le16(0), _ldf_le32(0), _ldf_le32(offset), fn)
    end
    cd = length(out)
    append!(out, central)
    append!(out, _ldf_le32(0x06054b50), _ldf_le16(0), _ldf_le16(0), _ldf_le16(length(entries)),
            _ldf_le16(length(entries)), _ldf_le32(length(central)), _ldf_le32(cd), _ldf_le16(0))
    return out
end

# A 2x2 PNG of one colour.
_ldf_png(rgb) = Diff3D._png_encode_bytes(repeat(reshape(collect(Float64, rgb), 1, 1, 3), 2, 2, 1))

# ---- FBX (ASCII): a triangle whose Phong material has a diffuse and a
# normal map, each from an external image ----
const _LDF_FBX = """
; FBX 7.4.0 project file
FBXHeaderExtension:  {
\tFBXHeaderVersion: 1003
\tFBXVersion: 7400
}
Objects:  {
\tGeometry: 10, "Geometry::G", "Mesh" {
\t\tVertices: *9 {
\t\t\ta: 0,0,0,1,0,0,0,1,0
\t\t}
\t\tPolygonVertexIndex: *3 {
\t\t\ta: 0,1,-3
\t\t}
\t}
\tModel: 20, "Model::Tri", "Mesh" {
\t}
\tMaterial: 30, "Material::M", "" {
\t\tShadingModel: "phong"
\t}
\tTexture: 40, "Texture::T", "" {
\t\tFileName: "c.png"
\t}
\tTexture: 41, "Texture::N", "" {
\t\tFileName: "n.png"
\t}
\tVideo: 50, "Video::V", "Clip" {
\t\tRelativeFilename: "C:\\\\art\\\\c.png"
\t}
\tVideo: 51, "Video::W", "Clip" {
\t\tRelativeFilename: "n.png"
\t}
}
Connections:  {
\tC: "OO",20,0
\tC: "OO",10,20
\tC: "OO",30,20
\tC: "OP",40,30, "DiffuseColor"
\tC: "OP",41,30, "NormalMap"
\tC: "OO",50,40
\tC: "OO",51,41
}
"""

# ---- Collada: a triangle with a Lambert diffuse texture and a Phong
# specular texture ----
const _LDF_DAE = """<?xml version="1.0"?>
<COLLADA xmlns="http://www.collada.org/2005/11/COLLADASchema" version="1.4.1">
<asset><unit meter="1"/><up_axis>Y_UP</up_axis></asset>
<library_images><image id="imgA"><init_from>tex/a.png</init_from></image><image id="imgS"><init_from>s.png</init_from></image></library_images>
<library_effects>
<effect id="fx"><profile_COMMON><technique sid="common"><phong><diffuse><texture texture="imgA" texcoord="UV"/></diffuse><specular><texture texture="imgS" texcoord="UV"/></specular></phong></technique></profile_COMMON></effect>
</library_effects>
<library_materials><material id="m" name="m"><instance_effect url="#fx"/></material></library_materials>
<library_geometries><geometry id="g"><mesh>
<source id="p"><float_array id="pa" count="9">0 0 0 1 0 0 0 1 0</float_array><technique_common><accessor source="#pa" count="3" stride="3"><param name="X" type="float"/><param name="Y" type="float"/><param name="Z" type="float"/></accessor></technique_common></source>
<vertices id="v"><input semantic="POSITION" source="#p"/></vertices>
<triangles material="mat" count="1"><input semantic="VERTEX" source="#v" offset="0"/><p>0 1 2</p></triangles>
</mesh></geometry></library_geometries>
<library_visual_scenes><visual_scene id="vs">
<node id="n" name="tri"><instance_geometry url="#g"><bind_material><technique_common><instance_material symbol="mat" target="#m"/></technique_common></bind_material></instance_geometry></node>
</visual_scene></library_visual_scenes>
<scene><instance_visual_scene url="#vs"/></scene>
</COLLADA>"""

const _LDF_KML = """<?xml version="1.0" encoding="UTF-8"?>
<kml xmlns="http://www.opengis.net/kml/2.2"><Document><Placemark><Model><Link><href>m.dae</href></Link></Model></Placemark></Document></kml>"""

# ---- LWO3: one triangle whose Standard surface takes its colour from the
# image of CLIP 1 ----
_ldf_u16(x) = UInt8[(x >> 8) & 0xff, x & 0xff]
_ldf_u32(x) = UInt8[(x >> 24) & 0xff, (x >> 16) & 0xff, (x >> 8) & 0xff, x & 0xff]
_ldf_cat(parts...) = reduce(vcat, (p isa AbstractString ? Vector{UInt8}(p) : Vector{UInt8}(p) for p in parts); init=UInt8[])
_ldf_f(xs...) = _ldf_cat((_ldf_u32(reinterpret(UInt32, Float32(x))) for x in xs)...)
_ldf_d(xs...) = _ldf_cat((reverse(reinterpret(UInt8, [Float64(x)])) for x in xs)...)
_ldf_s(s) = (b = vcat(Vector{UInt8}(s), 0x00); isodd(length(b)) ? push!(b, 0x00) : b)
_ldf_ck(id, parts...) = (b = _ldf_cat(parts...); _ldf_cat(id, _ldf_u32(length(b)), b))
_ldf_form(type, parts...) = (b = _ldf_cat(type, parts...); _ldf_cat("FORM", _ldf_u32(length(b)), b))
_ldf_valu(type, payload...) = _ldf_form("VALU", zeros(UInt8, 8), _ldf_s(type), payload...)
_ldf_entr(name, value, extra...) = _ldf_form("ENTR", _ldf_ck("NAME", _ldf_s(name)), value, extra...)
function _ldf_lwo3(file)
    imap = _ldf_form("IMAP", zeros(UInt8, 10), _ldf_ck("IMAG", _ldf_u16(1)), _ldf_ck("WRAP", _ldf_u16(1), _ldf_u16(1)))
    node = _ldf_form("NTAG", _ldf_ck("NRNM", _ldf_s("Standard")), _ldf_ck("NNME", _ldf_s("Standard (1)")),
                     _ldf_form("ATTR", _ldf_entr("Color", _ldf_valu("vparam3", zeros(UInt8, 24), _ldf_d(0.2, 0.4, 0.6)), imap)))
    ncon = _ldf_form("NCON", _ldf_ck("INME", _ldf_s("Surface")), _ldf_ck("IINN", _ldf_s("Standard (1)")),
                     _ldf_ck("IINM", _ldf_s("Material")))
    surf = _ldf_form("SURF", zeros(UInt8, 8), _ldf_s("S"), _ldf_s(""), _ldf_form("NODS", _ldf_form("NNDS", node), ncon))
    return _ldf_form("LWO3", _ldf_ck("TAGS", _ldf_s("S")),
        _ldf_form("CLIP", _ldf_u32(0), _ldf_u32(0), _ldf_u32(1), _ldf_form("STIL", zeros(UInt8, 8), _ldf_s(file))),
        _ldf_ck("LAYR", _ldf_u16(0), _ldf_u16(0), _ldf_f(0, 0, 0), _ldf_s("body")),
        _ldf_ck("PNTS", _ldf_f(0, 0, 0, 1, 0, 0, 0, 1, 0)),
        _ldf_ck("POLS", "FACE", _ldf_u16(3), _ldf_u16(0), _ldf_u16(1), _ldf_u16(2)),
        _ldf_ck("PTAG", "SURF", _ldf_u16(0), _ldf_u16(0)),
        surf)
end

# ---- 3DS: a material with a texture map and a bump map (little-endian
# chunks: id, size including the 6-byte header) ----
_ldf_tds(id, parts...) = (b = _ldf_cat(parts...); _ldf_cat(_ldf_le16(id), _ldf_le32(length(b) + 6), b))
_ldf_tds_str(s) = vcat(Vector{UInt8}(s), 0x00)
_ldf_3ds(map, bump) = _ldf_tds(0x4D4D, _ldf_tds(0x3D3D, _ldf_tds(0xAFFF,
    _ldf_tds(0xA000, _ldf_tds_str("Mat")),
    _ldf_tds(0xA200, _ldf_tds(0xA300, _ldf_tds_str(map))),
    _ldf_tds(0xA230, _ldf_tds(0xA300, _ldf_tds_str(bump))))))

# ---- glTF: a triangle whose material has a base colour texture, a
# metallic-roughness texture and an emissive texture (the data URI one
# never reads a file) ----
function _ldf_gltf(images)
    positions = Float32[0, 0, 0, 1, 0, 0, 0, 1, 0]
    bytes = reinterpret(UInt8, positions)
    buffer = "data:application/octet-stream;base64," * base64encode(bytes)
    tex(i) = Dict("index" => i)
    return sprint(Diff3D._gltfx_json, Dict(
        "asset" => Dict("version" => "2.0"),
        "buffers" => [Dict("uri" => buffer, "byteLength" => length(bytes))],
        "bufferViews" => [Dict("buffer" => 0, "byteLength" => length(bytes))],
        "accessors" => [Dict("bufferView" => 0, "componentType" => 5126, "count" => 3, "type" => "VEC3",
                             "min" => [0, 0, 0], "max" => [1, 1, 0])],
        "images" => [Dict("uri" => u) for u in images],
        "textures" => [Dict("source" => i - 1) for i in eachindex(images)],
        "materials" => [Dict("pbrMetallicRoughness" => Dict("baseColorTexture" => tex(0), "metallicRoughnessTexture" => tex(1)),
                             "emissiveTexture" => tex(2), "normalTexture" => tex(0))],
        "meshes" => [Dict("primitives" => [Dict("attributes" => Dict("POSITION" => 0), "material" => 0)])],
        "nodes" => [Dict("mesh" => 0, "name" => "tri")],
        "scenes" => [Dict("nodes" => [0])], "scene" => 0))
end

function _ldf_glb(json::String)
    j = Vector{UInt8}(json)
    while length(j) % 4 != 0
        push!(j, UInt8(' '))
    end
    total = 12 + 8 + length(j)
    return vcat(Vector{UInt8}("glTF"), _ldf_le32(2), _ldf_le32(total), _ldf_le32(length(j)), Vector{UInt8}("JSON"), j)
end

# ---- USD (text layer): a triangle bound to a UsdPreviewSurface whose
# diffuse colour is a UsdUVTexture ----
_ldf_usda(file) = """#usda 1.0
def Mesh "Tri" (prepend apiSchemas = ["MaterialBindingAPI"]) {
    point3f[] points = [(0, 0, 0), (1, 0, 0), (0, 1, 0)]
    int[] faceVertexCounts = [3]
    int[] faceVertexIndices = [0, 1, 2]
    rel material:binding = </Mat>
}
def Material "Mat" {
    token outputs:surface.connect = </Mat/PBR.outputs:surface>
    def Shader "PBR" {
        uniform token info:id = "UsdPreviewSurface"
        color3f inputs:diffuseColor = (0.5, 0.5, 0.5)
        color3f inputs:diffuseColor.connect = </Mat/Tex.outputs:rgb>
        token outputs:surface
    }
    def Shader "Tex" {
        uniform token info:id = "UsdUVTexture"
        asset inputs:file = @$file@
        float3 outputs:rgb
    }
}
"""

_ldf_mesh(root) = (found = Any[]; Diff3D.traverse(root, o -> o isa Diff3D.Mesh && push!(found, o)); only(found))

# ------------------------------------------------------------------------
# 1. Missing external textures
# ------------------------------------------------------------------------

@testset "missing_textures: FBX" begin
    mktempdir() do dir
        bytes = Vector{UInt8}(_LDF_FBX)
        # The default raises, as before.
        @test_throws ArgumentError parse_fbx(bytes; base_path=dir)
        @test_throws "image \"c.png\" was not found" parse_fbx(bytes; base_path=dir, missing_textures=:error)
        @test_throws ArgumentError parse_fbx(bytes; base_path=dir, missing_textures=:warn)
        @test_throws ArgumentError parse_fbx(bytes; base_path=dir, missing_textures="skip")
        report = Diff3D.MissingTexture[Diff3D.MissingTexture(:other, "x", "y")]
        a = parse_fbx(bytes; base_path=dir, missing_textures=:skip, missing_texture_report=report)
        m = _ldf_mesh(a.scene).material
        @test m isa MeshPhongMaterial && m.map === nothing && m.normal_map === nothing
        @test a.missing_textures == [Diff3D.MissingTexture(:map, "c.png", normpath(dir * "/c.png")),
                                     Diff3D.MissingTexture(:normal_map, "n.png", normpath(dir * "/n.png"))]
        @test report[2:end] == a.missing_textures && report[1].slot === :other
        # A texture that is there still loads; only the missing one is left out.
        write(joinpath(dir, "n.png"), _ldf_png((0.5, 0.5, 1.0)))
        write(joinpath(dir, "m.fbx"), bytes)
        for b in (load_fbx(joinpath(dir, "m.fbx"); missing_textures=:skip),
                  FBXLoader(joinpath(dir, "m.fbx"); missing_textures=:skip))
            mb = _ldf_mesh(b.scene).material
            @test mb.map === nothing && mb.normal_map isa Texture
            @test [r.slot for r in b.missing_textures] == [:map]
        end
        @test_throws ArgumentError load_fbx(joinpath(dir, "m.fbx"))
        write(joinpath(dir, "c.png"), _ldf_png((1.0, 0.0, 0.0)))
        c = load_fbx(joinpath(dir, "m.fbx"))
        @test _ldf_mesh(c.scene).material.map isa Texture && isempty(c.missing_textures)
        # The 2.0 constructor still works.
        @test FBXAsset(c.scene, c.animations, c.user_data, c.material_names, c.texture_names,
                       c.geometry_names).missing_textures == Diff3D.MissingTexture[]
    end
end

@testset "missing_textures: Collada and KMZ" begin
    mktempdir() do dir
        file = joinpath(dir, "m.dae")
        write(file, _LDF_DAE)
        @test_throws "image \"tex/a.png\" was not found" load_collada(file)
        @test_throws ArgumentError parse_collada(_LDF_DAE; base_path=dir, missing_textures=:ignore)
        a = load_collada(file; missing_textures=:skip)
        m = _ldf_mesh(a.scene).material
        @test m isa MeshPhongMaterial && m.map === nothing && m.specular_map === nothing
        @test a.missing_textures == [Diff3D.MissingTexture(:map, "tex/a.png", joinpath(dir, "tex/a.png")),
                                     Diff3D.MissingTexture(:specular_map, "s.png", joinpath(dir, "s.png"))]
        write(joinpath(dir, "s.png"), _ldf_png((0.2, 0.2, 0.2)))
        report = Diff3D.MissingTexture[]
        b = ColladaLoader(file; missing_textures=:skip, missing_texture_report=report)
        @test _ldf_mesh(b.scene).material.specular_map isa Texture
        @test report == b.missing_textures == [Diff3D.MissingTexture(:map, "tex/a.png", joinpath(dir, "tex/a.png"))]
        # The 2.0 constructors.
        @test ColladaAsset(b.scene, b.animations).missing_textures == Diff3D.MissingTexture[]
        @test ColladaAsset(b.scene, b.animations, nothing).kinematics === nothing
        # KMZ: an image that is not in the archive.
        kmz = _ldf_zip([("doc.kml", _LDF_KML), ("m.dae", _LDF_DAE), ("s.png", _ldf_png((0.2, 0.2, 0.2)))])
        @test_throws "is not in the archive" parse_kmz(kmz)
        k = parse_kmz(kmz; missing_textures=:skip)
        mk = _ldf_mesh(k.scene).material
        @test mk.map === nothing && mk.specular_map isa Texture
        @test k.missing_textures == [Diff3D.MissingTexture(:map, "tex/a.png", "tex/a.png")]
        write(joinpath(dir, "m.kmz"), kmz)
        @test length(load_kmz(joinpath(dir, "m.kmz"); missing_textures=:skip).missing_textures) == 1
        @test length(KMZLoader(joinpath(dir, "m.kmz"); missing_textures=:skip).missing_textures) == 1
        @test_throws ArgumentError KMZLoader(joinpath(dir, "m.kmz"); missing_textures=nothing)
    end
end

@testset "missing_textures: LWO" begin
    mktempdir() do dir
        bytes = _ldf_lwo3("tex/p.png")
        @test_throws "texture \"tex/p.png\" was not found" parse_lwo(bytes; base_path=dir * "/")
        @test_throws ArgumentError parse_lwo(bytes; base_path=dir * "/", missing_textures=:none)
        a = parse_lwo(bytes; base_path=dir * "/", missing_textures=:skip)
        @test only(a.materials).map === nothing
        @test a.missing_textures == [Diff3D.MissingTexture(:map, "tex/p.png", dir * "/tex/p.png")]
        file = joinpath(dir, "m.lwo")
        write(file, bytes)
        report = Diff3D.MissingTexture[]
        b = LWOLoader(file; missing_textures=:skip, missing_texture_report=report)
        @test report == b.missing_textures && length(report) == 1
        mkpath(joinpath(dir, "tex"))
        write(joinpath(dir, "tex", "p.png"), _ldf_png((0.0, 1.0, 0.0)))
        c = load_lwo(file)
        @test only(c.materials).map isa Texture && isempty(c.missing_textures)
        @test LWOAsset(c.meshes, c.materials, c.material_names, c.pivots).missing_textures == Diff3D.MissingTexture[]
    end
end

@testset "missing_textures: 3DS" begin
    mktempdir() do dir
        bytes = _ldf_3ds("a.png", "b.png")
        @test_throws "texture file" parse_3ds(bytes, dir)
        @test_throws ArgumentError parse_3ds(bytes, dir; missing_textures=:Skip)
        report = Diff3D.MissingTexture[]
        r = parse_3ds(bytes, dir; missing_textures=:skip, missing_texture_report=report)
        @test keys(r) == (:group, :materials)
        m = r.materials["Mat"]
        @test m.map === nothing && m.bump_map === nothing
        @test report == [Diff3D.MissingTexture(:map, "a.png", joinpath(dir, "a.png")),
                         Diff3D.MissingTexture(:bump_map, "b.png", joinpath(dir, "b.png"))]
        write(joinpath(dir, "b.png"), _ldf_png((0.5, 0.5, 0.5)))
        write(joinpath(dir, "m.3ds"), bytes)
        empty!(report)
        for r2 in (load_3ds(joinpath(dir, "m.3ds"); missing_textures=:skip, missing_texture_report=report),
                   TDSLoader(joinpath(dir, "m.3ds"); missing_textures=:skip))
            @test r2.materials["Mat"].map === nothing && r2.materials["Mat"].bump_map isa Texture
        end
        @test report == [Diff3D.MissingTexture(:map, "a.png", joinpath(dir, "a.png"))]
        # The later map chunk of a slot wins, a skipped one too (three.js
        # replaces the texture with one whose image fails to load).
        @test parse_3ds(_ldf_3ds("b.png", "b.png"), dir).materials["Mat"].map isa Texture
        twice = _ldf_tds(0x4D4D, _ldf_tds(0x3D3D, _ldf_tds(0xAFFF, _ldf_tds(0xA000, _ldf_tds_str("Mat")),
            _ldf_tds(0xA200, _ldf_tds(0xA300, _ldf_tds_str("b.png"))), _ldf_tds(0xA200, _ldf_tds(0xA300, _ldf_tds_str("a.png"))))))
        @test parse_3ds(twice, dir; missing_textures=:skip).materials["Mat"].map === nothing
    end
end

@testset "missing_textures: OBJ with MTL" begin
    mktempdir() do dir
        write(joinpath(dir, "m.mtl"), "newmtl red\nKd 1 0 0\nmap_Kd -s 2 2 1 tex/red.png\nmap_d alpha.png\nnorm n.png\n")
        write(joinpath(dir, "m.obj"), "mtllib m.mtl\nv 0 0 0\nv 1 0 0\nv 0 1 0\nusemtl red\nf 1 2 3\n")
        @test_throws SystemError load_mtl(joinpath(dir, "m.mtl"))
        @test_throws SystemError load_obj_scene(joinpath(dir, "m.obj"))
        @test_throws SystemError load_obj_groups(joinpath(dir, "m.obj"))
        @test_throws ArgumentError load_obj_scene(joinpath(dir, "m.obj"); missing_textures=:yes)
        report = Diff3D.MissingTexture[]
        root = load_obj_scene(joinpath(dir, "m.obj"); missing_textures=:skip, missing_texture_report=report)
        m = _ldf_mesh(root).material
        @test m.map === nothing && m.alpha_map === nothing && m.normal_map === nothing
        @test m.transparent   # map_d makes the material transparent in MTLLoader
        @test report == [Diff3D.MissingTexture(:alpha_map, "alpha.png", joinpath(dir, "alpha.png")),
                         Diff3D.MissingTexture(:map, "tex/red.png", joinpath(dir, "tex/red.png")),
                         Diff3D.MissingTexture(:normal_map, "n.png", joinpath(dir, "n.png"))]
        write(joinpath(dir, "n.png"), _ldf_png((0.5, 0.5, 1.0)))
        mats = load_mtl(joinpath(dir, "m.mtl"); missing_textures=:skip)
        @test mats["red"].normal_map isa Texture && mats["red"].map === nothing
        _, _, gm = load_obj_groups(joinpath(dir, "m.obj"); missing_textures=:skip)
        @test gm["red"].normal_map isa Texture
    end
end

@testset "missing_textures: glTF and GLB" begin
    mktempdir() do dir
        write(joinpath(dir, "e.png"), _ldf_png((0.0, 0.0, 1.0)))
        json = _ldf_gltf(["c.png", "sub/mr%20x.png", "e.png"])
        write(joinpath(dir, "m.gltf"), json)
        write(joinpath(dir, "m.glb"), _ldf_glb(json))
        for f in (load_gltf, load_gltf_asset)
            @test_throws SystemError f(joinpath(dir, "m.gltf"))
            @test_throws ArgumentError f(joinpath(dir, "m.gltf"); missing_textures=:maybe)
        end
        @test_throws SystemError load_glb(joinpath(dir, "m.glb"))
        expected = [Diff3D.MissingTexture(:map, "c.png", joinpath(dir, "c.png")),
                    Diff3D.MissingTexture(:normal_map, "c.png", joinpath(dir, "c.png")),
                    Diff3D.MissingTexture(:roughness_map, "sub/mr%20x.png", joinpath(dir, "sub/mr x.png")),
                    Diff3D.MissingTexture(:metalness_map, "sub/mr%20x.png", joinpath(dir, "sub/mr x.png"))]
        for (file, f) in (("m.gltf", load_gltf_asset), ("m.glb", load_glb_asset))
            a = f(joinpath(dir, file); missing_textures=:skip)
            m = _ldf_mesh(a.scene).material
            @test m.map === nothing && m.normal_map === nothing && m.roughness_map === nothing &&
                  m.metalness_map === nothing && m.emissive_map isa Texture
            @test sort(a.missing_textures; by=r -> r.slot) == sort(expected; by=r -> r.slot)
        end
        for (file, f) in (("m.gltf", load_gltf), ("m.glb", load_glb))
            report = Diff3D.MissingTexture[]
            scene = f(joinpath(dir, file); missing_textures=:skip, missing_texture_report=report)
            @test scene isa Scene && _ldf_mesh(scene).material.map === nothing
            @test sort(report; by=r -> r.slot) == sort(expected; by=r -> r.slot)
        end
        @test GLTFAsset(Scene(), AnimationClip[]).missing_textures == Diff3D.MissingTexture[]
    end
end

@testset "missing_textures: USD" begin
    mktempdir() do dir
        file = joinpath(dir, "m.usda")
        write(file, _ldf_usda("tex/gone.png"))
        # USD leaves a texture that is not found out, with a warning, as its
        # other problems: that is the default; :error raises.
        a = load_usd(file)
        m = _ldf_mesh(a.scene).material
        @test m.map === nothing
        @test a.warnings == ["texture not found: tex/gone.png"]
        @test a.missing_textures == [Diff3D.MissingTexture(:map, "tex/gone.png", dir * "/tex/gone.png")]
        @test_throws "texture \"tex/gone.png\" was not found" load_usd(file; missing_textures=:error)
        @test_throws ArgumentError USDLoader(file; missing_textures=:warn)
        report = Diff3D.MissingTexture[]
        b = USDZLoader(file; missing_texture_report=report)
        @test report == b.missing_textures
        # In an archive the reference resolves inside it.
        z = _ldf_zip([("m.usda", _ldf_usda("tex/gone.png"))])
        @test parse_usd(z).missing_textures == [Diff3D.MissingTexture(:map, "tex/gone.png", "tex/gone.png")]
        @test_throws ArgumentError parse_usd(z; missing_textures=:error)
        mkpath(joinpath(dir, "tex"))
        write(joinpath(dir, "tex", "gone.png"), _ldf_png((1.0, 1.0, 0.0)))
        c = load_usd(file; missing_textures=:error)
        @test _ldf_mesh(c.scene).material.map isa Texture && isempty(c.missing_textures)
        @test USDAsset(c.scene, c.animations, c.skeleton, c.user_data, c.warnings).missing_textures ==
              Diff3D.MissingTexture[]
    end
end

# ------------------------------------------------------------------------
# 2. KTX2 mip chains and the 16-bit UNORM and packed unsigned float formats
# ------------------------------------------------------------------------

_ldf_le64(x) = vcat(_ldf_le32(x & 0xffffffff), _ldf_le32((x >> 32) & 0xffffffff))

# A KTX2 file of `levels` (each a byte vector, base first), stored back to
# front after the level index as KTX 2.0 lays them out; `index` overrides
# the (offset, length, uncompressed length) of a level entry.
function _ldf_ktx2(vk, type_size, width, height, levels; scheme=0, level_count=length(levels),
                   uncompressed=map(length, levels), index=Dict{Int,NTuple{3,Int}}())
    head = vcat(Diff3D._KTX2_IDENTIFIER,
                reduce(vcat, _ldf_le32.((vk, type_size, width, height, 0, 0, 1, level_count, scheme, 0, 0, 0, 0))),
                _ldf_le64(0), _ldf_le64(0))
    data_start = length(head) + 24 * length(levels)
    offsets = zeros(Int, length(levels))
    body = UInt8[]
    for k in length(levels):-1:1
        offsets[k] = data_start + length(body)
        append!(body, levels[k])
        while length(body) % 4 != 0
            push!(body, 0x00)
        end
    end
    entries = UInt8[]
    for k in eachindex(levels)
        o, l, u = get(index, k - 1, (offsets[k], length(levels[k]), uncompressed[k]))
        append!(entries, _ldf_le64(o), _ldf_le64(l), _ldf_le64(u))
    end
    return vcat(head, entries, body)
end

# zlib (RFC 1950) of stored DEFLATE blocks, with its Adler-32.
function _ldf_zlib(raw::Vector{UInt8})
    out = UInt8[0x78, 0x01]
    chunks = isempty(raw) ? [UInt8[]] : [raw[i:min(i + 65534, end)] for i in 1:65535:length(raw)]
    for (k, c) in enumerate(chunks)
        n = length(c)
        append!(out, UInt8(k == length(chunks)), _ldf_le16(n), _ldf_le16(~UInt16(n) & 0xffff), c)
    end
    a, b = UInt32(1), UInt32(0)
    for x in raw
        a = (a + x) % 65521
        b = (b + a) % 65521
    end
    adler = (b << 16) | a
    return append!(out, UInt8[(adler >> 24) & 0xff, (adler >> 16) & 0xff, (adler >> 8) & 0xff, adler & 0xff])
end

# The H x W x C image of row-major unorm8 level bytes.
_ldf_rgba8_image(bytes, w, h) = [bytes[((y - 1) * w + (x - 1)) * 4 + c] / 255 for y in 1:h, x in 1:w, c in 1:4]

# Independent decoders of the packed formats (Vulkan "Unsigned 11-Bit/10-Bit
# Floating-Point Numbers" and "Shared Exponent Format"), built as Float32 bit
# patterns rather than Diff3D's ldexp form.
function _ldf_ref_ufloat(x::UInt32, mbits::Int)
    e = (x >> mbits) & 0x0000001f
    m = x & ((UInt32(1) << mbits) - UInt32(1))
    e == 0x0000001f && return m == 0 ? Inf : NaN
    e == 0 && return Float64(m) / 2.0^(14 + mbits)
    return Float64(reinterpret(Float32, (UInt32(e + 0x00000070) << 23) | (m << (23 - mbits))))
end
_ldf_ref_5999(v::UInt32, c) = Float64((v >> (9 * (c - 1))) & 0x000001ff) * 2.0^(Int(v >> 27) - 24)
_ldf_same(a, b) = a === b || (isnan(a) && isnan(b))

@testset "KTX2 mip chains load with every level" begin
    w, h = 4, 2
    l0 = UInt8[(7k + 3) % 256 for k in 0:(w * h * 4 - 1)]
    l1 = UInt8[(11k + 1) % 256 for k in 0:7]
    l2 = UInt8[200, 100, 50, 25]
    file = _ldf_ktx2(37, 1, w, h, [l0, l1, l2])
    levels = Diff3D._decode_ktx2_levels(file)
    @test length(levels) == 3
    @test levels[1] == _ldf_rgba8_image(l0, 4, 2)
    @test levels[2] == _ldf_rgba8_image(l1, 2, 1)
    @test levels[3] == _ldf_rgba8_image(l2, 1, 1)
    @test Diff3D._decode_ktx2(file) == levels[1]
    mktempdir() do dir
        path = joinpath(dir, "m.ktx2")
        write(path, file)
        @test load_ktx2(path) == levels[1]
        tex = TextureLoader(path)
        # KTX2Loader's DataTexture has flipY = false (DataTexture.js:71): UV v = 0
        # samples the first stored row, so the rows are reversed into Diff3D's order.
        @test tex.data == reverse(levels[1]; dims=1) &&
              tex.mipmaps == [reverse(l; dims=1) for l in levels[2:3]] && tex.colorspace === :linear
        # An explicit mipmaps keyword wins; other keywords pass through.
        @test isempty(TextureLoader(path; mipmaps=Array{Float64,3}[]).mipmaps)
        t2 = TextureLoader(path; colorspace=:srgb, min_filter=:nearest_mipmap_nearest)
        @test t2.colorspace === :srgb && length(t2.mipmaps) == 2
        # The authored levels are what a mipmapped sampler reads.
        @test sample_texture_lod(t2, 0.5, 0.5, 2) == Diff3D.Color3(200 / 255, 100 / 255, 50 / 255)
        # KTX2Loader.js:1222-1224: an uncompressed chain samples the nearest
        # texel of the nearest level; a filter keyword replaces that, and a
        # single-level file keeps Diff3D 2.0's bilinear default.
        @test (tex.filter, tex.min_filter, tex.mag_filter) === (:nearest, :nearest_mipmap_nearest, :nearest)
        @test sample_texture_auto(tex, 0.3, 0.3, 1.0) == Diff3D.Color3(200 / 255, 100 / 255, 50 / 255)
        @test (t2.filter, t2.min_filter) === (:bilinear, :nearest_mipmap_nearest)
        @test TextureLoader(path; filter=:bilinear).mag_filter === Texture(levels[1]).mag_filter
        single = joinpath(dir, "s.ktx2")
        write(single, _ldf_ktx2(37, 1, w, h, [l0]))
        s = TextureLoader(single)
        @test isempty(s.mipmaps) && (s.filter, s.min_filter, s.mag_filter) ===
            (Texture(levels[1]).filter, Texture(levels[1]).min_filter, Texture(levels[1]).mag_filter)
    end
    # ZLIB-supercompressed levels.
    z = _ldf_ktx2(37, 1, w, h, _ldf_zlib.([l0, l1, l2]); scheme=3, uncompressed=[32, 8, 4])
    @test Diff3D._decode_ktx2_levels(z) == levels
    # A partial chain, and the pinned 2.0 contract fixture's two levels.
    @test length(Diff3D._decode_ktx2_levels(_ldf_ktx2(37, 1, w, h, [l0, l1]))) == 2
    # More levels than a chain has, a level of the wrong size and a level out
    # of the file stay errors (ErrorException, as every KTX2 error).
    @test_throws "levelCount 4 exceeds the 3 levels" Diff3D._decode_ktx2(_ldf_ktx2(37, 1, w, h, [l0, l1, l2, l2]))
    @test_throws ErrorException Diff3D._decode_ktx2(_ldf_ktx2(37, 1, w, h, [l0, l1, l2, l2]))
    @test_throws "level 1 byteLength 4 does not match" Diff3D._decode_ktx2(_ldf_ktx2(37, 1, w, h, [l0, l2, l2]))
    bad = _ldf_ktx2(37, 1, w, h, [l0, l1, l2]; index=Dict(2 => (10_000, 4, 4)))
    @test_throws "level 2 data range exceeds the file length" Diff3D._decode_ktx2(bad)
    @test_throws ErrorException Diff3D._decode_ktx2_levels(bad)
    @test_throws "level index is truncated" Diff3D._decode_ktx2(_ldf_ktx2(37, 1, w, h, [l0]; level_count=3))
end

@testset "KTX2 R16G16B16A16_UNORM and packed unsigned floats" begin
    # vkFormat 91: normalized 16-bit (three.js: UnsignedShortType, normalized).
    vals = UInt16[0, 1, 32768, 65535, 12345, 54321, 2, 65534]
    file91 = _ldf_ktx2(91, 2, 2, 1, [reduce(vcat, _ldf_le16.(vals))])
    img = Diff3D._decode_ktx2(file91)
    @test size(img) == (1, 2, 4)
    @test vec(permutedims(img, (3, 2, 1))) == Float64.(vals) ./ 65535
    # The packed unsigned floats, exhaustively against the Vulkan definitions.
    @test all(x -> _ldf_same(Diff3D._ktx2_ufloat(x, 6), _ldf_ref_ufloat(x, 6)), UInt32(0):UInt32(0x7ff))
    @test all(x -> _ldf_same(Diff3D._ktx2_ufloat(x, 5), _ldf_ref_ufloat(x, 5)), UInt32(0):UInt32(0x3ff))
    @test Diff3D._ktx2_ufloat(UInt32(0x3c0), 6) == 1.0 && Diff3D._ktx2_ufloat(UInt32(0x7c0), 6) == Inf
    @test Diff3D._ktx2_ufloat(UInt32(1), 6) == 2.0^-20 && Diff3D._ktx2_ufloat(UInt32(0x7bf), 6) == 65024.0
    @test Diff3D._ktx2_ufloat(UInt32(1), 5) == 2.0^-19 && Diff3D._ktx2_ufloat(UInt32(0x3df), 5) == 64512.0
    # every 9-bit mantissa at every exponent, in each of the three positions
    @test all(UInt32(0):UInt32(0x3fff)) do me
        m, e = me & 0x1ff, me >> 9
        all(c -> Diff3D._ktx2_e5b9g9r9((e << 27) | (m << (9 * (c - 1))), c) == _ldf_ref_5999((e << 27) | (m << (9 * (c - 1))), c) &&
                 Diff3D._ktx2_e5b9g9r9((e << 27) | (m << (9 * (c - 1))), c) == Float64(m) * 2.0^(Int(e) - 24), 1:3)
    end
    # Channel placement on fixed-seed random words (a 64-bit LCG).
    state = UInt64(0x9e3779b97f4a7c15)
    words = UInt32[]
    for _ in 1:4096
        state = state * 0x5851f42d4c957f2d + 0x14057b7ef767814f
        push!(words, UInt32(state >> 32))
    end
    ref101111(v, c) = c == 1 ? _ldf_ref_ufloat(v & 0x7ff, 6) : c == 2 ? _ldf_ref_ufloat((v >> 11) & 0x7ff, 6) :
                      _ldf_ref_ufloat(v >> 22, 5)
    @test all(v -> all(c -> _ldf_same(Diff3D._ktx2_b10g11r11(v, c), ref101111(v, c)), 1:3), words)
    @test all(v -> all(c -> Diff3D._ktx2_e5b9g9r9(v, c) == _ldf_ref_5999(v, c), 1:3), words)
    # Whole files: 3x2 images of the first words, with a mip level each.
    for (vk, ref) in ((122, ref101111), (123, _ldf_ref_5999))
        base = reduce(vcat, _ldf_le32.(words[1:6]))
        file = _ldf_ktx2(vk, 4, 3, 2, [base, _ldf_le32(words[7])])
        levels = Diff3D._decode_ktx2_levels(file)
        @test size(levels[1]) == (2, 3, 3) && size(levels[2]) == (1, 1, 3)
        @test all(_ldf_same(levels[1][y, x, c], ref(words[(y - 1) * 3 + x], c)) for y in 1:2, x in 1:3, c in 1:3)
        @test all(_ldf_same(levels[2][1, 1, c], ref(words[7], c)) for c in 1:3)
        @test Diff3D._KTX2_VKFORMATS[vk][3] === :linear
        @test_throws "typeSize 1 does not match" Diff3D._decode_ktx2(_ldf_ktx2(vk, 1, 3, 2, [base]))
    end
    # Formats outside the set still raise ErrorException.
    @test_throws ErrorException Diff3D._decode_ktx2(_ldf_ktx2(124, 4, 1, 1, [UInt8[0, 0, 0, 0]]))
end

# ------------------------------------------------------------------------
# 3. glTF parity: extra texture coordinate sets, rotation keys, sheen default
# ------------------------------------------------------------------------

# A glTF document of one float buffer: `arrays` are (Float32 data, accessor
# type) pairs, accessor i - 1 holding arrays[i]; `extra` is merged into it.
function _ldf_gltf_doc(arrays, extra)
    bytes = UInt8[]
    views = Any[]
    accessors = Any[]
    for (i, (data, type)) in enumerate(arrays)
        push!(views, Dict("buffer" => 0, "byteOffset" => length(bytes), "byteLength" => 4 * length(data)))
        append!(bytes, reinterpret(UInt8, Float32.(data)))
        n = length(data) ÷ Diff3D._GLTF_COMP_SIZE[type]
        acc = Dict{String,Any}("bufferView" => i - 1, "componentType" => 5126, "count" => n, "type" => type)
        type == "VEC3" && i == 1 && merge!(acc, Dict("min" => [0, 0, 0], "max" => [1, 1, 0]))
        type == "SCALAR" && merge!(acc, Dict("min" => [minimum(data)], "max" => [maximum(data)]))
        push!(accessors, acc)
    end
    doc = Dict{String,Any}("asset" => Dict("version" => "2.0"),
        "buffers" => [Dict("uri" => "data:application/octet-stream;base64," * base64encode(bytes),
                           "byteLength" => length(bytes))],
        "bufferViews" => views, "accessors" => accessors, "scenes" => [Dict("nodes" => [0])], "scene" => 0)
    return sprint(Diff3D._gltfx_json, merge(doc, extra))
end

function _ldf_load_gltf_text(f, text)
    mktempdir() do dir
        path = joinpath(dir, "m.gltf")
        write(path, text)
        return f(path)
    end
end

@testset "glTF TEXCOORD_2 and up are kept" begin
    pos = [0, 0, 0, 1, 0, 0, 0, 1, 0]
    uv(k) = Float32[k, 0.5, k + 0.25, 0.75, k + 0.5, 1.0]
    sets = [0, 1, 2, 3, 4, 7]
    arrays = vcat([(pos, "VEC3")], [(uv(k), "VEC2") for k in sets])
    attrs = Dict{String,Any}("POSITION" => 0)
    for (j, k) in enumerate(sets)
        attrs["TEXCOORD_$k"] = j
    end
    for mode in (4, 3)
        doc = _ldf_gltf_doc(arrays, Dict(
            "meshes" => [Dict("primitives" => [Dict("attributes" => attrs, "mode" => mode)])],
            "nodes" => [Dict("mesh" => 0)]))
        root = _ldf_load_gltf_text(load_gltf, doc)
        found = Any[]
        Diff3D.traverse(root, o -> o isa Diff3D.AbstractObject3D && hasproperty(o, :geometry) && push!(found, o))
        geo = only(found).geometry
        # Both paths re-index the corners (flat normals, line strip): 1, 2, 3.
        expect(k) = Float64.(uv(k))
        @test geo.uvs == expect(0)
        @test get_attribute(geo, :uv2).data == expect(1)
        # GLTFLoader.js:2281-2284 and addPrimitiveAttributes store them as
        # uv2, uv3, texcoord_4, texcoord_7; Diff3D names the n-th set :uvn
        # (its :uv2 is TEXCOORD_1, three.js uv1, as the FBX loader's third
        # set is :uv3), so TEXCOORD_k is :uv<k+1>.
        @test get_attribute(geo, :uv3).data == expect(2)
        @test get_attribute(geo, :uv4).data == expect(3)
        @test get_attribute(geo, :uv5).data == expect(4)
        @test get_attribute(geo, :uv8).data == expect(7)
        @test get_attribute(geo, :uv3).item_size == 2
        @test !has_attribute(geo, :texcoord_4) && !has_attribute(geo, :uv6)
    end
    # save_gltf writes the sets back under their semantics (GLTFExporter.js:
    # 1906-1914 writes three.js uv2/uv3 as TEXCOORD_2/3 and keeps a
    # TEXCOORD_n name), so the scene round-trips; a loaded scene with
    # TEXCOORD_4 or later used to make save_gltf raise.
    doc = _ldf_gltf_doc(arrays, Dict(
        "meshes" => [Dict("primitives" => [Dict("attributes" => attrs, "mode" => 3)])],
        "nodes" => [Dict("mesh" => 0)]))
    root = _ldf_load_gltf_text(load_gltf, doc)
    mktempdir() do dir
        out = joinpath(dir, "rt.gltf")
        save_gltf(out, root)
        written = Diff3D._json_parse(read(out, String))
        names = sort!(collect(keys(only(only(written["meshes"])["primitives"])["attributes"])))
        @test names == ["POSITION", "TEXCOORD_0", "TEXCOORD_1", "TEXCOORD_2", "TEXCOORD_3",
                        "TEXCOORD_4", "TEXCOORD_5", "TEXCOORD_6", "TEXCOORD_7"]
        # glTF requires consecutive set indices. Fill gaps without duplicating the UV data.
        exported = only(only(written["meshes"])["primitives"])["attributes"]
        @test exported["TEXCOORD_5"] == exported["TEXCOORD_6"] == exported["TEXCOORD_0"]
        found = Any[]
        Diff3D.traverse(load_gltf(out), o -> hasproperty(o, :geometry) && push!(found, o))
        geo = only(found).geometry
        for (name, k) in ((:uv3, 2), (:uv4, 3), (:uv5, 4), (:uv8, 7))
            @test get_attribute(geo, name).data == Float64.(uv(k))
        end
        # Any other attribute, and a :uv<n> without two components, is a
        # custom attribute as before.
        g = BufferGeometry(Float64.(pos), Float64[], Float64[], Int[], 3, 1)
        set_attribute!(g, :uv3, Float64.(1:9), 3)
        set_attribute!(g, :uvx, Float64.(1:6), 2)
        s = Scene(); add!(s, Mesh(g, MeshBasicMaterial()))
        save_gltf(out, s)
        attrs2 = only(only(Diff3D._json_parse(read(out, String))["meshes"])["primitives"])["attributes"]
        @test sort!(collect(keys(attrs2))) == ["POSITION", "_UV3", "_UVX"]
    end
    # A set that is not VEC2 is rejected as TEXCOORD_0 and TEXCOORD_1 are.
    bad = _ldf_gltf_doc([(pos, "VEC3"), (Float32.(1:9), "VEC3")], Dict(
        "meshes" => [Dict("primitives" => [Dict("attributes" => Dict("POSITION" => 0, "TEXCOORD_2" => 1))])],
        "nodes" => [Dict("mesh" => 0)]))
    @test_throws ErrorException _ldf_load_gltf_text(load_gltf, bad)
end

@testset "glTF rotation keys keep their decoded values" begin
    # three.js r186 (h/quat_fixture.mjs): QuaternionKeyframeTrack on these
    # Float32 keys played by AnimationMixer; its quaternion at t divided by
    # its length (three.js keeps the keys as decoded, GLTFLoader.js
    # _createAnimationTracks, so the interpolated quaternion is not unit).
    keys = Float32[0, 0, 0, 1.001, 0, 0.6 * 0.999, 0, 0.8 * 0.999, 0.3, 0.1, -0.2, 0.93]
    three = Dict(0.25 => [0, 0.15993776841436788, 0, 0.9871270993315056],
                 0.5 => [0, 0.3159115059274893, 0, 0.9487886595141334],
                 1.0 => [0, 0.5999999904537104, 0, 0.8000000071597172],
                 1.7 => [0.2172958958784736, 0.26366156783155087, -0.14486392698791456, 0.9285900677589763])
    pos = [0, 0, 0, 1, 0, 0, 0, 1, 0]
    for interpolation in ("LINEAR", "CUBICSPLINE")
        out = interpolation == "LINEAR" ? keys :
              Float32.(vcat([vcat(zeros(4), keys[4i-3:4i], zeros(4)) for i in 1:3]...))
        doc = _ldf_gltf_doc([(pos, "VEC3"), (Float32[0, 1, 2], "SCALAR"), (out, "VEC4")], Dict(
            "meshes" => [Dict("primitives" => [Dict("attributes" => Dict("POSITION" => 0))])],
            "nodes" => [Dict("mesh" => 0, "name" => "n")],
            "animations" => [Dict("samplers" => [Dict("input" => 1, "output" => 2, "interpolation" => interpolation)],
                                  "channels" => [Dict("sampler" => 0, "target" => Dict("node" => 0, "path" => "rotation"))])]))
        asset = _ldf_load_gltf_text(load_gltf_asset, doc)
        track = only(only(asset.animations).tracks)
        raw = [Diff3D.Quaternion(Float64.(keys[4i-3:4i])...) for i in 1:3]
        @test track.values == raw
        interpolation == "LINEAR" || continue
        node = track.target
        mixer = AnimationMixer(only(asset.animations))
        for (t, q) in three
            mixer_set_time!(mixer, t)
            r = node.rotation
            d = Diff3D.quat_from_euler(r.x, r.y, r.z; order=r.order)
            dv = [d.x, d.y, d.z, d.w]
            @test min(maximum(abs.(dv .- q)), maximum(abs.(dv .+ q))) < 1e-12
        end
    end
end

@testset "glTF sheen_roughness keeps 1.0 without KHR_materials_sheen" begin
    mat(ext) = Diff3D._gltf_material(Dict("materials" => [Dict("extensions" => ext)]), Vector{UInt8}[], "", 0)
    # MeshPhysicalMaterial.js:246 (default 1.0); GLTFLoader.js:1109 sets 0
    # only when the extension is present.
    @test mat(Dict("KHR_materials_clearcoat" => Dict("clearcoatFactor" => 0.5))).sheen_roughness == 1.0
    @test mat(Dict("KHR_materials_sheen" => Dict())).sheen_roughness == 0.0
    @test mat(Dict("KHR_materials_sheen" => Dict("sheenRoughnessFactor" => 0.4))).sheen_roughness == 0.4
    @test mat(Dict("KHR_materials_ior" => Dict("ior" => 1.4))).sheen == 0.0
end

# ------------------------------------------------------------------------
# 4. SVG: paint server references and stroke-linecap/linejoin values
# ------------------------------------------------------------------------

_ldf_svg(text) = mktempdir() do dir
    path = joinpath(dir, "s.svg")
    write(path, text)
    load_svg(path)
end

@testset "SVG url() paint and unknown stroke-linecap/linejoin load as SVGLoader" begin
    white = Diff3D.Color3(1.0, 1.0, 1.0)
    doc = _ldf_svg("""<svg xmlns="http://www.w3.org/2000/svg" width="40" height="10">
      <defs><linearGradient id="g"><stop offset="0" stop-color="#f00"/><stop offset="1" stop-color="#00f"/></linearGradient></defs>
      <rect width="5" height="5" fill="url(#g)"/>
      <rect x="10" width="5" height="5" style="fill: url('#g') #f00; stroke: url(#g)"/>
      <rect x="20" width="5" height="5" fill="#f00" stroke="url(#missing)" stroke-width="2"/>
    </svg>""")
    # SVGLoader.js:243-245 keeps the path Color white for a url() fill; the
    # gradient definition inside <defs> draws nothing.
    @test length(doc.paths) == 3
    @test doc.paths[1].style.fill == white && doc.paths[1].style.stroke === nothing
    @test doc.paths[2].style.fill == white && doc.paths[2].style.stroke == white
    @test doc.paths[3].style.fill == Diff3D.Color3(1.0, 0.0, 0.0) && doc.paths[3].style.stroke == white
    # Any other linecap is stroked as butt, any other linejoin as miter, even
    # under an inherited value (SVGLoader copies the attribute as written).
    doc = _ldf_svg("""<svg xmlns="http://www.w3.org/2000/svg" width="40" height="10">
      <g stroke-linecap="round" stroke-linejoin="round" stroke="#000">
        <line x1="0" y1="0" x2="10" y2="0" stroke-linecap="undefined" stroke-linejoin="undefined"/>
        <line x1="0" y1="5" x2="10" y2="5"/>
      </g>
    </svg>""")
    @test doc.paths[1].style.stroke_linecap === :butt && doc.paths[1].style.stroke_linejoin === :miter
    @test doc.paths[2].style.stroke_linecap === :round && doc.paths[2].style.stroke_linejoin === :round
    @test_throws "unsupported SVG color" _ldf_svg("""<svg xmlns="http://www.w3.org/2000/svg"><rect width="1" height="1" fill="notacolor"/></svg>""")
end

@testset "SVG miter-clip joins" begin
    doc = _ldf_svg("""<svg xmlns="http://www.w3.org/2000/svg">
        <g stroke="#000" stroke-width="2" stroke-linejoin="miter-clip" stroke-miterlimit="1">
          <polyline points="0,0 10,0 10,10"/>
        </g></svg>""")
    @test only(doc.paths).style.stroke_linejoin === :miter_clip
    loaded = only(svg_stroke_meshes(doc)).geometry
    for side in (1, -1)
        points = [Vec2(0, 0), Vec2(10, 0), Vec2(10, 10side)]
        stroke(join, limit) = points_to_stroke_geometry(points; stroke_width=2,
                                                        linejoin=join, miterlimit=limit)
        clipped = stroke(:miter_clip, 1)
        @test clipped.n_faces == 7
        # For a 90 degree corner the r186 interpolation fraction is 1 / √2.
        f = inv(sqrt(2.0))
        @test clipped.positions[end-8:end-3] ≈ [10 + f, -side, 0, 11, -side*f, 0]
        @test stroke(:miter_clip, sqrt(2.0)).positions == stroke(:miter, 4).positions
        @test stroke(:miter, 1).positions == stroke(:bevel, 1).positions
        side == 1 && @test loaded.positions == clipped.positions
    end
end

# ------------------------------------------------------------------------
# 6. The XML parser reserves its node and attribute arrays up front
# ------------------------------------------------------------------------

function _ldf_xml_bytes(doc)
    sum(sizeof, (doc.kind, doc.name, doc.lname, doc.parent, doc.first_child, doc.last_child,
                 doc.next_sibling, doc.attr_first, doc.attr_count, doc.tfirst, doc.tlast, doc.tentity,
                 doc.attr_name, doc.attr_vfirst, doc.attr_vlast, doc.attr_entity))
end

@testset "XML parser allocates its arrays once" begin
    io = IOBuffer()
    print(io, "<?xml version=\"1.0\"?>\n<model><mesh><vertices>\n")
    for i in 1:60_000
        print(io, "  <vertex x=\"", i, "\" y=\"", 2i, "\" z=\"0.5\" />\n")
    end
    print(io, "</vertices></mesh></model>\n")
    text = String(take!(io))
    parse_once(t) = Diff3D._xml_parse(t, "test")
    parse_once(text)
    doc = parse_once(text)
    allocated = @allocated parse_once(text)
    # The arrays the document keeps, plus its source string and names; growth
    # by doubling allocated about three times this before the reservation.
    @test allocated < 1.3 * _ldf_xml_bytes(doc) + 2 * sizeof(text)
    @test length(doc.kind) == 120_004 && length(doc.attr_name) == 180_000
    # The reservation is a hint: a document whose estimate is wrong (markup
    # characters in text and attribute values) parses the same.
    odd = "<a k=\"x=y\">1 &gt; 0, a=b, &lt;c&gt;<b/>t</a>"
    d = parse_once(odd)
    @test length(d.kind) == 4 && length(d.attr_name) == 1
    @test Diff3D._xml_attr(d, d.root, "k") == "x=y"
    @test Diff3D._xml_text(d, d.root) == "1 > 0, a=b, <c>t"
    # Markup characters in text, comments and CDATA reserve nothing: 300 kB of
    # them in three nodes allocate a few kB (a count of every `>` and `=` would
    # reserve about 18 MB).
    odd = "<a><!-- it's > = -->" * ">"^200_000 * "=a=b="^20_000 * "<![CDATA[<<<<>>>>]]></a>"
    parse_once(odd)
    @test (@allocated parse_once(odd)) < 0.1 * sizeof(odd)
    d = parse_once(odd)
    @test length(d.kind) == 3 && isempty(d.attr_name)
    @test length(Diff3D._xml_text(d, d.root)) == 200_000 + 100_000 + 8
    # Markup the parser rejects at its first bytes reserves at most what a
    # document of that size could need (8 bytes of input per node and per
    # attribute): uncapped, these 2 MB documents reserved 25 to 55 times their size.
    for hostile in ("<a " * "="^2_000_000 * ">", "<a>" * "<>"^1_000_000 * "</a>",
                    "<a>" * "<>x"^700_000 * "</a>")
        @test_throws ArgumentError parse_once(hostile)
        nodes, attrs = Diff3D._xml_reserve_counts(codeunits(hostile))
        @test nodes <= sizeof(hostile) ÷ 8 + 1 && attrs <= sizeof(hostile) ÷ 8
        # The parse's arrays take about 10 bytes per input byte (21.7 MB for
        # the 2.1 MB input); @allocated also counts the allocator's state for
        # buffers this large (up to 34 MB in a full suite), so it only guards
        # against the 25-55x reservations of an uncapped count.
        bytes = @allocated try
            parse_once(hostile)
        catch
        end
        @test bytes < 24 * sizeof(hostile)
    end
end
