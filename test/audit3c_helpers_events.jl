using Test, Diff3D

# Oracles are three.js r186 run under Node (build/three.module.js); each block
# names the three.js source it reproduces.

@testset "EventDispatcher reproduces EventDispatcher.js" begin
    # Oracle: new THREE.EventDispatcher() driven through the same sequence logs
    # ["has0:false","has1:truefalse","a:x:true","b:x","a2:x","target_after:null",
    #  "a:x:true","b:x","c:x","has2:false","b:x","c:x","s1","s2",
    #  "v_target:true:null","never_target:false"].
    d = Diff3D.EventDispatcher()
    log = String[]
    a = e -> push!(log, "a:$(e[:type]):$(e[:target] === d)")
    c = e -> push!(log, "c:$(e[:type])")
    a2 = e -> push!(log, "a2:$(e[:type])")
    b = e -> (push!(log, "b:$(e[:type])"); Diff3D.add_event_listener!(d, :x, c);
              Diff3D.remove_event_listener!(d, :x, a2))
    push!(log, "has0:$(Diff3D.has_event_listener(d, :x, a))")
    @test Diff3D.add_event_listener!(d, :x, a) === d
    Diff3D.add_event_listener!(d, :x, b)
    Diff3D.add_event_listener!(d, :x, a2)
    Diff3D.add_event_listener!(d, :x, a)          # stored once (EventDispatcher.js:28)
    push!(log, "has1:$(Diff3D.has_event_listener(d, :x, a))$(Diff3D.has_event_listener(d, :y, a))")
    ev = Dict{Symbol, Any}(:type => :x)
    # dispatchEvent works on `slice(0)` (EventDispatcher.js:116): c, added by b,
    # is not called; a2, removed by b, still is.
    @test Diff3D.dispatch_event!(d, ev) === nothing
    push!(log, "target_after:$(ev[:target] === nothing ? "null" : "set")")
    Diff3D.dispatch_event!(d, ev)
    Diff3D.remove_event_listener!(d, :x, a)
    @test Diff3D.remove_event_listener!(d, :x, a) === d   # absent: ignored
    Diff3D.remove_event_listener!(d, :z, a)
    push!(log, "has2:$(Diff3D.has_event_listener(d, :x, a))")
    Diff3D.dispatch_event!(d, Dict{Symbol, Any}(:type => :x))
    Diff3D.dispatch_event!(d, Dict{Symbol, Any}(:type => :y))
    s2 = e -> push!(log, "s2")
    s1 = function (e)
        push!(log, "s1")
        Diff3D.remove_event_listener!(d, :w, e[:s1])
        Diff3D.remove_event_listener!(d, :w, s2)
    end
    Diff3D.add_event_listener!(d, :w, s1)
    Diff3D.add_event_listener!(d, :w, s2)
    Diff3D.dispatch_event!(d, Dict{Symbol, Any}(:type => :w, :s1 => s1))
    Diff3D.dispatch_event!(d, Dict{Symbol, Any}(:type => :w, :s1 => s1))
    Diff3D.add_event_listener!(d, :v, a)
    Diff3D.remove_event_listener!(d, :v, a)
    ev2 = Dict{Symbol, Any}(:type => :v)
    Diff3D.dispatch_event!(d, ev2)               # an emptied list still sets target
    push!(log, "v_target:$(haskey(ev2, :target)):$(ev2[:target] === nothing ? "null" : "set")")
    ev3 = Dict{Symbol, Any}(:type => :never)
    Diff3D.dispatch_event!(d, ev3)
    push!(log, "never_target:$(haskey(ev3, :target))")
    @test log == ["has0:false", "has1:truefalse", "a:x:true", "b:x", "a2:x",
                  "target_after:null", "a:x:true", "b:x", "c:x", "has2:false",
                  "b:x", "c:x", "s1", "s2", "v_target:true:null", "never_target:false"]

    # A NamedTuple event reaches each listener with `target` merged in.
    got = Any[]
    nt = Diff3D.EventDispatcher()
    Diff3D.add_event_listener!(nt, :drag, e -> push!(got, e))
    Diff3D.dispatch_event!(nt, (type=:drag, object=42))
    @test got == [(type=:drag, object=42, target=nt)]
    # Invalid events, listeners and targets are rejected.
    @test_throws ArgumentError Diff3D.add_event_listener!(nt, :drag, 3)
    @test_throws ArgumentError Diff3D.dispatch_event!(nt, (object=1,))
    @test_throws ArgumentError Diff3D.dispatch_event!(nt, (type="drag",))
    @test_throws ArgumentError Diff3D.dispatch_event!(nt, :drag)
    @test_throws ArgumentError Diff3D.add_event_listener!(Group(), :x, identity)
    @test !Diff3D.has_event_listener(Diff3D.EventDispatcher(), :x, identity)
    @test Diff3D.remove_event_listener!(Diff3D.EventDispatcher(), :x, identity) isa Diff3D.EventDispatcher
