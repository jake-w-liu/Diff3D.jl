using Test, Diff3D, SHA, ForwardDiff

# Remaining three.js r186 core gaps (Diff3D 2.1). Oracle numbers come from
# three.js r186 (0.186.0) run under Node; file:line references are to that
# tree (src/ and examples/jsm/). Keyframe buffers were Float64Array
# (KeyframeTrack.prototype.TimeBufferType/ValueBufferType), as Diff3D stores
# them.

# Elementwise comparison of oracle rows: strings, symbols and Bools exactly,
# numbers to `atol`.
function _rows_match(got, want; atol=1e-12)
    length(got) == length(want) || return false
    for (g, w) in zip(got, want)
        length(g) == length(w) || return false
        for (x, y) in zip(g, w)
            if y isa Bool || y isa AbstractString
                x == y || return false
            elseif !(x isa Real && !(x isa Bool) && isapprox(x, y; atol=atol, rtol=0))
                return false
            end
        end
    end
    return true
end

# --- 1. AnimationMixer events and cache management --------------------------

function _event_scene()
    root = Group()
    A = Object3D(name="A")
    B = Object3D(name="B")
    add!(root, A)
    add!(root, B)
    once = AnimationClip("once", 1.0, AbstractKeyframeTrack[
        KeyframeTrack(A, :position, [0.0, 1.0], [Vec3(0.0, 0.0, 0.0), Vec3(1.0, 2.0, 3.0)])])
    rep = AnimationClip("rep", 0.5, AbstractKeyframeTrack[
        KeyframeTrack(B, :position, [0.0, 0.5], [Vec3(0.0, 0.0, 0.0), Vec3(2.0, 0.0, 0.0)])])
    pp = AnimationClip("pp", 0.4, AbstractKeyframeTrack[
        KeyframeTrack(A, :position, [0.0, 0.4], [Vec3(1.0, 1.0, 1.0), Vec3(-1.0, 0.0, 2.0)])])
    return (; root, A, B, once, rep, pp)
end

function _mixer_frames!(mixer, n)
    for _ in 1:n
        mixer_update!(mixer, 0.3)
    end
    return nothing
end

_event_pose(s) = Any[s.A.position.x, s.A.position.y, s.A.position.z,
                     s.B.position.x, s.B.position.y, s.B.position.z]

@testset "audit3c leftovers: mixer 'finished' and 'loop' events match three.js" begin
    # three.js: AnimationAction._updateTime dispatches 'finished'
    # (AnimationAction.js:776 LoopOnce, :829 repetitions exhausted)
    # and 'loop' (:855) through EventDispatcher.dispatchEvent
    # (core/EventDispatcher.js:101-126). Oracle: three.js r186 under Node,
    # same clips and steps; row = type, clip, direction|loopDelta, mixer.time,
    # action.time, enabled, paused, event.target === mixer.
    s = _event_scene()
    mixer = AnimationActionMixer(s.root)
    log = Any[]
    rec = e -> push!(log, Any[String(e.type), e.action.clip.name,
                              e.type === :finished ? e.direction : e.loop_delta,
                              mixer.time, e.action.time, e.action.enabled, e.action.paused,
                              e.target === mixer])
    Diff3D.mixer_add_event_listener!(mixer, :finished, rec)
    Diff3D.mixer_add_event_listener!(mixer, :loop, rec)
    Diff3D.mixer_add_event_listener!(mixer, :loop, rec)   # a second add is ignored
    a1 = mixer_clip_action(mixer, s.once); action_set_loop!(a1, :once, 1)
    a2 = mixer_clip_action(mixer, s.rep); action_set_loop!(a2, :repeat, 5)
    a3 = mixer_clip_action(mixer, s.pp); action_set_loop!(a3, :pingpong, 3)
    a3.clamp_when_finished = true
    a3.weight = 0.5
    action_play!(a1); action_play!(a2); action_play!(a3)
    poses = Any[]
    for dt in [0.3, 0.3, 0.45, 1.3, 0.05, 0.6, 2.0, 0.1]
        mixer_update!(mixer, dt)
        push!(poses, _event_pose(s))
    end
    @test _rows_match(log, Any[
        Any["loop", "rep", 1, 0.6, 0.09999999999999998, true, false, true],
        Any["loop", "pp", 1, 0.6, 0.19999999999999996, true, false, true],
        Any["finished", "once", 1, 1.05, 1, false, false, true],
        Any["loop", "rep", 1, 1.05, 0.050000000000000044, true, false, true],
        Any["loop", "pp", 1, 1.05, 0.2499999999999999, true, false, true],
        Any["loop", "rep", 2, 2.35, 0.3500000000000001, true, false, true],
        Any["finished", "pp", 1, 2.35, 0.4, true, true, true],
        Any["finished", "rep", 1, 3, 0.5, false, false, true]])
    @test log[1][3] isa Float64 && log[3][3] isa Int
    @test _rows_match(poses, Any[
        Any[0.03333333333333344, 0.4833333333333334, 1.1833333333333331, 1.2, 0, 0],
        Any[0.39999999999999997, 0.9666666666666667, 1.7, 0.3999999999999999, 0, 0],
        Any[-0.12499999999999967, 0.18750000000000017, 0.8124999999999998,
            0.20000000000000018, 0, 0],
        Any[0.5, 0.5, 0.5, 1.4000000000000004, 0, 0],
        Any[-0.5, 0, 1, 1.6000000000000003, 0, 0],
        Any[-0.5, 0, 1, 0, 0, 0],
        Any[-0.5, 0, 1, 0, 0, 0],
        Any[-0.5, 0, 1, 0, 0, 0]])
end

