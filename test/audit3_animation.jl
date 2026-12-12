using Test, Diff3D

# Oracle numbers below come from three.js r186 (0.186.0) evaluated in node with
# Float64Array buffers; file:line references are to that source tree.

_audit3_q(q::Quaternion) = [q.x, q.y, q.z, q.w]

@testset "audit3 animation: smooth interpolation matches three.js CubicInterpolant" begin
    # Non-uniform keys: three.js CubicInterpolant.intervalChanged_/interpolate_
    # (src/math/interpolants/CubicInterpolant.js:38-160) with the default
    # ZeroCurvatureEnding. Expected values printed by node for
    # new CubicInterpolant(times, values, 1).evaluate(t).
    times = [0.0, 0.3, 1.0, 2.5, 2.7]
    values = [0.0, 1.0, -2.0, 4.0, 3.5]
    queries = [-0.5, 0.0, 0.1, 0.3, 0.65, 1.0, 1.7, 2.5, 2.6, 2.7, 3.0]
    expected = [0.0, 0.0, 0.417989417989418, 1.0, -0.529166666666667, -2.0,
                0.541333333333333, 4.0, 3.83125, 3.5, 3.5]
    for (t, e) in zip(queries, expected)
        @test interpolate_catmull_rom(times, values, t) ≈ e atol=1e-14
    end

    # The :cubic keyframe tracks are three.js InterpolateSmooth tracks
    # (KeyframeTrack.InterpolantFactoryMethodSmooth, KeyframeTrack.js:180).
    obj = Group()
    number = NumberKeyframeTrack(obj, "position[y]", times, values; interpolation=:cubic)
    vector = KeyframeTrack(obj, :position, times,
                           [Vec3(v, -v, 2v) for v in values]; interpolation=:cubic)
    for (t, e) in zip(queries, expected)
        @test sample_track(number, t) ≈ e atol=1e-14
        sample = sample_track(vector, t)
        @test sample.x ≈ e atol=1e-14
        @test sample.y ≈ -e atol=1e-14
        @test sample.z ≈ 2e atol=1e-14
    end
    mixer = AnimationMixer(AnimationClip("smooth", AbstractKeyframeTrack[number]; loop=:once))
    # An interior interval has real neighbours, so the action endings
    # (tested below) do not change it.
    mixer_set_time!(mixer, 1.7)
    @test obj.position.y ≈ 0.541333333333333 atol=1e-14

    # Evenly spaced keys keep the uniform Catmull-Rom curve: interior tangents
    # (v[k+1] - v[k-1]) / 2 = 2 and 4 around [1, 2] for keys 0, 1, 4, 9, and
    # the Hermite midpoint is (1 + 4) / 2 + (2 - 4) / 8 = 2.25.
    @test interpolate_catmull_rom([0.0, 1.0, 2.0, 3.0], [0.0, 1.0, 4.0, 9.0], 1.5) ≈ 2.25 atol=1e-14
    @test interpolate_catmull_rom(Float32[0, 1, 2, 3], Float32[0, 1, 4, 9], 1.5f0) isa Float32
end

@testset "audit3 animation: quaternion slerp returns the key itself on an interior key" begin
    # three.js Interpolant.evaluate selects the interval starting at an exact
    # key, and QuaternionLinearInterpolant.interpolate_ (QuaternionLinearInterpolant.js:24)
    # calls Quaternion.slerpFlat with alpha 0, which yields that key. The
    # previous key lies in the opposite hemisphere here (dot = -0.8).
    obj = Group()
    keys = [Quaternion(0.0, 0.0, 0.0, 1.0), Quaternion(0.0, 0.6, 0.0, -0.8),
            Quaternion(0.28, 0.0, 0.96, 0.0)]
    track = QuaternionKeyframeTrack(obj, :quaternion, [0.0, 1.0, 2.0], keys)
    @test _audit3_q(sample_track(track, 1.0)) == [0.0, 0.6, 0.0, -0.8]
    @test _audit3_q(sample_track(track, 0.5)) ≈ [0.0, -0.31622776601683794, 0.0, 0.9486832980505139] atol=1e-15
    @test _audit3_q(sample_track(track, 1.25)) ≈
          [0.10715136106222514, 0.5543277195067721, 0.3673760950704862, -0.7391036260090295] atol=1e-15
    step = QuaternionKeyframeTrack(obj, :quaternion, [0.0, 1.0, 2.0], keys; interpolation=:step)
    @test _audit3_q(sample_track(step, 1.0)) == [0.0, 0.6, 0.0, -0.8]
