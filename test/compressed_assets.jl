using Diff3D, Test, SHA, Base64
import TOML

# Draco meshes and Basis Universal textures against the decoders three.js ships: the fixtures'
# reference.toml holds the SHA-256 of their output, written here in the same layout.
const _COMPRESSED = joinpath(@__DIR__, "fixtures", "compressed")
const _COMPRESSED_REFERENCE = TOML.parsefile(joinpath(_COMPRESSED, "reference.toml"))

function _draco_reference_bytes(g)
    io = IOBuffer()
    i32(xs...) = foreach(x -> write(io, htol(Int32(x))), xs)
    i32(g.npoints, length(g.faces), g.faces..., length(g.attributes))
    for a in g.attributes
        v = Diff3D._draco_point_values(a, g.npoints)
        scale = a.normalized && eltype(v) <: Integer ? Float32(typemax(eltype(v))) : 1.0f0
        i32(a.type, a.data_type, a.ncomp, a.normalized, a.unique_id, length(v))
        foreach(x -> write(io, htol(Float32(x) / scale)), v)
    end
    return take!(io)
end

function _basis_reference_bytes(bytes)
    levels = Diff3D._decode_ktx2_levels(bytes)
    io = IOBuffer()
    alpha = size(levels[1], 3) == 4
    foreach(x -> write(io, htol(Int32(x))), (length(levels), alpha))
    for img in levels
        h, w, c = size(img)
        foreach(x -> write(io, htol(Int32(x))), (w, h))
        for y in 1:h, x in 1:w, k in 1:4
            write(io, k <= c ? round(UInt8, 255 * img[y, x, k]) : 0xff)
        end
    end
    return take!(io)
end

@testset "Draco geometry matches three.js's decoder" begin
    for name in filter(endswith(".drc"), sort!(collect(keys(_COMPRESSED_REFERENCE))))
        g = Diff3D._draco_decode(read(joinpath(_COMPRESSED, name)))
        @test (name, bytes2hex(sha256(_draco_reference_bytes(g)))) == (name, _COMPRESSED_REFERENCE[name])
    end
end

@testset "Basis Universal textures match three.js's transcoder" begin
    for name in filter(endswith(".ktx2"), sort!(collect(keys(_COMPRESSED_REFERENCE))))
        bytes = read(joinpath(_COMPRESSED, name))
        @test (name, bytes2hex(sha256(_basis_reference_bytes(bytes)))) == (name, _COMPRESSED_REFERENCE[name])
    end
    path = joinpath(_COMPRESSED, "etc1s_gradient_64x64.ktx2")
    texture = TextureLoader(path)
    @test size(load_ktx2(path)) == (64, 64, 3) && length(texture.mipmaps) == 6
    @test texture.colorspace === :srgb && texture.min_filter === :linear_mipmap_linear
    @test size(load_ktx2(joinpath(_COMPRESSED, "etc1s_alpha_37x21.ktx2"))) == (21, 37, 4)
    # The same luminance and alpha blocks with a UASTC RRRG descriptor.
    # The three.js transcoder returns identical RGBA32 bytes for both tags.
    name = "uastc_gray_37x21.ktx2"
    bytes = read(joinpath(_COMPRESSED, name))
    dfd = Diff3D._rd_le32(bytes, 49)
    bytes[dfd + 32] = 5
    @test bytes2hex(sha256(_basis_reference_bytes(bytes))) == _COMPRESSED_REFERENCE[name]
end

@testset "Basis Universal header and descriptor validation" begin
    for name in ("uastc_gray_37x21.ktx2", "etc1s_alpha_37x21.ktx2")
        bytes = read(joinpath(_COMPRESSED, name))
        dfd = Diff3D._rd_le32(bytes, 49)
        for (i, value, msg) in ((17, 2, "typeSize"), (dfd + 1, 8, "descriptor size"),
                                (dfd + 11, 8, "descriptor size"), (dfd + 15, 0, "transfer function"))
            bad = copy(bytes)
            bad[i] = value
            @test_throws msg Diff3D._decode_ktx2(bad)
        end
        bad = copy(bytes)
        bad[81:88] .= 0
        @test_throws "level 0 data range" Diff3D._decode_ktx2(bad)
        if startswith(name, "etc1s")
            bad = copy(bytes)
            bad[97] = 7
            @test_throws "uncompressedByteLength" Diff3D._decode_ktx2(bad)
        end
    end
end