@testset "audit3c leftovers: listeners that change actions and listeners" begin
    # Same oracle run: a reverse repeat, a 'finished' listener that stops its
    # action and plays another (the stopped action writes nothing that
    # update), a 'loop' listener removing itself (the dispatch copy still
    # calls the next listener, EventDispatcher.js:113-120), and setTime.
    s = _event_scene()
    mixer = AnimationActionMixer(s.root)
    log = Any[]
    a1 = mixer_clip_action(mixer, s.once); action_set_loop!(a1, :once, 1)
    a2 = mixer_clip_action(mixer, s.rep); action_set_loop!(a2, :repeat, 2)
    a3 = mixer_clip_action(mixer, s.pp)
    a2.time_scale = -1.0
    on_finished = e -> begin
        push!(log, Any["finished", e.action.clip.name, e.direction, mixer.time, e.action.time])
        if e.action === a1
            action_stop!(e.action)
            action_play!(a3)
        end
    end
    on_loop = nothing
    on_loop = e -> begin
        push!(log, Any["loop", e.action.clip.name, e.loop_delta, mixer.time, e.action.time])
        Diff3D.mixer_remove_event_listener!(mixer, :loop, on_loop)
    end
    on_loop2 = e -> push!(log, Any["loop2", e.action.clip.name, e.loop_delta])
    Diff3D.mixer_add_event_listener!(mixer, :finished, on_finished)
    Diff3D.mixer_add_event_listener!(mixer, :loop, on_loop)
    Diff3D.mixer_add_event_listener!(mixer, :loop, on_loop2)
    push!(log, Any["has", Diff3D.mixer_has_event_listener(mixer, :loop, on_loop),
                   Diff3D.mixer_has_event_listener(mixer, :finished, on_loop)])
    action_play!(a1); action_play!(a2)
    poses = Any[]
    for _ in 1:7
        mixer_update!(mixer, 0.4)
        push!(poses, _event_pose(s))
    end
    push!(log, Any["has", Diff3D.mixer_has_event_listener(mixer, :loop, on_loop),
                   Diff3D.mixer_has_event_listener(mixer, :loop, on_loop2)])
    action_reset!(a2); a2.time_scale = 1.0; action_set_loop!(a2, :repeat, -1)
    mixer_set_time!(mixer, 1.3)
    push!(poses, _event_pose(s))
    @test _rows_match(log, Any[
        Any["has", true, false],
        Any["loop", "rep", -1, 0.4, 0.09999999999999998],
        Any["loop2", "rep", -1],
        Any["loop2", "rep", -1],
        Any["finished", "once", 1, 1.2000000000000002, 1],
        Any["loop2", "pp", 1],
        Any["finished", "rep", -1, 1.6, 0],
        Any["loop2", "pp", 1],
        Any["loop2", "pp", 1],
        Any["loop2", "pp", 1],
        Any["loop2", "pp", 1],
        Any["has", false, true],
        Any["loop2", "rep", 2],
        Any["loop2", "pp", 3]])
    @test _rows_match(poses, Any[
        Any[0.4, 0.8, 1.2000000000000002, 0.3999999999999999, 0, 0],
        Any[0.8, 1.6, 2.4000000000000004, 0.7999999999999998, 0, 0],
        Any[1, 1.5, 2, 0, 0, 0],
        Any[1, 1, 1, 0, 0, 0],
        Any[1, 1, 1, 0, 0, 0],
        Any[1, 1, 1, 0, 0, 0],
        Any[1, 1, 1, 0, 0, 0],
        Any[0.5000000000000007, 0.7500000000000003, 1.2499999999999996,
            1.2000000000000002, 0, 0]])
    # Only the two dispatched event types exist.
    @test_throws ArgumentError Diff3D.mixer_add_event_listener!(mixer, :finish, on_loop2)
    @test_throws ArgumentError Diff3D.mixer_has_event_listener(mixer, :changed, on_loop2)
    # Removing an unregistered listener is ignored (EventDispatcher.js:74-94).
    @test Diff3D.mixer_remove_event_listener!(mixer, :finished, on_loop2) === mixer
    # Without listeners, updates still do not allocate.
    quiet = _event_scene()
    m2 = AnimationActionMixer()
    b = mixer_clip_action(m2, quiet.rep)
    action_play!(b)
    if Base.JLOptions().opt_level > 0
        _mixer_frames!(m2, 3)
        @test (@allocated _mixer_frames!(m2, 50)) == 0
    end
    # Nor with listeners attached while no event fires (a 100 s clip).
    long = AnimationClip("long", 100.0, AbstractKeyframeTrack[
        KeyframeTrack(quiet.A, :position, [0.0, 100.0], [Vec3(0.0, 0.0, 0.0), Vec3(1.0, 2.0, 3.0)])])
    m3 = AnimationActionMixer()
    action_play!(mixer_clip_action(m3, long))
    fired = Ref(0)
    Diff3D.mixer_add_event_listener!(m3, :finished, e -> (fired[] += 1))
    Diff3D.mixer_add_event_listener!(m3, :loop, e -> (fired[] += 1))
    if Base.JLOptions().opt_level > 0
        _mixer_frames!(m3, 3)
        @test (@allocated _mixer_frames!(m3, 50)) == 0
    end
    @test fired[] == 0
end

@testset "audit3c leftovers: a listener that uncaches during the update" begin
    # three.js r186 under Node (reviewer's oracle, Float64 keyframe buffers):
    # clips once (A, 0.3 s, LoopOnce), r (B, 0.25 s) and p (C, 0.5 s) played
    # in that order; a 'finished' listener calls mixer.uncacheClip(once).
    # The first 0.2 s update gives the pose below; in the second, uncacheClip
    # pops the action list below the slots AnimationMixer.update still steps
    # (AnimationMixer.js update: actions[i]._update for i < nActions) and
    # three.js throws "TypeError: Cannot read properties of undefined
    # (reading '_update')", leaving stats actions 2/2, bindings 2/2.
    root = Group()
    A = Object3D(name="A"); B = Object3D(name="B"); C = Object3D(name="C")
    add!(root, A); add!(root, B); add!(root, C)
    lin(t, d, v) = AnimationClip(String(nameof(typeof(t))) * string(d), d, AbstractKeyframeTrack[
        KeyframeTrack(t, :position, [0.0, d], [Vec3(0.0, 0.0, 0.0), v])])
    once = lin(A, 0.3, Vec3(1.0, 2.0, 3.0))
    r = lin(B, 0.25, Vec3(4.0, 0.0, 1.0))
    p = lin(C, 0.5, Vec3(-1.0, 2.0, 2.0))
    mixer = AnimationActionMixer(root)
    a1 = mixer_clip_action(mixer, once); action_set_loop!(a1, :once, 1)
    a2 = mixer_clip_action(mixer, r); a3 = mixer_clip_action(mixer, p)
    finished = Any[]
    Diff3D.mixer_add_event_listener!(mixer, :finished,
        e -> (push!(finished, e.action); Diff3D.mixer_uncache_clip!(mixer, once)))
    action_play!(a1); action_play!(a2); action_play!(a3)
    mixer_update!(mixer, 0.2)
    pose = [A.position.x, A.position.y, A.position.z, B.position.x, B.position.y, B.position.z,
            C.position.x, C.position.y, C.position.z]
    @test isapprox(pose, [0.6666666666666667, 1.3333333333333335, 2.0, 3.2, 0.0, 0.8,
                          -0.4, 0.8, 0.8]; atol=1e-12)
    @test_throws ArgumentError mixer_update!(mixer, 0.2)
    @test length(finished) == 1 && finished[1] === a1
    st = Diff3D.mixer_stats(mixer)
    @test (st.actions.total, st.actions.in_use, st.bindings.total, st.bindings.in_use) == (2, 2, 2, 2)
end