end

@testset "AnimationActionMixer listeners live in its EventDispatcher" begin
    root = Group()
    clip = AnimationClip("c", 0.5, AbstractKeyframeTrack[
        KeyframeTrack(root, :position, [0.0, 0.5], [Vec3(0.0, 0.0, 0.0), Vec3(1.0, 0.0, 0.0)])])
    mixer = AnimationActionMixer(root)
    action = mixer_clip_action(mixer, clip)
    action_set_loop!(action, :once, 1)
    action_play!(action)
    seen = Any[]
    f = e -> push!(seen, (e.type, e.direction, e.target === mixer))
    # The mixer functions and the general ones see the same registry.
    Diff3D.mixer_add_event_listener!(mixer, :finished, f)
    @test Diff3D.has_event_listener(mixer, :finished, f)
    g = e -> push!(seen, :generic)
    Diff3D.add_event_listener!(mixer, :finished, g)
    @test Diff3D.mixer_has_event_listener(mixer, :finished, g)
    mixer_update!(mixer, 0.6)
    @test seen == Any[(:finished, 1, true), :generic]
    Diff3D.remove_event_listener!(mixer, :finished, g)
    @test !Diff3D.mixer_has_event_listener(mixer, :finished, g)
    # three.js AnimationMixer is a general EventDispatcher: any type works
    # through the general functions, the mixer ones keep their two types.
    Diff3D.add_event_listener!(mixer, :custom, g)
    Diff3D.dispatch_event!(mixer, (type=:custom,))
    @test seen[end] === :generic
    @test_throws ArgumentError Diff3D.mixer_add_event_listener!(mixer, :custom, g)
end

# ---- Control events ----
# The scenarios below were replayed on three.js r186 controls under Node with
# a minimal DOM (an element 400x300 at the page origin firing pointer, wheel
# and key events, a requestAnimationFrame queue and a settable
# performance.now); each expected log lists the event types in dispatch order
# as a listener on every type recorded them.

_he_log(prefix, n, token, suffix) =
    join(filter(!isempty, [prefix; fill(token, n); suffix]), " ")

_he_arg(s, i, default) = length(s) >= i ? s[i] : default

function _he_camera(kind::Symbol)
    cam = kind === :ortho ?
        OrthographicCamera(left=-2.0, right=2.0, bottom=-1.5, top=1.5, near=0.1, far=100.0) :
        PerspectiveCamera(fov=deg2rad(45.0), aspect=400 / 300, near=0.1, far=100.0)
    cam.position = Vec3(1.0, 2.0, 5.0)
    cam.target = Vec3(0.0, 0.0, 0.0)
    return cam
end

function _he_controls(kind::Symbol, cam)
    kind === :orbit && return OrbitControls(cam; element_width=400, element_height=300)
    kind === :map && return MapControls(cam; element_width=400, element_height=300)
    kind === :trackball &&
        return TrackballControls(cam; element_width=400, element_height=300)
    kind === :fly && return FlyControls(cam)
    return PointerLockControls(cam)
end

