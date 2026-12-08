using Test, Diff3D, SHA

# glTF `structure=:threejs` (GLTFLoader r186 object tree).
#
# Oracle: three.js r186 GLTFLoader.parse under Node 26 (a `fetch` serving
# file: URLs, textures replaced by empty Textures, MeshoptDecoder set) on the
# hand-written cases and the three.js examples/models/gltf files listed in
# fixtures/gltf_structure_r186.json. For every object below the returned scene
# Group the fixture keeps its `type`, `name`, local `matrix` (omitted when it
# is the identity), for a mesh, line or points object its glTF
# [node, mesh, primitive] association, for a SkinnedMesh the tree paths of its
# skeleton's bones, and the children (a light's `target` child is left out:
# Diff3D lights aim by a `target` vector). Each animation track is kept as
# the tree path of the object PropertyBinding.findNode resolves its name to
# and its property (P position, R quaternion, S scale, W morphTargetInfluences);
# for the real files as the count and SHA-256 of the lines
# "<clip>|<path>|<property>". Paths are child indices from the scene Group
# joined by "/".
#
# The real files are read from $DIFF3D_THREEJS_MODELS/gltf/<path> (a copy of
# three.js r186 examples/models) and skipped when absent or when their
# SHA-256 differs.

const _GS_FIXTURE = Diff3D._json_parse(read(joinpath(@__DIR__, "fixtures", "gltf_structure_r186.json")))

const _GS_PROPS = Dict(:position => "P", :rotation => "R", :scale => "S",
                       :morph_target_influences => "W")

# three.js `Object3D.type` of a Diff3D object (InstancedMesh keeps Mesh's
# type in r186: InstancedMesh.js sets no type).
_gs_type(o) = o isa LineObject ? "Line" : o isa PointsObject ? "Points" :
              o isa InstancedMesh ? "Mesh" : string(nameof(typeof(o)))

_gs_drawable(o) = o isa Union{Mesh, SkinnedMesh, LineObject, LineSegments, LineLoop,
                              PointsObject, InstancedMesh}

function _gs_paths(root)
    paths = IdDict{Any,String}()
    walk(o, p) = (paths[o] = p;
                  for (i, c) in enumerate(get_children(o))
                      walk(c, isempty(p) ? string(i - 1) : p * "/" * string(i - 1))
                  end)
    walk(root, "")
    return paths
end

const _GS_DOCUMENTS = Dict{String,Any}()

_gs_document(path) = get!(() -> _gs_read_document(path), _GS_DOCUMENTS, path)

function _gs_read_document(path)
    if endswith(path, ".glb")
        gltf, buffers, dir = Diff3D._parse_glb(path)
    else
        gltf = Diff3D._json_parse(read(path))
        Diff3D._gltf_validate_document(gltf)
        dir = dirname(path)
        buffers = Diff3D._gltf_meshopt_buffers(
            gltf, [Diff3D._gltf_read_buffer(b, dir) for b in Diff3D._gltf_document_buffers(gltf)])
    end
    return gltf, buffers, dir
end

# The vertex positions Diff3D gives primitive `prim` of glTF mesh `mesh`: the
# POSITION accessor, or for a primitive that the loader expands (indexed and
# without NORMAL, or not a triangle list) the positions of the default tree's
# primitive object of `node`.
function _gs_primitive_positions(path, node, mesh, prim)
    gltf, buffers, dir = _gs_document(path)
    def = gltf["meshes"][mesh + 1]["primitives"][prim + 1]
    attrs = def["attributes"]
    if get(def, "mode", 4) == 4 && (haskey(attrs, "NORMAL") || !haskey(def, "indices"))
        return Diff3D._gltf_accessor(gltf, buffers, Int(attrs["POSITION"]))[1]
    end
    _, nodes = Diff3D._gltf_build_scene(gltf, buffers; return_nodes=true, dir=dir,
                                        missing=Diff3D._missing_textures_context(:skip, nothing))
    node_set = Base.IdSet{Any}(values(nodes))
    return [c for c in get_children(nodes[node]) if !(c in node_set)][prim + 1].geometry.positions
end

_gs_load(path; kw...) = endswith(path, ".glb") ?
    load_glb_asset(path; missing_textures=:skip, kw...) :
    load_gltf_asset(path; missing_textures=:skip, kw...)

