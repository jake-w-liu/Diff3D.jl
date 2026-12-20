using Diff3D, Test
using Diff3D: clip_make_additive, AnimationActionMixer, mixer_clip_action, action_play!, mixer_set_time!, mixer_stop_all_action!, mat4_decompose, compute_local_matrix

# The exported player against the CPU renderers for the features it gained in 2.1: additive
# clips (AnimationActionMixer) and displacement maps on morphed and skinned meshes
# (_prepare_displaced_render_meshes!). The page's own functions run under node.

function _posed_page(scene, clips=AnimationClip[])
    file = tempname() * ".html"
    save_webgl_html(file, [WebGLExportCase("posed", "Posed", "", scene; animations=clips)]; chrome=false)
    html = read(file, String)
    rm(file; force=true)
    return html
end

# The named top-level functions and one-line constants of the page's script.
function _posed_source(html, names)
    lines = split(html, '\n')
    return join(map(names) do name
        k = findfirst(l -> startswith(l, "  function $name(") || startswith(l, "  const $name="), lines)
        k === nothing && error("viewer definition $name not found")
        endswith(rstrip(lines[k]), r"[};]") && return String(lines[k])
        stop = findnext(==("  }"), lines, k + 1)
        join(lines[k:stop], "\n")
    end, "\n")
end

function _posed_node(source, body)
    node = Sys.which("node")
    node === nothing && return nothing
    path = tempname() * ".js"
    try
        write(path, source * "\n" * body)
        return Diff3D._json_parse(read(`$node $path`, String))
    finally
        rm(path; force=true)
    end
end

const _POSED_PLAYER = [
    "mix", "mix3", "sub3", "scale3", "add3", "scaleN", "addN", "mixN", "norm4", "catmull3",
    "hermiteN", "catmullN", "slerp", "eulerToQuat", "sampleTrack", "cubicEndings",
    "clipTime", "assignComponent", "copyInto", "setRenderableAnim", "setNodeAnim",
    "applyAnimations"]
const _POSED_ADDITIVE = ["quatMul", "orderedClips", "offsetAnim", "cameraAnimValue",
                         "nodeAnimValue", "addAnim"]

@testset "exported additive clips match AnimationActionMixer" begin
    mesh = Mesh(BoxGeometry(), MeshStandardMaterial(opacity=0.5, transparent=true, roughness=0.3))
    mesh.position = Vec3(1.0, 2.0, 3.0)
    mesh.scale = Vec3(1.0, 1.5, 2.0)
    scene = Scene()
    add!(scene, mesh)
    qx(a) = Quaternion(sin(a / 2), 0.0, 0.0, cos(a / 2))
    qy(a) = Quaternion(0.0, sin(a / 2), 0.0, cos(a / 2))
    tracks(shift, turn, fade) = AbstractKeyframeTrack[
        KeyframeTrack(mesh, :position, [0.0, 1.0], [Vec3(0.0, 0.0, 0.0), shift]),
        QuaternionKeyframeTrack(mesh, :quaternion, [0.0, 1.0], [qx(0.0), turn]),
        NumberKeyframeTrack(mesh, "material.opacity", [0.0, 1.0], [0.1, fade])]
    walk = AnimationClip("walk", tracks(Vec3(2.0, 0.0, 1.0), qx(1.1), 0.6))
    # An additive clip listed before the normal one still plays on top of it.
    nod = clip_make_additive(AnimationClip("nod", tracks(Vec3(0.0, 0.7, 0.0), qy(0.8), 0.3)))
    lean = clip_make_additive(AnimationClip("lean", AbstractKeyframeTrack[
        NumberKeyframeTrack(mesh, "scale.y", [0.0, 1.0], [1.0, 1.4])]))
    clips = [nod, walk, lean]
    html = _posed_page(scene, clips)
    @test occursin("\"blendMode\":\"additive\"", html)
    @test all(r -> occursin(last(r), html), Diff3D._WEB_ADDITIVE_CLIP_REWRITES)
    # A page without additive clips keeps the plain player.
    @test !occursin("orderedClips", _posed_page(scene, [walk]))

    times = [0.0, 0.25, 0.6, 0.99]
    json = join(Diff3D._web_clip_json.(clips), ",")
    body = """
    const noop=()=>{}, resetCameraAnim=noop, resetLightAnim=noop, updateTransformGraph=noop, updateBoneGraph=noop,
      updateViewAndLightPoses=noop, updateMorph=noop, updateSkin=noop, setTextureAnim=()=>false, textureAnimTarget=()=>null,
      glossinessFromShininess=noop, shininessFromGlossiness=noop, M4={ident:()=>null,trs:()=>null,mul:()=>null};
    const o={id:$(mesh.id),opacity:0.5,basePosition:[1,2,3],baseEuler:[0,0,0],baseScale:[1,1.5,2],baseQuaternion:[0,0,0,1],visibilityStates:[],materialAnimated:true};
    const resetRenderableAnim=x=>{ x.opacity=0.5; }, objectById=new Map([[o.id,[o]]]), morphById=new Map(), lightById=new Map(), cameraById=new Map(), nodeById=new Map(), visibilityById=new Map();
    const c={materialAnimationMarked:true,animations:[$json],objects:[o],
      animationTargets:{objectById,morphById,lightById,cameraById,nodeById,visibilityById}};
    console.log(JSON.stringify($(repr(times)).map(t=>{ applyAnimations(c,t); return [...o.animPos,...o.animQuat,...o.animScale,o.opacity]; })));
    """
    player = _posed_node(_posed_source(html, [_POSED_PLAYER; _POSED_ADDITIVE]), body)
    if player === nothing
        @test_skip "node is not installed"
    else
        for (t, got) in zip(times, player)
            mixer = AnimationActionMixer()
            foreach(c -> action_play!(mixer_clip_action(mixer, c)), clips)
            mixer_set_time!(mixer, t)
            _, q, _ = mat4_decompose(compute_local_matrix(mesh))
            p, s = mesh.position, mesh.scale
            want = [p.x, p.y, p.z, q.x, q.y, q.z, q.w, s.x, s.y, s.z, mesh.material.opacity]
            got = Float64.(got)
            sign(got[7]) == sign(want[7]) || (got[4:7] .*= -1)
            @test got ≈ want atol=1e-9
            mixer_stop_all_action!(mixer)
        end
    end
