using Test, Diff3D

# Name-based animation binding, AnimationObjectGroup and Bezier wiring in the loaders,
# against three.js r186 (0.186.0) under node; file:line references are to src/ and
# examples/jsm/ of that tree.

# ---- Name-based binding (PropertyBinding.bind, AnimationMixer) ----------------

# The scene graph of the oracle, built the same way in three.js: duplicate node names
# ("dup" under "arm" comes first in findNode's pre-order walk, PropertyBinding.js:262-296),
# a mesh with a map, a two-material mesh, two morph meshes and a skinned mesh with the
# bones hip -> hand. `tags` maps the oracle's userData tags to the objects.
function _bind_scene()
    tags = Dict{String,Any}()
    tag(o, t) = (tags[t] = o; o)
    root = tag(Group(), "root"); root.name = "root"
    arm = tag(Group(), "arm"); arm.name = "arm"
    deep = tag(Group(), "dupDeep"); deep.name = "dup"
    top = tag(Group(), "dupTop"); top.name = "dup"
    add!(root, arm); add!(arm, deep); add!(root, top)
    cube = tag(Mesh(BoxGeometry(), MeshStandardMaterial(map=Texture(fill(0.5, 2, 2, 3))); name="cube"), "cube")
    add!(root, cube)
    multi = tag(Mesh(BoxGeometry(), Any[MeshBasicMaterial(color=Color3(1.0, 0.0, 0.0)),
                                        MeshBasicMaterial(color=Color3(0.0, 1.0, 0.0))]; name="multi"),
                "multi")
    add!(root, multi)
    tri() = BufferGeometry([0.0, 0.0, 0.0, 1.0, 0.0, 0.0, 0.0, 1.0, 0.0], Float64[], Float64[], Int[], 3, 0)
    for name in ("face", "face2")
        add!(root, tag(Mesh(tri(), MeshBasicMaterial(); name=name, morph_target_influences=[0.0, 0.0],
                            morph_target_names=["smile", "frown"]), name))
    end
    hip = tag(Bone(name="hip"), "hip"); hand = tag(Bone(name="hand"), "hand")
    add!(hip, hand); hand.position = Vec3(0.0, 1.0, 0.0)
    skin = tag(SkinnedMesh(tri(), MeshBasicMaterial(), Skeleton([hip, hand]),
                           [(1, 2, 1, 1), (2, 1, 1, 1), (1, 1, 1, 1)],
                           [(0.5, 0.5, 0.0, 0.0), (1.0, 0.0, 0.0, 0.0), (1.0, 0.0, 0.0, 0.0)]; name="skin"),
               "skin")
    add!(skin, hip)
    add!(root, skin)
    return root, skin, tags
end

# The oracle's label of a bound track's target: the object, its material (a property
# of the material), one entry of a material array, or the map.
function _bind_target_tag(tr, tags)
    t = tr.target
    t isa Diff3D.MaterialSlot && return "mat:multi" * string(t.index - 1)
    name = findfirst(o -> o === t, tags)
    tr.property === :map_offset && return "tex:" * name * "Map"
    hasproperty(t, tr.property) || tr.property in (:quaternion, :morph_target_influences) ||
        return "mat:" * name * "Mat"
    return "obj:" * name
end

# The largest difference between the scene and an oracle pose (objects' transforms,
# visibility and morph influences, materials' opacity and colour, the map's offset), or
# Inf when a visibility differs. three.js samples into Float32Array result buffers
# (Interpolant.js:16, KeyframeTrack.ValueBufferType), so poses agree to about 1e-8.
function _bind_pose_error(tags, pose)
    err = 0.0
    d(a, b) = maximum(abs.(Float64.(collect(a)) .- Float64.(collect(b))); init=0.0)
    for (tg, o) in tags
        p = pose["objs"][tg]
        err = max(err, d((o.position.x, o.position.y, o.position.z), p["position"]))
        q = Diff3D._target_rotation_quaternion(o)
        qa = [q.x, q.y, q.z, q.w]
        sum(qa .* Float64.(p["quaternion"])) < 0 && (qa = -qa)
        err = max(err, d(qa, p["quaternion"]), d((o.scale.x, o.scale.y, o.scale.z), p["scale"]))
        o.visible == p["visible"] || return Inf
        p["morph"] === nothing || (err = max(err, d(o.morph_target_influences, p["morph"])))
        hasproperty(o, :material) || continue
        mats = o.material isa AbstractVector ? o.material : [o.material]
        names = o.material isa AbstractVector ? [tg * string(i - 1) for i in eachindex(mats)] : [tg * "Mat"]
        for (m, nm) in zip(mats, names)
            pm = pose["mats"][nm]
            err = max(err, d((m.opacity,), (pm["opacity"],)), d((m.color.r, m.color.g, m.color.b), pm["color"]))
            m.map === nothing ||
                (err = max(err, d((m.map.offset.x, m.map.offset.y), pose["texs"][tg * "Map"]["offset"])))
        end
    end
    return err
end

# Oracle: bind_oracle.mjs under node (three.js r186): for each track of the clip, whether
# PropertyBinding.bind leaves it available and the tag of its targetObject, the
# clip as AnimationClip.toJSON wrote it (Float32 values), and the poses after the 1st,
# 3rd and 6th mixer.update(dt) of an AnimationMixer playing the clip on the root.
const _BIND_THREE_JSON = string(
    raw"{\"cases\":{\"scene\":{\"resolution\":[{\"name\":\"dup.position\",\"available\":true,\"target\":\"obj:dupDeep\"}",
    raw",{\"name\":\"cube.material.opacity\",\"available\":true,\"target\":\"mat:cubeMat\"},{\"name\":\"cube.material",
    raw".color\",\"available\":true,\"target\":\"mat:cubeMat\"},{\"name\":\"cube.map.offset\",\"available\":true,\"tar",
    raw"get\":\"tex:cubeMap\"},{\"name\":\"multi.material[1].opacity\",\"available\":true,\"target\":\"mat:multi1\"},",
    raw"{\"name\":\"multi.material[0].color\",\"available\":true,\"target\":\"mat:multi0\"},{\"name\":\"skin.bones[ha",
    raw"nd].position\",\"available\":true,\"target\":\"obj:hand\"},{\"name\":\"skin.bones[0].quaternion\",\"availabl",
    raw"e\":true,\"target\":\"obj:hip\"},{\"name\":\"face.morphTargetInfluences[frown]\",\"available\":true,\"target",
    raw"\":\"obj:face\"},{\"name\":\"face.morphTargetInfluences[0]\",\"available\":true,\"target\":\"obj:face\"},{\"na",
    raw"me\":\"face2.morphTargetInfluences\",\"available\":true,\"target\":\"obj:face2\"},{\"name\":\"cube.position[",
    raw"y]\",\"available\":true,\"target\":\"obj:cube\"},{\"name\":\".scale\",\"available\":true,\"target\":\"obj:root\"}",
    raw",{\"name\":\"arm.quaternion\",\"available\":true,\"target\":\"obj:arm\"},{\"name\":\"cube.visible\",\"available",
    raw"\":true,\"target\":\"obj:cube\"},{\"name\":\"arm.rotation[z]\",\"available\":true,\"target\":\"obj:arm\"},{\"nam",
    raw"e\":\"root.position[x]\",\"available\":true,\"target\":\"obj:root\"},{\"name\":\"hip.scale\",\"available\":true",
    raw",\"target\":\"obj:hip\"},{\"name\":\"cube.material.color[g]\",\"available\":true,\"target\":\"mat:cubeMat\"},{",
    raw"\"name\":\"nobody.position\",\"available\":false,\"target\":null},{\"name\":\"cube.opacity\",\"available\":fal",
    raw"se,\"target\":null},{\"name\":\"cube.materials[0].opacity\",\"available\":false,\"target\":null},{\"name\":\"",
    raw"multi.material.opacity\",\"available\":false,\"target\":null},{\"name\":\"cube.material[0].opacity\",\"ava",
    raw"ilable\":false,\"target\":null},{\"name\":\"multi.material[2].opacity\",\"available\":false,\"target\":null",
    raw"},{\"name\":\"arm.bones[hand].position\",\"available\":false,\"target\":null},{\"name\":\"skin.bones[nope].",
    raw"position\",\"available\":false,\"target\":null},{\"name\":\"multi.map.offset\",\"available\":false,\"target\"",
    raw":null},{\"name\":\"face.material.map.offset\",\"available\":false,\"target\":null},{\"name\":\"cube.materia",
    raw"l.nothing\",\"available\":false,\"target\":null}],\"dts\":[0,0.3,0.45,0.6,0.25,0.9],\"poses\":[{\"objs\":{\"",
    raw"root\":{\"position\":[0,0,0],\"quaternion\":[0,0,0,1],\"scale\":[0.25,0.4000000059604645,0.550000011920",
    raw"929],\"visible\":true,\"morph\":null},\"arm\":{\"position\":[0,0,0],\"quaternion\":[0,0,0,1],\"scale\":[1,1,",
    raw"1],\"visible\":true,\"morph\":null},\"dupDeep\":{\"position\":[0.25,0.4000000059604645,0.550000011920929",
    raw"],\"quaternion\":[0,0,0,1],\"scale\":[1,1,1],\"visible\":true,\"morph\":null},\"dupTop\":{\"position\":[0,0,",
    raw"0],\"quaternion\":[0,0,0,1],\"scale\":[1,1,1],\"visible\":true,\"morph\":null},\"cube\":{\"position\":[0,0,0",
    raw"],\"quaternion\":[0,0,0,1],\"scale\":[1,1,1],\"visible\":true,\"morph\":null},\"multi\":{\"position\":[0,0,0",
    raw"],\"quaternion\":[0,0,0,1],\"scale\":[1,1,1],\"visible\":true,\"morph\":null},\"face\":{\"position\":[0,0,0]",
    raw",\"quaternion\":[0,0,0,1],\"scale\":[1,1,1],\"visible\":true,\"morph\":[0.30000001192092896,0]},\"face2\":",
    raw"{\"position\":[0,0,0],\"quaternion\":[0,0,0,1],\"scale\":[1,1,1],\"visible\":true,\"morph\":[0.25,0.400000",
    raw"0059604645]},\"skin\":{\"position\":[0,0,0],\"quaternion\":[0,0,0,1],\"scale\":[1,1,1],\"visible\":true,\"m",
    raw"orph\":null},\"hip\":{\"position\":[0,0,0],\"quaternion\":[0,0,0,1],\"scale\":[0.25,0.4000000059604645,0.",
    raw"550000011920929],\"visible\":true,\"morph\":null},\"hand\":{\"position\":[0.25,0.4000000059604645,0.5500",
    raw"00011920929],\"quaternion\":[0,0,0,1],\"scale\":[1,1,1],\"visible\":true,\"morph\":null}},\"mats\":{\"cubeM",
    raw"at\":{\"opacity\":1,\"color\":[0.25,0.10000000149011612,0.550000011920929]},\"multi0\":{\"opacity\":1,\"co",
    raw"lor\":[0.125,0.20000000298023224,0.2750000059604645]},\"multi1\":{\"opacity\":0.8999999761581421,\"col",
    raw"or\":[0,1,0]},\"faceMat\":{\"opacity\":1,\"color\":[1,1,1]},\"face2Mat\":{\"opacity\":1,\"color\":[1,1,1]},\"s",
    raw"kinMat\":{\"opacity\":1,\"color\":[1,1,1]}},\"texs\":{\"cubeMap\":{\"offset\":[0.25,0.4000000059604645]}}},",
    raw"{\"objs\":{\"root\":{\"position\":[1.5,0,0],\"quaternion\":[0,0,0,1],\"scale\":[0.625,1.149999976158142,1.",
    raw"6749999523162842],\"visible\":true,\"morph\":null},\"arm\":{\"position\":[0,0,0],\"quaternion\":[-0.102415",
    raw"45554819398,0.39519329590913166,0.19036238481274367,0.8928020473664574],\"scale\":[1,1,1],\"visible",
    raw"\":true,\"morph\":null},\"dupDeep\":{\"position\":[0.625,1.149999976158142,1.6749999523162842],\"quatern",
    raw"ion\":[0,0,0,1],\"scale\":[1,1,1],\"visible\":true,\"morph\":null},\"dupTop\":{\"position\":[0,0,0],\"quater",
    raw"nion\":[0,0,0,1],\"scale\":[1,1,1],\"visible\":true,\"morph\":null},\"cube\":{\"position\":[0,0.5,0],\"quate",
    raw"rnion\":[0,0,0,1],\"scale\":[1,1,1],\"visible\":false,\"morph\":null},\"multi\":{\"position\":[0,0,0],\"quat",
    raw"ernion\":[0,0,0,1],\"scale\":[1,1,1],\"visible\":true,\"morph\":null},\"face\":{\"position\":[0,0,0],\"quate",
    raw"rnion\":[0,0,0,1],\"scale\":[1,1,1],\"visible\":true,\"morph\":[0.75,0.75]},\"face2\":{\"position\":[0,0,0]",
    raw",\"quaternion\":[0,0,0,1],\"scale\":[1,1,1],\"visible\":true,\"morph\":[0.625,1.149999976158142]},\"skin\"",
    raw":{\"position\":[0,0,0],\"quaternion\":[0,0,0,1],\"scale\":[1,1,1],\"visible\":true,\"morph\":null},\"hip\":{",
    raw"\"position\":[0,0,0],\"quaternion\":[0.28867513459481287,0.28867513459481287,0.8660254037844386,0.28",
    raw"867513459481287],\"scale\":[0.625,1.149999976158142,1.6749999523162842],\"visible\":true,\"morph\":nul",
    raw"l},\"hand\":{\"position\":[0.625,1.149999976158142,1.6749999523162842],\"quaternion\":[0,0,0,1],\"scale",
    raw"\":[1,1,1],\"visible\":true,\"morph\":null}},\"mats\":{\"cubeMat\":{\"opacity\":0.375,\"color\":[0.625,0.2500",
    raw"000074505806,1.6749999523162842]},\"multi0\":{\"opacity\":1,\"color\":[0.3125,0.574999988079071,0.8374",
    raw"999761581421]},\"multi1\":{\"opacity\":0.2500000037252903,\"color\":[0,1,0]},\"faceMat\":{\"opacity\":1,\"c",
    raw"olor\":[1,1,1]},\"face2Mat\":{\"opacity\":1,\"color\":[1,1,1]},\"skinMat\":{\"opacity\":1,\"color\":[1,1,1]}}",
    raw",\"texs\":{\"cubeMap\":{\"offset\":[0.625,1.149999976158142]}}},{\"objs\":{\"root\":{\"position\":[1,0,0],\"q",
    raw"uaternion\":[0,0,0,1],\"scale\":[0.5,0.8999999761581421,1.2999999523162842],\"visible\":true,\"morph\":",
    raw"null},\"arm\":{\"position\":[0,0,0],\"quaternion\":[0.5893679554825241,0.39069862176663683,0.589367955",
    raw"482524,0.390698621766637],\"scale\":[1,1,1],\"visible\":true,\"morph\":null},\"dupDeep\":{\"position\":[0.",
    raw"5,0.8999999761581421,1.2999999523162842],\"quaternion\":[0,0,0,1],\"scale\":[1,1,1],\"visible\":true,\"",
    raw"morph\":null},\"dupTop\":{\"position\":[0,0,0],\"quaternion\":[0,0,0,1],\"scale\":[1,1,1],\"visible\":true,",
    raw"\"morph\":null},\"cube\":{\"position\":[0,2,0],\"quaternion\":[0,0,0,1],\"scale\":[1,1,1],\"visible\":false,",
    raw"\"morph\":null},\"multi\":{\"position\":[0,0,0],\"quaternion\":[0,0,0,1],\"scale\":[1,1,1],\"visible\":true,",
    raw"\"morph\":null},\"face\":{\"position\":[0,0,0],\"quaternion\":[0,0,0,1],\"scale\":[1,1,1],\"visible\":true,\"",
    raw"morph\":[0.6000000238418579,1]},\"face2\":{\"position\":[0,0,0],\"quaternion\":[0,0,0,1],\"scale\":[1,1,1",
    raw"],\"visible\":true,\"morph\":[0.5,0.8999999761581421]},\"skin\":{\"position\":[0,0,0],\"quaternion\":[0,0,",
    raw"0,1],\"scale\":[1,1,1],\"visible\":true,\"morph\":null},\"hip\":{\"position\":[0,0,0],\"quaternion\":[0.5,0.",
    raw"5,0.5,0.5],\"scale\":[0.5,0.8999999761581421,1.2999999523162842],\"visible\":true,\"morph\":null},\"han",
    raw"d\":{\"position\":[0.5,0.8999999761581421,1.2999999523162842],\"quaternion\":[0,0,0,1],\"scale\":[1,1,1",
    raw"],\"visible\":true,\"morph\":null}},\"mats\":{\"cubeMat\":{\"opacity\":0.5,\"color\":[0.5,0.2000000029802322",
    raw"4,1.2999999523162842]},\"multi0\":{\"opacity\":1,\"color\":[0.25,0.44999998807907104,0.649999976158142",
    raw"1]},\"multi1\":{\"opacity\":0.10000000149011612,\"color\":[0,1,0]},\"faceMat\":{\"opacity\":1,\"color\":[1,1",
    raw",1]},\"face2Mat\":{\"opacity\":1,\"color\":[1,1,1]},\"skinMat\":{\"opacity\":1,\"color\":[1,1,1]}},\"texs\":{\"",
    raw"cubeMap\":{\"offset\":[0.5,0.8999999761581421]}}}],\"clip\":{\"name\":\"c\",\"duration\":2,\"tracks\":[{\"name",
    raw"\":\"dup.position\",\"times\":[0,0.5,1,2],\"values\":[0.25,0.4000000059604645,0.550000011920929,0.5,0.8",
    raw"999999761581421,1.2999999523162842,0.75,1.399999976158142,2.049999952316284,1,1.899999976158142,",
    raw"2.799999952316284],\"type\":\"vector\"},{\"name\":\"cube.material.opacity\",\"times\":[0,0.5,1,2],\"values\"",
    raw":[1,0.5,0.25,0.75],\"type\":\"number\"},{\"name\":\"cube.material.color\",\"times\":[0,0.5,1,2],\"values\":[",
    raw"0.25,0.4000000059604645,0.550000011920929,0.5,0.8999999761581421,1.2999999523162842,0.75,1.39999",
    raw"9976158142,2.049999952316284,1,1.899999976158142,2.799999952316284],\"type\":\"color\"},{\"name\":\"cub",
    raw"e.map.offset\",\"times\":[0,0.5,1,2],\"values\":[0.25,0.4000000059604645,0.5,0.8999999761581421,0.75,",
    raw"1.399999976158142,1,1.899999976158142],\"type\":\"vector\"},{\"name\":\"multi.material[1].opacity\",\"tim",
    raw"es\":[0,0.5,1,2],\"values\":[0.8999999761581421,0.10000000149011612,0.4000000059604645,0.3000000119",
    raw"2092896],\"type\":\"number\"},{\"name\":\"multi.material[0].color\",\"times\":[0,0.5,1,2],\"values\":[0.125,",
    raw"0.20000000298023224,0.2750000059604645,0.25,0.44999998807907104,0.6499999761581421,0.375,0.69999",
    raw"9988079071,1.024999976158142,0.5,0.949999988079071,1.399999976158142],\"type\":\"color\"},{\"name\":\"s",
    raw"kin.bones[hand].position\",\"times\":[0,0.5,1,2],\"values\":[0.25,0.4000000059604645,0.55000001192092",
    raw"9,0.5,0.8999999761581421,1.2999999523162842,0.75,1.399999976158142,2.049999952316284,1,1.8999999",
    raw"76158142,2.799999952316284],\"type\":\"vector\"},{\"name\":\"skin.bones[0].quaternion\",\"times\":[0,0.5,1",
    raw",2],\"values\":[0,0,0,1,0.5,0.5,0.5,0.5,0,0,1,0,0.6000000238418579,0,0,0.800000011920929],\"type\":\"",
    raw"quaternion\"},{\"name\":\"face.morphTargetInfluences[frown]\",\"times\":[0,0.5,1,2],\"values\":[0,1,0.5,0",
    raw".20000000298023224],\"type\":\"number\"},{\"name\":\"face.morphTargetInfluences[0]\",\"times\":[0,0.5,1,2]",
    raw",\"values\":[0.30000001192092896,0.6000000238418579,0.8999999761581421,0.10000000149011612],\"type\"",
    raw":\"number\"},{\"name\":\"face2.morphTargetInfluences\",\"times\":[0,0.5,1,2],\"values\":[0.25,0.4000000059",
    raw"604645,0.5,0.8999999761581421,0.75,1.399999976158142,1,1.899999976158142],\"type\":\"number\"},{\"nam",
    raw"e\":\"cube.position[y]\",\"times\":[0,0.5,1,2],\"values\":[0,2,-1,0.5],\"type\":\"number\"},{\"name\":\".scale",
    raw"\",\"times\":[0,0.5,1,2],\"values\":[0.25,0.4000000059604645,0.550000011920929,0.5,0.8999999761581421",
    raw",1.2999999523162842,0.75,1.399999976158142,2.049999952316284,1,1.899999976158142,2.7999999523162",
    raw"84],\"type\":\"vector\"},{\"name\":\"arm.quaternion\",\"times\":[0,0.5,1,2],\"values\":[0,0,0,1,0.5,0.5,0.5,",
    raw"0.5,0,0,1,0,0.6000000238418579,0,0,0.800000011920929],\"type\":\"quaternion\"},{\"name\":\"cube.visible",
    raw"\",\"times\":[0,0.5,1,2],\"values\":[true,false,true,false],\"type\":\"bool\"},{\"name\":\"arm.rotation[z]\",",
    raw"\"times\":[0,0.5,1,2],\"values\":[0,0.4000000059604645,0.800000011920929,1.2000000476837158],\"type\":",
    raw"\"number\"},{\"name\":\"root.position[x]\",\"times\":[0,0.5,1,2],\"values\":[0,1,2,3],\"type\":\"number\"},{\"n",
    raw"ame\":\"hip.scale\",\"times\":[0,0.5,1,2],\"values\":[0.25,0.4000000059604645,0.550000011920929,0.5,0.8",
    raw"999999761581421,1.2999999523162842,0.75,1.399999976158142,2.049999952316284,1,1.899999976158142,",
    raw"2.799999952316284],\"type\":\"vector\"},{\"name\":\"cube.material.color[g]\",\"times\":[0,0.5,1,2],\"values",
    raw"\":[0.10000000149011612,0.20000000298023224,0.30000001192092896,0.4000000059604645],\"type\":\"numbe",
    raw"r\"},{\"name\":\"nobody.position\",\"times\":[0,0.5,1,2],\"values\":[0.25,0.4000000059604645,0.5500000119",
    raw"20929,0.5,0.8999999761581421,1.2999999523162842,0.75,1.399999976158142,2.049999952316284,1,1.899",
    raw"999976158142,2.799999952316284],\"type\":\"vector\"},{\"name\":\"cube.opacity\",\"times\":[0,0.5,1,2],\"val",
    raw"ues\":[1,0,1,0],\"type\":\"number\"},{\"name\":\"cube.materials[0].opacity\",\"times\":[0,0.5,1,2],\"values\"",
    raw":[1,0,1,0],\"type\":\"number\"},{\"name\":\"multi.material.opacity\",\"times\":[0,0.5,1,2],\"values\":[1,0,1",
    raw",0],\"type\":\"number\"},{\"name\":\"cube.material[0].opacity\",\"times\":[0,0.5,1,2],\"values\":[1,0,1,0],\"",
    raw"type\":\"number\"},{\"name\":\"multi.material[2].opacity\",\"times\":[0,0.5,1,2],\"values\":[1,0,1,0],\"type",
    raw"\":\"number\"},{\"name\":\"arm.bones[hand].position\",\"times\":[0,0.5,1,2],\"values\":[0.25,0.400000005960",
    raw"4645,0.550000011920929,0.5,0.8999999761581421,1.2999999523162842,0.75,1.399999976158142,2.049999",
    raw"952316284,1,1.899999976158142,2.799999952316284],\"type\":\"vector\"},{\"name\":\"skin.bones[nope].posi",
    raw"tion\",\"times\":[0,0.5,1,2],\"values\":[0.25,0.4000000059604645,0.550000011920929,0.5,0.899999976158",
    raw"1421,1.2999999523162842,0.75,1.399999976158142,2.049999952316284,1,1.899999976158142,2.799999952",
    raw"316284],\"type\":\"vector\"},{\"name\":\"multi.map.offset\",\"times\":[0,0.5,1,2],\"values\":[0.25,0.4000000",
    raw"059604645,0.5,0.8999999761581421,0.75,1.399999976158142,1,1.899999976158142],\"type\":\"vector\"},{\"",
    raw"name\":\"face.material.map.offset\",\"times\":[0,0.5,1,2],\"values\":[0.25,0.4000000059604645,0.5,0.899",
    raw"9999761581421,0.75,1.399999976158142,1,1.899999976158142],\"type\":\"vector\"},{\"name\":\"cube.materia",
    raw"l.nothing\",\"times\":[0,0.5,1,2],\"values\":[1,0,1,0],\"type\":\"number\"}],\"blendMode\":2500,\"userData\":",
    raw"\"{}\"},\"steps\":[1,3,6]},\"skinroot\":{\"resolution\":[{\"name\":\"hand.position\",\"available\":true,\"targe",
    raw"t\":\"obj:hand\"},{\"name\":\".bones[hip].scale\",\"available\":true,\"target\":\"obj:hip\"},{\"name\":\"hip.qua",
    raw"ternion\",\"available\":true,\"target\":\"obj:hip\"},{\"name\":\"skin.bones[0].position[x]\",\"available\":tr",
    raw"ue,\"target\":\"obj:hip\"},{\"name\":\".position\",\"available\":true,\"target\":\"obj:skin\"},{\"name\":\"cube.p",
    raw"osition\",\"available\":false,\"target\":null}],\"dts\":[0,0.3,0.45,0.6,0.25,0.9],\"poses\":[{\"objs\":{\"ro",
    raw"ot\":{\"position\":[0,0,0],\"quaternion\":[0,0,0,1],\"scale\":[1,1,1],\"visible\":true,\"morph\":null},\"arm",
    raw"\":{\"position\":[0,0,0],\"quaternion\":[0,0,0,1],\"scale\":[1,1,1],\"visible\":true,\"morph\":null},\"dupDe",
    raw"ep\":{\"position\":[0,0,0],\"quaternion\":[0,0,0,1],\"scale\":[1,1,1],\"visible\":true,\"morph\":null},\"dup",
    raw"Top\":{\"position\":[0,0,0],\"quaternion\":[0,0,0,1],\"scale\":[1,1,1],\"visible\":true,\"morph\":null},\"cu",
    raw"be\":{\"position\":[0,0,0],\"quaternion\":[0,0,0,1],\"scale\":[1,1,1],\"visible\":true,\"morph\":null},\"mul",
    raw"ti\":{\"position\":[0,0,0],\"quaternion\":[0,0,0,1],\"scale\":[1,1,1],\"visible\":true,\"morph\":null},\"fac",
    raw"e\":{\"position\":[0,0,0],\"quaternion\":[0,0,0,1],\"scale\":[1,1,1],\"visible\":true,\"morph\":[0,0]},\"fac",
    raw"e2\":{\"position\":[0,0,0],\"quaternion\":[0,0,0,1],\"scale\":[1,1,1],\"visible\":true,\"morph\":[0,0]},\"sk",
    raw"in\":{\"position\":[0.25,0.4000000059604645,0.550000011920929],\"quaternion\":[0,0,0,1],\"scale\":[1,1,",
    raw"1],\"visible\":true,\"morph\":null},\"hip\":{\"position\":[0,0,0],\"quaternion\":[0,0,0,1],\"scale\":[0.25,0",
    raw".4000000059604645,0.550000011920929],\"visible\":true,\"morph\":null},\"hand\":{\"position\":[0.25,0.400",
    raw"0000059604645,0.550000011920929],\"quaternion\":[0,0,0,1],\"scale\":[1,1,1],\"visible\":true,\"morph\":n",
    raw"ull}},\"mats\":{\"cubeMat\":{\"opacity\":1,\"color\":[1,1,1]},\"multi0\":{\"opacity\":1,\"color\":[1,0,0]},\"mu",
    raw"lti1\":{\"opacity\":1,\"color\":[0,1,0]},\"faceMat\":{\"opacity\":1,\"color\":[1,1,1]},\"face2Mat\":{\"opacity",
    raw"\":1,\"color\":[1,1,1]},\"skinMat\":{\"opacity\":1,\"color\":[1,1,1]}},\"texs\":{\"cubeMap\":{\"offset\":[0,0]}",
    raw"}},{\"objs\":{\"root\":{\"position\":[0,0,0],\"quaternion\":[0,0,0,1],\"scale\":[1,1,1],\"visible\":true,\"mo",
    raw"rph\":null},\"arm\":{\"position\":[0,0,0],\"quaternion\":[0,0,0,1],\"scale\":[1,1,1],\"visible\":true,\"morp",
    raw"h\":null},\"dupDeep\":{\"position\":[0,0,0],\"quaternion\":[0,0,0,1],\"scale\":[1,1,1],\"visible\":true,\"mo",
    raw"rph\":null},\"dupTop\":{\"position\":[0,0,0],\"quaternion\":[0,0,0,1],\"scale\":[1,1,1],\"visible\":true,\"m",
    raw"orph\":null},\"cube\":{\"position\":[0,0,0],\"quaternion\":[0,0,0,1],\"scale\":[1,1,1],\"visible\":true,\"mo",
    raw"rph\":null},\"multi\":{\"position\":[0,0,0],\"quaternion\":[0,0,0,1],\"scale\":[1,1,1],\"visible\":true,\"mo",
    raw"rph\":null},\"face\":{\"position\":[0,0,0],\"quaternion\":[0,0,0,1],\"scale\":[1,1,1],\"visible\":true,\"mor",
    raw"ph\":[0,0]},\"face2\":{\"position\":[0,0,0],\"quaternion\":[0,0,0,1],\"scale\":[1,1,1],\"visible\":true,\"mo",
    raw"rph\":[0,0]},\"skin\":{\"position\":[0.625,1.149999976158142,1.6749999523162842],\"quaternion\":[0,0,0,",
    raw"1],\"scale\":[1,1,1],\"visible\":true,\"morph\":null},\"hip\":{\"position\":[1.5,0,0],\"quaternion\":[0.2886",
    raw"7513459481287,0.28867513459481287,0.8660254037844386,0.28867513459481287],\"scale\":[0.625,1.14999",
    raw"9976158142,1.6749999523162842],\"visible\":true,\"morph\":null},\"hand\":{\"position\":[0.625,1.14999997",
    raw"6158142,1.6749999523162842],\"quaternion\":[0,0,0,1],\"scale\":[1,1,1],\"visible\":true,\"morph\":null}}",
    raw",\"mats\":{\"cubeMat\":{\"opacity\":1,\"color\":[1,1,1]},\"multi0\":{\"opacity\":1,\"color\":[1,0,0]},\"multi1\"",
    raw":{\"opacity\":1,\"color\":[0,1,0]},\"faceMat\":{\"opacity\":1,\"color\":[1,1,1]},\"face2Mat\":{\"opacity\":1,\"",
    raw"color\":[1,1,1]},\"skinMat\":{\"opacity\":1,\"color\":[1,1,1]}},\"texs\":{\"cubeMap\":{\"offset\":[0,0]}}},{\"",
    raw"objs\":{\"root\":{\"position\":[0,0,0],\"quaternion\":[0,0,0,1],\"scale\":[1,1,1],\"visible\":true,\"morph\":",
    raw"null},\"arm\":{\"position\":[0,0,0],\"quaternion\":[0,0,0,1],\"scale\":[1,1,1],\"visible\":true,\"morph\":nu",
    raw"ll},\"dupDeep\":{\"position\":[0,0,0],\"quaternion\":[0,0,0,1],\"scale\":[1,1,1],\"visible\":true,\"morph\":",
    raw"null},\"dupTop\":{\"position\":[0,0,0],\"quaternion\":[0,0,0,1],\"scale\":[1,1,1],\"visible\":true,\"morph\"",
    raw":null},\"cube\":{\"position\":[0,0,0],\"quaternion\":[0,0,0,1],\"scale\":[1,1,1],\"visible\":true,\"morph\":",
    raw"null},\"multi\":{\"position\":[0,0,0],\"quaternion\":[0,0,0,1],\"scale\":[1,1,1],\"visible\":true,\"morph\":",
    raw"null},\"face\":{\"position\":[0,0,0],\"quaternion\":[0,0,0,1],\"scale\":[1,1,1],\"visible\":true,\"morph\":[",
    raw"0,0]},\"face2\":{\"position\":[0,0,0],\"quaternion\":[0,0,0,1],\"scale\":[1,1,1],\"visible\":true,\"morph\":",
    raw"[0,0]},\"skin\":{\"position\":[0.5,0.8999999761581421,1.2999999523162842],\"quaternion\":[0,0,0,1],\"sc",
    raw"ale\":[1,1,1],\"visible\":true,\"morph\":null},\"hip\":{\"position\":[1,0,0],\"quaternion\":[0.5,0.5,0.5,0.",
    raw"5],\"scale\":[0.5,0.8999999761581421,1.2999999523162842],\"visible\":true,\"morph\":null},\"hand\":{\"pos",
    raw"ition\":[0.5,0.8999999761581421,1.2999999523162842],\"quaternion\":[0,0,0,1],\"scale\":[1,1,1],\"visib",
    raw"le\":true,\"morph\":null}},\"mats\":{\"cubeMat\":{\"opacity\":1,\"color\":[1,1,1]},\"multi0\":{\"opacity\":1,\"c",
    raw"olor\":[1,0,0]},\"multi1\":{\"opacity\":1,\"color\":[0,1,0]},\"faceMat\":{\"opacity\":1,\"color\":[1,1,1]},\"f",
    raw"ace2Mat\":{\"opacity\":1,\"color\":[1,1,1]},\"skinMat\":{\"opacity\":1,\"color\":[1,1,1]}},\"texs\":{\"cubeMap",
    raw"\":{\"offset\":[0,0]}}}],\"clip\":{\"name\":\"c\",\"duration\":2,\"tracks\":[{\"name\":\"hand.position\",\"times\":",
    raw"[0,0.5,1,2],\"values\":[0.25,0.4000000059604645,0.550000011920929,0.5,0.8999999761581421,1.2999999",
    raw"523162842,0.75,1.399999976158142,2.049999952316284,1,1.899999976158142,2.799999952316284],\"type\"",
    raw":\"vector\"},{\"name\":\".bones[hip].scale\",\"times\":[0,0.5,1,2],\"values\":[0.25,0.4000000059604645,0.5",
    raw"50000011920929,0.5,0.8999999761581421,1.2999999523162842,0.75,1.399999976158142,2.04999995231628",
    raw"4,1,1.899999976158142,2.799999952316284],\"type\":\"vector\"},{\"name\":\"hip.quaternion\",\"times\":[0,0.",
    raw"5,1,2],\"values\":[0,0,0,1,0.5,0.5,0.5,0.5,0,0,1,0,0.6000000238418579,0,0,0.800000011920929],\"type",
    raw"\":\"quaternion\"},{\"name\":\"skin.bones[0].position[x]\",\"times\":[0,0.5,1,2],\"values\":[0,1,2,3],\"type",
    raw"\":\"number\"},{\"name\":\".position\",\"times\":[0,0.5,1,2],\"values\":[0.25,0.4000000059604645,0.55000001",
    raw"1920929,0.5,0.8999999761581421,1.2999999523162842,0.75,1.399999976158142,2.049999952316284,1,1.8",
    raw"99999976158142,2.799999952316284],\"type\":\"vector\"},{\"name\":\"cube.position\",\"times\":[0,0.5,1,2],\"",
    raw"values\":[0.25,0.4000000059604645,0.550000011920929,0.5,0.8999999761581421,1.2999999523162842,0.7",
    raw"5,1.399999976158142,2.049999952316284,1,1.899999976158142,2.799999952316284],\"type\":\"vector\"}],\"",
    raw"blendMode\":2500,\"userData\":\"{}\"},\"steps\":[1,3,6]}}}")

