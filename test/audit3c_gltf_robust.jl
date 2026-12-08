using Test, Diff3D, Base64

# glTF loader robustness: a JSON value of the wrong type (a string where an
# object, array or number is expected, an object where an array is expected,
# ...) raises an ArgumentError naming its JSON path, in both `structure`
# modes, instead of a MethodError, TypeError or KeyError from inside the
# loader. The glTF 2.0 JSON schema fixes each property's type; the paths are
# the document's (0-based indices, as in the glTF specification).

function _gr_json(io::IO, x)
    if x isa AbstractDict
        print(io, '{')
        for (i, k) in enumerate(sort!(collect(keys(x))))
            i > 1 && print(io, ',')
            _gr_json(io, String(k)); print(io, ':'); _gr_json(io, x[k])
        end
        print(io, '}')
    elseif x isa AbstractVector
        print(io, '[')
        for (i, v) in enumerate(x)
            i > 1 && print(io, ',')
            _gr_json(io, v)
        end
        print(io, ']')
    elseif x isa AbstractString
        print(io, '"', escape_string(x), '"')
    elseif x isa Bool
        print(io, x ? "true" : "false")
    elseif x === nothing
        print(io, "null")
    else
        y = Float64(x)
        print(io, isinteger(y) && abs(y) < 1e15 ? string(Int(y)) : repr(y))
    end
end
_gr_json(x) = sprint(io -> _gr_json(io, x))

_gr_bytes(v::Vector{T}) where {T} = collect(reinterpret(UInt8, v))