# Replays a scenario on Orbit/Map/Trackball/Fly/PointerLock controls; a step is
# (op, args...) as the three.js driver took it, and `:set` names the three.js
# property and then the Diff3D field.
function _he_run(kind::Symbol, camkind::Symbol, steps)
    c = _he_controls(kind, _he_camera(camkind))
    log = String[]
    for t in (:change, :start, :end, :lock, :unlock)
        Diff3D.add_event_listener!(c, t, e -> push!(log, String(e.type)))
    end
    orbit = kind === :orbit || kind === :map
    for s in steps
        op = s[1]
        if op === :set
            setproperty!(c, Symbol(s[3]), s[4])
        elseif op === :pd
            ptype = Symbol(_he_arg(s, 5, "mouse"))
            if orbit
                orbit_pointer_down!(c, s[2], s[3]; button=_he_arg(s, 4, 0), pointer_type=ptype,
                                    pointer_id=_he_arg(s, 6, 1), shift_key=_he_arg(s, 7, false))
            else
                trackball_pointer_down!(c, s[2], s[3]; button=_he_arg(s, 4, 0),
                                        pointer_type=ptype, pointer_id=_he_arg(s, 6, 1))
            end
        elseif op === :pm
            move! = orbit ? orbit_pointer_move! : trackball_pointer_move!
            move!(c, s[2], s[3]; pointer_type=Symbol(_he_arg(s, 4, "mouse")),
                  pointer_id=_he_arg(s, 5, 1))
        elseif op === :pu
            if orbit
                orbit_pointer_up!(c; pointer_id=s[2])
            else
                trackball_pointer_up!(c, _he_arg(s, 4, 0), _he_arg(s, 5, 0);
                                      pointer_type=Symbol(_he_arg(s, 3, "mouse")), pointer_id=s[2])
            end
        elseif op === :w
            orbit ? orbit_wheel!(c, s[2]; x=_he_arg(s, 3, 0), y=_he_arg(s, 4, 0)) :
                    trackball_wheel!(c, s[2])
        elseif op === :k
            orbit ? orbit_key_down!(c, s[2]; shift_key=_he_arg(s, 3, false)) :
                kind === :trackball ? trackball_key_down!(c, s[2]) : fly_key_down!(c, s[2])
        elseif op === :ku
            orbit ? orbit_key_up!(c, s[2]) :
                kind === :trackball ? trackball_key_up!(c) : fly_key_up!(c, s[2])
        elseif op === :upd
            kind === :fly ? fly_update!(c, s[2]) :
                orbit ? orbit_update!(c) : trackball_update!(c)
        elseif op === :updn
            foreach(_ -> orbit_update!(c), 1:s[2])
        elseif op === :reset
            orbit ? orbit_reset!(c) : trackball_reset!(c)
        elseif op === :lock
            pointerlock_lock!(c)
        elseif op === :unlock
            pointerlock_unlock!(c)
        else
            @assert op === :mm
            pointerlock_move!(c, s[2], s[3])
        end
    end
    return join(log, " ")
end

# Two unit boxes at x = -1.5 and 1.5 and a group at y = 1.2 holding a smaller
# box, seen from (0, 0, 6).
function _he_drag_objects()
    a = Mesh(BoxGeometry(), MeshBasicMaterial(); name="a")
    a.position = Vec3(-1.5, 0.0, 0.0)
    b = Mesh(BoxGeometry(), MeshBasicMaterial(); name="b")
    b.position = Vec3(1.5, 0.0, 0.0)
    g = Group(; name="g")
    g.position = Vec3(0.0, 1.2, 0.0)
    add!(g, Mesh(BoxGeometry(width=0.8, height=0.8, depth=0.8), MeshBasicMaterial(); name="c"))
    scene = Scene()
    add!(scene, a); add!(scene, b); add!(scene, g)
    return AbstractObject3D[a, b, g]
end

function _he_front_camera()
    cam = PerspectiveCamera(fov=deg2rad(45.0), aspect=400 / 300, near=0.1, far=100.0)
    cam.position = Vec3(0.0, 0.0, 6.0)
    cam.target = Vec3(0.0, 0.0, 0.0)
    return cam
end

_he_name(v) = v === nothing ? "none" : v isa AbstractObject3D ? v.name : string(v)