_bind_oracle() = Diff3D._json_parse(_BIND_THREE_JSON)

@testset "clip_bind resolves track names as three.js PropertyBinding does" begin
    oracle = _bind_oracle()
    for label in ("scene", "skinroot")
        case = oracle["cases"][label]
        root, skin, tags = _bind_scene()
        r = label == "scene" ? root : skin
        # three.js JSON clips are name-based (AnimationClip.parse, AnimationClip.js:167).
        named = clip_from_json(case["clip"])
        @test all(t -> t isa Diff3D.NamedKeyframeTrack, named.tracks)
        res = Diff3D.clip_bind(named, r; on_unresolved=:skip)
        # The tracks whose PropertyBinding.bind ends in _getValue_unavailable
        # (PropertyBinding.js:516-636), in clip order.
        @test res.unresolved == [x["name"] for x in case["resolution"] if !x["available"]]
        # Every other track binds the object three.js binds: the first "dup" in
        # pre-order, bones by name and by index through the skeleton, one material
        # of a material array, the map, the root for an empty node name.
        @test [_bind_target_tag(t, tags) for t in res.clip.tracks] ==
              [x["target"] for x in case["resolution"] if x["available"]]
        @test res.clip.duration == named.duration && res.clip.name == "c"
        # Without :skip the first such track raises.
        @test_throws ArgumentError Diff3D.clip_bind(named, r)
    end
    root, skin, tags = _bind_scene()
    named = clip_from_json(_bind_oracle()["cases"]["scene"]["clip"])
    res = Diff3D.clip_bind(named, root; on_unresolved=:skip)
    multi = res.clip.tracks[5]
    @test multi.target === Diff3D.MaterialSlot(tags["multi"], 2) && multi.property === :opacity
    @test res.clip.tracks[7].target === tags["hand"] && res.clip.tracks[8].target === tags["hip"]
    @test res.clip.tracks[9] isa NumberKeyframeTrack && res.clip.tracks[9].morph_name == "frown"
    @test res.clip.tracks[11] isa MorphWeightsKeyframeTrack
    @test res.clip.tracks[4] isa KeyframeTrack && res.clip.tracks[4].property === :map_offset
    @test res.clip.tracks[15] isa BooleanKeyframeTrack
    @test_throws ArgumentError Diff3D.clip_bind(named, root; on_unresolved=:warn)
    # A track that resolves but whose values do not fit the property raises with :skip too.
    wide = AnimationClip("w", AbstractKeyframeTrack[
        Diff3D.NamedKeyframeTrack("cube.position", :vector, [0.0], [1.0, 2.0, 3.0, 4.0])])
    @test_throws ArgumentError Diff3D.clip_bind(wide, root; on_unresolved=:skip)
    # Diff3D also leaves unbound what three.js binds to a new, unread key: a Vector3
    # has no element "0" and a mesh no morph target "nope" (PropertyBinding.js:668-704).
    for name in ("cube.position[0]", "face.morphTargetInfluences[nope]", "cube.material.color[x]")
        c = AnimationClip("u", AbstractKeyframeTrack[Diff3D.NamedKeyframeTrack(name, :number, [0.0], [1.0])])
        @test Diff3D.clip_bind(c, root; on_unresolved=:skip).unresolved == [name]
    end
end

@testset "mixers bind name-based clips against their root and match three.js poses" begin
    oracle = _bind_oracle()
    for label in ("scene", "skinroot"), kind in (:single, :action, :positional)
        case = oracle["cases"][label]
        root, skin, tags = _bind_scene()
        r = label == "scene" ? root : skin
        named = clip_from_json(case["clip"])
        unresolved = Set(x["name"] for x in case["resolution"] if !x["available"])
        clip = AnimationClip(named.name, named.duration,
                             AbstractKeyframeTrack[t for t in named.tracks if !(t.name in unresolved)])
        update! = if kind === :single
            m = AnimationMixer(clip; root=r)
            dt -> mixer_update!(m, dt)
        else
            mixer = Diff3D.AnimationActionMixer(kind === :action ? r : nothing)
            a = kind === :action ? Diff3D.mixer_clip_action(mixer, clip) :
                Diff3D.mixer_clip_action(mixer, clip, r)
            # The action keeps the name-based clip and is cached under it and the root.
            @test a.clip === clip && Diff3D.mixer_existing_action(mixer, clip; root=kind === :action ? nothing : r) === a
            Diff3D.action_play!(a)
            dt -> mixer_update!(mixer, dt)
        end
        errs = Float64[]
        step = 0
        for (k, dt) in enumerate(case["dts"])
            update!(dt)
            j = findfirst(==(k), case["steps"])
            j === nothing || push!(errs, _bind_pose_error(tags, case["poses"][j]))
        end
        @test length(errs) == 3 && maximum(errs) < 1e-7
    end
    # A name-based clip needs a root; an unresolved track raises at binding.
    root, skin, tags = _bind_scene()
    named = clip_from_json(oracle["cases"]["scene"]["clip"])
    @test_throws ArgumentError AnimationMixer(named)
    @test_throws ArgumentError AnimationMixer(named; root=root)
    mixer = Diff3D.AnimationActionMixer()
    @test_throws ArgumentError Diff3D.mixer_clip_action(mixer, named)
    @test_throws ArgumentError Diff3D.mixer_clip_action(mixer, named, [named])
    @test Diff3D.mixer_stats(mixer).actions.total == 0
end

@testset "name-based clips from three.js JSON, JSON writing and the track utilities" begin
    oracle = _bind_oracle()
    json = oracle["cases"]["scene"]["clip"]
    named = clip_from_json(json)
    # Written back as three.js wrote it (KeyframeTrack.toJSON, KeyframeTrack.js:65-97).
    back = Diff3D.clip_to_json(named; uuid="u", user_data=Dict{String,Any}())
    @test back["tracks"] == json["tracks"]
    root, skin, tags = _bind_scene()
    good = Dict{String,Any}(json)
    good["tracks"] = Any[t for t in json["tracks"] if !(t["name"] in
        [x["name"] for x in oracle["cases"]["scene"]["resolution"] if !x["available"]])]
    a = clip_from_json(good; root=root)
    b = clip_from_json(good, root)
    @test [(t.target, t.property) for t in a.tracks] == [(t.target, t.property) for t in b.tracks]
    @test_throws ArgumentError clip_from_json(json; root=root)
    tr = track_from_json(json["tracks"][5])
    @test tr isa Diff3D.NamedKeyframeTrack && tr.name == "multi.material[1].opacity"
    @test track_from_json(json["tracks"][5], root).target === Diff3D.MaterialSlot(tags["multi"], 2)
    # A track on one material of several is written with its material index.
    @test track_to_json(a.tracks[5])["name"] == "multi.material[1].opacity"
    @test track_to_json(a.tracks[6])["name"] == "multi.material[0].color"
    slot_map = KeyframeTrack(Diff3D.MaterialSlot(tags["multi"], 1), :map_offset, [0.0], [Vec3(0.0, 0.0, 0.0)])
    @test_throws ArgumentError track_to_json(slot_map)
    # Utilities keep each key's values together.
    pos = Diff3D.NamedKeyframeTrack("cube.position", "vector3", [0.0, 1.0, 2.0],
                                    [0.0, 0.0, 0.0, 1.0, 1.0, 1.0, 1.0, 1.0, 1.0])
    @test pos.value_type === :vector && Diff3D.track_value_size(pos) == 3
    @test track_trim(pos, 0.5, 2.0).values == [1.0, 1.0, 1.0, 1.0, 1.0, 1.0]
    @test track_optimize(Diff3D.NamedKeyframeTrack("c.x", :number, [0.0, 1.0, 2.0], [1.0, 1.0, 1.0])).times ==
          [0.0, 2.0]
    @test track_validate(pos) && clone(pos).values == pos.values && clone(pos).values !== pos.values
    track_shift!(pos, 1.0)
    @test pos.times == [1.0, 2.0, 3.0]
    sub = clip_subclip(AnimationClip("s", AbstractKeyframeTrack[pos]), "t", 60, 90)
    @test sub.tracks[1].times == [0.0] && sub.tracks[1].values == [1.0, 1.0, 1.0]
    q = Diff3D.NamedKeyframeTrack(".quaternion", :quaternion, [0.0, 1.0], [0.0, 0.0, 0.0, 1.0, 0.0, 0.0, 1.0, 0.0])
    @test q.interpolation === :slerp
    @test Diff3D.track_create_interpolant(q) isa Diff3D.QuaternionLinearInterpolant
    @test_throws ArgumentError sample_track(pos, 1.5)
    @test_throws ArgumentError clip_make_additive(AnimationClip("p", AbstractKeyframeTrack[pos]))
    for (args, kw) in ((("bad name", :number, [0.0], [1.0]), (;)),
                       (("a.x", :number, [0.0, 0.0], [1.0, 2.0]), (;)),
                       (("a.x", :number, [0.0, 1.0], [1.0, 2.0, 3.0]), (;)),
                       (("a.x", :number, [0.0], [NaN]), (;)),
                       (("a.x", :bool, [0.0], [1.0]), (;)),
                       (("a.x", :quaternion, [0.0], [0.0, 0.0, 0.0, 1.0]), (interpolation=:cubic,)),
                       (("a.x", :number, [0.0], [1.0]), (interpolation=:bezier,)),
                       (("a.x", :matrix, [0.0], [1.0]), (;)))
        @test_throws ArgumentError Diff3D.NamedKeyframeTrack(args...; kw...)
    end
end

@testset "exporters refuse name-based tracks and one material of several" begin
    root, skin, tags = _bind_scene()
    scene = Scene(); add!(scene, root)
    named = AnimationClip("n", AbstractKeyframeTrack[
        Diff3D.NamedKeyframeTrack("cube.position", :vector, [0.0, 1.0], [0.0, 0.0, 0.0, 1.0, 1.0, 1.0])])
    slot = AnimationClip("s", AbstractKeyframeTrack[
        NumberKeyframeTrack(Diff3D.MaterialSlot(tags["multi"], 2), "material.opacity", [0.0, 1.0], [1.0, 0.5])])
    for clip in (named, slot)
        @test_throws ArgumentError save_gltf(tempname() * ".gltf", scene; animations=[clip])
        @test_throws ArgumentError save_webgl_html(tempname() * ".html",
            [WebGLExportCase("c", "C", "", scene; camera=PerspectiveCamera(), animations=[clip])]; chrome=false)
    end
    # The slot track plays in the mixers: it replaces material 2 of the vector only.
    m = AnimationMixer(slot)
    mixer_set_time!(m, 0.5)
    @test tags["multi"].material[2].opacity == 0.75 && tags["multi"].material[1].opacity == 1.0
    @test_throws ArgumentError Diff3D.MaterialSlot(tags["cube"], 1)
    @test_throws ArgumentError Diff3D.MaterialSlot(tags["multi"], 3)