end

@testset "audit3 animation: glTF cubic quaternion normalizes on the first key" begin
    # GLTFLoader.js:2136-2215: copySampleValue_ (raw key) is used only outside
    # the keyed range; at t == times[1] Interpolant.evaluate interpolates with
    # p = 0 and GLTFCubicSplineQuaternionInterpolant normalizes the result.
    obj = Group()
    zero = Quaternion(0.0, 0.0, 0.0, 0.0)
    track = CubicSplineQuaternionKeyframeTrack(
        obj, :quaternion, [0.0, 1.0],
        [Quaternion(0.0, 0.0, 0.0, 2.0), Quaternion(0.0, 0.0, 1.2, 1.6)],
        [zero, zero], [zero, zero])
    @test _audit3_q(sample_track(track, -1.0)) == [0.0, 0.0, 0.0, 2.0]
    @test _audit3_q(sample_track(track, 0.0)) == [0.0, 0.0, 0.0, 1.0]
    @test _audit3_q(sample_track(track, 0.5)) ≈ [0.0, 0.0, 0.31622776601683794, 0.9486832980505139] atol=1e-15
    @test _audit3_q(sample_track(track, 1.0)) == [0.0, 0.0, 1.2, 1.6]
    @test _audit3_q(sample_track(track, 2.0)) == [0.0, 0.0, 1.2, 1.6]
end

@testset "audit3 animation: clip duration from keys starts at zero" begin
    # three.js AnimationClip.resetDuration (AnimationClip.js:302) starts from
    # duration = 0, so keys that all lie before zero give a zero-length clip;
    # node: duration 0, and mixer.update(0.5) leaves position.x = 5.
    obj = Group()
    track = NumberKeyframeTrack(obj, "position[x]", [-2.0, -1.0], [3.0, 5.0])
    clip = AnimationClip("negative", AbstractKeyframeTrack[track])
    @test clip.duration == 0.0
    mixer_update!(AnimationMixer(clip), 0.5)
    @test obj.position.x == 5.0
    @test AnimationClip("partial", AbstractKeyframeTrack[
        NumberKeyframeTrack(obj, "position[y]", [-1.0, 0.75], [0.0, 1.0])]).duration == 0.75
end

function _audit3_mixer_update_allocations(mixer)
    mixer_update!(mixer, 0.016)
    return @allocated mixer_update!(mixer, 0.016)
end

@testset "audit3 animation: mixer updates do not allocate" begin
    times = collect(range(0.0, 2.0; length=24))
    vectors = [Vec3(sin(t), cos(t), t) for t in times]
    rotations = [quat_from_euler(0.1t, 0.2t, 0.3t) for t in times]
    weights = [[sin(t), cos(t), t] for t in times]
    texture = Texture(ones(Float64, 2, 2, 3))
    mesh = Mesh(BoxGeometry(), MeshStandardMaterial(map=texture);
                morph_target_influences=[0.0, 0.0, 0.0])
    group = Group()
    add!(group, mesh)
    bone = Bone()
    camera = PerspectiveCamera()
    light = PointLight()
    tracks = AbstractKeyframeTrack[
        KeyframeTrack(group, :position, times, vectors),
        KeyframeTrack(group, :scale, times, vectors; interpolation=:cubic),
        KeyframeTrack(mesh, :rotation, times, vectors; interpolation=:step),
        QuaternionKeyframeTrack(bone, :quaternion, times, rotations),
        QuaternionKeyframeTrack(mesh, :quaternion, times, rotations; interpolation=:step),
        NumberKeyframeTrack(bone, "position[y]", times, sin.(times)),
        NumberKeyframeTrack(group, "visible", times, sin.(times)),
        NumberKeyframeTrack(camera, :fov, times, 0.8 .+ 0.1 .* sin.(times)),
        NumberKeyframeTrack(light, "color[g]", times, 0.5 .+ 0.1 .* sin.(times)),
        KeyframeTrack(light, "color", times, [Vec3(0.5, 0.5 + 0.1sin(t), 0.5) for t in times]),
        NumberKeyframeTrack(mesh, "quaternion.y", times, 0.1 .* sin.(times)),
        NumberKeyframeTrack(group, "morphTargetInfluences[1]", times, sin.(times)),
        NumberKeyframeTrack(mesh, "material.map.offset.x", times, sin.(times)),
        MorphWeightsKeyframeTrack(group, :morph_target_influences, times, weights),
        CubicSplineKeyframeTrack(bone, :scale, times, vectors, vectors, vectors),
        CubicSplineQuaternionKeyframeTrack(bone, :quaternion, times, rotations,
                                           rotations, rotations),
        CubicSplineMorphWeightsKeyframeTrack(mesh, :morph_target_influences, times,
                                             weights, weights, weights),
    ]
    for track in tracks
        mixer = AnimationMixer(AnimationClip("one", AbstractKeyframeTrack[track]))
        if Base.JLOptions().opt_level > 0
            @test _audit3_mixer_update_allocations(mixer) == 0
        end
    end
    mixer = AnimationMixer(AnimationClip("all", tracks); loop=:pingpong)
    if Base.JLOptions().opt_level > 0
        @test _audit3_mixer_update_allocations(mixer) == 0
    end
    @test mesh.material.map.offset.x == sample_track(tracks[13], mixer.sample_time)