# A glTF document whose only primitive is the Draco file `name`.
function _draco_gltf(name; required=true, fallback=false)
    drc = read(joinpath(_COMPRESSED, name))
    g = Diff3D._draco_decode(drc)
    names = Dict(0 => "POSITION", 1 => "NORMAL", 3 => "TEXCOORD_0")
    kinds = Dict(1 => "SCALAR", 2 => "VEC2", 3 => "VEC3")
    used = [a for a in g.attributes if haskey(names, a.type)]
    accessors = ["{\"componentType\":5126,\"count\":$(g.npoints),\"type\":\"$(kinds[a.ncomp])\"}" for a in used]
    push!(accessors, "{\"componentType\":5125,\"count\":$(length(g.faces)),\"type\":\"SCALAR\"}")
    attributes = join(("\"$(names[a.type])\":$(i - 1)" for (i, a) in enumerate(used)), ",")
    ids = join(("\"$(names[a.type])\":$(a.unique_id)" for a in used), ",")
    req = required ? "\"extensionsRequired\":[\"KHR_draco_mesh_compression\"]," : ""
    data = base64encode(drc)
    return g, """{"asset":{"version":"2.0"},$req"scene":0,"scenes":[{"nodes":[0]}],"nodes":[{"mesh":0}],
      "buffers":[{"byteLength":$(length(drc)),"uri":"data:application/octet-stream;base64,$data"}],
      "bufferViews":[{"buffer":0,"byteLength":$(length(drc))}],"accessors":[$(join(accessors, ","))],
      "meshes":[{"primitives":[{"attributes":{$attributes},"indices":$(length(used)),
        "extensions":{"KHR_draco_mesh_compression":{"bufferView":0,"attributes":{$ids}}}}]}]}"""
end

@testset "glTF KHR_draco_mesh_compression" begin
    mktempdir() do dir
        path = joinpath(dir, "draco.gltf")
        g, text = _draco_gltf("torus_eb_s6_q11.drc")
        write(path, text)
        meshes = Mesh[]
        traverse(load_gltf(path), o -> o isa Mesh && push!(meshes, o))
        geometry = only(meshes).geometry
        @test geometry.indices == g.faces .+ 1
        position = g.attributes[findfirst(a -> a.type == 0, g.attributes)]
        @test geometry.positions == Diff3D._draco_point_values(position, g.npoints)
        @test length(geometry.normals) == 3 * g.npoints && length(geometry.uvs) == 2 * g.npoints
        # Decoding a compressed attribute still requires a valid glTF accessor.
        for (from, to, msg) in (
                ("\"componentType\":5126", "\"componentType\":9999", "componentType 9999"),
                ("\"count\":$(g.npoints)", "\"count\":1", "count 1"),
                ("\"indices\":3", "\"indices\":99", "indices accessor"),
                ("\"count\":$(length(g.faces))", "\"count\":1", "indices accessor count"),
                ("\"indices\":3", "\"mode\":1,\"indices\":3", "primitive mode 1"))
            write(path, replace(text, from => to; count=1))
            @test_throws msg load_gltf(path)
        end
        # The compressed attribute must exist and match its accessor.
        for (from, to) in (r"(KHR_draco_mesh_compression\":\{\"bufferView\":0,\"attributes\":\{\"\w+\":)\d+" => s"\g<1>77",
                           "\"bufferView\":0,\"attributes\"" => "\"bufferView\":9,\"attributes\"",
                           "\"type\":\"VEC3\"" => "\"type\":\"VEC2\"")
            write(path, replace(text, from => to; count=1))
            @test_throws Union{ArgumentError,ErrorException} load_gltf(path)
        end
    end
end

@testset "glTF KHR_texture_basisu retains the authored mip chain" begin
    mktempdir() do dir
        path = joinpath(dir, "textured.gltf")
        image = joinpath(_COMPRESSED, "etc1s_gradient_64x64.ktx2")
        _, mesh = _draco_gltf("torus_eb_s6_q11.drc")
        # KHR_texture_basisu wins over the fallback, and the default sampler
        # must use the stored levels instead of averaging the base image.
        defs = """"images":[{"uri":"unused.png"},{"uri":"data:image/ktx2;base64,$(base64encode(read(image)))"}],
                  "textures":[{"source":0,"extensions":{"KHR_texture_basisu":{"source":1}}}],
                  "materials":[{"pbrMetallicRoughness":{"baseColorTexture":{"index":0}}}],"""
        write(path, replace(mesh, "\"meshes\":" => defs * "\"meshes\":",
                            "\"primitives\":[{" => "\"primitives\":[{\"material\":0,"))
        meshes = Mesh[]
        traverse(load_gltf(path), o -> o isa Mesh && push!(meshes, o))
        tex = only(meshes).material.map
        reference = TextureLoader(image)
        @test tex.data == reference.data
        @test tex.min_filter === :linear_mipmap_linear
        @test all(isequal.(tex.mipmaps, reference.mipmaps))
    end
end

@testset "corrupt compressed data raises an error" begin
    state = UInt32(2024)
    next!() = (state = state * UInt32(1664525) + UInt32(1013904223); Int(state >> 8))
    for name in sort!(collect(keys(_COMPRESSED_REFERENCE)))
        good = read(joinpath(_COMPRESSED, name))
        decode = endswith(name, ".drc") ? Diff3D._draco_decode : Diff3D._decode_ktx2_levels
        unexpected = String[]
        for trial in 1:40
            bytes = copy(good)
            if trial <= 10
                resize!(bytes, next!() % length(bytes))
            else
                for _ in 1:(1 + trial % 4)
                    bytes[1 + next!() % length(bytes)] = next!() % UInt8
                end
            end
            try
                decode(bytes)
            catch err
                err isa Union{ArgumentError,ErrorException} || push!(unexpected, "trial $trial: $(typeof(err))")
            end
        end
        @test (name, unexpected) == (name, String[])
    end
end