end

function _bind_frames!(mixer, n)
    for _ in 1:n
        mixer_update!(mixer, 1 / 60)
    end
    return mixer
end

@testset "bound name-based clips update without allocating" begin
    root, skin, tags = _bind_scene()
    clip = AnimationClip("a", AbstractKeyframeTrack[
        Diff3D.NamedKeyframeTrack("arm.position", :vector, [0.0, 1.0], [0.0, 0.0, 0.0, 1.0, 2.0, 3.0]),
        Diff3D.NamedKeyframeTrack("skin.bones[hand].quaternion", :quaternion, [0.0, 1.0],
                                  [0.0, 0.0, 0.0, 1.0, 0.0, 0.6, 0.0, 0.8]),
        Diff3D.NamedKeyframeTrack("face.morphTargetInfluences[frown]", :number, [0.0, 1.0], [0.0, 1.0]),
        Diff3D.NamedKeyframeTrack("face2.morphTargetInfluences", :number, [0.0, 1.0], [0.0, 1.0, 1.0, 0.0]),
        Diff3D.NamedKeyframeTrack(".scale", :vector, [0.0, 1.0], [1.0, 1.0, 1.0, 2.0, 2.0, 2.0])])
    mixer = Diff3D.AnimationActionMixer(root)
    Diff3D.action_play!(Diff3D.mixer_clip_action(mixer, clip))
    single = AnimationMixer(clip; root=root)
    _bind_frames!(mixer, 10); _bind_frames!(single, 10)
    if Base.JLOptions().opt_level > 0
        @test (@allocated _bind_frames!(mixer, 100)) == 0
        @test (@allocated _bind_frames!(single, 100)) == 0
    end
end

# ---- AnimationObjectGroup (AnimationObjectGroup.js, PropertyBinding.Composite) -----

# Four members m1..m4, each with a child "arm", as the oracle builds them.
function _group_member(i)
    g = Group(); g.name = "m$i"
    g.position = Vec3(Float64(i), -Float64(i), 0.5i)
    arm = Group(); arm.name = "arm"
    arm.scale = Vec3(1.0 + i, 1.0, 1.0)
    arm.rotation = Euler(0.0, 0.2i, 0.0)   # quaternion (0, sin 0.1i, 0, cos 0.1i)
    add!(g, arm)
    return g
end

_group_clip() = AnimationClip("g", AbstractKeyframeTrack[
    Diff3D.NamedKeyframeTrack(".position", :vector, [0.0, 0.5, 1.0], [0, 0, 0, 1, 2, 3, -1, 0, 2]),
    Diff3D.NamedKeyframeTrack("arm.quaternion", :quaternion, [0.0, 0.5, 1.0],
                              [0, 0, 0, 1, 0, 0.6, 0, 0.8, 0.6, 0, 0, 0.8]),
    Diff3D.NamedKeyframeTrack("arm.scale", :vector, [0.0, 0.5, 1.0], [1, 1, 1, 2, 2, 2, 0.5, 3, 1]),
    Diff3D.NamedKeyframeTrack(".visible", :bool, [0.0, 0.5, 1.0], [true, false, true])])

function _group_pose_error(members, expected)
    err = 0.0
    for (m, (position, visible, armq, arms)) in zip(members, expected)
        m.visible == visible || return Inf
        p = m.position
        err = max(err, maximum(abs.([p.x, p.y, p.z] .- position)))
        r = m.children[1].rotation
        q = quat_from_euler(r.x, r.y, r.z; order=r.order)
        qa = [q.x, q.y, q.z, q.w]
        sum(qa .* armq) < 0 && (qa = -qa)
        err = max(err, maximum(abs.(qa .- armq)))
        s = m.children[1].scale
        err = max(err, maximum(abs.([s.x, s.y, s.z] .- arms)))
    end
    return err
end

# three.js r186 under node: one action (weight 0.7) on AnimationObjectGroup(m1, m2, m3),
# then add / remove / uncache between updates. Per step: label, stats (objects.total,
# objects.inUse, bindingsPerObject), group._objects names, and per member m1..m4 its
# position, visible, arm quaternion and arm scale.
const _GROUP_THREE = [
    ("created", (3, 3, 4), ["m1", "m2", "m3"], [
        ([1.0, -1.0, 0.5], true, [0.0, 0.09983341664682815, 0.0, 0.9950041652780257], [2.0, 1.0, 1.0]),
        ([2.0, -2.0, 1.0], true, [0.0, 0.19866933079506122, 0.0, 0.9800665778412416], [3.0, 1.0, 1.0]),
        ([3.0, -3.0, 1.5], true, [0.0, 0.2955202066613396, 0.0, 0.955336489125606], [4.0, 1.0, 1.0]),
        ([4.0, -4.0, 2.0], true, [0.0, 0.3894183423086505, 0.0, 0.9210609940028851], [5.0, 1.0, 1.0])]),
    ("u1", (3, 3, 4), ["m1", "m2", "m3"], [
        ([0.44000000000000006, -0.020000000000000073, 0.5700000000000001], true, [0.0, 0.1198020454008933, 0.0, 0.9927977991100516], [1.4400000000000002, 1.1400000000000001, 1.1400000000000001]),
        ([0.44000000000000006, -0.020000000000000073, 0.5700000000000001], true, [0.0, 0.1198020454008933, 0.0, 0.9927977991100516], [1.4400000000000002, 1.1400000000000001, 1.1400000000000001]),
        ([0.44000000000000006, -0.020000000000000073, 0.5700000000000001], true, [0.0, 0.1198020454008933, 0.0, 0.9927977991100516], [1.4400000000000002, 1.1400000000000001, 1.1400000000000001]),
        ([4.0, -4.0, 2.0], true, [0.0, 0.3894183423086505, 0.0, 0.9210609940028851], [5.0, 1.0, 1.0])]),
    ("u2", (3, 3, 4), ["m1", "m2", "m3"], [
        ([0.65, 0.3999999999999999, 1.1999999999999997], true, [0.0, 0.2524635098891322, 0.0, 0.9676064193252132], [1.65, 1.3499999999999999, 1.3499999999999999]),
        ([0.65, 0.3999999999999999, 1.1999999999999997], true, [0.0, 0.2524635098891322, 0.0, 0.9676064193252132], [1.65, 1.3499999999999999, 1.3499999999999999]),
        ([0.65, 0.3999999999999999, 1.1999999999999997], true, [0.0, 0.2524635098891322, 0.0, 0.9676064193252132], [1.65, 1.3499999999999999, 1.3499999999999999]),
        ([4.0, -4.0, 2.0], true, [0.0, 0.3894183423086505, 0.0, 0.9210609940028851], [5.0, 1.0, 1.0])]),
    ("add m4", (4, 4, 4), ["m1", "m2", "m3", "m4"], [
        ([0.79, 0.6799999999999998, 1.6199999999999997], true, [0.0, 0.33849362152086687, 0.0, 0.9409686927592626], [1.79, 1.49, 1.49]),
        ([0.79, 0.6799999999999998, 1.6199999999999997], true, [0.0, 0.33849362152086687, 0.0, 0.9409686927592626], [1.79, 1.49, 1.49]),
        ([0.79, 0.6799999999999998, 1.6199999999999997], true, [0.0, 0.33849362152086687, 0.0, 0.9409686927592626], [1.79, 1.49, 1.49]),
        ([0.79, 0.6799999999999998, 1.6199999999999997], true, [0.0, 0.33849362152086687, 0.0, 0.9409686927592626], [1.79, 1.49, 1.49])]),
    ("remove m1", (4, 3, 4), ["m1", "m2", "m3", "m4"], [
        ([0.79, 0.6799999999999998, 1.6199999999999997], true, [0.0, 0.33849362152086687, 0.0, 0.9409686927592626], [1.79, 1.49, 1.49]),
        ([0.8599999999999999, 0.9599999999999997, 2.1799999999999997], false, [0.04884908468414369, 0.42705410366841157, 0.0, 0.9029056321395517], [1.895, 1.77, 1.63]),
        ([0.8599999999999999, 0.9599999999999997, 2.1799999999999997], false, [0.04884908468414369, 0.42705410366841157, 0.0, 0.9029056321395517], [1.895, 1.77, 1.63]),
        ([0.8599999999999999, 0.9599999999999997, 2.1799999999999997], false, [0.04884908468414369, 0.42705410366841157, 0.0, 0.9029056321395517], [1.895, 1.77, 1.63])]),
    ("uncache m2", (3, 2, 4), ["m1", "m4", "m3"], [
        ([0.79, 0.6799999999999998, 1.6199999999999997], true, [0.0, 0.33849362152086687, 0.0, 0.9409686927592626], [1.79, 1.49, 1.49]),
        ([0.8599999999999999, 0.9599999999999997, 2.1799999999999997], false, [0.04884908468414369, 0.42705410366841157, 0.0, 0.9029056321395517], [1.895, 1.77, 1.63]),
        ([0.58, 0.6799999999999998, 2.0399999999999996], false, [0.14428106286983197, 0.3503990769113001, 0.0, 0.9254207032934549], [1.6849999999999998, 1.91, 1.49]),
        ([0.58, 0.6799999999999998, 2.0399999999999996], false, [0.14428106286983197, 0.3503990769113001, 0.0, 0.9254207032934549], [1.6849999999999998, 1.91, 1.49])]),
    ("add m1 back", (3, 3, 4), ["m1", "m4", "m3"], [
        ([-0.2599999999999998, -0.15999999999999992, 1.62], true, [0.3995173449270066, 0.08086681422149036, 0.0, 0.9131519429555786], [1.0550000000000002, 2.33, 1.07]),
        ([0.8599999999999999, 0.9599999999999997, 2.1799999999999997], false, [0.04884908468414369, 0.42705410366841157, 0.0, 0.9029056321395517], [1.895, 1.77, 1.63]),
        ([-0.2599999999999998, -0.15999999999999992, 1.62], false, [0.3995173449270066, 0.08086681422149036, 0.0, 0.9131519429555786], [1.0550000000000002, 2.33, 1.07]),
        ([-0.2599999999999998, -0.15999999999999992, 1.62], false, [0.3995173449270066, 0.08086681422149036, 0.0, 0.9131519429555786], [1.0550000000000002, 2.33, 1.07])]),
    ("remove m3 m4, uncache m4", (2, 1, 4), ["m3", "m1"], [
        ([0.30000000000000004, -0.30000000000000004, 0.15000000000000002], true, [0.0, 0.02999550020249567, 0.0, 0.9995500337489874], [1.3, 1.0, 1.0]),
        ([0.8599999999999999, 0.9599999999999997, 2.1799999999999997], false, [0.04884908468414369, 0.42705410366841157, 0.0, 0.9029056321395517], [1.895, 1.77, 1.63]),
        ([-0.2599999999999998, -0.15999999999999992, 1.62], false, [0.3995173449270066, 0.08086681422149036, 0.0, 0.9131519429555786], [1.0550000000000002, 2.33, 1.07]),
        ([-0.2599999999999998, -0.15999999999999992, 1.62], false, [0.3995173449270066, 0.08086681422149036, 0.0, 0.9131519429555786], [1.0550000000000002, 2.33, 1.07])]),
    ("stop", (2, 1, 4), ["m3", "m1"], [
        ([1.0, -1.0, 0.5], true, [0.0, 0.09983341664682815, 0.0, 0.9950041652780257], [2.0, 1.0, 1.0]),
        ([0.8599999999999999, 0.9599999999999997, 2.1799999999999997], false, [0.04884908468414369, 0.42705410366841157, 0.0, 0.9029056321395517], [1.895, 1.77, 1.63]),
        ([-0.2599999999999998, -0.15999999999999992, 1.62], false, [0.3995173449270066, 0.08086681422149036, 0.0, 0.9131519429555786], [1.0550000000000002, 2.33, 1.07]),
        ([-0.2599999999999998, -0.15999999999999992, 1.62], false, [0.3995173449270066, 0.08086681422149036, 0.0, 0.9131519429555786], [1.0550000000000002, 2.33, 1.07])]),
]

@testset "AnimationObjectGroup drives its members as three.js does" begin
    ms = [_group_member(i) for i in 1:4]
    group = Diff3D.AnimationObjectGroup(ms[1], ms[2], ms[3])
    mixer = Diff3D.AnimationActionMixer()
    action = Diff3D.mixer_clip_action(mixer, _group_clip(), group)
    action.weight = 0.7
    steps = [
        () -> nothing,
        () -> (Diff3D.action_play!(action); mixer_update!(mixer, 0.1)),
        () -> mixer_update!(mixer, 0.15),
        () -> (Diff3D.animation_group_add!(group, ms[4]); mixer_update!(mixer, 0.1)),
        () -> (Diff3D.animation_group_remove!(group, ms[1]); mixer_update!(mixer, 0.2)),
        () -> (Diff3D.animation_group_uncache!(group, ms[2]); mixer_update!(mixer, 0.1)),
        () -> (Diff3D.animation_group_add!(group, ms[1]); mixer_update!(mixer, 0.3)),
        () -> (Diff3D.animation_group_remove!(group, ms[3], ms[4]);
               Diff3D.animation_group_uncache!(group, ms[4]); mixer_update!(mixer, 0.05)),
        () -> Diff3D.action_stop!(action)]
    for (step, (label, stats, order, expected)) in zip(steps, _GROUP_THREE)
        step()
        st = Diff3D.animation_group_stats(group)
        @test (st.objects.total, st.objects.in_use, st.bindings_per_object) == stats
        @test [o.name for o in group.objects] == order
        # three.js writes through Float32 interpolant buffers.
        @test _group_pose_error(ms, expected) < 1e-7
    end
    # Unknown objects, inactive ones for remove! and active ones for add! are ignored;
    # m3, the one cached member, becomes active in place (AnimationObjectGroup.js:102-193).
    Diff3D.animation_group_remove!(group, ms[2], ms[3])
    Diff3D.animation_group_add!(group, ms[3], ms[3])
    Diff3D.animation_group_uncache!(group, ms[4])
    @test [o.name for o in group.objects] == ["m3", "m1"]
    @test Diff3D.animation_group_stats(group).objects == (total=2, in_use=2)
end

@testset "AnimationObjectGroup bindings, caching and errors" begin
    ms = [_group_member(i) for i in 1:3]
    group = Diff3D.AnimationObjectGroup(ms[1], ms[2])
    mixer = Diff3D.AnimationActionMixer(group)
    clip = _group_clip()
    # The mixer's root is the group; an action of another clip with the same track
    # names shares the property mixers (one binding per root and track name,
    # AnimationMixer.js:60-140).
    a = Diff3D.mixer_clip_action(mixer, clip)
    b = Diff3D.mixer_clip_action(mixer, AnimationClip("h", clip.tracks))
    @test Diff3D.mixer_stats(mixer).bindings.total == 4
    @test Diff3D.animation_group_stats(group).bindings_per_object == 4
    Diff3D.action_play!(a)
    mixer_set_time!(mixer, 0.5)
    @test all(m -> m.position == Vec3(1.0, 2.0, 3.0) && !m.visible, ms[1:2])
    @test ms[3].position == Vec3(3.0, -3.0, 1.5)
    # A member added while playing is written by the next update that changes a value.
    Diff3D.animation_group_add!(group, ms[3])
    mixer_update!(mixer, 0.25)
    p1, p3 = ms[1].position, ms[3].position
    @test isapprox([p3.x, p3.y, p3.z], [0.0, 1.0, 2.5]; atol=1e-12) && p1 == p3
    # Stopping restores the first active member's original value on every member (three.js
    # r186 under node: all three back at m1's (1, -1, 0.5), arm quaternion and scale)
    # (PropertyMixer.restoreOriginalState through PropertyBinding.Composite.setValue).
    Diff3D.action_stop!(a)
    @test all(m -> m.position == Vec3(1.0, -1.0, 0.5) && m.visible, ms)
    @test all(m -> m.children[1].rotation == Euler(0.0, 0.2, 0.0), ms)
    # Forgetting the root forgets both actions and their bindings; the group keeps
    # its paths, as three.js never unsubscribes them. (three.js r186 throws a
    # TypeError here: a Composite binding has no rootNode, AnimationMixer.js:443-447.)
    Diff3D.mixer_uncache_root!(mixer, group)
    @test Diff3D.mixer_stats(mixer).bindings.total == 0
    @test Diff3D.animation_group_stats(group).bindings_per_object == 4

    # A member on which a subscribed track does not resolve is refused, and the
    # group stays as it was; three.js logs and leaves it unanimated.
    loner = Group(); loner.name = "loner"
    g2 = Diff3D.AnimationObjectGroup(_group_member(1))
    m2 = Diff3D.AnimationActionMixer()
    Diff3D.mixer_clip_action(m2, clip, g2)
    @test_throws ArgumentError Diff3D.animation_group_add!(g2, loner)
    @test Diff3D.animation_group_stats(g2).objects == (total=1, in_use=1)
    # Without an active member a group cannot type the action's property mixers.
    empty_group = Diff3D.AnimationObjectGroup()
    @test_throws ArgumentError Diff3D.mixer_clip_action(m2, clip, empty_group)
    # The single-clip mixer takes no group.
    @test_throws ArgumentError AnimationMixer(clip; root=g2)
    @test sprint(show, g2) == "AnimationObjectGroup(1 active, 0 cached)"
end

@testset "a group action updates without allocating" begin
    ms = [_group_member(i) for i in 1:3]
    group = Diff3D.AnimationObjectGroup(ms...)
    mixer = Diff3D.AnimationActionMixer()
    Diff3D.action_play!(Diff3D.mixer_clip_action(mixer, _group_clip(), group))
    Diff3D.animation_group_remove!(group, ms[2])
    _bind_frames!(mixer, 10)
    if Base.JLOptions().opt_level > 0
        @test (@allocated _bind_frames!(mixer, 100)) == 0
    end
end

# ---- Bezier tracks in the loaders and the glTF exporter --------------------

# One COLLADA <animation>: times, values (stride), interpolation names and tangent
# sources of `tstride` numbers per key.
function _bez_dae_anim(id, target, times, values, stride, interp, tin, tout, tstride)
    src(sid, nums, s) = """<source id="$sid"><float_array id="$sid-a" count="$(length(nums))">$(join(nums, ' '))</float_array><technique_common><accessor source="#$sid-a" count="$(length(nums) ÷ s)" stride="$s">$(repeat("<param type=\"float\"/>", s))</accessor></technique_common></source>"""
    names = """<source id="$id-i"><Name_array id="$id-i-a" count="$(length(interp))">$(join(interp, ' '))</Name_array><technique_common><accessor source="#$id-i-a" count="$(length(interp))" stride="1"><param name="INTERPOLATION" type="name"/></accessor></technique_common></source>"""
    return """<animation id="$id">$(src("$id-t", times, 1))$(src("$id-v", values, stride))$names$(src("$id-in", tin, tstride))$(src("$id-out", tout, tstride))
      <sampler id="$id-s"><input semantic="INPUT" source="#$id-t"/><input semantic="OUTPUT" source="#$id-v"/><input semantic="INTERPOLATION" source="#$id-i"/><input semantic="IN_TANGENT" source="#$id-in"/><input semantic="OUT_TANGENT" source="#$id-out"/></sampler>
      <channel source="#$id-s" target="$target"/></animation>"""
end

# Whole-value BEZIER translate (tangent stride 6, so 2 * 3 numbers per key), a scale
# whose keys mix BEZIER and LINEAR, a per-axis BEZIER translate and a whole-value
# BEZIER translate with one tangent number per component (stride 3).
const _BEZ_DAE = """<?xml version="1.0" encoding="utf-8"?>
<COLLADA xmlns="http://www.collada.org/2005/11/COLLADASchema" version="1.4.1">
 <asset><unit name="meter" meter="1"/><up_axis>Y_UP</up_axis></asset>
 <library_animations>
  $(_bez_dae_anim("a1", "n/location", [0, 1, 2], [0, 0, 0, 2, 1, -1, 3, 4, 0], 3, fill("BEZIER", 3),
                  [-0.3, 0, -0.3, 0, -0.3, 0, 0.6, 2.5, 0.7, 0, 0.5, -2, 1.6, 3, 1.7, 5, 1.5, 1],
                  [0.2, 1, 0.4, -1, 0.3, 0, 1.3, 1, 1.2, 2, 1.4, -1, 2.3, 3, 2.3, 4, 2.3, 0], 6))
  $(_bez_dae_anim("a2", "n/size", [0, 1, 2], [1, 1, 1, 2, 3, 1, 1, 1, 2], 3, ["BEZIER", "LINEAR", "BEZIER"],
                  [0, 1, 0, 1, 0, 1, 0.5, 3, 0.5, 4, 0.5, 1, 1.5, 1, 1.5, 1, 1.5, 2],
                  [0.5, 1, 0.5, 1, 0.5, 1, 1.5, 2, 1.5, 3, 1.5, 1, 2, 1, 2, 1, 2, 2], 6))
  $(_bez_dae_anim("a3", "m/location.X", [0, 2], [0, 4], 1, fill("BEZIER", 2), [-0.5, 0, 1.2, 4], [0.8, 0, 2.5, 4], 2))
  $(_bez_dae_anim("a4", "k/location", [0, 2], [0, 0, 0, 2, 2, 2], 3, fill("BEZIER", 2), [0, 0, 0, 2, 2, 2], [0, 0, 0, 2, 2, 2], 3))
 </library_animations>
 <library_visual_scenes><visual_scene id="vs">
   <node id="n" name="n"><translate sid="location">0 0 0</translate><scale sid="size">1 1 1</scale></node>
   <node id="m" name="m"><translate sid="location">0 1 0</translate></node>
   <node id="k" name="k"><translate sid="location">0 0 0</translate></node>
 </visual_scene></library_visual_scenes>
 <scene><instance_visual_scene url="#vs"/></scene>
</COLLADA>"""

# three.js r186 ColladaLoader in headless Chromium, AnimationMixer.setTime(t): node n's
# position and scale and node m's position (ColladaComposer.js:712-734 gives the
# whole-value translate InterpolateBezier with the tangents as track.settings,
# BezierInterpolant.js:50-75; the mixed scale and the per-axis translate are linear).
const _BEZ_DAE_THREE = [
    (0.15, [0.6705673601913227, -0.29141658924872393, -0.15605423431425355], [1.15, 1.3, 1.0], [0.3, 1.0, 0.0]),
    (0.77, [2.0840524571328407, 0.27145268617747353, -1.2741708646581704], [1.77, 2.54, 1.0], [1.54, 1.0, 0.0]),
    (1.3, [1.8095849436891704, 2.5334165034586054, -0.5894211285519448], [1.7, 2.4, 1.3], [2.6, 1.0, 0.0]),
    (1.92, [2.9739850580032283, 4.1714010324871085, 0.14011907625438574], [1.08, 1.16, 1.92], [3.84, 1.0, 0.0])]

_bez_xyz(v) = [v.x, v.y, v.z]