end

function _audit3_smooth_mixer_x(loop, repetitions, dt, steps)
    obj = Group()
    track = NumberKeyframeTrack(obj, "position[x]", [0.0, 0.3, 1.0, 1.6, 2.0],
                                [0.0, 1.0, -2.0, 4.0, 0.5]; interpolation=:cubic)
    mixer = AnimationMixer(AnimationClip("smooth", AbstractKeyframeTrack[track]);
                           loop=loop, repetitions=repetitions)
    xs = Float64[]
    for k in 1:maximum(steps)
        mixer_update!(mixer, dt)
        k in steps && push!(xs, obj.position.x)
    end
    return xs
end

@testset "audit3 animation: mixer cubic tracks use the action endings" begin
    # AnimationAction._updateTime/_setEndings (AnimationAction.js:742-917) set
    # the CubicInterpolant endings per loop (CubicInterpolant.js:40-118):
    # ZeroSlope for LoopOnce and LoopPingPong, ZeroSlope at the first start and
    # the last end of LoopRepeat, WrapAround across loop seams. Expected values
    # are obj.position.x after k calls of mixer.update(dt) in node (r186),
    # clip times [0, 0.3, 1, 1.6, 2], values [0, 1, -2, 4, 0.5].
    @test _audit3_smooth_mixer_x(:once, -1, 0.07, [1, 3, 24, 27]) ≈
          [0.14388888888888896, 0.8050000000000002, 3.723999999999993, 1.415148437499986] atol=1e-12
    @test _audit3_smooth_mixer_x(:repeat, -1, 0.07, [1, 24, 31, 51, 55]) ≈
          [0.14388888888888896, 3.7133333333333263, 0.5128783068783138, 3.943649553571435,
           1.836914062499972] atol=1e-12
    @test _audit3_smooth_mixer_x(:repeat, 2, 0.07, [31, 51, 55]) ≈
          [0.5128783068783138, 3.943649553571435, 1.8857421874999725] atol=1e-12
    @test _audit3_smooth_mixer_x(:repeat, 3, -0.07, [2, 10, 30, 40]) ≈
          [1.7155208333333354, 1.1674107142857046, 1.257812500000015, -0.21825396825399535] atol=1e-12
    @test _audit3_smooth_mixer_x(:pingpong, -1, 0.07, [1, 24, 31, 34]) ≈
          [0.14388888888888896, 3.723999999999993, 2.1310703125000163, 3.990062500000002] atol=1e-12
    # Sampling a track directly keeps the CubicInterpolant default
    # (ZeroCurvatureEnding), as new CubicInterpolant(...).evaluate does.
    track = NumberKeyframeTrack(Group(), "position[x]", [0.0, 0.3, 1.0, 1.6, 2.0],
                                [0.0, 1.0, -2.0, 4.0, 0.5]; interpolation=:cubic)
    @test sample_track(track, 0.1) == interpolate_catmull_rom(track.times, track.values, 0.1)
end