# Replays a DragControls, TransformControls or ArcballControls scenario. Under
# three.js TransformControls was driven by attach/setMode/setSpace/axis/
# setTranslationSnap/pointerDown/pointerMove/pointerUp/reset; `:tmove` (a
# pointerMove that moved the object) maps to transform_apply!, which ends like
# pointerMove (TransformControls.js:768-769).
function _he_run_other(kind::Symbol, steps)
    log = String[]
    objects = AbstractObject3D[]
    clock = 0.0
    if kind === :drag
        objects = _he_drag_objects()
        c = DragControls(objects, _he_front_camera(); element_width=400, element_height=300)
        for t in (:dragstart, :drag, :dragend, :hoveron, :hoveroff)
            Diff3D.add_event_listener!(c, t, e -> push!(log, "$(e.type):$(e.object.name)"))
        end
    elseif kind === :transform
        objects = _he_drag_objects()
        c = TransformControls(_he_front_camera(); axis=nothing)
        for t in (:change, :mouseDown, :mouseUp, :objectChange)
            Diff3D.add_event_listener!(c, t, e -> push!(log,
                haskey(e, :mode) ? "$(e.type):$(e.mode)" : String(e.type)))
        end
        for p in ("object", "mode", "space", "axis", "enabled", "dragging",
                  "translationSnap", "rotationSnap", "scaleSnap")
            Diff3D.add_event_listener!(c, Symbol("$p-changed"),
                                       e -> push!(log, "$(e.type)=$(_he_name(e.value))"))
        end
    else
        cam = _he_camera(:persp)
        scene = nothing
        if kind === :arcball_scene
            scene = Scene()
            add!(scene, cam)
            add!(scene, Mesh(BoxGeometry(width=2.0, height=2.0, depth=2.0), MeshBasicMaterial()))
        end
        c = Diff3D.ArcballControls(cam, scene; element_width=400, element_height=300)
        for t in (:change, :start, :end)
            Diff3D.add_event_listener!(c, t, e -> push!(log, String(e.type)))
        end
    end
    arcball = kind !== :drag && kind !== :transform
    for s in steps
        op = s[1]
        if op === :time
            clock = Float64(s[2])
        elseif op === :set
            kind === :transform && s[3] == "enabled" ? transform_set_enabled!(c, s[4]) :
                setproperty!(c, Symbol(s[3]), s[4])
        elseif op === :pd
            ptype = Symbol(_he_arg(s, 5, "mouse"))
            arcball ? Diff3D.arcball_pointer_down!(c, s[2], s[3]; time=clock,
                          button=_he_arg(s, 4, 0), pointer_type=ptype, pointer_id=_he_arg(s, 6, 1)) :
                      drag_pointer_down!(c, s[2], s[3]; button=_he_arg(s, 4, 0), pointer_type=ptype)
        elseif op === :pm
            ptype = Symbol(_he_arg(s, 4, "mouse"))
            arcball ? Diff3D.arcball_pointer_move!(c, s[2], s[3]; time=clock, pointer_type=ptype,
                                                   pointer_id=_he_arg(s, 5, 1)) :
                      drag_pointer_move!(c, s[2], s[3]; pointer_type=ptype)
        elseif op === :pu
            arcball ? Diff3D.arcball_pointer_up!(c, s[2], s[3]; time=clock,
                          pointer_type=Symbol(_he_arg(s, 4, "mouse")), pointer_id=_he_arg(s, 5, 1)) :
                      drag_pointer_up!(c)
        elseif op === :w
            Diff3D.arcball_wheel!(c, s[2]; x=_he_arg(s, 3, 0), y=_he_arg(s, 4, 0))
        elseif op === :frames
            for i in 0:(s[4] - 1)
                clock = Float64(s[2] + i * s[3])
                Diff3D.arcball_animation_frame!(c, clock)
            end
        elseif op === :attach
            transform_attach!(c, objects[s[2] + 1])
        elseif op === :detach
            transform_detach!(c)
        elseif op === :mode
            transform_set_mode!(c, Symbol(s[2]))
        elseif op === :space
            transform_set_space!(c, Symbol(s[2]))
        elseif op === :axis
            transform_set_axis!(c, Symbol(s[2]))
        elseif op === :tsnap
            transform_set_translation_snap!(c, s[2])
        elseif op === :tdown || op === :tdom_down
            Diff3D.transform_pointer_down!(c; button=_he_arg(s, 2, 0))
        elseif op === :tmove
            transform_apply!(c, Vec3(0.1, 0.0, 0.0))
        elseif op === :tup || op === :tdom_up
            Diff3D.transform_pointer_up!(c; button=_he_arg(s, 2, 0))
        elseif op === :treset
            Diff3D.transform_reset!(c)
        elseif op === :reset
            Diff3D.arcball_reset!(c)
        elseif op === :gizmos
            Diff3D.arcball_set_gizmos_visible!(c, s[2])
        elseif op === :tbradius
            Diff3D.arcball_set_tb_radius!(c, s[2])
        else
            @assert op === :resize
            Diff3D.arcball_resize!(c)
        end
    end
    return join(log, " ")
end

function _he_allocations(f)
    f(); f()
    return minimum(@allocated(f()) for _ in 1:3)
end