# Compare the Diff3D object `o` with the oracle node `want`; append differences.
function _gs_compare!(errs, o, want, where, paths, file)
    _gs_type(o) == want["t"] || push!(errs, "$where: type $(_gs_type(o)) != $(want["t"])")
    o.name == want["n"] || push!(errs, "$where: name $(repr(o.name)) != $(repr(want["n"]))")
    m = compute_local_matrix(o).e
    w = haskey(want, "m") ? Float64.(want["m"]) : Float64[1, 0, 0, 0, 0, 1, 0, 0, 0, 0, 1, 0, 0, 0, 0, 1]
    # Float32 node data composed in Float64 (Diff3D) and in JS doubles.
    maximum(abs.(collect(m) .- w)) <= 1e-6 * max(1.0, maximum(abs, w)) ||
        push!(errs, "$where: local matrix $(collect(m)) != $w")
    if haskey(want, "p")
        node, mesh, prim = Int.(want["p"])
        o.geometry.positions == _gs_primitive_positions(file, node, mesh, prim) ||
            push!(errs, "$where: not primitive $prim of mesh $mesh")
    end
    if haskey(want, "b")
        got = [get(paths, b, nothing) for b in o.skeleton.bones]
        got == want["b"] || push!(errs, "$where: bones $got != $(want["b"])")
    end
    kids = get_children(o)
    wkids = get(want, "c", [])
    length(kids) == length(wkids) ||
        (push!(errs, "$where: $(length(kids)) children != $(length(wkids))"); return errs)
    for (i, (c, wc)) in enumerate(zip(kids, wkids))
        _gs_compare!(errs, c, wc, (isempty(where) ? "" : where * "/") * string(i - 1), paths, file)
    end
    return errs
end

_gs_track_lines(asset, paths) =
    ["$(clip.name)|$(get(paths, t.target, "-"))|$(_GS_PROPS[t.property])"
     for clip in asset.animations for t in clip.tracks]

# Drawable objects of a tree in depth-first order with their world matrices,
# morph influences and (skinned) bone world matrices.
function _gs_pose(scene)
    out = Any[]
    walk(o) = begin
        if _gs_drawable(o)
            push!(out, (compute_world_matrix(o),
                        hasproperty(o, :morph_target_influences) ? copy(o.morph_target_influences) : nothing,
                        o isa SkinnedMesh ? [compute_world_matrix(b) for b in o.skeleton.bones] : nothing))
        end
        foreach(walk, get_children(o))
    end
    walk(scene)
    return out
end

function _gs_pose_error(a, b)
    length(a) == length(b) || return Inf
    err = 0.0
    for (x, y) in zip(a, b)
        err = max(err, maximum(abs.(collect(x[1].e) .- collect(y[1].e))))
        (x[2] === nothing) == (y[2] === nothing) || return Inf
        x[2] === nothing || (err = max(err, maximum(abs.(x[2] .- y[2]); init=0.0)))
        if x[3] !== nothing
            for (p, q) in zip(x[3], y[3])
                err = max(err, maximum(abs.(collect(p.e) .- collect(q.e))))
            end
        end
    end
    return err
end

# Play every clip of both trees through AnimationActionMixer and return the
# largest difference of the drawn objects' poses over a few steps.
function _gs_playback_error(default_asset, three_asset)
    worst = 0.0
    for (ca, cb) in zip(default_asset.animations, three_asset.animations)
        ma = Diff3D.AnimationActionMixer(); mb = Diff3D.AnimationActionMixer()
        Diff3D.action_play!(Diff3D.mixer_clip_action(ma, ca))
        Diff3D.action_play!(Diff3D.mixer_clip_action(mb, cb))
        for dt in (0.0, 0.137, 0.25, 0.5)
            mixer_update!(ma, dt); mixer_update!(mb, dt)
            worst = max(worst, _gs_pose_error(_gs_pose(default_asset.scene), _gs_pose(three_asset.scene)))
        end
    end
    return worst
end