@testset "audit3c leftovers: clip actions by name and root, uncache and stats" begin
    # AnimationMixer.clipAction/existingAction with a clip name
    # (AnimationClip.findByName on root.animations, AnimationClip.js:296-317)
    # and an optional root, getRoot, uncacheClip/uncacheAction/uncacheRoot
    # (AnimationMixer.js:729-850) and stats (:430-470). Oracle: three.js r186
    # under Node with root.animations = [once, rep, pp] and a second root
    # whose animations are [rep]. Row = stats (actions total/inUse, bindings
    # total/inUse, control interpolants total/inUse) and poses.
    s = _event_scene()
    root_clips = [s.once, s.rep, s.pp]
    other = (animations=[s.rep],)
    mixer = AnimationActionMixer(root_clips)
    st() = (x = Diff3D.mixer_stats(mixer);
            Any[x.actions.total, x.actions.in_use, x.bindings.total, x.bindings.in_use,
                x.control_interpolants.total, x.control_interpolants.in_use])
    a1 = mixer_clip_action(mixer, "once")
    a2 = mixer_clip_action(mixer, "rep")
    a2b = mixer_clip_action(mixer, s.rep; root=other)
    @test a1.clip === s.once && a2.clip === s.rep
    @test mixer_clip_action(mixer, "nope") === nothing
    @test mixer_existing_action(mixer, "rep") === a2
    @test mixer_existing_action(mixer, s.rep; root=other) === a2b
    @test mixer_existing_action(mixer, "rep"; root=other) === a2b
    @test Diff3D.action_root(a2b) === other && Diff3D.action_root(a2) === root_clips
    @test Diff3D.mixer_root(mixer) === root_clips
    @test mixer_clip_action(mixer, "rep") === a2
    @test mixer_clip_action(mixer, s.rep; root=other) === a2b
    # three.js counts 3 bindings here (one PropertyMixer per root and track
    # name); Diff3D tracks are bound to their targets, so both roots' 'rep'
    # actions share B.position's binding (AnimationActionMixer docstring).
    @test st() == Any[3, 0, 2, 0, 0, 0]
    action_play!(a1); action_play!(a2); action_fade_in!(a2, 0.5)
    mixer_update!(mixer, 0.25)
    @test _rows_match([Any[st(); _event_pose(s)]],
                      [Any[3, 2, 2, 2, 1, 1, 0.25, 0.5, 0.75, 0.5, 0, 0]])
    Diff3D.mixer_uncache_clip!(mixer, s.once)     # stops a1, restoring A
    @test st() == Any[2, 1, 1, 1, 1, 1]
    @test _event_pose(s)[1:3] == Any[0.0, 0.0, 0.0]
    @test mixer_existing_action(mixer, s.once) === nothing && !action_is_scheduled(a1)
    Diff3D.mixer_uncache_action!(mixer, "rep"; root=other)
    @test st() == Any[1, 1, 1, 1, 1, 1]
    @test mixer_existing_action(mixer, s.rep; root=other) === nothing
    @test mixer_existing_action(mixer, s.rep) === a2
    a3 = mixer_clip_action(mixer, s.pp)
    action_play!(a3)
    mixer_update!(mixer, 0.1)
    @test _rows_match([Any[st(); _event_pose(s)]],
                      [Any[2, 2, 2, 2, 1, 1, 0.5, 0.75, 1.25, 0.9799999833106994, 0, 0]])
    Diff3D.mixer_uncache_root!(mixer, root_clips)
    # uncacheRoot deactivates without stopping, so a2's fade ramp stays lent.
    @test st() == Any[0, 0, 0, 0, 1, 1]
    @test _event_pose(s) == Any[0.0, 0.0, 0.0, 0.0, 0.0, 0.0]
    @test mixer_existing_action(mixer, s.rep) === nothing
    @test mixer_existing_action(mixer, s.pp) === nothing
    # A forgotten action is bound and cached again when played
    # (AnimationMixer._activateAction, AnimationMixer.js:166-181).
    action_play!(a3)
    @test st() == Any[1, 1, 1, 1, 1, 1]
    @test mixer_existing_action(mixer, s.pp) === a3
    mixer_set_time!(mixer, 0.2)
    @test _rows_match([_event_pose(s)[1:3]], [Any[0.0, 0.5, 1.5]])
    # A name needs a root to search (three.js reads root.uuid and throws).
    @test_throws ArgumentError mixer_clip_action(AnimationActionMixer(), "rep")
    @test mixer_clip_action(AnimationActionMixer(), "rep"; root=Group()) === nothing
end

@testset "audit3c leftovers: replaying the last action of an uncached clip" begin
    # three.js r186 under Node (reviewer's oracle): clipAction(a).play(),
    # update(0.3), uncacheClip(a) gives stats actions 0/0, bindings 0/0, and
    # a.play() then throws "TypeError: Cannot set properties of undefined
    # (setting '_cacheIndex')": uncacheClip (AnimationMixer.js) clears the
    # action's _cacheIndex before `lastInactiveAction._cacheIndex =
    # cacheIndex`, and the action was that last entry. Diff3D documents that
    # a forgotten action is cached again when played (mixer_uncache_clip!),
    # so it replays from its kept time: 0.3 + 0.3 on a 0 -> (1,1,1) track
    # over 1 s, and stopping restores the original position.
    root = Group(); A = Object3D(name="A"); add!(root, A)
    clip = AnimationClip("a", 1.0, AbstractKeyframeTrack[
        KeyframeTrack(A, :position, [0.0, 1.0], [Vec3(0.0, 0.0, 0.0), Vec3(1.0, 1.0, 1.0)])])
    st(m) = (x = Diff3D.mixer_stats(m);
             (x.actions.total, x.actions.in_use, x.bindings.total, x.bindings.in_use))
    for uncache! in (m -> Diff3D.mixer_uncache_clip!(m, clip),
                     m -> Diff3D.mixer_uncache_root!(m, root),
                     m -> Diff3D.mixer_uncache_action!(m, clip))
        mixer = AnimationActionMixer(root)
        a = mixer_clip_action(mixer, clip)
        action_play!(a); mixer_update!(mixer, 0.3)
        uncache!(mixer)
        @test st(mixer) == (0, 0, 0, 0)
        action_play!(a)
        @test st(mixer) == (1, 1, 1, 1) && mixer_existing_action(mixer, clip) === a
        mixer_update!(mixer, 0.3)
        @test isapprox([A.position.x, A.position.y, A.position.z], [0.6, 0.6, 0.6]; atol=1e-12)
        action_stop!(a)
        @test A.position == Vec3(0.0, 0.0, 0.0) && st(mixer) == (1, 0, 1, 0)
    end
    # AnimationClip.findByName takes any array (Array.isArray,
    # AnimationClip.js findByName); non-clip entries never match.
    @test mixer_clip_action(AnimationActionMixer(Any[3, clip]), "a").clip === clip
    @test mixer_clip_action(AnimationActionMixer((animations=Any[clip],)), "a").clip === clip
    @test mixer_clip_action(AnimationActionMixer(Any[3]), "a") === nothing
    # A listener must be callable (checked when it is added).
    @test_throws ArgumentError Diff3D.mixer_add_event_listener!(AnimationActionMixer(), :loop, 42)
end

# --- 3. Controls with a camera under a rotated parent -----------------------

function _parented_drag_scene()
    scene = Scene()
    g = Group()
    g.position = Vec3(0.0, 0.5, 0.0)
    g.rotation = Euler(0.0, 0.4, 0.1, :XYZ)
    add!(scene, g)
    a = Mesh(BoxGeometry(width=1.0, height=1.0, depth=1.0), MeshBasicMaterial())
    a.position = Vec3(1.0, 0.0, 0.0)
    a.rotation = Euler(0.2, 0.0, 0.0, :XYZ)
    add!(g, a)
    b = Mesh(BoxGeometry(width=1.0, height=1.0, depth=1.0), MeshBasicMaterial())
    b.position = Vec3(-1.5, 0.0, 0.5)
    add!(scene, b)
    rig = Group()
    rig.position = Vec3(0.5, 1.0, 0.0)
    rig.rotation = Euler(0.2, -0.5, 0.1, :XYZ)
    add!(scene, rig)
    cam = PerspectiveCamera(fov=50 * π / 180, aspect=800 / 600, near=0.1, far=100.0,
                            rotation_driven=true)
    cam.position = Vec3(0.0, 1.0, 6.0)
    cam.rotation = Euler(-0.15, 0.1, 0.0, :XYZ)
    add!(rig, cam)
    return g, a, b, cam
end

_vec_close(v::Vec3, e; atol=1e-12) = all(abs.((v.x, v.y, v.z) .- e) .<= atol)
_quat_close(q, e; atol=1e-12) =
    all(abs.((q.x, q.y, q.z, q.w) .- e) .<= atol) ||
    all(abs.((-q.x, -q.y, -q.z, -q.w) .- e) .<= atol)