@testset "Orbit, Map, Trackball, Fly and PointerLock controls dispatch three.js events" begin
    # OrbitControls.js: change at reset 628 and in update 918 (with the
    # zoomChanged / _EPS tests of 900-926); start at 1738 (pointer down with a
    # state), 1876 (touch start), 1782 (wheel, then update and end 1786); end at
    # 1621 (last pointer up). TrackballControls.js: change in update 388/405
    # and reset 440; start 939/1037, end 967/1102, wheel start+end 998-999.
    # FlyControls.js:158 change after update moves or turns the camera
    # (lasts from 75-76). PointerLockControls.js: change 236, lock 244,
    # unlock 250.
    cases = [
    ("o_rotate", :orbit, :persp, Any[(:pd, 100, 100, 0), (:pm, 110, 100), (:pm, 110, 100), (:pm, 130, 90), (:pu, 1)],
     "start change change end"),
    ("o_wheel", :orbit, :persp, Any[(:w, -100, 200, 150), (:w, 120, 10, 10), (:set, "enableZoom", "enable_zoom", false), (:w, -100, 200, 150)],
     "start change end start change end"),
    ("o_pan_dolly", :orbit, :persp, Any[(:pd, 50, 50, 2), (:pm, 60, 70), (:pu, 1), (:pd, 50, 50, 1), (:pm, 50, 80), (:pm, 50, 80), (:pm, 50, 60), (:pu, 1)],
     "start change end start change change end"),
    ("o_nobutton", :orbit, :persp, Any[(:pd, 10, 10, 3), (:pm, 20, 20), (:pu, 1), (:pu, 1), (:pd, 10, 10, 0, "mouse", 1, true), (:pm, 30, 20), (:pu, 1)],
     "end start change end"),
    ("o_touch", :orbit, :persp, Any[(:pd, 100, 100, 0, "touch", 1), (:pm, 120, 100, "touch", 1), (:pd, 200, 200, 0, "touch", 2), (:pm, 210, 220, "touch", 2), (:pu, 2, "touch"), (:pm, 130, 110, "touch", 1), (:pu, 1, "touch")],
     "start change start change start change end"),
    ("o_keys", :orbit, :persp, Any[(:k, "ArrowUp"), (:k, "ArrowLeft", true), (:k, "KeyX"), (:k, "ArrowDown")],
     "change change change"),
    ("o_update", :orbit, :persp, Any[(:upd,), (:set, "autoRotate", "auto_rotate", true), (:upd,), (:upd,), (:pd, 100, 100, 0), (:upd,), (:pu, 1), (:upd,)],
     "change change start end change"),
    ("o_reset", :orbit, :persp, Any[(:pd, 100, 100, 0), (:pm, 160, 120), (:pu, 1), (:reset,), (:upd,)],
     "start change end change change"),
    ("o_damping", :orbit, :persp, Any[(:set, "enableDamping", "enable_damping", true), (:pd, 100, 100, 0), (:pm, 150, 100), (:pu, 1), (:updn, 300)],
     _he_log("start change end", 123, "change", "")),
    ("o_ortho", :orbit, :ortho, Any[(:w, -100, 200, 150), (:pd, 100, 100, 1), (:pm, 100, 130), (:pu, 1), (:upd,)],
     "start change end start change end"),
    ("o_cursor", :orbit, :persp, Any[(:set, "zoomToCursor", "zoom_to_cursor", true), (:w, -100, 300, 100), (:w, 100, 50, 250)],
     "start change end start change end"),
    ("o_disabled", :orbit, :persp, Any[(:set, "enabled", "enabled", false), (:pd, 100, 100, 0), (:pm, 150, 100), (:pu, 1), (:w, -100), (:k, "ArrowUp"), (:upd,)],
     ""),
    ("m_pan", :map, :persp, Any[(:pd, 100, 100, 0), (:pm, 120, 110), (:pu, 1), (:pd, 100, 100, 2), (:pm, 90, 100), (:pu, 1)],
     "start change end start change end"),
    ("t_mouse", :trackball, :persp, Any[(:pd, 100, 100, 0), (:pm, 120, 110), (:upd,), (:upd,), (:pu, 1), (:upd,), (:upd,), (:upd,)],
     "start change change end change change change"),
    ("t_wheel", :trackball, :persp, Any[(:w, -100), (:upd,), (:upd,), (:set, "noZoom", "no_zoom", true), (:w, -100)],
     "start end change change"),
    ("t_touch", :trackball, :persp, Any[(:pd, 100, 100, 0, "touch", 1), (:pd, 200, 150, 0, "touch", 2), (:pm, 220, 170, "touch", 2), (:upd,), (:pu, 2, "touch", 220, 170), (:pu, 1, "touch", 100, 100), (:upd,)],
     "start start change end end change"),
    ("t_reset", :trackball, :persp, Any[(:reset,), (:upd,), (:pd, 100, 100, 2), (:pm, 130, 100), (:upd,), (:pu, 1), (:reset,)],
     "change start change end change"),
    ("t_ortho", :trackball, :ortho, Any[(:pd, 100, 100, 1), (:pm, 100, 140), (:upd,), (:pu, 1), (:upd,)],
     "start change end change"),
    ("t_keys", :trackball, :persp, Any[(:k, "KeyA"), (:pd, 100, 100, 2), (:pm, 110, 120), (:upd,), (:pu, 1), (:ku, "KeyA")],
     "start change end"),
    ("t_disabled", :trackball, :persp, Any[(:set, "enabled", "enabled", false), (:pd, 100, 100, 0), (:pm, 130, 100), (:pu, 1), (:w, -100)],
     ""),
    ("f_update", :fly, :persp, Any[(:upd, 0.1), (:upd, 0.1), (:k, "KeyW"), (:upd, 0.1), (:ku, "KeyW"), (:upd, 0.1), (:k, "KeyQ"), (:upd, 0.5), (:ku, "KeyQ"), (:upd, 0.5)],
     "change change change"),
    ("f_tiny", :fly, :persp, Any[(:upd, 0.1), (:set, "movementSpeed", "movement_speed", 0.001), (:k, "KeyD"), (:upd, 0.1), (:upd, 0.1), (:set, "enabled", "enabled", false), (:upd, 100)],
     "change"),
    ("p_lock", :pointerlock, :persp, Any[(:mm, 10, 5), (:lock,), (:mm, 10, 5), (:mm, 0, 0), (:unlock,), (:mm, 10, 5), (:lock,), (:set, "enabled", "enabled", false), (:mm, 3, 3)],
     "lock change change unlock lock"),
    ]
    for (name, kind, camkind, steps, expected) in cases
        @test (name, _he_run(kind, camkind, steps)) == (name, expected)
    end