@testset "glTF structure=:threejs: hand-written cases against GLTFLoader r186" begin
    dir = mktempdir()
    for (name, case) in sort(collect(_GS_FIXTURE["cases"]); by=first)
        path = joinpath(dir, name * ".gltf")
        write(path, case["gltf"])
        asset = load_gltf_asset(path; structure=:threejs)
        want = case["oracle"]
        # GLTFLoader.js:4493-4505: the glTF scene is a Group inside the result.
        @test length(asset.scene.children) == 1
        root = asset.scene.children[1]
        paths = _gs_paths(root)
        errs = _gs_compare!(String[], root, want["scene"], "", paths, path)
        @test isempty(errs) || (foreach(println, errs); false)
        # load_gltf builds the same tree as load_gltf_asset.
        scene_only = load_gltf(path; structure=:threejs)
        @test isempty(_gs_compare!(String[], scene_only.children[1], want["scene"], "",
                                   _gs_paths(scene_only.children[1]), path))
        @test [c.name for c in asset.animations] == [a["name"] for a in want["animations"]]
        if name == "held_morph"
            # Deliberate difference: _createAnimationTracks (GLTFLoader.js:
            # 4579-4612) looks for morph targets only on the node and, when it
            # is a Group, its children, so a weights channel on a node whose
            # mesh sits in a Group with a camera, or under a Bone, makes no
            # track. Diff3D drives the node's primitives, as its default tree
            # does: tracks for Faces, Faces_1 and Face.
            @test isempty(want["animations"][1]["tracks"])
            @test _gs_track_lines(asset, paths) == ["w|0/0/0|W", "w|0/0/1|W", "w|1/0|W"]
        else
            expected = ["$(a["name"])|$(something(t[1], "-"))|$(t[2])"
                        for a in want["animations"] for t in a["tracks"]]
            if name == "tree"
                # Deliberate difference: createUniqueName can repeat a name
                # (node "A" twice gives "A", "A_1"; node "A_1" is then "A_1"
                # too), and the track "A_1.quaternion" binds by name to the
                # first "A_1" (PropertyBinding.findNode), node 1 at 0/0.
                # Diff3D tracks bind the animated node itself, node 11 at 8.
                @test expected[5] == "move|0/0|R"
                expected[5] = "move|8|R"
            end
            @test _gs_track_lines(asset, paths) == expected
        end
        # The same poses as the default tree under AnimationActionMixer. The
        # default tree cannot hold camera_light's skin joint with a camera (a
        # joint is a Bone there, a camera node the camera itself).
        name == "camera_light" ||
            @test _gs_playback_error(load_gltf_asset(path), asset) <= 1e-12
    end
end

@testset "glTF structure=:threejs: names and node kinds" begin
    # PropertyBinding.sanitizeNodeName (PropertyBinding.js:185-189) and
    # createUniqueName (GLTFLoader.js:3757-3773, counters in a plain object).
    @test Diff3D._gltf_sanitize_node_name("a b\tc\u00a0d\u2028e.f:g/h[i]j") == "a_b_c_d_efghij"
    @test Diff3D._gltf_sanitize_node_name("x\u0085\u180ey") == "x\u0085\u180ey"   # not JS \s
    tree = only(load_gltf(begin
        p = joinpath(mktempdir(), "t.gltf"); write(p, _GS_FIXTURE["cases"]["tree"]["gltf"]); p
    end; structure=:threejs).children)
    names = String[]
    walk(o) = (push!(names, o.name); foreach(walk, get_children(o)))
    walk(tree)
    @test "constructor_NaN" in names && "toString_NaN" in names && "xyzw0_tab_here" in names
    # The default tree is unchanged: a Scene holding the node Groups.
    default = load_gltf(p)
    @test [c.name for c in default.children] ==
          ["A", "node_4", "inst", "node_6", "x.y:z/w[0] tab\there", "node_8", "constructor",
           "toString", "A_1", "a b", "L", "node_15", "Piv"]
    @test all(c -> c isa Group, default.children)
    # A collapsed mesh node keeps the node's pivot container and user data
    # (GLTFLoader.js:4309-4329, assignExtrasToUserData).
    piv = tree.children[end]
    @test piv isa Mesh && piv.name == "Piv" && piv.pivot == Vec3(1.0, 0.0, 0.0)
    @test object_user_data(piv) == Dict{String,Any}("tag" => "x")
    @test only(piv.children).position == Vec3()
    @test compute_world_matrix(piv) == compute_world_matrix(default.children[end])
    # GLTFLoader.js:4131: an unnamed animation is animation_<index>, from 0.
    unnamed = joinpath(mktempdir(), "u.gltf")
    write(unnamed, replace(_GS_FIXTURE["cases"]["tree"]["gltf"], "\"name\":\"move\"," => ""))
    @test [c.name for c in load_gltf_asset(unnamed).animations] == ["animation_0"]
    @test [c.name for c in load_gltf_asset(unnamed; structure=:threejs).animations] == ["animation_0"]
    for f in (load_gltf, load_gltf_asset)
        @test_throws ArgumentError f(p; structure=:three)
        @test_throws ArgumentError f(p; structure="threejs")
    end
    glb = joinpath(mktempdir(), "t.glb")
    save_glb(glb, default)
    for f in (load_glb, load_glb_asset)
        @test_throws ArgumentError f(glb; structure=:gltfloader)
    end
    @test only(load_glb(glb; structure=:threejs).children) isa Group