@testset "audit3c leftovers: DragControls drags on the camera's world-facing plane" begin
    # three.js DragControls.js:288/:359 sets the drag plane from
    # camera.getWorldDirection(); with a rotated camera parent that is not the
    # camera's local view direction. Oracle: three.js r186 DragControls in
    # Node (fake DOM element 800x600 at (10, 20)), same scene and events;
    # client pixels of box a and b are their projected centres, rounded.
    g, a, b, cam = _parented_drag_scene()
    @test _vec_close(get_world_direction(cam),
                     (0.39752667550974347, 0.024809571483195986, -0.9172551593864116))
    dc = DragControls([g, b], cam; element_left=10, element_top=20,
                      element_width=800, element_height=600)
    sa, sb = (492, 370), (271, 462)
    Diff3D.drag_pointer_down!(dc, sa...)
    Diff3D.drag_pointer_move!(dc, sa[1] + 40, sa[2] - 25)
    @test _vec_close(a.position, (1.3003414377235498, 0.22837025794364058, 0.2986103470534614))
    Diff3D.drag_pointer_move!(dc, sa[1] + 90, sa[2] + 10)
    @test _vec_close(a.position, (1.6229822487345071, -0.15984832548698968, 0.6630281547401246))
    Diff3D.drag_pointer_up!(dc)
    # Rotation keeps three.js's camera.quaternion (local) axes (:375-376).
    Diff3D.drag_pointer_down!(dc, sb...; button=2)
    Diff3D.drag_pointer_move!(dc, sb[1] + 30, sb[2] + 20)
    @test _quat_close(Diff3D._object_quaternion(b),
                      (0.033262089911823785, 0.0367385638189161, -0.007657722062575999,
                       0.9987418438195296))
    Diff3D.drag_pointer_up!(dc)
    Diff3D.drag_pointer_down!(dc, sb...; pointer_type=:touch)
    Diff3D.drag_pointer_move!(dc, sb[1] - 50, sb[2] - 30; pointer_type=:touch)
    @test _vec_close(b.position, (-1.8436813280024824, 0.22043671942332155, 0.3570151894318254))
    Diff3D.drag_pointer_up!(dc)
end

# --- 4. Octree, Capsule and OctreeHelper -------------------------------------

# Park-Miller minimal standard generator, exact in Float64 (the oracle script
# draws the same numbers in JavaScript).
mutable struct _ParkMiller
    seed::Float64
end
_pm_next!(g::_ParkMiller) = (g.seed = mod(g.seed * 16807, 2147483647); g.seed / 2147483647)
_pm(g::_ParkMiller, lo, hi) = lo + (hi - lo) * _pm_next!(g)

_hex64(x::Float64) = string(reinterpret(UInt64, x); base=16, pad=16)
_hexes(v::Vec3) = (_hex64(v.x), _hex64(v.y), _hex64(v.z))

# Canonical form of a tree, hashed by both sides: per node its box, triangle
# count, sub-tree count and triangles, depth first.
function _octree_canonical!(parts, tree)
    push!(parts, "N", _hexes(tree.box.min)..., _hexes(tree.box.max)...,
          string(length(tree.triangles)), string(length(tree.sub_trees)))
    for ot in tree.triangles
        t = ot.triangle
        push!(parts, _hexes(t.a)..., _hexes(t.b)..., _hexes(t.c)...)
    end
    for sub in tree.sub_trees
        _octree_canonical!(parts, sub)
    end
    return parts
end

_octree_count(tree) = 1 + sum(_octree_count, tree.sub_trees; init=0)
_octree_depth(tree) = isempty(tree.sub_trees) ? 0 : 1 + maximum(_octree_depth, tree.sub_trees)

_sha_hex(s::String) = bytes2hex(SHA.sha256(s))

@testset "audit3c leftovers: Octree matches three.js on a random triangle soup" begin
    # three.js r186 examples/jsm/math/Octree.js (addTriangle, calcBox, split,
    # build, rayIntersect, sphereIntersect, capsuleIntersect, boxIntersect)
    # and Capsule.js, run under Node on the same 120 seeded triangles plus a
    # duplicate. Both sides hash the bits of every cell box, count and
    # triangle (same tree shape), and the bits of 160 query results.
    g = _ParkMiller(20261128.0)
    tris = Triangle{Float64}[]
    for _ in 1:120
        a = Vec3(_pm(g, -5, 5), _pm(g, -2, 2), _pm(g, -5, 5))
        b = a + Vec3(_pm(g, -2, 2), _pm(g, -1, 1), _pm(g, -2, 2))
        c = a + Vec3(_pm(g, -2, 2), _pm(g, -1, 1), _pm(g, -2, 2))
        push!(tris, Triangle(a, b, c))
    end
    push!(tris, tris[8])     # a separately added equal triangle stays two
    tree = Diff3D.Octree()
    for t in tris
        Diff3D.octree_add_triangle!(tree, t)
    end
    Diff3D.octree_build!(tree)
    @test _octree_count(tree) == 128 && _octree_depth(tree) == 3
    @test length(tree.sub_trees) == 8
    @test _rows_match([[tree.box.min.x, tree.box.min.y, tree.box.min.z,
                        tree.box.max.x, tree.box.max.y, tree.box.max.z]],
                      [[-6.083628291987641, -2.7037118189845755, -6.334409215396461,
                        6.497417301636848, 2.8696333495292965, 6.282269913368983]])
    @test _sha_hex(join(_octree_canonical!(String[], tree), ",")) ==
          "4b87fce436ff4543155e4ce10589fca394bdaf7b52507228427cdfe66a5681e2"

    q = String[]
    hits = Dict('r' => 0, 's' => 0, 'c' => 0, 'b' => 0)
    first_hit = Dict{Char,Vector{Float64}}()
    function record(name, x)
        if x === nothing
            push!(q, name * ":none")
            return
        end
        vals = hasproperty(x, :distance) ?
            [x.distance, x.position.x, x.position.y, x.position.z,
             x.triangle.a.x, x.triangle.a.y, x.triangle.a.z] :
            [x.normal.x, x.normal.y, x.normal.z, x.depth]
        hits[name[1]] += 1
        haskey(first_hit, name[1]) || (first_hit[name[1]] = vals)
        push!(q, name * ":" * join(_hex64.(vals), ","))
    end
    for i in 0:39
        o = Vec3(_pm(g, -6, 6), _pm(g, -3, 3), _pm(g, -6, 6))
        d = Vec3(_pm(g, -1, 1), _pm(g, -1, 1), _pm(g, -1, 1))
        # Vector3.normalize: multiply by 1 / length.
        d = d * (1 / sqrt(d.x * d.x + d.y * d.y + d.z * d.z))
        record("r$i", Diff3D.octree_ray_intersect(tree, Ray(o, d)))
    end
    for i in 0:39
        s = BoundingSphere(Vec3(_pm(g, -5, 5), _pm(g, -2, 2), _pm(g, -5, 5)), _pm(g, 0.2, 1.2))
        record("s$i", Diff3D.octree_sphere_intersect(tree, s))
    end
    for i in 0:39
        a = Vec3(_pm(g, -5, 5), _pm(g, -2, 2), _pm(g, -5, 5))
        finish = a + Vec3(_pm(g, -1, 1), _pm(g, 0, 2), _pm(g, -1, 1))
        record("c$i", Diff3D.octree_capsule_intersect(tree, Diff3D.Capsule(a, finish, _pm(g, 0.2, 0.8))))
    end
    for i in 0:39
        mn = Vec3(_pm(g, -5, 5), _pm(g, -2, 2), _pm(g, -5, 5))
        bx = Box3(mn, mn + Vec3(_pm(g, 0.2, 1.5), _pm(g, 0.2, 1.5), _pm(g, 0.2, 1.5)))
        record("b$i", Diff3D.octree_box_intersect(tree, bx))
    end
    @test hits == Dict('r' => 5, 's' => 23, 'c' => 17, 'b' => 20)
    # First hit of each query kind (oracle rows r1, s1, c1, b1).
    @test _rows_match([first_hit['r']], [[0.8610830840991331, 2.680594241485429,
        0.7939630180386712, -4.451131055178303, 2.782820648412603, 0.3466551482429052,
        -4.417308703724904]])
    @test _rows_match([first_hit['s']], [[0.1844985129221551, 0.962003786312822,
        -0.20126851181769015, 0.5669341352657494]])
    @test _rows_match([first_hit['c']], [[-0.4036202311197076, 0.9049068303886633,
        0.13503457833761284, 0.8250180273203417]])
    @test _rows_match([first_hit['b']], [[0.3998770899020201, 0.6839578551868427,
        -0.6101638839686478, 0.4287399835472425]])
    @test _sha_hex(join(q, ";")) ==
          "e03a5b8f95aa2e9387ff332b099a5f30e88dd88da8753593d8f88b9cc5244e3d"