end

@testset "Drag, Transform and Arcball controls dispatch three.js events" begin
    # DragControls.js: drag 258/267, hoveroff 292/312, hoveron 301,
    # dragstart 368/376, dragend 394. TransformControls.js: '<prop>-changed'
    # then change at 123-124 (object, mode, space, axis, enabled, dragging,
    # snaps), mouseDown 506, change+objectChange 768-769 and 841-842 (reset),
    # mouseUp 780. ArcballControls.js: start/change/end at the gesture
    # handlers (e.g. 493-523 pointer, 559-601 wheel, 840-1145 gestures and
    # animations, 1960-2269 reset/state/radius/gizmos, 2998-3025 resize).
    cases = [
    ("d_hover", :drag, :none, Any[(:pm, 109, 150), (:pm, 110, 150), (:pm, 291, 150), (:pm, 200, 40), (:pm, 200, 41)],
     "hoveron:a hoveroff:a hoveron:b hoveroff:b"),
    ("d_pan", :drag, :none, Any[(:pd, 109, 150), (:pm, 130, 140), (:pm, 150, 140), (:pu,), (:pd, 200, 40), (:pm, 210, 40), (:pu,)],
     "dragstart:a drag:a drag:a dragend:a"),
    ("d_rotate", :drag, :none, Any[(:pd, 291, 150, 2), (:pm, 300, 150), (:pu,), (:pd, 291, 150, 1), (:pm, 280, 150), (:pu,)],
     "dragstart:b drag:b dragend:b dragstart:b drag:b dragend:b"),
    ("d_touch", :drag, :none, Any[(:pd, 109, 150, 0, "touch"), (:pm, 120, 150, "touch"), (:pu,), (:pm, 109, 150, "touch")],
     "dragstart:a drag:a dragend:a"),
    ("d_group", :drag, :none, Any[(:set, "transformGroup", "transform_group", true), (:pd, 200, 78), (:pm, 210, 70), (:pu,)],
     "dragstart:g drag:g dragend:g"),
    ("d_disabled", :drag, :none, Any[(:set, "enabled", "enabled", false), (:pm, 109, 150), (:pd, 109, 150), (:pm, 130, 140), (:pu,)],
     ""),
    ("t_props", :transform, :none, Any[(:attach, 0), (:mode, "rotate"), (:mode, "rotate"), (:space, "local"), (:tsnap, 0.5), (:tsnap, 0.5), (:detach,), (:detach,)],
     "object-changed=a change mode-changed=rotate change space-changed=local change translationSnap-changed=0.5 change object-changed=none change"),
    ("t_drag", :transform, :none, Any[(:attach, 0), (:axis, "X"), (:tdown,), (:tdown,), (:tmove, 0.2, 0.1), (:treset,), (:tup,), (:tup,), (:treset,)],
     "object-changed=a change axis-changed=X change dragging-changed=true change mouseDown:translate change objectChange change objectChange mouseUp:translate dragging-changed=false change axis-changed=none change"),
    ("t_buttons", :transform, :none, Any[(:attach, 1), (:axis, "Y"), (:tdown, 2), (:tdown,), (:tup, 2), (:tup,)],
     "object-changed=b change axis-changed=Y change dragging-changed=true change mouseDown:translate mouseUp:translate dragging-changed=false change axis-changed=none change"),
    ("t_disabled", :transform, :none, Any[(:attach, 0), (:axis, "Z"), (:set, "enabled", "enabled", false), (:tdom_down,), (:tdom_up,), (:treset,)],
     "object-changed=a change axis-changed=Z change enabled-changed=false change"),
    ("a_rotate", :arcball, :none, Any[(:time, 0), (:pd, 200, 150), (:time, 10), (:pm, 210, 150), (:time, 20), (:pm, 230, 160), (:time, 30), (:pu, 230, 160), (:frames, 46, 16, 40)],
     _he_log("start change change change end", 30, "change", "")),
    ("a_rotate_slow", :arcball, :none, Any[(:time, 0), (:pd, 200, 150), (:time, 10), (:pm, 210, 150), (:time, 500), (:pu, 210, 150), (:frames, 520, 16, 3)],
     "start change change change end"),
    ("a_pan", :arcball, :none, Any[(:time, 0), (:pd, 200, 150, 2), (:time, 10), (:pm, 220, 170), (:time, 20), (:pm, 220, 170), (:time, 30), (:pu, 220, 170)],
     "start change change change end"),
    ("a_wheel", :arcball, :none, Any[(:w, -125, 200, 150), (:w, 250, 10, 10), (:set, "enableZoom", "enable_zoom", false), (:w, -125, 200, 150)],
     "start change end start change end"),
    ("a_touch", :arcball, :none, Any[(:time, 0), (:pd, 200, 150, 0, "touch", 1), (:time, 5), (:pd, 300, 150, 0, "touch", 2), (:time, 10), (:pm, 310, 160, "touch", 2), (:time, 20), (:pu, 310, 160, "touch", 2), (:time, 30), (:pm, 205, 150, "touch", 1), (:time, 40), (:pu, 205, 150, "touch", 1)],
     "start change start start start change change change end end end change end"),
    ("a_misc", :arcball, :none, Any[(:gizmos, false), (:tbradius, 0.5), (:resize,), (:reset,)],
     "change change change change"),
    ("a_focus", :arcball_scene, :none, Any[(:set, "enableAnimations", "enable_animations", false), (:time, 0), (:pd, 200, 150), (:time, 50), (:pu, 200, 150), (:time, 100), (:pd, 200, 150), (:time, 150), (:pu, 200, 150)],
     "start change change end start change change end start change end"),
    ("a_focus_anim", :arcball_scene, :none, Any[(:time, 0), (:pd, 200, 150), (:time, 50), (:pu, 200, 150), (:time, 100), (:pd, 200, 150), (:time, 150), (:pu, 200, 150), (:frames, 166, 100, 8)],
     "start change end start change end start end change change change change change change"),
    ("a_disabled", :arcball, :none, Any[(:set, "enabled", "enabled", false), (:time, 0), (:pd, 200, 150), (:pm, 220, 150), (:pu, 220, 150), (:w, -125, 200, 150)],
     "change end"),
    ]
    for (name, kind, _, steps, expected) in cases
        @test (name, _he_run_other(kind, steps)) == (name, expected)
    end