end

@testset "glTF structure=:threejs: renderers and exporters read the tree" begin
    # The tree holds ordinary objects with the default tree's world matrices,
    # so render! draws the same image, and the exporters accept it.
    dir = mktempdir()
    camera = PerspectiveCamera(fov=0.9, aspect=1.0, near=0.1, far=100.0)
    camera.position = Vec3(4.0, 3.0, 14.0)
    camera.target = Vec3(3.0, 0.5, 0.0)
    function draw(scene)
        lit = clone(scene)
        add!(lit, AmbientLight(intensity=0.4))
        add!(lit, DirectionalLight(intensity=1.5))
        target = RenderTarget(32, 32)
        render!(target, lit, camera)
        return render_to_rgb8(target)
    end
    for name in ("tree", "skin_morph")
        path = joinpath(dir, name * ".gltf")
        write(path, _GS_FIXTURE["cases"][name]["gltf"])
        three = load_gltf(path; structure=:threejs)
        image = draw(three)
        @test image == draw(load_gltf(path))
        @test length(unique(eachslice(image; dims=(1, 2)))) > 1   # something was drawn
        html = joinpath(dir, name * ".html")
        save_webgl_html(html, [WebGLExportCase(name, name, "", three; camera=camera)]; chrome=false)
        @test isfile(html)
        glb = joinpath(dir, name * ".glb")
        save_glb(glb, three)
        @test maximum(abs.(Int.(draw(load_glb(glb))) .- Int.(image))) <= 1
    end
end

@testset "glTF structure=:threejs: three.js example models" begin
    dir = get(ENV, "DIFF3D_THREEJS_MODELS", "")
    for (name, want) in sort(collect(_GS_FIXTURE["real"]); by=first)
        path = joinpath(dir, "gltf", name)
        if isempty(dir) || !isfile(path) || bytes2hex(sha256(read(path))) != want["sha256"]
            @test_skip name
            continue
        end
        oracle = want["oracle"]
        asset = _gs_load(path; structure=:threejs)
        root = only(asset.scene.children)
        paths = _gs_paths(root)
        errs = _gs_compare!(String[], root, oracle["scene"], "", paths, path)
        @test isempty(errs) || (println(name); foreach(println, first(errs, 10)); false)
        @test [c.name for c in asset.animations] == oracle["animations"]
        lines = _gs_track_lines(asset, paths)
        @test length(lines) == oracle["tracks"]["count"]
        @test bytes2hex(sha256(join(lines, "\n"))) == oracle["tracks"]["sha256"]
        @test _gs_playback_error(_gs_load(path), asset) <= 1e-12
    end
end

# ---------------------------------------------------------------------------
# WebGL export of a texture's own mip levels (KTX2Loader r186 texture.mipmaps).
#
# Oracle: three.js r186 WebGLRenderer in headless Chromium (SwiftShader),
# drawing a KTX2 file written by `_gs_ktx2` with KTX2Loader on a 16x16 plane in
# a 128x128 orthographic view (-64..64), i.e. a 64x64 texture minified 4x
# (level 2): the centre pixel is the level-2 colour, (230, 200, 0) for the
# sRGB file and (244, 229, 0) for the linear one, also for the 3-level file;
# on a 4x4 plane (level 4) it is (0, 190, 210) / (0, 224, 234) for the full
# chain and the level-2 colour again for the 3-level file. The exported viewer
# drawing the same files in the same view gave the same pixels; release-2.1's
# export (base level only, generateMipmap) gave (163, 30, 163), the checker's
# average. The tests below check the payload that produces those pixels.

const _GS_MIP_COLORS = ((0, 200, 0), (230, 200, 0), (200, 0, 200), (0, 190, 210),
                        (255, 255, 255), (120, 120, 120))