end

@testset "audit3c leftovers: Octree.fromGraphNode, Capsule and OctreeHelper" begin
    # Octree.fromGraphNode (Octree.js fromGraphNode): every mesh, visible or
    # not, whose layers pass, de-indexed and placed by its world matrix.
    # Oracle: three.js r186 under Node with the same scene. Translations and
    # scales are dyadic so both sides compose bit-identical world matrices
    # (Matrix4.compose is not Octree code); the hash covers every cell box,
    # count and triangle bit for bit.
    root = Group()
    root.position = Vec3(0.5, -1.0, 0.25)
    root.scale = Vec3(1.5, 0.75, 1.25)
    box = Mesh(BoxGeometry(width=2.0, height=1.0, depth=3.0, width_segments=2,
                           height_segments=1, depth_segments=2), MeshBasicMaterial())
    box.position = Vec3(1.0, 0.5, -1.0)
    box.scale = Vec3(1.5, 1.0, 0.5)
    add!(root, box)
    plane = Mesh(to_non_indexed(PlaneGeometry(width=12.0, height=12.0, width_segments=3,
                                              height_segments=3)), MeshBasicMaterial())
    plane.position = Vec3(0.0, 0.0, 0.375)
    plane.visible = false
    add!(root, plane)
    hidden = Mesh(BoxGeometry(), MeshBasicMaterial())
    layers_set!(object_layers(hidden), 2)
    add!(root, hidden)
    tree = Diff3D.octree_from_graph_node(root)
    @test _octree_count(tree) == 60
    @test _rows_match([[tree.box.min.x, tree.box.min.y, tree.box.min.z,
                        tree.box.max.x, tree.box.max.y, tree.box.max.z]],
                      [[-8.51, -5.51, -1.9475, 9.5, 3.5, 0.71875]])
    @test _sha_hex(join(_octree_canonical!(String[], tree), ",")) ==
          "dd4b98ccee6606cf9bee3fa69ed4800ed9c94261f007f68cd87adcebf168e1b8"
    hit = Diff3D.octree_capsule_intersect(tree, Diff3D.Capsule(Vec3(1.0, -0.9, 0.0),
                                                                Vec3(1.0, 0.5, 0.0), 0.35))
    @test _rows_match([[hit.normal.x, hit.normal.y, hit.normal.z, hit.depth]],
                      [[0.0, -1.834281518945911e-15, 1.0, 0.2875]])

    # OctreeHelper.js update(): 24 vertices per cell below the root; three.js
    # rounds them to Float32, Diff3D keeps Float64.
    helper = Diff3D.OctreeHelper(tree)
    @test helper isa LineSegments && helper.name == "OctreeHelper"
    @test helper.geometry.n_vertices == 1416 == 24 * (_octree_count(tree) - 1)
    first_box = tree.sub_trees[1].box
    @test get_vertex(helper.geometry, 1) == first_box.max
    @test get_vertex(helper.geometry, 24) ==
          Vec3(first_box.max.x, first_box.min.y, first_box.min.z)
    v1 = get_vertex(helper.geometry, 1)
    v24 = get_vertex(helper.geometry, 24)
    @test Float32[v1.x, v1.y, v1.z, v24.x, v24.y, v24.z] ==
          Float32[0.4950000047683716, 3.5, -0.6143749952316284, 0.4950000047683716,
                  -1.0049999952316284, -1.9474999904632568]
    @test Diff3D.OctreeHelper(Diff3D.Octree()).geometry.n_vertices == 0

    # Capsule.intersectsBox and getCenter (Capsule.js).
    cap = Diff3D.Capsule(Vec3(0.0, 0.0, 0.0), Vec3(1.0, 2.0, 3.0), 0.5)
    boxes = [Box3(Vec3(0.9, 2.4, 3.1), Vec3(2.0, 3.0, 4.0)),
             Box3(Vec3(1.6, 2.6, 3.6), Vec3(2.0, 3.0, 4.0)),
             Box3(Vec3(-0.4, -0.4, -0.4), Vec3(-0.1, -0.1, -0.1)),
             Box3(Vec3(2.0, -1.0, 0.0), Vec3(3.0, 0.0, 1.0))]
    @test [Diff3D.capsule_intersects_box(cap, b) for b in boxes] == [true, false, true, false]
    @test Diff3D.capsule_center(cap) == Vec3(0.5, 1.0, 1.5)
    @test Diff3D.capsule_translate(cap, Vec3(1.0, 0.0, -1.0)).finish == Vec3(2.0, 2.0, 2.0)
    @test Diff3D.Capsule().finish == Vec3(0.0, 1.0, 0.0) && Diff3D.Capsule().radius == 1.0

    # Inputs three.js would turn into NaN geometry are rejected; a cleared
    # tree has no cells.
    @test_throws ArgumentError Diff3D.octree_add_triangle!(Diff3D.Octree(),
        Triangle(Vec3(NaN, 0.0, 0.0), Vec3(1.0, 0.0, 0.0), Vec3(0.0, 1.0, 0.0)))
    @test_throws ArgumentError Diff3D.octree_split!(Diff3D.Octree(), 0)
    # Indices that name no vertex, and a position vector shorter than
    # n_vertices, are rejected instead of reading out of bounds.
    for bad in (7, 0, -1)
        g = BufferGeometry([0.0, 0, 0, 1, 0, 0, 0, 1, 0], Float64[], Float64[], [1, 2, bad], 3, 1)
        @test_throws ArgumentError Diff3D.octree_from_graph_node(Mesh(g, MeshBasicMaterial()))
    end
    short = BufferGeometry([0.0, 0, 0, 1, 0, 0], Float64[], Float64[], Int[], 3, 1)
    @test_throws ArgumentError Diff3D.octree_from_graph_node(Mesh(short, MeshBasicMaterial()))
    Diff3D.octree_clear!(tree)
    @test tree.box === nothing && isempty(tree.sub_trees) && box3_is_empty(tree.bounds)
    @test Diff3D.octree_ray_intersect(tree, Ray(Vec3(0.0, 0.0, 5.0), Vec3(0.0, 0.0, -1.0))) === nothing