end

@testset "Control events carry three.js payloads" begin
    # DragControls.js:368 `{ type: 'dragstart', object: _selected }`;
    # TransformControls.js:123 `{ type: propName + '-changed', value }` and
    # :505 `_mouseDownEvent.mode = this.mode`; EventDispatcher.js:111
    # `event.target = this`.
    objects = _he_drag_objects()
    dc = DragControls(objects, _he_front_camera(); element_width=400, element_height=300)
    seen = Any[]
    Diff3D.add_event_listener!(dc, :dragstart, e -> push!(seen, (e.object, e.target)))
    drag_pointer_down!(dc, 109, 150)
    @test length(seen) == 1 && seen[1][1] === objects[1] && seen[1][2] === dc
    tc = TransformControls(_he_front_camera(); axis=nothing)
    events = Any[]
    Diff3D.add_event_listener!(tc, Symbol("object-changed"), e -> push!(events, e))
    Diff3D.add_event_listener!(tc, :mouseDown, e -> push!(events, e))
    transform_attach!(tc, objects[2])
    transform_set_axis!(tc, :XY)
    transform_set_mode!(tc, :scale)
    Diff3D.transform_pointer_down!(tc)
    @test events[1].value === objects[2] && events[1].target === tc
    @test events[2].type === :mouseDown && events[2].mode === :scale
    @test tc.dragging
    # three.js pointerDown/pointerUp ignore buttons other than 0
    # (TransformControls.js:481, 775).
    Diff3D.transform_pointer_up!(tc; button=1)
    @test tc.dragging
    Diff3D.transform_pointer_up!(tc)
    @test !tc.dragging && tc.axis === nothing
    # PointerLockControls.enabled gates onMouseMove (PointerLockControls.js:224).
    pc = PointerLockControls(_he_camera(:persp))
    pointerlock_lock!(pc)
    pc.enabled = false
    before = pc.camera.rotation
    pointerlock_move!(pc, 10.0, 5.0)
    @test pc.camera.rotation == before