# A small document that loads in both structures: a textured, morphed
# triangle, a skinned triangle with a two-bone skin, a camera, a spot light
# and a translation animation, with one embedded buffer and a data-URI PNG.
function _gr_document()
    D = Dict{String,Any}
    chunks = Vector{UInt8}[
        _gr_bytes(Float32[0, 0, 0, 1, 0, 0, 0, 1, 0]),               # 0 POSITION
        _gr_bytes(Float32[0, 0, 1, 0, 0, 1, 0, 0, 1]),               # 1 NORMAL
        _gr_bytes(Float32[0, 0, 1, 0, 0, 1]),                        # 2 TEXCOORD_0
        _gr_bytes(UInt16[0, 1, 2]),                                  # 3 indices
        _gr_bytes(UInt8[0, 1, 0, 0, 0, 1, 0, 0, 1, 0, 0, 0]),        # 4 JOINTS_0
        _gr_bytes(Float32[0.5, 0.5, 0, 0, 0.5, 0.5, 0, 0, 1, 0, 0, 0]),  # 5 WEIGHTS_0
        _gr_bytes(Float32[1, 0, 0, 0, 0, 1, 0, 0, 0, 0, 1, 0, 0, 0, 0, 1,
                          1, 0, 0, 0, 0, 1, 0, 0, 0, 0, 1, 0, 0, -1, 0, 1]),  # 6 IBM
        _gr_bytes(Float32[0, 1]),                                    # 7 times
        _gr_bytes(Float32[0, 1, 0, 0, 2, 0]),                        # 8 translations
    ]
    bin = UInt8[]; views = Any[]
    for c in chunks
        while length(bin) % 4 != 0; push!(bin, 0x00); end
        push!(views, D("buffer" => 0, "byteOffset" => length(bin), "byteLength" => length(c)))
        append!(bin, c)
    end
    acc(bv, ctype, count, typ) = D("bufferView" => bv, "componentType" => ctype, "count" => count, "type" => typ)
    accessors = Any[merge(acc(0, 5126, 3, "VEC3"), D("min" => [0, 0, 0], "max" => [1, 1, 0])),
                    acc(1, 5126, 3, "VEC3"), acc(2, 5126, 3, "VEC2"), acc(3, 5123, 3, "SCALAR"),
                    acc(4, 5121, 3, "VEC4"), acc(5, 5126, 3, "VEC4"), acc(6, 5126, 2, "MAT4"),
                    merge(acc(7, 5126, 2, "SCALAR"), D("min" => [0], "max" => [1])), acc(8, 5126, 2, "VEC3")]
    png = Diff3D._png_encode_bytes(reshape(Float64[1, 0, 0, 1, 0, 1, 0, 1, 0, 0, 1, 1, 1, 1, 1, 1], 2, 2, 4))
    return D(
        "asset" => D("version" => "2.0"),
        "extensionsUsed" => Any["KHR_lights_punctual", "KHR_materials_sheen", "KHR_texture_transform"],
        "scene" => 0,
        "scenes" => Any[D("nodes" => Any[0, 1, 2, 3, 4])],
        "nodes" => Any[D("name" => "Mesh", "mesh" => 0),
                       D("name" => "Cam", "camera" => 0),
                       D("name" => "Lamp", "extensions" => D("KHR_lights_punctual" => D("light" => 0))),
                       D("name" => "Skinned", "mesh" => 1, "skin" => 0),
                       D("name" => "Root", "children" => Any[5]),
                       D("name" => "Bone", "translation" => Any[0, 1, 0])],
        "meshes" => Any[D("primitives" => Any[D("attributes" => D("POSITION" => 0, "NORMAL" => 1, "TEXCOORD_0" => 2),
                                                "indices" => 3, "material" => 0, "targets" => Any[D("POSITION" => 1)])],
                          "weights" => Any[0.25], "extras" => D("targetNames" => Any["t"])),
                        D("primitives" => Any[D("attributes" => D("POSITION" => 0, "NORMAL" => 1, "JOINTS_0" => 4,
                                                                  "WEIGHTS_0" => 5), "indices" => 3)])],
        "materials" => Any[D("pbrMetallicRoughness" => D("baseColorTexture" => D("index" => 0,
                                 "extensions" => D("KHR_texture_transform" => D("offset" => Any[0.5, 0])))),
                             "extensions" => D("KHR_materials_sheen" => D("sheenColorFactor" => Any[0.5, 0.5, 0.5])))],
        "textures" => Any[D("source" => 0, "sampler" => 0)],
        "images" => Any[D("uri" => "data:image/png;base64," * base64encode(png))],
        "samplers" => Any[D("magFilter" => 9729)],
        "cameras" => Any[D("type" => "perspective", "perspective" => D("yfov" => 0.8, "znear" => 0.1))],
        "extensions" => D("KHR_lights_punctual" => D("lights" => Any[D("type" => "spot", "spot" => D())])),
        "skins" => Any[D("joints" => Any[4, 5], "inverseBindMatrices" => 6)],
        "animations" => Any[D("name" => "a", "channels" => Any[D("sampler" => 0, "target" => D("node" => 5, "path" => "translation"))],
                              "samplers" => Any[D("input" => 7, "output" => 8)])],
        "accessors" => accessors,
        "bufferViews" => views,
        "buffers" => Any[D("byteLength" => length(bin), "uri" => "data:application/octet-stream;base64," * base64encode(bin))],
    )
end

function _gr_write(dir, doc; name="m.gltf")
    path = joinpath(dir, name)
    write(path, _gr_json(doc))
    return path
end

# The same document as a GLB: buffer 0 moves to the BIN chunk.
function _gr_write_glb(dir, doc; name="m.glb")
    doc = deepcopy(doc)
    buffer = doc["buffers"][1]
    bin = if buffer isa AbstractDict && get(buffer, "uri", nothing) isa AbstractString
        b = base64decode(split(buffer["uri"], ',')[2])
        delete!(buffer, "uri")
        b
    else
        UInt8[]
    end
    json = Vector{UInt8}(codeunits(_gr_json(doc)))
    while length(json) % 4 != 0; push!(json, UInt8(' ')); end
    while length(bin) % 4 != 0; push!(bin, 0x00); end
    path = joinpath(dir, name)
    open(path, "w") do io
        write(io, UInt32(0x46546C67), UInt32(2), UInt32(12 + 8 + length(json) + 8 + length(bin)))
        write(io, UInt32(length(json)), UInt32(0x4E4F534A), json)
        write(io, UInt32(length(bin)), UInt32(0x004E4942), bin)
    end
    return path