# An uncompressed RGBA8 KTX2 file (VK_FORMAT_R8G8B8A8_SRGB 43 / _UNORM 37) with
# `levels` levels: level 0 a red/blue checker of 1-texel squares, level k a
# solid _GS_MIP_COLORS[k].
function _gs_ktx2(size::Int, srgb::Bool, levels::Int)
    data = Vector{UInt8}[]
    for level in 0:levels-1
        n = max(1, size >> level)
        bytes = UInt8[]
        for y in 0:n-1, x in 0:n-1
            rgb = level == 0 ? (iseven(x + y) ? (220, 30, 30) : (30, 30, 220)) : _GS_MIP_COLORS[level]
            append!(bytes, UInt8.((rgb..., 255)))
        end
        push!(data, bytes)
    end
    u32(x) = reinterpret(UInt8, [UInt32(x)])
    u16(x) = reinterpret(UInt8, [UInt16(x)])
    u64(x) = reinterpret(UInt8, [UInt64(x)])
    samples = UInt8[]
    for (i, channel) in enumerate((0, 1, 2, 15))
        append!(samples, u16(8 * (i - 1)), UInt8[7, channel, 0, 0, 0, 0], u32(0), u32(255))
    end
    block = vcat(u32(0), u16(2), u16(24 + length(samples)), UInt8[1, 1, srgb ? 2 : 1, 0],
                 zeros(UInt8, 4), UInt8[4, 0, 0, 0, 0, 0, 0, 0], samples)
    dfd = vcat(u32(4 + length(block)), block)
    dfd_offset = 80 + 24 * levels
    start = (dfd_offset + length(dfd) + 3) & ~3
    offsets = Int[]
    body = UInt8[]
    for level in data
        push!(offsets, start + length(body))
        append!(body, level)
        while length(body) % 4 != 0
            push!(body, 0x00)
        end
    end
    out = UInt8[0xAB, 0x4B, 0x54, 0x58, 0x20, 0x32, 0x30, 0xBB, 0x0D, 0x0A, 0x1A, 0x0A]
    for x in (srgb ? 43 : 37, 1, size, size, 0, 0, 1, levels, 0, dfd_offset, length(dfd), 0, 0)
        append!(out, u32(x))
    end
    append!(out, u64(0), u64(0))
    for (offset, level) in zip(offsets, data)
        append!(out, u64(offset), u64(length(level)), u64(length(level)))
    end
    append!(out, dfd)
    append!(out, zeros(UInt8, start - length(out)))
    append!(out, body)
    return out
end

function _gs_ktx2_texture(srgb::Bool, levels::Int)
    path = joinpath(mktempdir(), "mips.ktx2")
    write(path, _gs_ktx2(64, srgb, levels))
    return TextureLoader(path)
end

@testset "WebGL export uploads a texture's own mip levels" begin
    for srgb in (true, false), levels in (7, 3)
        tex = _gs_ktx2_texture(srgb, levels)
        json = Diff3D._json_parse(Diff3D._web_texture_json(tex))
        @test haskey(json, "mipmaps")
        mips = json["mipmaps"]
        @test length(mips) == levels - 1
        for (k, mip) in enumerate(mips)
            n = 64 >> k
            @test (mip["width"], mip["height"]) == (n, n)
            @test mip["data"] == repeat(Int[_GS_MIP_COLORS[k]..., 255], n * n)
        end
        # The level three.js draws for the 4x minified plane.
        @test mips[2]["data"][1:3] == [230, 200, 0]
    end
    # Both viewer upload paths (WebGL RGBA and the sRGB rewrite) send the levels.
    dir = mktempdir()
    for srgb in (true, false)
        scene = Scene()
        add!(scene, Mesh(PlaneGeometry(width=16.0, height=16.0),
                         MeshBasicMaterial(map=_gs_ktx2_texture(srgb, 3))))
        camera = OrthographicCamera(left=-64.0, right=64.0, top=64.0, bottom=-64.0, near=0.1, far=10.0)
        camera.position = Vec3(0.0, 0.0, 5.0)
        html = joinpath(dir, "mips_$srgb.html")
        save_webgl_html(html, [WebGLExportCase("c", "c", "", scene; camera=camera)]; chrome=false)
        text = read(html, String)
        @test occursin("\"mipmaps\":[{\"width\":32,\"height\":32,", text)
        @test occursin(srgb ? "if(t.mipmaps) uploadMipmaps(t,format,srgb?srgbToLinear:null)" :
                              "if(t.mipmaps) uploadMipmaps(t,gl.RGBA,null)", text)
    end
end

