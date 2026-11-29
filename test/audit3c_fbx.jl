using Test, Diff3D, SHA, Base64

# FBXLoader (three.js r186 examples/jsm/loaders/FBXLoader.js). No FBX tools
# exist on this machine, so a small FBX writer below emits binary and ASCII
# fixtures; three.js was run under Node on the same bytes for every oracle.

# A minimal FBX writer (binary 7.x and ASCII) for fixtures.
struct FName        # an object name: binary "name\0\1class", ASCII "class::name"
    class::String
    name::String
end
struct FRaw
    bytes::Vector{UInt8}
end
struct FZ           # a zlib-compressed array (stored DEFLATE blocks)
    data::AbstractVector
end
struct FNodeT
    name::String
    props::Vector{Any}
    children::Vector{FNodeT}
end
FNode(name, props...; children=FNodeT[]) = FNodeT(name, Any[props...], FNodeT[children...])

# P: "name", "type", "type2", "flag", values...
FP(name, type, type2, flag, values...) = FNodeT("P", Any[name, type, type2, flag, values...], FNodeT[])
P70(ps...) = FNodeT("Properties70", Any[], FNodeT[ps...])
FA(name, values) = FNodeT(name, Any[values], FNodeT[])            # array node
FC(kind, a, b) = FNodeT("C", Any[kind, Int64(a), Int64(b)], FNodeT[])
FC(kind, a, b, prop) = FNodeT("C", Any[kind, Int64(a), Int64(b), prop], FNodeT[])

function adler32(data)
    a = UInt32(1); b = UInt32(0)
    for x in data
        a = (a + x) % 65521; b = (b + a) % 65521
    end
    return (b << 16) | a
end
function zlib_stored(raw::Vector{UInt8})
    out = UInt8[0x78, 0x01]
    i = 1
    n = length(raw)
    while true
        chunk = min(65535, n - i + 1)
        final = i + chunk > n
        push!(out, final ? 0x01 : 0x00)
        append!(out, reinterpret(UInt8, [htol(UInt16(chunk))]))
        append!(out, reinterpret(UInt8, [htol(~UInt16(chunk))]))
        append!(out, raw[i:(i + chunk - 1)])
        i += chunk
        final && break
    end
    ad = adler32(raw)
    append!(out, UInt8[(ad >> 24) & 0xff, (ad >> 16) & 0xff, (ad >> 8) & 0xff, ad & 0xff])
    return out
end

le(x) = reinterpret(UInt8, [htol(x)])

function array_code(v::AbstractVector)
    T = eltype(v)
    T === Float64 ? 'd' : T === Float32 ? 'f' : T === Int32 ? 'i' : T === Int64 ? 'l' :
    T === Bool ? 'b' : error("array type $T")
end
array_bytes(v::AbstractVector{Bool}) = UInt8[x ? 0x01 : 0x00 for x in v]
array_bytes(v::AbstractVector) = Vector{UInt8}(reinterpret(UInt8, htol.(collect(v))))

function prop_bytes(p)
    if p isa FName
        s = Vector{UInt8}(codeunits(p.name)); append!(s, [0x00, 0x01]); append!(s, codeunits(p.class))
        return vcat(UInt8['S'], le(UInt32(length(s))), s)
    elseif p isa String
        s = Vector{UInt8}(codeunits(p))
        return vcat(UInt8['S'], le(UInt32(length(s))), s)
    elseif p isa FRaw
        return vcat(UInt8['R'], le(UInt32(length(p.bytes))), p.bytes)
    elseif p isa Bool
        return UInt8['C', p ? 0x01 : 0x00]
    elseif p isa Int16
        return vcat(UInt8['Y'], le(p))
    elseif p isa Int32
        return vcat(UInt8['I'], le(p))
    elseif p isa Int64
        return vcat(UInt8['L'], le(p))
    elseif p isa Float32
        return vcat(UInt8['F'], le(p))
    elseif p isa Float64
        return vcat(UInt8['D'], le(p))
    elseif p isa FZ
        raw = array_bytes(p.data)
        z = zlib_stored(raw)
        return vcat(UInt8[array_code(p.data)], le(UInt32(length(p.data))), le(UInt32(1)), le(UInt32(length(z))), z)
    elseif p isa AbstractVector
        raw = array_bytes(p)
        return vcat(UInt8[array_code(p)], le(UInt32(length(p))), le(UInt32(0)), le(UInt32(length(raw))), raw)
    end
    error("prop type $(typeof(p))")
end

function write_node!(out::Vector{UInt8}, node::FNodeT, wide::Bool)
    props = UInt8[]
    foreach(p -> append!(props, prop_bytes(p)), node.props)
    head = wide ? 25 : 13
    pos = length(out)
    append!(out, zeros(UInt8, head))   # placeholder
    append!(out, codeunits(node.name))
    append!(out, props)
    for c in node.children
        write_node!(out, c, wide)
    end
    if !isempty(node.children) || isempty(node.props)
        append!(out, zeros(UInt8, head))
    end
    hdr = UInt8[]
    push_h(x) = append!(hdr, wide ? le(UInt64(x)) : le(UInt32(x)))
    push_h(length(out)); push_h(length(node.props)); push_h(length(props))
    push!(hdr, UInt8(ncodeunits(node.name)))
    out[(pos + 1):(pos + head)] .= hdr
    return out
end

function fbx_binary(nodes::Vector{FNodeT}; version::Integer=7400)
    wide = version >= 7500
    out = Vector{UInt8}(codeunits("Kaydara FBX Binary  \0"))
    append!(out, UInt8[0x1a, 0x00])
    append!(out, le(UInt32(version)))
    for n in nodes
        write_node!(out, n, wide)
    end
    append!(out, zeros(UInt8, wide ? 25 : 13))
    # footer
    append!(out, UInt8[0xfa, 0xbc, 0xab, 0x09, 0xd0, 0xc8, 0xd4, 0x66, 0xb1, 0x76, 0xfb, 0x83, 0x1c, 0xf7, 0x26, 0x7e])
    pad = 16 - (length(out) % 16)
    append!(out, zeros(UInt8, pad == 0 ? 16 : pad))
    append!(out, zeros(UInt8, 4))
    append!(out, le(UInt32(version)))
    append!(out, zeros(UInt8, 120))
    append!(out, UInt8[0xf8, 0x5a, 0x8c, 0x6a, 0xde, 0xf5, 0xd9, 0x7e, 0xec, 0xe9, 0x0c, 0xe3, 0x75, 0x8f, 0x29, 0x0b])
    return out
end

# ASCII
fmtnum(x::Bool) = x ? "1" : "0"
fmtnum(x::Integer) = string(x)
fmtnum(x::AbstractFloat) = (y = Float64(x); isinteger(y) && abs(y) < 1e15 ? string(Int64(y)) : repr(y))
function ascii_prop(p)
    p isa FName && return "\"" * p.class * "::" * p.name * "\""
    p isa String && return "\"" * p * "\""
    p isa Bool && return p ? "Y" : "N"
    p isa Number && return fmtnum(p)
    p isa FRaw && return "\"" * base64encode(p.bytes) * "\""
    error("ascii prop $(typeof(p))")
end
function write_ascii!(io, node::FNodeT, depth::Int; wrap::Int=0)
    tabs = "\t"^depth
    if length(node.props) == 1 && (node.props[1] isa AbstractVector || node.props[1] isa FZ)
        v = node.props[1] isa FZ ? node.props[1].data : node.props[1]
        print(io, tabs, node.name, ": *", length(v), " {\n")
        items = [fmtnum(x) for x in v]
        if wrap > 0 && length(items) > wrap
            print(io, tabs, "\ta: ", join(items[1:wrap], ","), ",\n")
            rest = items[(wrap + 1):end]
            while !isempty(rest)
                k = min(wrap, length(rest))
                print(io, join(rest[1:k], ","), k < length(rest) ? ",\n" : "\n")
                rest = rest[(k + 1):end]
            end
        else
            print(io, tabs, "\ta: ", join(items, ","), "\n")
        end
        print(io, tabs, "}\n")
        return
    end
    if node.name == "P" || node.name == "C"
        parts = [ascii_prop(p) for p in node.props]
        # P: "a", "b", "c", "d",v1,v2 ; C: "OO",1,2 ; C: "OP",1,2, "prop"
        if node.name == "P"
            print(io, tabs, "P: ", join(parts[1:min(4, end)], ", "))
            length(parts) > 4 && print(io, ",", join(parts[5:end], ","))
        else
            print(io, tabs, "C: ", join(parts[1:min(3, end)], ","))
            length(parts) > 3 && print(io, ", ", join(parts[4:end], ", "))
        end
        print(io, "\n")
        return
    end
    pstr = join([ascii_prop(p) for p in node.props], ", ")
    if isempty(node.children) && !isempty(node.props)
        print(io, tabs, node.name, ": ", pstr, "\n")
    else
        print(io, tabs, node.name, ": ", pstr, " {\n")
        for c in node.children
            write_ascii!(io, c, depth + 1; wrap=wrap)
        end
        print(io, tabs, "}\n")
    end
end
function fbx_ascii(nodes::Vector{FNodeT}; version::Integer=7400, wrap::Int=0)
    io = IOBuffer()
    print(io, "; FBX 7.4.0 project file\n; ----------------------------------------------------\n\n")
    print(io, "FBXHeaderExtension:  {\n\tFBXHeaderVersion: 1003\n\tFBXVersion: ", version, "\n}\n\n")
    for n in nodes
        write_ascii!(io, n, 0; wrap=wrap)
    end
    return take!(io)
end

# JSON.stringify of a Diff3D FBX tree, byte for byte as three.js prints its
# FBXTree (Number::toString numbers, undefined members skipped, ArrayBuffer
# as {}), so a SHA-256 of three.js's output pins the whole tree.
function js_json_string(io, s::AbstractString)
    print(io, '"')
    for c in s
        if c == '"'
            print(io, "\\\"")
        elseif c == '\\'
            print(io, "\\\\")
        elseif c == '\b'
            print(io, "\\b")
        elseif c == '\f'
            print(io, "\\f")
        elseif c == '\n'
            print(io, "\\n")
        elseif c == '\r'
            print(io, "\\r")
        elseif c == '\t'
            print(io, "\\t")
        elseif c < ' '
            print(io, "\\u", string(UInt16(c); base=16, pad=4))
        else
            print(io, c)
        end
    end
    print(io, '"')
end
function js_json(io, v)
    D = Diff3D
    if v isa D._FBXObj
        print(io, '{')
        first = true
        for k in D._fbx_keys(v)
            x = v.vals[v.index[k]]
            x === D._JS_UNDEF && continue
            first || print(io, ',')
            first = false
            js_json_string(io, k)
            print(io, ':')
            js_json(io, x)
        end
        print(io, '}')
    elseif v isa D._FBXBuffer
        print(io, "{}")
    elseif v isa AbstractString
        js_json_string(io, v)
    elseif v isa Bool
        print(io, v ? "true" : "false")
    elseif v isa Real
        print(io, isfinite(v) ? D._fbx_js_number_string(Float64(v)) : "null")
    elseif v isa AbstractVector
        print(io, '[')
        for (i, x) in enumerate(v)
            i > 1 && print(io, ',')
            x === D._JS_UNDEF ? print(io, "null") : js_json(io, x)
        end
        print(io, ']')
    else
        error("unexpected tree value $(typeof(v))")
    end
end
js_json(v) = (io = IOBuffer(); js_json(io, v); String(take!(io)))


# ---- the Diff3D side of scene.mjs's dump of FBXLoader.parse's result ----
# A Group standing for a three.js multi-material Mesh dumps as that Mesh:
# its parts' geometries joined, one material per draw group.
function fbx_typename(o, st)
    haskey(st.multi_material, o) && return get_children(o)[1] isa SkinnedMesh ? "SkinnedMesh" : "Mesh"
    o isa Group ? "Group" : o isa Bone ? "Bone" : o isa PerspectiveCamera ? "PerspectiveCamera" :
    o isa PointLight ? "PointLight" : o isa DirectionalLight ? "DirectionalLight" : o isa SpotLight ? "SpotLight" :
    o isa AmbientLight ? "AmbientLight" : o isa SkinnedMesh ? "SkinnedMesh" : o isa Mesh ? "Mesh" :
    o isa LineObject ? "Line" : o isa Object3D ? "Object3D" : string(typeof(o))
end

# scene4.mjs's material dump: every parameter parseParameters sets, and for
# each map the texture's file (or "embedded"), wrapping, repeat, offset,
# colour space and mapping (three.js constants: RepeatWrapping 1000,
# ClampToEdgeWrapping 1001, UVMapping 300, EquirectangularReflectionMapping 303).
function fbx_tex_dump(t, st)
    t === nothing && return nothing
    mapping = 300.0
    if t isa CubeTexture
        mapping = 303.0
        url = st.texture_source[t]
        t = st.env_source[t]
    else
        url = st.texture_source[t]
    end
    wrap(w) = w === :repeat ? 1000.0 : 1001.0
    return Dict{String,Any}("url" => url, "wrapS" => wrap(t.wrap_s), "wrapT" => wrap(t.wrap_t),
                            "repeat" => [t.repeat.x, t.repeat.y], "offset" => [t.offset.x, t.offset.y],
                            "colorSpace" => t.colorspace === :srgb ? "srgb" : "", "mapping" => mapping)
end

const FBX_MAP_FIELDS = ("map" => :map, "bumpMap" => :bump_map, "aoMap" => :ao_map, "displacementMap" => :displacement_map,
                        "emissiveMap" => :emissive_map, "normalMap" => :normal_map, "envMap" => :envmap,
                        "specularMap" => :specular_map, "alphaMap" => :alpha_map)

function fbx_mat_dump(m, st)
    rgb(c) = [c.r, c.g, c.b]
    field(k) = hasproperty(m, k) ? getproperty(m, k) : nothing
    d = Dict{String,Any}("type" => string(nameof(typeof(m))), "color" => rgb(m.color),
                         "vertexColors" => hasproperty(m, :vertex_colors) ? m.vertex_colors : false,
                         "opacity" => m.opacity, "transparent" => hasproperty(m, :transparent) ? m.transparent : false)
    m isa LineBasicMaterial && (d["linewidth"] = m.linewidth)
    d["emissive"] = hasproperty(m, :emissive) ? rgb(m.emissive) : nothing
    d["specular"] = hasproperty(m, :specular) ? rgb(m.specular) : nothing
    d["emissiveIntensity"] = field(:emissive_intensity)
    d["reflectivity"] = field(:reflectivity)
    d["bumpScale"] = field(:bump_scale)
    d["displacementScale"] = field(:displacement_scale)
    d["shininess"] = field(:shininess)
    for (k, f) in FBX_MAP_FIELDS
        d[k] = fbx_tex_dump(field(f), st)
    end
    return d
end

function fbx_geo_dump(geos, multi::Bool)
    joined(f) = reduce(vcat, (collect(Float64, f(g)) for g in geos); init=Float64[])
    attrs = Dict{String,Any}("position" => Dict{String,Any}("itemSize" => 3, "array" => joined(g -> g.positions)))
    all(g -> !isempty(g.normals), geos) && (attrs["normal"] = Dict{String,Any}("itemSize" => 3, "array" => joined(g -> g.normals)))
    all(g -> !isempty(g.uvs), geos) && (attrs["uv"] = Dict{String,Any}("itemSize" => 2, "array" => joined(g -> g.uvs)))
    for (sym, name) in ((:uv2, "uv1"), (:uv3, "uv2"), (:uv4, "uv3"), (:color, "color"))
        has_attribute(geos[1], sym) || continue
        attrs[name] = Dict{String,Any}("itemSize" => get_attribute(geos[1], sym).item_size,
                                       "array" => joined(g -> get_attribute(g, sym).data))
    end
    groups = Any[]
    if multi
        start = 0
        for g in geos
            push!(groups, [start, g.n_vertices]); start += g.n_vertices
        end
    else
        for (s, c, m) in geos[1].groups
            push!(groups, [3(s - 1), 3c, m])
        end
    end
    morph = Any[]
    k = 1
    while has_attribute(geos[1], Diff3D._morph_position_symbol(k))
        push!(morph, joined(g -> get_attribute(g, Diff3D._morph_position_symbol(k)).data)); k += 1
    end
    return Dict{String,Any}("attributes" => attrs, "groups" => groups, "morph" => morph)
end

function fbx_obj_dump(o, asset, st, pw=Mat4())
    L = compute_local_matrix(o)
    W = pw * L
    d = Dict{String,Any}("type" => fbx_typename(o, st), "name" => o.name, "matrix" => collect(Float64, L.e),
                         "world" => collect(Float64, W.e))
    ud = Dict{String,Any}()
    for (k, v) in get(asset.user_data, o, Dict{String,Any}())
        ud[k] = v
    end
    d["userData"] = ud
    if o isa Diff3D.AbstractLight
        d["color"] = [o.color.r, o.color.g, o.color.b]
        d["intensity"] = o.intensity
        for k in (:distance, :decay, :angle, :penumbra)
            hasproperty(o, k) && (d[string(k)] = getproperty(o, k))
        end
        d["castShadow"] = hasproperty(o, :cast_shadow) ? o.cast_shadow : false
        hasproperty(o, :target) && (d["target"] = [o.target.x, o.target.y, o.target.z])
    end
    if o isa PerspectiveCamera
        d["fov"] = rad2deg(o.fov); d["aspect"] = o.aspect; d["near"] = o.near; d["far"] = o.far
    end
    kids = get_children(o)
    kids_all = kids
    nparts = get(st.multi_material, o, 0)
    if nparts > 0
        parts = kids[1:nparts]
        d["geometry"] = fbx_geo_dump([p.geometry for p in parts], true)
        d["material"] = Any[fbx_mat_dump(p.material, st) for p in parts]
        d["morphNames"] = parts[1].morph_target_names
        d["morphTargetInfluences"] = parts[1].morph_target_influences
        kids = kids[(nparts + 1):end]
    elseif o isa Mesh || o isa SkinnedMesh || o isa LineObject
        d["geometry"] = fbx_geo_dump([o.geometry], false)
        d["material"] = fbx_mat_dump(o.material, st)
        d["morphNames"] = o.morph_target_names
        d["morphTargetInfluences"] = o.morph_target_influences
    end
    skinned = nparts > 0 ? kids_all[1:nparts] : (o isa SkinnedMesh ? [o] : [])
    if !isempty(skinned) && all(p -> p isa SkinnedMesh, skinned)
        attrs = d["geometry"]["attributes"]
        attrs["skinIndex"] = Dict{String,Any}("itemSize" => 4, "array" => Float64[x - 1 for p in skinned for i in p.skin_indices for x in i])
        attrs["skinWeight"] = Dict{String,Any}("itemSize" => 4, "array" => Float64[x for p in skinned for w in p.skin_weights for x in w])
        sm = skinned[1]
        d["bindMatrix"] = collect(Float64, sm.bind_matrix.e)
        d["skeleton"] = Dict{String,Any}("bones" => Any[b.name for b in sm.skeleton.bones],
                                         "boneInverses" => Any[collect(Float64, m.e) for m in sm.skeleton.bind_inverses])
    end
    d["children"] = Any[fbx_obj_dump(c, asset, st, W) for c in kids]
    return d
end

# scene.mjs's clip dump: each track's three.js name ("node.property"), value
# type, Float32 times and values and interpolation (InterpolateLinear 2301).
function fbx_track_dump(t)
    name = t.target.name
    if t isa QuaternionKeyframeTrack
        prop, type = "quaternion", "quaternion"
        values = Float64[x for q in t.values for x in (q.x, q.y, q.z, q.w)]
    elseif t isa NumberKeyframeTrack
        prop, type = "morphTargetInfluences[$(t.component - 1)]", "number"
        values = Float64.(t.values)
    else
        prop, type = string(t.property), "vector"
        values = Float64[x for v in t.values for x in (v.x, v.y, v.z)]
    end
    return Dict{String,Any}("name" => "$name.$prop", "type" => type, "times" => Float64.(t.times),
                            "values" => values, "interpolation" => 2301.0)
end
fbx_anim_dump(asset) = Any[Dict{String,Any}("name" => c.name, "duration" => c.duration,
                                            "tracks" => Any[fbx_track_dump(t) for t in c.tracks]) for c in asset.animations]

function fbx_dump_asset(bytes; base="/base/")
    asset, st = Diff3D._fbx_build_state(Diff3D._fbx_parse_tree(Vector{UInt8}(bytes)), base)
    return Dict{String,Any}("scene" => fbx_obj_dump(asset.scene, asset, st), "animations" => fbx_anim_dump(asset))
end


# ---- stage 1 fixtures: every property type and tree shape the readers distinguish ----
function fbx_sample_nodes()
    FNodeT[
        FNode("FBXHeaderExtension"; children=[FNode("FBXHeaderVersion", Int32(1003)), FNode("FBXVersion", Int32(7400)),
              FNode("Creator", "fixture writer ü")]),
        FNode("GlobalSettings"; children=[FNode("Version", Int32(1000)),
              P70(FP("UpAxis", "int", "Integer", "", Int32(1)), FP("UnitScaleFactor", "double", "Number", "", 2.5),
                  FP("AmbientColor", "ColorRGB", "Color", "", 0.1, 0.2, 0.3))]),
        FNode("Objects"; children=[
            FNode("Model", Int64(1001), FName("Model", "Cube"), "Mesh"; children=[
                FNode("Version", Int32(232)),
                P70(FP("Lcl Translation", "Lcl Translation", "", "A", 1.0, 2.0, 3.0),
                    FP("Lcl Rotation", "Lcl Rotation", "", "A", 10.0, 20.0, 30.0),
                    FP("RotationOrder", "enum", "", "", Int32(4)),
                    FP("Vec", "Vector", "", "A", 1.0, 2.0),
                    FP("Name", "KString", "", "", "hello"),
                    FP("Flag", "bool", "", "", Int32(1)),
                    FP("Big", "ULongLong", "", "", Int64(123456789012)),
                    FP("Single", "double", "Number", ""),
                ),
                FNode("Shading", true), FNode("Culling", "CullingOff"),
                FNode("Short", Int16(-7)), FNode("Flt", Float32(0.1)),
                FNode("Raw", FRaw(UInt8[1, 2, 3, 250])),
                FNode("Multi", Int32(1), Int32(2), "x"),
            ]),
            FNode("Model", Int64(5000000000), FName("Model", "Big"), "Null"),
            FNode("Model", Int64(7), FName("Model", "Seven"), "LimbNode"),
            FNode("Geometry", Int64(2001), FName("Geometry", "CubeGeo"), "Mesh"; children=[
                FA("Vertices", Float64[0, 0, 0, 1, 0, 0, 1, 1, 0, 0, 1, 0]),
                FA("PolygonVertexIndex", Int32[0, 1, 2, -4]),
                FA("Edges", FZ(Int32[0, 1, 2, 3])),
                FA("Floats", Float32[0.5, -1.25]),
                FA("Longs", Int64[-1, 2^40]),
                FA("Bools", Bool[true, false, true]),
                FA("ZFloats", FZ(Float64[1.5, 2.5, 3.5])),
                FNode("LayerElementNormal", Int32(0); children=[FNode("Version", Int32(101)),
                      FNode("Name", ""), FNode("MappingInformationType", "ByPolygonVertex"),
                      FNode("ReferenceInformationType", "Direct"),
                      FA("Normals", Float64[0, 0, 1, 0, 0, 1, 0, 0, 1, 0, 0, 1])]),
                FNode("LayerElementNormal", Int32(1); children=[FNode("Version", Int32(101))]),
                FNode("LayerElementUV", Int32(0); children=[FA("UV", Float64[0, 0, 1, 0, 1, 1, 0, 1]),
                      FA("UVIndex", Int32[0, 1, 2, 3]), FNode("MappingInformationType", "ByPolygonVertex"),
                      FNode("ReferenceInformationType", "IndexToDirect")]),
                FNode("Layer", Int32(0); children=[FNode("Version", Int32(100)),
                      FNode("LayerElement"; children=[FNode("Type", "LayerElementNormal"), FNode("TypedIndex", Int32(0))])]),
            ]),
            FNode("Pose", Int64(3001), FName("Pose", "BindPose"), "BindPose"; children=[
                FNode("Type", "BindPose"), FNode("Version", Int32(100)), FNode("NbPoseNodes", Int32(2)),
                FNode("PoseNode"; children=[FNode("Node", Int64(1001)), FA("Matrix", Float64[1,0,0,0, 0,1,0,0, 0,0,1,0, 1,2,3,1])]),
                FNode("PoseNode"; children=[FNode("Node", Int64(7)), FA("Matrix", Float64[2,0,0,0, 0,2,0,0, 0,0,2,0, 0,0,0,1])]),
            ]),
            FNode("Material", Int64(4001), FName("Material", "Mat"), ""; children=[
                FNode("ShadingModel", "phong"),
                P70(FP("DiffuseColor", "Color", "", "A", 0.8, 0.5, 0.2))]),
            FNode("Video", Int64(6001), FName("Video", "Img"), "Clip"; children=[
                FNode("Type", "Clip"), FNode("RelativeFilename", "tex\\img.png"),
                FNode("Content", FRaw(UInt8[0x89, 0x50, 0x4e, 0x47]))]),
        ]),
        FNode("Connections"; children=[FC("OO", 1001, 0), FC("OO", 2001, 1001), FC("OP", 6001, 4001, "DiffuseColor"),
              FNode("C", "OO")]),
        FNode("Takes"; children=[FNode("Current", "")]),
    ]
end

# ASCII tokenizer corner cases: comments, wrong indentation (ignored), the
# nbsp and tab separators, quoted names with "::", string and missing ids,
# PoseNode lists with Node, array continuation lines, base64 Content.
const FBX_ASCII_EDGES = """
; FBX 7.3.0 project file
  ; indented comment
FBXHeaderExtension:  {
\tFBXVersion: 7300
\tCreationTimeStamp:  {
\t\tVersion: 1000
\t}
}
Objects:  {
\tModel: 12, "Model::A::B", "Mesh" {
\t\tProperties70:  {
\t\t\tP: "Lcl Scaling", "Lcl Scaling", "", "A",1,2,3
\t\t\tP: "Number of things", "Number", "", "A+",2.5
\t\t\tP: "Str", "KString", "", "", "a,b"
\t\t\tP: "Vec", "Vector", "", "A",1,2,3
\t\t\tP: "Nan", "double", "Number", "", "x"
\t\t}
\t\tShading: Y
\t\t\tWrong: indent ignored
\t\tName: "quoted"
\t\tEmpty: value with nbsp
\t\tTabbed:\tvalue
\t}
\tModel: 13, "Model::C" {
\t}
\tModel: "str", "Model::D", "Null" {
\t}
\tModel: , "Model::E", "Null" {
\t}
\tPose: 99, "Pose::P", "BindPose" {
\t\tNbPoseNodes: 2
\t\tPoseNode:  {
\t\t\tNode: 12
\t\t\tMatrix: *16 {
\t\t\t\ta: 1,0,0,0,0,1,0,0,0,0,1,0,0,0,0,1
\t\t\t}
\t\t}
\t\tPoseNode:  {
\t\t\tNode: 13
\t\t\tMatrix: *16 {
\t\t\t\ta: 1,0,0,0,0,1,
0,0,0,0,1,0,
0,0,0,1
\t\t\t}
\t\t}
\t}
\tVideo: 77, "Video::V", "Clip" {
\t\tContent: ,
\t\t "iVBORw0KGgo="
\t}
\tGeometry: 5, "Geometry::G", "Mesh" {
\t\tVertices: *3 {
\t\t\ta: 1.5e2,-0.25,.5
\t\t}
\t\tPolygonVertexIndex: *3 {
\t\t\ta: 0,1,-3
\t\t}
\t}
}
Connections:  {
\t;Model::A, Model::RootNode
\tC: "OO",12,0
\tC: "OP",77,12, "DiffuseColor"
\tC: "OO",13,12
}
"""

fbx_dups_nodes() = FNodeT[FNode("Objects"; children=[
    FNode("Thing", "a", "b"), FNode("Thing", "c", "d"), FNode("Map", Int64(1), "x"), FNode("Map", Int64(1), "y"),
    FNode("Map", Int64(2), "z"), FNode("Dbl", 1.5, "f"), FNode("Neg", Int64(-3), "n"), FNode("Neg", Int64(4), "m"),
    FNode("Prop70Num"; children=[P70(FP("0", "int", "", "", Int32(5)), FP("b", "int", "", "", Int32(6)))]),
    FNode("Single", Int32(5))])]

fbx_tree_sha(bytes) = bytes2hex(sha256(js_json(Diff3D._fbx_parse_tree(Vector{UInt8}(bytes)))))


# ---- stage 2 fixtures: models, transforms, cameras, lights, global settings ----
FModel(id, name, type, props...; children=FNodeT[]) =
    FNode("Model", Int64(id), FName("Model", name), type;
          children=FNodeT[FNode("Version", Int32(232)), P70(props...), children...])
FAttr(id, name, type, props...) =
    FNode("NodeAttribute", Int64(id), FName("NodeAttribute", name), type;
          children=FNodeT[FNode("TypeFlags", type), P70(props...)])
FV(name, x, y, z) = FP(name, name, "", "A", Float64(x), Float64(y), Float64(z))   # "Lcl Translation" etc.
FD(name, x) = FP(name, "double", "Number", "", Float64(x))
FI(name, x) = FP(name, "int", "Integer", "", Int32(x))
FE(name, x) = FP(name, "enum", "", "", Int32(x))
FCol(name, r, g, b) = FP(name, "Color", "", "A", Float64(r), Float64(g), Float64(b))
FV3(name, x, y, z) = FP(name, "Vector3D", "Vector", "", Float64(x), Float64(y), Float64(z))

function fbx_file(objects::Vector{FNodeT}, conns::Vector{FNodeT}; globals=FNodeT[], extra=FNodeT[])
    FNodeT[FNode("FBXHeaderExtension"; children=[FNode("FBXHeaderVersion", Int32(1003)), FNode("FBXVersion", Int32(7400))]),
           FNode("GlobalSettings"; children=[FNode("Version", Int32(1000)), P70(globals...)]),
           FNode("Objects"; children=objects), FNode("Connections"; children=conns), extra...]
end

# Every transform property of generateTransform on a three-level hierarchy,
# with each RotationOrder and InheritType (a fixed 64-bit LCG picks the values). Uniform scales keep every local
# matrix free of shear (see the shear test below).
function fbx_transform_scene(seed::Int; uniform::Bool=true)
    rng = Ref(UInt64(seed))
    unit() = (rng[] = rng[] * 0x5851f42d4c957f2d + 0x14057b7ef767814f; Float64(rng[] >> 11) / 2.0^53)
    r(a) = round(a * (2 * unit() - 1); digits=3)
    objects = FNodeT[]
    conns = FNodeT[]
    for i in 1:9
        props = FNodeT[FV("Lcl Translation", r(5), r(5), r(5)), FV("Lcl Rotation", r(170), r(170), r(170)),
                       (u = 0.5 + unit(); uniform ? FV("Lcl Scaling", u, u, u) : FV("Lcl Scaling", u, 0.5 + unit(), 0.5 + unit())),
                       FE("RotationOrder", (i + seed) % 7), FE("InheritType", (i + 2seed) % 3)]
        if isodd(i + seed)
            append!(props, [FV3("PreRotation", r(90), r(90), r(90)), FV3("PostRotation", r(90), r(90), r(90)),
                            FV3("RotationOffset", r(2), r(2), r(2)), FV3("RotationPivot", r(2), r(2), r(2)),
                            FV3("ScalingOffset", r(2), r(2), r(2)), FV3("ScalingPivot", r(2), r(2), r(2))])
        end
        push!(objects, FModel(100 + i, "Node $i.x", i % 4 == 0 ? "LimbNode" : "Null", props...))
        push!(conns, FC("OO", 100 + i, i <= 3 ? 0 : 100 + (i - 1) ÷ 3))
    end
    return fbx_file(objects, conns)
end

function fbx_camera_light_scene()
    objects = FNodeT[
        FModel(1, "Cam", "Camera", FV("Lcl Translation", 1, 2, 3), FV("Lcl Rotation", 10, 20, 30), FP("LookAtProperty", "object", "", "")),
        FAttr(11, "CamAttr", "Camera", FD("NearPlane", 10), FD("FarPlane", 4000), FD("AspectWidth", 1920), FD("AspectHeight", 1080),
              FP("FieldOfView", "FieldOfView", "", "A", 60.0), FD("FocalLength", 35)),
        FModel(2, "Target", "Null", FV("Lcl Translation", 4, 0, -2)),
        FModel(3, "Cam2", "Camera", FV("Lcl Translation", -1, 0, 0)),
        FAttr(13, "Cam2Attr", "Camera", FP("FieldOfView", "FieldOfView", "", "A", 30.0)),
        FModel(4, "OrthoCam", "Camera"),
        FAttr(14, "OrthoAttr", "Camera", FE("CameraProjectionType", 1)),
        FModel(5, "Point", "Light", FV("Lcl Translation", 0, 5, 0)),
        FAttr(15, "PointAttr", "Light", FCol("Color", 1, 0.5, 0.25), FD("Intensity", 150), FD("FarAttenuationEnd", 20), FE("CastShadows", 1)),
        FModel(6, "Sun", "Light", FV("Lcl Rotation", -45, 30, 0), FP("LookAtProperty", "object", "", "")),
        FAttr(16, "SunAttr", "Light", FE("LightType", 1), FD("Intensity", 80), FE("CastLightOnObject", 1)),
        FModel(7, "Spot", "Light", FV("Lcl Translation", 2, 4, 1)),
        FAttr(17, "SpotAttr", "Light", FE("LightType", 2), FD("OuterAngle", 50), FD("InnerAngle", 30),
              FD("FarAttenuationEnd", 9), FE("EnableFarAttenuation", 0)),
        FModel(8, "Spot2", "Light"),
        FAttr(18, "Spot2Attr", "Light", FE("LightType", 2), FD("InnerAngle", 40), FE("CastLightOnObject", 0)),
        FModel(9, "Odd", "Light"),
        FAttr(19, "OddAttr", "Light", FE("LightType", 5), FD("Intensity", 50)),
        FModel(10, "Bare", "Light"),
        FModel(20, "Group[1]: a.b/c", "Null", FV("Lcl Scaling", 2, 2, 2)),
        FModel(21, "Bone A", "LimbNode", FV("Lcl Translation", 0, 1, 0)),
        FModel(22, "Bone B", "LimbNode", FV("Lcl Translation", 0, 1, 0), FV("Lcl Rotation", 0, 0, 45)),
        FModel(23, "Root", "Root"),
        FNode("Pose", Int64(30), FName("Pose", "BindPose"), "BindPose"; children=[
            FNode("Type", "BindPose"), FNode("NbPoseNodes", Int32(2)),
            FNode("PoseNode"; children=[FNode("Node", Int64(21)), FA("Matrix", Float64[1,0,0,0, 0,1,0,0, 0,0,1,0, 3,4,5,1])]),
            FNode("PoseNode"; children=[FNode("Node", Int64(22)), FA("Matrix", Float64[0,1,0,0, -1,0,0,0, 0,0,1,0, 3,6,5,1])])]),
    ]
    conns = FNodeT[FC("OO", 1, 0), FC("OO", 11, 1), FC("OP", 2, 1, "LookAtProperty"), FC("OO", 2, 0),
                   FC("OO", 3, 20), FC("OO", 13, 3), FC("OO", 4, 0), FC("OO", 14, 4),
                   FC("OO", 5, 20), FC("OO", 15, 5), FC("OO", 6, 0), FC("OO", 16, 6), FC("OP", 2, 6, "LookAtProperty"),
                   FC("OO", 7, 0), FC("OO", 17, 7), FC("OO", 8, 0), FC("OO", 18, 8), FC("OO", 9, 0), FC("OO", 19, 9),
                   FC("OO", 10, 0), FC("OO", 20, 0), FC("OO", 21, 20), FC("OO", 22, 21), FC("OO", 23, 0)]
    return fbx_file(objects, conns;
                    globals=FNodeT[FI("UpAxis", 2), FD("UnitScaleFactor", 2.54), FP("AmbientColor", "ColorRGB", "Color", "", 0.2, 0.4, 0.6)])
end

# A single top-level Null: three.js returns that group itself.
fbx_single_group_scene(up) = fbx_file(FNodeT[FModel(1, "Only", "Null", FV("Lcl Rotation", 0, 90, 0)), FModel(2, "Kid", "Null")],
                                      FNodeT[FC("OO", 1, 0), FC("OO", 2, 1)];
                                      globals=FNodeT[FI("UpAxis", up), FD("UnitScaleFactor", 100)])

# three.js r186 output (scene.mjs) for the fixtures above.
const FBX_SCENE_ORACLE = Dict{String,Vector{Pair{String,Any}}}(
    "transform_1.fbx" => Pair{String,Any}[
        "\$.animations#" => 0.0,
        "\$.scene.children#" => 3.0,
        "\$.scene.children[0].children#" => 3.0,
        "\$.scene.children[0].children[0].children#" => 0.0,
        "\$.scene.children[0].children[0].matrix" => Float64[-0.6902563370082809, -0.08638005774256084, 0.36975697589677853, 0.0, 0.0024170410490281556, 0.7661336609757116, 0.18349092024552507, 0.0, -0.3797050085428245, 0.16190505095386676, -0.6710040293047042, 0.0, 1.9947090728795187, -7.063485324450224, 4.984778233232582, 1.0],
        "\$.scene.children[0].children[0].name" => "Node_4x",
        "\$.scene.children[0].children[0].type" => "Bone",
        "\$.scene.children[0].children[0].userData.originalName" => "Node 4.x",
        "\$.scene.children[0].children[1].children#" => 0.0,
        "\$.scene.children[0].children[1].matrix" => Float64[0.4742302623865728, 0.6116604856381744, -0.6347704202982556, 0.0, 0.3347485885671836, 0.5418460581011274, 0.772206325869283, 0.0, 0.8154786438828612, -0.5781268697864955, 0.05215632024815272, 0.0, 1.5939999999999994, -4.112, 0.31600000000000006, 1.0],
        "\$.scene.children[0].children[1].name" => "Node_5x",
        "\$.scene.children[0].children[1].type" => "Group",
        "\$.scene.children[0].children[1].userData.originalName" => "Node 5.x",
        "\$.scene.children[0].children[2].children#" => 0.0,
        "\$.scene.children[0].children[2].matrix" => Float64[-0.12558373986345897, 0.8070397770474588, 0.0844357338519969, 0.0, -0.6240423601775619, -0.15066879973714545, 0.5119413209497905, 0.0, 0.5186653329382592, 0.014127337151286985, 0.6363965441130934, 0.0, -5.730665528381885, -1.3507532983479358, 7.009870877392498, 1.0],
        "\$.scene.children[0].children[2].name" => "Node_6x",
        "\$.scene.children[0].children[2].type" => "Group",
        "\$.scene.children[0].children[2].userData.originalName" => "Node 6.x",
        "\$.scene.children[0].matrix" => Float64[-0.19119535757936953, -0.6642473980922885, -0.7956126414236483, 0.0, -0.003200662815767399, 0.8094112179086745, -0.674998505114292, 0.0, 1.0364428767776015, -0.1200359124454588, -0.14885324560032057, 0.0, -0.768, 0.094, 1.484, 1.0],
        "\$.scene.children[0].name" => "Node_1x",
        "\$.scene.children[0].type" => "Group",
        "\$.scene.children[0].userData.originalName" => "Node 1.x",
        "\$.scene.children[1].children#" => 3.0,
        "\$.scene.children[1].children[0].children#" => 0.0,
        "\$.scene.children[1].children[0].matrix" => Float64[-0.2462505565907573, -1.1894758892884907, 0.09985683153902561, 0.0, 0.9470054170252434, -0.2567490252810983, -0.7229967446447951, 0.0, 0.726639537961228, -0.0684884037153529, 0.976098322431165, 0.0, -1.3629999999999995, 3.596000000000001, 2.0329999999999995, 1.0],
        "\$.scene.children[1].children[0].name" => "Node_7x",
        "\$.scene.children[1].children[0].type" => "Group",
        "\$.scene.children[1].children[0].userData.originalName" => "Node 7.x",
        "\$.scene.children[1].children[1].children#" => 0.0,
        "\$.scene.children[1].children[1].matrix" => Float64[0.11637628772606665, 0.665503629509479, 0.40988631678504, 0.0, 0.6860253818446788, 0.11160152840138739, -0.37597817522581434, 0.0, -0.37452776805299587, 0.41121202790164196, -0.5613189227070978, 0.0, 2.901577860482349, 0.7360730162209679, 0.4972219404996272, 1.0],
        "\$.scene.children[1].children[1].name" => "Node_8x",
        "\$.scene.children[1].children[1].type" => "Bone",
        "\$.scene.children[1].children[1].userData.originalName" => "Node 8.x",
        "\$.scene.children[1].children[2].children#" => 0.0,
        "\$.scene.children[1].children[2].matrix" => Float64[-0.1753830657162591, 1.1932817160562654, -0.4861410217181511, 0.0, -1.1249673068592194, 0.09741294630811222, 0.6449595669504223, 0.0, 0.6282538542414757, 0.5075460871967928, 1.0191700695238963, 0.0, -3.4139999999999997, -1.4439999999999982, 3.548000000000001, 1.0],
        "\$.scene.children[1].children[2].name" => "Node_9x",
        "\$.scene.children[1].children[2].type" => "Group",
        "\$.scene.children[1].children[2].userData.originalName" => "Node 9.x",
        "\$.scene.children[1].matrix" => Float64[0.15813467346021798, 0.7637755007077749, 0.24333131757154386, 0.0, 0.35833590868414505, -0.28921462383390917, 0.6749222165931453, 0.0, 0.7170484796302299, -0.02390829191062805, -0.3909470449827929, 0.0, -2.3083905551858686, 5.513623216403699, -3.233026152188593, 1.0],
        "\$.scene.children[1].name" => "Node_2x",
        "\$.scene.children[1].type" => "Group",
        "\$.scene.children[1].userData.originalName" => "Node 2.x",
        "\$.scene.children[2].children#" => 0.0,
        "\$.scene.children[2].matrix" => Float64[0.5136149866429076, -0.03792560433835578, 0.04970763495774699, 0.0, 0.04895107189631791, -0.01199065312857851, -0.5149461833429471, 0.0, 0.03889721066765146, 0.515875399408459, -0.008314699583012123, 0.0, -1.792, 0.472, 0.394, 1.0],
        "\$.scene.children[2].name" => "Node_3x",
        "\$.scene.children[2].type" => "Group",
        "\$.scene.children[2].userData.originalName" => "Node 3.x",
        "\$.scene.matrix" => Float64[1.0, 0.0, 0.0, 0.0, 0.0, 1.0, 0.0, 0.0, 0.0, 0.0, 1.0, 0.0, 0.0, 0.0, 0.0, 1.0],
        "\$.scene.name" => "",
        "\$.scene.type" => "Group",
    ],
    "transform_2.fbx" => Pair{String,Any}[
        "\$.animations#" => 0.0,
        "\$.scene.children#" => 3.0,
        "\$.scene.children[0].children#" => 3.0,
        "\$.scene.children[0].children[0].children#" => 0.0,
        "\$.scene.children[0].children[0].matrix" => Float64[-0.6444111052246285, -0.8892384070221865, 0.33723751194992735, 0.0, 0.9452306142911263, -0.5539055811207271, 0.3456406364079465, 0.0, -0.10494365057664698, 0.47136336218072183, 1.0423738137173697, 0.0, 2.1329999999999996, -3.66, 1.876, 1.0],
        "\$.scene.children[0].children[0].name" => "Node_4x",
        "\$.scene.children[0].children[0].type" => "Bone",
        "\$.scene.children[0].children[0].userData.originalName" => "Node 4.x",
        "\$.scene.children[0].children[1].children#" => 0.0,
        "\$.scene.children[0].children[1].matrix" => Float64[-0.316543042077175, 0.24290905964306772, -0.6821873127192901, 0.0, -0.5453292672141958, -0.569811709904142, 0.05014423152333027, 0.0, -0.47644551756887643, 0.4908091710418186, 0.3958407063315825, 0.0, -1.6943193220456774, 3.452840899275892, -3.144704203676143, 1.0],
        "\$.scene.children[0].children[1].name" => "Node_5x",
        "\$.scene.children[0].children[1].type" => "Group",
        "\$.scene.children[0].children[1].userData.originalName" => "Node 5.x",
        "\$.scene.children[0].children[2].children#" => 0.0,
        "\$.scene.children[0].children[2].matrix" => Float64[0.13029038695019696, 0.5561136604207537, -0.01203392371027882, 0.0, 0.33643791589631133, -0.06894368059558784, 0.456551312791176, 0.0, 0.44296359599156737, -0.11120777471665576, -0.3432184246611116, 0.0, -3.1959999999999997, 3.3049999999999993, 4.6, 1.0],
        "\$.scene.children[0].children[2].name" => "Node_6x",
        "\$.scene.children[0].children[2].type" => "Group",
        "\$.scene.children[0].children[2].userData.originalName" => "Node 6.x",
        "\$.scene.children[0].matrix" => Float64[-0.3417940445333088, -0.3435763861665087, 0.21147016122006373, 0.0, -0.07476721423579155, 0.32630106974232354, 0.4092981879468193, 0.0, -0.39645204740686724, 0.2346708542829566, -0.25950509696945384, 0.0, 0.7462447934823835, 1.0831246500054128, -1.0764999647900075, 1.0],
        "\$.scene.children[0].name" => "Node_1x",
        "\$.scene.children[0].type" => "Group",
        "\$.scene.children[0].userData.originalName" => "Node 1.x",
        "\$.scene.children[1].children#" => 3.0,
        "\$.scene.children[1].children[0].children#" => 0.0,
        "\$.scene.children[1].children[0].matrix" => Float64[1.5183918893578083, -0.5763129754640711, 1.1948149790931477, 0.0, 1.326120883342132, 0.6135760527707756, -1.3893024292252951, 0.0, 0.033509442214018116, 1.8321084005590849, 0.8411238526546027, 0.0, 2.8600562910920297, 2.9363499018331805, 4.491001983627784, 1.0],
        "\$.scene.children[1].children[0].name" => "Node_7x",
        "\$.scene.children[1].children[0].type" => "Group",
        "\$.scene.children[1].children[0].userData.originalName" => "Node 7.x",
        "\$.scene.children[1].children[1].children#" => 0.0,
        "\$.scene.children[1].children[1].matrix" => Float64[-0.25457171972828607, -0.31472739396165755, -0.8584252732529106, 0.0, 0.8559025396656951, 0.23132489357188313, -0.3386350232365489, 0.0, 0.32152468779713306, -0.8649794817559016, 0.2217801028787197, 0.0, 3.583000000000002, 0.5120000000000013, -0.9979999999999998, 1.0],
        "\$.scene.children[1].children[1].name" => "Node_8x",
        "\$.scene.children[1].children[1].type" => "Bone",
        "\$.scene.children[1].children[1].userData.originalName" => "Node 8.x",
        "\$.scene.children[1].children[2].children#" => 0.0,
        "\$.scene.children[1].children[2].matrix" => Float64[-1.238201100438456, 0.7626314594229004, -0.13498451844666715, 0.0, 0.7706879343788073, 1.1880958636878358, -0.3569843900502788, 0.0, -0.07660072404820639, -0.3738863517636592, -1.409720132965738, 0.0, -1.5702610983944414, 8.344564863133145, -1.2112647145693596, 1.0],
        "\$.scene.children[1].children[2].name" => "Node_9x",
        "\$.scene.children[1].children[2].type" => "Group",
        "\$.scene.children[1].children[2].userData.originalName" => "Node 9.x",
        "\$.scene.children[1].matrix" => Float64[0.511062924392133, 0.3568770616030815, 0.3747561736035546, 0.0, -0.3876225222489115, -0.0849674528544517, 0.6095228064982351, 0.0, 0.3428588732960244, -0.6280191352957673, 0.13049328774003574, 0.0, -3.767, -4.97, 1.752, 1.0],
        "\$.scene.children[1].name" => "Node_2x",
        "\$.scene.children[1].type" => "Group",
        "\$.scene.children[1].userData.originalName" => "Node 2.x",
        "\$.scene.children[2].children#" => 0.0,
        "\$.scene.children[2].matrix" => Float64[0.2778839534449594, 0.11906563613996791, 0.9820670188919317, 0.0, -0.6487364407748775, -0.7481754855671366, 0.2742739872718966, 0.0, 0.7468422093825745, -0.6941963439646348, -0.1271609106509977, 0.0, 4.706339603434785, 1.651224925193584, -3.0629996440545897, 1.0],
        "\$.scene.children[2].name" => "Node_3x",
        "\$.scene.children[2].type" => "Group",
        "\$.scene.children[2].userData.originalName" => "Node 3.x",
        "\$.scene.matrix" => Float64[1.0, 0.0, 0.0, 0.0, 0.0, 1.0, 0.0, 0.0, 0.0, 0.0, 1.0, 0.0, 0.0, 0.0, 0.0, 1.0],
        "\$.scene.name" => "",
        "\$.scene.type" => "Group",
    ],
    "transform_ascii.fbx" => Pair{String,Any}[
        "\$.animations#" => 0.0,
        "\$.scene.children#" => 3.0,
        "\$.scene.children[0].children#" => 3.0,
        "\$.scene.children[0].children[0].children#" => 0.0,
        "\$.scene.children[0].children[0].matrix" => Float64[-0.33382888229353963, 0.8405846570350942, 0.117759931862508, 0.0, -0.6935361015234438, -0.3430813446662577, 0.4829022226849652, 0.0, 0.48934409476229845, 0.08720272442767467, 0.7647416110177879, 0.0, 3.4824533172670034, -2.1378175988133727, 4.519320490093964, 1.0],
        "\$.scene.children[0].children[0].name" => "Node_4x",
        "\$.scene.children[0].children[0].type" => "Bone",
        "\$.scene.children[0].children[0].userData.originalName" => "Node 4.x",
        "\$.scene.children[0].children[1].children#" => 0.0,
        "\$.scene.children[0].children[1].matrix" => Float64[0.0347272146134442, -0.5753236587501748, -0.03710382013379845, 0.0, 0.27326829188822493, -0.016303635249920265, 0.508565253774918, 0.0, -0.5076400756783301, -0.04813381743605054, 0.27122808557623457, 0.0, 4.158000000000001, 3.4950000000000006, 3.221000000000001, 1.0],
        "\$.scene.children[0].children[1].name" => "Node_5x",
        "\$.scene.children[0].children[1].type" => "Group",
        "\$.scene.children[0].children[1].userData.originalName" => "Node 5.x",
        "\$.scene.children[0].children[2].children#" => 0.0,
        "\$.scene.children[0].children[2].matrix" => Float64[0.5108203745839038, -0.05684271673580305, -0.28344531249174054, 0.0, -0.28723434050558355, -0.034716439032628575, -0.5106867897299705, 0.0, 0.03269209772666224, 0.5831581853360833, -0.058030615464971, 0.0, -4.461551800312693, -0.8213225486806919, -5.831905608267188, 1.0],
        "\$.scene.children[0].children[2].name" => "Node_6x",
        "\$.scene.children[0].children[2].type" => "Group",
        "\$.scene.children[0].children[2].userData.originalName" => "Node 6.x",
        "\$.scene.children[0].matrix" => Float64[0.9145800893033184, -0.4014732179481685, -0.0977043307017512, 0.0, 0.1093761053852084, 0.46407859002256147, -0.8830920396940716, 0.0, 0.39845168908952877, 0.7941246364838547, 0.4666754052965377, 0.0, -3.868, -1.752, 2.344, 1.0],
        "\$.scene.children[0].name" => "Node_1x",
        "\$.scene.children[0].type" => "Group",
        "\$.scene.children[0].userData.originalName" => "Node 1.x",
        "\$.scene.children[1].children#" => 3.0,
        "\$.scene.children[1].children[0].children#" => 0.0,
        "\$.scene.children[1].children[0].matrix" => Float64[0.023368998170986463, 0.6966278263784683, -0.15522744342140501, 0.0, -0.7024647402310855, -0.005014557117240046, -0.1282581018900617, 0.0, -0.12621084108747535, 0.1568965375130343, 0.6851177255478532, 0.0, -1.854999999999999, -2.027, -3.075, 1.0],
        "\$.scene.children[1].children[0].name" => "Node_7x",
        "\$.scene.children[1].children[0].type" => "Group",
        "\$.scene.children[1].children[0].userData.originalName" => "Node 7.x",
        "\$.scene.children[1].children[1].children#" => 0.0,
        "\$.scene.children[1].children[1].matrix" => Float64[-0.12475561841518279, -0.6630898916837074, -0.38077386660519624, 0.0, 0.725297793311552, 0.01954204921818132, -0.2716654663340278, 0.0, 0.24211578420246785, -0.4002134557058027, 0.6176164207505984, 0.0, -1.8075577411030328, 1.3813749583898143, -3.3360094128159994, 1.0],
        "\$.scene.children[1].children[1].name" => "Node_8x",
        "\$.scene.children[1].children[1].type" => "Bone",
        "\$.scene.children[1].children[1].userData.originalName" => "Node 8.x",
        "\$.scene.children[1].children[2].children#" => 0.0,
        "\$.scene.children[1].children[2].matrix" => Float64[-0.06510390705532844, 0.7564994292361361, -0.4005189412714441, 0.0, -0.026907035298544824, 0.3996685861848681, 0.7592669887029848, 0.0, 0.8555599454177609, 0.07013531384442552, -0.00659886462733682, 0.0, 1.065, 1.311, -0.671, 1.0],
        "\$.scene.children[1].children[2].name" => "Node_9x",
        "\$.scene.children[1].children[2].type" => "Group",
        "\$.scene.children[1].children[2].userData.originalName" => "Node 9.x",
        "\$.scene.children[1].matrix" => Float64[1.094921800354042, -0.23603963374649248, -0.5694851618689238, 0.0, 0.6086343590031598, 0.22949517665875166, 1.0750711549054652, 0.0, -0.0979401619810052, -1.2126413576856845, 0.3143095122326787, 0.0, -1.2455574436864023, -1.5559190748978775, 4.361873094550855, 1.0],
        "\$.scene.children[1].name" => "Node_2x",
        "\$.scene.children[1].type" => "Group",
        "\$.scene.children[1].userData.originalName" => "Node 2.x",
        "\$.scene.children[2].children#" => 0.0,
        "\$.scene.children[2].matrix" => Float64[-0.5057931149237392, 0.12100078394275311, 0.13652388206422847, 0.0, 0.16635717916040504, 0.1407884228729233, 0.49153895483435994, 0.0, 0.07486821108081239, 0.5046226961434663, -0.16987442626647725, 0.0, 1.423, -2.163, -2.295, 1.0],
        "\$.scene.children[2].name" => "Node_3x",
        "\$.scene.children[2].type" => "Group",
        "\$.scene.children[2].userData.originalName" => "Node 3.x",
        "\$.scene.matrix" => Float64[1.0, 0.0, 0.0, 0.0, 0.0, 1.0, 0.0, 0.0, 0.0, 0.0, 1.0, 0.0, 0.0, 0.0, 0.0, 1.0],
        "\$.scene.name" => "",
        "\$.scene.type" => "Group",
    ],
    "transform_shear.fbx" => Pair{String,Any}[
        "\$.animations#" => 0.0,
        "\$.scene.children#" => 3.0,
        "\$.scene.children[0].children#" => 3.0,
        "\$.scene.children[0].children[0].children#" => 0.0,
        "\$.scene.children[0].children[0].matrix" => Float64[1.0010596008797574, -0.49201542913801033, -0.814527131498383, 0.0, 0.9787932549645058, 0.18406244965527405, 1.0917608335125164, 0.0, -0.10948085302210274, -0.5343919398185593, 0.1882469160792406, 0.0, 2.0173181557970454, 5.948704141162461, -0.10438240754644101, 1.0],
        "\$.scene.children[0].children[0].name" => "Node_4x",
        "\$.scene.children[0].children[0].type" => "Bone",
        "\$.scene.children[0].children[0].userData.originalName" => "Node 4.x",
        "\$.scene.children[0].children[1].children#" => 0.0,
        "\$.scene.children[0].children[1].matrix" => Float64[-0.440754829619999, -0.6042703113002842, 0.5494056317656315, 0.0, 0.4782462179357621, -0.06583374439841151, 0.3099855420429279, 0.0, -0.3389924711363225, 0.8776902080500866, 0.6890004606286115, 0.0, 1.706, -3.0500000000000007, 0.973000000000001, 1.0],
        "\$.scene.children[0].children[1].name" => "Node_5x",
        "\$.scene.children[0].children[1].type" => "Group",
        "\$.scene.children[0].children[1].userData.originalName" => "Node 5.x",
        "\$.scene.children[0].children[2].children#" => 0.0,
        "\$.scene.children[0].children[2].matrix" => Float64[-0.24320200590790605, 0.021692064717257164, 0.6802868379695453, 0.0, -0.3745544950373121, -0.731894617382226, -0.11119145435668834, 0.0, 1.1402369382077033, -0.6476656876134106, 0.4326529924973667, 0.0, 0.10773312086917608, -3.721422232789135, -3.7002778992021623, 1.0],
        "\$.scene.children[0].children[2].name" => "Node_6x",
        "\$.scene.children[0].children[2].type" => "Group",
        "\$.scene.children[0].children[2].userData.originalName" => "Node 6.x",
        "\$.scene.children[0].matrix" => Float64[0.9145800893033184, -0.4014732179481684, -0.09770433070175123, 0.0, 0.10727418347719767, 0.45516021656273015, -0.8661213265891788, 0.0, 0.41830541563911305, 0.8336936327028566, 0.4899285276646351, 0.0, -3.868, -1.752, 2.344, 1.0],
        "\$.scene.children[0].name" => "Node_1x",
        "\$.scene.children[0].type" => "Group",
        "\$.scene.children[0].userData.originalName" => "Node 1.x",
        "\$.scene.children[1].children#" => 3.0,
        "\$.scene.children[1].children[0].children#" => 0.0,
        "\$.scene.children[1].children[0].matrix" => Float64[0.3103331585532623, 0.686012482564873, 0.26793433885511997, 0.0, -0.3885285500309715, 0.43987819986237175, -0.6762427114372098, 0.0, -0.433237935493871, 0.07875872217030908, 0.3001430527749614, 0.0, -1.1820000000000004, -0.2649999999999999, -3.8610000000000007, 1.0],
        "\$.scene.children[1].children[0].name" => "Node_7x",
        "\$.scene.children[1].children[0].type" => "Group",
        "\$.scene.children[1].children[0].userData.originalName" => "Node 7.x",
        "\$.scene.children[1].children[1].children#" => 0.0,
        "\$.scene.children[1].children[1].matrix" => Float64[0.2786560419884359, 0.08391073891492731, -0.5590682134411933, 0.0, 0.40228145712722435, 0.31372943872935966, 0.1298903077387595, 0.0, 0.6379568365915725, -1.256663199583244, 0.3087674107126099, 0.0, 3.9074949304706017, 6.79212950971466, 5.1433428243826, 1.0],
        "\$.scene.children[1].children[1].name" => "Node_8x",
        "\$.scene.children[1].children[1].type" => "Bone",
        "\$.scene.children[1].children[1].userData.originalName" => "Node 8.x",
        "\$.scene.children[1].children[2].children#" => 0.0,
        "\$.scene.children[1].children[2].matrix" => Float64[0.652974000236576, -0.1503752215778279, 1.159487230109328, 0.0, 0.5927966257370322, -0.9696549429960001, -0.43422460167244253, 0.0, 0.7287776160347538, 0.5434988211129369, -0.25045153211473564, 0.0, -0.12800000000000056, 4.139000000000001, 4.575, 1.0],
        "\$.scene.children[1].children[2].name" => "Node_9x",
        "\$.scene.children[1].children[2].type" => "Group",
        "\$.scene.children[1].children[2].userData.originalName" => "Node 9.x",
        "\$.scene.children[1].matrix" => Float64[0.45219866131800995, -0.2213956782660192, -1.257293547754658, 0.0, 0.7036603661555402, 0.012262606529620596, 0.25091943569705044, 0.0, -0.05025259512894944, -1.2498083701004077, 0.2020037532280575, 0.0, 0.04927661253021798, 4.5418735296078045, 3.2679350169163106, 1.0],
        "\$.scene.children[1].name" => "Node_2x",
        "\$.scene.children[1].type" => "Group",
        "\$.scene.children[1].userData.originalName" => "Node 2.x",
        "\$.scene.children[2].children#" => 0.0,
        "\$.scene.children[2].matrix" => Float64[-0.35986613869711215, 0.973836930526767, -0.086085429345625, 0.0, -0.7320440457924537, -0.17400142702607482, 1.0918090230558737, 0.0, 0.924811817876911, 0.4022297662654283, 0.684177839075808, 0.0, -4.861, -0.396, -4.623, 1.0],
        "\$.scene.children[2].name" => "Node_3x",
        "\$.scene.children[2].type" => "Group",
        "\$.scene.children[2].userData.originalName" => "Node 3.x",
        "\$.scene.matrix" => Float64[1.0, 0.0, 0.0, 0.0, 0.0, 1.0, 0.0, 0.0, 0.0, 0.0, 1.0, 0.0, 0.0, 0.0, 0.0, 1.0],
        "\$.scene.name" => "",
        "\$.scene.type" => "Group",
    ],
    "camlight.fbx" => Pair{String,Any}[
        "\$.animations#" => 0.0,
        "\$.scene.children#" => 10.0,
        "\$.scene.children[0].aspect" => 1.7777777777777777,
        "\$.scene.children[0].children#" => 0.0,
        "\$.scene.children[0].far" => 4.0,
        "\$.scene.children[0].fov" => 31.41727565803149,
        "\$.scene.children[0].matrix" => Float64[0.7025020303029255, 0.22624666958077577, 0.6747616926914827, 0.0, -0.44096961052988237, 0.8825641192593856, 0.16317591116653485, 0.0, -0.5586024525629937, -0.4121808097176678, 0.7197709914209494, 0.0, 1.0, 2.0, 3.0, 1.0],
        "\$.scene.children[0].name" => "Cam",
        "\$.scene.children[0].near" => 0.01,
        "\$.scene.children[0].type" => "PerspectiveCamera",
        "\$.scene.children[0].userData.originalName" => "Cam",
        "\$.scene.children[1].children#" => 0.0,
        "\$.scene.children[1].matrix" => Float64[1.0, 0.0, 0.0, 0.0, 0.0, 1.0, 0.0, 0.0, 0.0, 0.0, 1.0, 0.0, 0.0, 0.0, 0.0, 1.0],
        "\$.scene.children[1].name" => "OrthoCam",
        "\$.scene.children[1].type" => "Object3D",
        "\$.scene.children[1].userData.originalName" => "OrthoCam",
        "\$.scene.children[2].castShadow" => false,
        "\$.scene.children[2].children#" => 1.0,
        "\$.scene.children[2].children[0].children#" => 0.0,
        "\$.scene.children[2].children[0].matrix" => Float64[0.9999999999999998, 5.5511151231257815e-17, -7.703719777548942e-34, 0.0, -5.551115123125783e-17, 1.0, -2.7755575615628914e-17, 0.0, -7.703719777548943e-34, 2.7755575615628914e-17, 1.0, 0.0, 4.0, 0.0, -1.9999999999999998, 1.0],
        "\$.scene.children[2].children[0].name" => "Target",
        "\$.scene.children[2].children[0].type" => "Group",
        "\$.scene.children[2].children[0].userData.originalName" => "Target",
        "\$.scene.children[2].color" => Float64[1.0, 1.0, 1.0],
        "\$.scene.children[2].intensity" => 0.8,
        "\$.scene.children[2].matrix" => Float64[0.8660254037844386, -2.7755575615628914e-17, -0.4999999999999999, 0.0, -0.35355339059327373, 0.7071067811865476, -0.6123724356957945, 0.0, 0.35355339059327373, 0.7071067811865475, 0.6123724356957946, 0.0, -0.3535533905932737, 0.7071067811865476, -0.6123724356957945, 1.0],
        "\$.scene.children[2].name" => "Sun",
        "\$.scene.children[2].target" => Float64[4.0, -2.0, -4.440892098500626e-16],
        "\$.scene.children[2].type" => "DirectionalLight",
        "\$.scene.children[2].userData.originalName" => "Sun",
        "\$.scene.children[3].angle" => 0.8726646259971648,
        "\$.scene.children[3].castShadow" => false,
        "\$.scene.children[3].children#" => 0.0,
        "\$.scene.children[3].color" => Float64[1.0, 1.0, 1.0],
        "\$.scene.children[3].decay" => 1.0,
        "\$.scene.children[3].distance" => 0.0,
        "\$.scene.children[3].intensity" => 1.0,
        "\$.scene.children[3].matrix" => Float64[1.0, 0.0, 0.0, 0.0, 0.0, 1.0, 0.0, 0.0, 0.0, 0.0, 1.0, 0.0, 2.0, 5.0, 1.0, 1.0],
        "\$.scene.children[3].name" => "Spot",
        "\$.scene.children[3].penumbra" => 0.4,
        "\$.scene.children[3].target" => Float64[0.0, 0.0, 0.0],
        "\$.scene.children[3].type" => "SpotLight",
        "\$.scene.children[3].userData.originalName" => "Spot",
        "\$.scene.children[4].angle" => 0.6981317007977318,
        "\$.scene.children[4].castShadow" => false,
        "\$.scene.children[4].children#" => 0.0,
        "\$.scene.children[4].color" => Float64[1.0, 1.0, 1.0],
        "\$.scene.children[4].decay" => 1.0,
        "\$.scene.children[4].distance" => 0.0,
        "\$.scene.children[4].intensity" => 0.0,
        "\$.scene.children[4].matrix" => Float64[1.0, 0.0, 0.0, 0.0, 0.0, 1.0, 0.0, 0.0, 0.0, 0.0, 1.0, 0.0, 0.0, 1.0, 0.0, 1.0],
        "\$.scene.children[4].name" => "Spot2",
        "\$.scene.children[4].penumbra" => 0.0,
        "\$.scene.children[4].target" => Float64[0.0, 0.0, 0.0],
        "\$.scene.children[4].type" => "SpotLight",
        "\$.scene.children[4].userData.originalName" => "Spot2",
        "\$.scene.children[5].castShadow" => false,
        "\$.scene.children[5].children#" => 0.0,
        "\$.scene.children[5].color" => Float64[1.0, 1.0, 1.0],
        "\$.scene.children[5].decay" => 2.0,
        "\$.scene.children[5].distance" => 0.0,
        "\$.scene.children[5].intensity" => 0.5,
        "\$.scene.children[5].matrix" => Float64[1.0, 0.0, 0.0, 0.0, 0.0, 1.0, 0.0, 0.0, 0.0, 0.0, 1.0, 0.0, 0.0, 0.0, 0.0, 1.0],
        "\$.scene.children[5].name" => "Odd",
        "\$.scene.children[5].type" => "PointLight",
        "\$.scene.children[5].userData.originalName" => "Odd",
        "\$.scene.children[6].children#" => 0.0,
        "\$.scene.children[6].matrix" => Float64[1.0, 0.0, 0.0, 0.0, 0.0, 1.0, 0.0, 0.0, 0.0, 0.0, 1.0, 0.0, 0.0, 0.0, 0.0, 1.0],
        "\$.scene.children[6].name" => "Bare",
        "\$.scene.children[6].type" => "Object3D",
        "\$.scene.children[6].userData.originalName" => "Bare",
        "\$.scene.children[7].children#" => 3.0,
        "\$.scene.children[7].children[0].aspect" => 1.0,
        "\$.scene.children[7].children[0].children#" => 0.0,
        "\$.scene.children[7].children[0].far" => 1000.0,
        "\$.scene.children[7].children[0].fov" => 30.0,
        "\$.scene.children[7].children[0].matrix" => Float64[1.0, 0.0, 0.0, 0.0, 0.0, 1.0, 0.0, 0.0, 0.0, 0.0, 1.0, 0.0, -1.0, 0.0, 0.0, 1.0],
        "\$.scene.children[7].children[0].name" => "Cam2",
        "\$.scene.children[7].children[0].near" => 1.0,
        "\$.scene.children[7].children[0].type" => "PerspectiveCamera",
        "\$.scene.children[7].children[0].userData.originalName" => "Cam2",
        "\$.scene.children[7].children[1].castShadow" => true,
        "\$.scene.children[7].children[1].children#" => 0.0,
        "\$.scene.children[7].children[1].color" => Float64[1.0, 0.2140411404715882, 0.050876088164650994],
        "\$.scene.children[7].children[1].decay" => 1.0,
        "\$.scene.children[7].children[1].distance" => 20.0,
        "\$.scene.children[7].children[1].intensity" => 1.5,
        "\$.scene.children[7].children[1].matrix" => Float64[1.0, 0.0, 0.0, 0.0, 0.0, 1.0, 0.0, 0.0, 0.0, 0.0, 1.0, 0.0, 0.0, 5.0, 0.0, 1.0],
        "\$.scene.children[7].children[1].name" => "Point",
        "\$.scene.children[7].children[1].type" => "PointLight",
        "\$.scene.children[7].children[1].userData.originalName" => "Point",
        "\$.scene.children[7].children[2].children#" => 1.0,
        "\$.scene.children[7].children[2].children[0].children#" => 0.0,
        "\$.scene.children[7].children[2].children[0].matrix" => Float64[2.220446049250313e-16, 1.0, 0.0, 0.0, -1.0, 2.220446049250313e-16, 0.0, 0.0, 0.0, 0.0, 1.0, 0.0, 0.0, 2.0, 0.0, 1.0],
        "\$.scene.children[7].children[2].children[0].name" => "Bone_B",
        "\$.scene.children[7].children[2].children[0].type" => "Bone",
        "\$.scene.children[7].children[2].children[0].userData.originalName" => "Bone B",
        "\$.scene.children[7].children[2].matrix" => Float64[0.5, 0.0, 0.0, 0.0, 0.0, 0.5, 0.0, 0.0, 0.0, 0.0, 0.5, 0.0, 1.5, 2.0, 2.5, 1.0],
        "\$.scene.children[7].children[2].name" => "Bone_A",
        "\$.scene.children[7].children[2].type" => "Bone",
        "\$.scene.children[7].children[2].userData.originalName" => "Bone A",
        "\$.scene.children[7].matrix" => Float64[2.0, 0.0, 0.0, 0.0, 0.0, 2.0, 0.0, 0.0, 0.0, 0.0, 2.0, 0.0, 0.0, 0.0, 0.0, 1.0],
        "\$.scene.children[7].name" => "Group1_abc",
        "\$.scene.children[7].type" => "Group",
        "\$.scene.children[7].userData.originalName" => "Group[1]: a.b/c",
        "\$.scene.children[8].children#" => 0.0,
        "\$.scene.children[8].matrix" => Float64[1.0, 0.0, 0.0, 0.0, 0.0, 1.0, 0.0, 0.0, 0.0, 0.0, 1.0, 0.0, 0.0, 0.0, 0.0, 1.0],
        "\$.scene.children[8].name" => "Root",
        "\$.scene.children[8].type" => "Bone",
        "\$.scene.children[8].userData.originalName" => "Root",
        "\$.scene.children[9].castShadow" => false,
        "\$.scene.children[9].children#" => 0.0,
        "\$.scene.children[9].color" => Float64[0.033104766565152086, 0.13286832154414627, 0.31854677811435356],
        "\$.scene.children[9].intensity" => 1.0,
        "\$.scene.children[9].matrix" => Float64[1.0, 0.0, 0.0, 0.0, 0.0, 1.0, 0.0, 0.0, 0.0, 0.0, 1.0, 0.0, 0.0, 0.0, 0.0, 1.0],
        "\$.scene.children[9].name" => "",
        "\$.scene.children[9].type" => "AmbientLight",
        "\$.scene.matrix" => Float64[1.0, 0.0, 0.0, 0.0, 0.0, 2.220446049250313e-16, -1.0, 0.0, 0.0, 1.0, 2.220446049250313e-16, 0.0, 0.0, 0.0, 0.0, 1.0],
        "\$.scene.name" => "",
        "\$.scene.type" => "Group",
        "\$.scene.userData.unitScaleFactor" => 2.54,
    ],
    "single_up1.fbx" => Pair{String,Any}[
        "\$.animations#" => 0.0,
        "\$.scene.children#" => 1.0,
        "\$.scene.children[0].children#" => 0.0,
        "\$.scene.children[0].matrix" => Float64[1.0, 0.0, 0.0, 0.0, 0.0, 1.0, 0.0, 0.0, 0.0, 0.0, 1.0, 0.0, 0.0, 0.0, 0.0, 1.0],
        "\$.scene.children[0].name" => "Kid",
        "\$.scene.children[0].type" => "Group",
        "\$.scene.children[0].userData.originalName" => "Kid",
        "\$.scene.matrix" => Float64[2.220446049250313e-16, 0.0, -1.0, 0.0, 0.0, 1.0, 0.0, 0.0, 1.0, 0.0, 2.220446049250313e-16, 0.0, 0.0, 0.0, 0.0, 1.0],
        "\$.scene.name" => "Only",
        "\$.scene.type" => "Group",
        "\$.scene.userData.originalName" => "Only",
        "\$.scene.userData.unitScaleFactor" => 100.0,
    ],
    "single_up2.fbx" => Pair{String,Any}[
        "\$.animations#" => 0.0,
        "\$.scene.children#" => 1.0,
        "\$.scene.children[0].children#" => 0.0,
        "\$.scene.children[0].matrix" => Float64[1.0, 0.0, 0.0, 0.0, 0.0, 1.0, 0.0, 0.0, 0.0, 0.0, 1.0, 0.0, 0.0, 0.0, 0.0, 1.0],
        "\$.scene.children[0].name" => "Kid",
        "\$.scene.children[0].type" => "Group",
        "\$.scene.children[0].userData.originalName" => "Kid",
        "\$.scene.matrix" => Float64[1.0, 0.0, 0.0, 0.0, 0.0, 2.220446049250313e-16, -1.0, 0.0, 0.0, 1.0, 2.220446049250313e-16, 0.0, 0.0, 0.0, 0.0, 1.0],
        "\$.scene.name" => "Only",
        "\$.scene.type" => "Group",
        "\$.scene.userData.originalName" => "Only",
        "\$.scene.userData.unitScaleFactor" => 100.0,
    ],
    "twoparents.fbx" => Pair{String,Any}[
        "\$.animations#" => 0.0,
        "\$.scene.children#" => 2.0,
        "\$.scene.children[0].children#" => 0.0,
        "\$.scene.children[0].matrix" => Float64[1.0, 0.0, 0.0, 0.0, 0.0, 1.0, 0.0, 0.0, 0.0, 0.0, 1.0, 0.0, 0.0, 0.0, 0.0, 1.0],
        "\$.scene.children[0].name" => "A",
        "\$.scene.children[0].type" => "Group",
        "\$.scene.children[0].userData.originalName" => "A",
        "\$.scene.children[1].children#" => 1.0,
        "\$.scene.children[1].children[0].children#" => 0.0,
        "\$.scene.children[1].children[0].matrix" => Float64[1.0, 0.0, 0.0, 0.0, 0.0, 1.0, 0.0, 0.0, 0.0, 0.0, 1.0, 0.0, 0.0, 0.0, 0.0, 1.0],
        "\$.scene.children[1].children[0].name" => "C",
        "\$.scene.children[1].children[0].type" => "Group",
        "\$.scene.children[1].children[0].userData.originalName" => "C",
        "\$.scene.children[1].matrix" => Float64[1.0, 0.0, 0.0, 0.0, 0.0, 1.0, 0.0, 0.0, 0.0, 0.0, 1.0, 0.0, 0.0, 0.0, 0.0, 1.0],
        "\$.scene.children[1].name" => "B",
        "\$.scene.children[1].type" => "Group",
        "\$.scene.children[1].userData.originalName" => "B",
        "\$.scene.matrix" => Float64[1.0, 0.0, 0.0, 0.0, 0.0, 1.0, 0.0, 0.0, 0.0, 0.0, 1.0, 0.0, 0.0, 0.0, 0.0, 1.0],
        "\$.scene.name" => "",
        "\$.scene.type" => "Group",
    ],
    "zeroscale.fbx" => Pair{String,Any}[
        "\$.animations#" => 0.0,
        "\$.scene.children#" => 0.0,
        "\$.scene.matrix" => Float64[1.0, 0.0, 0.0, 0.0, 0.0, 1.0, 0.0, 0.0, 0.0, 0.0, 1.0, 0.0, 0.0, 0.0, 0.0, 1.0],
        "\$.scene.name" => "A",
        "\$.scene.type" => "Group",
        "\$.scene.userData.originalName" => "A",
    ],
    "inf_scale_parent.fbx" => Pair{String,Any}[
        "\$.animations#" => 0.0,
        "\$.scene.children#" => 1.0,
        "\$.scene.children[0].children#" => 0.0,
        "\$.scene.children[0].matrix" => Float64[1.0, 0.0, 0.0, 0.0, 0.0, 1.0, 0.0, 0.0, 0.0, 0.0, 1.0, 0.0, 1.0, 2.0, 3.0, 1.0],
        "\$.scene.children[0].name" => "B",
        "\$.scene.children[0].type" => "Group",
        "\$.scene.children[0].userData.originalName" => "B",
        "\$.scene.matrix" => Float64[1.0, 0.0, 0.0, 0.0, 0.0, 1.0, 0.0, 0.0, 0.0, 0.0, 1.0, 0.0, 0.0, 0.0, 0.0, 1.0],
        "\$.scene.name" => "A",
        "\$.scene.type" => "Group",
        "\$.scene.userData.originalName" => "A",
    ],
    "upaxis_string.fbx" => Pair{String,Any}[
        "\$.animations#" => 0.0,
        "\$.scene.children#" => 0.0,
        "\$.scene.matrix" => Float64[1.0, 0.0, 0.0, 0.0, 0.0, 1.0, 0.0, 0.0, 0.0, 0.0, 1.0, 0.0, 0.0, 0.0, 0.0, 1.0],
        "\$.scene.name" => "A",
        "\$.scene.type" => "Group",
        "\$.scene.userData.originalName" => "A",
    ],
)


# ---- stage 3 fixtures: geometry ----
FGeo(id, name, children...; type="Mesh") = FNode("Geometry", Int64(id), FName("Geometry", name), type; children=FNodeT[children...])
FLayer(kind, index, mapping, reference, arrays...) =
    FNode(kind, Int32(index); children=FNodeT[FNode("Version", Int32(101)), FNode("Name", ""),
                                             FNode("MappingInformationType", mapping),
                                             FNode("ReferenceInformationType", reference), arrays...])
function fbx_unit_values(n, seed)
    state = Ref(UInt64(seed))
    unit() = (state[] = state[] * 0x5851f42d4c957f2d + 0x14057b7ef767814f; Float64(state[] >> 11) / 2.0^53)
    return [round(2 * unit() - 1; digits=4) for _ in 1:n]
end

const FBX_CUBE_VERTICES = Float64[-1, -1, 1, 1, -1, 1, -1, 1, 1, 1, 1, 1, -1, 1, -1, 1, 1, -1, -1, -1, -1, 1, -1, -1]
const FBX_CUBE_POLYGONS = Int32[0, 1, 3, -3, 2, 3, 5, -5, 4, 5, 7, -7, 6, 7, 1, -1, 1, 7, 5, -4, 6, 0, 2, -5]   # FBXLoader.js:2003-2005

# A cube of quads with every layer three.js reads, used by two models (the
# geometry takes the first model's geometric transform).
function fbx_cube_scene(; geometric=true)
    geo = FGeo(10, "CubeGeo",
        FA("Vertices", FBX_CUBE_VERTICES), FA("PolygonVertexIndex", FBX_CUBE_POLYGONS),
        FLayer("LayerElementNormal", 0, "ByPolygonVertex", "Direct", FA("Normals", fbx_unit_values(72, 1))),
        FLayer("LayerElementUV", 0, "ByPolygonVertex", "IndexToDirect", FA("UV", fbx_unit_values(20, 2)),
               FA("UVIndex", Int32[(k * 7) % 10 for k in 0:23])),
        FLayer("LayerElementUV", 1, "ByVertice", "Direct", FA("UV", fbx_unit_values(16, 3))),
        FLayer("LayerElementColor", 0, "ByPolygonVertex", "IndexToDirect",
               FA("Colors", abs.(fbx_unit_values(16, 4))), FA("ColorIndex", Int32[k % 4 for k in 0:23])),
        FLayer("LayerElementMaterial", 0, "ByPolygon", "IndexToDirect", FA("Materials", Int32[0, 0, 1, 1, 2, 0])))
    props = geometric ? FNodeT[FV3("GeometricTranslation", 1, 2, 3), FV3("GeometricRotation", 10, 20, 30),
                               FV3("GeometricScaling", 1, 2, 0.5), FE("RotationOrder", 4)] : FNodeT[]
    fbx_file(FNodeT[FModel(1, "Cube", "Mesh", FV("Lcl Translation", 0, 1, 0), props...), FModel(2, "Twin", "Mesh"), geo],
             FNodeT[FC("OO", 1, 0), FC("OO", 2, 0), FC("OO", 10, 1), FC("OO", 10, 2)])
end

# Polygons of 3 to 6 corners: convex, concave, degenerate (collinear) and
# one whose last corner repeats its first (ShapeUtils removeDupEndPts).
function fbx_ngon_scene()
    v = Float64[0, 0, 0, 2, 0, 0, 2, 2, 0, 1, 3, 0, 0, 2, 0,          # 0-4 pentagon
                3, 0, 0, 6, 0, 0, 6, 1, 0, 4, 1, 0.2, 4, 3, 0, 3, 3, 0,   # 5-10 concave hexagon (slightly off-plane)
                0, 0, 5, 1, 0, 5, 2, 0, 5, 3, 0, 5,                      # 11-14 collinear
                0, 5, 0, 1, 5, 0, 0, 6, 0]                               # 15-17
    poly = Int32[0, 1, 2, 3, ~4, 5, 6, 7, 8, 9, ~10, 11, 12, 13, ~14, 15, 16, 17, ~15, 1, 2, ~3]
    geo = FGeo(10, "Ngons", FA("Vertices", v), FA("PolygonVertexIndex", poly),
        FLayer("LayerElementNormal", 0, "ByVertice", "Direct", FA("Normals", fbx_unit_values(54, 5))),
        FLayer("LayerElementMaterial", 0, "AllSame", "IndexToDirect", FA("Materials", Int32[0])))
    fbx_file(FNodeT[FModel(1, "Ngons", "Mesh"), geo], FNodeT[FC("OO", 1, 0), FC("OO", 10, 1)])
end

# Material runs 0,0,1,0 with a negative index (read as 0) and normals
# through NormalsIndex.
function fbx_material_runs_scene()
    v = Float64[0, 0, 0, 1, 0, 0, 1, 1, 0, 0, 1, 0, 2, 0, 0, 2, 1, 0]
    poly = Int32[0, 1, ~2, 0, 2, ~3, 1, 4, ~5, 1, 5, ~2, 3, 2, ~5]
    geo = FGeo(10, "Runs", FA("Vertices", v), FA("PolygonVertexIndex", poly),
        FLayer("LayerElementNormal", 0, "ByPolygon", "IndexToDirect", FA("Normals", Float64[0, 0, 1, 0, 1, 0]),
               FA("NormalsIndex", Int32[0, 1, 0, 0, 1])),
        FLayer("LayerElementMaterial", 0, "ByPolygonVertex", "Direct", FA("Materials", Int32[0, 0, 0, 0, 0, 0, 1, 1, 1, 0, 0, -1, 0, 0, 0])))
    fbx_file(FNodeT[FModel(1, "Runs", "Mesh"), geo], FNodeT[FC("OO", 1, 0), FC("OO", 10, 1)])
end

# Two blend shape channels on a cube whose model has a geometric transform
# (the deltas take it without its translation).
function fbx_morph_scene()
    geo = FGeo(10, "CubeGeo", FA("Vertices", FBX_CUBE_VERTICES), FA("PolygonVertexIndex", FBX_CUBE_POLYGONS))
    shape1 = FGeo(52, "SmileShape", FNode("Version", Int32(100)), FA("Indexes", Int32[0, 3, 7]),
                  FA("Vertices", Float64[0.1, 0.2, 0.3, -0.5, 0, 0.25, 0.123456789, 0, -1]); type="Shape")
    shape2 = FGeo(54, "Frown", FA("Indexes", Int32[2]), FA("Vertices", Float64[0, -1, 0]); type="Shape")
    channel(id, name) = FNode("Deformer", Int64(id), FName("SubDeformer", name), "BlendShapeChannel";
                              children=FNodeT[FNode("Version", Int32(100)), FNode("DeformPercent", 0.0), FA("FullWeights", Float64[100])])
    blend = FNode("Deformer", Int64(50), FName("Deformer", "Blend"), "BlendShape"; children=FNodeT[FNode("Version", Int32(100))])
    fbx_file(FNodeT[FModel(1, "Face", "Mesh", FV3("GeometricTranslation", 5, 6, 7), FV3("GeometricRotation", 0, 90, 0), FV3("GeometricScaling", 2, 2, 2)),
                    geo, shape1, shape2, blend, channel(51, "Smile"), channel(53, "")],
             FNodeT[FC("OO", 1, 0), FC("OO", 10, 1), FC("OO", 50, 10), FC("OO", 51, 50), FC("OO", 52, 51), FC("OO", 53, 50), FC("OO", 54, 53)])
end

fbx_nurbs_geo(id, order, form, knots, points) =
    FGeo(id, "Curve", FNode("Order", Int32(order)), FNode("Dimension", Int32(3)), FNode("Form", form),
         FA("KnotVector", Float64.(knots)), FA("Points", Float64.(points)); type="NurbsCurve")

function fbx_nurbs_scene()
    open_pts = [0, 0, 0, 1, 1, 2, 0, 1, 2, -1, 1, 2, 3, 3, 0, 1, 4, 0, 2, 1]
    periodic_pts = [1, 0, 0, 1, 0, 1, 0, 1, -1, 0, 0.5, 1, 0, -1, 0, 1]
    fbx_file(FNodeT[FModel(1, "OpenCurve", "NurbsCurve"), FModel(2, "Loop", "NurbsCurve"),
                    fbx_nurbs_geo(10, 4, "Open", [0, 0, 0, 0, 1, 2, 2, 2, 2], open_pts),
                    fbx_nurbs_geo(11, 3, "Periodic", [-2, -1, 0, 1, 2, 3, 4, 5, 6], periodic_pts)],
             FNodeT[FC("OO", 1, 0), FC("OO", 2, 0), FC("OO", 10, 1), FC("OO", 11, 2)])
end

# A mesh with one bad ingredient, for the rejection tests.
fbx_bad_mesh(children...; vertices=FBX_CUBE_VERTICES, poly=FBX_CUBE_POLYGONS) =
    fbx_file(FNodeT[FModel(1, "M", "Mesh"), FGeo(10, "G", FA("Vertices", vertices), FA("PolygonVertexIndex", poly), children...)],
             FNodeT[FC("OO", 1, 0), FC("OO", 10, 1)])

# three.js r186 output (scene.mjs) for the fixtures above.
const FBX_GEOMETRY_ORACLE = Dict{String,Vector{Pair{String,Any}}}(
    "cube.fbx" => Pair{String,Any}[
        "\$.animations#" => 0.0,
        "\$.scene.children#" => 2.0,
        "\$.scene.children[0].children#" => 0.0,
        "\$.scene.children[0].geometry.attributes.color.array" => Float64[0.6400353312492371, 0.00881143007427454, 0.6625314950942993, 0.9497978687286377, 0.8955414295196533, 0.24246846139431, 0.007663476746529341, 0.18314816057682037, 0.26841995120048523, 0.007663476746529341, 0.18314816057682037, 0.26841995120048523, 0.865131676197052, 0.10721822828054428, 0.9045265316963196, 0.6400353312492371, 0.00881143007427454, 0.6625314950942993, 0.6400353312492371, 0.00881143007427454, 0.6625314950942993, 0.9497978687286377, 0.8955414295196533, 0.24246846139431, 0.007663476746529341, 0.18314816057682037, 0.26841995120048523, 0.007663476746529341, 0.18314816057682037, 0.26841995120048523, 0.865131676197052, 0.10721822828054428, 0.9045265316963196, 0.6400353312492371, 0.00881143007427454, 0.6625314950942993, 0.6400353312492371, 0.00881143007427454, 0.6625314950942993, 0.9497978687286377, 0.8955414295196533, 0.24246846139431, 0.007663476746529341, 0.18314816057682037, 0.26841995120048523, 0.007663476746529341, 0.18314816057682037, 0.26841995120048523, 0.865131676197052, 0.10721822828054428, 0.9045265316963196, 0.6400353312492371, 0.00881143007427454, 0.6625314950942993, 0.6400353312492371, 0.00881143007427454, 0.6625314950942993, 0.9497978687286377, 0.8955414295196533, 0.24246846139431, 0.007663476746529341, 0.18314816057682037, 0.26841995120048523, 0.007663476746529341, 0.18314816057682037, 0.26841995120048523, 0.865131676197052, 0.10721822828054428, 0.9045265316963196, 0.6400353312492371, 0.00881143007427454, 0.6625314950942993, 0.6400353312492371, 0.00881143007427454, 0.6625314950942993, 0.9497978687286377, 0.8955414295196533, 0.24246846139431, 0.007663476746529341, 0.18314816057682037, 0.26841995120048523, 0.007663476746529341, 0.18314816057682037, 0.26841995120048523, 0.865131676197052, 0.10721822828054428, 0.9045265316963196, 0.6400353312492371, 0.00881143007427454, 0.6625314950942993, 0.6400353312492371, 0.00881143007427454, 0.6625314950942993, 0.9497978687286377, 0.8955414295196533, 0.24246846139431, 0.007663476746529341, 0.18314816057682037, 0.26841995120048523, 0.007663476746529341, 0.18314816057682037, 0.26841995120048523, 0.865131676197052, 0.10721822828054428, 0.9045265316963196, 0.6400353312492371, 0.00881143007427454, 0.6625314950942993],
        "\$.scene.children[0].geometry.attributes.color.itemSize" => 3.0,
        "\$.scene.children[0].geometry.attributes.normal.array" => Float64[0.5105960965156555, -0.38683637976646423, 0.767886221408844, -0.8449336290359497, -0.1682879626750946, 0.5077069401741028, 0.1082783043384552, -0.27838656306266785, 0.954346239566803, 0.1082783043384552, -0.27838656306266785, 0.954346239566803, -0.8501499891281128, 0.3613598942756653, 0.38296738266944885, 0.5105960965156555, -0.38683637976646423, 0.767886221408844, 0.5445039868354797, -0.25535574555397034, 0.7989423274993896, 0.8843308091163635, 0.3996571898460388, 0.24131551384925842, 0.17677035927772522, 0.25411394238471985, -0.9508829116821289, 0.17677035927772522, 0.25411394238471985, -0.9508829116821289, 0.9455444812774658, 0.22616538405418396, 0.23408310115337372, 0.5445039868354797, -0.25535574555397034, 0.7989423274993896, -0.7838540077209473, 0.0360848493874073, -0.6198958158493042, -0.27271920442581177, 0.2518812119960785, -0.9285365343093872, -0.3707980513572693, 0.1414201557636261, 0.9178829789161682, -0.3707980513572693, 0.1414201557636261, 0.9178829789161682, -0.22871673107147217, -0.16848647594451904, 0.9588018655776978, -0.7838540077209473, 0.0360848493874073, -0.6198958158493042, 0.9553902745246887, 0.29145315289497375, 0.047796085476875305, -0.25260719656944275, -0.8945090770721436, 0.36884018778800964, -0.0055850413627922535, 0.17646655440330505, -0.9842907786369324, -0.0055850413627922535, 0.17646655440330505, -0.9842907786369324, -0.03724934160709381, -0.7164431810379028, 0.6966503262519836, 0.9553902745246887, 0.29145315289497375, 0.047796085476875305, -0.2968337833881378, 0.7778440713882446, -0.5539389252662659, 0.01135925017297268, 0.5206028819084167, -0.8537233471870422, -0.7171709537506104, -0.6956421732902527, -0.04180697351694107, -0.7171709537506104, -0.6956421732902527, -0.04180697351694107, -0.5323812961578369, 0.12347496300935745, -0.8374509811401367, -0.2968337833881378, 0.7778440713882446, -0.5539389252662659, 0.43255966901779175, -0.2928721308708191, 0.8527121543884277, -0.7419626116752625, -0.12171431630849838, -0.6593004465103149, -0.6791583299636841, 0.07304884493350983, -0.730347752571106, -0.6791583299636841, 0.07304884493350983, -0.730347752571106, -0.025133101269602776, 0.4237554967403412, -0.905427873134613, 0.43255966901779175, -0.2928721308708191, 0.8527121543884277],
        "\$.scene.children[0].geometry.attributes.normal.itemSize" => 3.0,
        "\$.scene.children[0].geometry.attributes.position.array" => Float64[1.1750812530517578, 4.111316680908203, 3.8727471828460693, -0.511905312538147, 3.126509189605713, 4.301967620849609, 1.1617428064346313, -0.28496503829956055, 3.0526692867279053, 1.1617428064346313, -0.28496503829956055, 3.0526692867279053, 2.848729372024536, 0.6998427510261536, 2.6234490871429443, 1.1750812530517578, 4.111316680908203, 3.8727471828460693, 0.8382571339607239, 4.2849650382995605, 2.9473307132720947, -0.8487294316291809, 3.300157308578491, 3.3765509128570557, -0.511905312538147, 3.126509189605713, 4.301967620849609, -0.511905312538147, 3.126509189605713, 4.301967620849609, 1.1750812530517578, 4.111316680908203, 3.8727471828460693, 0.8382571339607239, 4.2849650382995605, 2.9473307132720947, 2.5119054317474365, 0.8734909296035767, 1.6980323791503906, 0.8249187469482422, -0.11131685227155685, 2.1272528171539307, -0.8487294316291809, 3.300157308578491, 3.3765509128570557, -0.8487294316291809, 3.300157308578491, 3.3765509128570557, 0.8382571339607239, 4.2849650382995605, 2.9473307132720947, 2.5119054317474365, 0.8734909296035767, 1.6980323791503906, 2.848729372024536, 0.6998427510261536, 2.6234490871429443, 1.1617428064346313, -0.28496503829956055, 3.0526692867279053, 0.8249187469482422, -0.11131685227155685, 2.1272528171539307, 0.8249187469482422, -0.11131685227155685, 2.1272528171539307, 2.5119054317474365, 0.8734909296035767, 1.6980323791503906, 2.848729372024536, 0.6998427510261536, 2.6234490871429443, 0.8382571339607239, 4.2849650382995605, 2.9473307132720947, 1.1750812530517578, 4.111316680908203, 3.8727471828460693, 2.848729372024536, 0.6998427510261536, 2.6234490871429443, 2.848729372024536, 0.6998427510261536, 2.6234490871429443, 2.5119054317474365, 0.8734909296035767, 1.6980323791503906, 0.8382571339607239, 4.2849650382995605, 2.9473307132720947, -0.511905312538147, 3.126509189605713, 4.301967620849609, -0.8487294316291809, 3.300157308578491, 3.3765509128570557, 0.8249187469482422, -0.11131685227155685, 2.1272528171539307, 0.8249187469482422, -0.11131685227155685, 2.1272528171539307, 1.1617428064346313, -0.28496503829956055, 3.0526692867279053, -0.511905312538147, 3.126509189605713, 4.301967620849609],
        "\$.scene.children[0].geometry.attributes.position.itemSize" => 3.0,
        "\$.scene.children[0].geometry.attributes.uv.array" => Float64[-0.6067000031471252, 0.900600016117096, 0.38280001282691956, -0.2709999978542328, 0.5364000201225281, 0.8342000246047974, 0.5364000201225281, 0.8342000246047974, 0.14830000698566437, -0.39570000767707825, -0.6067000031471252, 0.900600016117096, -0.5855000019073486, -0.11969999969005585, -0.9352999925613403, 0.9919999837875366, -0.32829999923706055, -0.6607999801635742, -0.32829999923706055, -0.6607999801635742, 0.7164999842643738, 0.41260001063346863, -0.5855000019073486, -0.11969999969005585, 0.5364000201225281, 0.8342000246047974, 0.14830000698566437, -0.39570000767707825, 0.03750000149011612, 0.07360000163316727, 0.03750000149011612, 0.07360000163316727, -0.9424999952316284, 0.5497000217437744, 0.5364000201225281, 0.8342000246047974, -0.32829999923706055, -0.6607999801635742, 0.7164999842643738, 0.41260001063346863, -0.6067000031471252, 0.900600016117096, -0.6067000031471252, 0.900600016117096, 0.38280001282691956, -0.2709999978542328, -0.32829999923706055, -0.6607999801635742, 0.03750000149011612, 0.07360000163316727, -0.9424999952316284, 0.5497000217437744, -0.5855000019073486, -0.11969999969005585, -0.5855000019073486, -0.11969999969005585, -0.9352999925613403, 0.9919999837875366, 0.03750000149011612, 0.07360000163316727, -0.6067000031471252, 0.900600016117096, 0.38280001282691956, -0.2709999978542328, 0.5364000201225281, 0.8342000246047974, 0.5364000201225281, 0.8342000246047974, 0.14830000698566437, -0.39570000767707825, -0.6067000031471252, 0.900600016117096],
        "\$.scene.children[0].geometry.attributes.uv.itemSize" => 2.0,
        "\$.scene.children[0].geometry.attributes.uv1.array" => Float64[0.007199999876320362, -0.03139999881386757, 0.23819999396800995, -0.24040000140666962, -0.7735999822616577, -0.35040000081062317, -0.7735999822616577, -0.35040000081062317, 0.46889999508857727, -0.3077000081539154, 0.007199999876320362, -0.03139999881386757, 0.9413999915122986, 0.7537999749183655, 0.10719999670982361, 0.4043000042438507, 0.23819999396800995, -0.24040000140666962, 0.23819999396800995, -0.24040000140666962, 0.007199999876320362, -0.03139999881386757, 0.9413999915122986, 0.7537999749183655, 0.8093000054359436, 0.7087000012397766, -0.4925000071525574, 0.5131000280380249, 0.10719999670982361, 0.4043000042438507, 0.10719999670982361, 0.4043000042438507, 0.9413999915122986, 0.7537999749183655, 0.8093000054359436, 0.7087000012397766, 0.46889999508857727, -0.3077000081539154, -0.7735999822616577, -0.35040000081062317, -0.4925000071525574, 0.5131000280380249, -0.4925000071525574, 0.5131000280380249, 0.8093000054359436, 0.7087000012397766, 0.46889999508857727, -0.3077000081539154, 0.9413999915122986, 0.7537999749183655, 0.007199999876320362, -0.03139999881386757, 0.46889999508857727, -0.3077000081539154, 0.46889999508857727, -0.3077000081539154, 0.8093000054359436, 0.7087000012397766, 0.9413999915122986, 0.7537999749183655, 0.23819999396800995, -0.24040000140666962, 0.10719999670982361, 0.4043000042438507, -0.4925000071525574, 0.5131000280380249, -0.4925000071525574, 0.5131000280380249, -0.7735999822616577, -0.35040000081062317, 0.23819999396800995, -0.24040000140666962],
        "\$.scene.children[0].geometry.attributes.uv1.itemSize" => 2.0,
        "\$.scene.children[0].geometry.groups#" => 4.0,
        "\$.scene.children[0].geometry.groups[0]" => Float64[0.0, 12.0, 0.0],
        "\$.scene.children[0].geometry.groups[1]" => Float64[12.0, 12.0, 1.0],
        "\$.scene.children[0].geometry.groups[2]" => Float64[24.0, 6.0, 1.0],
        "\$.scene.children[0].geometry.groups[3]" => Float64[30.0, 6.0, 0.0],
        "\$.scene.children[0].geometry.morph#" => 0.0,
        "\$.scene.children[0].material.alphaMap" => "null",
        "\$.scene.children[0].material.aoMap" => "null",
        "\$.scene.children[0].material.bumpMap" => "null",
        "\$.scene.children[0].material.bumpScale" => 1.0,
        "\$.scene.children[0].material.color" => Float64[0.6038273388475408, 0.6038273388475408, 0.6038273388475408],
        "\$.scene.children[0].material.displacementMap" => "null",
        "\$.scene.children[0].material.displacementScale" => 1.0,
        "\$.scene.children[0].material.emissive" => Float64[0.0, 0.0, 0.0],
        "\$.scene.children[0].material.emissiveIntensity" => 1.0,
        "\$.scene.children[0].material.emissiveMap" => "null",
        "\$.scene.children[0].material.envMap" => "null",
        "\$.scene.children[0].material.map" => "null",
        "\$.scene.children[0].material.normalMap" => "null",
        "\$.scene.children[0].material.opacity" => 1.0,
        "\$.scene.children[0].material.reflectivity" => 1.0,
        "\$.scene.children[0].material.shininess" => 30.0,
        "\$.scene.children[0].material.specular" => Float64[0.005605391621829108, 0.005605391621829108, 0.005605391621829108],
        "\$.scene.children[0].material.specularMap" => "null",
        "\$.scene.children[0].material.transparent" => false,
        "\$.scene.children[0].material.type" => "MeshPhongMaterial",
        "\$.scene.children[0].material.vertexColors" => true,
        "\$.scene.children[0].matrix" => Float64[1.0, 0.0, 0.0, 0.0, 0.0, 1.0, 0.0, 0.0, 0.0, 0.0, 1.0, 0.0, 0.0, 1.0, 0.0, 1.0],
        "\$.scene.children[0].morphNames#" => 0.0,
        "\$.scene.children[0].morphTargetInfluences#" => 0.0,
        "\$.scene.children[0].name" => "Cube",
        "\$.scene.children[0].type" => "Mesh",
        "\$.scene.children[0].userData.originalName" => "Cube",
        "\$.scene.children[1].children#" => 0.0,
        "\$.scene.children[1].geometry.attributes.color.array" => Float64[0.6400353312492371, 0.00881143007427454, 0.6625314950942993, 0.9497978687286377, 0.8955414295196533, 0.24246846139431, 0.007663476746529341, 0.18314816057682037, 0.26841995120048523, 0.007663476746529341, 0.18314816057682037, 0.26841995120048523, 0.865131676197052, 0.10721822828054428, 0.9045265316963196, 0.6400353312492371, 0.00881143007427454, 0.6625314950942993, 0.6400353312492371, 0.00881143007427454, 0.6625314950942993, 0.9497978687286377, 0.8955414295196533, 0.24246846139431, 0.007663476746529341, 0.18314816057682037, 0.26841995120048523, 0.007663476746529341, 0.18314816057682037, 0.26841995120048523, 0.865131676197052, 0.10721822828054428, 0.9045265316963196, 0.6400353312492371, 0.00881143007427454, 0.6625314950942993, 0.6400353312492371, 0.00881143007427454, 0.6625314950942993, 0.9497978687286377, 0.8955414295196533, 0.24246846139431, 0.007663476746529341, 0.18314816057682037, 0.26841995120048523, 0.007663476746529341, 0.18314816057682037, 0.26841995120048523, 0.865131676197052, 0.10721822828054428, 0.9045265316963196, 0.6400353312492371, 0.00881143007427454, 0.6625314950942993, 0.6400353312492371, 0.00881143007427454, 0.6625314950942993, 0.9497978687286377, 0.8955414295196533, 0.24246846139431, 0.007663476746529341, 0.18314816057682037, 0.26841995120048523, 0.007663476746529341, 0.18314816057682037, 0.26841995120048523, 0.865131676197052, 0.10721822828054428, 0.9045265316963196, 0.6400353312492371, 0.00881143007427454, 0.6625314950942993, 0.6400353312492371, 0.00881143007427454, 0.6625314950942993, 0.9497978687286377, 0.8955414295196533, 0.24246846139431, 0.007663476746529341, 0.18314816057682037, 0.26841995120048523, 0.007663476746529341, 0.18314816057682037, 0.26841995120048523, 0.865131676197052, 0.10721822828054428, 0.9045265316963196, 0.6400353312492371, 0.00881143007427454, 0.6625314950942993, 0.6400353312492371, 0.00881143007427454, 0.6625314950942993, 0.9497978687286377, 0.8955414295196533, 0.24246846139431, 0.007663476746529341, 0.18314816057682037, 0.26841995120048523, 0.007663476746529341, 0.18314816057682037, 0.26841995120048523, 0.865131676197052, 0.10721822828054428, 0.9045265316963196, 0.6400353312492371, 0.00881143007427454, 0.6625314950942993],
        "\$.scene.children[1].geometry.attributes.color.itemSize" => 3.0,
        "\$.scene.children[1].geometry.attributes.normal.array" => Float64[0.5105960965156555, -0.38683637976646423, 0.767886221408844, -0.8449336290359497, -0.1682879626750946, 0.5077069401741028, 0.1082783043384552, -0.27838656306266785, 0.954346239566803, 0.1082783043384552, -0.27838656306266785, 0.954346239566803, -0.8501499891281128, 0.3613598942756653, 0.38296738266944885, 0.5105960965156555, -0.38683637976646423, 0.767886221408844, 0.5445039868354797, -0.25535574555397034, 0.7989423274993896, 0.8843308091163635, 0.3996571898460388, 0.24131551384925842, 0.17677035927772522, 0.25411394238471985, -0.9508829116821289, 0.17677035927772522, 0.25411394238471985, -0.9508829116821289, 0.9455444812774658, 0.22616538405418396, 0.23408310115337372, 0.5445039868354797, -0.25535574555397034, 0.7989423274993896, -0.7838540077209473, 0.0360848493874073, -0.6198958158493042, -0.27271920442581177, 0.2518812119960785, -0.9285365343093872, -0.3707980513572693, 0.1414201557636261, 0.9178829789161682, -0.3707980513572693, 0.1414201557636261, 0.9178829789161682, -0.22871673107147217, -0.16848647594451904, 0.9588018655776978, -0.7838540077209473, 0.0360848493874073, -0.6198958158493042, 0.9553902745246887, 0.29145315289497375, 0.047796085476875305, -0.25260719656944275, -0.8945090770721436, 0.36884018778800964, -0.0055850413627922535, 0.17646655440330505, -0.9842907786369324, -0.0055850413627922535, 0.17646655440330505, -0.9842907786369324, -0.03724934160709381, -0.7164431810379028, 0.6966503262519836, 0.9553902745246887, 0.29145315289497375, 0.047796085476875305, -0.2968337833881378, 0.7778440713882446, -0.5539389252662659, 0.01135925017297268, 0.5206028819084167, -0.8537233471870422, -0.7171709537506104, -0.6956421732902527, -0.04180697351694107, -0.7171709537506104, -0.6956421732902527, -0.04180697351694107, -0.5323812961578369, 0.12347496300935745, -0.8374509811401367, -0.2968337833881378, 0.7778440713882446, -0.5539389252662659, 0.43255966901779175, -0.2928721308708191, 0.8527121543884277, -0.7419626116752625, -0.12171431630849838, -0.6593004465103149, -0.6791583299636841, 0.07304884493350983, -0.730347752571106, -0.6791583299636841, 0.07304884493350983, -0.730347752571106, -0.025133101269602776, 0.4237554967403412, -0.905427873134613, 0.43255966901779175, -0.2928721308708191, 0.8527121543884277],
        "\$.scene.children[1].geometry.attributes.normal.itemSize" => 3.0,
        "\$.scene.children[1].geometry.attributes.position.array" => Float64[1.1750812530517578, 4.111316680908203, 3.8727471828460693, -0.511905312538147, 3.126509189605713, 4.301967620849609, 1.1617428064346313, -0.28496503829956055, 3.0526692867279053, 1.1617428064346313, -0.28496503829956055, 3.0526692867279053, 2.848729372024536, 0.6998427510261536, 2.6234490871429443, 1.1750812530517578, 4.111316680908203, 3.8727471828460693, 0.8382571339607239, 4.2849650382995605, 2.9473307132720947, -0.8487294316291809, 3.300157308578491, 3.3765509128570557, -0.511905312538147, 3.126509189605713, 4.301967620849609, -0.511905312538147, 3.126509189605713, 4.301967620849609, 1.1750812530517578, 4.111316680908203, 3.8727471828460693, 0.8382571339607239, 4.2849650382995605, 2.9473307132720947, 2.5119054317474365, 0.8734909296035767, 1.6980323791503906, 0.8249187469482422, -0.11131685227155685, 2.1272528171539307, -0.8487294316291809, 3.300157308578491, 3.3765509128570557, -0.8487294316291809, 3.300157308578491, 3.3765509128570557, 0.8382571339607239, 4.2849650382995605, 2.9473307132720947, 2.5119054317474365, 0.8734909296035767, 1.6980323791503906, 2.848729372024536, 0.6998427510261536, 2.6234490871429443, 1.1617428064346313, -0.28496503829956055, 3.0526692867279053, 0.8249187469482422, -0.11131685227155685, 2.1272528171539307, 0.8249187469482422, -0.11131685227155685, 2.1272528171539307, 2.5119054317474365, 0.8734909296035767, 1.6980323791503906, 2.848729372024536, 0.6998427510261536, 2.6234490871429443, 0.8382571339607239, 4.2849650382995605, 2.9473307132720947, 1.1750812530517578, 4.111316680908203, 3.8727471828460693, 2.848729372024536, 0.6998427510261536, 2.6234490871429443, 2.848729372024536, 0.6998427510261536, 2.6234490871429443, 2.5119054317474365, 0.8734909296035767, 1.6980323791503906, 0.8382571339607239, 4.2849650382995605, 2.9473307132720947, -0.511905312538147, 3.126509189605713, 4.301967620849609, -0.8487294316291809, 3.300157308578491, 3.3765509128570557, 0.8249187469482422, -0.11131685227155685, 2.1272528171539307, 0.8249187469482422, -0.11131685227155685, 2.1272528171539307, 1.1617428064346313, -0.28496503829956055, 3.0526692867279053, -0.511905312538147, 3.126509189605713, 4.301967620849609],
        "\$.scene.children[1].geometry.attributes.position.itemSize" => 3.0,
        "\$.scene.children[1].geometry.attributes.uv.array" => Float64[-0.6067000031471252, 0.900600016117096, 0.38280001282691956, -0.2709999978542328, 0.5364000201225281, 0.8342000246047974, 0.5364000201225281, 0.8342000246047974, 0.14830000698566437, -0.39570000767707825, -0.6067000031471252, 0.900600016117096, -0.5855000019073486, -0.11969999969005585, -0.9352999925613403, 0.9919999837875366, -0.32829999923706055, -0.6607999801635742, -0.32829999923706055, -0.6607999801635742, 0.7164999842643738, 0.41260001063346863, -0.5855000019073486, -0.11969999969005585, 0.5364000201225281, 0.8342000246047974, 0.14830000698566437, -0.39570000767707825, 0.03750000149011612, 0.07360000163316727, 0.03750000149011612, 0.07360000163316727, -0.9424999952316284, 0.5497000217437744, 0.5364000201225281, 0.8342000246047974, -0.32829999923706055, -0.6607999801635742, 0.7164999842643738, 0.41260001063346863, -0.6067000031471252, 0.900600016117096, -0.6067000031471252, 0.900600016117096, 0.38280001282691956, -0.2709999978542328, -0.32829999923706055, -0.6607999801635742, 0.03750000149011612, 0.07360000163316727, -0.9424999952316284, 0.5497000217437744, -0.5855000019073486, -0.11969999969005585, -0.5855000019073486, -0.11969999969005585, -0.9352999925613403, 0.9919999837875366, 0.03750000149011612, 0.07360000163316727, -0.6067000031471252, 0.900600016117096, 0.38280001282691956, -0.2709999978542328, 0.5364000201225281, 0.8342000246047974, 0.5364000201225281, 0.8342000246047974, 0.14830000698566437, -0.39570000767707825, -0.6067000031471252, 0.900600016117096],
        "\$.scene.children[1].geometry.attributes.uv.itemSize" => 2.0,
        "\$.scene.children[1].geometry.attributes.uv1.array" => Float64[0.007199999876320362, -0.03139999881386757, 0.23819999396800995, -0.24040000140666962, -0.7735999822616577, -0.35040000081062317, -0.7735999822616577, -0.35040000081062317, 0.46889999508857727, -0.3077000081539154, 0.007199999876320362, -0.03139999881386757, 0.9413999915122986, 0.7537999749183655, 0.10719999670982361, 0.4043000042438507, 0.23819999396800995, -0.24040000140666962, 0.23819999396800995, -0.24040000140666962, 0.007199999876320362, -0.03139999881386757, 0.9413999915122986, 0.7537999749183655, 0.8093000054359436, 0.7087000012397766, -0.4925000071525574, 0.5131000280380249, 0.10719999670982361, 0.4043000042438507, 0.10719999670982361, 0.4043000042438507, 0.9413999915122986, 0.7537999749183655, 0.8093000054359436, 0.7087000012397766, 0.46889999508857727, -0.3077000081539154, -0.7735999822616577, -0.35040000081062317, -0.4925000071525574, 0.5131000280380249, -0.4925000071525574, 0.5131000280380249, 0.8093000054359436, 0.7087000012397766, 0.46889999508857727, -0.3077000081539154, 0.9413999915122986, 0.7537999749183655, 0.007199999876320362, -0.03139999881386757, 0.46889999508857727, -0.3077000081539154, 0.46889999508857727, -0.3077000081539154, 0.8093000054359436, 0.7087000012397766, 0.9413999915122986, 0.7537999749183655, 0.23819999396800995, -0.24040000140666962, 0.10719999670982361, 0.4043000042438507, -0.4925000071525574, 0.5131000280380249, -0.4925000071525574, 0.5131000280380249, -0.7735999822616577, -0.35040000081062317, 0.23819999396800995, -0.24040000140666962],
        "\$.scene.children[1].geometry.attributes.uv1.itemSize" => 2.0,
        "\$.scene.children[1].geometry.groups#" => 4.0,
        "\$.scene.children[1].geometry.groups[0]" => Float64[0.0, 12.0, 0.0],
        "\$.scene.children[1].geometry.groups[1]" => Float64[12.0, 12.0, 1.0],
        "\$.scene.children[1].geometry.groups[2]" => Float64[24.0, 6.0, 1.0],
        "\$.scene.children[1].geometry.groups[3]" => Float64[30.0, 6.0, 0.0],
        "\$.scene.children[1].geometry.morph#" => 0.0,
        "\$.scene.children[1].material.alphaMap" => "null",
        "\$.scene.children[1].material.aoMap" => "null",
        "\$.scene.children[1].material.bumpMap" => "null",
        "\$.scene.children[1].material.bumpScale" => 1.0,
        "\$.scene.children[1].material.color" => Float64[0.6038273388475408, 0.6038273388475408, 0.6038273388475408],
        "\$.scene.children[1].material.displacementMap" => "null",
        "\$.scene.children[1].material.displacementScale" => 1.0,
        "\$.scene.children[1].material.emissive" => Float64[0.0, 0.0, 0.0],
        "\$.scene.children[1].material.emissiveIntensity" => 1.0,
        "\$.scene.children[1].material.emissiveMap" => "null",
        "\$.scene.children[1].material.envMap" => "null",
        "\$.scene.children[1].material.map" => "null",
        "\$.scene.children[1].material.normalMap" => "null",
        "\$.scene.children[1].material.opacity" => 1.0,
        "\$.scene.children[1].material.reflectivity" => 1.0,
        "\$.scene.children[1].material.shininess" => 30.0,
        "\$.scene.children[1].material.specular" => Float64[0.005605391621829108, 0.005605391621829108, 0.005605391621829108],
        "\$.scene.children[1].material.specularMap" => "null",
        "\$.scene.children[1].material.transparent" => false,
        "\$.scene.children[1].material.type" => "MeshPhongMaterial",
        "\$.scene.children[1].material.vertexColors" => true,
        "\$.scene.children[1].matrix" => Float64[1.0, 0.0, 0.0, 0.0, 0.0, 1.0, 0.0, 0.0, 0.0, 0.0, 1.0, 0.0, 0.0, 0.0, 0.0, 1.0],
        "\$.scene.children[1].morphNames#" => 0.0,
        "\$.scene.children[1].morphTargetInfluences#" => 0.0,
        "\$.scene.children[1].name" => "Twin",
        "\$.scene.children[1].type" => "Mesh",
        "\$.scene.children[1].userData.originalName" => "Twin",
        "\$.scene.matrix" => Float64[1.0, 0.0, 0.0, 0.0, 0.0, 1.0, 0.0, 0.0, 0.0, 0.0, 1.0, 0.0, 0.0, 0.0, 0.0, 1.0],
        "\$.scene.name" => "",
        "\$.scene.type" => "Group",
    ],
    "cube_plain.fbx" => Pair{String,Any}[
        "\$.animations#" => 0.0,
        "\$.scene.children#" => 2.0,
        "\$.scene.children[0].children#" => 0.0,
        "\$.scene.children[0].geometry.attributes.color.array" => Float64[0.6400353312492371, 0.00881143007427454, 0.6625314950942993, 0.9497978687286377, 0.8955414295196533, 0.24246846139431, 0.007663476746529341, 0.18314816057682037, 0.26841995120048523, 0.007663476746529341, 0.18314816057682037, 0.26841995120048523, 0.865131676197052, 0.10721822828054428, 0.9045265316963196, 0.6400353312492371, 0.00881143007427454, 0.6625314950942993, 0.6400353312492371, 0.00881143007427454, 0.6625314950942993, 0.9497978687286377, 0.8955414295196533, 0.24246846139431, 0.007663476746529341, 0.18314816057682037, 0.26841995120048523, 0.007663476746529341, 0.18314816057682037, 0.26841995120048523, 0.865131676197052, 0.10721822828054428, 0.9045265316963196, 0.6400353312492371, 0.00881143007427454, 0.6625314950942993, 0.6400353312492371, 0.00881143007427454, 0.6625314950942993, 0.9497978687286377, 0.8955414295196533, 0.24246846139431, 0.007663476746529341, 0.18314816057682037, 0.26841995120048523, 0.007663476746529341, 0.18314816057682037, 0.26841995120048523, 0.865131676197052, 0.10721822828054428, 0.9045265316963196, 0.6400353312492371, 0.00881143007427454, 0.6625314950942993, 0.6400353312492371, 0.00881143007427454, 0.6625314950942993, 0.9497978687286377, 0.8955414295196533, 0.24246846139431, 0.007663476746529341, 0.18314816057682037, 0.26841995120048523, 0.007663476746529341, 0.18314816057682037, 0.26841995120048523, 0.865131676197052, 0.10721822828054428, 0.9045265316963196, 0.6400353312492371, 0.00881143007427454, 0.6625314950942993, 0.6400353312492371, 0.00881143007427454, 0.6625314950942993, 0.9497978687286377, 0.8955414295196533, 0.24246846139431, 0.007663476746529341, 0.18314816057682037, 0.26841995120048523, 0.007663476746529341, 0.18314816057682037, 0.26841995120048523, 0.865131676197052, 0.10721822828054428, 0.9045265316963196, 0.6400353312492371, 0.00881143007427454, 0.6625314950942993, 0.6400353312492371, 0.00881143007427454, 0.6625314950942993, 0.9497978687286377, 0.8955414295196533, 0.24246846139431, 0.007663476746529341, 0.18314816057682037, 0.26841995120048523, 0.007663476746529341, 0.18314816057682037, 0.26841995120048523, 0.865131676197052, 0.10721822828054428, 0.9045265316963196, 0.6400353312492371, 0.00881143007427454, 0.6625314950942993],
        "\$.scene.children[0].geometry.attributes.color.itemSize" => 3.0,
        "\$.scene.children[0].geometry.attributes.normal.array" => Float64[0.09733482450246811, -0.7840911149978638, 0.6129658222198486, -0.7719284296035767, 0.6290877461433411, 0.09151531755924225, -0.459014356136322, 0.05618143826723099, 0.8866506814956665, -0.459014356136322, 0.05618143826723099, 0.8866506814956665, -0.36859479546546936, 0.9295888543128967, 0.0015731746098026633, 0.09733482450246811, -0.7840911149978638, 0.6129658222198486, 0.25194504857063293, -0.6095776557922363, 0.7516241073608398, 0.964465320110321, 0.10004618018865585, 0.24453499913215637, 0.6692501902580261, -0.4315802752971649, -0.6048492789268494, 0.6692501902580261, -0.4315802752971649, -0.6048492789268494, 0.9227225184440613, -0.2785890996456146, 0.26640427112579346, 0.25194504857063293, -0.6095776557922363, 0.7516241073608398, -0.6896737217903137, 0.44631561636924744, -0.570221483707428, 0.18213453888893127, 0.15203602612018585, -0.9714484214782715, -0.34996843338012695, 0.8944671750068665, 0.27829936146736145, -0.34996843338012695, 0.8944671750068665, 0.27829936146736145, -0.5923761129379272, 0.6185279488563538, 0.5162495970726013, -0.6896737217903137, 0.44631561636924744, -0.570221483707428, 0.9481358528137207, -0.2751113176345825, 0.15922372043132782, -0.5531867146492004, -0.8184400200843811, 0.15537194907665253, 0.4615357220172882, -0.4862883388996124, -0.7419625520706177, 0.4615357220172882, -0.4862883388996124, -0.7419625520706177, -0.5339567065238953, -0.7560838460922241, 0.3784540295600891, 0.9481358528137207, -0.2751113176345825, 0.15922372043132782, 0.19212129712104797, 0.9389073848724365, -0.28555622696876526, 0.6270685195922852, 0.4819854199886322, -0.6119437217712402, -0.8352993726730347, -0.5451969504356384, -0.07095968723297119, -0.8352993726730347, -0.5451969504356384, -0.07095968723297119, -0.3812386393547058, 0.2431698888540268, -0.8919223546981812, 0.19212129712104797, 0.9389073848724365, -0.28555622696876526, 0.06341489404439926, -0.5539773106575012, 0.8301130533218384, -0.7920774221420288, 0.0021074297837913036, -0.6104170083999634, -0.5930343866348267, 0.3692888021469116, -0.7154970765113831, -0.5930343866348267, 0.3692888021469116, -0.7154970765113831, 0.6120268106460571, 0.2857918441295624, -0.737391471862793, 0.06341489404439926, -0.5539773106575012, 0.8301130533218384],
        "\$.scene.children[0].geometry.attributes.normal.itemSize" => 3.0,
        "\$.scene.children[0].geometry.attributes.position.array" => Float64[1.0, 1.0, 1.0, -1.0, 1.0, 1.0, -1.0, -1.0, 1.0, -1.0, -1.0, 1.0, 1.0, -1.0, 1.0, 1.0, 1.0, 1.0, 1.0, 1.0, -1.0, -1.0, 1.0, -1.0, -1.0, 1.0, 1.0, -1.0, 1.0, 1.0, 1.0, 1.0, 1.0, 1.0, 1.0, -1.0, 1.0, -1.0, -1.0, -1.0, -1.0, -1.0, -1.0, 1.0, -1.0, -1.0, 1.0, -1.0, 1.0, 1.0, -1.0, 1.0, -1.0, -1.0, 1.0, -1.0, 1.0, -1.0, -1.0, 1.0, -1.0, -1.0, -1.0, -1.0, -1.0, -1.0, 1.0, -1.0, -1.0, 1.0, -1.0, 1.0, 1.0, 1.0, -1.0, 1.0, 1.0, 1.0, 1.0, -1.0, 1.0, 1.0, -1.0, 1.0, 1.0, -1.0, -1.0, 1.0, 1.0, -1.0, -1.0, 1.0, 1.0, -1.0, 1.0, -1.0, -1.0, -1.0, -1.0, -1.0, -1.0, -1.0, -1.0, -1.0, 1.0, -1.0, 1.0, 1.0],
        "\$.scene.children[0].geometry.attributes.position.itemSize" => 3.0,
        "\$.scene.children[0].geometry.attributes.uv.array" => Float64[-0.6067000031471252, 0.900600016117096, 0.38280001282691956, -0.2709999978542328, 0.5364000201225281, 0.8342000246047974, 0.5364000201225281, 0.8342000246047974, 0.14830000698566437, -0.39570000767707825, -0.6067000031471252, 0.900600016117096, -0.5855000019073486, -0.11969999969005585, -0.9352999925613403, 0.9919999837875366, -0.32829999923706055, -0.6607999801635742, -0.32829999923706055, -0.6607999801635742, 0.7164999842643738, 0.41260001063346863, -0.5855000019073486, -0.11969999969005585, 0.5364000201225281, 0.8342000246047974, 0.14830000698566437, -0.39570000767707825, 0.03750000149011612, 0.07360000163316727, 0.03750000149011612, 0.07360000163316727, -0.9424999952316284, 0.5497000217437744, 0.5364000201225281, 0.8342000246047974, -0.32829999923706055, -0.6607999801635742, 0.7164999842643738, 0.41260001063346863, -0.6067000031471252, 0.900600016117096, -0.6067000031471252, 0.900600016117096, 0.38280001282691956, -0.2709999978542328, -0.32829999923706055, -0.6607999801635742, 0.03750000149011612, 0.07360000163316727, -0.9424999952316284, 0.5497000217437744, -0.5855000019073486, -0.11969999969005585, -0.5855000019073486, -0.11969999969005585, -0.9352999925613403, 0.9919999837875366, 0.03750000149011612, 0.07360000163316727, -0.6067000031471252, 0.900600016117096, 0.38280001282691956, -0.2709999978542328, 0.5364000201225281, 0.8342000246047974, 0.5364000201225281, 0.8342000246047974, 0.14830000698566437, -0.39570000767707825, -0.6067000031471252, 0.900600016117096],
        "\$.scene.children[0].geometry.attributes.uv.itemSize" => 2.0,
        "\$.scene.children[0].geometry.attributes.uv1.array" => Float64[0.007199999876320362, -0.03139999881386757, 0.23819999396800995, -0.24040000140666962, -0.7735999822616577, -0.35040000081062317, -0.7735999822616577, -0.35040000081062317, 0.46889999508857727, -0.3077000081539154, 0.007199999876320362, -0.03139999881386757, 0.9413999915122986, 0.7537999749183655, 0.10719999670982361, 0.4043000042438507, 0.23819999396800995, -0.24040000140666962, 0.23819999396800995, -0.24040000140666962, 0.007199999876320362, -0.03139999881386757, 0.9413999915122986, 0.7537999749183655, 0.8093000054359436, 0.7087000012397766, -0.4925000071525574, 0.5131000280380249, 0.10719999670982361, 0.4043000042438507, 0.10719999670982361, 0.4043000042438507, 0.9413999915122986, 0.7537999749183655, 0.8093000054359436, 0.7087000012397766, 0.46889999508857727, -0.3077000081539154, -0.7735999822616577, -0.35040000081062317, -0.4925000071525574, 0.5131000280380249, -0.4925000071525574, 0.5131000280380249, 0.8093000054359436, 0.7087000012397766, 0.46889999508857727, -0.3077000081539154, 0.9413999915122986, 0.7537999749183655, 0.007199999876320362, -0.03139999881386757, 0.46889999508857727, -0.3077000081539154, 0.46889999508857727, -0.3077000081539154, 0.8093000054359436, 0.7087000012397766, 0.9413999915122986, 0.7537999749183655, 0.23819999396800995, -0.24040000140666962, 0.10719999670982361, 0.4043000042438507, -0.4925000071525574, 0.5131000280380249, -0.4925000071525574, 0.5131000280380249, -0.7735999822616577, -0.35040000081062317, 0.23819999396800995, -0.24040000140666962],
        "\$.scene.children[0].geometry.attributes.uv1.itemSize" => 2.0,
        "\$.scene.children[0].geometry.groups#" => 4.0,
        "\$.scene.children[0].geometry.groups[0]" => Float64[0.0, 12.0, 0.0],
        "\$.scene.children[0].geometry.groups[1]" => Float64[12.0, 12.0, 1.0],
        "\$.scene.children[0].geometry.groups[2]" => Float64[24.0, 6.0, 1.0],
        "\$.scene.children[0].geometry.groups[3]" => Float64[30.0, 6.0, 0.0],
        "\$.scene.children[0].geometry.morph#" => 0.0,
        "\$.scene.children[0].material.alphaMap" => "null",
        "\$.scene.children[0].material.aoMap" => "null",
        "\$.scene.children[0].material.bumpMap" => "null",
        "\$.scene.children[0].material.bumpScale" => 1.0,
        "\$.scene.children[0].material.color" => Float64[0.6038273388475408, 0.6038273388475408, 0.6038273388475408],
        "\$.scene.children[0].material.displacementMap" => "null",
        "\$.scene.children[0].material.displacementScale" => 1.0,
        "\$.scene.children[0].material.emissive" => Float64[0.0, 0.0, 0.0],
        "\$.scene.children[0].material.emissiveIntensity" => 1.0,
        "\$.scene.children[0].material.emissiveMap" => "null",
        "\$.scene.children[0].material.envMap" => "null",
        "\$.scene.children[0].material.map" => "null",
        "\$.scene.children[0].material.normalMap" => "null",
        "\$.scene.children[0].material.opacity" => 1.0,
        "\$.scene.children[0].material.reflectivity" => 1.0,
        "\$.scene.children[0].material.shininess" => 30.0,
        "\$.scene.children[0].material.specular" => Float64[0.005605391621829108, 0.005605391621829108, 0.005605391621829108],
        "\$.scene.children[0].material.specularMap" => "null",
        "\$.scene.children[0].material.transparent" => false,
        "\$.scene.children[0].material.type" => "MeshPhongMaterial",
        "\$.scene.children[0].material.vertexColors" => true,
        "\$.scene.children[0].matrix" => Float64[1.0, 0.0, 0.0, 0.0, 0.0, 1.0, 0.0, 0.0, 0.0, 0.0, 1.0, 0.0, 0.0, 1.0, 0.0, 1.0],
        "\$.scene.children[0].morphNames#" => 0.0,
        "\$.scene.children[0].morphTargetInfluences#" => 0.0,
        "\$.scene.children[0].name" => "Cube",
        "\$.scene.children[0].type" => "Mesh",
        "\$.scene.children[0].userData.originalName" => "Cube",
        "\$.scene.children[1].children#" => 0.0,
        "\$.scene.children[1].geometry.attributes.color.array" => Float64[0.6400353312492371, 0.00881143007427454, 0.6625314950942993, 0.9497978687286377, 0.8955414295196533, 0.24246846139431, 0.007663476746529341, 0.18314816057682037, 0.26841995120048523, 0.007663476746529341, 0.18314816057682037, 0.26841995120048523, 0.865131676197052, 0.10721822828054428, 0.9045265316963196, 0.6400353312492371, 0.00881143007427454, 0.6625314950942993, 0.6400353312492371, 0.00881143007427454, 0.6625314950942993, 0.9497978687286377, 0.8955414295196533, 0.24246846139431, 0.007663476746529341, 0.18314816057682037, 0.26841995120048523, 0.007663476746529341, 0.18314816057682037, 0.26841995120048523, 0.865131676197052, 0.10721822828054428, 0.9045265316963196, 0.6400353312492371, 0.00881143007427454, 0.6625314950942993, 0.6400353312492371, 0.00881143007427454, 0.6625314950942993, 0.9497978687286377, 0.8955414295196533, 0.24246846139431, 0.007663476746529341, 0.18314816057682037, 0.26841995120048523, 0.007663476746529341, 0.18314816057682037, 0.26841995120048523, 0.865131676197052, 0.10721822828054428, 0.9045265316963196, 0.6400353312492371, 0.00881143007427454, 0.6625314950942993, 0.6400353312492371, 0.00881143007427454, 0.6625314950942993, 0.9497978687286377, 0.8955414295196533, 0.24246846139431, 0.007663476746529341, 0.18314816057682037, 0.26841995120048523, 0.007663476746529341, 0.18314816057682037, 0.26841995120048523, 0.865131676197052, 0.10721822828054428, 0.9045265316963196, 0.6400353312492371, 0.00881143007427454, 0.6625314950942993, 0.6400353312492371, 0.00881143007427454, 0.6625314950942993, 0.9497978687286377, 0.8955414295196533, 0.24246846139431, 0.007663476746529341, 0.18314816057682037, 0.26841995120048523, 0.007663476746529341, 0.18314816057682037, 0.26841995120048523, 0.865131676197052, 0.10721822828054428, 0.9045265316963196, 0.6400353312492371, 0.00881143007427454, 0.6625314950942993, 0.6400353312492371, 0.00881143007427454, 0.6625314950942993, 0.9497978687286377, 0.8955414295196533, 0.24246846139431, 0.007663476746529341, 0.18314816057682037, 0.26841995120048523, 0.007663476746529341, 0.18314816057682037, 0.26841995120048523, 0.865131676197052, 0.10721822828054428, 0.9045265316963196, 0.6400353312492371, 0.00881143007427454, 0.6625314950942993],
        "\$.scene.children[1].geometry.attributes.color.itemSize" => 3.0,
        "\$.scene.children[1].geometry.attributes.normal.array" => Float64[0.09733482450246811, -0.7840911149978638, 0.6129658222198486, -0.7719284296035767, 0.6290877461433411, 0.09151531755924225, -0.459014356136322, 0.05618143826723099, 0.8866506814956665, -0.459014356136322, 0.05618143826723099, 0.8866506814956665, -0.36859479546546936, 0.9295888543128967, 0.0015731746098026633, 0.09733482450246811, -0.7840911149978638, 0.6129658222198486, 0.25194504857063293, -0.6095776557922363, 0.7516241073608398, 0.964465320110321, 0.10004618018865585, 0.24453499913215637, 0.6692501902580261, -0.4315802752971649, -0.6048492789268494, 0.6692501902580261, -0.4315802752971649, -0.6048492789268494, 0.9227225184440613, -0.2785890996456146, 0.26640427112579346, 0.25194504857063293, -0.6095776557922363, 0.7516241073608398, -0.6896737217903137, 0.44631561636924744, -0.570221483707428, 0.18213453888893127, 0.15203602612018585, -0.9714484214782715, -0.34996843338012695, 0.8944671750068665, 0.27829936146736145, -0.34996843338012695, 0.8944671750068665, 0.27829936146736145, -0.5923761129379272, 0.6185279488563538, 0.5162495970726013, -0.6896737217903137, 0.44631561636924744, -0.570221483707428, 0.9481358528137207, -0.2751113176345825, 0.15922372043132782, -0.5531867146492004, -0.8184400200843811, 0.15537194907665253, 0.4615357220172882, -0.4862883388996124, -0.7419625520706177, 0.4615357220172882, -0.4862883388996124, -0.7419625520706177, -0.5339567065238953, -0.7560838460922241, 0.3784540295600891, 0.9481358528137207, -0.2751113176345825, 0.15922372043132782, 0.19212129712104797, 0.9389073848724365, -0.28555622696876526, 0.6270685195922852, 0.4819854199886322, -0.6119437217712402, -0.8352993726730347, -0.5451969504356384, -0.07095968723297119, -0.8352993726730347, -0.5451969504356384, -0.07095968723297119, -0.3812386393547058, 0.2431698888540268, -0.8919223546981812, 0.19212129712104797, 0.9389073848724365, -0.28555622696876526, 0.06341489404439926, -0.5539773106575012, 0.8301130533218384, -0.7920774221420288, 0.0021074297837913036, -0.6104170083999634, -0.5930343866348267, 0.3692888021469116, -0.7154970765113831, -0.5930343866348267, 0.3692888021469116, -0.7154970765113831, 0.6120268106460571, 0.2857918441295624, -0.737391471862793, 0.06341489404439926, -0.5539773106575012, 0.8301130533218384],
        "\$.scene.children[1].geometry.attributes.normal.itemSize" => 3.0,
        "\$.scene.children[1].geometry.attributes.position.array" => Float64[1.0, 1.0, 1.0, -1.0, 1.0, 1.0, -1.0, -1.0, 1.0, -1.0, -1.0, 1.0, 1.0, -1.0, 1.0, 1.0, 1.0, 1.0, 1.0, 1.0, -1.0, -1.0, 1.0, -1.0, -1.0, 1.0, 1.0, -1.0, 1.0, 1.0, 1.0, 1.0, 1.0, 1.0, 1.0, -1.0, 1.0, -1.0, -1.0, -1.0, -1.0, -1.0, -1.0, 1.0, -1.0, -1.0, 1.0, -1.0, 1.0, 1.0, -1.0, 1.0, -1.0, -1.0, 1.0, -1.0, 1.0, -1.0, -1.0, 1.0, -1.0, -1.0, -1.0, -1.0, -1.0, -1.0, 1.0, -1.0, -1.0, 1.0, -1.0, 1.0, 1.0, 1.0, -1.0, 1.0, 1.0, 1.0, 1.0, -1.0, 1.0, 1.0, -1.0, 1.0, 1.0, -1.0, -1.0, 1.0, 1.0, -1.0, -1.0, 1.0, 1.0, -1.0, 1.0, -1.0, -1.0, -1.0, -1.0, -1.0, -1.0, -1.0, -1.0, -1.0, 1.0, -1.0, 1.0, 1.0],
        "\$.scene.children[1].geometry.attributes.position.itemSize" => 3.0,
        "\$.scene.children[1].geometry.attributes.uv.array" => Float64[-0.6067000031471252, 0.900600016117096, 0.38280001282691956, -0.2709999978542328, 0.5364000201225281, 0.8342000246047974, 0.5364000201225281, 0.8342000246047974, 0.14830000698566437, -0.39570000767707825, -0.6067000031471252, 0.900600016117096, -0.5855000019073486, -0.11969999969005585, -0.9352999925613403, 0.9919999837875366, -0.32829999923706055, -0.6607999801635742, -0.32829999923706055, -0.6607999801635742, 0.7164999842643738, 0.41260001063346863, -0.5855000019073486, -0.11969999969005585, 0.5364000201225281, 0.8342000246047974, 0.14830000698566437, -0.39570000767707825, 0.03750000149011612, 0.07360000163316727, 0.03750000149011612, 0.07360000163316727, -0.9424999952316284, 0.5497000217437744, 0.5364000201225281, 0.8342000246047974, -0.32829999923706055, -0.6607999801635742, 0.7164999842643738, 0.41260001063346863, -0.6067000031471252, 0.900600016117096, -0.6067000031471252, 0.900600016117096, 0.38280001282691956, -0.2709999978542328, -0.32829999923706055, -0.6607999801635742, 0.03750000149011612, 0.07360000163316727, -0.9424999952316284, 0.5497000217437744, -0.5855000019073486, -0.11969999969005585, -0.5855000019073486, -0.11969999969005585, -0.9352999925613403, 0.9919999837875366, 0.03750000149011612, 0.07360000163316727, -0.6067000031471252, 0.900600016117096, 0.38280001282691956, -0.2709999978542328, 0.5364000201225281, 0.8342000246047974, 0.5364000201225281, 0.8342000246047974, 0.14830000698566437, -0.39570000767707825, -0.6067000031471252, 0.900600016117096],
        "\$.scene.children[1].geometry.attributes.uv.itemSize" => 2.0,
        "\$.scene.children[1].geometry.attributes.uv1.array" => Float64[0.007199999876320362, -0.03139999881386757, 0.23819999396800995, -0.24040000140666962, -0.7735999822616577, -0.35040000081062317, -0.7735999822616577, -0.35040000081062317, 0.46889999508857727, -0.3077000081539154, 0.007199999876320362, -0.03139999881386757, 0.9413999915122986, 0.7537999749183655, 0.10719999670982361, 0.4043000042438507, 0.23819999396800995, -0.24040000140666962, 0.23819999396800995, -0.24040000140666962, 0.007199999876320362, -0.03139999881386757, 0.9413999915122986, 0.7537999749183655, 0.8093000054359436, 0.7087000012397766, -0.4925000071525574, 0.5131000280380249, 0.10719999670982361, 0.4043000042438507, 0.10719999670982361, 0.4043000042438507, 0.9413999915122986, 0.7537999749183655, 0.8093000054359436, 0.7087000012397766, 0.46889999508857727, -0.3077000081539154, -0.7735999822616577, -0.35040000081062317, -0.4925000071525574, 0.5131000280380249, -0.4925000071525574, 0.5131000280380249, 0.8093000054359436, 0.7087000012397766, 0.46889999508857727, -0.3077000081539154, 0.9413999915122986, 0.7537999749183655, 0.007199999876320362, -0.03139999881386757, 0.46889999508857727, -0.3077000081539154, 0.46889999508857727, -0.3077000081539154, 0.8093000054359436, 0.7087000012397766, 0.9413999915122986, 0.7537999749183655, 0.23819999396800995, -0.24040000140666962, 0.10719999670982361, 0.4043000042438507, -0.4925000071525574, 0.5131000280380249, -0.4925000071525574, 0.5131000280380249, -0.7735999822616577, -0.35040000081062317, 0.23819999396800995, -0.24040000140666962],
        "\$.scene.children[1].geometry.attributes.uv1.itemSize" => 2.0,
        "\$.scene.children[1].geometry.groups#" => 4.0,
        "\$.scene.children[1].geometry.groups[0]" => Float64[0.0, 12.0, 0.0],
        "\$.scene.children[1].geometry.groups[1]" => Float64[12.0, 12.0, 1.0],
        "\$.scene.children[1].geometry.groups[2]" => Float64[24.0, 6.0, 1.0],
        "\$.scene.children[1].geometry.groups[3]" => Float64[30.0, 6.0, 0.0],
        "\$.scene.children[1].geometry.morph#" => 0.0,
        "\$.scene.children[1].material.alphaMap" => "null",
        "\$.scene.children[1].material.aoMap" => "null",
        "\$.scene.children[1].material.bumpMap" => "null",
        "\$.scene.children[1].material.bumpScale" => 1.0,
        "\$.scene.children[1].material.color" => Float64[0.6038273388475408, 0.6038273388475408, 0.6038273388475408],
        "\$.scene.children[1].material.displacementMap" => "null",
        "\$.scene.children[1].material.displacementScale" => 1.0,
        "\$.scene.children[1].material.emissive" => Float64[0.0, 0.0, 0.0],
        "\$.scene.children[1].material.emissiveIntensity" => 1.0,
        "\$.scene.children[1].material.emissiveMap" => "null",
        "\$.scene.children[1].material.envMap" => "null",
        "\$.scene.children[1].material.map" => "null",
        "\$.scene.children[1].material.normalMap" => "null",
        "\$.scene.children[1].material.opacity" => 1.0,
        "\$.scene.children[1].material.reflectivity" => 1.0,
        "\$.scene.children[1].material.shininess" => 30.0,
        "\$.scene.children[1].material.specular" => Float64[0.005605391621829108, 0.005605391621829108, 0.005605391621829108],
        "\$.scene.children[1].material.specularMap" => "null",
        "\$.scene.children[1].material.transparent" => false,
        "\$.scene.children[1].material.type" => "MeshPhongMaterial",
        "\$.scene.children[1].material.vertexColors" => true,
        "\$.scene.children[1].matrix" => Float64[1.0, 0.0, 0.0, 0.0, 0.0, 1.0, 0.0, 0.0, 0.0, 0.0, 1.0, 0.0, 0.0, 0.0, 0.0, 1.0],
        "\$.scene.children[1].morphNames#" => 0.0,
        "\$.scene.children[1].morphTargetInfluences#" => 0.0,
        "\$.scene.children[1].name" => "Twin",
        "\$.scene.children[1].type" => "Mesh",
        "\$.scene.children[1].userData.originalName" => "Twin",
        "\$.scene.matrix" => Float64[1.0, 0.0, 0.0, 0.0, 0.0, 1.0, 0.0, 0.0, 0.0, 0.0, 1.0, 0.0, 0.0, 0.0, 0.0, 1.0],
        "\$.scene.name" => "",
        "\$.scene.type" => "Group",
    ],
    "ngons.fbx" => Pair{String,Any}[
        "\$.animations#" => 0.0,
        "\$.scene.children#" => 1.0,
        "\$.scene.children[0].children#" => 0.0,
        "\$.scene.children[0].geometry.attributes.normal.array" => Float64[-0.5782493352890015, -0.5985008478164673, -0.554458737373352, 0.5841484665870667, -0.7933041453361511, 0.17157813906669617, 0.5326101183891296, -0.6319475173950195, 0.5629997849464417, 0.5326101183891296, -0.6319475173950195, 0.5629997849464417, -0.6098742485046387, -0.1832343190908432, -0.7710244059562683, -0.09993622452020645, 0.861909806728363, -0.4971158802509308, -0.09993622452020645, 0.861909806728363, -0.4971158802509308, -0.5782493352890015, -0.5985008478164673, -0.554458737373352, 0.5326101183891296, -0.6319475173950195, 0.5629997849464417, 0.07635175436735153, 0.04451189935207367, -0.9960868954658508, -0.34903237223625183, 0.679493248462677, 0.6453412175178528, 0.5879533886909485, -0.551302433013916, 0.5919260382652283, 0.5879533886909485, -0.551302433013916, 0.5919260382652283, -0.8341013789176941, -0.43935051560401917, 0.3335356116294861, 0.8242518305778503, -0.4761180877685547, -0.30646443367004395, 0.7399695515632629, -0.5530235767364502, -0.3828968405723572, 0.07635175436735153, 0.04451189935207367, -0.9960868954658508, 0.5879533886909485, -0.551302433013916, 0.5919260382652283, 0.5879533886909485, -0.551302433013916, 0.5919260382652283, 0.8242518305778503, -0.4761180877685547, -0.30646443367004395, 0.7399695515632629, -0.5530235767364502, -0.3828968405723572, 0.642488420009613, -0.012256878428161144, -0.7661973834037781, -0.06450138986110687, -0.4564616084098816, -0.8874019980430603, 0.09012317657470703, 0.6627214550971985, 0.7434232234954834, -0.6098742485046387, -0.1832343190908432, -0.7710244059562683, -0.09993622452020645, 0.861909806728363, -0.4971158802509308, -0.5782493352890015, -0.5985008478164673, -0.554458737373352],
        "\$.scene.children[0].geometry.attributes.normal.itemSize" => 3.0,
        "\$.scene.children[0].geometry.attributes.position.array" => Float64[1.0, 3.0, 0.0, 0.0, 2.0, 0.0, 0.0, 0.0, 0.0, 0.0, 0.0, 0.0, 2.0, 0.0, 0.0, 2.0, 2.0, 0.0, 2.0, 2.0, 0.0, 1.0, 3.0, 0.0, 0.0, 0.0, 0.0, 4.0, 3.0, 0.0, 3.0, 3.0, 0.0, 3.0, 0.0, 0.0, 3.0, 0.0, 0.0, 6.0, 0.0, 0.0, 6.0, 1.0, 0.0, 4.0, 1.0, 0.20000000298023224, 4.0, 3.0, 0.0, 3.0, 0.0, 0.0, 3.0, 0.0, 0.0, 6.0, 1.0, 0.0, 4.0, 1.0, 0.20000000298023224, 1.0, 5.0, 0.0, 0.0, 6.0, 0.0, 0.0, 5.0, 0.0, 2.0, 0.0, 0.0, 2.0, 2.0, 0.0, 1.0, 3.0, 0.0],
        "\$.scene.children[0].geometry.attributes.position.itemSize" => 3.0,
        "\$.scene.children[0].geometry.groups#" => 0.0,
        "\$.scene.children[0].geometry.morph#" => 0.0,
        "\$.scene.children[0].material.alphaMap" => "null",
        "\$.scene.children[0].material.aoMap" => "null",
        "\$.scene.children[0].material.bumpMap" => "null",
        "\$.scene.children[0].material.bumpScale" => 1.0,
        "\$.scene.children[0].material.color" => Float64[0.6038273388475408, 0.6038273388475408, 0.6038273388475408],
        "\$.scene.children[0].material.displacementMap" => "null",
        "\$.scene.children[0].material.displacementScale" => 1.0,
        "\$.scene.children[0].material.emissive" => Float64[0.0, 0.0, 0.0],
        "\$.scene.children[0].material.emissiveIntensity" => 1.0,
        "\$.scene.children[0].material.emissiveMap" => "null",
        "\$.scene.children[0].material.envMap" => "null",
        "\$.scene.children[0].material.map" => "null",
        "\$.scene.children[0].material.normalMap" => "null",
        "\$.scene.children[0].material.opacity" => 1.0,
        "\$.scene.children[0].material.reflectivity" => 1.0,
        "\$.scene.children[0].material.shininess" => 30.0,
        "\$.scene.children[0].material.specular" => Float64[0.005605391621829108, 0.005605391621829108, 0.005605391621829108],
        "\$.scene.children[0].material.specularMap" => "null",
        "\$.scene.children[0].material.transparent" => false,
        "\$.scene.children[0].material.type" => "MeshPhongMaterial",
        "\$.scene.children[0].material.vertexColors" => false,
        "\$.scene.children[0].matrix" => Float64[1.0, 0.0, 0.0, 0.0, 0.0, 1.0, 0.0, 0.0, 0.0, 0.0, 1.0, 0.0, 0.0, 0.0, 0.0, 1.0],
        "\$.scene.children[0].morphNames#" => 0.0,
        "\$.scene.children[0].morphTargetInfluences#" => 0.0,
        "\$.scene.children[0].name" => "Ngons",
        "\$.scene.children[0].type" => "Mesh",
        "\$.scene.children[0].userData.originalName" => "Ngons",
        "\$.scene.matrix" => Float64[1.0, 0.0, 0.0, 0.0, 0.0, 1.0, 0.0, 0.0, 0.0, 0.0, 1.0, 0.0, 0.0, 0.0, 0.0, 1.0],
        "\$.scene.name" => "",
        "\$.scene.type" => "Group",
    ],
    "runs.fbx" => Pair{String,Any}[
        "\$.animations#" => 0.0,
        "\$.scene.children#" => 1.0,
        "\$.scene.children[0].children#" => 0.0,
        "\$.scene.children[0].geometry.attributes.normal.array" => Float64[0.0, 0.0, 1.0, 0.0, 0.0, 1.0, 0.0, 0.0, 1.0, 0.0, 1.0, 0.0, 0.0, 1.0, 0.0, 0.0, 1.0, 0.0, 0.0, 0.0, 1.0, 0.0, 0.0, 1.0, 0.0, 0.0, 1.0, 0.0, 0.0, 1.0, 0.0, 0.0, 1.0, 0.0, 0.0, 1.0, 0.0, 1.0, 0.0, 0.0, 1.0, 0.0, 0.0, 1.0, 0.0],
        "\$.scene.children[0].geometry.attributes.normal.itemSize" => 3.0,
        "\$.scene.children[0].geometry.attributes.position.array" => Float64[0.0, 0.0, 0.0, 1.0, 0.0, 0.0, 1.0, 1.0, 0.0, 0.0, 0.0, 0.0, 1.0, 1.0, 0.0, 0.0, 1.0, 0.0, 1.0, 0.0, 0.0, 2.0, 0.0, 0.0, 2.0, 1.0, 0.0, 1.0, 0.0, 0.0, 2.0, 1.0, 0.0, 1.0, 1.0, 0.0, 0.0, 1.0, 0.0, 1.0, 1.0, 0.0, 2.0, 1.0, 0.0],
        "\$.scene.children[0].geometry.attributes.position.itemSize" => 3.0,
        "\$.scene.children[0].geometry.groups#" => 3.0,
        "\$.scene.children[0].geometry.groups[0]" => Float64[0.0, 6.0, 0.0],
        "\$.scene.children[0].geometry.groups[1]" => Float64[6.0, 3.0, 1.0],
        "\$.scene.children[0].geometry.groups[2]" => Float64[9.0, 6.0, 0.0],
        "\$.scene.children[0].geometry.morph#" => 0.0,
        "\$.scene.children[0].material.alphaMap" => "null",
        "\$.scene.children[0].material.aoMap" => "null",
        "\$.scene.children[0].material.bumpMap" => "null",
        "\$.scene.children[0].material.bumpScale" => 1.0,
        "\$.scene.children[0].material.color" => Float64[0.6038273388475408, 0.6038273388475408, 0.6038273388475408],
        "\$.scene.children[0].material.displacementMap" => "null",
        "\$.scene.children[0].material.displacementScale" => 1.0,
        "\$.scene.children[0].material.emissive" => Float64[0.0, 0.0, 0.0],
        "\$.scene.children[0].material.emissiveIntensity" => 1.0,
        "\$.scene.children[0].material.emissiveMap" => "null",
        "\$.scene.children[0].material.envMap" => "null",
        "\$.scene.children[0].material.map" => "null",
        "\$.scene.children[0].material.normalMap" => "null",
        "\$.scene.children[0].material.opacity" => 1.0,
        "\$.scene.children[0].material.reflectivity" => 1.0,
        "\$.scene.children[0].material.shininess" => 30.0,
        "\$.scene.children[0].material.specular" => Float64[0.005605391621829108, 0.005605391621829108, 0.005605391621829108],
        "\$.scene.children[0].material.specularMap" => "null",
        "\$.scene.children[0].material.transparent" => false,
        "\$.scene.children[0].material.type" => "MeshPhongMaterial",
        "\$.scene.children[0].material.vertexColors" => false,
        "\$.scene.children[0].matrix" => Float64[1.0, 0.0, 0.0, 0.0, 0.0, 1.0, 0.0, 0.0, 0.0, 0.0, 1.0, 0.0, 0.0, 0.0, 0.0, 1.0],
        "\$.scene.children[0].morphNames#" => 0.0,
        "\$.scene.children[0].morphTargetInfluences#" => 0.0,
        "\$.scene.children[0].name" => "Runs",
        "\$.scene.children[0].type" => "Mesh",
        "\$.scene.children[0].userData.originalName" => "Runs",
        "\$.scene.matrix" => Float64[1.0, 0.0, 0.0, 0.0, 0.0, 1.0, 0.0, 0.0, 0.0, 0.0, 1.0, 0.0, 0.0, 0.0, 0.0, 1.0],
        "\$.scene.name" => "",
        "\$.scene.type" => "Group",
    ],
    "morph.fbx" => Pair{String,Any}[
        "\$.animations#" => 0.0,
        "\$.scene.children#" => 1.0,
        "\$.scene.children[0].children#" => 0.0,
        "\$.scene.children[0].geometry.attributes.position.array" => Float64[7.0, 8.0, 5.0, 7.0, 8.0, 9.0, 7.0, 4.0, 9.0, 7.0, 4.0, 9.0, 7.0, 4.0, 5.0, 7.0, 8.0, 5.0, 3.0, 8.0, 5.0, 3.0, 8.0, 9.0, 7.0, 8.0, 9.0, 7.0, 8.0, 9.0, 7.0, 8.0, 5.0, 3.0, 8.0, 5.0, 3.0, 4.0, 5.0, 3.0, 4.0, 9.0, 3.0, 8.0, 9.0, 3.0, 8.0, 9.0, 3.0, 8.0, 5.0, 3.0, 4.0, 5.0, 7.0, 4.0, 5.0, 7.0, 4.0, 9.0, 3.0, 4.0, 9.0, 3.0, 4.0, 9.0, 3.0, 4.0, 5.0, 7.0, 4.0, 5.0, 3.0, 8.0, 5.0, 7.0, 8.0, 5.0, 7.0, 4.0, 5.0, 7.0, 4.0, 5.0, 3.0, 4.0, 5.0, 3.0, 8.0, 5.0, 7.0, 8.0, 9.0, 3.0, 8.0, 9.0, 3.0, 4.0, 9.0, 3.0, 4.0, 9.0, 7.0, 4.0, 9.0, 7.0, 8.0, 9.0],
        "\$.scene.children[0].geometry.attributes.position.itemSize" => 3.0,
        "\$.scene.children[0].geometry.groups#" => 0.0,
        "\$.scene.children[0].geometry.morph#" => 2.0,
        "\$.scene.children[0].geometry.morph[0]" => Float64[0.5, 0.0, 1.0, 0.0, 0.0, 0.0, 0.6000000238418579, 0.4000000059604645, -0.20000000298023224, 0.6000000238418579, 0.4000000059604645, -0.20000000298023224, 0.0, 0.0, 0.0, 0.5, 0.0, 1.0, 0.0, 0.0, 0.0, 0.0, 0.0, 0.0, 0.0, 0.0, 0.0, 0.0, 0.0, 0.0, 0.5, 0.0, 1.0, 0.0, 0.0, 0.0, -2.0, 0.0, -0.2469135820865631, 0.0, 0.0, 0.0, 0.0, 0.0, 0.0, 0.0, 0.0, 0.0, 0.0, 0.0, 0.0, -2.0, 0.0, -0.2469135820865631, 0.0, 0.0, 0.0, 0.6000000238418579, 0.4000000059604645, -0.20000000298023224, 0.0, 0.0, 0.0, 0.0, 0.0, 0.0, -2.0, 0.0, -0.2469135820865631, 0.0, 0.0, 0.0, 0.0, 0.0, 0.0, 0.5, 0.0, 1.0, 0.0, 0.0, 0.0, 0.0, 0.0, 0.0, -2.0, 0.0, -0.2469135820865631, 0.0, 0.0, 0.0, 0.0, 0.0, 0.0, 0.0, 0.0, 0.0, 0.0, 0.0, 0.0, 0.0, 0.0, 0.0, 0.6000000238418579, 0.4000000059604645, -0.20000000298023224, 0.0, 0.0, 0.0],
        "\$.scene.children[0].geometry.morph[1]" => Float64[0.0, 0.0, 0.0, 0.0, -2.0, 0.0, 0.0, 0.0, 0.0, 0.0, 0.0, 0.0, 0.0, 0.0, 0.0, 0.0, 0.0, 0.0, 0.0, 0.0, 0.0, 0.0, 0.0, 0.0, 0.0, -2.0, 0.0, 0.0, -2.0, 0.0, 0.0, 0.0, 0.0, 0.0, 0.0, 0.0, 0.0, 0.0, 0.0, 0.0, 0.0, 0.0, 0.0, 0.0, 0.0, 0.0, 0.0, 0.0, 0.0, 0.0, 0.0, 0.0, 0.0, 0.0, 0.0, 0.0, 0.0, 0.0, 0.0, 0.0, 0.0, 0.0, 0.0, 0.0, 0.0, 0.0, 0.0, 0.0, 0.0, 0.0, 0.0, 0.0, 0.0, 0.0, 0.0, 0.0, 0.0, 0.0, 0.0, 0.0, 0.0, 0.0, 0.0, 0.0, 0.0, 0.0, 0.0, 0.0, 0.0, 0.0, 0.0, -2.0, 0.0, 0.0, 0.0, 0.0, 0.0, 0.0, 0.0, 0.0, 0.0, 0.0, 0.0, 0.0, 0.0, 0.0, -2.0, 0.0],
        "\$.scene.children[0].material.alphaMap" => "null",
        "\$.scene.children[0].material.aoMap" => "null",
        "\$.scene.children[0].material.bumpMap" => "null",
        "\$.scene.children[0].material.bumpScale" => 1.0,
        "\$.scene.children[0].material.color" => Float64[0.6038273388475408, 0.6038273388475408, 0.6038273388475408],
        "\$.scene.children[0].material.displacementMap" => "null",
        "\$.scene.children[0].material.displacementScale" => 1.0,
        "\$.scene.children[0].material.emissive" => Float64[0.0, 0.0, 0.0],
        "\$.scene.children[0].material.emissiveIntensity" => 1.0,
        "\$.scene.children[0].material.emissiveMap" => "null",
        "\$.scene.children[0].material.envMap" => "null",
        "\$.scene.children[0].material.map" => "null",
        "\$.scene.children[0].material.normalMap" => "null",
        "\$.scene.children[0].material.opacity" => 1.0,
        "\$.scene.children[0].material.reflectivity" => 1.0,
        "\$.scene.children[0].material.shininess" => 30.0,
        "\$.scene.children[0].material.specular" => Float64[0.005605391621829108, 0.005605391621829108, 0.005605391621829108],
        "\$.scene.children[0].material.specularMap" => "null",
        "\$.scene.children[0].material.transparent" => false,
        "\$.scene.children[0].material.type" => "MeshPhongMaterial",
        "\$.scene.children[0].material.vertexColors" => false,
        "\$.scene.children[0].matrix" => Float64[1.0, 0.0, 0.0, 0.0, 0.0, 1.0, 0.0, 0.0, 0.0, 0.0, 1.0, 0.0, 0.0, 0.0, 0.0, 1.0],
        "\$.scene.children[0].morphNames#" => 2.0,
        "\$.scene.children[0].morphNames[0]" => "Smile",
        "\$.scene.children[0].morphNames[1]" => "Frown",
        "\$.scene.children[0].morphTargetInfluences" => Float64[0.0, 0.0],
        "\$.scene.children[0].name" => "Face",
        "\$.scene.children[0].type" => "Mesh",
        "\$.scene.children[0].userData.originalName" => "Face",
        "\$.scene.matrix" => Float64[1.0, 0.0, 0.0, 0.0, 0.0, 1.0, 0.0, 0.0, 0.0, 0.0, 1.0, 0.0, 0.0, 0.0, 0.0, 1.0],
        "\$.scene.name" => "",
        "\$.scene.type" => "Group",
    ],
    "nurbs.fbx" => Pair{String,Any}[
        "\$.animations#" => 0.0,
        "\$.scene.children#" => 2.0,
        "\$.scene.children[0].children#" => 0.0,
        "\$.scene.children[0].geometry.attributes.position.array" => Float64[0.0, 0.0, 0.0, 0.10144579410552979, 0.18659406900405884, 0.0032539565581828356, 0.2049168199300766, 0.34631237387657166, 0.012660090811550617, 0.309171587228775, 0.4795365035533905, 0.027613412588834763, 0.41307491064071655, 0.5872143507003784, 0.047439977526664734, 0.515625, 0.6707589030265808, 0.0714285746216774, 0.6159695982933044, 0.7319391369819641, 0.09885931760072708, 0.7134121060371399, 0.7727721333503723, 0.12902778387069702, 0.807409405708313, 0.7954235672950745, 0.16126395761966705, 0.8975631594657898, 0.8021209239959717, 0.19494584202766418, 0.9836065769195557, 0.7950819730758667, 0.2295081913471222, 1.065388560295105, 0.7764591574668884, 0.264446884393692, 1.1428571939468384, 0.7482993006706238, 0.29931971430778503, 1.2160422801971436, 0.7125169634819031, 0.33374476432800293, 1.2850404977798462, 0.6708791851997375, 0.3673962950706482, 1.350000023841858, 0.625, 0.4000000059604645, 1.4111084938049316, 0.5763421058654785, 0.4313269853591919, 1.4685826301574707, 0.52622389793396, 0.4611877202987671, 1.5226585865020752, 0.4758308231830597, 0.48942598700523376, 1.5735859870910645, 0.42622849345207214, 0.5159127116203308, 1.6216216087341309, 0.37837839126586914, 0.5405405163764954, 1.6670258045196533, 0.33315372467041016, 0.5632184147834778, 1.7100597620010376, 0.2913563549518585, 0.5838665962219238, 1.750983476638794, 0.253733366727829, 0.6024121046066284, 1.790055274963379, 0.2209944725036621, 0.6187845468521118, 1.8275316953659058, 0.19382911920547485, 0.6329113841056824, 1.8636683225631714, 0.17292439937591553, 0.6447144150733948, 1.89872145652771, 0.15898385643959045, 0.654105007648468, 1.9329497814178467, 0.15274746716022491, 0.6609799861907959, 1.9666180610656738, 0.15501408278942108, 0.6652165055274963, 2.0, 0.1666666716337204, 0.6666666865348816, 2.033381938934326, 0.18834659457206726, 0.6652659773826599, 2.0670502185821533, 0.21940091252326965, 0.6613767147064209, 2.10127854347229, 0.25891655683517456, 0.6554508805274963, 2.136331796646118, 0.3060435652732849, 0.647926926612854, 2.172468423843384, 0.359968364238739, 0.6392405033111572, 2.209944725036621, 0.41988950967788696, 0.6298342347145081, 2.249016523361206, 0.4849953353404999, 0.6201666593551636, 2.289940118789673, 0.5544424653053284, 0.6107206344604492, 2.3329741954803467, 0.6273347735404968, 0.602011501789093, 2.378378391265869, 0.7027027010917664, 0.5945945978164673, 2.4264140129089355, 0.7794824838638306, 0.5890727043151855, 2.477341413497925, 0.8564954400062561, 0.5861027240753174, 2.5314173698425293, 0.9324276447296143, 0.5864014625549316, 2.5888915061950684, 1.0058099031448364, 0.5907506346702576, 2.6500000953674316, 1.0750000476837158, 0.6000000238418579, 2.7149593830108643, 1.1381666660308838, 0.6150683164596558, 2.7839577198028564, 1.1932778358459473, 0.6369414925575256, 2.857142925262451, 1.2380952835083008, 0.6666666865348816, 2.9346113204956055, 1.270175814628601, 0.705341637134552, 3.0163934230804443, 1.2868852615356445, 0.7540983557701111, 3.1024367809295654, 1.2854242324829102, 0.8140794038772583, 3.1925904750823975, 1.2628711462020874, 0.8864069581031799, 3.286587953567505, 1.2162445783615112, 0.972143292427063, 3.384030342102051, 1.1425855159759521, 1.072243332862854, 3.484375, 1.0390625, 1.1875, 3.5869250297546387, 0.9030951857566833, 1.3184841871261597, 3.690828323364258, 0.7324950695037842, 1.4654831886291504, 3.7950832843780518, 0.5256146192550659, 1.6284410953521729, 3.8985543251037598, 0.28149497509002686, 1.806907296180725, 4.0, 0.0, 2.0],
        "\$.scene.children[0].geometry.attributes.position.itemSize" => 3.0,
        "\$.scene.children[0].geometry.groups#" => 0.0,
        "\$.scene.children[0].geometry.morph#" => 0.0,
        "\$.scene.children[0].material.alphaMap" => "null",
        "\$.scene.children[0].material.aoMap" => "null",
        "\$.scene.children[0].material.bumpMap" => "null",
        "\$.scene.children[0].material.bumpScale" => "null",
        "\$.scene.children[0].material.color" => Float64[0.033104766565152086, 0.0, 1.0],
        "\$.scene.children[0].material.displacementMap" => "null",
        "\$.scene.children[0].material.displacementScale" => "null",
        "\$.scene.children[0].material.emissive" => "null",
        "\$.scene.children[0].material.emissiveIntensity" => "null",
        "\$.scene.children[0].material.emissiveMap" => "null",
        "\$.scene.children[0].material.envMap" => "null",
        "\$.scene.children[0].material.linewidth" => 1.0,
        "\$.scene.children[0].material.map" => "null",
        "\$.scene.children[0].material.normalMap" => "null",
        "\$.scene.children[0].material.opacity" => 1.0,
        "\$.scene.children[0].material.reflectivity" => "null",
        "\$.scene.children[0].material.shininess" => "null",
        "\$.scene.children[0].material.specular" => "null",
        "\$.scene.children[0].material.specularMap" => "null",
        "\$.scene.children[0].material.transparent" => false,
        "\$.scene.children[0].material.type" => "LineBasicMaterial",
        "\$.scene.children[0].material.vertexColors" => false,
        "\$.scene.children[0].matrix" => Float64[1.0, 0.0, 0.0, 0.0, 0.0, 1.0, 0.0, 0.0, 0.0, 0.0, 1.0, 0.0, 0.0, 0.0, 0.0, 1.0],
        "\$.scene.children[0].morphNames#" => 0.0,
        "\$.scene.children[0].morphTargetInfluences#" => 0.0,
        "\$.scene.children[0].name" => "OpenCurve",
        "\$.scene.children[0].type" => "Line",
        "\$.scene.children[0].userData.originalName" => "OpenCurve",
        "\$.scene.children[1].children#" => 0.0,
        "\$.scene.children[1].geometry.attributes.position.array" => Float64[0.5, 0.5, 0.0, 0.4444444477558136, 0.5524691343307495, 0.0007716049440205097, 0.3888888955116272, 0.5987654328346252, 0.003086419776082039, 0.3333333432674408, 0.6388888955116272, 0.0069444444961845875, 0.2777777910232544, 0.6728395223617554, 0.012345679104328156, 0.2222222238779068, 0.7006173133850098, 0.019290123134851456, 0.1666666716337204, 0.7222222089767456, 0.02777777798473835, 0.1111111119389534, 0.7376543283462524, 0.03780864179134369, 0.0555555559694767, 0.7469135522842407, 0.04938271641731262, 0.0, 0.75, 0.0625, -0.0555555559694767, 0.7469135522842407, 0.07716049253940582, -0.1111111119389534, 0.7376543283462524, 0.09336419403553009, -0.1666666716337204, 0.7222222089767456, 0.1111111119389534, -0.2222222238779068, 0.7006173133850098, 0.13040123879909515, -0.2777777910232544, 0.6728395223617554, 0.15123456716537476, -0.3333333432674408, 0.6388888955116272, 0.1736111044883728, -0.3888888955116272, 0.5987654328346252, 0.1975308656692505, -0.4444444477558136, 0.5524691343307495, 0.22299382090568542, -0.5, 0.5, 0.25, -0.5524691343307495, 0.4444444477558136, 0.27623456716537476, -0.5987654328346252, 0.3888888955116272, 0.2993827164173126, -0.6388888955116272, 0.3333333432674408, 0.3194444477558136, -0.6728395223617554, 0.2777777910232544, 0.3364197611808777, -0.7006173133850098, 0.2222222238779068, 0.3503086566925049, -0.7222222089767456, 0.1666666716337204, 0.3611111044883728, -0.7376543283462524, 0.1111111119389534, 0.3688271641731262, -0.7469135522842407, 0.0555555559694767, 0.37345677614212036, -0.75, 0.0, 0.375, -0.7469135522842407, -0.0555555559694767, 0.37345677614212036, -0.7376543283462524, -0.1111111119389534, 0.3688271641731262, -0.7222222089767456, -0.1666666716337204, 0.3611111044883728, -0.7006173133850098, -0.2222222238779068, 0.3503086566925049, -0.6728395223617554, -0.2777777910232544, 0.3364197611808777, -0.6388888955116272, -0.3333333432674408, 0.3194444477558136, -0.5987654328346252, -0.3888888955116272, 0.2993827164173126, -0.5524691343307495, -0.4444444477558136, 0.27623456716537476, -0.5, -0.5, 0.25, -0.4444444477558136, -0.5524691343307495, 0.22299382090568542, -0.3888888955116272, -0.5987654328346252, 0.1975308656692505, -0.3333333432674408, -0.6388888955116272, 0.1736111044883728, -0.2777777910232544, -0.6728395223617554, 0.15123456716537476, -0.2222222238779068, -0.7006173133850098, 0.13040123879909515, -0.1666666716337204, -0.7222222089767456, 0.1111111119389534, -0.1111111119389534, -0.7376543283462524, 0.09336419403553009, -0.0555555559694767, -0.7469135522842407, 0.07716049253940582, 0.0, -0.75, 0.0625, 0.0555555559694767, -0.7469135522842407, 0.04938271641731262, 0.1111111119389534, -0.7376543283462524, 0.03780864179134369, 0.1666666716337204, -0.7222222089767456, 0.02777777798473835, 0.2222222238779068, -0.7006173133850098, 0.019290123134851456, 0.2777777910232544, -0.6728395223617554, 0.012345679104328156, 0.3333333432674408, -0.6388888955116272, 0.0069444444961845875, 0.3888888955116272, -0.5987654328346252, 0.003086419776082039, 0.4444444477558136, -0.5524691343307495, 0.0007716049440205097, 0.5, -0.5, 0.0, 0.5524691343307495, -0.4444444477558136, 0.0, 0.5987654328346252, -0.3888888955116272, 0.0, 0.6388888955116272, -0.3333333432674408, 0.0, 0.6728395223617554, -0.2777777910232544, 0.0, 0.7006173133850098, -0.2222222238779068, 0.0, 0.7222222089767456, -0.1666666716337204, 0.0, 0.7376543283462524, -0.1111111119389534, 0.0, 0.7469135522842407, -0.0555555559694767, 0.0, 0.75, 0.0, 0.0, 0.7469135522842407, 0.0555555559694767, 0.0, 0.7376543283462524, 0.1111111119389534, 0.0, 0.7222222089767456, 0.1666666716337204, 0.0, 0.7006173133850098, 0.2222222238779068, 0.0, 0.6728395223617554, 0.2777777910232544, 0.0, 0.6388888955116272, 0.3333333432674408, 0.0, 0.5987654328346252, 0.3888888955116272, 0.0, 0.5524691343307495, 0.4444444477558136, 0.0, 0.5, 0.5, 0.0],
        "\$.scene.children[1].geometry.attributes.position.itemSize" => 3.0,
        "\$.scene.children[1].geometry.groups#" => 0.0,
        "\$.scene.children[1].geometry.morph#" => 0.0,
        "\$.scene.children[1].material.alphaMap" => "null",
        "\$.scene.children[1].material.aoMap" => "null",
        "\$.scene.children[1].material.bumpMap" => "null",
        "\$.scene.children[1].material.bumpScale" => "null",
        "\$.scene.children[1].material.color" => Float64[0.033104766565152086, 0.0, 1.0],
        "\$.scene.children[1].material.displacementMap" => "null",
        "\$.scene.children[1].material.displacementScale" => "null",
        "\$.scene.children[1].material.emissive" => "null",
        "\$.scene.children[1].material.emissiveIntensity" => "null",
        "\$.scene.children[1].material.emissiveMap" => "null",
        "\$.scene.children[1].material.envMap" => "null",
        "\$.scene.children[1].material.linewidth" => 1.0,
        "\$.scene.children[1].material.map" => "null",
        "\$.scene.children[1].material.normalMap" => "null",
        "\$.scene.children[1].material.opacity" => 1.0,
        "\$.scene.children[1].material.reflectivity" => "null",
        "\$.scene.children[1].material.shininess" => "null",
        "\$.scene.children[1].material.specular" => "null",
        "\$.scene.children[1].material.specularMap" => "null",
        "\$.scene.children[1].material.transparent" => false,
        "\$.scene.children[1].material.type" => "LineBasicMaterial",
        "\$.scene.children[1].material.vertexColors" => false,
        "\$.scene.children[1].matrix" => Float64[1.0, 0.0, 0.0, 0.0, 0.0, 1.0, 0.0, 0.0, 0.0, 0.0, 1.0, 0.0, 0.0, 0.0, 0.0, 1.0],
        "\$.scene.children[1].morphNames#" => 0.0,
        "\$.scene.children[1].morphTargetInfluences#" => 0.0,
        "\$.scene.children[1].name" => "Loop",
        "\$.scene.children[1].type" => "Line",
        "\$.scene.children[1].userData.originalName" => "Loop",
        "\$.scene.matrix" => Float64[1.0, 0.0, 0.0, 0.0, 0.0, 1.0, 0.0, 0.0, 0.0, 0.0, 1.0, 0.0, 0.0, 0.0, 0.0, 1.0],
        "\$.scene.name" => "",
        "\$.scene.type" => "Group",
    ],
    "unused_geometry.fbx" => Pair{String,Any}[
        "\$.animations#" => 0.0,
        "\$.scene.children#" => 0.0,
        "\$.scene.matrix" => Float64[1.0, 0.0, 0.0, 0.0, 0.0, 1.0, 0.0, 0.0, 0.0, 0.0, 1.0, 0.0, 0.0, 0.0, 0.0, 1.0],
        "\$.scene.name" => "N",
        "\$.scene.type" => "Group",
        "\$.scene.userData.originalName" => "N",
    ],
)


# ---- stage 4 fixtures: materials, textures, images and skins ----
# Small PNG images (Diff3D's own encoder) for embedded and external textures.
fbx_test_image(h, w, seed) = [round(((r * 7 + c * 13 + ch * 5 + seed) % 17) / 16; digits=4) for r in 1:h, c in 1:w, ch in 1:3]
const FBX_EMBEDDED_PNG = Diff3D._png_encode_bytes(fbx_test_image(2, 4, 1))
const FBX_EXTERNAL_PNG = Diff3D._png_encode_bytes(fbx_test_image(4, 8, 2))

FVideo(id, name, children...) = FNode("Video", Int64(id), FName("Video", name), "Clip";
                                      children=FNodeT[FNode("Type", "Clip"), children...])
FTex(id, name, filename, props...) =
    FNode("Texture", Int64(id), FName("Texture", name), "";
          children=FNodeT[FNode("Type", "TextureVideoClip"), FNode("Version", Int32(202)), P70(props...),
                          FNode("FileName", filename), FNode("RelativeFilename", filename)])
FMat(id, name, shading, props...) =
    FNode("Material", Int64(id), FName("Material", name), "";
          children=FNodeT[FNode("Version", Int32(102)), (shading === nothing ? FNodeT[] : FNodeT[FNode("ShadingModel", shading)])...,
                          P70(props...)])
FVec(name, x, y, z) = FP(name, "Vector", "", "A", Float64(x), Float64(y), Float64(z))   # a texture's Scaling and Translation

# Three materials on one cube (a three.js material array, a Diff3D Group of
# three meshes) and the Lambert one shared with a second, colourless mesh;
# every texture relationship parseParameters reads, a LayeredTexture, an
# embedded and an external image, an image name shared with an embedded one
# and an unused material and texture.
function fbx_material_scene()
    plane = FGeo(11, "Plane", FA("Vertices", Float64[0, 0, 0, 1, 0, 0, 0, 1, 0]), FA("PolygonVertexIndex", Int32[0, 1, ~2]))
    phong = FMat(200, "Phong", "phong", FV3("Diffuse", 0.8, 0.2, 0.1), FCol("DiffuseColor", 0.1, 0.1, 0.1),
                 FV3("Emissive", 0.1, 0.3, 0.5), FD("EmissiveFactor", 0.75), FV3("Specular", 0.5, 0.6, 0.7),
                 FD("Shininess", 42.5), FD("ReflectionFactor", 0.3), FD("TransparencyFactor", 0.25),
                 FD("BumpFactor", 0.6), FD("DisplacementFactor", 2.5))
    lambert = FMat(201, "Lambert", "Lambert", FCol("DiffuseColor", 0.2, 0.4, 0.6),
                   FP("EmissiveColor", "ColorRGB", "Color", "", 0.05, 0.0, 0.02), FD("Opacity", 0.5),
                   FD("Shininess", 50), FD("ReflectionFactor", 0.9), FV3("Specular", 1, 0, 0))
    other = FMat(202, "Other", nothing, FP("ShadingModel", "KString", "", "", "unknown"),
                 FCol("SpecularColor", 0.9, 0.8, 0.7), FD("TransparencyFactor", 1.0), FD("Opacity", 0.8))
    unused = FMat(203, "Unused", "phong", FP("Opacity", "KString", "", "", "x"))   # skipped unread (540-541)
    objects = FNodeT[FModel(1, "Cube", "Mesh"), FModel(2, "Plane", "Mesh", FV("Lcl Translation", 3, 0, 0)),
        FGeo(10, "CubeGeo", FA("Vertices", FBX_CUBE_VERTICES), FA("PolygonVertexIndex", FBX_CUBE_POLYGONS),
             FLayer("LayerElementColor", 0, "ByPolygonVertex", "IndexToDirect",
                    FA("Colors", abs.(fbx_unit_values(16, 4))), FA("ColorIndex", Int32[k % 4 for k in 0:23])),
             FLayer("LayerElementUV", 0, "ByPolygonVertex", "IndexToDirect", FA("UV", fbx_unit_values(20, 2)),
                    FA("UVIndex", Int32[(k * 7) % 10 for k in 0:23])),
             FLayer("LayerElementMaterial", 0, "ByPolygon", "IndexToDirect", FA("Materials", Int32[0, 0, 1, 1, 2, 0]))),
        plane, phong, lambert, other, unused,
        FVideo(400, "Embedded", FNode("RelativeFilename", "emb.png"), FNode("Filename", "C:\\art\\emb.png"), FNode("Content", FRaw(FBX_EMBEDDED_PNG))),
        FVideo(401, "External", FNode("RelativeFilename", ""), FNode("Filename", "C:\\art\\tex\\ext.png")),
        FVideo(402, "SameName", FNode("RelativeFilename", "emb.png")),
        FTex(300, "Diffuse", "emb.png", FE("WrapModeU", 1), FE("WrapModeV", 0), FVec("Scaling", 2, 3, 1), FVec("Translation", 0.5, 0.25, 0)),
        FTex(301, "Height", "ext.png", FE("WrapModeV", 2)),
        FTex(302, "Spec", "emb.png"),
        FTex(303, "Env", "ext.png"),
        FTex(304, "Placeholder", "none.png"),
        FNode("LayeredTexture", Int64(350), FName("LayeredTexture", "Layers"), ""; children=FNodeT[FNode("Version", Int32(101))])]
    conns = FNodeT[FC("OO", 1, 0), FC("OO", 2, 0), FC("OO", 10, 1), FC("OO", 11, 2),
                   FC("OO", 200, 1), FC("OO", 201, 1), FC("OO", 202, 1), FC("OO", 201, 2),
                   FC("OO", 400, 300), FC("OO", 401, 301), FC("OO", 402, 302), FC("OO", 401, 303), FC("OO", 300, 350),
                   FC("OP", 300, 200, "DiffuseColor"), FC("OP", 301, 200, "Bump"), FC("OP", 301, 200, "NormalMap"),
                   FC("OP", 301, 200, "Maya|TEX_ao_map"), FC("OP", 301, 200, "DisplacementColor"),
                   FC("OP", 301, 200, "TransparentColor"), FC("OP", 302, 200, "SpecularColor"),
                   FC("OP", 302, 200, "EmissiveColor"), FC("OP", 301, 200, "AmbientColor"),
                   FC("OP", 303, 201, "ReflectionColor"), FC("OP", 304, 201, "ShininessExponent"),
                   FC("OP", 350, 202, "Maya|TEX_color_map"), FC("OP", 300, 202, "Maya|TEX_normal_map"),
                   FC("OP", 301, 202, "TransparencyFactor")]
    fbx_file(objects, conns)
end

# A column-major 4x4 matrix: rotation about X by `deg`, then translation.
function fbx_link(deg, tx, ty, tz)
    c, s = cosd(deg), sind(deg)
    Float64[1, 0, 0, 0, 0, c, s, 0, 0, -s, c, 0, tx, ty, tz, 1]
end

# A two-bone skin on a cube drawn with two materials (a Group of two
# SkinnedMeshes sharing one Skeleton in Diff3D), used by two models.
function fbx_skin_scene()
    cluster(id, name, idx, w, link) =
        FNode("Deformer", Int64(id), FName("SubDeformer", name), "Cluster";
              children=FNodeT[FNode("Version", Int32(100)), FA("Indexes", Int32.(idx)), FA("Weights", Float64.(w)),
                              FA("Transform", fbx_link(0, 0, 0, 0)), FA("TransformLink", link)])
    objects = FNodeT[
        FModel(1, "Rig", "Null", FV("Lcl Translation", 0, 1, 0), FV("Lcl Rotation", 0, 30, 0)),
        FModel(2, "Hip", "LimbNode", FV("Lcl Translation", 0, 0.5, 0)),
        FModel(3, "Knee", "LimbNode", FV("Lcl Translation", 0, -1, 0), FV("Lcl Rotation", 20, 0, 0)),
        FModel(4, "Body", "Mesh", FV("Lcl Translation", 0.2, 0, 0), FV("Lcl Scaling", 1.5, 1.5, 1.5)),
        FModel(5, "Copy", "Mesh", FV("Lcl Translation", -3, 0, 0)),
        FGeo(10, "SkinGeo", FA("Vertices", FBX_CUBE_VERTICES), FA("PolygonVertexIndex", FBX_CUBE_POLYGONS),
             FLayer("LayerElementMaterial", 0, "ByPolygon", "IndexToDirect", FA("Materials", Int32[0, 0, 1, 1, 0, 1]))),
        FMat(200, "A", "phong", FCol("DiffuseColor", 1, 0, 0)), FMat(201, "B", "lambert", FCol("DiffuseColor", 0, 1, 0)),
        FNode("Deformer", Int64(20), FName("Deformer", "Skin"), "Skin"; children=FNodeT[FNode("Version", Int32(101))]),
        cluster(21, "HipCluster", [0, 1, 2, 3, 4, 5], [1, 1, 0.5, 0.5, 0.25, 0], fbx_link(0, 0, 1.5, 0)),
        cluster(22, "KneeCluster", [2, 3, 4, 5, 6], [0.5, 0.5, 0.75, 1, 1], fbx_link(20, 0, 0.5, 0.1))]
    conns = FNodeT[FC("OO", 1, 0), FC("OO", 2, 1), FC("OO", 3, 2), FC("OO", 4, 1), FC("OO", 5, 0),
                   FC("OO", 10, 4), FC("OO", 10, 5), FC("OO", 200, 4), FC("OO", 201, 4), FC("OO", 200, 5), FC("OO", 201, 5),
                   FC("OO", 20, 10), FC("OO", 21, 20), FC("OO", 22, 20), FC("OO", 2, 21), FC("OO", 3, 22)]
    fbx_file(objects, conns)
end

# A one-triangle mesh with one material, for the rejection tests.
function fbx_bad_material(mat, extra_objects=FNodeT[], extra_conns=FNodeT[])
    fbx_file(FNodeT[FModel(1, "M", "Mesh"),
                    FGeo(10, "G", FA("Vertices", Float64[0, 0, 0, 1, 0, 0, 0, 1, 0]), FA("PolygonVertexIndex", Int32[0, 1, ~2])),
                    mat, extra_objects...],
             FNodeT[FC("OO", 1, 0), FC("OO", 10, 1), FC("OO", 200, 1), extra_conns...])
end
fbx_textured(video_children, rel="DiffuseColor"; shading="phong", filename="t.png") =
    fbx_bad_material(FMat(200, "M", shading), FNodeT[FVideo(400, "V", video_children...), FTex(300, "T", filename)],
                     FNodeT[FC("OO", 400, 300), FC("OP", 300, 200, rel)])

# three.js r186 output (scene.mjs) for the fixtures above.
const FBX_MATERIAL_ORACLE = Dict{String,Vector{Pair{String,Any}}}(
    "materials.fbx" => Pair{String,Any}[
        "\$.animations#" => 0.0,
        "\$.scene.children#" => 2.0,
        "\$.scene.children[0].children#" => 0.0,
        "\$.scene.children[0].geometry.attributes.color.array" => Float64[0.6400353312492371, 0.00881143007427454, 0.6625314950942993, 0.9497978687286377, 0.8955414295196533, 0.24246846139431, 0.007663476746529341, 0.18314816057682037, 0.26841995120048523, 0.007663476746529341, 0.18314816057682037, 0.26841995120048523, 0.865131676197052, 0.10721822828054428, 0.9045265316963196, 0.6400353312492371, 0.00881143007427454, 0.6625314950942993, 0.6400353312492371, 0.00881143007427454, 0.6625314950942993, 0.9497978687286377, 0.8955414295196533, 0.24246846139431, 0.007663476746529341, 0.18314816057682037, 0.26841995120048523, 0.007663476746529341, 0.18314816057682037, 0.26841995120048523, 0.865131676197052, 0.10721822828054428, 0.9045265316963196, 0.6400353312492371, 0.00881143007427454, 0.6625314950942993, 0.6400353312492371, 0.00881143007427454, 0.6625314950942993, 0.9497978687286377, 0.8955414295196533, 0.24246846139431, 0.007663476746529341, 0.18314816057682037, 0.26841995120048523, 0.007663476746529341, 0.18314816057682037, 0.26841995120048523, 0.865131676197052, 0.10721822828054428, 0.9045265316963196, 0.6400353312492371, 0.00881143007427454, 0.6625314950942993, 0.6400353312492371, 0.00881143007427454, 0.6625314950942993, 0.9497978687286377, 0.8955414295196533, 0.24246846139431, 0.007663476746529341, 0.18314816057682037, 0.26841995120048523, 0.007663476746529341, 0.18314816057682037, 0.26841995120048523, 0.865131676197052, 0.10721822828054428, 0.9045265316963196, 0.6400353312492371, 0.00881143007427454, 0.6625314950942993, 0.6400353312492371, 0.00881143007427454, 0.6625314950942993, 0.9497978687286377, 0.8955414295196533, 0.24246846139431, 0.007663476746529341, 0.18314816057682037, 0.26841995120048523, 0.007663476746529341, 0.18314816057682037, 0.26841995120048523, 0.865131676197052, 0.10721822828054428, 0.9045265316963196, 0.6400353312492371, 0.00881143007427454, 0.6625314950942993, 0.6400353312492371, 0.00881143007427454, 0.6625314950942993, 0.9497978687286377, 0.8955414295196533, 0.24246846139431, 0.007663476746529341, 0.18314816057682037, 0.26841995120048523, 0.007663476746529341, 0.18314816057682037, 0.26841995120048523, 0.865131676197052, 0.10721822828054428, 0.9045265316963196, 0.6400353312492371, 0.00881143007427454, 0.6625314950942993],
        "\$.scene.children[0].geometry.attributes.color.itemSize" => 3.0,
        "\$.scene.children[0].geometry.attributes.position.array" => Float64[1.0, 1.0, 1.0, -1.0, 1.0, 1.0, -1.0, -1.0, 1.0, -1.0, -1.0, 1.0, 1.0, -1.0, 1.0, 1.0, 1.0, 1.0, 1.0, 1.0, -1.0, -1.0, 1.0, -1.0, -1.0, 1.0, 1.0, -1.0, 1.0, 1.0, 1.0, 1.0, 1.0, 1.0, 1.0, -1.0, 1.0, -1.0, -1.0, -1.0, -1.0, -1.0, -1.0, 1.0, -1.0, -1.0, 1.0, -1.0, 1.0, 1.0, -1.0, 1.0, -1.0, -1.0, 1.0, -1.0, 1.0, -1.0, -1.0, 1.0, -1.0, -1.0, -1.0, -1.0, -1.0, -1.0, 1.0, -1.0, -1.0, 1.0, -1.0, 1.0, 1.0, 1.0, -1.0, 1.0, 1.0, 1.0, 1.0, -1.0, 1.0, 1.0, -1.0, 1.0, 1.0, -1.0, -1.0, 1.0, 1.0, -1.0, -1.0, 1.0, 1.0, -1.0, 1.0, -1.0, -1.0, -1.0, -1.0, -1.0, -1.0, -1.0, -1.0, -1.0, 1.0, -1.0, 1.0, 1.0],
        "\$.scene.children[0].geometry.attributes.position.itemSize" => 3.0,
        "\$.scene.children[0].geometry.attributes.uv.array" => Float64[-0.6067000031471252, 0.900600016117096, 0.38280001282691956, -0.2709999978542328, 0.5364000201225281, 0.8342000246047974, 0.5364000201225281, 0.8342000246047974, 0.14830000698566437, -0.39570000767707825, -0.6067000031471252, 0.900600016117096, -0.5855000019073486, -0.11969999969005585, -0.9352999925613403, 0.9919999837875366, -0.32829999923706055, -0.6607999801635742, -0.32829999923706055, -0.6607999801635742, 0.7164999842643738, 0.41260001063346863, -0.5855000019073486, -0.11969999969005585, 0.5364000201225281, 0.8342000246047974, 0.14830000698566437, -0.39570000767707825, 0.03750000149011612, 0.07360000163316727, 0.03750000149011612, 0.07360000163316727, -0.9424999952316284, 0.5497000217437744, 0.5364000201225281, 0.8342000246047974, -0.32829999923706055, -0.6607999801635742, 0.7164999842643738, 0.41260001063346863, -0.6067000031471252, 0.900600016117096, -0.6067000031471252, 0.900600016117096, 0.38280001282691956, -0.2709999978542328, -0.32829999923706055, -0.6607999801635742, 0.03750000149011612, 0.07360000163316727, -0.9424999952316284, 0.5497000217437744, -0.5855000019073486, -0.11969999969005585, -0.5855000019073486, -0.11969999969005585, -0.9352999925613403, 0.9919999837875366, 0.03750000149011612, 0.07360000163316727, -0.6067000031471252, 0.900600016117096, 0.38280001282691956, -0.2709999978542328, 0.5364000201225281, 0.8342000246047974, 0.5364000201225281, 0.8342000246047974, 0.14830000698566437, -0.39570000767707825, -0.6067000031471252, 0.900600016117096],
        "\$.scene.children[0].geometry.attributes.uv.itemSize" => 2.0,
        "\$.scene.children[0].geometry.groups#" => 4.0,
        "\$.scene.children[0].geometry.groups[0]" => Float64[0.0, 12.0],
        "\$.scene.children[0].geometry.groups[1]" => Float64[12.0, 12.0],
        "\$.scene.children[0].geometry.groups[2]" => Float64[24.0, 6.0],
        "\$.scene.children[0].geometry.groups[3]" => Float64[30.0, 6.0],
        "\$.scene.children[0].geometry.morph#" => 0.0,
        "\$.scene.children[0].material#" => 4.0,
        "\$.scene.children[0].material[0].alphaMap.colorSpace" => "",
        "\$.scene.children[0].material[0].alphaMap.mapping" => 300.0,
        "\$.scene.children[0].material[0].alphaMap.offset" => Float64[0.0, 0.0],
        "\$.scene.children[0].material[0].alphaMap.repeat" => Float64[1.0, 1.0],
        "\$.scene.children[0].material[0].alphaMap.url" => "ext.png",
        "\$.scene.children[0].material[0].alphaMap.wrapS" => 1000.0,
        "\$.scene.children[0].material[0].alphaMap.wrapT" => 1001.0,
        "\$.scene.children[0].material[0].aoMap.colorSpace" => "",
        "\$.scene.children[0].material[0].aoMap.mapping" => 300.0,
        "\$.scene.children[0].material[0].aoMap.offset" => Float64[0.0, 0.0],
        "\$.scene.children[0].material[0].aoMap.repeat" => Float64[1.0, 1.0],
        "\$.scene.children[0].material[0].aoMap.url" => "ext.png",
        "\$.scene.children[0].material[0].aoMap.wrapS" => 1000.0,
        "\$.scene.children[0].material[0].aoMap.wrapT" => 1001.0,
        "\$.scene.children[0].material[0].bumpMap.colorSpace" => "",
        "\$.scene.children[0].material[0].bumpMap.mapping" => 300.0,
        "\$.scene.children[0].material[0].bumpMap.offset" => Float64[0.0, 0.0],
        "\$.scene.children[0].material[0].bumpMap.repeat" => Float64[1.0, 1.0],
        "\$.scene.children[0].material[0].bumpMap.url" => "ext.png",
        "\$.scene.children[0].material[0].bumpMap.wrapS" => 1000.0,
        "\$.scene.children[0].material[0].bumpMap.wrapT" => 1001.0,
        "\$.scene.children[0].material[0].bumpScale" => 0.6,
        "\$.scene.children[0].material[0].color" => Float64[0.6038273388475408, 0.033104766565152086, 0.01002282557165656],
        "\$.scene.children[0].material[0].displacementMap.colorSpace" => "",
        "\$.scene.children[0].material[0].displacementMap.mapping" => 300.0,
        "\$.scene.children[0].material[0].displacementMap.offset" => Float64[0.0, 0.0],
        "\$.scene.children[0].material[0].displacementMap.repeat" => Float64[1.0, 1.0],
        "\$.scene.children[0].material[0].displacementMap.url" => "ext.png",
        "\$.scene.children[0].material[0].displacementMap.wrapS" => 1000.0,
        "\$.scene.children[0].material[0].displacementMap.wrapT" => 1001.0,
        "\$.scene.children[0].material[0].displacementScale" => 2.5,
        "\$.scene.children[0].material[0].emissive" => Float64[0.01002282557165656, 0.07323895587043372, 0.2140411404715882],
        "\$.scene.children[0].material[0].emissiveIntensity" => 0.75,
        "\$.scene.children[0].material[0].emissiveMap.colorSpace" => "srgb",
        "\$.scene.children[0].material[0].emissiveMap.mapping" => 300.0,
        "\$.scene.children[0].material[0].emissiveMap.offset" => Float64[0.0, 0.0],
        "\$.scene.children[0].material[0].emissiveMap.repeat" => Float64[1.0, 1.0],
        "\$.scene.children[0].material[0].emissiveMap.url" => "embedded",
        "\$.scene.children[0].material[0].emissiveMap.wrapS" => 1000.0,
        "\$.scene.children[0].material[0].emissiveMap.wrapT" => 1000.0,
        "\$.scene.children[0].material[0].envMap" => "null",
        "\$.scene.children[0].material[0].map.colorSpace" => "srgb",
        "\$.scene.children[0].material[0].map.mapping" => 300.0,
        "\$.scene.children[0].material[0].map.offset" => Float64[0.5, 0.25],
        "\$.scene.children[0].material[0].map.repeat" => Float64[2.0, 3.0],
        "\$.scene.children[0].material[0].map.url" => "embedded",
        "\$.scene.children[0].material[0].map.wrapS" => 1001.0,
        "\$.scene.children[0].material[0].map.wrapT" => 1000.0,
        "\$.scene.children[0].material[0].normalMap.colorSpace" => "",
        "\$.scene.children[0].material[0].normalMap.mapping" => 300.0,
        "\$.scene.children[0].material[0].normalMap.offset" => Float64[0.0, 0.0],
        "\$.scene.children[0].material[0].normalMap.repeat" => Float64[1.0, 1.0],
        "\$.scene.children[0].material[0].normalMap.url" => "ext.png",
        "\$.scene.children[0].material[0].normalMap.wrapS" => 1000.0,
        "\$.scene.children[0].material[0].normalMap.wrapT" => 1001.0,
        "\$.scene.children[0].material[0].opacity" => 0.75,
        "\$.scene.children[0].material[0].reflectivity" => 0.3,
        "\$.scene.children[0].material[0].shininess" => 42.5,
        "\$.scene.children[0].material[0].specular" => Float64[0.2140411404715882, 0.31854677811435356, 0.4479884124320571],
        "\$.scene.children[0].material[0].specularMap.colorSpace" => "srgb",
        "\$.scene.children[0].material[0].specularMap.mapping" => 300.0,
        "\$.scene.children[0].material[0].specularMap.offset" => Float64[0.0, 0.0],
        "\$.scene.children[0].material[0].specularMap.repeat" => Float64[1.0, 1.0],
        "\$.scene.children[0].material[0].specularMap.url" => "embedded",
        "\$.scene.children[0].material[0].specularMap.wrapS" => 1000.0,
        "\$.scene.children[0].material[0].specularMap.wrapT" => 1000.0,
        "\$.scene.children[0].material[0].transparent" => true,
        "\$.scene.children[0].material[0].type" => "MeshPhongMaterial",
        "\$.scene.children[0].material[0].vertexColors" => true,
        "\$.scene.children[0].material[1].alphaMap" => "null",
        "\$.scene.children[0].material[1].aoMap" => "null",
        "\$.scene.children[0].material[1].bumpMap" => "null",
        "\$.scene.children[0].material[1].bumpScale" => 1.0,
        "\$.scene.children[0].material[1].color" => Float64[0.033104766565152086, 0.13286832154414627, 0.31854677811435356],
        "\$.scene.children[0].material[1].displacementMap" => "null",
        "\$.scene.children[0].material[1].displacementScale" => 1.0,
        "\$.scene.children[0].material[1].emissive" => Float64[0.003935939502123245, 0.0, 0.001547987616],
        "\$.scene.children[0].material[1].emissiveIntensity" => 1.0,
        "\$.scene.children[0].material[1].emissiveMap" => "null",
        "\$.scene.children[0].material[1].envMap.colorSpace" => "srgb",
        "\$.scene.children[0].material[1].envMap.mapping" => 303.0,
        "\$.scene.children[0].material[1].envMap.offset" => Float64[0.0, 0.0],
        "\$.scene.children[0].material[1].envMap.repeat" => Float64[1.0, 1.0],
        "\$.scene.children[0].material[1].envMap.url" => "ext.png",
        "\$.scene.children[0].material[1].envMap.wrapS" => 1000.0,
        "\$.scene.children[0].material[1].envMap.wrapT" => 1000.0,
        "\$.scene.children[0].material[1].map" => "null",
        "\$.scene.children[0].material[1].normalMap" => "null",
        "\$.scene.children[0].material[1].opacity" => 0.5,
        "\$.scene.children[0].material[1].reflectivity" => 0.9,
        "\$.scene.children[0].material[1].shininess" => "null",
        "\$.scene.children[0].material[1].specular" => "null",
        "\$.scene.children[0].material[1].specularMap" => "null",
        "\$.scene.children[0].material[1].transparent" => true,
        "\$.scene.children[0].material[1].type" => "MeshLambertMaterial",
        "\$.scene.children[0].material[1].vertexColors" => true,
        "\$.scene.children[0].material[2].alphaMap.colorSpace" => "",
        "\$.scene.children[0].material[2].alphaMap.mapping" => 300.0,
        "\$.scene.children[0].material[2].alphaMap.offset" => Float64[0.0, 0.0],
        "\$.scene.children[0].material[2].alphaMap.repeat" => Float64[1.0, 1.0],
        "\$.scene.children[0].material[2].alphaMap.url" => "ext.png",
        "\$.scene.children[0].material[2].alphaMap.wrapS" => 1000.0,
        "\$.scene.children[0].material[2].alphaMap.wrapT" => 1001.0,
        "\$.scene.children[0].material[2].aoMap" => "null",
        "\$.scene.children[0].material[2].bumpMap" => "null",
        "\$.scene.children[0].material[2].bumpScale" => 1.0,
        "\$.scene.children[0].material[2].color" => Float64[1.0, 1.0, 1.0],
        "\$.scene.children[0].material[2].displacementMap" => "null",
        "\$.scene.children[0].material[2].displacementScale" => 1.0,
        "\$.scene.children[0].material[2].emissive" => Float64[0.0, 0.0, 0.0],
        "\$.scene.children[0].material[2].emissiveIntensity" => 1.0,
        "\$.scene.children[0].material[2].emissiveMap" => "null",
        "\$.scene.children[0].material[2].envMap" => "null",
        "\$.scene.children[0].material[2].map.colorSpace" => "srgb",
        "\$.scene.children[0].material[2].map.mapping" => 300.0,
        "\$.scene.children[0].material[2].map.offset" => Float64[0.5, 0.25],
        "\$.scene.children[0].material[2].map.repeat" => Float64[2.0, 3.0],
        "\$.scene.children[0].material[2].map.url" => "embedded",
        "\$.scene.children[0].material[2].map.wrapS" => 1001.0,
        "\$.scene.children[0].material[2].map.wrapT" => 1000.0,
        "\$.scene.children[0].material[2].normalMap.colorSpace" => "srgb",
        "\$.scene.children[0].material[2].normalMap.mapping" => 300.0,
        "\$.scene.children[0].material[2].normalMap.offset" => Float64[0.5, 0.25],
        "\$.scene.children[0].material[2].normalMap.repeat" => Float64[2.0, 3.0],
        "\$.scene.children[0].material[2].normalMap.url" => "embedded",
        "\$.scene.children[0].material[2].normalMap.wrapS" => 1001.0,
        "\$.scene.children[0].material[2].normalMap.wrapT" => 1000.0,
        "\$.scene.children[0].material[2].opacity" => 0.8,
        "\$.scene.children[0].material[2].reflectivity" => 1.0,
        "\$.scene.children[0].material[2].shininess" => 30.0,
        "\$.scene.children[0].material[2].specular" => Float64[0.7874122893910657, 0.6038273388475408, 0.4479884124320571],
        "\$.scene.children[0].material[2].specularMap" => "null",
        "\$.scene.children[0].material[2].transparent" => true,
        "\$.scene.children[0].material[2].type" => "MeshPhongMaterial",
        "\$.scene.children[0].material[2].vertexColors" => true,
        "\$.scene.children[0].material[3].alphaMap.colorSpace" => "",
        "\$.scene.children[0].material[3].alphaMap.mapping" => 300.0,
        "\$.scene.children[0].material[3].alphaMap.offset" => Float64[0.0, 0.0],
        "\$.scene.children[0].material[3].alphaMap.repeat" => Float64[1.0, 1.0],
        "\$.scene.children[0].material[3].alphaMap.url" => "ext.png",
        "\$.scene.children[0].material[3].alphaMap.wrapS" => 1000.0,
        "\$.scene.children[0].material[3].alphaMap.wrapT" => 1001.0,
        "\$.scene.children[0].material[3].aoMap.colorSpace" => "",
        "\$.scene.children[0].material[3].aoMap.mapping" => 300.0,
        "\$.scene.children[0].material[3].aoMap.offset" => Float64[0.0, 0.0],
        "\$.scene.children[0].material[3].aoMap.repeat" => Float64[1.0, 1.0],
        "\$.scene.children[0].material[3].aoMap.url" => "ext.png",
        "\$.scene.children[0].material[3].aoMap.wrapS" => 1000.0,
        "\$.scene.children[0].material[3].aoMap.wrapT" => 1001.0,
        "\$.scene.children[0].material[3].bumpMap.colorSpace" => "",
        "\$.scene.children[0].material[3].bumpMap.mapping" => 300.0,
        "\$.scene.children[0].material[3].bumpMap.offset" => Float64[0.0, 0.0],
        "\$.scene.children[0].material[3].bumpMap.repeat" => Float64[1.0, 1.0],
        "\$.scene.children[0].material[3].bumpMap.url" => "ext.png",
        "\$.scene.children[0].material[3].bumpMap.wrapS" => 1000.0,
        "\$.scene.children[0].material[3].bumpMap.wrapT" => 1001.0,
        "\$.scene.children[0].material[3].bumpScale" => 0.6,
        "\$.scene.children[0].material[3].color" => Float64[0.6038273388475408, 0.033104766565152086, 0.01002282557165656],
        "\$.scene.children[0].material[3].displacementMap.colorSpace" => "",
        "\$.scene.children[0].material[3].displacementMap.mapping" => 300.0,
        "\$.scene.children[0].material[3].displacementMap.offset" => Float64[0.0, 0.0],
        "\$.scene.children[0].material[3].displacementMap.repeat" => Float64[1.0, 1.0],
        "\$.scene.children[0].material[3].displacementMap.url" => "ext.png",
        "\$.scene.children[0].material[3].displacementMap.wrapS" => 1000.0,
        "\$.scene.children[0].material[3].displacementMap.wrapT" => 1001.0,
        "\$.scene.children[0].material[3].displacementScale" => 2.5,
        "\$.scene.children[0].material[3].emissive" => Float64[0.01002282557165656, 0.07323895587043372, 0.2140411404715882],
        "\$.scene.children[0].material[3].emissiveIntensity" => 0.75,
        "\$.scene.children[0].material[3].emissiveMap.colorSpace" => "srgb",
        "\$.scene.children[0].material[3].emissiveMap.mapping" => 300.0,
        "\$.scene.children[0].material[3].emissiveMap.offset" => Float64[0.0, 0.0],
        "\$.scene.children[0].material[3].emissiveMap.repeat" => Float64[1.0, 1.0],
        "\$.scene.children[0].material[3].emissiveMap.url" => "embedded",
        "\$.scene.children[0].material[3].emissiveMap.wrapS" => 1000.0,
        "\$.scene.children[0].material[3].emissiveMap.wrapT" => 1000.0,
        "\$.scene.children[0].material[3].envMap" => "null",
        "\$.scene.children[0].material[3].map.colorSpace" => "srgb",
        "\$.scene.children[0].material[3].map.mapping" => 300.0,
        "\$.scene.children[0].material[3].map.offset" => Float64[0.5, 0.25],
        "\$.scene.children[0].material[3].map.repeat" => Float64[2.0, 3.0],
        "\$.scene.children[0].material[3].map.url" => "embedded",
        "\$.scene.children[0].material[3].map.wrapS" => 1001.0,
        "\$.scene.children[0].material[3].map.wrapT" => 1000.0,
        "\$.scene.children[0].material[3].normalMap.colorSpace" => "",
        "\$.scene.children[0].material[3].normalMap.mapping" => 300.0,
        "\$.scene.children[0].material[3].normalMap.offset" => Float64[0.0, 0.0],
        "\$.scene.children[0].material[3].normalMap.repeat" => Float64[1.0, 1.0],
        "\$.scene.children[0].material[3].normalMap.url" => "ext.png",
        "\$.scene.children[0].material[3].normalMap.wrapS" => 1000.0,
        "\$.scene.children[0].material[3].normalMap.wrapT" => 1001.0,
        "\$.scene.children[0].material[3].opacity" => 0.75,
        "\$.scene.children[0].material[3].reflectivity" => 0.3,
        "\$.scene.children[0].material[3].shininess" => 42.5,
        "\$.scene.children[0].material[3].specular" => Float64[0.2140411404715882, 0.31854677811435356, 0.4479884124320571],
        "\$.scene.children[0].material[3].specularMap.colorSpace" => "srgb",
        "\$.scene.children[0].material[3].specularMap.mapping" => 300.0,
        "\$.scene.children[0].material[3].specularMap.offset" => Float64[0.0, 0.0],
        "\$.scene.children[0].material[3].specularMap.repeat" => Float64[1.0, 1.0],
        "\$.scene.children[0].material[3].specularMap.url" => "embedded",
        "\$.scene.children[0].material[3].specularMap.wrapS" => 1000.0,
        "\$.scene.children[0].material[3].specularMap.wrapT" => 1000.0,
        "\$.scene.children[0].material[3].transparent" => true,
        "\$.scene.children[0].material[3].type" => "MeshPhongMaterial",
        "\$.scene.children[0].material[3].vertexColors" => true,
        "\$.scene.children[0].matrix" => Float64[1.0, 0.0, 0.0, 0.0, 0.0, 1.0, 0.0, 0.0, 0.0, 0.0, 1.0, 0.0, 0.0, 0.0, 0.0, 1.0],
        "\$.scene.children[0].morphNames#" => 0.0,
        "\$.scene.children[0].morphTargetInfluences#" => 0.0,
        "\$.scene.children[0].name" => "Cube",
        "\$.scene.children[0].type" => "Mesh",
        "\$.scene.children[0].userData.originalName" => "Cube",
        "\$.scene.children[1].children#" => 0.0,
        "\$.scene.children[1].geometry.attributes.position.array" => Float64[0.0, 0.0, 0.0, 1.0, 0.0, 0.0, 0.0, 1.0, 0.0],
        "\$.scene.children[1].geometry.attributes.position.itemSize" => 3.0,
        "\$.scene.children[1].geometry.groups#" => 0.0,
        "\$.scene.children[1].geometry.morph#" => 0.0,
        "\$.scene.children[1].material.alphaMap" => "null",
        "\$.scene.children[1].material.aoMap" => "null",
        "\$.scene.children[1].material.bumpMap" => "null",
        "\$.scene.children[1].material.bumpScale" => 1.0,
        "\$.scene.children[1].material.color" => Float64[0.033104766565152086, 0.13286832154414627, 0.31854677811435356],
        "\$.scene.children[1].material.displacementMap" => "null",
        "\$.scene.children[1].material.displacementScale" => 1.0,
        "\$.scene.children[1].material.emissive" => Float64[0.003935939502123245, 0.0, 0.001547987616],
        "\$.scene.children[1].material.emissiveIntensity" => 1.0,
        "\$.scene.children[1].material.emissiveMap" => "null",
        "\$.scene.children[1].material.envMap.colorSpace" => "srgb",
        "\$.scene.children[1].material.envMap.mapping" => 303.0,
        "\$.scene.children[1].material.envMap.offset" => Float64[0.0, 0.0],
        "\$.scene.children[1].material.envMap.repeat" => Float64[1.0, 1.0],
        "\$.scene.children[1].material.envMap.url" => "ext.png",
        "\$.scene.children[1].material.envMap.wrapS" => 1000.0,
        "\$.scene.children[1].material.envMap.wrapT" => 1000.0,
        "\$.scene.children[1].material.map" => "null",
        "\$.scene.children[1].material.normalMap" => "null",
        "\$.scene.children[1].material.opacity" => 0.5,
        "\$.scene.children[1].material.reflectivity" => 0.9,
        "\$.scene.children[1].material.shininess" => "null",
        "\$.scene.children[1].material.specular" => "null",
        "\$.scene.children[1].material.specularMap" => "null",
        "\$.scene.children[1].material.transparent" => true,
        "\$.scene.children[1].material.type" => "MeshLambertMaterial",
        "\$.scene.children[1].material.vertexColors" => true,
        "\$.scene.children[1].matrix" => Float64[1.0, 0.0, 0.0, 0.0, 0.0, 1.0, 0.0, 0.0, 0.0, 0.0, 1.0, 0.0, 3.0, 0.0, 0.0, 1.0],
        "\$.scene.children[1].morphNames#" => 0.0,
        "\$.scene.children[1].morphTargetInfluences#" => 0.0,
        "\$.scene.children[1].name" => "Plane",
        "\$.scene.children[1].type" => "Mesh",
        "\$.scene.children[1].userData.originalName" => "Plane",
        "\$.scene.matrix" => Float64[1.0, 0.0, 0.0, 0.0, 0.0, 1.0, 0.0, 0.0, 0.0, 0.0, 1.0, 0.0, 0.0, 0.0, 0.0, 1.0],
        "\$.scene.name" => "",
        "\$.scene.type" => "Group",
    ],
    "skin.fbx" => Pair{String,Any}[
        "\$.animations#" => 0.0,
        "\$.scene.children#" => 2.0,
        "\$.scene.children[0].children#" => 2.0,
        "\$.scene.children[0].children[0].children#" => 1.0,
        "\$.scene.children[0].children[0].children[0].children#" => 0.0,
        "\$.scene.children[0].children[0].children[0].matrix" => Float64[1.0, 0.0, 0.0, 0.0, 0.0, 0.9396926207859083, 0.34202014332566877, 0.0, 0.0, -0.34202014332566877, 0.9396926207859083, 0.0, 0.0, -1.0, 0.0, 1.0],
        "\$.scene.children[0].children[0].children[0].name" => "Knee",
        "\$.scene.children[0].children[0].children[0].type" => "Bone",
        "\$.scene.children[0].children[0].children[0].userData.originalName" => "Knee",
        "\$.scene.children[0].children[0].matrix" => Float64[1.0, 0.0, 0.0, 0.0, 0.0, 1.0, 0.0, 0.0, 0.0, 0.0, 1.0, 0.0, 0.0, 0.5, 0.0, 1.0],
        "\$.scene.children[0].children[0].name" => "Hip",
        "\$.scene.children[0].children[0].type" => "Bone",
        "\$.scene.children[0].children[0].userData.originalName" => "Hip",
        "\$.scene.children[0].children[1].bindMatrix" => Float64[1.299038105676658, 0.0, -0.7499999999999999, 0.0, 0.0, 1.5, 0.0, 0.0, 0.7499999999999999, 0.0, 1.299038105676658, 0.0, 0.17320508075688776, 1.0, -0.09999999999999999, 1.0],
        "\$.scene.children[0].children[1].children#" => 0.0,
        "\$.scene.children[0].children[1].geometry.attributes.position.array" => Float64[1.0, 1.0, 1.0, -1.0, 1.0, 1.0, -1.0, -1.0, 1.0, -1.0, -1.0, 1.0, 1.0, -1.0, 1.0, 1.0, 1.0, 1.0, 1.0, 1.0, -1.0, -1.0, 1.0, -1.0, -1.0, 1.0, 1.0, -1.0, 1.0, 1.0, 1.0, 1.0, 1.0, 1.0, 1.0, -1.0, 1.0, -1.0, -1.0, -1.0, -1.0, -1.0, -1.0, 1.0, -1.0, -1.0, 1.0, -1.0, 1.0, 1.0, -1.0, 1.0, -1.0, -1.0, 1.0, -1.0, 1.0, -1.0, -1.0, 1.0, -1.0, -1.0, -1.0, -1.0, -1.0, -1.0, 1.0, -1.0, -1.0, 1.0, -1.0, 1.0, 1.0, 1.0, -1.0, 1.0, 1.0, 1.0, 1.0, -1.0, 1.0, 1.0, -1.0, 1.0, 1.0, -1.0, -1.0, 1.0, 1.0, -1.0, -1.0, 1.0, 1.0, -1.0, 1.0, -1.0, -1.0, -1.0, -1.0, -1.0, -1.0, -1.0, -1.0, -1.0, 1.0, -1.0, 1.0, 1.0],
        "\$.scene.children[0].children[1].geometry.attributes.position.itemSize" => 3.0,
        "\$.scene.children[0].children[1].geometry.attributes.skinIndex.array" => Float64[0.0, 1.0, 0.0, 0.0, 0.0, 1.0, 0.0, 0.0, 0.0, 0.0, 0.0, 0.0, 0.0, 0.0, 0.0, 0.0, 0.0, 0.0, 0.0, 0.0, 0.0, 1.0, 0.0, 0.0, 0.0, 1.0, 0.0, 0.0, 0.0, 1.0, 0.0, 0.0, 0.0, 1.0, 0.0, 0.0, 0.0, 1.0, 0.0, 0.0, 0.0, 1.0, 0.0, 0.0, 0.0, 1.0, 0.0, 0.0, 0.0, 0.0, 0.0, 0.0, 1.0, 0.0, 0.0, 0.0, 0.0, 1.0, 0.0, 0.0, 0.0, 1.0, 0.0, 0.0, 0.0, 1.0, 0.0, 0.0, 0.0, 0.0, 0.0, 0.0, 0.0, 0.0, 0.0, 0.0, 0.0, 0.0, 0.0, 0.0, 1.0, 0.0, 0.0, 0.0, 1.0, 0.0, 0.0, 0.0, 0.0, 0.0, 0.0, 0.0, 0.0, 0.0, 0.0, 0.0, 0.0, 1.0, 0.0, 0.0, 0.0, 1.0, 0.0, 0.0, 0.0, 0.0, 0.0, 0.0, 0.0, 0.0, 0.0, 0.0, 0.0, 0.0, 0.0, 0.0, 0.0, 1.0, 0.0, 0.0, 0.0, 1.0, 0.0, 0.0, 0.0, 1.0, 0.0, 0.0, 1.0, 0.0, 0.0, 0.0, 1.0, 0.0, 0.0, 0.0, 0.0, 0.0, 0.0, 0.0, 0.0, 1.0, 0.0, 0.0],
        "\$.scene.children[0].children[1].geometry.attributes.skinIndex.itemSize" => 4.0,
        "\$.scene.children[0].children[1].geometry.attributes.skinWeight.array" => Float64[0.5, 0.5, 0.0, 0.0, 0.5, 0.5, 0.0, 0.0, 1.0, 0.0, 0.0, 0.0, 1.0, 0.0, 0.0, 0.0, 1.0, 0.0, 0.0, 0.0, 0.5, 0.5, 0.0, 0.0, 0.0, 1.0, 0.0, 0.0, 0.25, 0.75, 0.0, 0.0, 0.5, 0.5, 0.0, 0.0, 0.5, 0.5, 0.0, 0.0, 0.5, 0.5, 0.0, 0.0, 0.0, 1.0, 0.0, 0.0, 1.0, 0.0, 0.0, 0.0, 1.0, 0.0, 0.0, 0.0, 0.25, 0.75, 0.0, 0.0, 0.25, 0.75, 0.0, 0.0, 0.0, 1.0, 0.0, 0.0, 1.0, 0.0, 0.0, 0.0, 1.0, 0.0, 0.0, 0.0, 1.0, 0.0, 0.0, 0.0, 1.0, 0.0, 0.0, 0.0, 1.0, 0.0, 0.0, 0.0, 1.0, 0.0, 0.0, 0.0, 1.0, 0.0, 0.0, 0.0, 0.0, 1.0, 0.0, 0.0, 0.5, 0.5, 0.0, 0.0, 1.0, 0.0, 0.0, 0.0, 1.0, 0.0, 0.0, 0.0, 1.0, 0.0, 0.0, 0.0, 0.0, 1.0, 0.0, 0.0, 0.5, 0.5, 0.0, 0.0, 0.25, 0.75, 0.0, 0.0, 1.0, 0.0, 0.0, 0.0, 1.0, 0.0, 0.0, 0.0, 1.0, 0.0, 0.0, 0.0, 0.5, 0.5, 0.0, 0.0],
        "\$.scene.children[0].children[1].geometry.attributes.skinWeight.itemSize" => 4.0,
        "\$.scene.children[0].children[1].geometry.groups#" => 4.0,
        "\$.scene.children[0].children[1].geometry.groups[0]" => Float64[0.0, 12.0],
        "\$.scene.children[0].children[1].geometry.groups[1]" => Float64[12.0, 12.0],
        "\$.scene.children[0].children[1].geometry.groups[2]" => Float64[24.0, 6.0],
        "\$.scene.children[0].children[1].geometry.groups[3]" => Float64[30.0, 6.0],
        "\$.scene.children[0].children[1].geometry.morph#" => 0.0,
        "\$.scene.children[0].children[1].material#" => 4.0,
        "\$.scene.children[0].children[1].material[0].alphaMap" => "null",
        "\$.scene.children[0].children[1].material[0].aoMap" => "null",
        "\$.scene.children[0].children[1].material[0].bumpMap" => "null",
        "\$.scene.children[0].children[1].material[0].bumpScale" => 1.0,
        "\$.scene.children[0].children[1].material[0].color" => Float64[1.0, 0.0, 0.0],
        "\$.scene.children[0].children[1].material[0].displacementMap" => "null",
        "\$.scene.children[0].children[1].material[0].displacementScale" => 1.0,
        "\$.scene.children[0].children[1].material[0].emissive" => Float64[0.0, 0.0, 0.0],
        "\$.scene.children[0].children[1].material[0].emissiveIntensity" => 1.0,
        "\$.scene.children[0].children[1].material[0].emissiveMap" => "null",
        "\$.scene.children[0].children[1].material[0].envMap" => "null",
        "\$.scene.children[0].children[1].material[0].map" => "null",
        "\$.scene.children[0].children[1].material[0].normalMap" => "null",
        "\$.scene.children[0].children[1].material[0].opacity" => 1.0,
        "\$.scene.children[0].children[1].material[0].reflectivity" => 1.0,
        "\$.scene.children[0].children[1].material[0].shininess" => 30.0,
        "\$.scene.children[0].children[1].material[0].specular" => Float64[0.005605391621829108, 0.005605391621829108, 0.005605391621829108],
        "\$.scene.children[0].children[1].material[0].specularMap" => "null",
        "\$.scene.children[0].children[1].material[0].transparent" => false,
        "\$.scene.children[0].children[1].material[0].type" => "MeshPhongMaterial",
        "\$.scene.children[0].children[1].material[0].vertexColors" => false,
        "\$.scene.children[0].children[1].material[1].alphaMap" => "null",
        "\$.scene.children[0].children[1].material[1].aoMap" => "null",
        "\$.scene.children[0].children[1].material[1].bumpMap" => "null",
        "\$.scene.children[0].children[1].material[1].bumpScale" => 1.0,
        "\$.scene.children[0].children[1].material[1].color" => Float64[0.0, 1.0, 0.0],
        "\$.scene.children[0].children[1].material[1].displacementMap" => "null",
        "\$.scene.children[0].children[1].material[1].displacementScale" => 1.0,
        "\$.scene.children[0].children[1].material[1].emissive" => Float64[0.0, 0.0, 0.0],
        "\$.scene.children[0].children[1].material[1].emissiveIntensity" => 1.0,
        "\$.scene.children[0].children[1].material[1].emissiveMap" => "null",
        "\$.scene.children[0].children[1].material[1].envMap" => "null",
        "\$.scene.children[0].children[1].material[1].map" => "null",
        "\$.scene.children[0].children[1].material[1].normalMap" => "null",
        "\$.scene.children[0].children[1].material[1].opacity" => 1.0,
        "\$.scene.children[0].children[1].material[1].reflectivity" => 1.0,
        "\$.scene.children[0].children[1].material[1].shininess" => "null",
        "\$.scene.children[0].children[1].material[1].specular" => "null",
        "\$.scene.children[0].children[1].material[1].specularMap" => "null",
        "\$.scene.children[0].children[1].material[1].transparent" => false,
        "\$.scene.children[0].children[1].material[1].type" => "MeshLambertMaterial",
        "\$.scene.children[0].children[1].material[1].vertexColors" => false,
        "\$.scene.children[0].children[1].material[2].alphaMap" => "null",
        "\$.scene.children[0].children[1].material[2].aoMap" => "null",
        "\$.scene.children[0].children[1].material[2].bumpMap" => "null",
        "\$.scene.children[0].children[1].material[2].bumpScale" => 1.0,
        "\$.scene.children[0].children[1].material[2].color" => Float64[1.0, 0.0, 0.0],
        "\$.scene.children[0].children[1].material[2].displacementMap" => "null",
        "\$.scene.children[0].children[1].material[2].displacementScale" => 1.0,
        "\$.scene.children[0].children[1].material[2].emissive" => Float64[0.0, 0.0, 0.0],
        "\$.scene.children[0].children[1].material[2].emissiveIntensity" => 1.0,
        "\$.scene.children[0].children[1].material[2].emissiveMap" => "null",
        "\$.scene.children[0].children[1].material[2].envMap" => "null",
        "\$.scene.children[0].children[1].material[2].map" => "null",
        "\$.scene.children[0].children[1].material[2].normalMap" => "null",
        "\$.scene.children[0].children[1].material[2].opacity" => 1.0,
        "\$.scene.children[0].children[1].material[2].reflectivity" => 1.0,
        "\$.scene.children[0].children[1].material[2].shininess" => 30.0,
        "\$.scene.children[0].children[1].material[2].specular" => Float64[0.005605391621829108, 0.005605391621829108, 0.005605391621829108],
        "\$.scene.children[0].children[1].material[2].specularMap" => "null",
        "\$.scene.children[0].children[1].material[2].transparent" => false,
        "\$.scene.children[0].children[1].material[2].type" => "MeshPhongMaterial",
        "\$.scene.children[0].children[1].material[2].vertexColors" => false,
        "\$.scene.children[0].children[1].material[3].alphaMap" => "null",
        "\$.scene.children[0].children[1].material[3].aoMap" => "null",
        "\$.scene.children[0].children[1].material[3].bumpMap" => "null",
        "\$.scene.children[0].children[1].material[3].bumpScale" => 1.0,
        "\$.scene.children[0].children[1].material[3].color" => Float64[0.0, 1.0, 0.0],
        "\$.scene.children[0].children[1].material[3].displacementMap" => "null",
        "\$.scene.children[0].children[1].material[3].displacementScale" => 1.0,
        "\$.scene.children[0].children[1].material[3].emissive" => Float64[0.0, 0.0, 0.0],
        "\$.scene.children[0].children[1].material[3].emissiveIntensity" => 1.0,
        "\$.scene.children[0].children[1].material[3].emissiveMap" => "null",
        "\$.scene.children[0].children[1].material[3].envMap" => "null",
        "\$.scene.children[0].children[1].material[3].map" => "null",
        "\$.scene.children[0].children[1].material[3].normalMap" => "null",
        "\$.scene.children[0].children[1].material[3].opacity" => 1.0,
        "\$.scene.children[0].children[1].material[3].reflectivity" => 1.0,
        "\$.scene.children[0].children[1].material[3].shininess" => "null",
        "\$.scene.children[0].children[1].material[3].specular" => "null",
        "\$.scene.children[0].children[1].material[3].specularMap" => "null",
        "\$.scene.children[0].children[1].material[3].transparent" => false,
        "\$.scene.children[0].children[1].material[3].type" => "MeshLambertMaterial",
        "\$.scene.children[0].children[1].material[3].vertexColors" => false,
        "\$.scene.children[0].children[1].matrix" => Float64[1.5, 0.0, 0.0, 0.0, 0.0, 1.5, 0.0, 0.0, 0.0, 0.0, 1.5, 0.0, 0.2, 0.0, 0.0, 1.0],
        "\$.scene.children[0].children[1].morphNames#" => 0.0,
        "\$.scene.children[0].children[1].morphTargetInfluences#" => 0.0,
        "\$.scene.children[0].children[1].name" => "Body",
        "\$.scene.children[0].children[1].skeleton.boneInverses#" => 2.0,
        "\$.scene.children[0].children[1].skeleton.boneInverses[0]" => Float64[1.0, 0.0, 0.0, 0.0, 0.0, 1.0, 0.0, 0.0, 0.0, 0.0, 1.0, 0.0, 0.0, -1.5, 0.0, 1.0],
        "\$.scene.children[0].children[1].skeleton.boneInverses[1]" => Float64[1.0, 0.0, 0.0, 0.0, 0.0, 0.9396926207859084, -0.3420201433256687, 0.0, 0.0, 0.3420201433256687, 0.9396926207859084, 0.0, 0.0, -0.5040483247255211, 0.0770408095842435, 1.0],
        "\$.scene.children[0].children[1].skeleton.bones#" => 2.0,
        "\$.scene.children[0].children[1].skeleton.bones[0]" => "Hip",
        "\$.scene.children[0].children[1].skeleton.bones[1]" => "Knee",
        "\$.scene.children[0].children[1].type" => "SkinnedMesh",
        "\$.scene.children[0].children[1].userData.originalName" => "Body",
        "\$.scene.children[0].matrix" => Float64[0.8660254037844387, 0.0, -0.49999999999999994, 0.0, 0.0, 1.0, 0.0, 0.0, 0.49999999999999994, 0.0, 0.8660254037844387, 0.0, 0.0, 1.0, 0.0, 1.0],
        "\$.scene.children[0].name" => "Rig",
        "\$.scene.children[0].type" => "Group",
        "\$.scene.children[0].userData.originalName" => "Rig",
        "\$.scene.children[1].bindMatrix" => Float64[1.0, 0.0, 0.0, 0.0, 0.0, 1.0, 0.0, 0.0, 0.0, 0.0, 1.0, 0.0, -3.0, 0.0, 0.0, 1.0],
        "\$.scene.children[1].children#" => 0.0,
        "\$.scene.children[1].geometry.attributes.position.array" => Float64[1.0, 1.0, 1.0, -1.0, 1.0, 1.0, -1.0, -1.0, 1.0, -1.0, -1.0, 1.0, 1.0, -1.0, 1.0, 1.0, 1.0, 1.0, 1.0, 1.0, -1.0, -1.0, 1.0, -1.0, -1.0, 1.0, 1.0, -1.0, 1.0, 1.0, 1.0, 1.0, 1.0, 1.0, 1.0, -1.0, 1.0, -1.0, -1.0, -1.0, -1.0, -1.0, -1.0, 1.0, -1.0, -1.0, 1.0, -1.0, 1.0, 1.0, -1.0, 1.0, -1.0, -1.0, 1.0, -1.0, 1.0, -1.0, -1.0, 1.0, -1.0, -1.0, -1.0, -1.0, -1.0, -1.0, 1.0, -1.0, -1.0, 1.0, -1.0, 1.0, 1.0, 1.0, -1.0, 1.0, 1.0, 1.0, 1.0, -1.0, 1.0, 1.0, -1.0, 1.0, 1.0, -1.0, -1.0, 1.0, 1.0, -1.0, -1.0, 1.0, 1.0, -1.0, 1.0, -1.0, -1.0, -1.0, -1.0, -1.0, -1.0, -1.0, -1.0, -1.0, 1.0, -1.0, 1.0, 1.0],
        "\$.scene.children[1].geometry.attributes.position.itemSize" => 3.0,
        "\$.scene.children[1].geometry.attributes.skinIndex.array" => Float64[0.0, 1.0, 0.0, 0.0, 0.0, 1.0, 0.0, 0.0, 0.0, 0.0, 0.0, 0.0, 0.0, 0.0, 0.0, 0.0, 0.0, 0.0, 0.0, 0.0, 0.0, 1.0, 0.0, 0.0, 0.0, 1.0, 0.0, 0.0, 0.0, 1.0, 0.0, 0.0, 0.0, 1.0, 0.0, 0.0, 0.0, 1.0, 0.0, 0.0, 0.0, 1.0, 0.0, 0.0, 0.0, 1.0, 0.0, 0.0, 0.0, 0.0, 0.0, 0.0, 1.0, 0.0, 0.0, 0.0, 0.0, 1.0, 0.0, 0.0, 0.0, 1.0, 0.0, 0.0, 0.0, 1.0, 0.0, 0.0, 0.0, 0.0, 0.0, 0.0, 0.0, 0.0, 0.0, 0.0, 0.0, 0.0, 0.0, 0.0, 1.0, 0.0, 0.0, 0.0, 1.0, 0.0, 0.0, 0.0, 0.0, 0.0, 0.0, 0.0, 0.0, 0.0, 0.0, 0.0, 0.0, 1.0, 0.0, 0.0, 0.0, 1.0, 0.0, 0.0, 0.0, 0.0, 0.0, 0.0, 0.0, 0.0, 0.0, 0.0, 0.0, 0.0, 0.0, 0.0, 0.0, 1.0, 0.0, 0.0, 0.0, 1.0, 0.0, 0.0, 0.0, 1.0, 0.0, 0.0, 1.0, 0.0, 0.0, 0.0, 1.0, 0.0, 0.0, 0.0, 0.0, 0.0, 0.0, 0.0, 0.0, 1.0, 0.0, 0.0],
        "\$.scene.children[1].geometry.attributes.skinIndex.itemSize" => 4.0,
        "\$.scene.children[1].geometry.attributes.skinWeight.array" => Float64[0.5, 0.5, 0.0, 0.0, 0.5, 0.5, 0.0, 0.0, 1.0, 0.0, 0.0, 0.0, 1.0, 0.0, 0.0, 0.0, 1.0, 0.0, 0.0, 0.0, 0.5, 0.5, 0.0, 0.0, 0.0, 1.0, 0.0, 0.0, 0.25, 0.75, 0.0, 0.0, 0.5, 0.5, 0.0, 0.0, 0.5, 0.5, 0.0, 0.0, 0.5, 0.5, 0.0, 0.0, 0.0, 1.0, 0.0, 0.0, 1.0, 0.0, 0.0, 0.0, 1.0, 0.0, 0.0, 0.0, 0.25, 0.75, 0.0, 0.0, 0.25, 0.75, 0.0, 0.0, 0.0, 1.0, 0.0, 0.0, 1.0, 0.0, 0.0, 0.0, 1.0, 0.0, 0.0, 0.0, 1.0, 0.0, 0.0, 0.0, 1.0, 0.0, 0.0, 0.0, 1.0, 0.0, 0.0, 0.0, 1.0, 0.0, 0.0, 0.0, 1.0, 0.0, 0.0, 0.0, 0.0, 1.0, 0.0, 0.0, 0.5, 0.5, 0.0, 0.0, 1.0, 0.0, 0.0, 0.0, 1.0, 0.0, 0.0, 0.0, 1.0, 0.0, 0.0, 0.0, 0.0, 1.0, 0.0, 0.0, 0.5, 0.5, 0.0, 0.0, 0.25, 0.75, 0.0, 0.0, 1.0, 0.0, 0.0, 0.0, 1.0, 0.0, 0.0, 0.0, 1.0, 0.0, 0.0, 0.0, 0.5, 0.5, 0.0, 0.0],
        "\$.scene.children[1].geometry.attributes.skinWeight.itemSize" => 4.0,
        "\$.scene.children[1].geometry.groups#" => 4.0,
        "\$.scene.children[1].geometry.groups[0]" => Float64[0.0, 12.0],
        "\$.scene.children[1].geometry.groups[1]" => Float64[12.0, 12.0],
        "\$.scene.children[1].geometry.groups[2]" => Float64[24.0, 6.0],
        "\$.scene.children[1].geometry.groups[3]" => Float64[30.0, 6.0],
        "\$.scene.children[1].geometry.morph#" => 0.0,
        "\$.scene.children[1].material#" => 4.0,
        "\$.scene.children[1].material[0].alphaMap" => "null",
        "\$.scene.children[1].material[0].aoMap" => "null",
        "\$.scene.children[1].material[0].bumpMap" => "null",
        "\$.scene.children[1].material[0].bumpScale" => 1.0,
        "\$.scene.children[1].material[0].color" => Float64[1.0, 0.0, 0.0],
        "\$.scene.children[1].material[0].displacementMap" => "null",
        "\$.scene.children[1].material[0].displacementScale" => 1.0,
        "\$.scene.children[1].material[0].emissive" => Float64[0.0, 0.0, 0.0],
        "\$.scene.children[1].material[0].emissiveIntensity" => 1.0,
        "\$.scene.children[1].material[0].emissiveMap" => "null",
        "\$.scene.children[1].material[0].envMap" => "null",
        "\$.scene.children[1].material[0].map" => "null",
        "\$.scene.children[1].material[0].normalMap" => "null",
        "\$.scene.children[1].material[0].opacity" => 1.0,
        "\$.scene.children[1].material[0].reflectivity" => 1.0,
        "\$.scene.children[1].material[0].shininess" => 30.0,
        "\$.scene.children[1].material[0].specular" => Float64[0.005605391621829108, 0.005605391621829108, 0.005605391621829108],
        "\$.scene.children[1].material[0].specularMap" => "null",
        "\$.scene.children[1].material[0].transparent" => false,
        "\$.scene.children[1].material[0].type" => "MeshPhongMaterial",
        "\$.scene.children[1].material[0].vertexColors" => false,
        "\$.scene.children[1].material[1].alphaMap" => "null",
        "\$.scene.children[1].material[1].aoMap" => "null",
        "\$.scene.children[1].material[1].bumpMap" => "null",
        "\$.scene.children[1].material[1].bumpScale" => 1.0,
        "\$.scene.children[1].material[1].color" => Float64[0.0, 1.0, 0.0],
        "\$.scene.children[1].material[1].displacementMap" => "null",
        "\$.scene.children[1].material[1].displacementScale" => 1.0,
        "\$.scene.children[1].material[1].emissive" => Float64[0.0, 0.0, 0.0],
        "\$.scene.children[1].material[1].emissiveIntensity" => 1.0,
        "\$.scene.children[1].material[1].emissiveMap" => "null",
        "\$.scene.children[1].material[1].envMap" => "null",
        "\$.scene.children[1].material[1].map" => "null",
        "\$.scene.children[1].material[1].normalMap" => "null",
        "\$.scene.children[1].material[1].opacity" => 1.0,
        "\$.scene.children[1].material[1].reflectivity" => 1.0,
        "\$.scene.children[1].material[1].shininess" => "null",
        "\$.scene.children[1].material[1].specular" => "null",
        "\$.scene.children[1].material[1].specularMap" => "null",
        "\$.scene.children[1].material[1].transparent" => false,
        "\$.scene.children[1].material[1].type" => "MeshLambertMaterial",
        "\$.scene.children[1].material[1].vertexColors" => false,
        "\$.scene.children[1].material[2].alphaMap" => "null",
        "\$.scene.children[1].material[2].aoMap" => "null",
        "\$.scene.children[1].material[2].bumpMap" => "null",
        "\$.scene.children[1].material[2].bumpScale" => 1.0,
        "\$.scene.children[1].material[2].color" => Float64[1.0, 0.0, 0.0],
        "\$.scene.children[1].material[2].displacementMap" => "null",
        "\$.scene.children[1].material[2].displacementScale" => 1.0,
        "\$.scene.children[1].material[2].emissive" => Float64[0.0, 0.0, 0.0],
        "\$.scene.children[1].material[2].emissiveIntensity" => 1.0,
        "\$.scene.children[1].material[2].emissiveMap" => "null",
        "\$.scene.children[1].material[2].envMap" => "null",
        "\$.scene.children[1].material[2].map" => "null",
        "\$.scene.children[1].material[2].normalMap" => "null",
        "\$.scene.children[1].material[2].opacity" => 1.0,
        "\$.scene.children[1].material[2].reflectivity" => 1.0,
        "\$.scene.children[1].material[2].shininess" => 30.0,
        "\$.scene.children[1].material[2].specular" => Float64[0.005605391621829108, 0.005605391621829108, 0.005605391621829108],
        "\$.scene.children[1].material[2].specularMap" => "null",
        "\$.scene.children[1].material[2].transparent" => false,
        "\$.scene.children[1].material[2].type" => "MeshPhongMaterial",
        "\$.scene.children[1].material[2].vertexColors" => false,
        "\$.scene.children[1].material[3].alphaMap" => "null",
        "\$.scene.children[1].material[3].aoMap" => "null",
        "\$.scene.children[1].material[3].bumpMap" => "null",
        "\$.scene.children[1].material[3].bumpScale" => 1.0,
        "\$.scene.children[1].material[3].color" => Float64[0.0, 1.0, 0.0],
        "\$.scene.children[1].material[3].displacementMap" => "null",
        "\$.scene.children[1].material[3].displacementScale" => 1.0,
        "\$.scene.children[1].material[3].emissive" => Float64[0.0, 0.0, 0.0],
        "\$.scene.children[1].material[3].emissiveIntensity" => 1.0,
        "\$.scene.children[1].material[3].emissiveMap" => "null",
        "\$.scene.children[1].material[3].envMap" => "null",
        "\$.scene.children[1].material[3].map" => "null",
        "\$.scene.children[1].material[3].normalMap" => "null",
        "\$.scene.children[1].material[3].opacity" => 1.0,
        "\$.scene.children[1].material[3].reflectivity" => 1.0,
        "\$.scene.children[1].material[3].shininess" => "null",
        "\$.scene.children[1].material[3].specular" => "null",
        "\$.scene.children[1].material[3].specularMap" => "null",
        "\$.scene.children[1].material[3].transparent" => false,
        "\$.scene.children[1].material[3].type" => "MeshLambertMaterial",
        "\$.scene.children[1].material[3].vertexColors" => false,
        "\$.scene.children[1].matrix" => Float64[1.0, 0.0, 0.0, 0.0, 0.0, 1.0, 0.0, 0.0, 0.0, 0.0, 1.0, 0.0, -3.0, 0.0, 0.0, 1.0],
        "\$.scene.children[1].morphNames#" => 0.0,
        "\$.scene.children[1].morphTargetInfluences#" => 0.0,
        "\$.scene.children[1].name" => "Copy",
        "\$.scene.children[1].skeleton.boneInverses#" => 2.0,
        "\$.scene.children[1].skeleton.boneInverses[0]" => Float64[1.0, 0.0, 0.0, 0.0, 0.0, 1.0, 0.0, 0.0, 0.0, 0.0, 1.0, 0.0, 0.0, -1.5, 0.0, 1.0],
        "\$.scene.children[1].skeleton.boneInverses[1]" => Float64[1.0, 0.0, 0.0, 0.0, 0.0, 0.9396926207859084, -0.3420201433256687, 0.0, 0.0, 0.3420201433256687, 0.9396926207859084, 0.0, 0.0, -0.5040483247255211, 0.0770408095842435, 1.0],
        "\$.scene.children[1].skeleton.bones#" => 2.0,
        "\$.scene.children[1].skeleton.bones[0]" => "Hip",
        "\$.scene.children[1].skeleton.bones[1]" => "Knee",
        "\$.scene.children[1].type" => "SkinnedMesh",
        "\$.scene.children[1].userData.originalName" => "Copy",
        "\$.scene.matrix" => Float64[1.0, 0.0, 0.0, 0.0, 0.0, 1.0, 0.0, 0.0, 0.0, 0.0, 1.0, 0.0, 0.0, 0.0, 0.0, 1.0],
        "\$.scene.name" => "",
        "\$.scene.type" => "Group",
    ],
    "textured_ok.fbx" => Pair{String,Any}[
        "\$.animations#" => 0.0,
        "\$.scene.children#" => 1.0,
        "\$.scene.children[0].children#" => 0.0,
        "\$.scene.children[0].geometry.attributes.position.array" => Float64[0.0, 0.0, 0.0, 1.0, 0.0, 0.0, 0.0, 1.0, 0.0],
        "\$.scene.children[0].geometry.attributes.position.itemSize" => 3.0,
        "\$.scene.children[0].geometry.groups#" => 0.0,
        "\$.scene.children[0].geometry.morph#" => 0.0,
        "\$.scene.children[0].material.alphaMap" => "null",
        "\$.scene.children[0].material.aoMap" => "null",
        "\$.scene.children[0].material.bumpMap" => "null",
        "\$.scene.children[0].material.bumpScale" => 1.0,
        "\$.scene.children[0].material.color" => Float64[1.0, 1.0, 1.0],
        "\$.scene.children[0].material.displacementMap" => "null",
        "\$.scene.children[0].material.displacementScale" => 1.0,
        "\$.scene.children[0].material.emissive" => Float64[0.0, 0.0, 0.0],
        "\$.scene.children[0].material.emissiveIntensity" => 1.0,
        "\$.scene.children[0].material.emissiveMap" => "null",
        "\$.scene.children[0].material.envMap" => "null",
        "\$.scene.children[0].material.map.colorSpace" => "srgb",
        "\$.scene.children[0].material.map.mapping" => 300.0,
        "\$.scene.children[0].material.map.offset" => Float64[0.0, 0.0],
        "\$.scene.children[0].material.map.repeat" => Float64[1.0, 1.0],
        "\$.scene.children[0].material.map.url" => "embedded",
        "\$.scene.children[0].material.map.wrapS" => 1000.0,
        "\$.scene.children[0].material.map.wrapT" => 1000.0,
        "\$.scene.children[0].material.normalMap" => "null",
        "\$.scene.children[0].material.opacity" => 1.0,
        "\$.scene.children[0].material.reflectivity" => 1.0,
        "\$.scene.children[0].material.shininess" => 30.0,
        "\$.scene.children[0].material.specular" => Float64[0.005605391621829108, 0.005605391621829108, 0.005605391621829108],
        "\$.scene.children[0].material.specularMap" => "null",
        "\$.scene.children[0].material.transparent" => false,
        "\$.scene.children[0].material.type" => "MeshPhongMaterial",
        "\$.scene.children[0].material.vertexColors" => false,
        "\$.scene.children[0].matrix" => Float64[1.0, 0.0, 0.0, 0.0, 0.0, 1.0, 0.0, 0.0, 0.0, 0.0, 1.0, 0.0, 0.0, 0.0, 0.0, 1.0],
        "\$.scene.children[0].morphNames#" => 0.0,
        "\$.scene.children[0].morphTargetInfluences#" => 0.0,
        "\$.scene.children[0].name" => "M",
        "\$.scene.children[0].type" => "Mesh",
        "\$.scene.children[0].userData.originalName" => "M",
        "\$.scene.matrix" => Float64[1.0, 0.0, 0.0, 0.0, 0.0, 1.0, 0.0, 0.0, 0.0, 0.0, 1.0, 0.0, 0.0, 0.0, 0.0, 1.0],
        "\$.scene.name" => "",
        "\$.scene.type" => "Group",
    ],
)


# ---- stage 5 fixtures: animation ----
const FBX_TICKS = Int64(46186158000)      # one second of FBX time
fbx_ticks(seconds) = Int64[round(Int64, s * FBX_TICKS) for s in seconds]
FStack(id, name) = FNode("AnimationStack", Int64(id), FName("AnimStack", name), "";
                         children=FNodeT[P70(FP("LocalStop", "KTime", "Time", "", Int64(2) * FBX_TICKS))])
FLayerA(id, name) = FNode("AnimationLayer", Int64(id), FName("AnimLayer", name), ""; children=FNodeT[P70()])
FCurveNode(id, attr, props...) = FNode("AnimationCurveNode", Int64(id), FName("AnimCurveNode", attr), "";
                                       children=FNodeT[P70(props...)])
FCurve(id, seconds, values) = FNode("AnimationCurve", Int64(id), FName("AnimCurve", ""), "";
                                    children=FNodeT[FNode("Default", 0.0), FNode("KeyVer", Int32(4008)),
                                                    FA("KeyTime", fbx_ticks(seconds)), FA("KeyValueFloat", Float32.(values)),
                                                    FA("KeyAttrFlags", Int32[24840]), FA("KeyAttrDataFloat", Float32[0, 0, 0, 0]),
                                                    FA("KeyAttrRefCount", Int32[length(seconds)])])

# A model with a rotation order, pre- and post-rotation and every transform
# curve node: translation X and Y keyed together (Z keeps the model's
# value), rotation keyed on three axes at different times (synchronizeCurve
# resamples Y), scale Z only; a bone of a second model animated too; a
# second stack whose second layer three.js ignores, a curve node on a
# NodeAttribute (an unused curve) and a Visibility one.
function fbx_anim_scene()
    objects = FNodeT[
        FModel(1, "Mover", "Null", FV("Lcl Translation", 1, 2, 3), FV("Lcl Rotation", 10, 20, 30), FE("RotationOrder", 4),
               FV3("PreRotation", 5, 10, 15), FV3("PostRotation", 0, 30, 0), FV("Lcl Scaling", 1, 2, 3)),
        FModel(2, "Arm", "LimbNode", FV("Lcl Translation", 0, 1, 0)),
        FAttr(9, "ArmAttr", "LimbNode"),
        FStack(500, "Take 001"), FLayerA(501, "Base"),
        FStack(510, "Second"), FLayerA(511, "A"), FLayerA(512, "Ignored"),
        FCurveNode(100, "T", FD("d|X", 0), FD("d|Y", 0), FD("d|Z", 0)),
        FCurve(101, [0, 0.5, 1.25], [1, 2.5, -1]), FCurve(102, [0, 0.5, 1.25], [2, 2, 4.125]),
        FCurveNode(110, "R", FD("d|X", 0), FD("d|Y", 0), FD("d|Z", 0)),
        FCurve(111, [0, 0.5, 1], [10, 40, 100]), FCurve(112, [0, 1], [20, -60]), FCurve(113, [0.25, 0.5, 1], [30, 35, 0]),
        FCurveNode(120, "S", FD("d|X", 1), FD("d|Y", 1), FD("d|Z", 1)), FCurve(121, [0, 2], [3, 0.5]),
        FCurveNode(130, "R", FD("d|X", 0)), FCurve(131, [0, 1 / 30, 2 / 30], [0, 15, 45]),
        FCurveNode(140, "T", FD("d|X", 0)), FCurve(141, [0, 1], [0, 5]),          # on the NodeAttribute
        FCurveNode(150, "Visibility", FD("d|Visibility", 1)), FCurve(151, [0, 1], [1, 0]),
        FCurveNode(160, "T", FD("d|X", 0)), FCurve(161, [0, 3], [-1, 1]),         # second layer, ignored
        FCurveNode(170, "S", FD("d|X", 1)), FCurve(171, [0.5, 1.5], [2, 4])]
    conns = FNodeT[FC("OO", 1, 0), FC("OO", 2, 1), FC("OO", 9, 2),
                   FC("OO", 501, 500), FC("OO", 511, 510), FC("OO", 512, 510),
                   FC("OO", 100, 501), FC("OP", 100, 1, "Lcl Translation"), FC("OP", 101, 100, "d|X"), FC("OP", 102, 100, "d|Y"),
                   FC("OO", 110, 501), FC("OP", 110, 1, "Lcl Rotation"), FC("OP", 111, 110, "d|X"), FC("OP", 112, 110, "d|Y"),
                   FC("OP", 113, 110, "d|Z"),
                   FC("OO", 120, 501), FC("OP", 120, 1, "Lcl Scaling"), FC("OP", 121, 120, "d|Z"),
                   FC("OO", 130, 501), FC("OP", 130, 2, "Lcl Rotation"), FC("OP", 131, 130, "d|X"),
                   FC("OO", 140, 501), FC("OP", 140, 9, "Lcl Translation"), FC("OP", 141, 140, "d|X"),
                   FC("OO", 150, 501), FC("OP", 150, 1, "Visibility"), FC("OP", 151, 150, "d|Visibility"),
                   FC("OO", 170, 511), FC("OP", 170, 2, "Lcl Scaling"), FC("OP", 171, 170, "d|X"),
                   FC("OO", 160, 512), FC("OP", 160, 1, "Lcl Translation"), FC("OP", 161, 160, "d|X")]
    fbx_file(objects, conns)
end

# A blend shape channel animated on a plain mesh and on a two-material mesh
# (a Group of two meshes in Diff3D, whose parts both take the weights).
function fbx_morph_anim_scene()
    shape = FGeo(52, "SmileShape", FA("Indexes", Int32[0, 3]), FA("Vertices", Float64[0.1, 0.2, 0.3, -0.5, 0, 0.25]); type="Shape")
    channel = FNode("Deformer", Int64(51), FName("SubDeformer", "Smile"), "BlendShapeChannel";
                    children=FNodeT[FNode("DeformPercent", 0.0), FA("FullWeights", Float64[100])])
    shape2 = FGeo(62, "Shape2", FA("Indexes", Int32[1]), FA("Vertices", Float64[0, 1, 0]); type="Shape")
    channel2 = FNode("Deformer", Int64(61), FName("SubDeformer", "Raise"), "BlendShapeChannel";
                     children=FNodeT[FNode("DeformPercent", 0.0), FA("FullWeights", Float64[100])])
    objects = FNodeT[FModel(1, "Face", "Mesh"), FModel(2, "Split", "Mesh", FV("Lcl Translation", 3, 0, 0)),
        FGeo(10, "CubeGeo", FA("Vertices", FBX_CUBE_VERTICES), FA("PolygonVertexIndex", FBX_CUBE_POLYGONS)),
        FGeo(20, "SplitGeo", FA("Vertices", FBX_CUBE_VERTICES), FA("PolygonVertexIndex", FBX_CUBE_POLYGONS),
             FLayer("LayerElementMaterial", 0, "ByPolygon", "IndexToDirect", FA("Materials", Int32[0, 1, 0, 1, 0, 1]))),
        FMat(200, "A", "phong"), FMat(201, "B", "lambert"),
        shape, channel, FNode("Deformer", Int64(50), FName("Deformer", "Blend"), "BlendShape"; children=FNodeT[FNode("Version", Int32(100))]),
        shape2, channel2, FNode("Deformer", Int64(60), FName("Deformer", "Blend2"), "BlendShape"; children=FNodeT[FNode("Version", Int32(100))]),
        FStack(500, "Smile"), FLayerA(501, "Base"),
        FCurveNode(100, "DeformPercent", FD("d|DeformPercent", 0)), FCurve(101, [0, 0.5, 1], [0, 100, 25]),
        FCurveNode(110, "DeformPercent", FD("d|DeformPercent", 0)), FCurve(111, [0, 2], [50, 0])]
    conns = FNodeT[FC("OO", 1, 0), FC("OO", 2, 0), FC("OO", 10, 1), FC("OO", 20, 2), FC("OO", 200, 2), FC("OO", 201, 2),
                   FC("OO", 50, 10), FC("OO", 51, 50), FC("OO", 52, 51), FC("OO", 60, 20), FC("OO", 61, 60), FC("OO", 62, 61),
                   FC("OO", 501, 500), FC("OO", 100, 501), FC("OP", 100, 51, "DeformPercent"), FC("OP", 101, 100, "d|DeformPercent"),
                   FC("OO", 110, 501), FC("OP", 110, 61, "DeformPercent"), FC("OP", 111, 110, "d|DeformPercent")]
    fbx_file(objects, conns)
end

# One curve on a model: for the deviation and rejection tests.
function fbx_one_curve(attr, rel, seconds, values; prop="Lcl Translation", curve=nothing, extra=FNodeT[])
    c = curve === nothing ? FCurve(101, seconds, values) : curve
    fbx_file(FNodeT[FModel(1, "M", "Null"), FStack(500, "Take"), FLayerA(501, "Base"),
                    FCurveNode(100, attr, FD(rel, 0)), c, extra...],
             FNodeT[FC("OO", 1, 0), FC("OO", 501, 500), FC("OO", 100, 501), FC("OP", 100, 1, prop), FC("OP", 101, 100, rel)])
end

# Translation X keyed at 0 and 2 s, Y at 0, 1 and 2 s.
function fbx_misaligned_scene()
    fbx_file(FNodeT[FModel(1, "M", "Null"), FStack(500, "Take"), FLayerA(501, "Base"),
                    FCurveNode(100, "T", FD("d|X", 0), FD("d|Y", 0)), FCurve(101, [0, 2], [0, 4]), FCurve(102, [0, 1, 2], [0, 10, 0])],
             FNodeT[FC("OO", 1, 0), FC("OO", 501, 500), FC("OO", 100, 501), FC("OP", 100, 1, "Lcl Translation"),
                    FC("OP", 101, 100, "d|X"), FC("OP", 102, 100, "d|Y")])
end

# three.js r186 output (scene.mjs) for the fixtures above.
const FBX_ANIMATION_ORACLE = Dict{String,Vector{Pair{String,Any}}}(
    "anim.fbx" => Pair{String,Any}[
        "\$.animations#" => 2.0,
        "\$.animations[0].duration" => 2.0,
        "\$.animations[0].name" => "Take 001",
        "\$.animations[0].tracks#" => 4.0,
        "\$.animations[0].tracks[0].interpolation" => 2301.0,
        "\$.animations[0].tracks[0].name" => "Mover.position",
        "\$.animations[0].tracks[0].times" => Float64[0.0, 0.5, 1.25],
        "\$.animations[0].tracks[0].type" => "vector",
        "\$.animations[0].tracks[0].values" => Float64[1.0, 2.0, 3.0, 2.5, 2.0, 3.0, -1.0, 4.125, 3.0],
        "\$.animations[0].tracks[1].interpolation" => 2301.0,
        "\$.animations[0].tracks[1].name" => "Mover.quaternion",
        "\$.animations[0].tracks[1].times" => Float64[0.0, 0.25, 0.5, 1.0],
        "\$.animations[0].tracks[1].type" => "quaternion",
        "\$.animations[0].tracks[1].values" => Float64[0.24487632513046265, 0.00011529440962476656, 0.2958167791366577, 0.9233244061470032, 0.34744498133659363, -0.1842108517885208, 0.26655396819114685, 0.8799416422843933, 0.45230841636657715, -0.35913994908332825, 0.29967424273490906, 0.7593621611595154, 0.8204795122146606, -0.31985336542129517, 0.1705760806798935, 0.4420531392097473],
        "\$.animations[0].tracks[2].interpolation" => 2301.0,
        "\$.animations[0].tracks[2].name" => "Mover.scale",
        "\$.animations[0].tracks[2].times" => Float64[0.0, 2.0],
        "\$.animations[0].tracks[2].type" => "vector",
        "\$.animations[0].tracks[2].values" => Float64[1.0, 2.0, 3.0, 1.0, 2.0, 0.5],
        "\$.animations[0].tracks[3].interpolation" => 2301.0,
        "\$.animations[0].tracks[3].name" => "Arm.quaternion",
        "\$.animations[0].tracks[3].times" => Float64[0.0, 0.03333333507180214, 0.06666667014360428],
        "\$.animations[0].tracks[3].type" => "quaternion",
        "\$.animations[0].tracks[3].values" => Float64[0.0, 0.0, 0.0, 1.0, 0.13052618503570557, 0.0, 0.0, 0.9914448857307434, 0.3826834261417389, 0.0, 0.0, 0.9238795042037964],
        "\$.animations[1].duration" => 1.5,
        "\$.animations[1].name" => "Second",
        "\$.animations[1].tracks#" => 1.0,
        "\$.animations[1].tracks[0].interpolation" => 2301.0,
        "\$.animations[1].tracks[0].name" => "Arm.scale",
        "\$.animations[1].tracks[0].times" => Float64[0.5, 1.5],
        "\$.animations[1].tracks[0].type" => "vector",
        "\$.animations[1].tracks[0].values" => Float64[2.0, 1.0, 1.0, 4.0, 1.0, 1.0],
        "\$.scene.children#" => 1.0,
        "\$.scene.children[0].children#" => 0.0,
        "\$.scene.children[0].matrix" => Float64[0.9999999999999999, 4.8572257327350605e-17, 5.2041704279304207e-17, 0.0, -4.8572257327350605e-17, 0.9999999999999999, -2.7755575615628914e-17, 0.0, -5.204170427930421e-17, 2.775557561562892e-17, 1.0, 0.0, 8.881784197001252e-16, 0.9999999999999998, 1.1102230246251565e-16, 1.0],
        "\$.scene.children[0].name" => "Arm",
        "\$.scene.children[0].type" => "Bone",
        "\$.scene.children[0].userData.originalName" => "Arm",
        "\$.scene.matrix" => Float64[0.8249848571403644, 0.5463261589563102, 0.1446641404396304, 0.0, -1.0924264549368918, 1.410112094637402, 0.9045376283556887, 0.0, 0.43526987105515114, -1.35639717030609, 2.6402134110214015, 0.0, 1.0, 2.0, 3.0, 1.0],
        "\$.scene.name" => "Mover",
        "\$.scene.type" => "Group",
        "\$.scene.userData.originalName" => "Mover",
    ],
    "morph_anim.fbx" => Pair{String,Any}[
        "\$.animations#" => 1.0,
        "\$.animations[0].duration" => 2.0,
        "\$.animations[0].name" => "Smile",
        "\$.animations[0].tracks#" => 2.0,
        "\$.animations[0].tracks[0].interpolation" => 2301.0,
        "\$.animations[0].tracks[0].name" => "Face.morphTargetInfluences[0]",
        "\$.animations[0].tracks[0].times" => Float64[0.0, 0.5, 1.0],
        "\$.animations[0].tracks[0].type" => "number",
        "\$.animations[0].tracks[0].values" => Float64[0.0, 1.0, 0.25],
        "\$.animations[0].tracks[1].interpolation" => 2301.0,
        "\$.animations[0].tracks[1].name" => "Split.morphTargetInfluences[0]",
        "\$.animations[0].tracks[1].times" => Float64[0.0, 2.0],
        "\$.animations[0].tracks[1].type" => "number",
        "\$.animations[0].tracks[1].values" => Float64[0.5, 0.0],
        "\$.scene.children#" => 2.0,
        "\$.scene.children[0].children#" => 0.0,
        "\$.scene.children[0].geometry.attributes.position.array" => Float64[1.0, 1.0, 1.0, -1.0, 1.0, 1.0, -1.0, -1.0, 1.0, -1.0, -1.0, 1.0, 1.0, -1.0, 1.0, 1.0, 1.0, 1.0, 1.0, 1.0, -1.0, -1.0, 1.0, -1.0, -1.0, 1.0, 1.0, -1.0, 1.0, 1.0, 1.0, 1.0, 1.0, 1.0, 1.0, -1.0, 1.0, -1.0, -1.0, -1.0, -1.0, -1.0, -1.0, 1.0, -1.0, -1.0, 1.0, -1.0, 1.0, 1.0, -1.0, 1.0, -1.0, -1.0, 1.0, -1.0, 1.0, -1.0, -1.0, 1.0, -1.0, -1.0, -1.0, -1.0, -1.0, -1.0, 1.0, -1.0, -1.0, 1.0, -1.0, 1.0, 1.0, 1.0, -1.0, 1.0, 1.0, 1.0, 1.0, -1.0, 1.0, 1.0, -1.0, 1.0, 1.0, -1.0, -1.0, 1.0, 1.0, -1.0, -1.0, 1.0, 1.0, -1.0, 1.0, -1.0, -1.0, -1.0, -1.0, -1.0, -1.0, -1.0, -1.0, -1.0, 1.0, -1.0, 1.0, 1.0],
        "\$.scene.children[0].geometry.attributes.position.itemSize" => 3.0,
        "\$.scene.children[0].geometry.groups#" => 0.0,
        "\$.scene.children[0].geometry.morph#" => 1.0,
        "\$.scene.children[0].geometry.morph[0]" => Float64[-0.5, 0.0, 0.25, 0.0, 0.0, 0.0, 0.10000000149011612, 0.20000000298023224, 0.30000001192092896, 0.10000000149011612, 0.20000000298023224, 0.30000001192092896, 0.0, 0.0, 0.0, -0.5, 0.0, 0.25, 0.0, 0.0, 0.0, 0.0, 0.0, 0.0, 0.0, 0.0, 0.0, 0.0, 0.0, 0.0, -0.5, 0.0, 0.25, 0.0, 0.0, 0.0, 0.0, 0.0, 0.0, 0.0, 0.0, 0.0, 0.0, 0.0, 0.0, 0.0, 0.0, 0.0, 0.0, 0.0, 0.0, 0.0, 0.0, 0.0, 0.0, 0.0, 0.0, 0.10000000149011612, 0.20000000298023224, 0.30000001192092896, 0.0, 0.0, 0.0, 0.0, 0.0, 0.0, 0.0, 0.0, 0.0, 0.0, 0.0, 0.0, 0.0, 0.0, 0.0, -0.5, 0.0, 0.25, 0.0, 0.0, 0.0, 0.0, 0.0, 0.0, 0.0, 0.0, 0.0, 0.0, 0.0, 0.0, 0.0, 0.0, 0.0, 0.0, 0.0, 0.0, 0.0, 0.0, 0.0, 0.0, 0.0, 0.0, 0.10000000149011612, 0.20000000298023224, 0.30000001192092896, 0.0, 0.0, 0.0],
        "\$.scene.children[0].material.alphaMap" => "null",
        "\$.scene.children[0].material.aoMap" => "null",
        "\$.scene.children[0].material.bumpMap" => "null",
        "\$.scene.children[0].material.bumpScale" => 1.0,
        "\$.scene.children[0].material.color" => Float64[0.6038273388475408, 0.6038273388475408, 0.6038273388475408],
        "\$.scene.children[0].material.displacementMap" => "null",
        "\$.scene.children[0].material.displacementScale" => 1.0,
        "\$.scene.children[0].material.emissive" => Float64[0.0, 0.0, 0.0],
        "\$.scene.children[0].material.emissiveIntensity" => 1.0,
        "\$.scene.children[0].material.emissiveMap" => "null",
        "\$.scene.children[0].material.envMap" => "null",
        "\$.scene.children[0].material.map" => "null",
        "\$.scene.children[0].material.normalMap" => "null",
        "\$.scene.children[0].material.opacity" => 1.0,
        "\$.scene.children[0].material.reflectivity" => 1.0,
        "\$.scene.children[0].material.shininess" => 30.0,
        "\$.scene.children[0].material.specular" => Float64[0.005605391621829108, 0.005605391621829108, 0.005605391621829108],
        "\$.scene.children[0].material.specularMap" => "null",
        "\$.scene.children[0].material.transparent" => false,
        "\$.scene.children[0].material.type" => "MeshPhongMaterial",
        "\$.scene.children[0].material.vertexColors" => false,
        "\$.scene.children[0].matrix" => Float64[1.0, 0.0, 0.0, 0.0, 0.0, 1.0, 0.0, 0.0, 0.0, 0.0, 1.0, 0.0, 0.0, 0.0, 0.0, 1.0],
        "\$.scene.children[0].morphNames#" => 1.0,
        "\$.scene.children[0].morphNames[0]" => "Smile",
        "\$.scene.children[0].morphTargetInfluences" => Float64[0.0],
        "\$.scene.children[0].name" => "Face",
        "\$.scene.children[0].type" => "Mesh",
        "\$.scene.children[0].userData.originalName" => "Face",
        "\$.scene.children[1].children#" => 0.0,
        "\$.scene.children[1].geometry.attributes.position.array" => Float64[1.0, 1.0, 1.0, -1.0, 1.0, 1.0, -1.0, -1.0, 1.0, -1.0, -1.0, 1.0, 1.0, -1.0, 1.0, 1.0, 1.0, 1.0, 1.0, 1.0, -1.0, -1.0, 1.0, -1.0, -1.0, 1.0, 1.0, -1.0, 1.0, 1.0, 1.0, 1.0, 1.0, 1.0, 1.0, -1.0, 1.0, -1.0, -1.0, -1.0, -1.0, -1.0, -1.0, 1.0, -1.0, -1.0, 1.0, -1.0, 1.0, 1.0, -1.0, 1.0, -1.0, -1.0, 1.0, -1.0, 1.0, -1.0, -1.0, 1.0, -1.0, -1.0, -1.0, -1.0, -1.0, -1.0, 1.0, -1.0, -1.0, 1.0, -1.0, 1.0, 1.0, 1.0, -1.0, 1.0, 1.0, 1.0, 1.0, -1.0, 1.0, 1.0, -1.0, 1.0, 1.0, -1.0, -1.0, 1.0, 1.0, -1.0, -1.0, 1.0, 1.0, -1.0, 1.0, -1.0, -1.0, -1.0, -1.0, -1.0, -1.0, -1.0, -1.0, -1.0, 1.0, -1.0, 1.0, 1.0],
        "\$.scene.children[1].geometry.attributes.position.itemSize" => 3.0,
        "\$.scene.children[1].geometry.groups#" => 6.0,
        "\$.scene.children[1].geometry.groups[0]" => Float64[0.0, 6.0],
        "\$.scene.children[1].geometry.groups[1]" => Float64[6.0, 6.0],
        "\$.scene.children[1].geometry.groups[2]" => Float64[12.0, 6.0],
        "\$.scene.children[1].geometry.groups[3]" => Float64[18.0, 6.0],
        "\$.scene.children[1].geometry.groups[4]" => Float64[24.0, 6.0],
        "\$.scene.children[1].geometry.groups[5]" => Float64[30.0, 6.0],
        "\$.scene.children[1].geometry.morph#" => 1.0,
        "\$.scene.children[1].geometry.morph[0]" => Float64[0.0, 0.0, 0.0, 0.0, 0.0, 0.0, 0.0, 0.0, 0.0, 0.0, 0.0, 0.0, 0.0, 1.0, 0.0, 0.0, 0.0, 0.0, 0.0, 0.0, 0.0, 0.0, 0.0, 0.0, 0.0, 0.0, 0.0, 0.0, 0.0, 0.0, 0.0, 0.0, 0.0, 0.0, 0.0, 0.0, 0.0, 0.0, 0.0, 0.0, 0.0, 0.0, 0.0, 0.0, 0.0, 0.0, 0.0, 0.0, 0.0, 0.0, 0.0, 0.0, 0.0, 0.0, 0.0, 1.0, 0.0, 0.0, 0.0, 0.0, 0.0, 0.0, 0.0, 0.0, 0.0, 0.0, 0.0, 0.0, 0.0, 0.0, 1.0, 0.0, 0.0, 0.0, 0.0, 0.0, 0.0, 0.0, 0.0, 1.0, 0.0, 0.0, 1.0, 0.0, 0.0, 0.0, 0.0, 0.0, 0.0, 0.0, 0.0, 0.0, 0.0, 0.0, 0.0, 0.0, 0.0, 0.0, 0.0, 0.0, 0.0, 0.0, 0.0, 0.0, 0.0, 0.0, 0.0, 0.0],
        "\$.scene.children[1].material#" => 6.0,
        "\$.scene.children[1].material[0].alphaMap" => "null",
        "\$.scene.children[1].material[0].aoMap" => "null",
        "\$.scene.children[1].material[0].bumpMap" => "null",
        "\$.scene.children[1].material[0].bumpScale" => 1.0,
        "\$.scene.children[1].material[0].color" => Float64[1.0, 1.0, 1.0],
        "\$.scene.children[1].material[0].displacementMap" => "null",
        "\$.scene.children[1].material[0].displacementScale" => 1.0,
        "\$.scene.children[1].material[0].emissive" => Float64[0.0, 0.0, 0.0],
        "\$.scene.children[1].material[0].emissiveIntensity" => 1.0,
        "\$.scene.children[1].material[0].emissiveMap" => "null",
        "\$.scene.children[1].material[0].envMap" => "null",
        "\$.scene.children[1].material[0].map" => "null",
        "\$.scene.children[1].material[0].normalMap" => "null",
        "\$.scene.children[1].material[0].opacity" => 1.0,
        "\$.scene.children[1].material[0].reflectivity" => 1.0,
        "\$.scene.children[1].material[0].shininess" => 30.0,
        "\$.scene.children[1].material[0].specular" => Float64[0.005605391621829108, 0.005605391621829108, 0.005605391621829108],
        "\$.scene.children[1].material[0].specularMap" => "null",
        "\$.scene.children[1].material[0].transparent" => false,
        "\$.scene.children[1].material[0].type" => "MeshPhongMaterial",
        "\$.scene.children[1].material[0].vertexColors" => false,
        "\$.scene.children[1].material[1].alphaMap" => "null",
        "\$.scene.children[1].material[1].aoMap" => "null",
        "\$.scene.children[1].material[1].bumpMap" => "null",
        "\$.scene.children[1].material[1].bumpScale" => 1.0,
        "\$.scene.children[1].material[1].color" => Float64[1.0, 1.0, 1.0],
        "\$.scene.children[1].material[1].displacementMap" => "null",
        "\$.scene.children[1].material[1].displacementScale" => 1.0,
        "\$.scene.children[1].material[1].emissive" => Float64[0.0, 0.0, 0.0],
        "\$.scene.children[1].material[1].emissiveIntensity" => 1.0,
        "\$.scene.children[1].material[1].emissiveMap" => "null",
        "\$.scene.children[1].material[1].envMap" => "null",
        "\$.scene.children[1].material[1].map" => "null",
        "\$.scene.children[1].material[1].normalMap" => "null",
        "\$.scene.children[1].material[1].opacity" => 1.0,
        "\$.scene.children[1].material[1].reflectivity" => 1.0,
        "\$.scene.children[1].material[1].shininess" => "null",
        "\$.scene.children[1].material[1].specular" => "null",
        "\$.scene.children[1].material[1].specularMap" => "null",
        "\$.scene.children[1].material[1].transparent" => false,
        "\$.scene.children[1].material[1].type" => "MeshLambertMaterial",
        "\$.scene.children[1].material[1].vertexColors" => false,
        "\$.scene.children[1].material[2].alphaMap" => "null",
        "\$.scene.children[1].material[2].aoMap" => "null",
        "\$.scene.children[1].material[2].bumpMap" => "null",
        "\$.scene.children[1].material[2].bumpScale" => 1.0,
        "\$.scene.children[1].material[2].color" => Float64[1.0, 1.0, 1.0],
        "\$.scene.children[1].material[2].displacementMap" => "null",
        "\$.scene.children[1].material[2].displacementScale" => 1.0,
        "\$.scene.children[1].material[2].emissive" => Float64[0.0, 0.0, 0.0],
        "\$.scene.children[1].material[2].emissiveIntensity" => 1.0,
        "\$.scene.children[1].material[2].emissiveMap" => "null",
        "\$.scene.children[1].material[2].envMap" => "null",
        "\$.scene.children[1].material[2].map" => "null",
        "\$.scene.children[1].material[2].normalMap" => "null",
        "\$.scene.children[1].material[2].opacity" => 1.0,
        "\$.scene.children[1].material[2].reflectivity" => 1.0,
        "\$.scene.children[1].material[2].shininess" => 30.0,
        "\$.scene.children[1].material[2].specular" => Float64[0.005605391621829108, 0.005605391621829108, 0.005605391621829108],
        "\$.scene.children[1].material[2].specularMap" => "null",
        "\$.scene.children[1].material[2].transparent" => false,
        "\$.scene.children[1].material[2].type" => "MeshPhongMaterial",
        "\$.scene.children[1].material[2].vertexColors" => false,
        "\$.scene.children[1].material[3].alphaMap" => "null",
        "\$.scene.children[1].material[3].aoMap" => "null",
        "\$.scene.children[1].material[3].bumpMap" => "null",
        "\$.scene.children[1].material[3].bumpScale" => 1.0,
        "\$.scene.children[1].material[3].color" => Float64[1.0, 1.0, 1.0],
        "\$.scene.children[1].material[3].displacementMap" => "null",
        "\$.scene.children[1].material[3].displacementScale" => 1.0,
        "\$.scene.children[1].material[3].emissive" => Float64[0.0, 0.0, 0.0],
        "\$.scene.children[1].material[3].emissiveIntensity" => 1.0,
        "\$.scene.children[1].material[3].emissiveMap" => "null",
        "\$.scene.children[1].material[3].envMap" => "null",
        "\$.scene.children[1].material[3].map" => "null",
        "\$.scene.children[1].material[3].normalMap" => "null",
        "\$.scene.children[1].material[3].opacity" => 1.0,
        "\$.scene.children[1].material[3].reflectivity" => 1.0,
        "\$.scene.children[1].material[3].shininess" => "null",
        "\$.scene.children[1].material[3].specular" => "null",
        "\$.scene.children[1].material[3].specularMap" => "null",
        "\$.scene.children[1].material[3].transparent" => false,
        "\$.scene.children[1].material[3].type" => "MeshLambertMaterial",
        "\$.scene.children[1].material[3].vertexColors" => false,
        "\$.scene.children[1].material[4].alphaMap" => "null",
        "\$.scene.children[1].material[4].aoMap" => "null",
        "\$.scene.children[1].material[4].bumpMap" => "null",
        "\$.scene.children[1].material[4].bumpScale" => 1.0,
        "\$.scene.children[1].material[4].color" => Float64[1.0, 1.0, 1.0],
        "\$.scene.children[1].material[4].displacementMap" => "null",
        "\$.scene.children[1].material[4].displacementScale" => 1.0,
        "\$.scene.children[1].material[4].emissive" => Float64[0.0, 0.0, 0.0],
        "\$.scene.children[1].material[4].emissiveIntensity" => 1.0,
        "\$.scene.children[1].material[4].emissiveMap" => "null",
        "\$.scene.children[1].material[4].envMap" => "null",
        "\$.scene.children[1].material[4].map" => "null",
        "\$.scene.children[1].material[4].normalMap" => "null",
        "\$.scene.children[1].material[4].opacity" => 1.0,
        "\$.scene.children[1].material[4].reflectivity" => 1.0,
        "\$.scene.children[1].material[4].shininess" => 30.0,
        "\$.scene.children[1].material[4].specular" => Float64[0.005605391621829108, 0.005605391621829108, 0.005605391621829108],
        "\$.scene.children[1].material[4].specularMap" => "null",
        "\$.scene.children[1].material[4].transparent" => false,
        "\$.scene.children[1].material[4].type" => "MeshPhongMaterial",
        "\$.scene.children[1].material[4].vertexColors" => false,
        "\$.scene.children[1].material[5].alphaMap" => "null",
        "\$.scene.children[1].material[5].aoMap" => "null",
        "\$.scene.children[1].material[5].bumpMap" => "null",
        "\$.scene.children[1].material[5].bumpScale" => 1.0,
        "\$.scene.children[1].material[5].color" => Float64[1.0, 1.0, 1.0],
        "\$.scene.children[1].material[5].displacementMap" => "null",
        "\$.scene.children[1].material[5].displacementScale" => 1.0,
        "\$.scene.children[1].material[5].emissive" => Float64[0.0, 0.0, 0.0],
        "\$.scene.children[1].material[5].emissiveIntensity" => 1.0,
        "\$.scene.children[1].material[5].emissiveMap" => "null",
        "\$.scene.children[1].material[5].envMap" => "null",
        "\$.scene.children[1].material[5].map" => "null",
        "\$.scene.children[1].material[5].normalMap" => "null",
        "\$.scene.children[1].material[5].opacity" => 1.0,
        "\$.scene.children[1].material[5].reflectivity" => 1.0,
        "\$.scene.children[1].material[5].shininess" => "null",
        "\$.scene.children[1].material[5].specular" => "null",
        "\$.scene.children[1].material[5].specularMap" => "null",
        "\$.scene.children[1].material[5].transparent" => false,
        "\$.scene.children[1].material[5].type" => "MeshLambertMaterial",
        "\$.scene.children[1].material[5].vertexColors" => false,
        "\$.scene.children[1].matrix" => Float64[1.0, 0.0, 0.0, 0.0, 0.0, 1.0, 0.0, 0.0, 0.0, 0.0, 1.0, 0.0, 3.0, 0.0, 0.0, 1.0],
        "\$.scene.children[1].morphNames#" => 1.0,
        "\$.scene.children[1].morphNames[0]" => "Raise",
        "\$.scene.children[1].morphTargetInfluences" => Float64[0.0],
        "\$.scene.children[1].name" => "Split",
        "\$.scene.children[1].type" => "Mesh",
        "\$.scene.children[1].userData.originalName" => "Split",
        "\$.scene.matrix" => Float64[1.0, 0.0, 0.0, 0.0, 0.0, 1.0, 0.0, 0.0, 0.0, 0.0, 1.0, 0.0, 0.0, 0.0, 0.0, 1.0],
        "\$.scene.name" => "",
        "\$.scene.type" => "Group",
    ],
    "big_span.fbx" => Pair{String,Any}[
        "\$.animations#" => 1.0,
        "\$.animations[0].duration" => 2.0,
        "\$.animations[0].name" => "Take",
        "\$.animations[0].tracks#" => 1.0,
        "\$.animations[0].tracks[0].interpolation" => 2301.0,
        "\$.animations[0].tracks[0].name" => "M.quaternion",
        "\$.animations[0].tracks[0].times" => Float64[0.0, 0.0, 0.6666666865348816, 2.0],
        "\$.animations[0].tracks[0].type" => "quaternion",
        "\$.animations[0].tracks[0].values" => Float64[0.0, 0.0, 0.0, 1.0, 0.0, 0.0, 0.0, 1.0, -0.5, 0.0, 0.0, 0.8660253882408142, -0.5, 0.0, 0.0, 0.8660253882408142],
        "\$.scene.children#" => 0.0,
        "\$.scene.matrix" => Float64[1.0, 0.0, 0.0, 0.0, 0.0, 1.0, 0.0, 0.0, 0.0, 0.0, 1.0, 0.0, 0.0, 0.0, 0.0, 1.0],
        "\$.scene.name" => "M",
        "\$.scene.type" => "Group",
        "\$.scene.userData.originalName" => "M",
    ],
    "big_span2.fbx" => Pair{String,Any}[
        "\$.animations#" => 1.0,
        "\$.animations[0].duration" => 3.0,
        "\$.animations[0].name" => "Take",
        "\$.animations[0].tracks#" => 1.0,
        "\$.animations[0].tracks[0].interpolation" => 2301.0,
        "\$.animations[0].tracks[0].name" => "M.quaternion",
        "\$.animations[0].tracks[0].times" => Float64[0.0, 0.0, 0.8999999761581421, 1.0, 1.4500000476837158, 1.899999976158142, 3.0],
        "\$.animations[0].tracks[0].type" => "quaternion",
        "\$.animations[0].tracks[0].values" => Float64[0.0, 0.0, 0.0, 1.0, 0.0, 0.0, 0.0, 1.0, -0.9510565400123596, 0.0, 0.0, 0.30901700258255005, -0.9848077297210693, 0.0, 0.0, 0.1736481785774231, -0.9998477101325989, 0.0, 0.0, 0.017452405765652657, -0.9902680516242981, 0.0, 0.0, -0.13917310535907745, -0.9961947202682495, 0.0, 0.0, -0.08715574443340302],
        "\$.scene.children#" => 0.0,
        "\$.scene.matrix" => Float64[1.0, 0.0, 0.0, 0.0, 0.0, 1.0, 0.0, 0.0, 0.0, 0.0, 1.0, 0.0, 0.0, 0.0, 0.0, 1.0],
        "\$.scene.name" => "M",
        "\$.scene.type" => "Group",
        "\$.scene.userData.originalName" => "M",
    ],
    "misaligned.fbx" => Pair{String,Any}[
        "\$.animations#" => 1.0,
        "\$.animations[0].duration" => 2.0,
        "\$.animations[0].name" => "Take",
        "\$.animations[0].tracks#" => 1.0,
        "\$.animations[0].tracks[0].interpolation" => 2301.0,
        "\$.animations[0].tracks[0].name" => "M.position",
        "\$.animations[0].tracks[0].times" => Float64[0.0, 1.0, 2.0],
        "\$.animations[0].tracks[0].type" => "vector",
        "\$.animations[0].tracks[0].values" => Float64[0.0, 0.0, 0.0, 0.0, 10.0, 0.0, 4.0, 0.0, 0.0],
        "\$.scene.children#" => 0.0,
        "\$.scene.matrix" => Float64[1.0, 0.0, 0.0, 0.0, 0.0, 1.0, 0.0, 0.0, 0.0, 0.0, 1.0, 0.0, 0.0, 0.0, 0.0, 1.0],
        "\$.scene.name" => "M",
        "\$.scene.type" => "Group",
        "\$.scene.userData.originalName" => "M",
    ],
)


# ---- stage 6 fixtures: mutation fuzzing and a large file ----
# A fixed 64-bit LCG (the fixtures' generator) so every run mutates alike.
mutable struct FBXFuzzRng
    state::UInt64
end
fbx_next!(r::FBXFuzzRng) = (r.state = r.state * 0x5851f42d4c957f2d + 0x14057b7ef767814f; r.state >> 11)
fbx_rand!(r::FBXFuzzRng, n::Integer) = Int(fbx_next!(r) % UInt64(n)) + 1     # 1:n

# One mutation of `bytes`: overwrite a byte, flip a bit, delete or repeat a
# span, insert random bytes, truncate, or overwrite a 4-byte length or
# offset with an extreme value.
function fbx_mutate(bytes::Vector{UInt8}, r::FBXFuzzRng)
    b = copy(bytes)
    n = length(b)
    kind = fbx_rand!(r, 7)
    i = fbx_rand!(r, n)
    if kind == 1
        b[i] = UInt8(fbx_next!(r) & 0xff)
    elseif kind == 2
        b[i] ⊻= UInt8(1) << (fbx_next!(r) % 8)
    elseif kind == 3
        deleteat!(b, i:min(n, i + fbx_rand!(r, 16) - 1))
    elseif kind == 4
        j = min(n, i + fbx_rand!(r, 16) - 1)
        splice!(b, i:(i - 1), b[i:j])
    elseif kind == 5
        splice!(b, i:(i - 1), UInt8[UInt8(fbx_next!(r) & 0xff) for _ in 1:fbx_rand!(r, 8)])
    elseif kind == 6
        resize!(b, i - 1)
    else
        v = (0x00000000, 0xffffffff, 0x7fffffff, 0x80000000, UInt32(n), UInt32(n + 1))[fbx_rand!(r, 6)]
        for k in 0:3
            i + k <= n && (b[i + k] = UInt8((v >> (8k)) & 0xff))
        end
    end
    return b
end

# The fuzz corpus: binary and ASCII files with every section the loader reads.
function fbx_fuzz_corpus()
    scenes = [fbx_transform_scene(1), fbx_camera_light_scene(), fbx_cube_scene(), fbx_ngon_scene(), fbx_morph_scene(),
              fbx_nurbs_scene(), fbx_material_scene(), fbx_skin_scene(), fbx_anim_scene(), fbx_morph_anim_scene()]
    return vcat([fbx_binary(s) for s in scenes], [fbx_ascii(s) for s in scenes],
                [fbx_binary(fbx_cube_scene(); version=7500), fbx_binary(fbx_large_scene(3))])
end

# Parse `bytes`; nothing when it loads or raises ArgumentError, else the error.
function fbx_unexpected_error(bytes, base)
    try
        Diff3D.parse_fbx(bytes; base_path=base)
    catch err
        err isa ArgumentError && return nothing
        return err
    end
    return nothing
end

# A large binary file: a grid mesh of `n` x `n` quads with normals, UVs and
# a material layer, zlib-compressed arrays (stored blocks), and an animated
# model.
function fbx_large_scene(n::Int)
    v = Float64[]
    for j in 0:n, i in 0:n
        append!(v, (i / n, j / n, 0.25 * sin(i + j)))
    end
    poly = Int32[]
    for j in 0:(n - 1), i in 0:(n - 1)
        a = Int32(j * (n + 1) + i)
        append!(poly, (a, a + 1, a + n + 2, ~(a + n + 1)))
    end
    nv = length(poly)
    geo = FGeo(10, "Grid", FA("Vertices", FZ(v)), FA("PolygonVertexIndex", FZ(poly)),
        FLayer("LayerElementNormal", 0, "ByPolygonVertex", "Direct", FA("Normals", FZ(repeat(Float64[0, 0, 1], nv)))),
        FLayer("LayerElementUV", 0, "ByVertice", "Direct", FA("UV", FZ(Float64[x for k in 1:3:length(v) for x in (v[k], v[k + 1])]))),
        FLayer("LayerElementMaterial", 0, "ByPolygon", "IndexToDirect", FA("Materials", FZ(Int32[k % 2 for k in 0:(n * n - 1)]))))
    keys = collect(range(0, 10; length=max(2, n)))
    fbx_file(FNodeT[FModel(1, "Grid", "Mesh"), geo, FMat(200, "A", "phong"), FMat(201, "B", "lambert"),
                    FStack(500, "Take"), FLayerA(501, "Base"), FCurveNode(100, "T", FD("d|X", 0)),
                    FNode("AnimationCurve", Int64(101), FName("AnimCurve", ""), "";
                          children=FNodeT[FA("KeyTime", FZ(fbx_ticks(keys))), FA("KeyValueFloat", FZ(Float32.(sin.(keys))))])],
             FNodeT[FC("OO", 1, 0), FC("OO", 10, 1), FC("OO", 200, 1), FC("OO", 201, 1), FC("OO", 501, 500),
                    FC("OO", 100, 501), FC("OP", 100, 1, "Lcl Translation"), FC("OP", 101, 100, "d|X")])
end


# Oracle: three.js r186 BinaryParser/TextParser (FBXLoader.js:3452-4348) run
# under Node on the same bytes; each hash is SHA-256 of JSON.stringify(FBXTree).
@testset "FBX binary and ASCII readers build three.js's FBXTree" begin
    sample = fbx_sample_nodes()
    sha_binary = "c87e7cc69d4cb5f7a6d5f811a83bf9070d60bf7d5ed00868213f6aad64612bd6"
    sha_ascii = "bb37c520a6e9dedd3a6e1f186cc70ec4494721dbb37723b46a60ffd3f56400ac"
    for version in (6400, 7400, 7500, 7700)   # 32-bit node headers below 7500, 64-bit from 7500
        @test fbx_tree_sha(fbx_binary(sample; version)) == sha_binary
    end
    @test fbx_tree_sha(fbx_ascii(sample)) == sha_ascii
    @test fbx_tree_sha(fbx_ascii(sample; wrap=2)) == sha_ascii       # array continuation lines
    @test fbx_tree_sha(codeunits(replace(String(fbx_ascii(sample; wrap=3)), "\n" => "\r\n"))) == sha_ascii
    @test fbx_tree_sha(codeunits(FBX_ASCII_EDGES)) == "745abcd97cc1bc6cfa589f761325f5c10bd680e2aef11b6673752900e97e99de"
    @test fbx_tree_sha(fbx_binary(fbx_dups_nodes())) == "52d0117b1d1ca8af340704ec1a89c82c384d6ed468c194ed96d250e7fab08d6d"
    @test fbx_tree_sha(fbx_binary([FNode("", Int32(1), Int32(2)), FNode("Objects"; children=[FNode("", Int32(3), Int32(4))])])) ==
          "79c6ce9226526cc0b087c9136fb97a61598334175aa32b139c040b795ef34127"
    @test fbx_tree_sha(fbx_binary([FNode("Objects"; children=[FA("Z", FZ(Float64[1, 2, 3]))])])) ==
          "780c0cea3203d500dac173d833559de18c01f445a0784ab7ada8f3145486dbd4"
    bom = "﻿; c\nFBXHeaderExtension:  {\n\tFBXVersion: 7400\n}\nObjects:  {\n\tModel: 1, \"Model::Ünï\", \"Null\" {\n\t}\n}\n"
    @test fbx_tree_sha(codeunits(bom)) == "76e049af7668cc6d341395eb73f74df7ef367c3087ca24e9499df712fd112650"
    # endOfContent (FBXLoader.js:3815-3835) stops 176 bytes before the end of
    # a short file, so three.js reads this 300-byte prefix as the tree of its
    # first nodes (SHA-256 29952ae7...fcf46 under Node). Diff3D-only: the
    # null record that closes the node list is missing, so it is truncated.
    @test_throws ArgumentError Diff3D._fbx_parse_tree(fbx_binary(sample)[1:300])

    # Readable spot checks of the same trees (values printed by three.js).
    t = Diff3D._fbx_parse_tree(fbx_binary(sample))
    models = Diff3D._fbx_get(Diff3D._fbx_get(t, "Objects"), "Model")
    @test Diff3D._fbx_keys(models) == ["7", "1001", "5000000000"]      # array-index keys first
    cube = Diff3D._fbx_get(models, "1001")
    @test Diff3D._fbx_get(Diff3D._fbx_get(cube, "Lcl_Translation"), "value") == Any[1.0, 2.0, 3.0]
    @test Diff3D._fbx_get(cube, "Flt") === 0.10000000149011612        # an F property as a double
    @test Diff3D._fbx_get(cube, "Short") === Int64(-7)
    @test Diff3D._fbx_get(cube, "attrName") == "Cube"                  # "Cube\0\1Model" up to the NUL
    e = Diff3D._fbx_parse_tree(Vector{UInt8}(codeunits(FBX_ASCII_EDGES)))
    a = Diff3D._fbx_get(Diff3D._fbx_get(Diff3D._fbx_get(e, "Objects"), "Model"), "12")
    @test Diff3D._fbx_get(a, "attrName") == "A::B"
    @test Diff3D._fbx_get(Diff3D._fbx_get(a, "Number_of things"), "value") === 2.5
    @test Diff3D._fbx_get(Diff3D._fbx_get(a, "Vec"), "value") == "1,2,3"   # "Vector" stays text in ASCII
    @test isnan(Diff3D._fbx_get(Diff3D._fbx_get(a, "Nan"), "value"))
    @test Diff3D._fbx_get(a, "Empty") == "value with nbsp"
    geo = Diff3D._fbx_get(Diff3D._fbx_get(Diff3D._fbx_get(e, "Objects"), "Geometry"), "5")
    @test Diff3D._fbx_get(Diff3D._fbx_get(geo, "Vertices"), "a") == [150.0, -0.25, 0.5]
end

@testset "FBX readers reject what three.js cannot read" begin
    sample = fbx_binary(fbx_sample_nodes())
    rejects(bytes) = (try Diff3D._fbx_parse_tree(Vector{UInt8}(bytes)); false catch err; err isa ArgumentError end)
    # three.js: RangeError, unknown property type, unknown/unsupported format or version.
    @test rejects(sample[1:25])                                          # header cut before the version
    @test rejects(sample[1:20])                                          # short magic, not ASCII either
    v61 = copy(sample); v61[24:27] .= reinterpret(UInt8, [htol(UInt32(6100))])
    @test rejects(v61)                                                   # binary FileVersion < 6400
    beyond = copy(sample); beyond[28:31] .= reinterpret(UInt8, [htol(UInt32(length(sample) + 100))])
    @test rejects(beyond)                                                # end offset beyond the file
    badtype = copy(sample); badtype[60] = UInt8('Q')
    @test rejects(badtype)
    z = fbx_binary([FNode("Objects"; children=[FA("Z", FZ(Float64[1, 2, 3]))])])
    k = findfirst(i -> z[i] == 0x78 && z[i + 1] == 0x01, 1:(length(z) - 1))
    zb = copy(z); zb[k] = 0x79
    @test rejects(zb)                                                    # fflate: invalid zlib data
    al = fbx_binary([FNode("Objects"; children=[FA("A", Float64[1, 2])])])
    j = findfirst(i -> al[i] == UInt8('d') && al[i + 1] == 0x02, 1:(length(al) - 1))
    alb = copy(al); alb[(j + 1):(j + 4)] .= reinterpret(UInt8, [htol(UInt32(1000))])
    @test rejects(alb)                                                   # array longer than the data
    @test rejects(fbx_binary([FNode("Objects"; children=[FNode("Single", Int32(5)), FNode("Single", Int32(6), Int32(7))])]))
    head = "; FBX 7.4.0 project file\n"
    @test rejects(codeunits(head * "FBXHeaderExtension:  {\n\tFBXVersion: 6100\n}\n"))
    @test rejects(codeunits("FBXHeaderExtension:  {\n\tFBXVersion: 7400\n}\n"))   # isFbxFormatASCII: 'd' at offset 6
    @test rejects(codeunits(head * "Objects:  {\n}\n"))                  # no FBXVersion
    @test rejects(codeunits(head * "FBXHeaderExtension:  {\n\tFBXVersion: 7400\n}\nFoo: 1\n"))
    @test rejects(codeunits(head * "FBXHeaderExtension:  {\n\tFBXVersion: 7400\n}\nObjects:  {\n\tVideo: 1, \"Video::V\", \"Clip\" {\n\t\tContent: ,"))
    @test rejects(codeunits(head * "FBXHeaderExtension:  {\n\tFBXVersion: 7400\n}\nProperties70:  {\n\tP: \"A\", \"int\", \"\", \"\",1\n}\n"))
    # Diff3D-only: an unclosed node followed by a column-0 line (three.js
    # appends the line to an undefined array and reads NaN).
    @test rejects(codeunits(head * "FBXHeaderExtension:  {\n\tFBXVersion: 7400\n}\nObjects:  {\n\tModel: 1, \"Model::X\", \"Null\" {\n\t}\nStray: {\n}\n"))
    # 64-bit ids beyond 2^53 are kept exactly (three.js getInt64 rounds them, FBXLoader.js:4208-4245).
    big = Diff3D._fbx_parse_tree(fbx_binary([FNode("Objects"; children=[FNode("Model", Int64(2)^60 + 1, FName("Model", "M"), "Null")])]))
    @test Diff3D._fbx_keys(Diff3D._fbx_get(Diff3D._fbx_get(big, "Objects"), "Model")) == [string(Int64(2)^60 + 1)]
end


# ---- stage 2: the scene graph three.js FBXLoader.parse returns ----
# Mirrors flatten() of the oracle generator: sorted keys, numeric arrays as
# leaves, other arrays as a "#" count plus their elements.
function fbx_flatten!(out, v, path)
    if v isa Dict
        for k in sort!(collect(keys(v)))
            k == "world" && continue     # follows from the local matrices
            fbx_flatten!(out, v[k], path * "." * k)
        end
    elseif v isa AbstractVector
        if !isempty(v) && all(x -> x isa Real && !(x isa Bool), v)
            out[path] = Float64.(v)
        else
            out[path * "#"] = Float64(length(v))
            for (i, x) in enumerate(v)
                fbx_flatten!(out, x, "$path[$(i - 1)]")
            end
        end
    else
        out[path] = v === nothing ? "null" : v
    end
    return out
end

fbx_scene_flat(bytes; base="/base/") = fbx_flatten!(Dict{String,Any}(), fbx_dump_asset(bytes; base=base), "\$")

fbx_close(a::Bool, b::Bool) = a === b
# Float32 attributes may differ in their last bit (three.js rounds after its
# own matrix products), so geometry compares to 1e-6.
fbx_close(a::Bool, b::Bool, tol) = a === b
fbx_close(a::Real, b::Real, tol) = !(a isa Bool) && !(b isa Bool) && abs(a - b) <= tol * max(1.0, abs(a), abs(b))
fbx_close(a::AbstractVector, b::AbstractVector, tol) = length(a) == length(b) && all(fbx_close.(a, b, tol))
fbx_close(a, b, tol) = a === b || (a isa AbstractString && b isa AbstractString && a == b)
fbx_close(a, b) = fbx_close(a, b, 1e-9)

# The first oracle entry the Diff3D scene does not reproduce, or nothing.
function fbx_oracle_mismatch(bytes, oracle; base="/base/")
    flat = fbx_scene_flat(bytes; base=base)
    keys_jl = sort!(collect(keys(flat)))
    keys_js = sort!(first.(oracle))
    keys_jl == keys_js || return "keys: only Diff3D $(setdiff(keys_jl, keys_js)), only three.js $(setdiff(keys_js, keys_jl))"
    for (k, v) in oracle
        fbx_close(flat[k], v, occursin(".geometry", k) ? 1e-6 : 1e-9) || return "$k: $(flat[k]) vs three.js $v"
    end
    return nothing
end

fbx_scene_rejects(bytes) = (try Diff3D.parse_fbx(bytes); false catch err; err isa ArgumentError end)

# Oracle: scene.mjs ran three.js r186 FBXLoader.parse (FBXLoader.js:902-1045)
# under Node on the same bytes; the values are its output, to 1e-9.
@testset "FBX models, transforms, cameras and lights match three.js" begin
    # generateTransform (FBXLoader.js:4466-4581) with every RotationOrder
    # (getEulerOrder, 4585-4608; 6 "SphericXYZ" reads as ZYX) and InheritType.
    for seed in (1, 2)
        @test fbx_oracle_mismatch(fbx_binary(fbx_transform_scene(seed)), FBX_SCENE_ORACLE["transform_$seed.fbx"]) === nothing
    end
    @test fbx_oracle_mismatch(fbx_ascii(fbx_transform_scene(3)), FBX_SCENE_ORACLE["transform_ascii.fbx"]) === nothing
    # createCamera (1152-1241), createLight (1244-1368), setLookAtProperties
    # (1514-1550), parsePoseNodes (1617-1653) applied at 962-1005,
    # addGlobalSceneSettings (1655-1686: ambient light, unitScaleFactor) and
    # UpAxis 2 (1031-1041).
    cl = fbx_camera_light_scene()
    @test fbx_oracle_mismatch(fbx_binary(cl), FBX_SCENE_ORACLE["camlight.fbx"]) === nothing
    @test fbx_oracle_mismatch(fbx_ascii(cl), FBX_SCENE_ORACLE["camlight.fbx"]) === nothing
    # A lone top-level group becomes the result (1017-1023).
    @test fbx_oracle_mismatch(fbx_binary(fbx_single_group_scene(1)), FBX_SCENE_ORACLE["single_up1.fbx"]) === nothing
    @test fbx_oracle_mismatch(fbx_binary(fbx_single_group_scene(2)), FBX_SCENE_ORACLE["single_up2.fbx"]) === nothing
    # The last parent connection wins (parseScene, 916-929).
    @test fbx_oracle_mismatch(fbx_binary(fbx_file(FNodeT[FModel(1, "A", "Null"), FModel(2, "B", "Null"), FModel(3, "C", "Null")],
                                                  FNodeT[FC("OO", 1, 0), FC("OO", 2, 0), FC("OO", 3, 1), FC("OO", 3, 2)])),
                              FBX_SCENE_ORACLE["twoparents.fbx"]) === nothing
    @test fbx_oracle_mismatch(fbx_binary(fbx_file(FNodeT[FModel(1, "A", "Null", FV("Lcl Scaling", 0, 1, 1))], FNodeT[FC("OO", 1, 0)])),
                              FBX_SCENE_ORACLE["zeroscale.fbx"]) === nothing
    @test fbx_oracle_mismatch(fbx_binary(fbx_file(FNodeT[FModel(1, "A", "Null", FV("Lcl Scaling", 0, 0, 0)), FModel(2, "B", "Null", FV("Lcl Translation", 1, 2, 3))],
                                                  FNodeT[FC("OO", 1, 0), FC("OO", 2, 1)])),
                              FBX_SCENE_ORACLE["inf_scale_parent.fbx"]) === nothing
    # A KString UpAxis "2" is not the number 2 (=== in 1035).
    @test fbx_oracle_mismatch(fbx_binary(fbx_file(FNodeT[FModel(1, "A", "Null")], FNodeT[FC("OO", 1, 0)];
                                                  globals=FNodeT[FP("UpAxis", "KString", "", "", "2")])),
                              FBX_SCENE_ORACLE["upaxis_string.fbx"]) === nothing

    # Readable spot checks of the camlight values three.js printed.
    asset = Diff3D.parse_fbx(fbx_binary(cl))
    @test asset isa Diff3D.FBXAsset && isempty(asset.animations)
    root = asset.scene
    @test asset.user_data[root]["unitScaleFactor"] == 2.54
    @test root.rotation.x ≈ -π / 2                                    # UpAxis 2
    cam = get_children(root)[1]
    @test cam isa PerspectiveCamera && cam.near == 0.01 && cam.far == 4.0 && cam.aspect ≈ 1920 / 1080
    @test rad2deg(cam.fov) ≈ 31.41727565803149                         # setFocalLength(35), 1222
    sun = get_children(root)[3]
    @test sun isa DirectionalLight && sun.intensity ≈ 0.8               # Intensity / 100, 1288
    @test [sun.target.x, sun.target.y, sun.target.z] ≈ [4.0, -2.0, 0.0] atol = 1e-12   # look-at target under the Z-up root
    amb = get_children(root)[end]
    @test amb isa AmbientLight && amb.intensity == 1.0
    @test (amb.color.r, amb.color.g, amb.color.b) == (0.033104766565152086, 0.13286832154414627, 0.31854677811435356)   # SRGBToLinear

    # Sheared local matrices: three.js keeps the non-unit quaternion that
    # Matrix4.decompose returns for them (|q| = 0.9826 on node "Node 5.x",
    # applyMatrix4 in parseScene 949) and composes a matrix that is not a
    # rotation times a scale; Diff3D keeps a rotation. The translations agree.
    sheared = fbx_scene_flat(fbx_binary(fbx_transform_scene(3; uniform=false)))
    for (k, v) in FBX_SCENE_ORACLE["transform_shear.fbx"]
        if endswith(k, ".matrix")
            @test fbx_close(sheared[k][13:15], v[13:15])
            m = reshape(sheared[k], 4, 4)[1:3, 1:3]
            r = m ./ sqrt.(sum(abs2, m; dims=1))
            @test r' * r ≈ [1 0 0; 0 1 0; 0 0 1] atol = 1e-12
        end
    end

    # load_fbx and FBXLoader read a file and resolve paths against its directory.
    path = tempname() * ".fbx"
    write(path, fbx_binary(fbx_single_group_scene(1)))
    try
        for f in (Diff3D.load_fbx, Diff3D.FBXLoader)
            a = f(path)
            @test a isa Diff3D.FBXAsset && a.scene.name == "Only" && get_children(a.scene)[1].name == "Kid"
        end
    finally
        rm(path; force=true)
    end
end

@testset "FBX scene graph rejects what three.js cannot build" begin
    one(objects, conns; kw...) = fbx_binary(fbx_file(objects, conns; kw...))
    # Diff3D-only: three.js adds both to each other and drops them (parseScene 916-929).
    @test fbx_scene_rejects(one(FNodeT[FModel(1, "A", "Null"), FModel(2, "B", "Null")], FNodeT[FC("OO", 1, 2), FC("OO", 2, 1)]))
    # Diff3D-only: three.js logs "can't be added as a child of itself" and keeps going.
    @test fbx_scene_rejects(one(FNodeT[FModel(1, "A", "Null")], FNodeT[FC("OO", 1, 1)]))
    # three.js: TypeError reading 'parents' of a model without connections (916).
    @test fbx_scene_rejects(one(FNodeT[FModel(1, "A", "Null"), FModel(2, "B", "Null")], FNodeT[FC("OO", 1, 0)]))
    # three.js: TypeError, no Connections records (parseConnections 226-228).
    @test fbx_scene_rejects(one(FNodeT[], FNodeT[]))
    # three.js: TypeError, the look-at target is not a model (1526).
    @test fbx_scene_rejects(one(FNodeT[FModel(1, "C", "Null", FP("LookAtProperty", "object", "", ""))],
                                FNodeT[FC("OO", 1, 0), FC("OP", 77, 1, "LookAtProperty")]))
    # Diff3D-only: three.js builds NaN matrices from these.
    @test fbx_scene_rejects(one(FNodeT[FModel(1, "A", "Null", FV("Lcl Translation", NaN, 0, 0))], FNodeT[FC("OO", 1, 0)]))
    @test fbx_scene_rejects(one(FNodeT[FModel(1, "C", "Camera"), FAttr(2, "A", "Camera", FP("NearPlane", "KString", "", "", "abc"))],
                                FNodeT[FC("OO", 1, 0), FC("OO", 2, 1)]))
    @test fbx_scene_rejects(one(FNodeT[FModel(1, "B", "LimbNode"),
        FNode("Pose", Int64(30), FName("Pose", "BindPose"), "BindPose"; children=[FNode("Type", "BindPose"), FNode("NbPoseNodes", Int32(1)),
            FNode("PoseNode"; children=[FNode("Node", Int64(1)), FA("Matrix", Float64[1, 0, 0])])])], FNodeT[FC("OO", 1, 0)]))
    # three.js: TypeError, a camera with children and no NodeAttribute section (1159).
    @test fbx_scene_rejects(one(FNodeT[FModel(1, "C", "Camera"), FModel(2, "K", "Null")], FNodeT[FC("OO", 1, 0), FC("OO", 2, 1)]))
    # ...but a camera with no children is an Object3D, as in three.js (1169-1171).
    a = Diff3D.parse_fbx(one(FNodeT[FModel(1, "C", "Camera")], FNodeT[FC("OO", 1, 0)]))
    @test get_children(a.scene)[1] isa Object3D
    @test fbx_scene_rejects(UInt8[])
end


# ---- stage 3: GeometryParser ----
# Oracle: scene.mjs ran three.js r186 FBXLoader.parse under Node on the same
# bytes (GeometryParser, FBXLoader.js:1690-2624; createMesh and createCurve,
# 1370-1484); Float32 attributes agree to 1e-6.
@testset "FBX geometry matches three.js's GeometryParser" begin
    # Quads with normals, two UV sets (IndexToDirect and ByVertice), vertex
    # colours (sRGB to linear, 2503-2531), material groups (1848-1889) and the
    # group sanitising of createMesh (1425-1449); the first model's
    # geometric transform (1778-1791) applied to positions and normals
    # (1806-1838), the geometry shared by both models.
    cube = FBX_GEOMETRY_ORACLE["cube.fbx"]
    @test fbx_oracle_mismatch(fbx_binary(fbx_cube_scene()), cube) === nothing
    @test fbx_oracle_mismatch(fbx_ascii(fbx_cube_scene()), cube) === nothing
    @test fbx_oracle_mismatch(fbx_binary(fbx_cube_scene(; geometric=false)), FBX_GEOMETRY_ORACLE["cube_plain.fbx"]) === nothing
    # Earcut on the Newell plane (genFace, 2211-2257): convex and concave
    # polygons, a collinear one (no triangles) and a repeated end point.
    @test fbx_oracle_mismatch(fbx_binary(fbx_ngon_scene()), FBX_GEOMETRY_ORACLE["ngons.fbx"]) === nothing
    # ByPolygonVertex material indices, a negative one read as 0 (2110-2115).
    @test fbx_oracle_mismatch(fbx_binary(fbx_material_runs_scene()), FBX_GEOMETRY_ORACLE["runs.fbx"]) === nothing
    # Blend shapes as relative morph positions (2370-2446).
    @test fbx_oracle_mismatch(fbx_binary(fbx_morph_scene()), FBX_GEOMETRY_ORACLE["morph.fbx"]) === nothing
    # NURBS curves sampled at 12 points per control point (2575-2622).
    @test fbx_oracle_mismatch(fbx_binary(fbx_nurbs_scene()), FBX_GEOMETRY_ORACLE["nurbs.fbx"]) === nothing
    @test fbx_oracle_mismatch(fbx_ascii(fbx_nurbs_scene()), FBX_GEOMETRY_ORACLE["nurbs.fbx"]) === nothing
    # A geometry under a Null model is parsed and unused.
    @test fbx_oracle_mismatch(fbx_binary(fbx_file(FNodeT[FModel(1, "N", "Null"), FGeo(10, "G", FA("Vertices", [NaN]))],
                                                  FNodeT[FC("OO", 1, 0), FC("OO", 10, 1)])),
                              FBX_GEOMETRY_ORACLE["unused_geometry.fbx"]) === nothing

    # Readable spot checks of the values three.js printed.
    a = Diff3D.parse_fbx(fbx_binary(fbx_cube_scene()))
    m = get_children(a.scene)[1]
    @test m isa Mesh && m.geometry.n_vertices == 36 && m.geometry.n_faces == 12
    @test m.geometry.groups == [(1, 4, 0), (5, 4, 1), (9, 2, 1), (11, 2, 0)]   # faces; three.js [0,12,0],[12,12,1],[24,6,1],[30,6,0]
    @test m.material isa MeshPhongMaterial && m.material.vertex_colors        # 1412-1420
    @test m.material.color.r ≈ 0.6038273388475408                           # 0xcccccc in linear
    @test Diff3D.has_attribute(m.geometry, :uv2)                              # three.js uv1
    @test get_children(a.scene)[2].geometry === m.geometry
    f = get_children(Diff3D.parse_fbx(fbx_binary(fbx_morph_scene())).scene)[1]
    @test f.morph_target_names == ["Smile", "Frown"] && f.morph_target_influences == [0.0, 0.0]
end

@testset "FBX geometry rejects what three.js reads as NaN or drops" begin
    rejects(nodes) = fbx_scene_rejects(fbx_binary(nodes))
    L = FLayer
    # Diff3D-only below: three.js reads undefined and builds NaN (or stale
    # getData values, 4451-4456) into the attribute.
    @test rejects(fbx_bad_mesh(; poly=Int32[0, 1, ~8]))                     # vertex beyond Vertices
    @test rejects(fbx_bad_mesh(; poly=Int32[0, 1, ~2, 3, ~4]))              # a 2-corner polygon
    @test rejects(fbx_bad_mesh(L("LayerElementNormal", 0, "ByPolygonVertex", "IndexToDirect", FA("Normals", zeros(72)))))
    @test rejects(fbx_bad_mesh(L("LayerElementNormal", 0, "ByEdge", "Direct", FA("Normals", zeros(72)))))
    @test rejects(fbx_bad_mesh(L("LayerElementNormal", 0, "ByPolygonVertex", "Direct", FA("Normals", zeros(70)))))
    @test rejects(fbx_bad_mesh(L("LayerElementUV", 0, "ByPolygonVertex", "IndexToDirect", FA("UV", zeros(4)), FA("UVIndex", fill(Int32(5), 24)))))
    @test rejects(fbx_bad_mesh(; vertices=[NaN; FBX_CUBE_VERTICES[2:end]]))
    @test rejects(fbx_bad_mesh(; vertices=[1e39; FBX_CUBE_VERTICES[2:end]]))   # Infinity as a Float32
    # Diff3D-only: three.js drops a polygon the index list never closes.
    @test rejects(fbx_bad_mesh(; poly=Int32[0, 1, ~2, 3, 4]))
    # Diff3D-only: three.js ignores a morph index beyond the geometry.
    @test rejects(fbx_file(FNodeT[FModel(1, "F", "Mesh"), FGeo(10, "G", FA("Vertices", FBX_CUBE_VERTICES), FA("PolygonVertexIndex", FBX_CUBE_POLYGONS)),
            FGeo(52, "S", FA("Indexes", Int32[40]), FA("Vertices", Float64[1, 1, 1]); type="Shape"),
            FNode("Deformer", Int64(50), FName("Deformer", "B"), "BlendShape"),
            FNode("Deformer", Int64(51), FName("SubDeformer", "C"), "BlendShapeChannel"; children=FNodeT[FA("FullWeights", Float64[100])])],
        FNodeT[FC("OO", 1, 0), FC("OO", 10, 1), FC("OO", 50, 10), FC("OO", 51, 50), FC("OO", 52, 51)]))
    # three.js: TypeError (no LayerElementNormal 0, 1918; no geometry, 1412;
    # a Shape geometry, 1412; a first parent that is not a model, 1784).
    @test rejects(fbx_bad_mesh(L("LayerElementNormal", 1, "ByPolygonVertex", "Direct", FA("Normals", zeros(72)))))
    @test rejects(fbx_file(FNodeT[FModel(1, "M", "Mesh")], FNodeT[FC("OO", 1, 0)]))
    @test rejects(fbx_file(FNodeT[FModel(1, "M", "Mesh"), FGeo(10, "S", FA("Vertices", zeros(3)); type="Shape")],
                           FNodeT[FC("OO", 1, 0), FC("OO", 10, 1)]))
    @test rejects(fbx_file(FNodeT[FModel(1, "M", "Mesh"), FGeo(10, "G", FA("Vertices", zeros(3))),
                                  FNode("NodeAttribute", Int64(77), FName("NodeAttribute", "X"), "Null")],
                           FNodeT[FC("OO", 1, 0), FC("OO", 10, 77)]))
    # three.js: TypeError, a knot vector too short for the points.
    @test rejects(fbx_file(FNodeT[FModel(1, "C", "NurbsCurve"), fbx_nurbs_geo(10, 4, "Open", [0, 0, 0, 0, 1, 1, 1], repeat([0, 0, 0, 1], 5))],
                           FNodeT[FC("OO", 1, 0), FC("OO", 10, 1)]))
    # Diff3D-only: three.js logs the NaN Order and returns an empty geometry (2577-2584).
    @test rejects(fbx_file(FNodeT[FModel(1, "C", "NurbsCurve"),
                                  FGeo(10, "Curve", FNode("Order", "x"), FA("KnotVector", zeros(4)), FA("Points", zeros(4)); type="NurbsCurve")],
                           FNodeT[FC("OO", 1, 0), FC("OO", 10, 1)]))
end


# ---- stage 4: materials, textures, images and skins ----
# Oracle: scene4.mjs ran three.js r186 FBXLoader.parse under Node on the same
# bytes (parseImages, parseTextures, parseMaterials, FBXLoader.js:269-765;
# bindSkeleton, 1552-1614). A texture is compared by its file (an embedded
# image is a blob: or data: URL there, "embedded" here), wrapping, repeat,
# offset, colour space and mapping.
@testset "FBX materials, textures and skins match three.js" begin
    dir = mktempdir()
    write(joinpath(dir, "ext.png"), FBX_EXTERNAL_PNG)
    base = dir * "/"
    oracle = FBX_MATERIAL_ORACLE["materials.fbx"]
    @test fbx_oracle_mismatch(fbx_binary(fbx_material_scene()), oracle; base=base) === nothing
    # Diff3D-only: three.js keeps an ASCII "Vector" property as its text
    # (TextParser, FBXLoader.js:3746-3765) and reads texture.repeat and
    # offset as its characters (435-445); Diff3D reads the numbers, so the
    # ASCII file gives the binary file's result.
    @test fbx_oracle_mismatch(fbx_ascii(fbx_material_scene()), oracle; base=base) === nothing
    @test fbx_oracle_mismatch(fbx_binary(fbx_skin_scene()), FBX_MATERIAL_ORACLE["skin.fbx"]) === nothing
    @test fbx_oracle_mismatch(fbx_ascii(fbx_skin_scene()), FBX_MATERIAL_ORACLE["skin.fbx"]) === nothing
    png = FBX_EMBEDDED_PNG
    @test fbx_oracle_mismatch(fbx_binary(fbx_textured([FNode("RelativeFilename", "t.png"), FNode("Content", FRaw(png))])),
                              FBX_MATERIAL_ORACLE["textured_ok.fbx"]) === nothing

    # Readable spot checks of the values three.js printed.
    a = Diff3D.parse_fbx(fbx_binary(fbx_material_scene()); base_path=dir)
    cube, plane = get_children(a.scene)
    phong, lambert, other = [p.material for p in get_children(cube)]
    @test phong isa MeshPhongMaterial && lambert isa MeshLambertMaterial && other isa MeshPhongMaterial
    @test phong.opacity ≈ 0.75 && phong.transparent                         # 1 - TransparencyFactor (618)
    @test other.opacity ≈ 0.8                                               # Opacity when that is 0 (620-622)
    @test phong.shininess == 42.5 && phong.emissive_intensity == 0.75
    @test phong.map.data == Diff3D._decode_png(FBX_EMBEDDED_PNG)            # embedded Content (287-298)
    @test phong.map.colorspace === :srgb && phong.normal_map.colorspace === :linear   # 684; NoColorSpace
    @test phong.map.wrap_s === :clamp && phong.map.repeat == Vec2(2.0, 3.0) && phong.map.offset == Vec2(0.5, 0.25)
    @test other.map === phong.map && other.normal_map === phong.map         # a LayeredTexture's first layer (756-759)
    @test lambert.envmap isa CubeTexture && size(lambert.envmap.faces[1].data, 1) == 4   # equirect, image.height faces
    @test plane.material === lambert && lambert.vertex_colors                # shared, mutated by the cube (1412-1420)

    s = Diff3D.parse_fbx(fbx_binary(fbx_skin_scene()))
    rig, twin = get_children(s.scene)
    hip = get_children(rig)[1]
    body = get_children(rig)[2]
    p1, p2 = get_children(body)
    @test p1 isa SkinnedMesh && p2 isa SkinnedMesh && p1.skeleton === p2.skeleton
    t1 = get_children(twin)[1]
    @test p1.skeleton.bones[1] === hip && t1.skeleton.bones[1] === hip && t1.skeleton !== p1.skeleton
    @test collect(p1.bind_matrix.e) ≈ collect(compute_world_matrix(body).e)  # the model's matrixWorld (1600-1602)

    # Diff3D-only: the loaded scene renders.
    scene = Scene()
    add!(scene, a.scene); add!(scene, s.scene); add!(scene, DirectionalLight(; intensity=1.0))
    cam = PerspectiveCamera(; fov=deg2rad(50), aspect=1.0, near=0.1, far=100.0)
    cam.position = Vec3(0.0, 2.0, 12.0)
    rt = RenderTarget(16, 16)
    render!(rt, scene, cam)
    @test count(>(0), rt.color) > 0
end

@testset "FBX materials, textures and skins reject what three.js cannot draw" begin
    rejects(nodes) = fbx_scene_rejects(fbx_binary(nodes))
    png = FBX_EMBEDDED_PNG
    # three.js: TypeError (no ShadingModel, 547; a Video with no file name,
    # 324; a texture with no connections, 469).
    @test rejects(fbx_bad_material(FMat(200, "M", nothing)))
    @test rejects(fbx_textured([FNode("Content", FRaw(png))]))
    @test rejects(fbx_bad_material(FMat(200, "M", "phong"), FNodeT[FTex(300, "T", "t.png")]))
    # Diff3D-only: three.js sets opacity NaN (622).
    @test rejects(fbx_bad_material(FMat(200, "M", "phong", FP("Opacity", "KString", "", "", "x"))))
    # Diff3D-only: three.js hands the browser a BMP, a missing file, invalid
    # base64 or an image-less placeholder (487-488) and draws a blank map;
    # Diff3D decodes PNG, JPEG and TGA, and needs the image.
    @test rejects(fbx_textured([FNode("RelativeFilename", "t.bmp"), FNode("Content", FRaw(UInt8[0x42, 0x4d, 1, 2, 3]))]; filename="t.bmp"))
    @test rejects(fbx_textured([FNode("RelativeFilename", "missing.png")]))
    @test rejects(fbx_textured([FNode("RelativeFilename", "t.png"), FNode("Content", "@@not base64@@")]))
    @test rejects(fbx_bad_material(FMat(200, "M", "phong"), FNodeT[FTex(300, "T", "t.png")], FNodeT[FC("OP", 300, 200, "DiffuseColor")]))
    # A Lambert material keeps its specular map with an environment map:
    # FBXLoader.js:721-724 sets specularMap (sRGB) and MeshLambertMaterial has
    # one (MeshLambertMaterial.js:248), which scales the environment term
    # (envmap_fragment.glsl.js). Diff3D 2.1.0 rejected this before
    # MeshLambertMaterial gained `specular_map`.
    lambert_env = get_children(Diff3D.parse_fbx(fbx_binary(fbx_bad_material(FMat(200, "M", "lambert"),
                                   FNodeT[FVideo(400, "V", FNode("RelativeFilename", "t.png"), FNode("Content", FRaw(png))),
                                          FTex(300, "T", "t.png"), FTex(301, "E", "t.png")],
                                   FNodeT[FC("OO", 400, 300), FC("OO", 400, 301), FC("OP", 300, 200, "SpecularColor"),
                                          FC("OP", 301, 200, "ReflectionColor")]))).scene)[1].material
    @test lambert_env isa MeshLambertMaterial && lambert_env.envmap isa CubeTexture
    @test lambert_env.specular_map isa Texture && lambert_env.specular_map.colorspace === :srgb
    # Diff3D-only: three.js puts NaN in texture.repeat (435).
    @test rejects(fbx_bad_material(FMat(200, "M", "phong"),
                                   FNodeT[FVideo(400, "V", FNode("RelativeFilename", "t.png"), FNode("Content", FRaw(png))),
                                          FTex(300, "T", "t.png", FP("Scaling", "Vector", "", "A", NaN, 1.0, 1.0))],
                                   FNodeT[FC("OO", 400, 300), FC("OP", 300, 200, "DiffuseColor")]))
    # Diff3D-only: a cluster linked to no bone leaves an undefined bone in
    # the skeleton (1564-1574); a singular TransformLink inverts to zero.
    skin = fbx_skin_scene()
    @test rejects(map(n -> n.name == "Connections" ? FNode("Connections"; children=filter(c -> c.props[2:3] != Any[3, 22], n.children)) : n, skin))
    @test rejects(map(skin) do n
        n.name == "Objects" || return n
        FNode("Objects"; children=map(n.children) do o
            (o.name == "Deformer" && o.props[1] == 22) || return o
            FNodeT(o.name, o.props, map(c -> c.name == "TransformLink" ? FA("TransformLink", zeros(16)) : c, o.children))
        end)
    end)
end


# ---- stage 5: AnimationParser ----
# Oracle: scene.mjs ran three.js r186 FBXLoader.parse under Node on the same
# bytes (AnimationParser, FBXLoader.js:2627-3445); each track is compared by
# its three.js name, value type, Float32 times and values and interpolation.
fbx_oracle_value(oracle, key) = only(v for (k, v) in oracle if k == key)

@testset "FBX animation matches three.js's AnimationParser" begin
    o = FBX_ANIMATION_ORACLE
    # Translation, rotation (an order, pre- and post-rotation, axes keyed at
    # different times and resampled by synchronizeCurve, 3286-3307), scale
    # on one axis, a bone's rotation; an unused curve (2810-2813), a
    # Visibility node (2690) and a stack's second layer (2924-2930) dropped.
    @test fbx_oracle_mismatch(fbx_binary(fbx_anim_scene()), o["anim.fbx"]) === nothing
    @test fbx_oracle_mismatch(fbx_ascii(fbx_anim_scene()), o["anim.fbx"]) === nothing
    # DeformPercent / 100 as morphTargetInfluences (3165-3177), on a mesh and
    # on a two-material mesh.
    @test fbx_oracle_mismatch(fbx_binary(fbx_morph_anim_scene()), o["morph_anim.fbx"]) === nothing

    # Diff3D-only: a rotation span of 180 degrees or more (3396-3432) keeps
    # its end key and does not repeat its start time; three.js's other keys
    # are kept as it computed them.
    for (name, seconds, degrees) in (("big_span.fbx", [0, 1, 2], [0, 270, 300]),
                                     ("big_span2.fbx", [0, 1, 2, 3], [0, 200, -200, -190]))
        js_times = fbx_oracle_value(o[name], "\$.animations[0].tracks[0].times")
        js_values = reshape(fbx_oracle_value(o[name], "\$.animations[0].tracks[0].values"), 4, :)
        track = Diff3D.parse_fbx(fbx_binary(fbx_one_curve("R", "d|X", seconds, degrees; prop="Lcl Rotation"))).animations[1].tracks[1]
        @test track isa QuaternionKeyframeTrack && track.target.name == "M"
        keep = [i for i in eachindex(js_times) if i == 1 || js_times[i] != js_times[i - 1]]
        @test all(t -> t in track.times, js_times[keep])
        for (i, t) in enumerate(track.times)
            q = track.values[i]
            k = findfirst(==(t), js_times[keep])
            if k === nothing                      # an end key three.js dropped
                @test t in Float64.(seconds)
                a = degrees[findfirst(==(t), Float64.(seconds))] * π / 360
                @test abs(abs(q.x) - abs(sin(a))) < 1e-6 && abs(abs(q.w) - abs(cos(a))) < 1e-6 && q.y == 0 && q.z == 0
            else
                @test isapprox([q.x, q.y, q.z, q.w], js_values[:, keep[k]]; atol=1e-9)
            end
        end
    end
    # Diff3D-only: an axis without a key at a merged time is interpolated
    # between its keys; three.js holds its previous key (3236-3275), here
    # X = 0 at 1 s where X runs from 0 at 0 s to 4 at 2 s.
    js = fbx_oracle_value(o["misaligned.fbx"], "\$.animations[0].tracks[0].values")
    @test js == [0, 0, 0, 0, 10, 0, 4, 0, 0]
    t = Diff3D.parse_fbx(fbx_binary(fbx_misaligned_scene())).animations[1].tracks[1]
    @test t.times == [0, 1, 2] && t.values == [Vec3(0.0, 0.0, 0.0), Vec3(2.0, 10.0, 0.0), Vec3(4.0, 0.0, 0.0)]

    # Readable spot checks of the values three.js printed.
    a = Diff3D.parse_fbx(fbx_binary(fbx_anim_scene()))
    @test [c.name for c in a.animations] == ["Take 001", "Second"] && [c.duration for c in a.animations] == [2.0, 1.5]
    mover = a.scene
    @test mover.name == "Mover" && [t.target for t in a.animations[1].tracks[1:3]] == [mover, mover, mover]
    @test a.animations[1].tracks[1].values[1] == Vec3(1.0, 2.0, 3.0)        # Z from the model (3027-3030)
    @test isempty(Diff3D.parse_fbx(fbx_binary(fbx_file(FNodeT[FModel(1, "M", "Null"), FStack(500, "Take"), FLayerA(501, "Base")],
                                                       FNodeT[FC("OO", 1, 0), FC("OO", 501, 500)]))).animations)   # no AnimationCurve (2664)

    # Diff3D-only: the clips play. The two-material mesh's parts both take
    # the weight its Group's track carries.
    m = Diff3D.parse_fbx(fbx_binary(fbx_morph_anim_scene()))
    face, split = get_children(m.scene)
    mixer = AnimationMixer(m.animations[1])
    mixer_update!(mixer, 0.25)
    @test face.morph_target_influences ≈ [0.5]
    @test all(p -> p.morph_target_influences ≈ [0.4375], get_children(split))  # 0.5 * (1 - 0.25 / 2)
    mixer = AnimationMixer(a.animations[1])
    mixer_update!(mixer, 0.25)
    @test [mover.position.x, mover.position.y, mover.position.z] ≈ [1.75, 2.0, 3.0]
end

@testset "FBX animation rejects what three.js cannot play" begin
    rejects(nodes) = fbx_scene_rejects(fbx_binary(nodes))
    bad_curve(kt, kv) = FNode("AnimationCurve", Int64(101), FName("AnimCurve", ""), ""; children=FNodeT[FA("KeyTime", kt), FA("KeyValueFloat", kv)])
    # three.js: "no keyframes in track" (KeyframeTrack constructor).
    @test rejects(fbx_one_curve("T", "d|X", Float64[], Float64[]))
    # three.js: TypeError (a stack without connections, 2922; one whose first
    # child is not a layer, 2955; a curve connected without a property, 2741).
    @test rejects(fbx_file(FNodeT[FModel(1, "M", "Null"), FStack(500, "Take"), FCurve(101, [0], [0])], FNodeT[FC("OO", 1, 0)]))
    @test rejects(fbx_file(FNodeT[FModel(1, "M", "Null"), FStack(500, "Take"), FCurve(101, [0], [0])], FNodeT[FC("OO", 1, 0), FC("OO", 1, 500)]))
    @test rejects(fbx_file(FNodeT[FModel(1, "M", "Null"), FStack(500, "Take"), FLayerA(501, "Base"),
                                  FCurveNode(100, "T", FD("d|X", 0)), FCurve(101, [0, 1], [0, 1])],
                           FNodeT[FC("OO", 1, 0), FC("OO", 501, 500), FC("OO", 100, 501), FC("OP", 100, 1, "Lcl Translation"), FC("OO", 101, 100)]))
    # Diff3D-only: three.js plays a NaN key, ignores the extra value of a
    # curve with more values than times, sorts only a translation's keys, and
    # names a track "morphTargetInfluences[undefined]" for an unnamed
    # channel, which binds nothing.
    @test rejects(fbx_one_curve("T", "d|X", [0, 1], [1, NaN]))
    @test rejects(fbx_one_curve("T", "d|X", [], []; curve=bad_curve(fbx_ticks([0, 1]), Float32[1, 2, 3])))
    @test rejects(fbx_one_curve("T", "d|X", [1, 0.5], [1, 2]))
    @test rejects(map(fbx_morph_anim_scene()) do n
        n.name == "Objects" || return n
        FNode("Objects"; children=map(o -> (o.name == "Deformer" && o.props[1] == 51) ?
            FNode("Deformer", Int64(51), FName("SubDeformer", ""), "BlendShapeChannel"; children=o.children) : o, n.children))
    end)
end


# ---- stage 6: hostile input and running time ----
@testset "FBX loader raises ArgumentError on truncated and mutated files" begin
    dir = mktempdir()
    write(joinpath(dir, "ext.png"), FBX_EXTERNAL_PNG)
    fbx_scene_rejects_in(bytes, base) = (try Diff3D.parse_fbx(bytes; base_path=base); false catch err; err isa ArgumentError end)
    # A binary prefix that cuts a node record raises: three.js's DataView
    # reads past the end throw (BinaryReader, FBXLoader.js:4110-4350). One cut
    # within the 176 bytes after a top-level node ends three.js's node loop
    # early (endOfContent, 3815-3835), and three.js returns the nodes before
    # the cut (2 such prefixes of the cube file, 4 of the material file and 7 of the animation file, under
    # Node); Diff3D-only: the bytes left there are neither the null record
    # that closes the node list nor a footer, which is an error. A cut in
    # the footer, after that null record, loads.
    for scene in (fbx_cube_scene(), fbx_material_scene(), fbx_anim_scene())
        b = fbx_binary(scene)
        @test all(L -> fbx_scene_rejects_in(b[1:L], dir), 0:(length(b) - 190))
        @test all(L -> fbx_unexpected_error(b[1:L], dir) === nothing, (length(b) - 189):(length(b) - 161))
        @test all(L -> !fbx_scene_rejects_in(b[1:L], dir), (length(b) - 160):length(b))
    end
    # An ASCII prefix may be a complete smaller file; any other raises.
    a = fbx_ascii(fbx_material_scene())
    @test all(L -> fbx_unexpected_error(a[1:L], dir) === nothing, 0:length(a))
    # A fixed-seed mutation loop over binary and ASCII files with every
    # section the loader reads: each mutant loads or raises ArgumentError.
    corpus = fbx_fuzz_corpus()
    @test all(b -> fbx_unexpected_error(b, dir) === nothing, corpus)
    r = FBXFuzzRng(20261129)
    failures = Any[]
    for round in 1:20000
        b = corpus[fbx_rand!(r, length(corpus))]
        for _ in 1:fbx_rand!(r, 3)
            b = fbx_mutate(b, r)
            isempty(b) && break
        end
        e = fbx_unexpected_error(b, dir)
        e === nothing || push!(failures, (round, e))
    end
    @test isempty(failures)
    # Diff3D-only: three.js resamples a rotation span in span / 180 steps, a
    # loop that never ends for 1e30 degrees (3400-3432); Diff3D bounds it.
    t = Diff3D.parse_fbx(fbx_binary(fbx_one_curve("R", "d|X", [0, 1], [0, 1e30]; prop="Lcl Rotation"))).animations[1].tracks[1]
    @test length(t.times) == 361
end

@testset "FBX loader time and memory grow linearly with the file" begin
    flat(n) = fbx_file(FNodeT[FModel(k, "N$k", "Null", FV("Lcl Translation", k, 0, 0)) for k in 1:n], FNodeT[FC("OO", k, 0) for k in 1:n])
    function bones(n)
        objs = FNodeT[FModel(1, "Body", "Mesh"),
                      FGeo(10, "G", FA("Vertices", repeat(Float64[0, 0, 0, 1, 0, 0, 0, 1, 0], n)),
                           FA("PolygonVertexIndex", Int32[x for k in 0:(n - 1) for x in (3k, 3k + 1, ~(3k + 2))])),
                      FNode("Deformer", Int64(20), FName("Deformer", "Skin"), "Skin"; children=FNodeT[FNode("Version", Int32(101))])]
        conns = FNodeT[FC("OO", 1, 0), FC("OO", 10, 1), FC("OO", 20, 10)]
        for k in 1:n
            push!(objs, FModel(1000 + k, "B$k", "LimbNode"))
            push!(objs, FNode("Deformer", Int64(100000 + k), FName("SubDeformer", "C$k"), "Cluster";
                              children=FNodeT[FA("Indexes", Int32[3(k - 1), 3(k - 1) + 1, 3(k - 1) + 2]), FA("Weights", Float64[1, 1, 1]),
                                              FA("TransformLink", fbx_link(0, k, 0, 0))]))
            push!(conns, FC("OO", 1000 + k, k == 1 ? 0 : 999 + k), FC("OO", 100000 + k, 20), FC("OO", 1000 + k, 100000 + k))
        end
        fbx_file(objs, conns)
    end
    function keys(n)
        fbx_file(FNodeT[FModel(1, "M", "Null"), FStack(500, "Take"), FLayerA(501, "Base"),
                        FCurveNode(100, "R", FD("d|X", 0), FD("d|Y", 0)),
                        FCurve(101, collect(0:(n - 1)) ./ 30, [10 * sin(k) for k in 0:(n - 1)]),
                        FCurve(102, (collect(0:(n - 1)) .+ 0.5) ./ 30, [10 * cos(k) for k in 0:(n - 1)])],
                 FNodeT[FC("OO", 1, 0), FC("OO", 501, 500), FC("OO", 100, 501), FC("OP", 100, 1, "Lcl Rotation"),
                        FC("OP", 101, 100, "d|X"), FC("OP", 102, 100, "d|Y")])
    end
    # Four times the content: a grid of 2n x 2n quads, or 4n models, bones or
    # keys. Allocation is deterministic (linear is 4, quadratic 16).
    for (small, large) in ((fbx_large_scene(40), fbx_large_scene(80)), (flat(500), flat(2000)),
                           (bones(150), bones(600)), (keys(1000), keys(4000)))
        b1, b4 = fbx_binary(small), fbx_binary(large)
        Diff3D.parse_fbx(b1); Diff3D.parse_fbx(b4)
        m1, m4 = (@allocated Diff3D.parse_fbx(b1)), (@allocated Diff3D.parse_fbx(b4))
        @test m4 / m1 < 6
    end
    # Sixteen times the content for the time check, so that linear (16) and
    # quadratic (256) growth stay apart on a loaded machine: a ratio of 10 at
    # four times the content was within timing noise of the linear 4.
    for (small, large) in ((fbx_large_scene(30), fbx_large_scene(120)), (flat(250), flat(4000)),
                           (bones(75), bones(1200)), (keys(500), keys(8000)))
        b1, b16 = fbx_binary(small), fbx_binary(large)
        Diff3D.parse_fbx(b1); Diff3D.parse_fbx(b16)
        t1 = minimum(@elapsed(Diff3D.parse_fbx(b1)) for _ in 1:7)
        t16 = minimum(@elapsed(Diff3D.parse_fbx(b16)) for _ in 1:5)
        @test t16 / t1 < 80
    end
end

# ---- review fixes ----
# Oracle: three.js r186 FBXLoader.parse under Node 26 on the bytes these
# fixtures produce (scene graph, materials and tracks compared to 1e-12).
# The single top-level model A is the returned scene (parseScene 1029-1033); B is its child.
fbx_review_locals(a) = [Diff3D.compute_local_matrix(o).e for o in (a.scene, only(get_children(a.scene)))]
fbx_review_quats(a) = [(q.x, q.y, q.z, q.w) for q in only(a.animations).tracks[1].values]
function fbx_review_rotation_scene(order)
    p = order isa Integer ? FE("RotationOrder", order) : FP("RotationOrder", "enum", "", "", order)
    fbx_file(FNodeT[FModel(1, "A", "Null", FV("Lcl Rotation", 10, 20, 30), p, FV("Lcl Translation", 1, 2, 3)),
                    FModel(2, "B", "Null", FV("Lcl Rotation", -40, 15, 70), p),
                    FStack(500, "Take"), FLayerA(501, "Base"),
                    FCurveNode(110, "R", FD("d|X", 0), FD("d|Y", 0), FD("d|Z", 0)),
                    FCurve(111, [0, 0.5, 1], [10, 40, 100]), FCurve(112, [0, 0.5, 1], [20, -60, 5]),
                    FCurve(113, [0, 0.5, 1], [30, 35, 0])],
             FNodeT[FC("OO", 1, 0), FC("OO", 2, 1), FC("OO", 501, 500), FC("OO", 110, 501), FC("OP", 110, 1, "Lcl Rotation"),
                    FC("OP", 111, 110, "d|X"), FC("OP", 112, 110, "d|Y"), FC("OP", 113, 110, "d|Z")])
end
# An uncompressed 8-bit RGB TIFF (TIFF 6.0 baseline), rows top first.
function fbx_review_tiff(px::Array{UInt8,3}; le::Bool=true)
    h, w, _ = size(px)
    u16(v) = le ? UInt8[v & 0xff, v >> 8] : UInt8[v >> 8, v & 0xff]
    u32(v) = le ? UInt8[(v >> (8k)) & 0xff for k in 0:3] : UInt8[(v >> (8k)) & 0xff for k in 3:-1:0]
    data = UInt8[px[y, x, c] for y in 1:h for x in 1:w for c in 1:3]
    ifd = 8 + length(data) + isodd(length(data))
    bps_at = ifd + 2 + 9 * 12 + 4
    out = vcat(le ? b"II" : b"MM", u16(42), u32(ifd), data, zeros(UInt8, isodd(length(data))))
    entry(tag, typ, n, v) = vcat(u16(tag), u16(typ), u32(n), typ == 3 && n == 1 ? vcat(u16(v), u16(0)) : u32(v))
    append!(out, u16(9))
    for e in (entry(256, 3, 1, w), entry(257, 3, 1, h), entry(258, 3, 3, bps_at), entry(259, 3, 1, 1), entry(262, 3, 1, 2),
              entry(273, 4, 1, 8), entry(277, 3, 1, 3), entry(278, 3, 1, h), entry(279, 4, 1, length(data)))
        append!(out, e)
    end
    append!(out, u32(0), u16(8), u16(8), u16(8))
    return out
end

@testset "FBX RotationOrder outside 0-6 reads as three.js's undefined order" begin
    # RotationOrder outside 0-6 is getEulerOrder's undefined (4585-4608):
    # the model takes ZYX (eulerOrder || defaultEulerOrder, 4501) and the
    # rotation track Euler's default XYZ (euler.set(..., undefined), 3135);
    # three.js gave exactly these for 9, -1 and 1.5.
    parse(o) = Diff3D.parse_fbx(fbx_binary(fbx_review_rotation_scene(o)))
    zyx, xyz, spheric = parse(0), parse(5), parse(6)
    @test fbx_review_locals(zyx) != fbx_review_locals(xyz) && fbx_review_quats(zyx) != fbx_review_quats(xyz)
    @test fbx_review_locals(spheric) == fbx_review_locals(zyx) && fbx_review_quats(spheric) == fbx_review_quats(zyx)
    for o in (9, -1, 1.5)
        a = parse(o)
        @test fbx_review_locals(a) == fbx_review_locals(zyx)
        @test fbx_review_quats(a) == fbx_review_quats(xyz)
    end
end

@testset "FBX binary files may end without the null record or the footer" begin
    # A binary file whose node list ends without its null record, with or
    # without the footer after it, loads as three.js loads it; three stray
    # bytes there are a cut record (Diff3D-only: an error; three.js skips them).
    scene = fbx_file(FNodeT[FModel(1, "A", "Null", FV("Lcl Translation", 1, 2, 3)), FModel(2, "B", "Null", FV("Lcl Rotation", 0, 45, 0))],
                     FNodeT[FC("OO", 1, 0), FC("OO", 2, 1)];
                     extra=FNodeT[FNode("Takes"; children=FNodeT[FNode("Current", "x"^300)])])
    for v in (7400, 7500)
        full = fbx_binary(scene; version=v)
        nodes = Vector{UInt8}(codeunits("Kaydara FBX Binary  \0\x1a\0")); append!(nodes, le(UInt32(v)))
        foreach(n -> write_node!(nodes, n, v >= 7500), scene)
        L, head = length(nodes), v >= 7500 ? 25 : 13
        @test full[1:L] == nodes && all(iszero, full[(L + 1):(L + head)])
        want = fbx_review_locals(Diff3D.parse_fbx(full))
        @test fbx_review_locals(Diff3D.parse_fbx(nodes)) == want
        @test fbx_review_locals(Diff3D.parse_fbx(vcat(nodes, full[(L + head + 1):end]))) == want
        @test fbx_scene_rejects(vcat(nodes, UInt8[1, 2, 3]))
    end
end

@testset "FBX TIFF images decode" begin
    # TIFF images decode through TIFFLoader's decoder (load_tiff), in either
    # byte order: 8-bit samples v read as v / 255, alpha 1.
    px = UInt8[(37x + 53y + 91c) % 256 for y in 1:3, x in 1:5, c in 1:3]
    for le_ in (true, false)
        tif = fbx_review_tiff(px; le=le_)
        @test Diff3D._decode_tiff(tif) == cat(px ./ 255, ones(3, 5); dims=3)
        a = Diff3D.parse_fbx(fbx_binary(fbx_textured([FNode("RelativeFilename", "t.tif"), FNode("Content", FRaw(tif))]; filename="t.tif")))
        m = get_children(a.scene)[1].material
        @test m.map.data == cat(px ./ 255, ones(3, 5); dims=3)
        @test a.texture_names[m.map] == "T"
    end
end

@testset "FBX material, texture and geometry names match three.js" begin
    # material.name, texture.name and geo.name as three.js sets them (563,
    # 417, 1801), in binary and ASCII.
    dir = mktempdir()
    write(joinpath(dir, "ext.png"), FBX_EXTERNAL_PNG)
    for bytes in (fbx_binary(fbx_material_scene()), fbx_ascii(fbx_material_scene()))
        a = Diff3D.parse_fbx(bytes; base_path=dir)
        cube, plane = get_children(a.scene)
        parts = get_children(cube)
        @test [a.material_names[p] for p in parts] == ["Phong", "Lambert", "Other", "Phong"]
        @test a.material_names[plane] == "Lambert"
        @test all(p -> a.geometry_names[p.geometry] == "CubeGeo", parts) && a.geometry_names[plane.geometry] == "Plane"
        phong, lambert, other = (p.material for p in parts[1:3])
        @test [a.texture_names[phong.map], a.texture_names[phong.bump_map], a.texture_names[phong.emissive_map],
               a.texture_names[lambert.envmap], a.texture_names[other.map]] == ["Diffuse", "Height", "Spec", "Env", "Diffuse"]
    end
    # The default materials (Loader.DEFAULT_MATERIAL_NAME, 1405 and 1478) and a NURBS curve's geometry.
    a = Diff3D.parse_fbx(fbx_binary(fbx_file(FNodeT[FModel(1, "M", "Mesh"),
        FGeo(10, "G", FA("Vertices", Float64[0, 0, 0, 1, 0, 0, 0, 1, 0]), FA("PolygonVertexIndex", Int32[0, 1, ~2]))],
        FNodeT[FC("OO", 1, 0), FC("OO", 10, 1)])))
    @test a.material_names[get_children(a.scene)[1]] == "__DEFAULT" && a.geometry_names[get_children(a.scene)[1].geometry] == "G"
    a = Diff3D.parse_fbx(fbx_binary(fbx_nurbs_scene()))
    lines = [o for o in get_children(a.scene) if o isa LineObject]
    @test !isempty(lines) && all(l -> a.material_names[l] == "__DEFAULT" && a.geometry_names[l.geometry] == "", lines)
end

@testset "FBX Lambert specular maps, opacity outside [0, 1] and AllSame material layers" begin
    # A Lambert specular map is kept as three.js keeps it (FBXLoader.js:721,
    # MeshLambertMaterial.js:248); without an environment map it has no
    # effect, as the Lambert shader reads specularMap only in envmap_fragment.
    png = FBX_EMBEDDED_PNG
    m = get_children(Diff3D.parse_fbx(fbx_binary(fbx_textured([FNode("RelativeFilename", "t.png"), FNode("Content", FRaw(png))],
                                                               "SpecularColor"; shading="lambert"))).scene)[1].material
    @test m isa MeshLambertMaterial && m.map === nothing && m.specular_map isa Texture

    # Opacity outside [0, 1] draws as its nearest bound: 1.5 is opaque
    # (transparent false; opaque_fragment writes alpha 1) and -0.5 is
    # transparent with alpha clamped to 0. Above 1 with an alpha map the
    # alpha is their product, which Diff3D cannot draw.
    op(x) = get_children(Diff3D.parse_fbx(fbx_binary(fbx_bad_material(FMat(200, "M", "phong", FD("Opacity", x))))).scene)[1].material
    @test op(1.5).opacity == 1 && !op(1.5).transparent
    @test op(-0.5).opacity == 0 && op(-0.5).transparent
    @test fbx_scene_rejects(fbx_binary(fbx_bad_material(FMat(200, "M", "phong", FD("Opacity", 1.5)),
        FNodeT[FVideo(400, "V", FNode("RelativeFilename", "t.png"), FNode("Content", FRaw(png))), FTex(300, "T", "t.png")],
        FNodeT[FC("OO", 400, 300), FC("OP", 300, 200, "TransparentColor")])))

    # Several materials and an AllSame material layer: no draw groups, so
    # three.js draws nothing; Diff3D draws the layer's material, as FBX
    # defines it, or the first one for an index out of range.
    allsame(idx) = fbx_file(FNodeT[FModel(1, "M", "Mesh"),
        FGeo(10, "G", FA("Vertices", Float64[0, 0, 0, 1, 0, 0, 1, 1, 0, 0, 1, 0]), FA("PolygonVertexIndex", Int32[0, 1, 2, ~3]),
             FLayer("LayerElementMaterial", 0, "AllSame", "IndexToDirect", FA("Materials", Int32[idx]))),
        FMat(200, "First", "phong"), FMat(201, "Second", "lambert")],
        FNodeT[FC("OO", 1, 0), FC("OO", 10, 1), FC("OO", 200, 1), FC("OO", 201, 1)])
    for (idx, kind, name) in ((1, MeshLambertMaterial, "Second"), (0, MeshPhongMaterial, "First"), (7, MeshPhongMaterial, "First"))
        a = Diff3D.parse_fbx(fbx_binary(allsame(idx)))
        mesh = get_children(a.scene)[1]
        @test mesh isa Mesh && mesh.material isa kind && a.material_names[mesh] == name
    end
end