end

# --- 5. LightProbeHelper ------------------------------------------------------

@testset "audit3c leftovers: LightProbeHelper bakes the helper shader's colours" begin
    # three.js examples/jsm/helpers/LightProbeHelper.js fragment shader:
    # RECIPROCAL_PI (0.318309886) * shGetIrradianceAt(worldNormal, sh) *
    # intensity. Oracle: three.js r186 SphericalHarmonics3.getIrradianceAt
    # (the shader's constants) under Node on the SphereGeometry(1, 32, 16)
    # normals of a helper of size 2 under a rotated parent, mapped by
    # Matrix3.getNormalMatrix; three.js stores the normals as Float32, hence
    # the 1e-6 tolerance.
    sh = ((0.8, 0.6, 0.4), (0.3, -0.1, 0.2), (-0.2, 0.25, 0.1), (0.15, 0.05, -0.3),
          (0.1, -0.08, 0.05), (-0.06, 0.12, 0.02), (0.09, 0.04, -0.07), (0.05, -0.05, 0.11),
          (-0.04, 0.07, 0.03))
    probe = LightProbe(sh=ntuple(i -> Color3(sh[i]...), 9), intensity=1.7)
    probe.position = Vec3(0.1, -0.05, 0.0)
    helper = Diff3D.LightProbeHelper(probe)
    @test helper isa Mesh && helper.name == "LightProbeHelper"
    @test helper.material isa MeshBasicMaterial && helper.material.vertex_colors
    @test helper.geometry.n_vertices == 561 && helper.position == probe.position
    parent = Group()
    parent.rotation = Euler(0.4, -0.3, 0.2)
    add!(parent, helper)
    @test Diff3D.light_probe_helper_update!(helper, probe, 2.0) === helper
    @test helper.scale == Vec3(2.0, 2.0, 2.0)
    colors = helper.geometry.attributes[:color].data
    oracle = Dict(
        0 => (0.4667575466494811, 0.28446848544670894, 0.34020849728509783),
        17 => (0.4667575466494811, 0.28446848544670894, 0.34020849728509783),
        100 => (0.3804722085425211, 0.27824242634055235, 0.3866626894443177),
        250 => (0.5456086925794819, 0.2587615020740133, 0.10111373295009973),
        400 => (0.2071768747885865, 0.2968453490989731, 0.1911113001233906),
        560 => (0.2633275448076516, 0.3067860596531504, 0.03585672924941919))
    for (i, rgb) in oracle
        @test _rows_match([colors[3i+1:3i+3]], [collect(rgb)]; atol=1e-6)
    end
    # The probe's intensity and coefficients are read again on update.
    probe.intensity = 0.85
    Diff3D.light_probe_helper_update!(helper, probe, 2.0)
    @test _rows_match([helper.geometry.attributes[:color].data[1:3]],
                      [collect(oracle[0]) ./ 2]; atol=1e-6)
    @test_throws ArgumentError Diff3D.light_probe_helper_update!(helper, probe, 0.0)
    @test_throws ArgumentError Diff3D.light_probe_helper_update!(helper, probe, Inf)
    @test_throws ArgumentError Diff3D.light_probe_helper_update!(
        Mesh(BoxGeometry(), MeshBasicMaterial()), probe)
    # Rendered through the CPU renderer the sphere shows the baked colours:
    # the pixel at the sphere's centre faces the camera (+z normal).
    probe.intensity = 1.7
    front = Diff3D.LightProbeHelper(probe)
    scene = Scene()
    add!(scene, front)
    cam = OrthographicCamera(left=-1.2, right=1.2, top=1.2, bottom=-1.2, near=0.1, far=10.0)
    cam.position = Vec3(0.1, -0.05, 3.0)
    cam.target = Vec3(0.1, -0.05, 0.0)
    rt = RenderTarget(33, 33)
    render!(rt, scene, cam)
    expected = Diff3D._fill_color(Vec3(0.0, 0.0, 1.0), probe) * 0.318309886
    @test _rows_match([rt.color[17, 17, :]], [[expected.r, expected.g, expected.b]]; atol=0.03)
end

# --- 6. OBB (examples/jsm/math/OBB.js) ----------------------------------------

_pm_vec(g, s) = Vec3(_pm(g, -s, s), _pm(g, -s, s), _pm(g, -s, s))
# Vector3.normalize: multiplyScalar(1 / length()).
function _js_normalize(v::Vec3)
    inv = 1 / sqrt(v.x * v.x + v.y * v.y + v.z * v.z)
    return Vec3(v.x * inv, v.y * inv, v.z * inv)
end
# Rotation matrix of a normalised random quaternion, written out as in the
# oracle script (Matrix3.set takes rows; Mat3 stores columns).
function _pm_rotation(g)
    x = _pm(g, -1, 1); y = _pm(g, -1, 1); z = _pm(g, -1, 1); w = _pm(g, -1, 1)
    n = sqrt(x * x + y * y + z * z + w * w)
    x /= n; y /= n; z /= n; w /= n
    return Mat3((1 - 2 * (y * y + z * z), 2 * (x * y + z * w), 2 * (x * z - y * w),
                 2 * (x * y - z * w), 1 - 2 * (x * x + z * z), 2 * (y * z + x * w),
                 2 * (x * z + y * w), 2 * (y * z - x * w), 1 - 2 * (x * x + y * y)))
end