end

@testset "Controls without listeners dispatch nothing and allocate nothing" begin
    persp() = _he_camera(:persp)
    oc = OrbitControls(persp(); element_width=400, element_height=300)
    damped = OrbitControls(persp(); element_width=400, element_height=300, enable_damping=true)
    orbit_pointer_down!(damped, 100, 100); orbit_pointer_move!(damped, 150, 100)
    orbit_pointer_up!(damped)
    auto = OrbitControls(persp(); element_width=400, element_height=300, auto_rotate=true)
    tb = TrackballControls(persp(); element_width=400, element_height=300)
    trackball_pointer_down!(tb, 100, 100); trackball_pointer_move!(tb, 120, 110)
    pl = PointerLockControls(persp())
    pointerlock_lock!(pl)
    ac = Diff3D.ArcballControls(persp(); element_width=400, element_height=300)
    Diff3D.arcball_pointer_down!(ac, 200, 150; time=0.0)
    aw = Diff3D.ArcballControls(persp(); element_width=400, element_height=300)
    step = Ref(0)
    calls = (() -> orbit_update!(oc), () -> orbit_update!(damped), () -> orbit_update!(auto),
             () -> orbit_rotate!(oc, 0.001, 0.0), () -> trackball_update!(tb),
             () -> trackball_wheel!(tb, -1.0), () -> pointerlock_move!(pl, 1.0, 0.5),
             () -> Diff3D.arcball_pointer_move!(ac, 201 + (step[] += 1) % 7, 150;
                                                time=Float64(step[])),
             () -> Diff3D.arcball_wheel!(aw, -1.0; x=200, y=150),
             () -> Diff3D.arcball_update!(aw))
    if Base.JLOptions().opt_level > 0
        for f in calls
            @test _he_allocations(f) == 0
        end
        # A type whose listeners were all removed is as free as one never
        # listened to.
        g = e -> nothing
        for c in (oc, damped, auto, tb, pl, ac, aw)
            Diff3D.add_event_listener!(c, :change, g)
            Diff3D.remove_event_listener!(c, :change, g)
        end
        for f in calls
            @test _he_allocations(f) == 0
        end
    end
    @test all(c -> !Diff3D.has_event_listener(c, :change, identity), (oc, tb, pl, ac))
end

@testset "Camera controls share the AbstractControls supertype" begin
    # three.js Controls (src/extras/Controls.js:9 `class Controls extends
    # EventDispatcher`, :26 `object`, :42 `enabled = true`).
    cam = _he_camera(:persp)
    controls = (OrbitControls(cam), MapControls(cam), TrackballControls(cam),
                FlyControls(cam), FirstPersonControls(cam), PointerLockControls(cam),
                DragControls(AbstractObject3D[], cam), TransformControls(cam),
                Diff3D.ArcballControls(cam))
    for c in controls
        @test c isa Diff3D.AbstractControls
        @test c.camera === cam && c.enabled
        f = e -> nothing
        Diff3D.add_event_listener!(c, :change, f)
        @test Diff3D.has_event_listener(c, :change, f)
    end
    # PointerLockControls takes `enabled` like the other constructors;
    # disabled, mouse moves do not turn the camera (PointerLockControls.js:224).
    pc = PointerLockControls(_he_camera(:persp); enabled=false)
    @test !pc.enabled
    pointerlock_lock!(pc)
    before = pc.camera.target
    pointerlock_move!(pc, 25.0, 10.0)
    @test pc.camera.target == before
    pc.enabled = true
    pointerlock_move!(pc, 25.0, 10.0)
    @test pc.camera.target != before
end