@testset "audit3 animation: web player smooth tracks match interpolate_catmull_rom" begin
    # The exported player's sampleTrack/catmull3/catmullN must evaluate the
    # same three.js CubicInterpolant curve as the Julia side. This needs a
    # JavaScript engine, so it runs only where `node` is installed.
    node = Sys.which("node")
    if node === nothing
        @test_skip "node is not installed"
    else
        scene = Scene()
        add!(scene, Mesh(BoxGeometry(), MeshBasicMaterial()))
        file = tempname() * ".html"
        save_webgl_html(file, [WebGLExportCase("smooth", "Smooth", "", scene)])
        html = read(file, String)
        rm(file; force=true)
        helper = r"^\s*(const (mix|mix3|sub3|scale3|add3|scaleN|addN|mixN|norm4)=|function (hermite3|catmull3|hermiteN|catmullN|slerp|sampleTrack)\()"
        lines = filter(l -> occursin(helper, l), split(html, '\n'))
        @test count(l -> occursin("function catmull3(", l), lines) == 1
        @test count(l -> occursin("function catmullN(", l), lines) == 1
        @test count(l -> occursin("function sampleTrack(", l), lines) == 1
        times = [0.0, 0.3, 1.0, 2.5, 2.7]
        values = [0.0, 1.0, -2.0, 4.0, 3.5]
        queries = [0.1, 0.3, 0.65, 1.0, 1.7, 2.6]
        fmt(xs) = "[" * join((repr(Float64(x)) for x in xs), ",") * "]"
        vec3_values = reduce(vcat, ([v, -v, 2v] for v in values))
        @test count(l -> occursin(r"^\s*const mix=", l), lines) == 1
        script = """
        $(join(lines, "\n"))
        const times=$(fmt(times)), queries=$(fmt(queries));
        const number={times,values:$(fmt(values)),kind:"number",interpolation:"cubic"};
        const vec3={times,values:$(fmt(vec3_values)),kind:"vec3",interpolation:"cubic"};
        for(const t of queries){ const n=sampleTrack(number,t), v=sampleTrack(vec3,t);
          console.log([n[0],v[0],v[1],v[2]].join(" ")); }
        """
        js = tempname() * ".js"
        write(js, script)
        output = try
            read(`$node $js`, String)
        finally
            rm(js; force=true)
        end
        rows = [parse.(Float64, split(line)) for line in split(strip(output), '\n')]
        @test length(rows) == length(queries)
        for (t, row) in zip(queries, rows)
            e = interpolate_catmull_rom(times, values, t)
            @test row[1] ≈ e atol=1e-12
            @test row[2] ≈ e atol=1e-12
            @test row[3] ≈ -e atol=1e-12
            @test row[4] ≈ 2e atol=1e-12
        end
    end
end

@testset "audit3 animation: morph influence paths resolve target names" begin
    # three.js PropertyBinding.bind (PropertyBinding.js:661-684) maps the index
    # of morphTargetInfluences[...] through morphTargetDictionary before using
    # it as a number. node, dictionary {smile: 0, frown: 1, "0": 2}, keys
    # [0, 1] -> [0, 0.8], update(0.5):
    #   [frown] -> [0, 0.4, 0]; [0] -> [0, 0, 0.4]; [1] -> [0, 0.4, 0].
    mesh = Mesh(BoxGeometry(), MeshBasicMaterial();
                morph_target_influences=[0.0, 0.0, 0.0],
                morph_target_names=["smile", "frown", "0"])
    for (path, expected) in (("morphTargetInfluences[frown]", [0.0, 0.4, 0.0]),
                             ("morphTargetInfluences[0]", [0.0, 0.0, 0.4]),
                             ("morphTargetInfluences[1]", [0.0, 0.4, 0.0]))
        mesh.morph_target_influences = [0.0, 0.0, 0.0]
        track = NumberKeyframeTrack(mesh, path, [0.0, 1.0], [0.0, 0.8])
        mixer_set_time!(AnimationMixer(AnimationClip("m", AbstractKeyframeTrack[track])), 0.5)
        @test mesh.morph_target_influences ≈ expected atol=1e-15
    end
    # A track bound to a parent resolves the name on the descendant that has it.
    parent = Group()
    add!(parent, mesh)
    mesh.morph_target_influences = [0.0, 0.0, 0.0]
    track = NumberKeyframeTrack(parent, "morphTargetInfluences[smile]", [0.0, 1.0], [0.0, 0.8])
    @test track.component == 1
    mixer_set_time!(AnimationMixer(AnimationClip("p", AbstractKeyframeTrack[track])), 0.5)
    @test mesh.morph_target_influences ≈ [0.4, 0.0, 0.0] atol=1e-15
    @test_throws ArgumentError NumberKeyframeTrack(mesh, "morphTargetInfluences[blink]",
                                                   [0.0, 1.0], [0.0, 1.0])