@testset "audit3c leftovers: OBB matches three.js" begin
    # Oracle: three.js r186 examples/jsm/math/OBB.js under Node on 60 random
    # OBBs drawn from the same Park-Miller sequence (seed 12345). Each string
    # holds one boolean per OBB, in order.
    g = _ParkMiller(12345.0)
    obbs = [begin
                c = _pm_vec(g, 1)
                h = Vec3(_pm(g, 0.1, 1.2), _pm(g, 0.1, 1.2), _pm(g, 0.1, 1.2))
                Diff3D.OBB(c, h, _pm_rotation(g))
            end for _ in 1:60]
    oo = cp = sp = pl = ry = bx = ""
    clamps = Vector{Vector{Float64}}()
    rays = Any[]
    for i in 1:60
        a = obbs[i]
        b = obbs[mod1(i + 1, 60)]
        oo *= Diff3D.obb_intersects_obb(a, b) ? "1" : "0"
        p = _pm_vec(g, 1.5)
        cp *= Diff3D.obb_contains_point(a, p) ? "1" : "0"
        q = Diff3D.obb_clamp_point(a, p)
        push!(clamps, [q.x, q.y, q.z])
        sc = _pm_vec(g, 2)
        sphere = BoundingSphere(sc, _pm(g, 0.05, 1))
        sp *= Diff3D.obb_intersects_sphere(a, sphere) ? "1" : "0"
        pl *= Diff3D.obb_intersects_plane(a, Plane(_js_normalize(_pm_vec(g, 1)), 0.0)) ? "1" : "0"
        org = _pm_vec(g, 4)
        aim = a.center + _pm_vec(g, 1)
        hit = Diff3D.obb_intersect_ray(a, Ray(org, _js_normalize(aim - org)))
        ry *= hit === nothing ? "0" : "1"
        push!(rays, hit === nothing ? nothing : [hit.x, hit.y, hit.z])
        bc = _pm_vec(g, 2.5)
        bs = Vec3(_pm(g, 0.1, 2), _pm(g, 0.1, 2), _pm(g, 0.1, 2))
        box = Box3(bc - bs * 0.5, bc + bs * 0.5)   # Box3.setFromCenterAndSize
        bx *= Diff3D.obb_intersects_box3(a, box) ? "1" : "0"
    end
    @test oo == "011011111101110000111001110011001110111111111010101110001111"
    @test cp == "000000000100100000100001000100000000000000000001000000000000"
    @test sp == "000000000100000000000000000000000111001000010100000100000000"
    @test pl == "011111011111111001111111111111111111111001110100101101111011"
    @test ry == "011110001011111001111001010001111110100111001100111111101101"
    @test bx == "000000000000000010000000000000000000000000000000010100000001"
    @test _rows_match(clamps[1:4],
                      [[-0.6031372595774487, 0.5641341467992643, 0.8296638799426739],
                       [-0.005239287166866086, -0.03896414529093441, 0.591490535102519],
                       [0.7165982080035176, -1.071171930660224, -0.24660738824935602],
                       [1.157405930967036, 0.07559150423443317, 0.10096441114628085]])
    @test rays[1] === nothing && all(rays[6:8] .=== nothing)
    @test _rows_match(rays[2:5],
                      [[-0.21944156319103164, -0.07309778116608079, -0.5193938312772985],
                       [0.8229118615976108, -0.48084238164518445, 0.0523759504820035],
                       [0.8493459312130218, -0.8574117062678508, 0.638053736800107],
                       [-0.059577251752477245, -0.6131784185110091, -0.8818161387936305]])
    @test all(Diff3D.obb_intersects_ray(obbs[i], Ray(Vec3(0.0, 0.0, 9.0), Vec3(0.0, 0.0, -1.0))) ==
              (Diff3D.obb_intersect_ray(obbs[i], Ray(Vec3(0.0, 0.0, 9.0), Vec3(0.0, 0.0, -1.0))) !==
               nothing) for i in 1:60)

    # applyMatrix4 of an origin-centred OBB by Matrix4.compose((0.5, -1, 2),
    # normalised (0.1, 0.2, -0.3, 0.9), (2, 0.5, 1.5)); elements from three.js.
    m = Mat4((1.4526315789473685, -1.0526315789473681, -0.8842105263157892, 0.0,
              0.3052631578947368, 0.39473684210526316, 0.03157894736842104, 0.0,
              0.4736842105263157, -0.4736842105263157, 1.3421052631578947, 0.0,
              0.5, -1.0, 2.0, 1.0))
    o = Diff3D.obb_apply_matrix4(Diff3D.OBB(Vec3(0.0, 0.0, 0.0), Vec3(0.5, 1.0, 0.25)), m)
    @test _rows_match([[o.center.x, o.center.y, o.center.z],
                       [o.half_size.x, o.half_size.y, o.half_size.z], collect(o.rotation.e)],
                      [[0.5, -1.0, 2.0], [0.9999999999999999, 0.49999999999999994, 0.37499999999999994],
                       [0.7263157894736844, -0.5263157894736842, -0.4421052631578947,
                        0.6105263157894737, 0.7894736842105265, 0.0631578947368421,
                        0.3157894736842105, -0.3157894736842105, 0.8947368421052633]])
    # A mirroring matrix keeps the half sizes positive (three.js stores
    # -halfSize.x, OBB.js:520) and the box: its corners still contain the
    # image of the original corners.
    mirror = Mat4((-2.0, 0.0, 0.0, 0.0, 0.0, 1.0, 0.0, 0.0, 0.0, 0.0, 1.0, 0.0,
                   0.0, 0.0, 0.0, 1.0))
    om = Diff3D.obb_apply_matrix4(Diff3D.OBB(Vec3(0.0, 0.0, 0.0), Vec3(0.5, 1.0, 0.25)), mirror)
    @test om.half_size == Vec3(1.0, 1.0, 0.25)
    @test Diff3D.obb_contains_point(om, Vec3(-1.0, 1.0, 0.25)) &&
          !Diff3D.obb_contains_point(om, Vec3(-1.01, 0.0, 0.0))
    @test_throws ArgumentError Diff3D.obb_apply_matrix4(Diff3D.OBB(), Mat4(ntuple(_ -> 0.0, 16)))

    # fromBox3, getSize, equals, clone semantics and the plane convention.
    box = Box3(Vec3(-1.0, 0.0, 2.0), Vec3(3.0, 1.0, 2.5))
    ob = Diff3D.obb_from_box3(box)
    @test ob == Diff3D.OBB(Vec3(1.0, 0.5, 2.25), Vec3(2.0, 0.5, 0.25), Mat3())
    @test Diff3D.obb_size(ob) == Vec3(4.0, 1.0, 0.5)
    @test ob != Diff3D.OBB(Vec3(1.0, 0.5, 2.25), Vec3(2.0, 0.5, 0.25),
                           Mat3((0.0, 1.0, 0.0, -1.0, 0.0, 0.0, 0.0, 0.0, 1.0)))
    # Plane z = 2.4 (normal +z, constant -2.4, Plane.distanceToPoint
    # convention) cuts the box; z = -2.4 does not.
    @test Diff3D.obb_intersects_plane(ob, Plane(Vec3(0.0, 0.0, 1.0), -2.4))
    @test !Diff3D.obb_intersects_plane(ob, Plane(Vec3(0.0, 0.0, 1.0), 2.4))
    @test Diff3D.obb_intersects_plane(ob, Plane(Vec3(0.0, 0.0, 1.0), -2.4)) ==
          plane_intersects_box(Plane(Vec3(0.0, 0.0, 1.0), -2.4), box)
    @test_throws ArgumentError Diff3D.obb_intersects_obb(ob, ob; epsilon=-1.0)
end

# --- 6. ImprovedNoise (examples/jsm/math/ImprovedNoise.js) --------------------

@testset "audit3c leftovers: improved_noise matches three.js bit for bit" begin
    # Oracle: three.js r186 ImprovedNoise.noise under Node at 3000 points from
    # the Park-Miller sequence (seed 777): coordinates in (-4, 4), (-300, 300)
    # (cells wrapping at 256) and (-3e9, 3e9) (ToInt32 wrapping of the cell);
    # the hash covers the IEEE bits of every value.
    g = _ParkMiller(777.0)
    vals = Float64[]
    for i in 0:2999
        s = i < 1000 ? 4.0 : i < 2000 ? 300.0 : 3e9
        x = (_pm_next!(g) * 2 - 1) * s
        y = (_pm_next!(g) * 2 - 1) * s
        z = (_pm_next!(g) * 2 - 1) * s
        push!(vals, Diff3D.improved_noise(x, y, z))
    end
    @test vals[1:3] == [-0.3129413653566252, 0.1467772163474088, -0.5445284424654825]
    @test _sha_hex(join(_hex64.(vals), ",")) ==
          "578763c4bdc3ba8b42babd9a33a306087a276f99f861544ad16e6810202ae69a"
    special = [Diff3D.improved_noise(p...) for p in
               ((0.5, 0.25, 0.75), (-0.5, -1.25, 2.75), (3, 4, 5), (255.5, 256.5, -256.5),
                (1e10 + 0.5, -1e10 + 0.25, 7.125))]
    @test special == [-0.4098787307739258, -0.2264237403869629, 0.0, -0.125,
                      -0.025135040283203125]
    @test isnan(Diff3D.improved_noise(Inf, 0.0, 0.0)) && isnan(Diff3D.improved_noise(NaN, 1.0, 2.0))
    # Derivatives flow through the interpolation (the cell index is constant).
    f(t) = Diff3D.improved_noise(t, 0.3, 0.7)
    h = 1e-6
    @test isapprox(ForwardDiff.derivative(f, 1.4), (f(1.4 + h) - f(1.4 - h)) / (2h); atol=1e-7)
    @test ForwardDiff.derivative(f, 1.4) != 0