end

@testset "Every skin follows its shared bone's animated ancestry" begin
    for in_scene in (true, false)
        scene, rig, joint, tip = Scene(), Group(), Bone(), Bone()
        in_scene && add!(scene, rig)
        add!(rig, joint)
        add!(joint, tip)
        joint.position = Vec3(0.25, 0.0, 0.0)
        tip.position = Vec3(0.5, 0.0, 0.0)
        geometry = PlaneGeometry()
        count = geometry.n_vertices
        # The second skin has a different inverse bind matrix for the same tip.
        for shift in (0.0, -0.75)
            skeleton = Skeleton([tip, joint], [mat4_translation(shift, 0.0, 0.0), Mat4()])
            add!(scene, SkinnedMesh(geometry, MeshBasicMaterial(), skeleton,
                                   fill((1, 1, 1, 1), count), fill((1.0, 0.0, 0.0, 0.0), count);
                                   cast_shadow=true))
        end
        clips = [AnimationClip("move", [KeyframeTrack(rig, :position,
                    [0.0, 1.0], [Vec3(), Vec3(2.0, 0.0, 0.0)])])]
        @test Diff3D._web_has_animated_shadow_drawable(scene, clips)
        html = _posed_page(scene, clips)
        data = match(r"const DATA = (\{.*\});\n", html).captures[1]
        nodes = Diff3D._json_parse(String(data))["cases"][1]["nodes"]
        @test length(filter(n -> n["id"] == rig.id, nodes)) == 1
        source = _posed_source(html, [_POSED_PLAYER; "buildNode"; "animationTargets";
                                      "updateTransformGraph"; "updateBoneGraph"; "skinMatrices"])
        matrices = match(r"(?s)  const M4 = \{.*?\n  \};", html).match
        body = """
        $matrices
        const c=($data).cases[0], MAX_BONES=2, eachCamera=()=>{}, updateViewAndLightPoses=()=>{},
              updateMorph=()=>{}, updateSkin=()=>{};
        c.nodes.forEach(buildNode);
        for(const o of c.objects){ buildNode(o); o.skin.bones.forEach(buildNode); o.shaderSkin=true; }
        c.materialAnimationMarked=true;
        c.animationTargets=animationTargets(c);
        console.log(JSON.stringify([0.25,0.75,1].map(t=>{
          applyAnimations(c,t);
          return c.objects.map(o=>skinMatrices(o)[12]);
        })));
        """
        got = _posed_node(source, body)
        got === nothing ? (@test_skip "node is not installed") :
            (@test got == [[1.25, 0.5], [2.25, 1.5], [0.75, 0.0]])
    end
end

@testset "per-axis normal scales switch the viewer's uniforms" begin
    map = DataTexture(fill(0.5, 2, 2, 3); colorspace=:linear)
    function page(scale; wireframe=false, clips=m -> AnimationClip[])
        mesh = Mesh(BoxGeometry(), MeshStandardMaterial(normal_map=map, normal_scale=scale,
                                                        wireframe=wireframe))
        scene = Scene()
        add!(scene, mesh)
        return _posed_page(scene, clips(mesh))
    end
    axis(m) = [AnimationClip("a", AbstractKeyframeTrack[
        NumberKeyframeTrack(m, "material.normalScale.y", [0.0, 1.0], [0.1, 0.9])])]
    # A lit wireframe runs the mesh program too, so its pair needs the vec2 uniform as well.
    for html in (page(Vec2(0.5, -1.0)), page(Vec2(0.5, -1.0); wireframe=true),
                 page(0.5; clips=axis))
        @test all(r -> occursin(last(r), html), Diff3D._WEB_NORMAL_SCALE_XY_REWRITES)
    end
    for html in (page(0.5), page(Vec2(0.5, 0.5)))
        @test !occursin("scalePair", html) && occursin("\"normalScale\":0.5", html)
    end