end

_gr_err(f) = try
    f(); nothing
catch e
    e
end

# (JSON path, mutation, message). Each value has a JSON type the glTF 2.0
# schema does not allow there; release-2.1 raised a MethodError, TypeError or
# KeyError for most of them, or an error naming no JSON path.
const _GR_CASES = Any[
    ("buffers", d -> d["buffers"] = "b", "glTF buffers must be a JSON array"),
    ("buffers[0]", d -> d["buffers"][1] = 5, "glTF buffers[0] must be a JSON object"),
    ("buffers[0].uri", d -> d["buffers"][1]["uri"] = 5, "glTF buffers[0].uri must be a string"),
    ("bufferViews", d -> d["bufferViews"] = Dict{String,Any}(), "glTF bufferViews must be a JSON array"),
    ("bufferViews[0]", d -> d["bufferViews"][1] = "v", "glTF bufferViews[0] must be a JSON object"),
    ("accessors[0].type", d -> d["accessors"][1]["type"] = 3, "glTF accessors[0].type must be a string"),
    ("accessors[3].sparse", d -> d["accessors"][4]["sparse"] = 1, "glTF accessors[3].sparse must be a JSON object"),
    ("accessors[3].sparse.indices", d -> d["accessors"][4]["sparse"] = Dict{String,Any}(
         "count" => 1, "indices" => "i", "values" => Dict{String,Any}("bufferView" => 3)),
     "glTF accessors[3].sparse.indices must be a JSON object"),
    ("extensionsRequired", d -> d["extensionsRequired"] = "KHR_lights_punctual",
     "glTF extensionsRequired must be a JSON array"),
    ("extensionsRequired[0]", d -> d["extensionsRequired"] = Any[1], "glTF extensionsRequired[0] must be a string"),
    ("materials", d -> d["materials"] = Dict{String,Any}(), "glTF materials must be a JSON array"),
    ("materials[0]", d -> d["materials"][1] = Any[], "glTF materials[0] must be a JSON object"),
    ("materials[0].pbrMetallicRoughness", d -> d["materials"][1]["pbrMetallicRoughness"] = 1,
     "glTF materials[0].pbrMetallicRoughness must be a JSON object"),
    ("materials[0].pbrMetallicRoughness.baseColorTexture",
     d -> d["materials"][1]["pbrMetallicRoughness"]["baseColorTexture"] = "t",
     "glTF materials[0].pbrMetallicRoughness.baseColorTexture must be a JSON object"),
    ("materials[0].extensions", d -> d["materials"][1]["extensions"] = Any[],
     "glTF materials[0].extensions must be a JSON object"),
    ("materials[0].extensions.KHR_materials_sheen", d -> d["materials"][1]["extensions"]["KHR_materials_sheen"] = true,
     "glTF materials[0].extensions.KHR_materials_sheen must be a JSON object"),
    ("materials[0].extensions.KHR_materials_sheen.sheenColorTexture",
     d -> d["materials"][1]["extensions"]["KHR_materials_sheen"]["sheenColorTexture"] = 0,
     "glTF materials[0].extensions.KHR_materials_sheen.sheenColorTexture must be a JSON object"),
    ("materials[0].extensions.KHR_materials_emissive_strength",
     d -> d["materials"][1]["extensions"]["KHR_materials_emissive_strength"] = 2,
     "glTF materials[0].extensions.KHR_materials_emissive_strength must be a JSON object"),
    ("textureInfo.extensions", d -> d["materials"][1]["pbrMetallicRoughness"]["baseColorTexture"]["extensions"] = "x",
     "glTF textureInfo.extensions must be a JSON object"),
    ("textureInfo.extensions.KHR_texture_transform",
     d -> d["materials"][1]["pbrMetallicRoughness"]["baseColorTexture"]["extensions"]["KHR_texture_transform"] = Any[],
     "glTF textureInfo.extensions.KHR_texture_transform must be a JSON object"),
    ("textures", d -> d["textures"] = "t", "glTF textures must be a JSON array"),
    ("textures[0]", d -> d["textures"][1] = 0, "glTF textures[0] must be a JSON object"),
    ("textures[0].extensions", d -> (delete!(d["textures"][1], "source"); d["textures"][1]["extensions"] = 1),
     "glTF textures[0].extensions must be a JSON object"),
    ("textures[0].extensions.KHR_texture_basisu",
     d -> (delete!(d["textures"][1], "source");
           d["textures"][1]["extensions"] = Dict{String,Any}("KHR_texture_basisu" => "b")),
     "glTF textures[0].extensions.KHR_texture_basisu must be a JSON object"),
    ("images[0]", d -> d["images"][1] = "i", "glTF images[0] must be a JSON object"),
    ("images[0].uri", d -> d["images"][1]["uri"] = 1, "glTF images[0].uri must be a string"),
    ("images[0].mimeType", d -> d["images"][1]["mimeType"] = Any["image/png"], "glTF images[0].mimeType must be a string"),
    ("samplers[0]", d -> d["samplers"][1] = Any[], "glTF samplers[0] must be a JSON object"),
    ("cameras[0]", d -> d["cameras"][1] = 1, "glTF cameras[0] must be a JSON object"),
    ("cameras[0].type", d -> d["cameras"][1]["type"] = 1, "glTF cameras[0].type must be a string"),
    ("cameras[0].perspective", d -> d["cameras"][1]["perspective"] = "p", "glTF cameras[0].perspective must be a JSON object"),
    ("extensions", d -> d["extensions"] = 1, "glTF extensions must be a JSON object"),
    ("extensions.KHR_lights_punctual", d -> d["extensions"]["KHR_lights_punctual"] = Any[],
     "glTF extensions.KHR_lights_punctual must be a JSON object"),
    ("extensions.KHR_lights_punctual.lights", d -> d["extensions"]["KHR_lights_punctual"]["lights"] = Dict{String,Any}(),
     "glTF extensions.KHR_lights_punctual.lights must be a JSON array"),
    ("extensions.KHR_lights_punctual.lights[0]", d -> d["extensions"]["KHR_lights_punctual"]["lights"][1] = 2,
     "glTF extensions.KHR_lights_punctual.lights[0] must be a JSON object"),
    ("extensions.KHR_lights_punctual.lights[0].type", d -> d["extensions"]["KHR_lights_punctual"]["lights"][1]["type"] = nothing,
     "glTF extensions.KHR_lights_punctual.lights[0].type must be a string"),
    ("extensions.KHR_lights_punctual.lights[0].spot", d -> d["extensions"]["KHR_lights_punctual"]["lights"][1]["spot"] = 1,
     "glTF extensions.KHR_lights_punctual.lights[0].spot must be a JSON object"),
    ("nodes[2].extensions", d -> d["nodes"][3]["extensions"] = 1.5, "glTF nodes[2].extensions must be a JSON object"),
    ("nodes[2].extensions.KHR_lights_punctual", d -> d["nodes"][3]["extensions"]["KHR_lights_punctual"] = 0,
     "glTF nodes[2].extensions.KHR_lights_punctual must be a JSON object"),
    ("nodes[0].extensions.EXT_mesh_gpu_instancing",
     d -> d["nodes"][1]["extensions"] = Dict{String,Any}("EXT_mesh_gpu_instancing" => "i"),
     "glTF nodes[0].extensions.EXT_mesh_gpu_instancing must be a JSON object"),
    ("meshes", d -> d["meshes"] = Dict{String,Any}(), "glTF meshes must be a JSON array"),
    ("meshes[0]", d -> d["meshes"][1] = "m", "glTF meshes[0] must be a JSON object"),
    ("meshes[0].primitives", d -> d["meshes"][1]["primitives"] = "p", "glTF meshes[0].primitives must be a JSON array"),
    ("meshes[0].primitives[0]", d -> d["meshes"][1]["primitives"][1] = 1, "glTF meshes[0].primitives[0] must be a JSON object"),
    ("meshes[0].primitives[0].attributes", d -> d["meshes"][1]["primitives"][1]["attributes"] = Any[0],
     "glTF meshes[0].primitives[0].attributes must be a JSON object"),
    ("meshes[0].primitives[0].targets", d -> d["meshes"][1]["primitives"][1]["targets"] = 1,
     "glTF meshes[0].primitives[0].targets must be a JSON array"),
    ("meshes[0].primitives[0].targets[0]", d -> d["meshes"][1]["primitives"][1]["targets"][1] = "t",
     "glTF meshes[0].primitives[0].targets[0] must be a JSON object"),
    ("meshes[0].extras.targetNames[0]", d -> d["meshes"][1]["extras"]["targetNames"] = Any[1],
     "glTF meshes[0].extras.targetNames[0] must be a string"),
    ("skins", d -> d["skins"] = 0, "glTF skins must be a JSON array"),
    ("skins[0]", d -> d["skins"][1] = "s", "glTF skins[0] must be a JSON object"),
    ("skins[0].joints", d -> d["skins"][1]["joints"] = "j", "glTF skins[0].joints must be a JSON array"),
    ("animations", d -> d["animations"] = Dict{String,Any}(), "glTF animations must be a JSON array"),
    ("animations[0]", d -> d["animations"][1] = 1, "glTF animations[0] must be a JSON object"),
    ("animations[0].channels", d -> d["animations"][1]["channels"] = "c", "glTF animations[0].channels must be a JSON array"),
    ("animations[0].channels[0]", d -> d["animations"][1]["channels"][1] = Any[], "glTF animations[0].channels[0] must be a JSON object"),
    ("animations[0].channels[0].target", d -> d["animations"][1]["channels"][1]["target"] = "t",
     "glTF animations[0].channels[0].target must be a JSON object"),
    ("animations[0].channels[0].target.path", d -> d["animations"][1]["channels"][1]["target"]["path"] = 1,
     "glTF animations[0].channels[0].target.path must be a string"),
    ("animations[0].samplers", d -> d["animations"][1]["samplers"] = Dict{String,Any}(),
     "glTF animations[0].samplers must be a JSON array"),
    ("animations[0].samplers[0]", d -> d["animations"][1]["samplers"][1] = 0, "glTF animations[0].samplers[0] must be a JSON object"),
    ("animations[0].name", d -> d["animations"][1]["name"] = 1, "glTF animations[0].name must be a string"),
]