end

# --- 7a. ConvexGeometry volume test in linear time ----------------------------

@testset "audit3c leftovers: linear-time ConvexGeometry volume test keeps its answers" begin
    # The linear-time decision must accept and reject exactly what the
    # exhaustive quadruple scan does, on solid, exactly flat, rounding-noisy
    # flat, near-flat, collinear and needle-shaped sets around the eps = 1e-9
    # tolerance (coordinates normalized to |x| <= 1, as ConvexGeometry does).
    g = _ParkMiller(4242.0)
    u() = 2 * _pm_next!(g) - 1
    dir() = (d = Vec3(u(), u(), u()); d * (1 / sqrt(d.x^2 + d.y^2 + d.z^2)))
    gens = (
        n -> [Vec3(u(), u(), u()) for _ in 1:n],
        n -> [Vec3(u(), u(), 0.0) for _ in 1:n],
        n -> [(t = u(); Vec3(t, t, u())) for _ in 1:n],
        n -> [(a = round(8u()); b = round(8u()); Vec3(a / 8, b / 8, (4 - a - b) / 16)) for _ in 1:n],
        n -> [(x = u(); y = u(); Vec3(0.6x + 0.1y, 0.8x - 0.05y, 0.3y)) for _ in 1:n],
        n -> [Vec3(u(), u(), 1e-20 * u()) for _ in 1:n],
        n -> [Vec3(u(), u(), 1e-30 * u()) for _ in 1:n],
        n -> (d = dir(); [d * u() for _ in 1:n]),
        n -> (d = dir(); [d * u() + Vec3(u(), u(), u()) * 1e-12 for _ in 1:n]),
        n -> (d = dir(); [d * u() + Vec3(u(), u(), u()) * 3e-10 for _ in 1:n]),
        n -> (d = dir(); [d * u() + Vec3(u(), u(), u()) * 1e-9 for _ in 1:n]),
        n -> (d = dir(); [d * u() + Vec3(u(), u(), u()) * 1e-8 for _ in 1:n]),
    )
    mismatches = 0
    accepted = zeros(Int, length(gens))
    for (k, gen) in enumerate(gens), trial in 1:60
        n = 4 + trial % 20
        p = gen(n)
        fast = Diff3D._convex_has_volume(p, 1e-9)
        mismatches += fast != Diff3D._convex_has_volume_scan(p, 1e-9)
        accepted[k] += fast
    end
    @test mismatches == 0
    # Every class decided as expected, the needles at 3e-10 and 1e-9 both ways.
    @test accepted[[1, 5, 6, 12]] == [60, 60, 60, 60]
    @test accepted[[2, 3, 4, 7, 8, 9]] == zeros(Int, 6)
    @test 0 < accepted[10] < 60 && 0 < accepted[11] <= 60

    # Thin strips (width ~eps across the long axis) in slabs ~eps^3 / width
    # thick: base triangle abc's plane test alone under-estimates the
    # determinants of the strip's other quadruples (by up to about 4x), so a
    # set the exhaustive scan accepts must not be rejected as flat.
    strip_mismatches = 0
    strip_accepted = 0
    for trial in 1:300
        w = (0.4 + 2 * _pm_next!(g)) * 1e-9
        zmax = (0.1 + 6 * _pm_next!(g)) * 1e-27 / (2w)
        p = [Vec3(u(), w * u(), zmax * u()) for _ in 1:(5 + trial % 8)]
        p[1] = Vec3(-1.0, 0.0, 0.0)
        fast = Diff3D._convex_has_volume(p, 1e-9)
        strip_mismatches += fast != Diff3D._convex_has_volume_scan(p, 1e-9)
        strip_accepted += fast
    end
    @test strip_mismatches == 0
    @test 0 < strip_accepted < 300
    strip = [Vec3(-1.0, 0.0, 0.0), Vec3(-0.8243155139400338, 1.0494481439889829e-9, 1.042105034762358e-19),
             Vec3(0.45408116139853605, -6.059112080929387e-10, -4.69556722988915e-21),
             Vec3(-0.23614510762406526, 8.966280760215502e-10, 2.788758423975995e-20),
             Vec3(0.9211006843100038, -3.832624874618439e-10, 1.207042828708795e-19),
             Vec3(-0.7303472087309022, 5.643802537493703e-10, -3.251921937660358e-20),
             Vec3(-0.28518345683571833, 7.57915068293702e-11, 9.00275000209887e-20),
             Vec3(0.835460061911071, -6.919393877497645e-10, -2.326862367630268e-19),
             Vec3(-0.022979857794172664, -5.7825596122847825e-12, 9.285521866009144e-20),
             Vec3(-0.7521091599923049, -2.791297542712311e-10, -9.247906520692604e-20),
             Vec3(0.4476248939449867, -1.0486860625115276e-9, -1.4596257329317344e-19),
             Vec3(-0.771197741620018, -1.024099953941233e-9, 1.565989556514865e-19)]
    # release-2.1's exhaustive scan accepts this strip.
    @test Diff3D._convex_has_volume_scan(strip, 1e-9)
    @test Diff3D._convex_has_volume(strip, 1e-9)

    # A large coplanar input is rejected without the quadruple scan.
    flat = [Vec3(u(), u(), 0.0) for _ in 1:3000]
    @test_throws ArgumentError ConvexGeometry(flat)
    @test ConvexGeometry([Vec3(0.0, 0.0, 0.0), Vec3(1.0, 0.0, 0.0), Vec3(0.0, 1.0, 0.0),
                          Vec3(0.0, 0.0, 1.0)]).n_vertices == 12
end

# --- 7b. CurvePath.getPoints repeats that differ in the sign of zero ----------

@testset "audit3c leftovers: CurvePath get_points treats 0 and -0 as one point" begin
    # three.js r186 CurvePath.getPoints (CurvePath.js:218, :227) compares with
    # Vector2/Vector3.equals (component ===, so -0 === 0). Oracle under Node:
    # p1 -> [[1,1],[-0,0],[2,0]], p2 -> [[0,0],[1,0],[-0,0]], p3 -> 3 points.
    p1 = CurvePath([LineCurve(Vec2(1.0, 1.0), Vec2(-0.0, 0.0)),
                    LineCurve(Vec2(0.0, -0.0), Vec2(2.0, 0.0))])
    pts = get_points(p1)
    @test length(pts) == 3
    @test [(p.x, p.y) for p in pts] == [(1.0, 1.0), (-0.0, 0.0), (2.0, 0.0)]
    @test signbit(pts[2].x) && !signbit(pts[2].y)
    p2 = CurvePath([LineCurve(Vec2(0.0, 0.0), Vec2(1.0, 0.0)),
                    LineCurve(Vec2(1.0, 0.0), Vec2(-0.0, 0.0))]; auto_close=true)
    pts2 = get_points(p2)
    @test length(pts2) == 3 && signbit(pts2[3].x)
    p3 = CurvePath([LineCurve3(Vec3(1.0, 1.0, 1.0), Vec3(0.0, -0.0, 0.0)),
                    LineCurve3(Vec3(-0.0, 0.0, 0.0), Vec3(0.0, 2.0, 0.0))])
    @test length(get_points(p3)) == 3
end