end

@testset "normal-scale tracks preserve the two axes and the original representation" begin
    for scale in (0.5, Vec2(0.5, 0.5), Vec2(0.25, -0.75))
        mesh = Mesh(BoxGeometry(), MeshPhysicalMaterial(normal_scale=scale,
                                                       clearcoat_normal_scale=scale))
        sx, sy = scale isa Vec2 ? (scale.x, scale.y) : (scale, scale)
        tracks = AbstractKeyframeTrack[
            Diff3D.NamedKeyframeTrack(".material.normalScale", :vector,
                [0.0, 1.0], [0.0, 0.0, 1.0, -0.5]),
            Diff3D.NamedKeyframeTrack(".material.clearcoatNormalScale[y]", :number,
                [0.0, 1.0], [0.0, 1.0])]
        clip = Diff3D.clip_bind(AnimationClip("scale", tracks), mesh)
        simple = AnimationMixer(clip)
        mixer_set_time!(simple, 0.5)
        @test mesh.material.normal_scale == Vec2(0.5, -0.25)
        @test mesh.material.clearcoat_normal_scale == Vec2(sx, 0.5)
        Diff3D.mixer_stop!(simple)
        @test mesh.material.normal_scale === scale
        @test mesh.material.clearcoat_normal_scale === scale

        offsets = clip_make_additive(clip)
        mixer = AnimationActionMixer()
        action_play!(mixer_clip_action(mixer, offsets))
        mixer_set_time!(mixer, 0.5)
        @test mesh.material.normal_scale == Vec2(sx + 0.5, sy - 0.25)
        @test mesh.material.clearcoat_normal_scale == Vec2(sx, sy + 0.5)
        mixer_stop_all_action!(mixer)
        @test mesh.material.normal_scale === scale
        @test mesh.material.clearcoat_normal_scale === scale
    end
end

@testset "array uniforms flatten in element order" begin
    numbers = Diff3D._web_shader_numbers
    @test numbers("weights", (1, (Vec2(2.0, 3.0), [4, 5]))) == Float64.(1:5)
    data = fill(Vec3(1.0, 2.0, 3.0), 1000)
    @test numbers("colors", data) == repeat([1.0, 2.0, 3.0], 1000)
    @test_throws ArgumentError numbers("weights", (1, ()))
    @test_throws ArgumentError numbers("colors", [nothing])
end

@testset "exported displacement maps follow the pose" begin
    heights = DataTexture(reshape([0.1 0.9; 0.6 0.3], 2, 2, 1) .* ones(1, 1, 3); colorspace=:linear)
    material = MeshStandardMaterial(displacement_map=heights, displacement_scale=0.4, displacement_bias=-0.05)
    geometry = SphereGeometry(radius=1.0, width_segments=6, height_segments=4)
    n = geometry.n_vertices
    set_attribute!(geometry, :morphPosition0, [0.3 * sin(i) for i in 1:3n], 3)
    set_attribute!(geometry, :morphNormal0, [0.2 * cos(i) for i in 1:3n], 3)
    mesh = Mesh(geometry, material; morph_target_influences=[0.7])
    scene = Scene()
    add!(scene, mesh)
    html = _posed_page(scene)
    @test all(r -> occursin(last(r), html), Diff3D._WEB_POSED_DISPLACEMENT_REWRITES)
    still = Scene()
    add!(still, Mesh(SphereGeometry(), material))
    @test !occursin("displaceVertices", _posed_page(still))
    data = Diff3D._json_parse(String(match(r"const DATA = (\{.*\});\n", html).captures[1]))
    object = data["cases"][1]["objects"][1]
    @test length(object["displacement"]) == n

    # The CPU renderers' posing: morph, then displace.
    drawn = Mesh[mesh]
    Diff3D._prepare_morph_render_meshes!(drawn)
    Diff3D._prepare_displaced_render_meshes!(drawn)
    posed = drawn[1].geometry
    @test !(posed.positions ≈ Diff3D._displaced_geometry(geometry, material).positions)
    js(x) = sprint(Diff3D._js_write_array, Float64.(x))
    body = """
    const morphUpload=()=>{}, o={hasMorphTargets:true,morphDirty:true,morphWeights:[0.7],basePositions:$(js(geometry.positions)),baseNormals:$(js(geometry.normals)),
      morphTargets:[$(js([0.3 * sin(i) for i in 1:3n]))],baseMorphNormals:[$(js([0.2 * cos(i) for i in 1:3n]))],displacement:$(js(object["displacement"]))};
    updateMorph(o); console.log(JSON.stringify(Array.from(o.positions)));
    """
    got = _posed_node(_posed_source(html, ["morphScratch", "sameMorphWeights", "normalizeTriples",
                                           "displaceVertices", "updateMorph"]), body)
    got === nothing ? (@test_skip "node is not installed") :
        (@test Float64.(got) ≈ posed.positions atol=1e-9)
end