@testset "load_collada builds whole-value BEZIER tracks as ColladaComposer does" begin
    asset = Diff3D.parse_collada(_BEZ_DAE)
    clip = only(asset.animations)
    nodes = Dict(c.name => c for c in asset.scene.children)
    tracks = Dict((t.target.name, t.property) => t for t in clip.tracks)
    position = tracks[("n", :position)]
    @test position.interpolation === :bezier
    @test position.in_tangents == [-0.3, 0, -0.3, 0, -0.3, 0, 0.6, 2.5, 0.7, 0, 0.5, -2, 1.6, 3, 1.7, 5, 1.5, 1]
    @test position.out_tangents == [0.2, 1, 0.4, -1, 0.3, 0, 1.3, 1, 1.2, 2, 1.4, -1, 2.3, 3, 2.3, 4, 2.3, 0]
    @test tracks[("n", :scale)].interpolation === :linear
    @test tracks[("m", :position)].interpolation === :linear
    # Too few tangent numbers: three.js reads past them and samples NaN; Diff3D stays linear.
    @test tracks[("k", :position)].interpolation === :linear
    m = AnimationMixer(clip)
    for (t, position, scale, mpos) in _BEZ_DAE_THREE
        mixer_set_time!(m, t)
        # three.js keeps the keys and tangents as Float32.
        @test isapprox(_bez_xyz(nodes["n"].position), position; atol=1e-6)
        @test isapprox(_bez_xyz(nodes["n"].scale), scale; atol=1e-6)
        @test isapprox(_bez_xyz(nodes["m"].position), mpos; atol=1e-6)
    end
    mixer_set_time!(m, 1.0)
    @test _bez_xyz(nodes["k"].position) == [1.0, 1.0, 1.0]
end

# A hand-built ASCII FBX: model 1 with a translation curve node whose X and Y curves
# have the given keys and key attributes (KeyAttrFlags, KeyAttrDataFloat, KeyAttrRefCount).
function _bez_fbx(x, y)
    ticks(ts) = join((round(Int64, t * 46186158000) for t in ts), ",")
    arr(name, a) = "\t\t$name: *$(length(a)) {\n\t\t\ta: $(join(a, ","))\n\t\t}\n"
    curve(id, c) = "\tAnimationCurve: $id, \"AnimCurve::\", \"\" {\n\t\tDefault: 0\n\t\tKeyVer: 4008\n" *
        "\t\tKeyTime: *$(length(c.times)) {\n\t\t\ta: $(ticks(c.times))\n\t\t}\n" *
        arr("KeyValueFloat", c.values) * arr("KeyAttrFlags", c.flags) *
        arr("KeyAttrDataFloat", c.data) * arr("KeyAttrRefCount", c.refs) * "\t}\n"
    return Vector{UInt8}(codeunits("""; FBX 7.4.0 project file
FBXHeaderExtension:  {
	FBXHeaderVersion: 1003
	FBXVersion: 7400
}
Objects:  {
	Model: 1, "Model::Mover", "Null" {
		Version: 232
		Properties70:  {
		}
	}
	AnimationStack: 500, "AnimStack::Take 001", "" {
	}
	AnimationLayer: 501, "AnimLayer::Base", "" {
	}
	AnimationCurveNode: 100, "AnimCurveNode::T", "" {
		Properties70:  {
			P: "d|X", "Number", "", "A",0
			P: "d|Y", "Number", "", "A",0
		}
	}
$(curve(101, x))$(curve(102, y))}
Connections:  {
	C: "OO",1,0
	C: "OO",501,500
	C: "OO",100,501
	C: "OP",100,1, "Lcl Translation"
	C: "OP",101,100, "d|X"
	C: "OP",102,100, "d|Y"
}
"""))
end

# FbxAnimCurveDef flags: constant 0x2 (eConstantNext 0x100), linear 0x4, cubic 0x8,
# weighted right 0x1000000 and next-left 0x2000000; weights packed as
# right | next-left << 16 in units of 1/9999 (the FBX SDK's sWEIGHT_DIVIDER, "can be
# divided by 3 without error": 3333 | 3333 << 16 = 218434821 is 1/3 each).
const _BEZ_W = 218434821
_bez_curve(times, values, flags, data, refs) = (; times, values, flags, data, refs)

@testset "load_fbx key_interpolation=:fbx follows the FBX key flags" begin
    # X: cubic 0 -> 1 leaving with slope 2, arriving with slope -1, then linear to 0.
    # Y: cubic keys with zero slopes at 0, 0.5 and 2, so X's key at 1 cuts Y's segment.
    x = _bez_curve([0, 1, 2], [0, 1, 0], [8, 4], [2, -1, _BEZ_W, 0, 0, 0, _BEZ_W, 0], [1, 2])
    y = _bez_curve([0, 0.5, 2], [1, 3, 2], [8], [0, 0, _BEZ_W, 0], [3])
    bytes = _bez_fbx(x, y)
    # Default: linear keys, as three.js FBXLoader (which never reads the flags).
    plain = only(only(Diff3D.parse_fbx(bytes).animations).tracks)
    @test plain.interpolation === :linear && plain.times == [0, 0.5, 1, 2]
    tr = only(only(Diff3D.parse_fbx(bytes; key_interpolation=:fbx).animations).tracks)
    @test tr isa KeyframeTrack && tr.interpolation === :bezier && tr.times == [0, 0.5, 1, 2]
    # FBX cubic segments without weights are cubic Hermite curves in u = (t - t0) / dt
    # with the slopes times dt: X on [0, 1] is 2 h10(u) + h01(u) + h11(u) (with
    # h10 = u^3 - 2u^2 + u, h01 = 3u^2 - 2u^3, h11 = u^3 - u^2); Y on [0.5, 2] is
    # 3 - h01((t - 0.5) / 1.5); X on [1, 2] is linear.
    for (t, ex, ey) in ((0.25, 0.484375, 2.0), (0.5, 0.875, 3.0), (0.75, 1.078125, 3 - 2 / 27),
                        (1.0, 1.0, 3 - 7 / 27), (1.5, 0.5, 3 - 20 / 27))
        v = sample_track(tr, t)
        @test isapprox(v.x, ex; atol=1e-12) && isapprox(v.y, ey; atol=1e-12) && v.z == 0
    end
    # Weighted cubic: control points at the stored weights (right 5000/9999, next-left
    # 2500/9999: 5000 | 2500 << 16), a Bezier in (time, value) solved for the time
    # (values from a 300-step BigFloat bisection of x(s) = t).
    xw = _bez_curve([0, 1], [0, 1], [8 | 0x1000000 | 0x2000000], [2, -1, 5000 | 2500 << 16, 0], [2])
    yw = _bez_curve([0, 1], [0, 0], [4], [0, 0, _BEZ_W, 0], [2])
    w = only(only(Diff3D.parse_fbx(_bez_fbx(xw, yw); key_interpolation=:fbx).animations).tracks)
    for (t, ex) in ((0.25, 0.47357985965982896), (0.5, 0.8611874426791298), (0.75, 1.0776053353481325))
        @test isapprox(sample_track(w, t).x, ex; atol=1e-8)
    end
    # Every key constant: a :step track; an eConstantNext key holds the next key's value.
    xc = _bez_curve([0, 1, 2], [0, 1, 4], [2, 2 | 0x100], [0, 0, 0, 0, 0, 0, 0, 0], [1, 2])
    yc = _bez_curve([0, 1.5], [5, 6], [2], [0, 0, 0, 0], [2])
    c = only(only(Diff3D.parse_fbx(_bez_fbx(xc, yc); key_interpolation=:fbx).animations).tracks)
    @test c.interpolation === :step && c.times == [0, 1, 1.5, 2]
    @test [_bez_xyz(v) for v in c.values] == [[0, 5, 0], [4, 5, 0], [4, 6, 0], [4, 6, 0]]
    # Constant keys mixed with cubic ones in one track, attribute counts that do not
    # cover the keys, a key without an interpolation flag and an unknown mode raise.
    @test_throws ArgumentError Diff3D.parse_fbx(_bez_fbx(xc, y); key_interpolation=:fbx)
    @test_throws ArgumentError Diff3D.parse_fbx(_bez_fbx(_bez_curve([0, 1], [0, 1], [4], [0, 0, 0, 0], [1]), y);
                                                key_interpolation=:fbx)
    @test_throws ArgumentError Diff3D.parse_fbx(_bez_fbx(_bez_curve([0, 1], [0, 1], [1], [0, 0, 0, 0], [2]), y);
                                                key_interpolation=:fbx)
    @test_throws ArgumentError Diff3D.parse_fbx(bytes; key_interpolation=:cubic)
    # A binary file stores the packed weights as the Float32 with that bit pattern.
    @test Diff3D._fbx_key_weights(Float64(reinterpret(Float32, UInt32(5000 | 2500 << 16))), "w") ==
          (5000 / 9999, 2500 / 9999)
    @test Diff3D._fbx_key_weights(Float64(_BEZ_W), "w") == (1 / 3, 1 / 3)
end

@testset "save_gltf bezier=:resample writes Bezier tracks as sampled linear keys" begin
    mesh = Mesh(BoxGeometry(), MeshStandardMaterial())
    scene = Scene(); add!(scene, mesh)
    tr = KeyframeTrack(mesh, :position, [0.0, 0.1, 1.0], [Vec3(0.0, 0, 0), Vec3(1.0, 2, 0), Vec3(0.0, 1, 3)];
                       interpolation=:bezier,
                       in_tangents=[0, 0, 0, 0, 0, 0, 0.05, 1, 0.05, 2, 0.05, 0, 0.7, 0, 0.7, 1, 0.7, 3],
                       out_tangents=[0.03, 0.5, 0.03, 0, 0.03, 0, 0.4, 1, 0.4, 2, 0.4, 0, 1, 0, 1, 1, 1, 3])
    clip = AnimationClip("b", AbstractKeyframeTrack[tr])
    mktempdir() do dir
        path = joinpath(dir, "b.gltf")
        # three.js r186 GLTFExporter writes such a track as LINEAR with the key values only
        # (GLTFExporter.js:2352-2374); Diff3D raises by default.
        @test_throws ArgumentError save_gltf(path, scene; animations=[clip])
        @test_throws ArgumentError save_gltf(path, scene; animations=[clip], bezier=:linear)
        save_gltf(path, scene; animations=[clip], bezier=:resample)
        back = only(load_gltf_asset(path).animations)
        out = only(back.tracks)
        # ceil(0.1 * 30) = 3 and ceil(0.9 * 30) = 27 equal steps: 31 keys, the keys kept.
        @test out.interpolation === :linear && length(out.times) == 31
        @test isapprox(out.times[4], 0.1; atol=1e-7) && out.times[end] ≈ 1.0
        # Float32 accessors in the file.
        @test maximum(maximum(abs.(_bez_xyz(out.values[i]) .- _bez_xyz(sample_track(tr, out.times[i]))))
                      for i in eachindex(out.times)) < 1e-5
        glb = joinpath(dir, "b.glb")
        save_glb(glb, scene; animations=[clip], bezier=:resample)
        @test length(only(only(load_glb_asset(glb).animations).tracks).times) == 31
    end
end

# ---- The "keys" form of three.js track JSON ---------------------------------

# A clip at 4 fps whose tracks use the keys form (keys without a value are skipped,
# AnimationUtils.flattenJSON at AnimationUtils.js:99-170), and one track with both
# "times" and "keys", whose keys three.js ignores (AnimationClip.js:464).
const _KEYS_CLIP = """{"name": "k", "fps": 4, "duration": -1, "tracks": [
 {"name": "arm.position", "type": "vector", "keys": [{"time": 0}, {"time": 1, "value": [1, 2, 3]}, {"time": 2}, {"time": 4, "value": [4, 5, 6]}, {"time": 6, "value": [0, 0.5, 0.25]}]},
 {"name": ".opacity", "type": "number", "keys": [{"time": 0, "value": 0.5}, {"time": 2, "value": 1}, {"time": 3}, {"time": 8, "value": 0.25}], "interpolation": 2300},
 {"name": ".visible", "type": "bool", "keys": [{"time": 0, "value": true}, {"time": 4, "value": false}]},
 {"name": ".name", "type": "string", "keys": [{"time": 1, "value": "a"}, {"time": 5, "value": "bc"}]},
 {"name": ".quaternion", "type": "quaternion", "keys": [{"time": 0, "value": [0, 0, 0, 1]}, {"time": 4, "value": [0, 0.6, 0, 0.8]}]},
 {"name": ".scale", "type": "vector", "interpolation": 2303, "keys": [{"time": 0, "value": [1, 1, 1]}, {"time": 4, "value": [2, 3, 4]}],
  "settings": {"inTangents": [0, 1, 0, 1, 0, 1, 2, 2, 3, 3, 3, 4], "outTangents": [1, 1, 1, 1, 1, 1, 4, 2, 4, 3, 4, 4]}},
 {"name": ".position", "type": "vector", "times": [0, 4], "values": [0, 0, 0, 1, 1, 1], "keys": [{"time": 9, "value": [9, 9, 9]}]}
]}"""

# three.js r186 AnimationClip.parse of _KEYS_CLIP under node: per track its name,
# interpolation, times, values (Float32) and Bezier tangents; duration 2.
const _KEYS_THREE = [
    ("arm.position", :linear, [0.25, 1, 1.5], [1, 2, 3, 4, 5, 6, 0, 0.5, 0.25]),
    (".opacity", :step, [0, 0.5, 2], [0.5, 1, 0.25]),
    (".visible", :step, [0, 1], [true, false]),
    (".name", :step, [0.25, 1.25], ["a", "bc"]),
    (".quaternion", :slerp, [0, 1], [0, 0, 0, 1, 0, 0.6000000238418579, 0, 0.800000011920929]),
    (".scale", :bezier, [0, 1], [1, 1, 1, 2, 3, 4]),
    (".position", :linear, [0, 1], [0, 0, 0, 1, 1, 1])]

@testset "clip_from_json reads the keys form as AnimationClip.parse does" begin
    json = Diff3D._json_parse(_KEYS_CLIP)
    before = deepcopy(json)
    clip = Diff3D.clip_from_json(json)
    @test json == before          # three.js writes times and values into the JSON; Diff3D does not
    @test clip.duration == 2
    for (tr, (name, mode, times, values)) in zip(clip.tracks, _KEYS_THREE)
        @test tr.name == name && tr.interpolation === mode
        @test isapprox(tr.times, times; atol=1e-12)
        @test values isa Vector{<:Union{Bool,String}} ? tr.values == values :
              isapprox(tr.values, values; atol=1e-7)
    end
    scale = clip.tracks[6]
    @test scale.in_tangents ≈ [0, 1, 0, 1, 0, 1, 0.5, 2, 0.75, 3, 0.75, 4]
    @test scale.out_tangents ≈ [0.25, 1, 0.25, 1, 0.25, 1, 1, 2, 1, 3, 1, 4]
    # Bound against a root, as with "times" and "values".
    root = Group(); arm = Group(); arm.name = "arm"; add!(root, arm)
    bound = Diff3D.track_from_json(json["tracks"][1], root)
    @test bound.target === arm && bound.times == [1.0, 4.0, 6.0]
    track(keys) = Dict{String,Any}("name" => ".position", "type" => "vector", "keys" => keys)
    key(t, v) = Dict{String,Any}("time" => t, "value" => v)
    # Entries that are not objects are skipped, as key["value"] is undefined on them.
    @test Diff3D.track_from_json(track(Any[1, key(0.0, Any[1, 2, 3])])).times == [0.0]
    # Keys with no value at all give no keyframes; a null key, null or object values,
    # mixed array and single values, a value without a time and no keys at all raise.
    for keys in (Any[Dict{String,Any}("time" => 0.0)], Any[nothing], Any[key(0.0, nothing)],
                 Any[key(0.0, Dict{String,Any}())], Any[key(0.0, Any[1, 2, 3]), key(1.0, 4)],
                 Any[Dict{String,Any}("value" => Any[1, 2, 3])], "keys")
        @test_throws ArgumentError Diff3D.track_from_json(track(keys))
    end
    @test_throws ArgumentError Diff3D.track_from_json(Dict{String,Any}("name" => ".position", "type" => "vector"))
end

# ---- The frame on which a clamped pingpong clip finishes --------------------

# three.js r186 under node: clip time (position.x of a track x = t on [0, 1]) after each
# of 16 mixer.update(0.3) calls for a clamped pingpong clip of duration 1, by time scale
# and repetitions. The finishing step mirrors by its own loop count, the frames after it
# by the count from before the final wrap (AnimationAction.js:815-856): forward with 2
# repetitions the finishing frame shows 1, the later ones 0.
const _PP_THREE = [
    (1, 0, [0.3, 0.6, 0.9, 0, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1]),
    (1, 1, [0.3, 0.6, 0.9, 0, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1]),
    (1, 2, [0.3, 0.6, 0.9, 0.8, 0.5, 0.2, 1, 0, 0, 0, 0, 0, 0, 0, 0, 0]),
    (1, 3, [0.3, 0.6, 0.9, 0.8, 0.5, 0.2, 0.1, 0.4, 0.7, 1, 0, 1, 1, 1, 1, 1]),
    (-1, 0, zeros(16)),
    (-1, 1, [0.7, 0.4, 0.1, 1, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0]),
    (-1, 2, [0.7, 0.4, 0.1, 0.2, 0.5, 0.8, 0, 1, 1, 1, 1, 1, 1, 1, 1, 1]),
    (-1, 3, [0.7, 0.4, 0.1, 0.2, 0.5, 0.8, 0.9, 0.6, 0.3, 0, 1, 0, 0, 0, 0, 0])]

# Frame times as the player accumulates them, and its clip time with the previous frame.
function _pp_times(sign, reps; previous=true)
    x = 0.0
    out = Float64[]
    for _ in 1:16
        prev = x
        x += sign * 0.3
        push!(out, Diff3D._animation_loop_time(x, 1.0, :pingpong, reps, true;
                                               previous=previous ? prev : nothing))
    end
    return out
end

function _pp_page(dir, name, clip)
    mesh = Mesh(BoxGeometry(), MeshBasicMaterial())
    scene = Scene(); add!(scene, mesh)
    path = joinpath(dir, name * ".html")
    save_webgl_html(path, [WebGLExportCase(name, name, "", scene;
                                           camera=PerspectiveCamera(fov=0.9, aspect=1.0, near=0.1, far=100.0),
                                           animations=[clip(mesh)])]; chrome=false)
    return read(path, String)
end

function _pp_viewer_function(html, name)
    lines = split(html, '\n')
    k = findfirst(line -> startswith(line, "  function $name("), lines)
    k === nothing && error("viewer function $name not found")
    return String(lines[k])
end

@testset "clamped pingpong clips show three.js's key on their finishing frame" begin
    for (sign, reps, expected) in _PP_THREE
        @test isapprox(_pp_times(sign, reps), expected; atol=1e-6)
    end
    # Without the previous frame every finished frame is a later one (the rule before).
    without = _pp_times(1, 2; previous=false)
    @test without[7] == 0.0 && without[8:end] == zeros(9)
    mktempdir() do dir
        track(m) = AbstractKeyframeTrack[KeyframeTrack(m, :position, [0.0, 1.0], [Vec3(0.0, 0, 0), Vec3(1.0, 0, 0)])]
        html = _pp_page(dir, "pp", m -> AnimationClip("pp", track(m); loop=:pingpong, repetitions=2,
                                                      clamp_when_finished=true))
        @test occursin("const ct=clipTime(clip,t,prevT),", html)
        # Pages without a clamped pingpong clip of finite repetitions keep the player as it was.
        for kw in ((loop=:pingpong, repetitions=-1, clamp_when_finished=true),
                   (loop=:pingpong, repetitions=2, clamp_when_finished=false),
                   (loop=:repeat, repetitions=2, clamp_when_finished=true))
            @test !occursin("clipFinished", _pp_page(dir, "other", m -> AnimationClip("c", track(m); kw...)))
        end
        node = Sys.which("node")
        if node !== nothing
            # The page's clipTime, fed the frame times it accumulates, gives Julia's times.
            js = joinpath(dir, "pp.js")
            calls = join(("(()=>{ const c={duration:1,loop:\"pingpong\",repetitions:$reps,clampWhenFinished:true,timeScale:$sign}; " *
                          "const r=[]; let x=0; for(let k=0;k<16;k++){ const p=x; x+=0.3; r.push(clipTime(c,x,p)); } return r; })()"
                          for (sign, reps, _) in _PP_THREE), ",")
            write(js, _pp_viewer_function(html, "clipFinished") * "\n" * _pp_viewer_function(html, "clipTime") *
                      "\nconsole.log(JSON.stringify([$calls]));")
            values = Diff3D._json_parse(read(`$node $js`, String))
            @test [Float64.(v) for v in values] == [_pp_times(sign, reps) for (sign, reps, _) in _PP_THREE]
        end
    end
end

# ---- Review: findNode order, special names, morph and quaternion rules, groups -----