@testset "WebGL export keeps textures without their own levels unchanged" begin
    checker = Diff3D.checker_texture(n=8, cell=8)
    plain = Diff3D._web_texture_json(checker)
    @test !occursin("mipmaps", plain)
    generated = Texture(copy(checker.data); min_filter=:linear_mipmap_linear)
    generate_mipmaps!(generated)
    @test !isempty(generated.mipmaps)
    @test !occursin("mipmaps", Diff3D._web_texture_json(generated))
    # Levels a non-mipmap filter never reads, and a WebGL 1 NPOT texture, which
    # has no mipmaps there, are not sent.
    tex = _gs_ktx2_texture(true, 7)
    linear = Texture(tex.data; min_filter=:linear, mipmaps=tex.mipmaps)
    @test !occursin("mipmaps", Diff3D._web_texture_json(linear))
    npot = Texture(rand(48, 64, 4); min_filter=:linear_mipmap_linear,
                   mipmaps=[rand(24, 32, 4), rand(12, 16, 4)])
    @test !occursin("mipmaps", Diff3D._web_texture_json(npot))
    # An authored level the viewer cannot upload raises.
    bad = Texture(tex.data; min_filter=:nearest_mipmap_nearest, mipmaps=[rand(30, 32, 4)])
    @test_throws ArgumentError Diff3D._web_texture_json(bad)
    deep = Texture(rand(4, 4, 4); min_filter=:nearest_mipmap_nearest,
                   mipmaps=[rand(2, 2, 4), rand(1, 1, 4), rand(1, 1, 4)])
    @test_throws ArgumentError Diff3D._web_texture_json(deep)
    # Non-finite level values are written as the base level's are (0), so an
    # HDR file's levels (half-float Inf/NaN) export as its base level does.
    nan = Texture(fill(0.5, 4, 4, 4); min_filter=:nearest_mipmap_nearest,
                  mipmaps=[fill(NaN, 2, 2, 4)])
    json = Diff3D._json_parse(Diff3D._web_texture_json(nan))
    @test json["mipmaps"][1]["data"] == zeros(Int, 16)
end

# ---------------------------------------------------------------------------
# Review additions.

# Oracle: three.js r186 GLTFLoader.parse under Node 26 on these two documents
# (camera and light nodes, a light on a skin joint, shared meshes, cameras and
# lights, generated names colliding with node names; a node listed in two
# scenes with the second scene the default). Each entry is the tree path from
# the scene Group, the object type and its name; a light's target child is
# left out.
const _GS_REVIEW_LIGHTS = raw"""{"scenes": [{"nodes": [0, 1, 2, 3, 4, 5]}], "nodes": [{"extensions": {"KHR_lights_punctual": {"light": 0}}, "rotation": [0.0, 0.5226872289306592, 0.0, 0.8525245220595057]}, {"name": "Sun", "extensions": {"KHR_lights_punctual": {"light": 1}}, "translation": [3, 2, 1]}, {"name": "CamMesh", "mesh": 0, "camera": 1, "translation": [0, 0, 4]}, {"name": "Rig", "mesh": 1, "skin": 0}, {"name": "J", "camera": 0, "extensions": {"KHR_lights_punctual": {"light": 2}}, "rotation": [0.12467473338522769, 0.0, 0.0, 0.992197667229329], "children": [6]}, {"name": "light_0", "camera": 0}, {"name": "light_0", "mesh": 0, "camera": 1, "extensions": {"KHR_lights_punctual": {"light": 0}}}], "meshes": [{"primitives": [{"attributes": {"POSITION": 0}}]}, {"name": "Skin Mesh", "primitives": [{"attributes": {"POSITION": 0, "JOINTS_0": 1, "WEIGHTS_0": 2}}]}], "skins": [{"joints": [4]}], "cameras": [{"type": "perspective", "perspective": {"yfov": 1.0, "znear": 0.5}}, {"name": "Ortho Cam", "type": "orthographic", "orthographic": {"xmag": 1, "ymag": 3, "znear": 0.1, "zfar": 9}}], "extensionsUsed": ["KHR_lights_punctual"], "extensions": {"KHR_lights_punctual": {"lights": [{"type": "spot", "spot": {}}, {"name": "Sun", "type": "directional", "intensity": 2}, {"name": "light_0", "type": "point"}]}}, "animations": [{"channels": [{"sampler": 0, "target": {"node": 4, "path": "translation"}}], "samplers": [{"input": 3, "output": 4}]}], "asset": {"version": "2.0"}, "buffers": [{"byteLength": 140, "uri": "data:application/octet-stream;base64,AAAAAAAAAAAAAAAAAACAPwAAAAAAAAAAAAAAAAAAgD8AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAACAPwAAAAAAAAAAAAAAAAAAgD8AAAAAAAAAAAAAAAAAAIA/AAAAAAAAAAAAAAAAAAAAAAAAgD8AAAAAAAAAAAAAAAAAAAAAAACAPwAAAAA="}], "bufferViews": [{"buffer": 0, "byteOffset": 0, "byteLength": 36}, {"buffer": 0, "byteOffset": 36, "byteLength": 24}, {"buffer": 0, "byteOffset": 60, "byteLength": 48}, {"buffer": 0, "byteOffset": 108, "byteLength": 8}, {"buffer": 0, "byteOffset": 116, "byteLength": 24}], "accessors": [{"bufferView": 0, "componentType": 5126, "count": 3, "type": "VEC3", "min": [0, 0, 0], "max": [1, 1, 0]}, {"bufferView": 1, "componentType": 5123, "count": 3, "type": "VEC4"}, {"bufferView": 2, "componentType": 5126, "count": 3, "type": "VEC4"}, {"bufferView": 3, "componentType": 5126, "count": 2, "type": "SCALAR", "min": [0], "max": [1]}, {"bufferView": 4, "componentType": 5126, "count": 2, "type": "VEC3"}]}"""
const _GS_REVIEW_SHARED = raw"""{"scene": 1, "scenes": [{"name": "First", "nodes": [0, 1]}, {"name": "", "nodes": [1, 2]}], "nodes": [{"name": "OnlyFirst", "mesh": 0}, {"name": "Both", "mesh": 0, "translation": [1, 2, 3]}, {"name": "OnlySecond", "children": [3]}, {"name": "Leaf", "mesh": 0}], "meshes": [{"name": "Tri", "primitives": [{"attributes": {"POSITION": 0}}]}], "asset": {"version": "2.0"}, "buffers": [{"byteLength": 36, "uri": "data:application/octet-stream;base64,AAAAAAAAAAAAAAAAAACAPwAAAAAAAAAAAAAAAAAAgD8AAAAA"}], "bufferViews": [{"buffer": 0, "byteOffset": 0, "byteLength": 36}], "accessors": [{"bufferView": 0, "componentType": 5126, "count": 3, "type": "VEC3", "min": [0, 0, 0], "max": [1, 1, 0]}]}"""

