using Test, Diff3D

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
    buffer = "data:application/octet-stream;base64," * Diff3D._gltfx_base64(collect(bytes))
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
        # USD has always left a texture that is not found out, with a warning:
        # that stays the default; :error raises.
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