# A second oracle (three.js r186 under node, PropertyBinding.bind and AnimationMixer,
# AnimationObjectGroup): root "R" with a child also called "R", a "T" deep under "A"
# before a "T" at the top (findNode's depth-first walk, PropertyBinding.js:266-321), a
# node "-1" (only the number -1 is special) and one called "my.node", a two-key-dup
# morph mesh whose target "1" is morph target 3 (morphTargetDictionary before the
# numeric reading, PropertyBinding.js:690-704), a skinned mesh whose bones are not all in
# its subtree, with a bone called "0" and a non-bone child called "b1" before them
# (skeleton bones first only for a skinned root, PropertyBinding.js:274-284), and
# a group played by two actions with members added, removed and uncached while they
# play (AnimationObjectGroup.js add/remove/uncache, stats). Per scene: the clip as
# AnimationClip.toJSON wrote it, each track name and the targetObject three.js binds
# (null: _getValue_unavailable), and the poses after the 4th and 7th mixer.update.
#
const _RV_THREE_JSON = string(
    raw"{\"scene\":{\"clip\":{\"name\":\"c\",\"duration\":2.5,\"tracks\":[{\"name\":\"T.position\",\"times\":[0,1,2.5],\"values\":[0,0.25,",
    raw"0.5,0.375,0.625,0.875,0.75,0,0.25],\"type\":\"vector\"},{\"name\":\"X.scale\",\"times\":[0,1,2.5],\"values\":[0.0625,0.312",
    raw"5,0.5625,0.4375,0.6875,0.9375,0.8125,0.0625,0.3125],\"type\":\"vector\"},{\"name\":\"R.position\",\"times\":[0,1,2.5],\"v",
    raw"alues\":[0.125,0.375,0.625,0.5,0.75,0,0.875,0.125,0.375],\"type\":\"vector\"},{\"name\":\".scale\",\"times\":[0,1,2.5],\"v",
    raw"alues\":[0.1875,0.4375,0.6875,0.5625,0.8125,0.0625,0.9375,0.1875,0.4375],\"type\":\"vector\"},{\"name\":\"-1.position\"",
    raw",\"times\":[0,1,2.5],\"values\":[0.25,0.5,0.75,0.625,0.875,0.125,0,0.25,0.5],\"type\":\"vector\"},{\"name\":\"my.node.pos",
    raw"ition\",\"times\":[0,1,2.5],\"values\":[0.3125,0.5625,0.8125,0.6875,0.9375,0.1875,0.0625,0.3125,0.5625],\"type\":\"vec",
    raw"tor\"},{\"name\":\"box.material.opacity\",\"times\":[0,1,2.5],\"values\":[0.375,0.75,0.125],\"type\":\"number\"},{\"name\":\"b",
    raw"ox.material.color\",\"times\":[0,1,2.5],\"values\":[0.4375,0.6875,0.9375,0.8125,0.0625,0.3125,0.1875,0.4375,0.6875]",
    raw",\"type\":\"color\"},{\"name\":\"box.map.offset\",\"times\":[0,1,2.5],\"values\":[0.5,0.75,0.875,0.125,0.25,0.5],\"type\":\"v",
    raw"ector\"},{\"name\":\"box.map.rotation\",\"times\":[0,1,2.5],\"values\":[0.5625,0.9375,0.3125],\"type\":\"number\"},{\"name\":",
    raw"\"box.map.repeat[x]\",\"times\":[0,1,2.5],\"values\":[0.625,0,0.375],\"type\":\"number\"},{\"name\":\"multi.material[0].opa",
    raw"city\",\"times\":[0,1,2.5],\"values\":[0.6875,0.0625,0.4375],\"type\":\"number\"},{\"name\":\"multi.material[2].color\",\"ti",
    raw"mes\":[0,1,2.5],\"values\":[0.75,0,0.25,0.125,0.375,0.625,0.5,0.75,0],\"type\":\"color\"},{\"name\":\"multi.material[1].",
    raw"color[g]\",\"times\":[0,1,2.5],\"values\":[0.8125,0.1875,0.5625],\"type\":\"number\"},{\"name\":\"face.morphTargetInfluenc",
    raw"es[a]\",\"times\":[0,1,2.5],\"values\":[0.875,0.25,0.625],\"type\":\"number\"},{\"name\":\"face.morphTargetInfluences[1]\",",
    raw"\"times\":[0,1,2.5],\"values\":[0.9375,0.3125,0.6875],\"type\":\"number\"},{\"name\":\"face.morphTargetInfluences[0]\",\"ti",
    raw"mes\":[0,1,2.5],\"values\":[0,0.375,0.75],\"type\":\"number\"},{\"name\":\"skin.bones[b1].position\",\"times\":[0,1,2.5],\"v",
    raw"alues\":[0.0625,0.3125,0.5625,0.4375,0.6875,0.9375,0.8125,0.0625,0.3125],\"type\":\"vector\"},{\"name\":\"skin.bones[0",
    raw"].quaternion\",\"times\":[0,1,2.5],\"values\":[0.20327128469944,0.27102839946746826,0.4517139792442322,0.8253356218",
    raw"338013,0.24538995325565338,0.32718661427497864,0.5453110337257385,0.7316888570785522,0.2819976806640625,0.3759",
    raw"969174861908,0.6266615390777588,0.6216099858283997],\"type\":\"quaternion\"},{\"name\":\"skin.bones[1].scale\",\"times\"",
    raw":[0,1,2.5],\"values\":[0.1875,0.4375,0.6875,0.5625,0.8125,0.0625,0.9375,0.1875,0.4375],\"type\":\"vector\"},{\"name\":",
    raw"\"b1.rotation[z]\",\"times\":[0,1,2.5],\"values\":[0.25,0.625,0],\"type\":\"number\"},{\"name\":\"A.children[1].position\",\"",
    raw"times\":[0,1,2.5],\"values\":[0.3125,0.5625,0.8125,0.6875,0.9375,0.1875,0.0625,0.3125,0.5625],\"type\":\"vector\"},{\"",
    raw"name\":\"box.visible\",\"times\":[0,1,2.5],\"values\":[true,false,true],\"type\":\"bool\"},{\"name\":\"nobody.position\",\"tim",
    raw"es\":[0,1,2.5],\"values\":[0.4375,0.6875,0.9375,0.8125,0.0625,0.3125,0.1875,0.4375,0.6875],\"type\":\"vector\"},{\"nam",
    raw"e\":\"box.opacity\",\"times\":[0,1,2.5],\"values\":[0.5,0.875,0.25],\"type\":\"number\"},{\"name\":\"A.material.opacity\",\"ti",
    raw"mes\":[0,1,2.5],\"values\":[0.5625,0.9375,0.3125],\"type\":\"number\"},{\"name\":\"box.material[0].opacity\",\"times\":[0,1",
    raw",2.5],\"values\":[0.625,0,0.375],\"type\":\"number\"},{\"name\":\"multi.material[3].opacity\",\"times\":[0,1,2.5],\"values\"",
    raw":[0.6875,0.0625,0.4375],\"type\":\"number\"},{\"name\":\"multi.material.opacity\",\"times\":[0,1,2.5],\"values\":[0.75,0.1",
    raw"25,0.5],\"type\":\"number\"},{\"name\":\"A.bones[b1].position\",\"times\":[0,1,2.5],\"values\":[0.8125,0.0625,0.3125,0.187",
    raw"5,0.4375,0.6875,0.5625,0.8125,0.0625],\"type\":\"vector\"},{\"name\":\"skin.bones[zz].position\",\"times\":[0,1,2.5],\"va",
    raw"lues\":[0.875,0.125,0.375,0.25,0.5,0.75,0.625,0.875,0.125],\"type\":\"vector\"},{\"name\":\"multi.map.offset\",\"times\":",
    raw"[0,1,2.5],\"values\":[0.9375,0.1875,0.3125,0.5625,0.6875,0.9375],\"type\":\"vector\"},{\"name\":\"box.position[0]\",\"tim",
    raw"es\":[0,1,2.5],\"values\":[0,0.375,0.75],\"type\":\"number\"},{\"name\":\"face.morphTargetInfluences[zz]\",\"times\":[0,1,2",
    raw".5],\"values\":[0.0625,0.4375,0.8125],\"type\":\"number\"},{\"name\":\"box.materials[0].opacity\",\"times\":[0,1,2.5],\"val",
    raw"ues\":[0.125,0.5,0.875],\"type\":\"number\"},{\"name\":\"box.material.nothing\",\"times\":[0,1,2.5],\"values\":[0.1875,0.56",
    raw"25,0.9375],\"type\":\"number\"},{\"name\":\"R.morphTargetInfluences[a]\",\"times\":[0,1,2.5],\"values\":[0.25,0.625,0],\"ty",
    raw"pe\":\"number\"},{\"name\":\"A.morphTargetInfluences\",\"times\":[0,1,2.5],\"values\":[0.3125,0.5625,0.8125,0.0625,0.6875",
    raw",0.9375,0.1875,0.4375,0.0625,0.3125,0.5625,0.8125],\"type\":\"number\"},{\"name\":\"box.children[0].position\",\"times\"",
    raw":[0,1,2.5],\"values\":[0.375,0.625,0.875,0.75,0,0.25,0.125,0.375,0.625],\"type\":\"vector\"},{\"name\":\"skin.bones[3].",
    raw"position\",\"times\":[0,1,2.5],\"values\":[0.4375,0.6875,0.9375,0.8125,0.0625,0.3125,0.1875,0.4375,0.6875],\"type\":\"",
    raw"vector\"},{\"name\":\"skin.bones[01].position\",\"times\":[0,1,2.5],\"values\":[0.5,0.75,0,0.875,0.125,0.375,0.25,0.5,0",
    raw".75],\"type\":\"vector\"}]},\"resolution\":[[\"T.position\",\"obj:T1\"],[\"X.scale\",\"obj:X1\"],[\"R.position\",\"obj:root\"],[",
    raw"\".scale\",\"obj:root\"],[\"-1.position\",\"obj:neg\"],[\"my.node.position\",\"obj:dotted\"],[\"box.material.opacity\",\"mat:",
    raw"boxMat\"],[\"box.material.color\",\"mat:boxMat\"],[\"box.map.offset\",\"tex:boxMap\"],[\"box.map.rotation\",\"tex:boxMap\"]",
    raw",[\"box.map.repeat[x]\",\"tex:boxMap\"],[\"multi.material[0].opacity\",\"mat:multi0\"],[\"multi.material[2].color\",\"mat",
    raw":multi2\"],[\"multi.material[1].color[g]\",\"mat:multi1\"],[\"face.morphTargetInfluences[a]\",\"obj:face\"],[\"face.morp",
    raw"hTargetInfluences[1]\",\"obj:face\"],[\"face.morphTargetInfluences[0]\",\"obj:face\"],[\"skin.bones[b1].position\",\"obj",
    raw":b1\"],[\"skin.bones[0].quaternion\",\"obj:b2\"],[\"skin.bones[1].scale\",\"obj:b1\"],[\"b1.rotation[z]\",\"obj:fakeB1\"],[",
    raw"\"A.children[1].position\",\"obj:X1\"],[\"box.visible\",\"obj:box\"],[\"nobody.position\",null],[\"box.opacity\",null],[\"A",
    raw".material.opacity\",null],[\"box.material[0].opacity\",null],[\"multi.material[3].opacity\",null],[\"multi.material.",
    raw"opacity\",null],[\"A.bones[b1].position\",null],[\"skin.bones[zz].position\",null],[\"multi.map.offset\",null],[\"box.",
    raw"position[0]\",\"obj:box\"],[\"face.morphTargetInfluences[zz]\",\"obj:face\"],[\"box.materials[0].opacity\",null],[\"box.",
    raw"material.nothing\",null],[\"R.morphTargetInfluences[a]\",null],[\"A.morphTargetInfluences\",null],[\"box.children[0]",
    raw".position\",null],[\"skin.bones[3].position\",null],[\"skin.bones[01].position\",null]],\"dts\":[0,0.3,0.45,0.6,0.25,",
    raw"0.9,0.17],\"steps\":[4,7],\"poses\":[{\"objs\":{\"root\":{\"position\":[0.5875,0.6041666666666666,0.08750000000000002],\"",
    raw"quaternion\":[0,0,0,1],\"scale\":[0.65,0.6666666666666665,0.15000000000000002],\"visible\":true,\"morph\":null},\"A\":{",
    raw"\"position\":[0,0,0],\"quaternion\":[0,0,0,1],\"scale\":[1,1,1],\"visible\":true,\"morph\":null},\"B\":{\"position\":[0,0,0]",
    raw",\"quaternion\":[0,0,0,1],\"scale\":[1,1,1],\"visible\":true,\"morph\":null},\"T1\":{\"position\":[0.4625,0.47916666666666",
    raw"663,0.7291666666666666],\"quaternion\":[0,0,0,1],\"scale\":[1,1,1],\"visible\":true,\"morph\":null},\"X1\":{\"position\":[",
    raw"0.5416666666666667,0.7916666666666667,0.275],\"quaternion\":[0,0,0,1],\"scale\":[0.525,0.5416666666666667,0.791666",
    raw"6666666667],\"visible\":true,\"morph\":null},\"T2\":{\"position\":[0,0,0],\"quaternion\":[0,0,0,1],\"scale\":[1,1,1],\"visi",
    raw"ble\":true,\"morph\":null},\"Rdup\":{\"position\":[0,0,0],\"quaternion\":[0,0,0,1],\"scale\":[1,1,1],\"visible\":true,\"morp",
    raw"h\":null},\"neg\":{\"position\":[0.47916666666666663,0.7291666666666666,0.21250000000000002],\"quaternion\":[0,0,0,1]",
    raw",\"scale\":[1,1,1],\"visible\":true,\"morph\":null},\"dotted\":{\"position\":[0.5416666666666667,0.7916666666666667,0.27",
    raw"5],\"quaternion\":[0,0,0,1],\"scale\":[1,1,1],\"visible\":true,\"morph\":null},\"box\":{\"position\":[0,0,0],\"quaternion\":",
    raw"[0,0,0,1],\"scale\":[1,1,1],\"visible\":false,\"morph\":null},\"multi\":{\"position\":[0,0,0],\"quaternion\":[0,0,0,1],\"sc",
    raw"ale\":[1,1,1],\"visible\":true,\"morph\":null},\"face\":{\"position\":[0,0,0],\"quaternion\":[0,0,0,1],\"scale\":[1,1,1],\"v",
    raw"isible\":true,\"morph\":[0.4625,0,0.3375,0.4]},\"skin\":{\"position\":[0,0,0],\"quaternion\":[0,0,0,1],\"scale\":[1,1,1],",
    raw"\"visible\":true,\"morph\":null},\"fakeB1\":{\"position\":[0,0,0],\"quaternion\":[0,0,0.23729788164874874,0.971436933292",
    raw"6438],\"scale\":[1,1,1],\"visible\":true,\"morph\":null},\"b0\":{\"position\":[0,0,0],\"quaternion\":[0,0,0,1],\"scale\":[1,",
    raw"1,1],\"visible\":true,\"morph\":null},\"b1\":{\"position\":[0.525,0.5416666666666667,0.7916666666666667],\"quaternion\":",
    raw"[0,0,0,1],\"scale\":[0.65,0.6666666666666665,0.15000000000000002],\"visible\":true,\"morph\":null},\"b2\":{\"position\":",
    raw"[0,0,0],\"quaternion\":[0.25445706192978174,0.3392760925271864,0.5654601641661214,0.7073882605198962],\"scale\":[1",
    raw",1,1],\"visible\":true,\"morph\":null}},\"mats\":{\"boxMat\":{\"opacity\":0.6041666666666666,\"color\":[0.6666666666666665",
    raw",0.15000000000000002,0.4]},\"multi0\":{\"opacity\":0.15000000000000002,\"color\":[1,0,0]},\"multi1\":{\"opacity\":1,\"col",
    raw"or\":[0,0.275,0]},\"multi2\":{\"opacity\":1,\"color\":[0.21250000000000002,0.4625,0.47916666666666663]},\"faceMat\":{\"o",
    raw"pacity\":1,\"color\":[1,1,1]},\"skinMat\":{\"opacity\":1,\"color\":[1,1,1]}},\"texs\":{\"boxMap\":{\"offset\":[0.729166666666",
    raw"6666,0.21250000000000002],\"repeat\":[0.08750000000000002,1],\"rotation\":0.7916666666666667}}},{\"objs\":{\"root\":{\"",
    raw"position\":[0.18875,0.43875,0.5187499999999999],\"quaternion\":[0,0,0,1],\"scale\":[0.25125,0.50125,0.5812499999999",
    raw"999],\"visible\":true,\"morph\":null},\"A\":{\"position\":[0,0,0],\"quaternion\":[0,0,0,1],\"scale\":[1,1,1],\"visible\":tru",
    raw"e,\"morph\":null},\"B\":{\"position\":[0,0,0],\"quaternion\":[0,0,0,1],\"scale\":[1,1,1],\"visible\":true,\"morph\":null},\"T",
    raw"1\":{\"position\":[0.06375,0.31375,0.56375],\"quaternion\":[0,0,0,1],\"scale\":[1,1,1],\"visible\":true,\"morph\":null},\"",
    raw"X1\":{\"position\":[0.37625,0.62625,0.7062499999999999],\"quaternion\":[0,0,0,1],\"scale\":[0.12625,0.37625,0.62625],",
    raw"\"visible\":true,\"morph\":null},\"T2\":{\"position\":[0,0,0],\"quaternion\":[0,0,0,1],\"scale\":[1,1,1],\"visible\":true,\"m",
    raw"orph\":null},\"Rdup\":{\"position\":[0,0,0],\"quaternion\":[0,0,0,1],\"scale\":[1,1,1],\"visible\":true,\"morph\":null},\"ne",
    raw"g\":{\"position\":[0.31375,0.56375,0.6437499999999999],\"quaternion\":[0,0,0,1],\"scale\":[1,1,1],\"visible\":true,\"mor",
    raw"ph\":null},\"dotted\":{\"position\":[0.37625,0.62625,0.7062499999999999],\"quaternion\":[0,0,0,1],\"scale\":[1,1,1],\"vi",
    raw"sible\":true,\"morph\":null},\"box\":{\"position\":[0,0,0],\"quaternion\":[0,0,0,1],\"scale\":[1,1,1],\"visible\":true,\"mor",
    raw"ph\":null},\"multi\":{\"position\":[0,0,0],\"quaternion\":[0,0,0,1],\"scale\":[1,1,1],\"visible\":true,\"morph\":null},\"fac",
    raw"e\":{\"position\":[0,0,0],\"quaternion\":[0,0,0,1],\"scale\":[1,1,1],\"visible\":true,\"morph\":[0.06375,0,0.768749999999",
    raw"9999,0.8312499999999999]},\"skin\":{\"position\":[0,0,0],\"quaternion\":[0,0,0,1],\"scale\":[1,1,1],\"visible\":true,\"mo",
    raw"rph\":null},\"fakeB1\":{\"position\":[0,0,0],\"quaternion\":[0,0,0.15623234845469464,0.9877203315191658],\"scale\":[1,1",
    raw",1],\"visible\":true,\"morph\":null},\"b0\":{\"position\":[0,0,0],\"quaternion\":[0,0,0,1],\"scale\":[1,1,1],\"visible\":tru",
    raw"e,\"morph\":null},\"b1\":{\"position\":[0.12625,0.37625,0.62625],\"quaternion\":[0,0,0,1],\"scale\":[0.25125,0.50125,0.5",
    raw"812499999999999],\"visible\":true,\"morph\":null},\"b2\":{\"position\":[0,0,0],\"quaternion\":[0.21078096008381828,0.281",
    raw"04129831661434,0.4684021490460957,0.810670471869021],\"scale\":[1,1,1],\"visible\":true,\"morph\":null}},\"mats\":{\"bo",
    raw"xMat\":{\"opacity\":0.43875,\"color\":[0.50125,0.5812499999999999,0.8312499999999999]},\"multi0\":{\"opacity\":0.581249",
    raw"9999999999,\"color\":[1,0,0]},\"multi1\":{\"opacity\":1,\"color\":[0,0.7062499999999999,0]},\"multi2\":{\"opacity\":1,\"col",
    raw"or\":[0.6437499999999999,0.06375,0.31375]},\"faceMat\":{\"opacity\":1,\"color\":[1,1,1]},\"skinMat\":{\"opacity\":1,\"colo",
    raw"r\":[1,1,1]}},\"texs\":{\"boxMap\":{\"offset\":[0.56375,0.6437499999999999],\"repeat\":[0.5187499999999999,1],\"rotation",
    raw"\":0.62625}}}]},\"skinroot\":{\"clip\":{\"name\":\"c\",\"duration\":2.5,\"tracks\":[{\"name\":\"b1.position\",\"times\":[0,1,2.5]",
    raw",\"values\":[0,0.25,0.5,0.375,0.625,0.875,0.75,0,0.25],\"type\":\"vector\"},{\"name\":\"0.quaternion\",\"times\":[0,1,2.5]",
    raw",\"values\":[0.06267893314361572,0.0835719034075737,0.13928650319576263,0.9847265481948853,0.11495116353034973,0",
    raw".1532682180404663,0.25544703006744385,0.9476507306098938,0.1646418422460556,0.21952246129512787,0.365870743989",
    raw"94446,0.8892927169799805],\"type\":\"quaternion\"},{\"name\":\".bones[b1].scale\",\"times\":[0,1,2.5],\"values\":[0.125,0.",
    raw"375,0.625,0.5,0.75,0,0.875,0.125,0.375],\"type\":\"vector\"},{\"name\":\"skin.position\",\"times\":[0,1,2.5],\"values\":[0",
    raw".1875,0.4375,0.6875,0.5625,0.8125,0.0625,0.9375,0.1875,0.4375],\"type\":\"vector\"},{\"name\":\"b0.scale\",\"times\":[0,",
    raw"1,2.5],\"values\":[0.25,0.5,0.75,0.625,0.875,0.125,0,0.25,0.5],\"type\":\"vector\"},{\"name\":\".bones[2].position\",\"ti",
    raw"mes\":[0,1,2.5],\"values\":[0.3125,0.5625,0.8125,0.6875,0.9375,0.1875,0.0625,0.3125,0.5625],\"type\":\"vector\"},{\"na",
    raw"me\":\"fakeB1.position\",\"times\":[0,1,2.5],\"values\":[0.375,0.625,0.875,0.75,0,0.25,0.125,0.375,0.625],\"type\":\"vec",
    raw"tor\"},{\"name\":\"R.position\",\"times\":[0,1,2.5],\"values\":[0.4375,0.6875,0.9375,0.8125,0.0625,0.3125,0.1875,0.4375",
    raw",0.6875],\"type\":\"vector\"}]},\"resolution\":[[\"b1.position\",\"obj:b1\"],[\"0.quaternion\",\"obj:b2\"],[\".bones[b1].scal",
    raw"e\",\"obj:b1\"],[\"skin.position\",\"obj:skin\"],[\"b0.scale\",\"obj:b0\"],[\".bones[2].position\",\"obj:b2\"],[\"fakeB1.posit",
    raw"ion\",null],[\"R.position\",null]],\"dts\":[0,0.3,0.45,0.6,0.25,0.9,0.17],\"steps\":[4,7],\"poses\":[{\"objs\":{\"root\":{\"",
    raw"position\":[0,0,0],\"quaternion\":[0,0,0,1],\"scale\":[1,1,1],\"visible\":true,\"morph\":null},\"A\":{\"position\":[0,0,0],",
    raw"\"quaternion\":[0,0,0,1],\"scale\":[1,1,1],\"visible\":true,\"morph\":null},\"B\":{\"position\":[0,0,0],\"quaternion\":[0,0,",
    raw"0,1],\"scale\":[1,1,1],\"visible\":true,\"morph\":null},\"T1\":{\"position\":[0,0,0],\"quaternion\":[0,0,0,1],\"scale\":[1,1",
    raw",1],\"visible\":true,\"morph\":null},\"X1\":{\"position\":[0,0,0],\"quaternion\":[0,0,0,1],\"scale\":[1,1,1],\"visible\":tru",
    raw"e,\"morph\":null},\"T2\":{\"position\":[0,0,0],\"quaternion\":[0,0,0,1],\"scale\":[1,1,1],\"visible\":true,\"morph\":null},\"",
    raw"Rdup\":{\"position\":[0,0,0],\"quaternion\":[0,0,0,1],\"scale\":[1,1,1],\"visible\":true,\"morph\":null},\"neg\":{\"position",
    raw"\":[0,0,0],\"quaternion\":[0,0,0,1],\"scale\":[1,1,1],\"visible\":true,\"morph\":null},\"dotted\":{\"position\":[0,0,0],\"qu",
    raw"aternion\":[0,0,0,1],\"scale\":[1,1,1],\"visible\":true,\"morph\":null},\"box\":{\"position\":[0,0,0],\"quaternion\":[0,0,0",
    raw",1],\"scale\":[1,1,1],\"visible\":true,\"morph\":null},\"multi\":{\"position\":[0,0,0],\"quaternion\":[0,0,0,1],\"scale\":[1",
    raw",1,1],\"visible\":true,\"morph\":null},\"face\":{\"position\":[0,0,0],\"quaternion\":[0,0,0,1],\"scale\":[1,1,1],\"visible\"",
    raw":true,\"morph\":[0,0,0,0]},\"skin\":{\"position\":[0.65,0.6666666666666665,0.15000000000000002],\"quaternion\":[0,0,0,",
    raw"1],\"scale\":[1,1,1],\"visible\":true,\"morph\":null},\"fakeB1\":{\"position\":[0,0,0],\"quaternion\":[0,0,0,1],\"scale\":[1",
    raw",1,1],\"visible\":true,\"morph\":null},\"b0\":{\"position\":[0,0,0],\"quaternion\":[0,0,0,1],\"scale\":[0.4791666666666666",
    raw"3,0.7291666666666666,0.21250000000000002],\"visible\":true,\"morph\":null},\"b1\":{\"position\":[0.4625,0.479166666666",
    raw"66663,0.7291666666666666],\"quaternion\":[0,0,0,1],\"scale\":[0.5875,0.6041666666666666,0.08750000000000002],\"visi",
    raw"ble\":true,\"morph\":null},\"b2\":{\"position\":[0.5416666666666667,0.7916666666666667,0.275],\"quaternion\":[0.1268187",
    raw"2480635453,0.16909163423823867,0.28181938458156786,0.9358968261831322],\"scale\":[1,1,1],\"visible\":true,\"morph\":",
    raw"null}},\"mats\":{\"boxMat\":{\"opacity\":1,\"color\":[1,1,1]},\"multi0\":{\"opacity\":1,\"color\":[1,0,0]},\"multi1\":{\"opacit",
    raw"y\":1,\"color\":[0,1,0]},\"multi2\":{\"opacity\":1,\"color\":[0,0,1]},\"faceMat\":{\"opacity\":1,\"color\":[1,1,1]},\"skinMat\"",
    raw":{\"opacity\":1,\"color\":[1,1,1]}},\"texs\":{\"boxMap\":{\"offset\":[0.125,0.25],\"repeat\":[1,1],\"rotation\":0}}},{\"objs\"",
    raw":{\"root\":{\"position\":[0,0,0],\"quaternion\":[0,0,0,1],\"scale\":[1,1,1],\"visible\":true,\"morph\":null},\"A\":{\"positio",
    raw"n\":[0,0,0],\"quaternion\":[0,0,0,1],\"scale\":[1,1,1],\"visible\":true,\"morph\":null},\"B\":{\"position\":[0,0,0],\"quater",
    raw"nion\":[0,0,0,1],\"scale\":[1,1,1],\"visible\":true,\"morph\":null},\"T1\":{\"position\":[0,0,0],\"quaternion\":[0,0,0,1],\"",
    raw"scale\":[1,1,1],\"visible\":true,\"morph\":null},\"X1\":{\"position\":[0,0,0],\"quaternion\":[0,0,0,1],\"scale\":[1,1,1],\"v",
    raw"isible\":true,\"morph\":null},\"T2\":{\"position\":[0,0,0],\"quaternion\":[0,0,0,1],\"scale\":[1,1,1],\"visible\":true,\"mor",
    raw"ph\":null},\"Rdup\":{\"position\":[0,0,0],\"quaternion\":[0,0,0,1],\"scale\":[1,1,1],\"visible\":true,\"morph\":null},\"neg\"",
    raw":{\"position\":[0,0,0],\"quaternion\":[0,0,0,1],\"scale\":[1,1,1],\"visible\":true,\"morph\":null},\"dotted\":{\"position\":",
    raw"[0,0,0],\"quaternion\":[0,0,0,1],\"scale\":[1,1,1],\"visible\":true,\"morph\":null},\"box\":{\"position\":[0,0,0],\"quatern",
    raw"ion\":[0,0,0,1],\"scale\":[1,1,1],\"visible\":true,\"morph\":null},\"multi\":{\"position\":[0,0,0],\"quaternion\":[0,0,0,1]",
    raw",\"scale\":[1,1,1],\"visible\":true,\"morph\":null},\"face\":{\"position\":[0,0,0],\"quaternion\":[0,0,0,1],\"scale\":[1,1,1",
    raw"],\"visible\":true,\"morph\":[0,0,0,0]},\"skin\":{\"position\":[0.25125,0.50125,0.5812499999999999],\"quaternion\":[0,0,",
    raw"0,1],\"scale\":[1,1,1],\"visible\":true,\"morph\":null},\"fakeB1\":{\"position\":[0,0,0],\"quaternion\":[0,0,0,1],\"scale\":",
    raw"[1,1,1],\"visible\":true,\"morph\":null},\"b0\":{\"position\":[0,0,0],\"quaternion\":[0,0,0,1],\"scale\":[0.31375,0.56375,",
    raw"0.6437499999999999],\"visible\":true,\"morph\":null},\"b1\":{\"position\":[0.06375,0.31375,0.56375],\"quaternion\":[0,0,",
    raw"0,1],\"scale\":[0.18875,0.43875,0.5187499999999999],\"visible\":true,\"morph\":null},\"b2\":{\"position\":[0.37625,0.626",
    raw"25,0.7062499999999999],\"quaternion\":[0.07169736509282487,0.09559648059922353,0.159327465601636,0.9799671275215",
    raw"52],\"scale\":[1,1,1],\"visible\":true,\"morph\":null}},\"mats\":{\"boxMat\":{\"opacity\":1,\"color\":[1,1,1]},\"multi0\":{\"op",
    raw"acity\":1,\"color\":[1,0,0]},\"multi1\":{\"opacity\":1,\"color\":[0,1,0]},\"multi2\":{\"opacity\":1,\"color\":[0,0,1]},\"faceM",
    raw"at\":{\"opacity\":1,\"color\":[1,1,1]},\"skinMat\":{\"opacity\":1,\"color\":[1,1,1]}},\"texs\":{\"boxMap\":{\"offset\":[0.125,0",
    raw".25],\"repeat\":[1,1],\"rotation\":0}}}]},\"group\":{\"clip\":{\"name\":\"c\",\"duration\":2,\"tracks\":[{\"name\":\".position\",\"",
    raw"times\":[0,0.699999988079071,2],\"values\":[0,0,0,1,2,3,-1,0.5,4],\"type\":\"vector\"},{\"name\":\"arm.scale\",\"times\":[0",
    raw",2],\"values\":[1,1,1,3,0.5,2],\"type\":\"vector\"},{\"name\":\".quaternion\",\"times\":[0,2],\"values\":[0,0,0,1,0,0.564642",
    raw"4889564514,0,0.8253356218338013],\"type\":\"quaternion\"}]},\"clip2\":{\"name\":\"c2\",\"duration\":1.5,\"tracks\":[{\"name\":",
    raw"\".position\",\"times\":[0,1.5],\"values\":[5,5,5,6,4,2],\"type\":\"vector\"}]},\"steps\":[{\"step\":[\"play_a\"],\"pose\":[{\"p\"",
    raw":[0,0,0],\"q\":[0,0,0,1],\"s\":[1,1,1]},{\"p\":[1,-1,2],\"q\":[0,0,0,1],\"s\":[2,1,1]},{\"p\":[2,-2,4],\"q\":[0,0,0,1],\"s\":[",
    raw"3,1,1]},{\"p\":[3,-3,6],\"q\":[0,0,0,1],\"s\":[4,1,1]},{\"p\":[4,-4,8],\"q\":[0,0,0,1],\"s\":[5,1,1]}],\"stats\":{\"total\":2,",
    raw"\"inUse\":2,\"bpo\":3,\"order\":[\"m0\",\"m1\"],\"cached\":0,\"mixer\":{\"actionsTotal\":2,\"actionsInUse\":1,\"bindingsTotal\":3,",
    raw"\"bindingsInUse\":3}}},{\"step\":[\"update\",0.3],\"pose\":[{\"p\":[0.4285714358699566,0.8571428717399132,1.285714307609",
    raw"8698],\"q\":[0,0.0898785514540936,0,0.9959527331773192],\"s\":[1.2999999999999998,0.9249999999999999,1.15]},{\"p\":[",
    raw"0.4285714358699566,0.8571428717399132,1.2857143076098698],\"q\":[0,0.0898785514540936,0,0.9959527331773192],\"s\":",
    raw"[1.2999999999999998,0.9249999999999999,1.15]},{\"p\":[2,-2,4],\"q\":[0,0,0,1],\"s\":[3,1,1]},{\"p\":[3,-3,6],\"q\":[0,0,",
    raw"0,1],\"s\":[4,1,1]},{\"p\":[4,-4,8],\"q\":[0,0,0,1],\"s\":[5,1,1]}],\"stats\":{\"total\":2,\"inUse\":2,\"bpo\":3,\"order\":[\"m0\"",
    raw",\"m1\"],\"cached\":0,\"mixer\":{\"actionsTotal\":2,\"actionsInUse\":1,\"bindingsTotal\":3,\"bindingsInUse\":3}}},{\"step\":[\"",
    raw"add\",2],\"pose\":[{\"p\":[0.4285714358699566,0.8571428717399132,1.2857143076098698],\"q\":[0,0.0898785514540936,0,0.",
    raw"9959527331773192],\"s\":[1.2999999999999998,0.9249999999999999,1.15]},{\"p\":[0.4285714358699566,0.857142871739913",
    raw"2,1.2857143076098698],\"q\":[0,0.0898785514540936,0,0.9959527331773192],\"s\":[1.2999999999999998,0.92499999999999",
    raw"99,1.15]},{\"p\":[2,-2,4],\"q\":[0,0,0,1],\"s\":[3,1,1]},{\"p\":[3,-3,6],\"q\":[0,0,0,1],\"s\":[4,1,1]},{\"p\":[4,-4,8],\"q\":",
    raw"[0,0,0,1],\"s\":[5,1,1]}],\"stats\":{\"total\":3,\"inUse\":3,\"bpo\":3,\"order\":[\"m0\",\"m1\",\"m2\"],\"cached\":0,\"mixer\":{\"act",
    raw"ionsTotal\":2,\"actionsInUse\":1,\"bindingsTotal\":3,\"bindingsInUse\":3}}},{\"step\":[\"update\",0.25],\"pose\":[{\"p\":[0.7",
    raw"857142990949205,1.571428598189841,2.3571428972847617],\"q\":[0,0.16425233513490528,0,0.9864183559002527],\"s\":[1.",
    raw"55,0.8625,1.275]},{\"p\":[0.7857142990949205,1.571428598189841,2.3571428972847617],\"q\":[0,0.16425233513490528,0,",
    raw"0.9864183559002527],\"s\":[1.55,0.8625,1.275]},{\"p\":[0.7857142990949205,1.571428598189841,2.3571428972847617],\"q",
    raw"\":[0,0.16425233513490528,0,0.9864183559002527],\"s\":[1.55,0.8625,1.275]},{\"p\":[3,-3,6],\"q\":[0,0,0,1],\"s\":[4,1,1",
    raw"]},{\"p\":[4,-4,8],\"q\":[0,0,0,1],\"s\":[5,1,1]}],\"stats\":{\"total\":3,\"inUse\":3,\"bpo\":3,\"order\":[\"m0\",\"m1\",\"m2\"],\"ca",
    raw"ched\":0,\"mixer\":{\"actionsTotal\":2,\"actionsInUse\":1,\"bindingsTotal\":3,\"bindingsInUse\":3}}},{\"step\":[\"play_b\",0.",
    raw"5],\"pose\":[{\"p\":[0.7857142990949205,1.571428598189841,2.3571428972847617],\"q\":[0,0.16425233513490528,0,0.98641",
    raw"83559002527],\"s\":[1.55,0.8625,1.275]},{\"p\":[0.7857142990949205,1.571428598189841,2.3571428972847617],\"q\":[0,0.",
    raw"16425233513490528,0,0.9864183559002527],\"s\":[1.55,0.8625,1.275]},{\"p\":[0.7857142990949205,1.571428598189841,2.",
    raw"3571428972847617],\"q\":[0,0.16425233513490528,0,0.9864183559002527],\"s\":[1.55,0.8625,1.275]},{\"p\":[3,-3,6],\"q\":",
    raw"[0,0,0,1],\"s\":[4,1,1]},{\"p\":[4,-4,8],\"q\":[0,0,0,1],\"s\":[5,1,1]}],\"stats\":{\"total\":3,\"inUse\":3,\"bpo\":3,\"order\":",
    raw"[\"m0\",\"m1\",\"m2\"],\"cached\":0,\"mixer\":{\"actionsTotal\":2,\"actionsInUse\":2,\"bindingsTotal\":3,\"bindingsInUse\":3}}},",
    raw"{\"step\":[\"update\",0.4],\"pose\":[{\"p\":[2.16581195593664,2.718803411396925,3.5282051331427913],\"q\":[0,0.281157458",
    raw"4936629,0,0.9596616542951012],\"s\":[1.95,0.7625,1.475]},{\"p\":[2.16581195593664,2.718803411396925,3.528205133142",
    raw"7913],\"q\":[0,0.2811574584936629,0,0.9596616542951012],\"s\":[1.95,0.7625,1.475]},{\"p\":[2.16581195593664,2.718803",
    raw"411396925,3.5282051331427913],\"q\":[0,0.2811574584936629,0,0.9596616542951012],\"s\":[1.95,0.7625,1.475]},{\"p\":[3",
    raw",-3,6],\"q\":[0,0,0,1],\"s\":[4,1,1]},{\"p\":[4,-4,8],\"q\":[0,0,0,1],\"s\":[5,1,1]}],\"stats\":{\"total\":3,\"inUse\":3,\"bpo\"",
    raw":3,\"order\":[\"m0\",\"m1\",\"m2\"],\"cached\":0,\"mixer\":{\"actionsTotal\":2,\"actionsInUse\":2,\"bindingsTotal\":3,\"bindingsI",
    raw"nUse\":3}}},{\"step\":[\"remove\",0],\"pose\":[{\"p\":[2.16581195593664,2.718803411396925,3.5282051331427913],\"q\":[0,0.",
    raw"2811574584936629,0,0.9596616542951012],\"s\":[1.95,0.7625,1.475]},{\"p\":[2.16581195593664,2.718803411396925,3.528",
    raw"2051331427913],\"q\":[0,0.2811574584936629,0,0.9596616542951012],\"s\":[1.95,0.7625,1.475]},{\"p\":[2.16581195593664",
    raw",2.718803411396925,3.5282051331427913],\"q\":[0,0.2811574584936629,0,0.9596616542951012],\"s\":[1.95,0.7625,1.475]",
    raw"},{\"p\":[3,-3,6],\"q\":[0,0,0,1],\"s\":[4,1,1]},{\"p\":[4,-4,8],\"q\":[0,0,0,1],\"s\":[5,1,1]}],\"stats\":{\"total\":3,\"inUse",
    raw"\":2,\"bpo\":3,\"order\":[\"m0\",\"m1\",\"m2\"],\"cached\":1,\"mixer\":{\"actionsTotal\":2,\"actionsInUse\":2,\"bindingsTotal\":3,\"",
    raw"bindingsInUse\":3}}},{\"step\":[\"update\",0.35],\"pose\":[{\"p\":[2.16581195593664,2.718803411396925,3.528205133142791",
    raw"3],\"q\":[0,0.2811574584936629,0,0.9596616542951012],\"s\":[1.95,0.7625,1.475]},{\"p\":[1.884615378031834,2.37179486",
    raw"6857209,3.4743589776507497],\"q\":[0,0.3801884250434621,0,0.9249090628877374],\"s\":[2.3000000000000003,0.675,1.65",
    raw"]},{\"p\":[1.884615378031834,2.371794866857209,3.4743589776507497],\"q\":[0,0.3801884250434621,0,0.924909062887737",
    raw"4],\"s\":[2.3000000000000003,0.675,1.65]},{\"p\":[3,-3,6],\"q\":[0,0,0,1],\"s\":[4,1,1]},{\"p\":[4,-4,8],\"q\":[0,0,0,1],\"",
    raw"s\":[5,1,1]}],\"stats\":{\"total\":3,\"inUse\":2,\"bpo\":3,\"order\":[\"m0\",\"m1\",\"m2\"],\"cached\":1,\"mixer\":{\"actionsTotal\":",
    raw"2,\"actionsInUse\":2,\"bindingsTotal\":3,\"bindingsInUse\":3}}},{\"step\":[\"add\",0],\"pose\":[{\"p\":[2.16581195593664,2.7",
    raw"18803411396925,3.5282051331427913],\"q\":[0,0.2811574584936629,0,0.9596616542951012],\"s\":[1.95,0.7625,1.475]},{\"",
    raw"p\":[1.884615378031834,2.371794866857209,3.4743589776507497],\"q\":[0,0.3801884250434621,0,0.9249090628877374],\"s",
    raw"\":[2.3000000000000003,0.675,1.65]},{\"p\":[1.884615378031834,2.371794866857209,3.4743589776507497],\"q\":[0,0.3801",
    raw"884250434621,0,0.9249090628877374],\"s\":[2.3000000000000003,0.675,1.65]},{\"p\":[3,-3,6],\"q\":[0,0,0,1],\"s\":[4,1,1",
    raw"]},{\"p\":[4,-4,8],\"q\":[0,0,0,1],\"s\":[5,1,1]}],\"stats\":{\"total\":3,\"inUse\":3,\"bpo\":3,\"order\":[\"m0\",\"m1\",\"m2\"],\"ca",
    raw"ched\":0,\"mixer\":{\"actionsTotal\":2,\"actionsInUse\":2,\"bindingsTotal\":3,\"bindingsInUse\":3}}},{\"step\":[\"update\",0.",
    raw"1],\"pose\":[{\"p\":[1.8042734986304607,2.2726495684172905,3.458974361795881],\"q\":[0,0.4077604637683293,0,0.913088",
    raw"9438125204],\"s\":[2.4,0.6499999999999999,1.7000000000000002]},{\"p\":[1.8042734986304607,2.2726495684172905,3.458",
    raw"974361795881],\"q\":[0,0.4077604637683293,0,0.9130889438125204],\"s\":[2.4,0.6499999999999999,1.7000000000000002]}",
    raw",{\"p\":[1.8042734986304607,2.2726495684172905,3.458974361795881],\"q\":[0,0.4077604637683293,0,0.9130889438125204",
    raw"],\"s\":[2.4,0.6499999999999999,1.7000000000000002]},{\"p\":[3,-3,6],\"q\":[0,0,0,1],\"s\":[4,1,1]},{\"p\":[4,-4,8],\"q\":",
    raw"[0,0,0,1],\"s\":[5,1,1]}],\"stats\":{\"total\":3,\"inUse\":3,\"bpo\":3,\"order\":[\"m0\",\"m1\",\"m2\"],\"cached\":0,\"mixer\":{\"act",
    raw"ionsTotal\":2,\"actionsInUse\":2,\"bindingsTotal\":3,\"bindingsInUse\":3}}},{\"step\":[\"uncache\",1],\"pose\":[{\"p\":[1.804",
    raw"2734986304607,2.2726495684172905,3.458974361795881],\"q\":[0,0.4077604637683293,0,0.9130889438125204],\"s\":[2.4,0",
    raw".6499999999999999,1.7000000000000002]},{\"p\":[1.8042734986304607,2.2726495684172905,3.458974361795881],\"q\":[0,0",
    raw".4077604637683293,0,0.9130889438125204],\"s\":[2.4,0.6499999999999999,1.7000000000000002]},{\"p\":[1.8042734986304",
    raw"607,2.2726495684172905,3.458974361795881],\"q\":[0,0.4077604637683293,0,0.9130889438125204],\"s\":[2.4,0.649999999",
    raw"9999999,1.7000000000000002]},{\"p\":[3,-3,6],\"q\":[0,0,0,1],\"s\":[4,1,1]},{\"p\":[4,-4,8],\"q\":[0,0,0,1],\"s\":[5,1,1]}",
    raw"],\"stats\":{\"total\":2,\"inUse\":2,\"bpo\":3,\"order\":[\"m0\",\"m2\"],\"cached\":0,\"mixer\":{\"actionsTotal\":2,\"actionsInUse\"",
    raw":2,\"bindingsTotal\":3,\"bindingsInUse\":3}}},{\"step\":[\"update\",0.2],\"pose\":[{\"p\":[1.6435897398277144,2.0743589715",
    raw"374524,3.428205130086143],\"q\":[0,0.4617791878435295,0,0.886994927309465],\"s\":[2.6000000000000005,0.6,1.8]},{\"p",
    raw"\":[1.8042734986304607,2.2726495684172905,3.458974361795881],\"q\":[0,0.4077604637683293,0,0.9130889438125204],\"s",
    raw"\":[2.4,0.6499999999999999,1.7000000000000002]},{\"p\":[1.6435897398277144,2.0743589715374524,3.428205130086143],",
    raw"\"q\":[0,0.4617791878435295,0,0.886994927309465],\"s\":[2.6000000000000005,0.6,1.8]},{\"p\":[3,-3,6],\"q\":[0,0,0,1],\"",
    raw"s\":[4,1,1]},{\"p\":[4,-4,8],\"q\":[0,0,0,1],\"s\":[5,1,1]}],\"stats\":{\"total\":2,\"inUse\":2,\"bpo\":3,\"order\":[\"m0\",\"m2\"]",
    raw",\"cached\":0,\"mixer\":{\"actionsTotal\":2,\"actionsInUse\":2,\"bindingsTotal\":3,\"bindingsInUse\":3}}},{\"step\":[\"add\",1",
    raw"],\"pose\":[{\"p\":[1.6435897398277144,2.0743589715374524,3.428205130086143],\"q\":[0,0.4617791878435295,0,0.8869949",
    raw"27309465],\"s\":[2.6000000000000005,0.6,1.8]},{\"p\":[1.8042734986304607,2.2726495684172905,3.458974361795881],\"q\"",
    raw":[0,0.4077604637683293,0,0.9130889438125204],\"s\":[2.4,0.6499999999999999,1.7000000000000002]},{\"p\":[1.64358973",
    raw"98277144,2.0743589715374524,3.428205130086143],\"q\":[0,0.4617791878435295,0,0.886994927309465],\"s\":[2.600000000",
    raw"0000005,0.6,1.8]},{\"p\":[3,-3,6],\"q\":[0,0,0,1],\"s\":[4,1,1]},{\"p\":[4,-4,8],\"q\":[0,0,0,1],\"s\":[5,1,1]}],\"stats\":{",
    raw"\"total\":3,\"inUse\":3,\"bpo\":3,\"order\":[\"m0\",\"m2\",\"m1\"],\"cached\":0,\"mixer\":{\"actionsTotal\":2,\"actionsInUse\":2,\"bi",
    raw"ndingsTotal\":3,\"bindingsInUse\":3}}},{\"step\":[\"update\",0.3],\"pose\":[{\"p\":[1.4025641016235952,1.7769230762176962",
    raw",3.382051282521536],\"q\":[0,0.5396320634708698,0,0.8419009814488214],\"s\":[2.9,0.5249999999999999,1.950000000000",
    raw"0002]},{\"p\":[1.4025641016235952,1.7769230762176962,3.382051282521536],\"q\":[0,0.5396320634708698,0,0.8419009814",
    raw"488214],\"s\":[2.9,0.5249999999999999,1.9500000000000002]},{\"p\":[1.4025641016235952,1.7769230762176962,3.3820512",
    raw"82521536],\"q\":[0,0.5396320634708698,0,0.8419009814488214],\"s\":[2.9,0.5249999999999999,1.9500000000000002]},{\"p",
    raw"\":[3,-3,6],\"q\":[0,0,0,1],\"s\":[4,1,1]},{\"p\":[4,-4,8],\"q\":[0,0,0,1],\"s\":[5,1,1]}],\"stats\":{\"total\":3,\"inUse\":3,\"",
    raw"bpo\":3,\"order\":[\"m0\",\"m2\",\"m1\"],\"cached\":0,\"mixer\":{\"actionsTotal\":2,\"actionsInUse\":2,\"bindingsTotal\":3,\"bindi",
    raw"ngsInUse\":3}}},{\"step\":[\"remove\",2,3],\"pose\":[{\"p\":[1.4025641016235952,1.7769230762176962,3.382051282521536],\"",
    raw"q\":[0,0.5396320634708698,0,0.8419009814488214],\"s\":[2.9,0.5249999999999999,1.9500000000000002]},{\"p\":[1.402564",
    raw"1016235952,1.7769230762176962,3.382051282521536],\"q\":[0,0.5396320634708698,0,0.8419009814488214],\"s\":[2.9,0.52",
    raw"49999999999999,1.9500000000000002]},{\"p\":[1.4025641016235952,1.7769230762176962,3.382051282521536],\"q\":[0,0.53",
    raw"96320634708698,0,0.8419009814488214],\"s\":[2.9,0.5249999999999999,1.9500000000000002]},{\"p\":[3,-3,6],\"q\":[0,0,0",
    raw",1],\"s\":[4,1,1]},{\"p\":[4,-4,8],\"q\":[0,0,0,1],\"s\":[5,1,1]}],\"stats\":{\"total\":3,\"inUse\":2,\"bpo\":3,\"order\":[\"m2\",",
    raw"\"m0\",\"m1\"],\"cached\":1,\"mixer\":{\"actionsTotal\":2,\"actionsInUse\":2,\"bindingsTotal\":3,\"bindingsInUse\":3}}},{\"step",
    raw"\":[\"add\",3],\"pose\":[{\"p\":[1.4025641016235952,1.7769230762176962,3.382051282521536],\"q\":[0,0.5396320634708698,0",
    raw",0.8419009814488214],\"s\":[2.9,0.5249999999999999,1.9500000000000002]},{\"p\":[1.4025641016235952,1.7769230762176",
    raw"962,3.382051282521536],\"q\":[0,0.5396320634708698,0,0.8419009814488214],\"s\":[2.9,0.5249999999999999,1.950000000",
    raw"0000002]},{\"p\":[1.4025641016235952,1.7769230762176962,3.382051282521536],\"q\":[0,0.5396320634708698,0,0.8419009",
    raw"814488214],\"s\":[2.9,0.5249999999999999,1.9500000000000002]},{\"p\":[3,-3,6],\"q\":[0,0,0,1],\"s\":[4,1,1]},{\"p\":[4,-",
    raw"4,8],\"q\":[0,0,0,1],\"s\":[5,1,1]}],\"stats\":{\"total\":4,\"inUse\":3,\"bpo\":3,\"order\":[\"m2\",\"m0\",\"m1\",\"m3\"],\"cached\":1",
    raw",\"mixer\":{\"actionsTotal\":2,\"actionsInUse\":2,\"bindingsTotal\":3,\"bindingsInUse\":3}}},{\"step\":[\"update\",0.45],\"po",
    raw"se\":[{\"p\":[2.0666666723432994,2.2666666780199325,2.466666683696565],\"q\":[0,0.10480717146178635,0,0.99449256297",
    raw"34134],\"s\":[1.35,0.9125,1.175]},{\"p\":[2.0666666723432994,2.2666666780199325,2.466666683696565],\"q\":[0,0.104807",
    raw"17146178635,0,0.9944925629734134],\"s\":[1.35,0.9125,1.175]},{\"p\":[1.4025641016235952,1.7769230762176962,3.38205",
    raw"1282521536],\"q\":[0,0.5396320634708698,0,0.8419009814488214],\"s\":[2.9,0.5249999999999999,1.9500000000000002]},{",
    raw"\"p\":[2.0666666723432994,2.2666666780199325,2.466666683696565],\"q\":[0,0.10480717146178635,0,0.9944925629734134]",
    raw",\"s\":[1.35,0.9125,1.175]},{\"p\":[4,-4,8],\"q\":[0,0,0,1],\"s\":[5,1,1]}],\"stats\":{\"total\":4,\"inUse\":3,\"bpo\":3,\"orde",
    raw"r\":[\"m2\",\"m0\",\"m1\",\"m3\"],\"cached\":1,\"mixer\":{\"actionsTotal\":2,\"actionsInUse\":2,\"bindingsTotal\":3,\"bindingsInUs",
    raw"e\":3}}},{\"step\":[\"stop_b\"],\"pose\":[{\"p\":[2.0666666723432994,2.2666666780199325,2.466666683696565],\"q\":[0,0.104",
    raw"80717146178635,0,0.9944925629734134],\"s\":[1.35,0.9125,1.175]},{\"p\":[2.0666666723432994,2.2666666780199325,2.46",
    raw"6666683696565],\"q\":[0,0.10480717146178635,0,0.9944925629734134],\"s\":[1.35,0.9125,1.175]},{\"p\":[1.4025641016235",
    raw"952,1.7769230762176962,3.382051282521536],\"q\":[0,0.5396320634708698,0,0.8419009814488214],\"s\":[2.9,0.524999999",
    raw"9999999,1.9500000000000002]},{\"p\":[2.0666666723432994,2.2666666780199325,2.466666683696565],\"q\":[0,0.104807171",
    raw"46178635,0,0.9944925629734134],\"s\":[1.35,0.9125,1.175]},{\"p\":[4,-4,8],\"q\":[0,0,0,1],\"s\":[5,1,1]}],\"stats\":{\"to",
    raw"tal\":4,\"inUse\":3,\"bpo\":3,\"order\":[\"m2\",\"m0\",\"m1\",\"m3\"],\"cached\":1,\"mixer\":{\"actionsTotal\":2,\"actionsInUse\":1,\"",
    raw"bindingsTotal\":3,\"bindingsInUse\":3}}},{\"step\":[\"update\",0.2],\"pose\":[{\"p\":[0.7857142990949205,1.57142859818984",
    raw"1,2.3571428972847617],\"q\":[0,0.16425233513490528,0,0.9864183559002527],\"s\":[1.55,0.8625,1.275]},{\"p\":[0.785714",
    raw"2990949205,1.571428598189841,2.3571428972847617],\"q\":[0,0.16425233513490528,0,0.9864183559002527],\"s\":[1.55,0.",
    raw"8625,1.275]},{\"p\":[1.4025641016235952,1.7769230762176962,3.382051282521536],\"q\":[0,0.5396320634708698,0,0.8419",
    raw"009814488214],\"s\":[2.9,0.5249999999999999,1.9500000000000002]},{\"p\":[0.7857142990949205,1.571428598189841,2.35",
    raw"71428972847617],\"q\":[0,0.16425233513490528,0,0.9864183559002527],\"s\":[1.55,0.8625,1.275]},{\"p\":[4,-4,8],\"q\":[0",
    raw",0,0,1],\"s\":[5,1,1]}],\"stats\":{\"total\":4,\"inUse\":3,\"bpo\":3,\"order\":[\"m2\",\"m0\",\"m1\",\"m3\"],\"cached\":1,\"mixer\":{\"",
    raw"actionsTotal\":2,\"actionsInUse\":1,\"bindingsTotal\":3,\"bindingsInUse\":3}}},{\"step\":[\"uncache\",3,0],\"pose\":[{\"p\":[",
    raw"0.7857142990949205,1.571428598189841,2.3571428972847617],\"q\":[0,0.16425233513490528,0,0.9864183559002527],\"s\":",
    raw"[1.55,0.8625,1.275]},{\"p\":[0.7857142990949205,1.571428598189841,2.3571428972847617],\"q\":[0,0.16425233513490528",
    raw",0,0.9864183559002527],\"s\":[1.55,0.8625,1.275]},{\"p\":[1.4025641016235952,1.7769230762176962,3.382051282521536]",
    raw",\"q\":[0,0.5396320634708698,0,0.8419009814488214],\"s\":[2.9,0.5249999999999999,1.9500000000000002]},{\"p\":[0.7857",
    raw"142990949205,1.571428598189841,2.3571428972847617],\"q\":[0,0.16425233513490528,0,0.9864183559002527],\"s\":[1.55,",
    raw"0.8625,1.275]},{\"p\":[4,-4,8],\"q\":[0,0,0,1],\"s\":[5,1,1]}],\"stats\":{\"total\":2,\"inUse\":1,\"bpo\":3,\"order\":[\"m2\",\"m",
    raw"1\"],\"cached\":1,\"mixer\":{\"actionsTotal\":2,\"actionsInUse\":1,\"bindingsTotal\":3,\"bindingsInUse\":3}}},{\"step\":[\"upd",
    raw"ate\",0.15],\"pose\":[{\"p\":[0.7857142990949205,1.571428598189841,2.3571428972847617],\"q\":[0,0.16425233513490528,0",
    raw",0.9864183559002527],\"s\":[1.55,0.8625,1.275]},{\"p\":[0.9999999816601093,1.999999986245082,3.0000000091699452],\"",
    raw"q\":[0,0.20845990513005178,0,0.9780309156188571],\"s\":[1.7,0.825,1.35]},{\"p\":[1.4025641016235952,1.7769230762176",
    raw"962,3.382051282521536],\"q\":[0,0.5396320634708698,0,0.8419009814488214],\"s\":[2.9,0.5249999999999999,1.950000000",
    raw"0000002]},{\"p\":[0.7857142990949205,1.571428598189841,2.3571428972847617],\"q\":[0,0.16425233513490528,0,0.986418",
    raw"3559002527],\"s\":[1.55,0.8625,1.275]},{\"p\":[4,-4,8],\"q\":[0,0,0,1],\"s\":[5,1,1]}],\"stats\":{\"total\":2,\"inUse\":1,\"b",
    raw"po\":3,\"order\":[\"m2\",\"m1\"],\"cached\":1,\"mixer\":{\"actionsTotal\":2,\"actionsInUse\":1,\"bindingsTotal\":3,\"bindingsInU",
    raw"se\":3}}},{\"step\":[\"stop_a\"],\"pose\":[{\"p\":[0.7857142990949205,1.571428598189841,2.3571428972847617],\"q\":[0,0.16",
    raw"425233513490528,0,0.9864183559002527],\"s\":[1.55,0.8625,1.275]},{\"p\":[0,0,0],\"q\":[0,0,0,1],\"s\":[1,1,1]},{\"p\":[1",
    raw".4025641016235952,1.7769230762176962,3.382051282521536],\"q\":[0,0.5396320634708698,0,0.8419009814488214],\"s\":[2",
    raw".9,0.5249999999999999,1.9500000000000002]},{\"p\":[0.7857142990949205,1.571428598189841,2.3571428972847617],\"q\":",
    raw"[0,0.16425233513490528,0,0.9864183559002527],\"s\":[1.55,0.8625,1.275]},{\"p\":[4,-4,8],\"q\":[0,0,0,1],\"s\":[5,1,1]}",
    raw"],\"stats\":{\"total\":2,\"inUse\":1,\"bpo\":3,\"order\":[\"m2\",\"m1\"],\"cached\":1,\"mixer\":{\"actionsTotal\":2,\"actionsInUse\"",
    raw":0,\"bindingsTotal\":3,\"bindingsInUse\":0}}},{\"step\":[\"update\",0.1],\"pose\":[{\"p\":[0.7857142990949205,1.5714285981",
    raw"89841,2.3571428972847617],\"q\":[0,0.16425233513490528,0,0.9864183559002527],\"s\":[1.55,0.8625,1.275]},{\"p\":[0,0,",
    raw"0],\"q\":[0,0,0,1],\"s\":[1,1,1]},{\"p\":[1.4025641016235952,1.7769230762176962,3.382051282521536],\"q\":[0,0.53963206",
    raw"34708698,0,0.8419009814488214],\"s\":[2.9,0.5249999999999999,1.9500000000000002]},{\"p\":[0.7857142990949205,1.571",
    raw"428598189841,2.3571428972847617],\"q\":[0,0.16425233513490528,0,0.9864183559002527],\"s\":[1.55,0.8625,1.275]},{\"p",
    raw"\":[4,-4,8],\"q\":[0,0,0,1],\"s\":[5,1,1]}],\"stats\":{\"total\":2,\"inUse\":1,\"bpo\":3,\"order\":[\"m2\",\"m1\"],\"cached\":1,\"mi",
    raw"xer\":{\"actionsTotal\":2,\"actionsInUse\":0,\"bindingsTotal\":3,\"bindingsInUse\":0}}},{\"step\":[\"add\",4,0],\"pose\":[{\"p",
    raw"\":[0.7857142990949205,1.571428598189841,2.3571428972847617],\"q\":[0,0.16425233513490528,0,0.9864183559002527],\"",
    raw"s\":[1.55,0.8625,1.275]},{\"p\":[0,0,0],\"q\":[0,0,0,1],\"s\":[1,1,1]},{\"p\":[1.4025641016235952,1.7769230762176962,3.",
    raw"382051282521536],\"q\":[0,0.5396320634708698,0,0.8419009814488214],\"s\":[2.9,0.5249999999999999,1.950000000000000",
    raw"2]},{\"p\":[0.7857142990949205,1.571428598189841,2.3571428972847617],\"q\":[0,0.16425233513490528,0,0.986418355900",
    raw"2527],\"s\":[1.55,0.8625,1.275]},{\"p\":[4,-4,8],\"q\":[0,0,0,1],\"s\":[5,1,1]}],\"stats\":{\"total\":4,\"inUse\":3,\"bpo\":3,",
    raw"\"order\":[\"m2\",\"m1\",\"m4\",\"m0\"],\"cached\":1,\"mixer\":{\"actionsTotal\":2,\"actionsInUse\":0,\"bindingsTotal\":3,\"binding",
    raw"sInUse\":0}}},{\"step\":[\"play_a\"],\"pose\":[{\"p\":[0.7857142990949205,1.571428598189841,2.3571428972847617],\"q\":[0,",
    raw"0.16425233513490528,0,0.9864183559002527],\"s\":[1.55,0.8625,1.275]},{\"p\":[0,0,0],\"q\":[0,0,0,1],\"s\":[1,1,1]},{\"p",
    raw"\":[1.4025641016235952,1.7769230762176962,3.382051282521536],\"q\":[0,0.5396320634708698,0,0.8419009814488214],\"s",
    raw"\":[2.9,0.5249999999999999,1.9500000000000002]},{\"p\":[0.7857142990949205,1.571428598189841,2.3571428972847617],",
    raw"\"q\":[0,0.16425233513490528,0,0.9864183559002527],\"s\":[1.55,0.8625,1.275]},{\"p\":[4,-4,8],\"q\":[0,0,0,1],\"s\":[5,1",
    raw",1]}],\"stats\":{\"total\":4,\"inUse\":3,\"bpo\":3,\"order\":[\"m2\",\"m1\",\"m4\",\"m0\"],\"cached\":1,\"mixer\":{\"actionsTotal\":2,",
    raw"\"actionsInUse\":1,\"bindingsTotal\":3,\"bindingsInUse\":3}}},{\"step\":[\"update\",0.5],\"pose\":[{\"p\":[0.714285726449927",
    raw"7,1.4285714528998554,2.1428571793497833],\"q\":[0,0.14943813623940438,0,0.9887710783941763],\"s\":[1.5,0.875,1.25]",
    raw"},{\"p\":[0.7142857264499277,1.4285714528998554,2.1428571793497833],\"q\":[0,0.14943813623940438,0,0.9887710783941",
    raw"763],\"s\":[1.5,0.875,1.25]},{\"p\":[1.4025641016235952,1.7769230762176962,3.382051282521536],\"q\":[0,0.53963206347",
    raw"08698,0,0.8419009814488214],\"s\":[2.9,0.5249999999999999,1.9500000000000002]},{\"p\":[0.7857142990949205,1.571428",
    raw"598189841,2.3571428972847617],\"q\":[0,0.16425233513490528,0,0.9864183559002527],\"s\":[1.55,0.8625,1.275]},{\"p\":[",
    raw"0.7142857264499277,1.4285714528998554,2.1428571793497833],\"q\":[0,0.14943813623940438,0,0.9887710783941763],\"s\"",
    raw":[1.5,0.875,1.25]}],\"stats\":{\"total\":4,\"inUse\":3,\"bpo\":3,\"order\":[\"m2\",\"m1\",\"m4\",\"m0\"],\"cached\":1,\"mixer\":{\"ac",
    raw"tionsTotal\":2,\"actionsInUse\":1,\"bindingsTotal\":3,\"bindingsInUse\":3}}},{\"step\":[\"remove\",4],\"pose\":[{\"p\":[0.714",
    raw"2857264499277,1.4285714528998554,2.1428571793497833],\"q\":[0,0.14943813623940438,0,0.9887710783941763],\"s\":[1.5",
    raw",0.875,1.25]},{\"p\":[0.7142857264499277,1.4285714528998554,2.1428571793497833],\"q\":[0,0.14943813623940438,0,0.9",
    raw"887710783941763],\"s\":[1.5,0.875,1.25]},{\"p\":[1.4025641016235952,1.7769230762176962,3.382051282521536],\"q\":[0,0",
    raw".5396320634708698,0,0.8419009814488214],\"s\":[2.9,0.5249999999999999,1.9500000000000002]},{\"p\":[0.7857142990949",
    raw"205,1.571428598189841,2.3571428972847617],\"q\":[0,0.16425233513490528,0,0.9864183559002527],\"s\":[1.55,0.8625,1.",
    raw"275]},{\"p\":[0.7142857264499277,1.4285714528998554,2.1428571793497833],\"q\":[0,0.14943813623940438,0,0.988771078",
    raw"3941763],\"s\":[1.5,0.875,1.25]}],\"stats\":{\"total\":4,\"inUse\":2,\"bpo\":3,\"order\":[\"m2\",\"m4\",\"m1\",\"m0\"],\"cached\":2,",
    raw"\"mixer\":{\"actionsTotal\":2,\"actionsInUse\":1,\"bindingsTotal\":3,\"bindingsInUse\":3}}},{\"step\":[\"update\",0.05],\"pos",
    raw"e\":[{\"p\":[0.7857142990949205,1.571428598189841,2.3571428972847617],\"q\":[0,0.16425233513490528,0,0.986418355900",
    raw"2527],\"s\":[1.55,0.8625,1.275]},{\"p\":[0.7857142990949205,1.571428598189841,2.3571428972847617],\"q\":[0,0.1642523",
    raw"3513490528,0,0.9864183559002527],\"s\":[1.55,0.8625,1.275]},{\"p\":[1.4025641016235952,1.7769230762176962,3.382051",
    raw"282521536],\"q\":[0,0.5396320634708698,0,0.8419009814488214],\"s\":[2.9,0.5249999999999999,1.9500000000000002]},{\"",
    raw"p\":[0.7857142990949205,1.571428598189841,2.3571428972847617],\"q\":[0,0.16425233513490528,0,0.9864183559002527],",
    raw"\"s\":[1.55,0.8625,1.275]},{\"p\":[0.7142857264499277,1.4285714528998554,2.1428571793497833],\"q\":[0,0.149438136239",
    raw"40438,0,0.9887710783941763],\"s\":[1.5,0.875,1.25]}],\"stats\":{\"total\":4,\"inUse\":2,\"bpo\":3,\"order\":[\"m2\",\"m4\",\"m1",
    raw"\",\"m0\"],\"cached\":2,\"mixer\":{\"actionsTotal\":2,\"actionsInUse\":1,\"bindingsTotal\":3,\"bindingsInUse\":3}}},{\"step\":[",
    raw"\"uncache\",2],\"pose\":[{\"p\":[0.7857142990949205,1.571428598189841,2.3571428972847617],\"q\":[0,0.16425233513490528",
    raw",0,0.9864183559002527],\"s\":[1.55,0.8625,1.275]},{\"p\":[0.7857142990949205,1.571428598189841,2.3571428972847617]",
    raw",\"q\":[0,0.16425233513490528,0,0.9864183559002527],\"s\":[1.55,0.8625,1.275]},{\"p\":[1.4025641016235952,1.77692307",
    raw"62176962,3.382051282521536],\"q\":[0,0.5396320634708698,0,0.8419009814488214],\"s\":[2.9,0.5249999999999999,1.9500",
    raw"000000000002]},{\"p\":[0.7857142990949205,1.571428598189841,2.3571428972847617],\"q\":[0,0.16425233513490528,0,0.9",
    raw"864183559002527],\"s\":[1.55,0.8625,1.275]},{\"p\":[0.7142857264499277,1.4285714528998554,2.1428571793497833],\"q\":",
    raw"[0,0.14943813623940438,0,0.9887710783941763],\"s\":[1.5,0.875,1.25]}],\"stats\":{\"total\":3,\"inUse\":2,\"bpo\":3,\"orde",
    raw"r\":[\"m4\",\"m0\",\"m1\"],\"cached\":1,\"mixer\":{\"actionsTotal\":2,\"actionsInUse\":1,\"bindingsTotal\":3,\"bindingsInUse\":3}",
    raw"}},{\"step\":[\"update\",1.3],\"pose\":[{\"p\":[-0.7692307713469106,0.673076921489817,3.884615385673455],\"q\":[0,0.5269",
    raw"433145304263,0,0.8499004462470185],\"s\":[2.8500000000000005,0.5375,1.925]},{\"p\":[-0.7692307713469106,0.67307692",
    raw"1489817,3.884615385673455],\"q\":[0,0.5269433145304263,0,0.8499004462470185],\"s\":[2.8500000000000005,0.5375,1.92",
    raw"5]},{\"p\":[1.4025641016235952,1.7769230762176962,3.382051282521536],\"q\":[0,0.5396320634708698,0,0.8419009814488",
    raw"214],\"s\":[2.9,0.5249999999999999,1.9500000000000002]},{\"p\":[0.7857142990949205,1.571428598189841,2.35714289728",
    raw"47617],\"q\":[0,0.16425233513490528,0,0.9864183559002527],\"s\":[1.55,0.8625,1.275]},{\"p\":[0.7142857264499277,1.42",
    raw"85714528998554,2.1428571793497833],\"q\":[0,0.14943813623940438,0,0.9887710783941763],\"s\":[1.5,0.875,1.25]}],\"st",
    raw"ats\":{\"total\":3,\"inUse\":2,\"bpo\":3,\"order\":[\"m4\",\"m0\",\"m1\"],\"cached\":1,\"mixer\":{\"actionsTotal\":2,\"actionsInUse\"",
    raw":1,\"bindingsTotal\":3,\"bindingsInUse\":3}}}]}}",
)
_rv_oracle() = Diff3D._json_parse(_RV_THREE_JSON)