@testset "glTF structure=:threejs: camera, light and shared-node names" begin
    function flat(o, p="", out=Any[])
        push!(out, (p, _gs_type(o), o.name))
        for (i, c) in enumerate(get_children(o))
            flat(c, isempty(p) ? string(i - 1) : p * "/" * string(i - 1), out)
        end
        return out
    end
    dir = mktempdir()
    lights = joinpath(dir, "lights.gltf"); write(lights, _GS_REVIEW_LIGHTS)
    asset = load_gltf_asset(lights; structure=:threejs)
    @test flat(only(asset.scene.children)) == [
        ("", "Group", ""), ("0", "SpotLight", "light_0_instance_0"), ("1", "DirectionalLight", "Sun"),
        ("2", "Group", "CamMesh"), ("2/0", "Mesh", "mesh_0_instance_0"),
        ("2/1", "OrthographicCamera", "Ortho_Cam_instance_0"), ("3", "SkinnedMesh", "Rig"),
        ("4", "Bone", "J"), ("4/0", "PerspectiveCamera", "_instance_0"), ("4/1", "PointLight", "light_0_1"),
        ("4/2", "Group", "light_0_2"), ("4/2/0", "Mesh", "mesh_0_instance_1"),
        ("4/2/1", "OrthographicCamera", "Ortho_Cam_instance_1"), ("4/2/2", "SpotLight", "light_0_instance_1"),
        ("5", "PerspectiveCamera", "light_0_3")]
    @test [c.name for c in asset.animations] == ["animation_0"]
    shared = joinpath(dir, "shared.gltf"); write(shared, _GS_REVIEW_SHARED)
    @test flat(only(load_gltf(shared; structure=:threejs).children)) == [
        ("", "Group", ""), ("0", "Mesh", "Both"), ("1", "Object3D", "OnlySecond"), ("1/0", "Mesh", "Leaf")]
    # GLTFLoader.js:4131 treats an empty name as missing (`animationDef.name ?`).
    named = replace(_GS_REVIEW_LIGHTS, "\"animations\": [{" => "\"animations\": [{\"name\": \"\", ")
    @test named != _GS_REVIEW_LIGHTS
    write(lights, named)
    @test [c.name for c in load_gltf_asset(lights; structure=:threejs).animations] == ["animation_0"]
end