const _GR_CLIP_ONLY = ("animations[0].channels[0].target.path", "animations[0].samplers",
                       "animations[0].samplers[0]", "animations[0].name")

@testset "glTF: a wrongly typed JSON value is an ArgumentError naming its path" begin
    mktempdir() do dir
        # The unmutated document loads in both structures and both containers.
        for st in (:diff3d, :threejs)
            @test load_gltf_asset(_gr_write(dir, _gr_document()); structure=st) isa Diff3D.GLTFAsset
            @test load_glb_asset(_gr_write_glb(dir, _gr_document()); structure=st) isa Diff3D.GLTFAsset
        end
        for (where, mutate!, message) in _GR_CASES
            doc = Diff3D._json_parse(_gr_json(_gr_document()))
            mutate!(doc)
            gltf = _gr_write(dir, doc)
            glb = _gr_write_glb(dir, doc)
            for st in (:diff3d, :threejs), load in (load_gltf_asset, load_gltf, load_glb_asset)
                path = load === load_glb_asset ? glb : gltf
                # Only the asset loaders read animation samplers and names.
                load === load_gltf && where in _GR_CLIP_ONLY && continue
                err = _gr_err(() -> load(path; structure=st))
                ok = err isa ArgumentError && err.msg == message
                ok || println("$where $(nameof(load)) $st: ", err === nothing ? "loaded" : sprint(showerror, err))
                @test ok
            end
        end
        # GLB buffers are read before the document is built.
        doc = _gr_document()
        doc["buffers"] = Any[Dict{String,Any}("byteLength" => 0), "b"]
        err = _gr_err(() -> load_glb_asset(_gr_write_glb(dir, doc)))
        @test err isa ArgumentError && err.msg == "glTF buffers[1] must be a JSON object"
    end