function _rv_scene()
    tags = Dict{String,Any}()
    tag(o, t) = (tags[t] = o; o)
    grp(name, t) = (g = Group(); g.name = name; tag(g, t))
    root = grp("R", "root")
    A = grp("A", "A"); B = grp("B", "B"); T1 = grp("T", "T1"); X1 = grp("X", "X1")
    add!(root, A); add!(A, B); add!(B, T1); add!(A, X1)
    add!(root, grp("T", "T2")); add!(root, grp("R", "Rdup")); add!(root, grp("-1", "neg"))
    add!(root, grp("my.node", "dotted"))
    tri() = BufferGeometry([0.0, 0.0, 0.0, 1.0, 0.0, 0.0, 0.0, 1.0, 0.0], Float64[], Float64[], Int[], 3, 0)
    box = tag(Mesh(tri(), MeshStandardMaterial(map=Texture(fill(0.5, 2, 2, 3); offset=Vec2(0.125, 0.25)));
                   name="box"), "box")
    add!(root, box)
    add!(root, tag(Mesh(tri(), Any[MeshBasicMaterial(color=Color3(1.0, 0.0, 0.0)),
                                   MeshBasicMaterial(color=Color3(0.0, 1.0, 0.0)),
                                   MeshStandardMaterial(color=Color3(0.0, 0.0, 1.0))]; name="multi"), "multi"))
    add!(root, tag(Mesh(tri(), MeshBasicMaterial(); name="face", morph_target_influences=zeros(4),
                        morph_target_names=["a", "b", "a", "1"]), "face"))
    b0 = tag(Bone(name="b0"), "b0"); b1 = tag(Bone(name="b1"), "b1"); b2 = tag(Bone(name="0"), "b2")
    add!(b0, b1); add!(b0, b2)
    skin = tag(SkinnedMesh(tri(), MeshBasicMaterial(), Skeleton([b0, b1, b2]), [(1, 1, 1, 1) for _ in 1:3],
                           [(1.0, 0.0, 0.0, 0.0) for _ in 1:3]; name="skin"), "skin")
    add!(skin, grp("b1", "fakeB1")); add!(skin, b0)
    add!(root, skin)
    return root, skin, tags