# An 8x8 RGBA8 KTX2 file whose stored rows 0-3 are red (left) / green (right)
# and rows 4-7 blue / white, with an optional KTXorientation value.
function _gs_quadrant_ktx2(orientation)
    u32(x) = reinterpret(UInt8, [UInt32(x)]); u16(x) = reinterpret(UInt8, [UInt16(x)])
    u64(x) = reinterpret(UInt8, [UInt64(x)])
    pixels = UInt8[]
    for y in 0:7, x in 0:7
        append!(pixels, y < 4 ? (x < 4 ? UInt8[255, 0, 0, 255] : UInt8[0, 255, 0, 255]) :
                                (x < 4 ? UInt8[0, 0, 255, 255] : UInt8[255, 255, 255, 255]))
    end
    samples = UInt8[]
    for (i, channel) in enumerate((0, 1, 2, 15))
        append!(samples, u16(8 * (i - 1)), UInt8[7, channel, 0, 0, 0, 0], u32(0), u32(255))
    end
    block = vcat(u32(0), u16(2), u16(24 + length(samples)), UInt8[1, 1, 1, 0], zeros(UInt8, 4),
                 UInt8[4, 0, 0, 0, 0, 0, 0, 0], samples)
    dfd = vcat(u32(4 + length(block)), block)
    kvd = UInt8[]
    if orientation !== nothing
        kv = vcat(Vector{UInt8}("KTXorientation"), 0x00, Vector{UInt8}(orientation), 0x00)
        kvd = vcat(u32(length(kv)), kv)
        while length(kvd) % 4 != 0; push!(kvd, 0x00); end
    end
    dfd_offset = 80 + 24
    data_offset = (dfd_offset + length(dfd) + length(kvd) + 15) & ~15
    out = UInt8[0xAB, 0x4B, 0x54, 0x58, 0x20, 0x32, 0x30, 0xBB, 0x0D, 0x0A, 0x1A, 0x0A]
    for x in (37, 1, 8, 8, 0, 0, 1, 1, 0, dfd_offset, length(dfd),
              isempty(kvd) ? 0 : dfd_offset + length(dfd), length(kvd))
        append!(out, u32(x))
    end
    append!(out, u64(0), u64(0), u64(data_offset), u64(length(pixels)), u64(length(pixels)))
    append!(out, dfd, kvd)
    append!(out, zeros(UInt8, data_offset - length(out)), pixels)
    return out
end

@testset "TextureLoader samples a KTX2 file as KTX2Loader does" begin
    # Oracle: three.js r186 KTX2Loader in headless Chromium (SwiftShader) drew
    # the quadrant file on a 32x32 plane in a 128x128 orthographic view: screen
    # bottom-left red, bottom-right green, top-left blue, top-right white, the
    # same with KTXorientation "ru" (KTX2Loader does not read it; its
    # DataTexture has flipY = false, DataTexture.js:71). The exported viewer
    # drew the release-2.1 texture upside down; with the rows reversed it draws
    # the same four pixels as three.js.
    dir = mktempdir()
    rgb(c) = (round(Int, 255c.r), round(Int, 255c.g), round(Int, 255c.b))
    for orientation in (nothing, "rd", "ru", "ld", "lu")
        path = joinpath(dir, "q_$(something(orientation, "none")).ktx2")
        write(path, _gs_quadrant_ktx2(orientation))
        tex = TextureLoader(path)
        @test rgb(Diff3D.sample_texture(tex, 0.25, 0.25)) == (255, 0, 0)
        @test rgb(Diff3D.sample_texture(tex, 0.75, 0.25)) == (0, 255, 0)
        @test rgb(Diff3D.sample_texture(tex, 0.25, 0.75)) == (0, 0, 255)
        @test rgb(Diff3D.sample_texture(tex, 0.75, 0.75)) == (255, 255, 255)
    end
end

@testset "WebGL export: generated-chain check and packed levels" begin
    data = [mod(7i + 3j + 5c, 11) / 10 for i in 1:8, j in 1:8, c in 1:4]
    generated = Texture(copy(data); min_filter=:linear_mipmap_linear)
    generate_mipmaps!(generated)
    @test Diff3D._web_mipmaps_are_generated(data, generated.mipmaps, 3)
    # A shorter chain, or one level changed, is the texture's own.
    @test !Diff3D._web_mipmaps_are_generated(data, generated.mipmaps[1:2], 3)
    changed = deepcopy(generated.mipmaps); changed[3][1] += 0.25
    @test !Diff3D._web_mipmaps_are_generated(data, changed, 3)
    # The viewer packs the levels of the physical scalar maps it combines.
    html = joinpath(mktempdir(), "p.html")
    scene = Scene()
    add!(scene, Mesh(PlaneGeometry(), MeshPhysicalMaterial(clearcoat=1.0,
                                                           clearcoat_map=_gs_ktx2_texture(false, 3))))
    save_webgl_html(html, [WebGLExportCase("p", "p", "", scene)]; chrome=false)
    text = read(html, String)
    @test occursin("function ownMipChain(t)", text) && !occursin("delete out.mipmaps;\n    for", text)
end