end

@testset "glTF: mesh extras of any JSON type are application data" begin
    # glTF 2.0 §3.12 (extras: "any JSON value"); GLTFLoader.js:2488-2489 names
    # morph targets only from an object's array-valued `extras.targetNames`.
    mktempdir() do dir
        for (extras, names) in ((nothing, ["t"]), ("note", String[]), (Any[1, 2], String[]), (3, String[]),
                                (Dict{String,Any}("targetNames" => "t"), String[]),
                                (Dict{String,Any}("other" => 1), String[]))
            doc = Diff3D._json_parse(_gr_json(_gr_document()))
            extras === nothing || (doc["meshes"][1]["extras"] = extras)
            for st in (:diff3d, :threejs)
                asset = load_gltf_asset(_gr_write(dir, doc); structure=st)
                meshes = AbstractObject3D[]
                traverse(asset.scene, o -> (o isa Mesh && !(o isa SkinnedMesh) && push!(meshes, o)))
                mesh = only(meshes)
                @test mesh.morph_target_names == names
                @test mesh.morph_target_influences == [0.25]
            end
        end
    end
end

# A fixed-seed type-mutation fuzz of the document: every outcome is a load, an
# ArgumentError or the loader's ErrorException for a well-typed but invalid
# value (an index out of range, an unsupported enum, ...). xorshift64 keeps the
# mutants the same on every Julia version.
mutable struct _GRRng
    s::UInt64