end

# The oracle's label of what a bound track drives.
function _rv_target(tr, tags)
    t = tr.target
    t isa Diff3D.MaterialSlot && return "mat:multi" * string(t.index - 1)
    name = findfirst(o -> o === t, tags)
    startswith(String(tr.property), "map_") && return "tex:boxMap"
    hasproperty(t, tr.property) || tr.property in (:quaternion, :morph_target_influences) ||
        return "mat:" * name * "Mat"
    return "obj:" * name
end

function _rv_pose_error(tags, pose)
    d(a, b) = maximum(abs.(Float64.(collect(a)) .- Float64.(collect(b))); init=0.0)
    err = 0.0
    for (tg, o) in tags
        p = pose["objs"][tg]
        q = Diff3D._target_rotation_quaternion(o)
        qa = [q.x, q.y, q.z, q.w]
        sum(qa .* Float64.(p["quaternion"])) < 0 && (qa = -qa)
        err = max(err, d((o.position.x, o.position.y, o.position.z), p["position"]), d(qa, p["quaternion"]),
                  d((o.scale.x, o.scale.y, o.scale.z), p["scale"]))
        o.visible == p["visible"] || return Inf
        p["morph"] === nothing || (err = max(err, d(o.morph_target_influences, p["morph"])))
        hasproperty(o, :material) || continue
        mats = o.material isa AbstractVector ? o.material : [o.material]
        names = o.material isa AbstractVector ? [tg * string(i - 1) for i in eachindex(mats)] : [tg * "Mat"]
        for (m, nm) in zip(mats, names)
            pm = pose["mats"][nm]
            err = max(err, abs(m.opacity - pm["opacity"]), d((m.color.r, m.color.g, m.color.b), pm["color"]))
            if m.map !== nothing
                pt = pose["texs"]["boxMap"]
                err = max(err, d((m.map.offset.x, m.map.offset.y), pt["offset"]),
                          d((m.map.repeat.x, m.map.repeat.y), pt["repeat"]), abs(m.map.rotation - pt["rotation"]))
            end
        end
    end
    return err