end

@testset "Animation lookup treats opposite signed zeros as the same key" begin
    obj = Group()
    q = Quaternion(0.0, 0.0, 0.0, 1.0)
    neg = Quaternion(0.0, 0.0, 0.0, -1.0)
    zero_tangent = Quaternion(0.0, 0.0, 0.0, 0.0)
    for key in (0.0, -0.0)
        times = [-1.0, key, 1.0]
        first_key = [key, 1.0]
        flag = BooleanKeyframeTrack(obj, :visible, first_key, [true, false])
        label = StringKeyframeTrack(obj, :name, first_key, ["first", "last"])
        tangents = [zero_tangent, zero_tangent]
        spline = CubicSplineQuaternionKeyframeTrack(obj, :quaternion, first_key,
                                                     [q, neg], tangents, tangents)
        step = NumberKeyframeTrack(obj, "position[x]", times, [1.0, 2.0, 3.0];
                                   interpolation=:step)
        rot = QuaternionKeyframeTrack(obj, :quaternion, times, [q, neg, q])
        morph = MorphWeightsKeyframeTrack(obj, :morph_target_influences, times,
                                          [[0.0], [1.0], [2.0]]; interpolation=:step)
        cached = track_create_interpolant(step)
        for t in (-key, Float32(-key))
            @test sample_track(flag, t)
            @test sample_track(label, t) == "first"
            @test sample_track(spline, t) == q
            @test sample_track(step, t) == interpolant_evaluate(cached, t)[1] == 2.0
            @test sample_track(rot, t) == neg
            @test sample_track(morph, t) == Diff3D._sample_morph_weights!(Float64[], morph, t) == [1.0]
        end
        @test sample_track(step, prevfloat(key)) == 1.0
        @test sample_track(step, nextfloat(key)) == 2.0
    end
end

@testset "Cubic mixer tracks follow separate intervals across seeks and reversals" begin
    obj = Group()
    times = [0.0, 0.5, 1.25, 2.0]
    values = [2.0, -1.0, 3.0, 0.0]
    x = NumberKeyframeTrack(obj, "position[x]", times, values; interpolation=:cubic)
    y = NumberKeyframeTrack(obj, "position[y]", times[2:3], values[2:3]; interpolation=:cubic)
    mixer = AnimationMixer(AnimationClip("seek", AbstractKeyframeTrack[x, y]; loop=:pingpong))
    expected(tr) = CubicInterpolant(tr.times, tr.values, 1;
                                     ending_start=:zero_slope, ending_end=:zero_slope)
    cx, cy = expected(x), expected(y)
    for t in (0.0, 0.5, 0.55, 0.7, 1.25, 1.5, 2.0, 1.0, 0.1, 0.0, 0.9)
        mixer_set_time!(mixer, t)
        @test obj.position.x ≈ interpolant_evaluate(cx, t)[1]
        @test obj.position.y ≈ interpolant_evaluate(cy, t)[1]
    end
end

@testset "Morph weight sampling keeps finite blends of opposite extremes" begin
    m = floatmax(Float64)
    track = MorphWeightsKeyframeTrack(Group(), :morph_target_influences, [0.0, 1.0],
                                     [[m, -m, 1.0], [-m, m, 3.0]])
    out = Float64[]
    for t in (0.0, 0.25, 0.5, 0.75, 1.0)
        expected = [m * (1 - 2t), m * (2t - 1), 1 + 2t]
        @test all(isapprox.(sample_track(track, t), expected))
        @test Diff3D._sample_morph_weights!(out, track, t) === out
        @test all(isapprox.(out, expected))
        @test all(isfinite, out)
    end
end

