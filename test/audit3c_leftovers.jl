using Test, Diff3D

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
    # (AnimationAction.js:771-779 LoopOnce, :819-829 repetitions exhausted)
    # and 'loop' (:847-853) through EventDispatcher.dispatchEvent
    # (core/EventDispatcher.js:83-107). Oracle: three.js r186 under Node,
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
    # calls the next listener, EventDispatcher.js:93-100), and setTime.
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
    # Removing an unregistered listener is ignored (EventDispatcher.js:58-76).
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