end
function _gr_next!(r::_GRRng)
    x = r.s
    x ⊻= x << 13; x ⊻= x >> 7; x ⊻= x << 17
    r.s = x
    return x
end
_gr_pick(r::_GRRng, v) = v[Int(_gr_next!(r) % UInt64(length(v))) + 1]

function _gr_paths!(out, x, p)
    push!(out, copy(p))
    if x isa AbstractDict
        for k in sort!(collect(keys(x))); push!(p, k); _gr_paths!(out, x[k], p); pop!(p); end
    elseif x isa AbstractVector
        for i in eachindex(x); push!(p, i); _gr_paths!(out, x[i], p); pop!(p); end
    end
    return out
end

const _GR_VALUES = Any[-1, 0.5, 1e300, "x", "", Any[], Any[0], Any["x"], Dict{String,Any}(),
                       Dict{String,Any}("a" => 1), nothing, true]

@testset "glTF: fixed-seed type-mutation fuzz raises only ArgumentError or ErrorException" begin
    rng = _GRRng(0x9e3779b97f4a7c15)
    outcomes = Dict{String,Int}()
    mktempdir() do dir
        for case in 1:400
            doc = Diff3D._json_parse(_gr_json(_gr_document()))
            for _ in 1:(1 + Int(_gr_next!(rng) % 3))
                paths = filter(!isempty, _gr_paths!(Any[], doc, Any[]))
                p = _gr_pick(rng, paths)
                parent = doc
                for k in p[1:end-1]; parent = parent[k]; end
                if parent isa AbstractDict && _gr_next!(rng) % 5 == 0
                    delete!(parent, p[end])
                else
                    parent[p[end]] = deepcopy(_gr_pick(rng, _GR_VALUES))
                end
            end
            path = _gr_write(dir, doc)
            for st in (:diff3d, :threejs)
                err = _gr_err(() -> load_gltf_asset(path; structure=st))
                kind = err === nothing ? "ok" : string(nameof(typeof(err)))
                outcomes[kind] = get(outcomes, kind, 0) + 1
                kind in ("ok", "ArgumentError", "ErrorException") ||
                    println("mutant $case $st: ", sprint(showerror, err), "\n", _gr_json(doc))
            end
        end
    end
    @test sort!(collect(keys(outcomes))) ⊆ ["ArgumentError", "ErrorException", "ok"]
    @test sum(values(outcomes)) == 800
end