@testset "Linear and quaternion tracks with wide time spans" begin
    m = floatmax(Float64)
    times = [-m, m]
    obj = Group()
    number = NumberKeyframeTrack(obj, "position[x]", times, [1.0, 5.0])
    morph = MorphWeightsKeyframeTrack(obj, :morph_target_influences, times, [[1.0], [5.0]])
    q0 = Quaternion(0.0, 0.0, 0.0, 1.0)
    q1 = Quaternion(0.0, 1.0, 0.0, 0.0)
    rotation = QuaternionKeyframeTrack(obj, :quaternion, times, [q0, q1])
    linear = track_create_interpolant(number)
    quaternion = track_create_interpolant(rotation)
    for (t, weight) in ((0.0, 0.5), (m / 2, 0.75), (-m / 2, 0.25))
        expected = 1.0 + 4weight
        @test sample_track(number, t) == interpolant_evaluate(linear, t)[1] == expected
        @test sample_track(morph, t) == [expected]
        @test Diff3D._sample_morph_weights!(Float64[], morph, t) == [expected]
        q = _audit3_q(quat_slerp(q0, q1, weight))
        @test _audit3_q(sample_track(rotation, t)) ≈ q
        @test interpolant_evaluate(quaternion, t) ≈ q
    end
    keys = [typemin(Int), typemax(Int)]
    @test interpolant_evaluate(LinearInterpolant(keys, [0, 1], 1), 0)[1] ≈ 0.5
end

@testset "Cubic tangent weights depend on interval ratios across time scales" begin
    m = floatmax(Float64)
    tiny = nextfloat(0.0)
    for (times, reference, t, u) in (([-m, m], [-1.0, 1.0], m / 2, 0.5),
                                    ([-m, m / 2, m], [-1.0, 0.5, 1.0], 0.0, 0.0),
                                    ([-m, -m / 2, m], [-1.0, -0.5, 1.0], -m * 0.75, -0.75),
                                    ([0.0, 3tiny, 6tiny], [0.0, 3.0, 6.0], tiny, 1.0))
        values = [2.0, -1.0, 5.0][1:length(times)]
        @test interpolate_catmull_rom(times, values, t) ≈
              interpolate_catmull_rom(reference, values, u)
        for ending in (:zero_curvature, :zero_slope, :wrap_around)
            it = CubicInterpolant(times, values, 1; ending_start=ending, ending_end=ending)
            ref = CubicInterpolant(reference, values, 1; ending_start=ending, ending_end=ending)
            @test interpolant_evaluate(it, t) ≈ interpolant_evaluate(ref, u)
        end
    end
    @test interpolate_catmull_rom([typemin(Int), typemax(Int)], [0.0, 1.0], 0) ≈ 0.5
end

@testset "glTF cubic splines scale derivatives without overflowing intermediate products" begin
    m = floatmax(Float64)
    times = [-m, m]
    obj = Group()
    zeros3 = fill(Vec3(), 2)
    pos = CubicSplineKeyframeTrack(obj, :position, times, [Vec3(), Vec3(2.0, 4.0, 6.0)],
                                   zeros3, zeros3)
    @test sample_track(pos, 0.0) == Vec3(1.0, 2.0, 3.0)
    zeros4 = fill(Quaternion(0.0, 0.0, 0.0, 0.0), 2)
    rotations = [Quaternion(0.0, 0.0, 0.0, 1.0), Quaternion(0.0, 1.0, 0.0, 0.0)]
    rot = CubicSplineQuaternionKeyframeTrack(obj, :quaternion, times, rotations, zeros4, zeros4)
    @test _audit3_q(sample_track(rot, 0.0)) ≈ [0.0, sqrt(0.5), 0.0, sqrt(0.5)]
    for (keys, tangent, t) in ((times, 1.0, 0.0), ([0.0, 2.0], m, 1.0))
        track = CubicSplineMorphWeightsKeyframeTrack(obj, :morph_target_influences,
                    keys, [[0.0], [0.0]], [[0.0], [0.0]], [[tangent], [0.0]])
        # At the midpoint h10 = 1/8, and the unweighted tangent is 2m.
        @test sample_track(track, t) == [m / 4]
        @test Diff3D._sample_morph_weights!(Float64[], track, t) == [m / 4]
    end
end

@testset "Bezier time inversion is invariant under very large time scales" begin
    function curve(scale, mid)
        NumberKeyframeTrack(Group(), "position[x]", [-scale, scale], [0.0, 1.0];
                            interpolation=:bezier,
                            in_tangents=[-scale, 0.0, mid * scale, 2/3],
                            out_tangents=[-mid * scale, 1/3, scale, 1.0])
    end
    m = floatmax(Float64)
    for mid in (1/3, 0.8)
        ref = curve(1.0, mid)
        track = curve(m, mid)
        cached = track_create_interpolant(track)
        for u in (-0.75, -0.5, 0.0, 0.25, 0.5, 0.75)
            expected = sample_track(ref, u)
            @test sample_track(track, m * u) ≈ expected
            @test interpolant_evaluate(cached, m * u)[1] ≈ expected
        end
    end
end
