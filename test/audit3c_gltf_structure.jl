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