end

@testset "review: findNode order, special names and dead keys against three.js" begin
    oracle = _rv_oracle()
    for label in ("scene", "skinroot")
        case = oracle[label]
        root, skin, tags = _rv_scene()
        r = label == "scene" ? root : skin
        named = clip_from_json(case["clip"])
        res = Diff3D.clip_bind(named, r; on_unresolved=:skip)
        three_unbound = [x[1] for x in case["resolution"] if x[2] === nothing]
        # Diff3D also leaves unbound the two tracks three.js binds to a new, unread key
        # (Vector3 "0", an unknown morph name: PropertyBinding.js:668-704, no effect there).
        @test res.unresolved == (label == "scene" ?
            sort(vcat(three_unbound, ["box.position[0]", "face.morphTargetInfluences[zz]"]);
                 by=n -> findfirst(x -> x[1] == n, case["resolution"])) : three_unbound)
        bound = [x for x in case["resolution"] if !(x[1] in res.unresolved)]
        @test [_rv_target(t, tags) for t in res.clip.tracks] == [x[2] for x in bound]
        for kind in (:single, :action)
            root, skin, tags = _rv_scene()
            r = label == "scene" ? root : skin
            clip = AnimationClip(named.name, named.duration,
                                 AbstractKeyframeTrack[t for t in named.tracks if !(t.name in res.unresolved)])
            update! = if kind === :single
                m = AnimationMixer(clip; root=r); dt -> mixer_update!(m, dt)
            else
                m = Diff3D.AnimationActionMixer(r); Diff3D.action_play!(Diff3D.mixer_clip_action(m, clip))
                dt -> mixer_update!(m, dt)
            end
            errs = Float64[]
            for (k, dt) in enumerate(case["dts"])
                update!(dt)
                j = findfirst(==(k), case["steps"])
                j === nothing || push!(errs, _rv_pose_error(tags, case["poses"][j]))
            end
            # three.js keys are Float32 (KeyframeTrack.js:655-663).
            @test length(errs) == 2 && maximum(errs) < 1e-7
        end
    end
    @test_throws ArgumentError Diff3D.NamedKeyframeTrack("bones[b0].position", :vector, [0.0], [0.0, 0.0, 0.0])
end

_rv_tri() = BufferGeometry([0.0, 0.0, 0.0, 1.0, 0.0, 0.0, 0.0, 1.0, 0.0], Float64[], Float64[], Int[], 3, 0)
_rv_morph(name; n=2) = Mesh(_rv_tri(), MeshBasicMaterial(); name=name, morph_target_influences=zeros(n),
                            morph_target_names=n == 0 ? String[] : ["a", "b"][1:n])

@testset "review: name-based morph tracks drive their node alone, quaternion components raise" begin
    # three.js reads the node's own morphTargetInfluences (PropertyBinding.js:603-704): a
    # Group above a morph mesh does not bind, and neither does an index past the targets.
    root = Group(); root.name = "R"; head = _rv_morph("head"); add!(root, head)
    for name in ("R.morphTargetInfluences[a]", "R.morphTargetInfluences", "head.morphTargetInfluences[5]")
        c = AnimationClip("u", AbstractKeyframeTrack[Diff3D.NamedKeyframeTrack(name, :number, [0.0], [1.0])])
        @test Diff3D.clip_bind(c, root; on_unresolved=:skip).unresolved == [name]
    end
    # A Diff3D morph track also drives the descendants it addresses; with a descendant
    # mesh in the way it cannot play the three.js track (which drives `head` alone:
    # three.js gives head [0.25, 0], lash its own [0.875, 0.375] for these tracks).
    lash = _rv_morph("lash"); add!(head, lash)
    tracks = AbstractKeyframeTrack[
        Diff3D.NamedKeyframeTrack("head.morphTargetInfluences[a]", :number, [0.0, 2.0], [0.0, 1.0]),
        Diff3D.NamedKeyframeTrack("lash.morphTargetInfluences[a]", :number, [0.0, 2.0], [1.0, 0.5])]
    @test_throws ArgumentError Diff3D.clip_bind(AnimationClip("n", tracks), root)
    @test_throws ArgumentError Diff3D.clip_bind(AnimationClip("n", tracks), root; on_unresolved=:skip)
    # A plain mesh below (no morph targets) is reached by an index or a whole vector,
    # which raised "out of range" or wrote into it; a name it lacks does not reach it.
    root2 = Group(); h2 = _rv_morph("head"); plain = Mesh(_rv_tri(), MeshBasicMaterial(); name="plain")
    add!(root2, h2); add!(h2, plain)
    for (name, values) in (("head.morphTargetInfluences", [0.0, 0.5, 1.0, 0.25]),
                           ("head.morphTargetInfluences[1]", [0.0, 1.0]))
        c = AnimationClip("p", AbstractKeyframeTrack[Diff3D.NamedKeyframeTrack(name, :number, [0.0, 2.0], values)])
        @test_throws ArgumentError Diff3D.clip_bind(c, root2)
    end
    named = AnimationClip("p", AbstractKeyframeTrack[
        Diff3D.NamedKeyframeTrack("head.morphTargetInfluences[b]", :number, [0.0, 2.0], [0.0, 1.0])])
    m = AnimationMixer(named; root=root2)
    mixer_update!(m, 0.5)
    @test h2.morph_target_influences == [0.0, 0.25] && isempty(plain.morph_target_influences)
    # three.js writes one quaternion component without normalizing (ArrayElement
    # binding, PropertyBinding.js:378-389), a non-rotation Diff3D cannot store.
    q = AnimationClip("q", AbstractKeyframeTrack[Diff3D.NamedKeyframeTrack("R.quaternion[y]", :number, [0.0], [0.5])])
    @test_throws ArgumentError Diff3D.clip_bind(q, root)
    @test_throws ArgumentError Diff3D.clip_bind(q, root; on_unresolved=:skip)
end

@testset "review: AnimationObjectGroup membership while playing matches three.js step by step" begin
    g = _rv_oracle()["group"]
    member(i) = (m = Group(); m.name = "m$i"; m.position = Vec3(Float64(i), -Float64(i), 2.0i);
                 arm = Group(); arm.name = "arm"; arm.scale = Vec3(1.0 + i, 1.0, 1.0); add!(m, arm); m)
    ms = [member(i) for i in 0:4]
    mixer = Diff3D.AnimationActionMixer(Group())
    group = Diff3D.AnimationObjectGroup(ms[1], ms[2])
    a = Diff3D.mixer_clip_action(mixer, clip_from_json(g["clip"]); root=group)
    b = Diff3D.mixer_clip_action(mixer, clip_from_json(g["clip2"]); root=group)
    err = 0.0
    stats_ok = true
    for rec in g["steps"]
        op, args = rec["step"][1], rec["step"][2:end]
        objs = op in ("add", "remove", "uncache") ? [ms[Int(i) + 1] for i in args] : Group[]
        op == "update" && mixer_update!(mixer, Float64(args[1]))
        op == "add" && Diff3D.animation_group_add!(group, objs...)
        op == "remove" && Diff3D.animation_group_remove!(group, objs...)
        op == "uncache" && Diff3D.animation_group_uncache!(group, objs...)
        op == "play_a" && Diff3D.action_play!(a)
        op == "play_b" && (Diff3D.action_set_effective_weight!(b, Float64(args[1])); Diff3D.action_play!(b))
        op == "stop_a" && Diff3D.action_stop!(a)
        op == "stop_b" && Diff3D.action_stop!(b)
        for (m, p) in zip(ms, rec["pose"])
            q = Diff3D._target_rotation_quaternion(m)
            qa = [q.x, q.y, q.z, q.w]
            sum(qa .* Float64.(p["q"])) < 0 && (qa = -qa)
            s = get_object_by_name(m, "arm").scale
            err = max(err, maximum(abs.(vcat([m.position.x, m.position.y, m.position.z] .- p["p"],
                                              qa .- p["q"], [s.x, s.y, s.z] .- p["s"]))))
        end
        st = Diff3D.animation_group_stats(group)
        mst = Diff3D.mixer_stats(mixer)
        t = rec["stats"]
        stats_ok &= (st.objects.total, st.objects.in_use, st.bindings_per_object) == (t["total"], t["inUse"], t["bpo"]) &&
                    [o.name for o in group.objects] == t["order"] && group.n_cached_objects == t["cached"] &&
                    (mst.actions.total, mst.actions.in_use, mst.bindings.total, mst.bindings.in_use) ==
                    (t["mixer"]["actionsTotal"], t["mixer"]["actionsInUse"], t["mixer"]["bindingsTotal"],
                     t["mixer"]["bindingsInUse"])
    end
    # Float32 keys in three.js (KeyframeTrack.js:655-663).
    @test err < 1e-7
    # Member order (the cached objects first), counts and the mixer's bindings as three.js
    # keeps them after every step, including removed members re-added and uncached ones
    # added again as new.
    @test stats_ok
    # three.js clipAction accepts an empty group (it types PropertyMixers from the track);
    # Diff3D needs an active member and says so. uncacheRoot(group) throws a TypeError
    # in three.js (AnimationMixer.js:443-447); Diff3D forgets the group's actions.
    @test_throws ArgumentError Diff3D.mixer_clip_action(Diff3D.AnimationActionMixer(), clip_from_json(g["clip"]);
                                                       root=Diff3D.AnimationObjectGroup())
    Diff3D.mixer_uncache_root!(mixer, group)
    @test Diff3D.mixer_stats(mixer).actions.total == 0 && Diff3D.mixer_stats(mixer).bindings.total == 0
    # A member without the animated child: three.js warns and leaves that track off on it.
    lacks = Group()
    @test_throws ArgumentError Diff3D.mixer_clip_action(Diff3D.AnimationActionMixer(), clip_from_json(g["clip"]);
                                                       root=Diff3D.AnimationObjectGroup(member(8), lacks))
end

# Hand-built ASCII FBX with an X, Y and Z curve on a model's translation.
function _rv_fbx(curves)
    io = IOBuffer()
    arr(name, a) = "\t\t$name: *$(length(a)) {\n\t\t\ta: $(join(a, ","))\n\t\t}\n"
    print(io, "; FBX 7.4.0 project file\nFBXHeaderExtension:  {\n\tFBXHeaderVersion: 1003\n\tFBXVersion: 7400\n}\n",
          "Objects:  {\n\tModel: 7, \"Model::Thing\", \"Null\" {\n\t\tVersion: 232\n\t\tProperties70:  {\n\t\t}\n\t}\n",
          "\tAnimationStack: 50, \"AnimStack::S\", \"\" {\n\t}\n\tAnimationLayer: 51, \"AnimLayer::L\", \"\" {\n\t}\n",
          "\tAnimationCurveNode: 60, \"AnimCurveNode::T\", \"\" {\n\t\tProperties70:  {\n")
    for ax in ("X", "Y", "Z")
        print(io, "\t\t\tP: \"d|$ax\", \"Number\", \"\", \"A\",0\n")
    end
    print(io, "\t\t}\n\t}\n")
    for (i, ax) in enumerate(("X", "Y", "Z"))
        haskey(curves, ax) || continue
        c = curves[ax]
        print(io, "\tAnimationCurve: $(60 + i), \"AnimCurve::\", \"\" {\n\t\tDefault: 0\n\t\tKeyVer: 4008\n",
              arr("KeyTime", [round(Int64, t * 46186158000) for t in c.times]), arr("KeyValueFloat", c.values),
              arr("KeyAttrFlags", c.flags), arr("KeyAttrDataFloat", c.data), arr("KeyAttrRefCount", c.refs), "\t}\n")
    end
    print(io, "}\nConnections:  {\n\tC: \"OO\",7,0\n\tC: \"OO\",51,50\n\tC: \"OO\",60,51\n\tC: \"OP\",60,7, \"Lcl Translation\"\n")
    for (i, ax) in enumerate(("X", "Y", "Z"))
        haskey(curves, ax) && print(io, "\tC: \"OP\",$(60 + i),60, \"d|$ax\"\n")
    end
    print(io, "}\n")
    return take!(io)
end

@testset "review: FBX weighted tangents use the SDK's 1/9999 units; TCB and velocity keys raise" begin
    # Weights stored as round(w * 9999) (FBX SDK sWEIGHT_DIVIDER = 9999). X: one weighted
    # cubic segment with right weight 0.6 (5999) and next-left 0.15 (1500); expected values
    # from a 200-step BigFloat bisection of the time Bezier, (t0 + wr dt, v0 + s0 wr dt),
    # (t1 - wl dt, v1 - s1 wl dt) (FbxAnimCurveDef EWeightedMode, EDataIndex).
    x = (times=[0.0, 1.0], values=[0.0, 1.0], flags=[8 | 0x1000000 | 0x2000000],
         data=[0.5, 1.5, 5999 | 1500 << 16, 0], refs=[2])
    tr = only(only(Diff3D.parse_fbx(_rv_fbx(Dict("X" => x)); key_interpolation=:fbx).animations).tracks)
    wr, wl = big(5999) / 9999, big(1500) / 9999
    X(p) = 3(1 - p)^2 * p * wr + 3(1 - p) * p^2 * (1 - wl) + p^3
    Y(p) = 3(1 - p)^2 * p * 0.5wr + 3(1 - p) * p^2 * (1 - 1.5wl) + p^3
    for t in (0.1, 0.35, 0.6, 0.9)
        lo, hi = big(0.0), big(1.0)
        for _ in 1:200
            mid = (lo + hi) / 2
            X(mid) < t ? (lo = mid) : (hi = mid)
        end
        @test isapprox(sample_track(tr, t).x, Float64(Y((lo + hi) / 2)); atol=1e-8)
    end
    # TCB keys hold tension, continuity and bias where the slopes are (EDataIndex
    # eTCBTension = eRightSlope = 0); velocity keys bend the curve; neither is evaluated.
    for flags in (8 | 0x200, 8 | 0x10000000, 8 | 0x20000000)
        c = (times=[0.0, 1.0], values=[0.0, 1.0], flags=[flags], data=[0.5, 0.25, 218434821, 0], refs=[2])
        @test_throws ArgumentError Diff3D.parse_fbx(_rv_fbx(Dict("X" => c)); key_interpolation=:fbx)
        # The default never reads the flags (FBXLoader r186).
        @test only(only(Diff3D.parse_fbx(_rv_fbx(Dict("X" => c))).animations).tracks).interpolation === :linear
    end
    # A weight past the segment (more than 9999/9999) makes the time turn back.
    c = (times=[0.0, 1.0], values=[0.0, 1.0], flags=[8 | 0x1000000], data=[0.5, 0.25, 20000, 0], refs=[2])
    @test_throws ArgumentError Diff3D.parse_fbx(_rv_fbx(Dict("X" => c)); key_interpolation=:fbx)
end

@testset "review: save_usdz reads name-based and :quaternion tracks as USDZExporter does" begin
    root = Group(); root.name = "root"
    cube = Mesh(BoxGeometry(), MeshStandardMaterial(); name="cube"); add!(root, cube)
    scene = Scene(); add!(scene, root)
    q2 = [0.0, sin(0.4), 0.0, cos(0.4)]
    named = AnimationClip("n", AbstractKeyframeTrack[
        Diff3D.NamedKeyframeTrack("cube.position", :vector, [0.0, 1.0], [0.0, 0, 0, 1, 2, 3]),
        Diff3D.NamedKeyframeTrack("cube.quaternion", :quaternion, [0.0, 1.0], vcat([0.0, 0, 0, 1], q2)),
        Diff3D.NamedKeyframeTrack("cube.material.opacity", :number, [0.0, 1.0], [1.0, 0.5]),
        Diff3D.NamedKeyframeTrack("nobody.scale", :vector, [0.0, 1.0], [1.0, 1, 1, 2, 2, 2])])
    usda(clip) = mktempdir() do dir
        path = joinpath(dir, "a.usdz")
        save_usdz(path, scene; animations=[clip])
        String(read(path))
    end
    # buildAnimationTracks (USDZExporter.js:463-487) finds the node by name and keeps
    # position, quaternion and scale; other properties and unknown nodes are skipped.
    s = usda(named)
    @test occursin("xformOp:translate.timeSamples", s) && occursin("xformOp:orient.timeSamples", s)
    # The bound clip writes the same layer.
    @test usda(Diff3D.clip_bind(AnimationClip("n", named.tracks[1:2]), root)) == usda(AnimationClip("n", named.tracks[1:2]))
    for bad in (Diff3D.NamedKeyframeTrack("cube.position[x]", :number, [0.0], [1.0]),
                Diff3D.NamedKeyframeTrack("cube.scale", :number, [0.0], [1.0]))
        @test_throws ArgumentError usda(AnimationClip("b", AbstractKeyframeTrack[bad]))
    end
end

@testset "review: bezier=:resample refuses a track that would not fit in memory" begin
    mesh = Mesh(BoxGeometry(), MeshStandardMaterial()); scene = Scene(); add!(scene, mesh)
    # 1e9 seconds at 30 keys a second: 3e10 keys (240 GB), refused before any is made.
    tr = KeyframeTrack(mesh, :position, [0.0, 1.0e9], [Vec3(0.0, 0, 0), Vec3(1.0, 2, 0)]; interpolation=:bezier,
                       in_tangents=[-3e8, 0, -3e8, 0, -3e8, 0, 7e8, 1, 7e8, 2, 7e8, 0],
                       out_tangents=[3e8, 0, 3e8, 0, 3e8, 0, 1.3e9, 1, 1.3e9, 2, 1.3e9, 0])
    clips = [AnimationClip("b", AbstractKeyframeTrack[tr])]
    err = try
        save_gltf(tempname() * ".gltf", scene; animations=clips, bezier=:resample)
        nothing
    catch e
        e
    end
    @test err isa ArgumentError && occursin("at most 16777216", sprint(showerror, err))
    # A short track still resamples.
    tr2 = KeyframeTrack(mesh, :position, [0.0, 1.0], [Vec3(0.0, 0, 0), Vec3(1.0, 2, 0)]; interpolation=:bezier,
                        in_tangents=[-0.3, 0, -0.3, 0, -0.3, 0, 0.7, 1, 0.7, 2, 0.7, 0],
                        out_tangents=[0.3, 0, 0.3, 0, 0.3, 0, 1.3, 1, 1.3, 2, 1.3, 0])
    mktempdir() do dir
        save_gltf(joinpath(dir, "a.gltf"), scene; animations=[AnimationClip("b", AbstractKeyframeTrack[tr2])],
                  bezier=:resample)
        @test isfile(joinpath(dir, "a.gltf"))
    end
end

@testset "review: the player's loop mirror with the previous frame matches the action mixer" begin
    # On an irregular frame sequence (multiples of 1/1024 s, so sums are exact), the
    # player's clip time (_animation_loop_time with the previous frame) sampled through
    # the track equals the stateful AnimationActionMixer's value on every frame, for
    # every loop mode, repetitions 0-4 and infinite, clamping and time scale; the
    # mixer follows three.js AnimationAction._updateTime (AnimationAction.js:780-870;
    # a 216-configuration, 702-frame replay against three.js r186 and the exported page
    # in headless Chromium agreed on every frame).
    dts = [(5 + (37 * k) % 76) / 1024 for k in 1:300]
    nmis = 0
    for loop in (:once, :repeat, :pingpong), reps in (0, 1, 2, 3, 4, -1), clamp in (false, true),
        ts in (0.5, -0.5, 1.0, -1.0, 2.0, -2.0)
        m = Group(); m.position = Vec3(-5.0, 0.0, 0.0)
        tr = KeyframeTrack(m, :position, [0.0, 0.3, 1.0], [Vec3(0.0, 0, 0), Vec3(7.0, 0, 0), Vec3(10.0, 0, 0)])
        mixer = Diff3D.AnimationActionMixer()
        a = Diff3D.mixer_clip_action(mixer, AnimationClip("c", 1.0, AbstractKeyframeTrack[tr]))
        Diff3D.action_set_loop!(a, loop, reps); a.clamp_when_finished = clamp; a.time_scale = ts
        Diff3D.action_play!(a)
        t = 0.0
        for dt in dts
            prev = t
            t += dt
            mixer_update!(mixer, dt)
            ct = Diff3D._animation_loop_time(t * ts, 1.0, loop, reps, clamp; previous=prev * ts)
            want = ct === nothing ? -5.0 : sample_track(tr, ct).x
            nmis += abs(m.position.x - want) > 1e-9
        end
    end
    @test nmis == 0
end
