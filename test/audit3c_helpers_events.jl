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

# ---- Updatable helpers ----

# World-space vertex positions of a helper object (Diff3D bakes most helpers
# in world space under an identity transform).
function _he_world(object)
    world = compute_world_matrix(object)
    p = object.geometry.positions
    out = Float64[]
    for i in 1:3:length(p)
        q = mat4_transform_point(world, Vec3(p[i], p[i + 1], p[i + 2]))
        append!(out, (q.x, q.y, q.z))
    end
    return out
end

function _he_bounds(p)
    xs, ys, zs = p[1:3:end], p[2:3:end], p[3:3:end]
    return [minimum(xs), minimum(ys), minimum(zs), maximum(xs), maximum(ys), maximum(zs)]
end

_he_part(object, name) = only(filter(c -> c.name == name, get_children(object)))

_he_close(a, b; atol=2e-6) = length(a) == length(b) && all(isapprox.(a, b; atol=atol))

# The distinct points of a flat position list, rounded (and -0.0 made 0.0).
_he_points(p) = Set(ntuple(k -> round(p[i + k - 1]; digits=5) + 0.0, 3) for i in 1:3:length(p))

# An ArrowHelper cone: Diff3D's ConeGeometry gives the base cap one shared
# centre where three.js's has one per segment, so the side vertices (the
# first 12) are compared in order and the cap as a set of points.
_he_cone_close(a, b) = _he_close(a[1:36], b[1:36]) && _he_points(a) == _he_points(b)

@testset "Helpers follow their subjects like three.js update()" begin
    # Oracle: three.js r186 helpers built, their subjects changed, then
    # update() (or updateMatrixWorld) run under Node; world-space vertex data
    # in Diff3D's vertex order (triangle edges for wireframes, consecutive
    # strip points as segments), rounded to 8 digits from Float32 buffers.
    box_update = [
        -2.3710177, -1.0329387, 0.12322305, 0.37101772, 2.0329387, 3.8767769,]
    box_set = [
        2.5, -1.5, -0.5, 3.5, -0.5, 0.5,]
    box3 = [
        0.5, -2.0, 1.0, 2.0, 3.0, 1.5,]
    camera = [
        -1.95862, 0.742083, 3.4876136, -1.5575607, 0.742083, 3.7382756, -1.5575607, 0.742083,
        3.7382756, -1.5229041, 1.0505267, 3.6828251, -1.5229041, 1.0505267, 3.6828251, -1.9239634,
        1.0505267, 3.432163, -1.9239634, 1.0505267, 3.432163, -1.95862, 0.742083, 3.4876136,
        -0.34479978, -9.3166799, -16.495457, 15.69757, -9.3166799, -6.4689756, 15.69757, -9.3166799,
        -6.4689756, 17.083834, 3.0210663, -8.6869974, 17.083834, 3.0210663, -8.6869974, 1.0414638,
        3.0210663, -18.713479, 1.0414638, 3.0210663, -18.713479, -0.34479978, -9.3166799, -16.495457,
        -1.95862, 0.742083, 3.4876136, -0.34479978, -9.3166799, -16.495457, -1.5575607, 0.742083,
        3.7382756, 15.69757, -9.3166799, -6.4689756, -1.9239634, 1.0505267, 3.432163, 1.0414638,
        3.0210663, -18.713479, -1.5229041, 1.0505267, 3.6828251, 17.083834, 3.0210663, -8.6869974,
        -2.0, 1.0, 4.0, -1.95862, 0.742083, 3.4876136, -2.0, 1.0,
        4.0, -1.5575607, 0.742083, 3.7382756, -2.0, 1.0, 4.0, -1.9239634,
        1.0505267, 3.432163, -2.0, 1.0, 4.0, -1.5229041, 1.0505267, 3.6828251,
        -1.5813302, 1.0659488, 3.6424532, -1.8620717, 1.0659488, 3.4669898, -1.8620717, 1.0659488,
        3.4669898, -1.7061055, 1.2047485, 3.5297688, -1.7061055, 1.2047485, 3.5297688, -1.5813302,
        1.0659488, 3.6424532, -1.7407621, 0.89630483, 3.5852193, 8.3695169, -3.1478068, -12.591227,
        -2.0, 1.0, 4.0, -1.7407621, 0.89630483, 3.5852193, -1.9412917, 0.89630483,
        3.4598883, -1.5402324, 0.89630483, 3.7105503, -1.7580904, 0.742083, 3.6129446, -1.7234338,
        1.0505267, 3.557494, 0.34833203, -3.1478068, -17.604468, 16.390702, -3.1478068, -7.5779865,
        7.6763851, -9.3166799, -11.482216, 9.0626488, 3.0210663, -13.700238,]
    camera_colors = [
        0.0056053917, 0.015996294, 0.033104766, 0.0056053917, 0.015996294, 0.033104766, 0.0056053917, 0.015996294,
        0.033104766, 0.0056053917, 0.015996294, 0.033104766, 0.0056053917, 0.015996294, 0.033104766, 0.0056053917,
        0.015996294, 0.033104766, 0.0056053917, 0.015996294, 0.033104766, 0.0056053917, 0.015996294, 0.033104766,
        0.0056053917, 0.015996294, 0.033104766, 0.0056053917, 0.015996294, 0.033104766, 0.0056053917, 0.015996294,
        0.033104766, 0.0056053917, 0.015996294, 0.033104766, 0.0056053917, 0.015996294, 0.033104766, 0.0056053917,
        0.015996294, 0.033104766, 0.0056053917, 0.015996294, 0.033104766, 0.0056053917, 0.015996294, 0.033104766,
        0.0056053917, 0.015996294, 0.033104766, 0.0056053917, 0.015996294, 0.033104766, 0.0056053917, 0.015996294,
        0.033104766, 0.0056053917, 0.015996294, 0.033104766, 0.0056053917, 0.015996294, 0.033104766, 0.0056053917,
        0.015996294, 0.033104766, 0.0056053917, 0.015996294, 0.033104766, 0.0056053917, 0.015996294, 0.033104766,
        0.05780543, 0.090841711, 0.13286832, 0.05780543, 0.090841711, 0.13286832, 0.05780543, 0.090841711,
        0.13286832, 0.05780543, 0.090841711, 0.13286832, 0.05780543, 0.090841711, 0.13286832, 0.05780543,
        0.090841711, 0.13286832, 0.05780543, 0.090841711, 0.13286832, 0.05780543, 0.090841711, 0.13286832,
        0.18447499, 0.24620132, 0.31854677, 0.18447499, 0.24620132, 0.31854677, 0.18447499, 0.24620132,
        0.31854677, 0.18447499, 0.24620132, 0.31854677, 0.18447499, 0.24620132, 0.31854677, 0.18447499,
        0.24620132, 0.31854677, 0.40197778, 0.49693298, 0.60382736, 0.40197778, 0.49693298, 0.60382736,
        0.72305512, 0.85499263, 1.0, 0.72305512, 0.85499263, 1.0, 0.72305512, 0.85499263,
        1.0, 0.72305512, 0.85499263, 1.0, 0.72305512, 0.85499263, 1.0, 0.72305512,
        0.85499263, 1.0, 0.72305512, 0.85499263, 1.0, 0.72305512, 0.85499263, 1.0,
        0.72305512, 0.85499263, 1.0, 0.72305512, 0.85499263, 1.0,]
    camera_ortho = [
        0.04916192, 0.24756079, 4.3197533, 1.9894469, 0.24756079, 3.8346821, 1.9894469, 0.24756079,
        3.8346821, 1.9036976, 1.7052988, 3.4916849, 1.9036976, 1.7052988, 3.4916849, -0.036587373,
        1.7052988, 3.9767561, -0.036587373, 1.7052988, 3.9767561, 0.04916192, 0.24756079, 4.3197533,
        -11.712381, -11.513982, -42.726418, -9.7720959, -11.513982, -43.211489, -9.7720959, -11.513982,
        -43.211489, -9.8578452, -10.056244, -43.554486, -9.8578452, -10.056244, -43.554486, -11.79813,
        -10.056244, -43.069415, -11.79813, -10.056244, -43.069415, -11.712381, -11.513982, -42.726418,
        0.04916192, 0.24756079, 4.3197533, -11.712381, -11.513982, -42.726418, 1.9894469, 0.24756079,
        3.8346821, -9.7720959, -11.513982, -43.211489, -0.036587373, 1.7052988, 3.9767561, -11.79813,
        -10.056244, -43.069415, 1.9036976, 1.7052988, 3.4916849, -9.8578452, -10.056244, -43.554486,
        1.0, 1.0, 4.0, 0.04916192, 0.24756079, 4.3197533, 1.0, 1.0,
        4.0, 1.9894469, 0.24756079, 3.8346821, 1.0, 1.0, 4.0, -0.036587373,
        1.7052988, 3.9767561, 1.0, 1.0, 4.0, 1.9036976, 1.7052988, 3.4916849,
        1.6083674, 1.7781856, 3.5472957, 0.25016792, 1.7781856, 3.8868456, 0.25016792, 1.7781856,
        3.8868456, 0.89068048, 2.4341677, 3.5627219, 0.89068048, 2.4341677, 3.5627219, 1.6083674,
        1.7781856, 3.5472957, 0.97642977, 0.97642977, 3.9057191, -10.785113, -10.785113, -43.140452,
        1.0, 1.0, 4.0, 0.97642977, 0.97642977, 3.9057191, 0.0062872735, 0.97642977,
        4.1482547, 1.9465723, 0.97642977, 3.6631835, 1.0193044, 0.24756079, 4.0772177, 0.93355513,
        1.7052988, 3.7342205, -11.755256, -10.785113, -42.897916, -9.8149705, -10.785113, -43.382988,
        -10.742238, -11.513982, -42.968953, -10.827988, -10.056244, -43.311951,]
    dir = [
        -0.37796437, 4.334767, 1.9683344, -1.2100147, 4.334767, 1.4136342, -1.2100147, 4.334767,
        1.4136342, -1.6220356, 3.665233, 2.0316656, -1.6220356, 3.665233, 2.0316656, -0.78998533,
        3.665233, 2.5863658, -0.78998533, 3.665233, 2.5863658, -0.37796437, 4.334767, 1.9683344,
        -1.0, 4.0, 2.0, 1.0, 4.4408921e-16, -1.0,]
    dir_color = [
        0.2, 0.4, 0.6,]
    hemi = [
        1.7261387, 1.6846532, -0.86306936, 2.3354102, 1.0, -0.32917961, 2.3354102, 1.0,
        -0.32917961, 2.6123724, 1.3061862, -1.3061862, 2.6123724, 1.3061862, -1.3061862, 1.7261387,
        1.6846532, -0.86306936, 2.3354102, 1.0, -0.32917961, 2.2738613, 0.3153468, -1.1369306,
        2.2738613, 0.3153468, -1.1369306, 2.6123724, 1.3061862, -1.3061862, 2.6123724, 1.3061862,
        -1.3061862, 2.3354102, 1.0, -0.32917961, 2.2738613, 0.3153468, -1.1369306, 1.6645898,
        1.0, -1.6708204, 1.6645898, 1.0, -1.6708204, 2.6123724, 1.3061862, -1.3061862,
        2.6123724, 1.3061862, -1.3061862, 2.2738613, 0.3153468, -1.1369306, 1.6645898, 1.0,
        -1.6708204, 1.7261387, 1.6846532, -0.86306936, 1.7261387, 1.6846532, -0.86306936, 2.6123724,
        1.3061862, -1.3061862, 2.6123724, 1.3061862, -1.3061862, 1.6645898, 1.0, -1.6708204,
        1.7261387, 1.6846532, -0.86306936, 1.6645898, 1.0, -1.6708204, 1.6645898, 1.0,
        -1.6708204, 1.3876276, 0.69381378, -0.69381378, 1.3876276, 0.69381378, -0.69381378, 1.7261387,
        1.6846532, -0.86306936, 1.6645898, 1.0, -1.6708204, 2.2738613, 0.3153468, -1.1369306,
        2.2738613, 0.3153468, -1.1369306, 1.3876276, 0.69381378, -0.69381378, 1.3876276, 0.69381378,
        -0.69381378, 1.6645898, 1.0, -1.6708204, 2.2738613, 0.3153468, -1.1369306, 2.3354102,
        1.0, -0.32917961, 2.3354102, 1.0, -0.32917961, 1.3876276, 0.69381378, -0.69381378,
        1.3876276, 0.69381378, -0.69381378, 2.2738613, 0.3153468, -1.1369306, 2.3354102, 1.0,
        -0.32917961, 1.7261387, 1.6846532, -0.86306936, 1.7261387, 1.6846532, -0.86306936, 1.3876276,
        0.69381378, -0.69381378, 1.3876276, 0.69381378, -0.69381378, 2.3354102, 1.0, -0.32917961,]
    hemi_colors = [
        0.1, 0.89999998, 0.30000001, 0.1, 0.89999998, 0.30000001, 0.1, 0.89999998,
        0.30000001, 0.1, 0.89999998, 0.30000001, 0.1, 0.89999998, 0.30000001, 0.1,
        0.89999998, 0.30000001, 0.1, 0.89999998, 0.30000001, 0.1, 0.89999998, 0.30000001,
        0.1, 0.89999998, 0.30000001, 0.1, 0.89999998, 0.30000001, 0.1, 0.89999998,
        0.30000001, 0.1, 0.89999998, 0.30000001, 0.1, 0.89999998, 0.30000001, 0.1,
        0.89999998, 0.30000001, 0.1, 0.89999998, 0.30000001, 0.1, 0.89999998, 0.30000001,
        0.1, 0.89999998, 0.30000001, 0.1, 0.89999998, 0.30000001, 0.1, 0.89999998,
        0.30000001, 0.1, 0.89999998, 0.30000001, 0.1, 0.89999998, 0.30000001, 0.1,
        0.89999998, 0.30000001, 0.1, 0.89999998, 0.30000001, 0.1, 0.89999998, 0.30000001,
        0.69999999, 0.2, 0.5, 0.69999999, 0.2, 0.5, 0.69999999, 0.2,
        0.5, 0.69999999, 0.2, 0.5, 0.69999999, 0.2, 0.5, 0.69999999,
        0.2, 0.5, 0.69999999, 0.2, 0.5, 0.69999999, 0.2, 0.5,
        0.69999999, 0.2, 0.5, 0.69999999, 0.2, 0.5, 0.69999999, 0.2,
        0.5, 0.69999999, 0.2, 0.5, 0.69999999, 0.2, 0.5, 0.69999999,
        0.2, 0.5, 0.69999999, 0.2, 0.5, 0.69999999, 0.2, 0.5,
        0.69999999, 0.2, 0.5, 0.69999999, 0.2, 0.5, 0.69999999, 0.2,
        0.5, 0.69999999, 0.2, 0.5, 0.69999999, 0.2, 0.5, 0.69999999,
        0.2, 0.5, 0.69999999, 0.2, 0.5, 0.69999999, 0.2, 0.5,]
    point = [
        -2.0, 1.0, 3.0, -2.5, 0.5, 3.0, -2.5, 0.5,
        3.0, -2.0, 0.5, 3.5, -2.0, 0.5, 3.5, -2.0,
        1.0, 3.0, -2.0, 1.0, 3.0, -2.0, 0.5, 3.5,
        -2.0, 0.5, 3.5, -1.5, 0.5, 3.0, -1.5, 0.5,
        3.0, -2.0, 1.0, 3.0, -2.0, 1.0, 3.0, -1.5,
        0.5, 3.0, -1.5, 0.5, 3.0, -2.0, 0.5, 2.5,
        -2.0, 0.5, 2.5, -2.0, 1.0, 3.0, -2.0, 1.0,
        3.0, -2.0, 0.5, 2.5, -2.0, 0.5, 2.5, -2.5,
        0.5, 3.0, -2.5, 0.5, 3.0, -2.0, 1.0, 3.0,
        -2.0, 0.5, 3.5, -2.5, 0.5, 3.0, -2.5, 0.5,
        3.0, -2.0, 0.0, 3.0, -2.0, 0.0, 3.0, -2.0,
        0.5, 3.5, -1.5, 0.5, 3.0, -2.0, 0.5, 3.5,
        -2.0, 0.5, 3.5, -2.0, 0.0, 3.0, -2.0, 0.0,
        3.0, -1.5, 0.5, 3.0, -2.0, 0.5, 2.5, -1.5,
        0.5, 3.0, -1.5, 0.5, 3.0, -2.0, 0.0, 3.0,
        -2.0, 0.0, 3.0, -2.0, 0.5, 2.5, -2.5, 0.5,
        3.0, -2.0, 0.5, 2.5, -2.0, 0.5, 2.5, -2.0,
        0.0, 3.0, -2.0, 0.0, 3.0, -2.5, 0.5, 3.0,]
    point_color = [
        0.3, 0.6, 0.9,]
    spot = [
        1.0, 4.0, 2.0, -2.3919932, -2.7839864, -0.54399491, 1.0, 4.0,
        2.0, -3.8768072, -2.7839864, 1.4357571, 1.0, 4.0, 2.0, -0.90717922,
        -2.7839864, -2.5237469, 1.0, 4.0, 2.0, -4.0708196, -1.4724034, -1.8031147,
        1.0, 4.0, 2.0, -0.71316688, -4.0955695, 0.71512484, -3.8768072, -2.7839864,
        1.4357571, -4.1757997, -2.5281093, 1.1520746, -4.1757997, -2.5281093, 1.1520746, -4.4062415,
        -2.2820653, 0.80321312, -4.4062415, -2.2820653, 0.80321312, -4.5592769, -2.0553099, 0.40257921,
        -4.5592769, -2.0553099, 0.40257921, -4.6290247, -1.8565572, -0.034430973, -4.6290247, -1.8565572,
        -0.034430973, -4.6128047, -1.693445, -0.4910234, -4.6128047, -1.693445, -0.4910234, -4.5112402,
        -1.5722417, -0.94965157, -4.5112402, -1.5722417, -0.94965157, -4.3282342, -1.4976051, -1.3926905,
        -4.3282342, -1.4976051, -1.3926905, -4.0708196, -1.4724034, -1.8031147, -4.0708196, -1.4724034,
        -1.8031147, -3.7488885, -1.4976051, -2.1651515, -3.7488885, -1.4976051, -2.1651515, -3.3748128,
        -1.5722417, -2.4648881, -3.3748128, -1.5722417, -2.4648881, -2.9629678, -1.693445, -2.690806,
        -2.9629678, -1.693445, -2.690806, -2.5291807, -1.8565572, -2.8342231, -2.5291807, -1.8565572,
        -2.8342231, -2.0901215, -2.0553099, -2.889628, -2.0901215, -2.0553099, -2.889628, -1.662663,
        -2.2820653, -2.8548915, -1.662663, -2.2820653, -2.8548915, -1.2632323, -2.5281093, -2.7313486,
        -1.2632323, -2.5281093, -2.7313486, -0.90717922, -2.7839864, -2.5237469, -0.90717922, -2.7839864,
        -2.5237469, -0.60818677, -3.0398636, -2.2400644, -0.60818677, -3.0398636, -2.2400644, -0.37774498,
        -3.2859075, -1.8912029, -0.37774498, -3.2859075, -1.8912029, -0.22470956, -3.512663, -1.490569,
        -0.22470956, -3.512663, -1.490569, -0.15496172, -3.7114157, -1.0535589, -0.15496172, -3.7114157,
        -1.0535589, -0.17118169, -3.8745279, -0.59696642, -0.17118169, -3.8745279, -0.59696642, -0.27274626,
        -3.9957312, -0.13833826, -0.27274626, -3.9957312, -0.13833826, -0.45575226, -4.0703678, 0.30470071,
        -0.45575226, -4.0703678, 0.30470071, -0.71316688, -4.0955695, 0.71512484, -0.71316688, -4.0955695,
        0.71512484, -1.035098, -4.0703678, 1.0771616, -1.035098, -4.0703678, 1.0771616, -1.4091737,
        -3.9957312, 1.3768983, -1.4091737, -3.9957312, 1.3768983, -1.8210186, -3.8745279, 1.6028162,
        -1.8210186, -3.8745279, 1.6028162, -2.2548058, -3.7114157, 1.7462332, -2.2548058, -3.7114157,
        1.7462332, -2.693865, -3.512663, 1.8016381, -2.693865, -3.512663, 1.8016381, -3.1213234,
        -3.2859075, 1.7669016, -3.1213234, -3.2859075, 1.7669016, -3.5207541, -3.0398636, 1.6433587,
        -3.5207541, -3.0398636, 1.6433587, -3.8768072, -2.7839864, 1.4357571,]
    spot_color = [
        0.9, 0.5, 0.1,]
    skeleton = [
        0.52057446, 0.87758256, 0.0, 1.0, 0.0, 0.0, 0.50135305, 1.9556819,
        0.29552022, 0.52057446, 0.87758256, 0.0,]
    skeleton_colors = [
        0.25, 0.5, 0.75, 1.0, 0.5, 0.0, 0.25, 0.5,
        0.75, 1.0, 0.5, 0.0,]
    plane_line = [
        1.6221877, -1.4513673, -0.10972654, -1.955521, 0.78470066, -0.55694013, -1.0610939, -1.4513673,
        1.2319143, 0.72776052, 0.78470066, -1.8985809, -1.955521, 0.78470066, -0.55694013, -1.0610939,
        -1.4513673, 1.2319143, 1.6221877, -1.4513673, -0.10972654, 0.72776052, 0.78470066, -1.8985809,]
    plane_mesh = [
        0.72776052, 0.78470066, -1.8985809, -1.955521, 0.78470066, -0.55694013, -1.0610939, -1.4513673,
        1.2319143, 0.72776052, 0.78470066, -1.8985809, -1.0610939, -1.4513673, 1.2319143, 1.6221877,
        -1.4513673, -0.10972654,]
    axes_colors = [
        0.1, 0.2, 0.30000001, 0.1, 0.2, 0.30000001, 0.40000001, 0.5,
        0.60000002, 0.40000001, 0.5, 0.60000002, 0.69999999, 0.80000001, 0.89999998, 0.69999999,
        0.80000001, 0.89999998,]
    arrow_line = [
        1.0, 2.0, 3.0, 1.8333333, 3.6666667, 1.3333333,]
    arrow_cone = [
        2.0, 4.0, 1.0, 2.0, 4.0, 1.0, 2.0, 4.0,
        1.0, 2.0, 4.0, 1.0, 2.0, 4.0, 1.0, 2.0,
        4.0, 1.0, 1.85, 3.75, 1.425, 1.9494402, 3.6527907, 1.3775108,
        1.8884247, 3.5747575, 1.2689699, 1.7512748, 3.6237396, 1.249377, 1.727527, 3.7320454,
        1.3458089, 1.85, 3.75, 1.425, 1.8333333, 3.6666667, 1.3333333, 1.8333333,
        3.6666667, 1.3333333, 1.8333333, 3.6666667, 1.3333333, 1.8333333, 3.6666667, 1.3333333,
        1.8333333, 3.6666667, 1.3333333, 1.85, 3.75, 1.425, 1.9494402, 3.6527907,
        1.3775108, 1.8884247, 3.5747575, 1.2689699, 1.7512748, 3.6237396, 1.249377, 1.727527,
        3.7320454, 1.3458089, 1.85, 3.75, 1.425,]
    arrow_color = [
        0.2, 0.3, 0.4,]
    arrow_line2 = [
        1.0, 2.0, 3.0, 1.4, 2.8, 2.2,]
    arrow_cone2 = [
        1.5, 3.0, 2.0, 1.5, 3.0, 2.0, 1.5, 3.0,
        2.0, 1.5, 3.0, 2.0, 1.5, 3.0, 2.0, 1.5,
        3.0, 2.0, 1.404, 2.82, 2.222, 1.4278657, 2.7966698, 2.2106026,
        1.4132219, 2.7779418, 2.1845528, 1.3803059, 2.7896975, 2.1798505, 1.3746065, 2.8156909,
        2.2029941, 1.404, 2.82, 2.222, 1.4, 2.8, 2.2, 1.4,
        2.8, 2.2, 1.4, 2.8, 2.2, 1.4, 2.8, 2.2,
        1.4, 2.8, 2.2, 1.404, 2.82, 2.222, 1.4278657, 2.7966698,
        2.2106026, 1.4132219, 2.7779418, 2.1845528, 1.3803059, 2.7896975, 2.1798505, 1.3746065,
        2.8156909, 2.2029941, 1.404, 2.82, 2.222,]
    arrow_cone3 = [
        1.0, 0.5, 3.0, 1.0, 0.5, 3.0, 1.0, 0.5,
        3.0, 1.0, 0.5, 3.0, 1.0, 0.5, 3.0, 1.0,
        0.5, 3.0, 1.0, 0.8, 2.97, 1.0285317, 0.8, 2.9907295,
        1.0176336, 0.8, 3.0242705, 0.98236644, 0.8, 3.0242705, 0.9714683, 0.8,
        2.9907295, 1.0, 0.8, 2.97, 1.0, 0.8, 3.0, 1.0,
        0.8, 3.0, 1.0, 0.8, 3.0, 1.0, 0.8, 3.0,
        1.0, 0.8, 3.0, 1.0, 0.8, 2.97, 1.0285317, 0.8,
        2.9907295, 1.0176336, 0.8, 3.0242705, 0.98236644, 0.8, 3.0242705, 0.9714683,
        0.8, 2.9907295, 1.0, 0.8, 2.97,]
    normals = [
        -1.0, 2.0, 0.5, -1.0993347, 1.809172, 0.95135057, -0.25040373, 2.5341914,
        0.89082605, -0.40621471, 2.416137, 1.3510282, -2.2627525, 3.5086131, 0.8599208, -2.2241619,
        3.4237189, 1.3511475,]
    tangents = [
        -1.0, 2.0, 0.5, -0.62520188, 2.2670958, 0.69541299, -0.25040373, 2.5341914,
        0.89082605, -0.56609184, 2.9113448, 0.98080623, -2.2627525, 3.5086131, 0.8599208, -2.4267399,
        3.9555361, 1.0127859,]
    rect_line = [
        -0.505186, 3.141588, -2.1639145, 2.4052415, 3.141588, -1.4363076, 2.505186, 2.858412,
        -1.8360855, -0.4052415, 2.858412, -2.5636924, -0.505186, 3.141588, -2.1639145,]
    rect_mesh = [
        -0.505186, 3.141588, -2.1639145, 2.4052415, 3.141588, -1.4363076, 2.505186, 2.858412,
        -1.8360855, -0.505186, 3.141588, -2.1639145, 2.505186, 2.858412, -1.8360855, -0.4052415,
        2.858412, -2.5636924,]
    rect_color = [
        1.0, 0.5, 0.25,]

    # BoxHelper.js:63 update (Box3.setFromObject) and :116 setFromObject.
    mesh = Mesh(BoxGeometry(width=1.0, height=2.0, depth=3.0), MeshBasicMaterial())
    mesh.position = Vec3(1.0, 2.0, 3.0)
    box = BoxHelper(mesh)
    geometry = box.geometry
    mesh.position = Vec3(-1.0, 0.5, 2.0)
    mesh.rotation = Euler(0.3, 0.2, 0.1)
    mesh.scale = Vec3(2.0, 1.0, 1.0)
    @test Diff3D.helper_update!(box, mesh) === box
    @test box.geometry === geometry && length(geometry.positions) == 72
    @test _he_close(_he_bounds(_he_world(box)), box_update)
    other = Mesh(SphereGeometry(radius=0.5), MeshBasicMaterial())
    other.position = Vec3(3.0, -1.0, 0.0)
    Diff3D.helper_update!(box, other)
    @test _he_close(_he_bounds(_he_world(box)), box_set)
    other.position = Vec3(3.0, -1.0, 1.0)
    Diff3D.helper_update!(box, other)
    @test _he_close(_he_bounds(_he_world(box)), box_set .+ [0, 0, 1, 0, 0, 1])
    # BoxHelper.update keeps the material colour.
    @test box.material.color == Color3(1.0, 1.0, 0.0)

    # Box3Helper.js:54 updateMatrixWorld reads helper.box.
    b3 = Box3Helper(Box3(Vec3(-1.0, -1.0, -1.0), Vec3(1.0, 1.0, 1.0)))
    Diff3D.helper_update!(b3, Box3(Vec3(0.5, -2.0, 1.0), Vec3(2.0, 3.0, 1.5)))
    @test _he_close(_he_bounds(_he_world(b3)), box3)

    # CameraHelper.js:229 update after the camera moves and changes fov/far,
    # :167 setColors; both styles.
    cam = PerspectiveCamera(fov=deg2rad(50.0), aspect=1.5, near=0.5, far=10.0)
    cam.position = Vec3(1.0, 2.0, 5.0)
    ch = CameraHelper(cam; style=:threejs)
    chbox = CameraHelper(cam)
    cam.position = Vec3(-2.0, 1.0, 4.0)
    cam.target = Vec3(0.5, 0.0, 0.0)
    cam.fov = deg2rad(35.0)
    cam.far = 20.0
    Diff3D.helper_update!(ch, cam)
    Diff3D.helper_update!(chbox, cam)
    @test _he_close(_he_world(ch), camera; atol=1e-5)
    @test chbox.geometry.positions == CameraHelper(cam).geometry.positions
    hex(h) = Color3(srgb_to_linear(((h >> 16) & 0xff) / 255),
                    srgb_to_linear(((h >> 8) & 0xff) / 255), srgb_to_linear((h & 0xff) / 255))
    Diff3D.helper_set_colors!(ch, hex(0x112233), hex(0x445566), hex(0x778899), hex(0xaabbcc),
                       hex(0xddeeff))
    @test _he_close(get_attribute(ch.geometry, :color).data, camera_colors)
    # The colours survive the next update (CameraHelper.js update only writes
    # positions).
    Diff3D.helper_update!(ch, cam)
    @test _he_close(get_attribute(ch.geometry, :color).data, camera_colors)
    @test_throws ArgumentError Diff3D.helper_set_colors!(chbox, hex(0x112233), hex(0x445566),
                                                  hex(0x778899), hex(0xaabbcc), hex(0xddeeff))
    ortho = OrthographicCamera(left=-2.0, right=2.0, top=1.5, bottom=-1.5, near=0.1, far=50.0)
    ortho.position = Vec3(0.0, 3.0, 3.0)
    och = CameraHelper(ortho; style=:threejs)
    ortho.zoom = 2.0
    ortho.position = Vec3(1.0, 1.0, 4.0)
    Diff3D.helper_update!(och, ortho)
    @test _he_close(_he_world(och), camera_ortho; atol=1e-5)

    # DirectionalLightHelper.js:119 update: plane and target line follow the
    # light and its target; without a colour the lines take the light's.
    dl = DirectionalLight(color=Color3(1.0, 0.5, 0.0))
    dl.position = Vec3(2.0, 3.0, 1.0)
    dh = DirectionalLightHelper(dl, 0.5)
    dl.position = Vec3(-1.0, 4.0, 2.0)
    dl.target = Vec3(1.0, 0.0, -1.0)
    dl.color = Color3(0.2, 0.4, 0.6)
    Diff3D.helper_update!(dh, dl, 0.5)
    @test _he_close(_he_world(dh), dir)
    @test _he_close([dh.material.color.r, dh.material.color.g, dh.material.color.b], dir_color)

    # HemisphereLightHelper.js:96 update: colours and lookAt(-position).
    hl = HemisphereLight(color=Color3(1.0, 0.0, 0.0), ground_color=Color3(0.0, 0.0, 1.0))
    hl.position = Vec3(0.0, 1.0, 0.0)
    hh = HemisphereLightHelper(hl, 0.75)
    hl.position = Vec3(2.0, 1.0, -1.0)
    hl.color = Color3(0.1, 0.9, 0.3)
    hl.ground_color = Color3(0.7, 0.2, 0.5)
    Diff3D.helper_update!(hh, hl, 0.75)
    @test _he_close(_he_world(hh), hemi)
    @test _he_close(get_attribute(hh.geometry, :color).data, hemi_colors)

    # PointLightHelper.js:79 update (colour); the matrix is the light's.
    pl = PointLight(color=Color3(0.0, 1.0, 0.0))
    pl.position = Vec3(1.0, 1.0, 1.0)
    ph = PointLightHelper(pl, 0.5)
    pl.position = Vec3(-2.0, 0.5, 3.0)
    pl.color = Color3(0.3, 0.6, 0.9)
    Diff3D.helper_update!(ph, pl, 0.5)
    @test _he_close(_he_world(ph), point)
    @test _he_close([ph.material.color.r, ph.material.color.g, ph.material.color.b], point_color)

    # SpotLightHelper.js:109 update: cone scale from angle and distance,
    # lookAt(target), colour.
    sl = SpotLight(distance=5.0, angle=π / 6)
    sl.position = Vec3(0.0, 3.0, 0.0)
    sh = SpotLightHelper(sl)
    sl.position = Vec3(1.0, 4.0, 2.0)
    sl.target = Vec3(-1.0, 0.0, 0.5)
    sl.angle = 0.3
    sl.distance = 8.0
    sl.color = Color3(0.9, 0.5, 0.1)
    Diff3D.helper_update!(sh, sl)
    @test _he_close(_he_world(sh), spot; atol=1e-4)
    @test _he_close([sh.material.color.r, sh.material.color.g, sh.material.color.b], spot_color)

    # SkeletonHelper.js:99 updateMatrixWorld (bone world positions) and :141
    # setColors.
    b0, b1, b2 = Bone(), Bone(), Bone()
    add!(b0, b1); add!(b1, b2)
    b1.position = Vec3(0.0, 1.0, 0.0)
    b2.position = Vec3(0.0, 1.0, 0.0)
    skel = Skeleton([b0, b1, b2])
    skh = SkeletonHelper(skel)
    b0.position = Vec3(1.0, 0.0, 0.0)
    b0.rotation = Euler(0.0, 0.0, 0.5)
    b1.rotation = Euler(0.3, 0.0, 0.0)
    b2.position = Vec3(0.5, 1.0, 0.0)
    Diff3D.helper_update!(skh, skel)
    @test _he_close(_he_world(skh), skeleton)
    Diff3D.helper_set_colors!(skh, Color3(0.25, 0.5, 0.75), Color3(1.0, 0.5, 0.0))
    @test _he_close(get_attribute(skh.geometry, :color).data, skeleton_colors)

    # PlaneHelper.js:67 updateMatrixWorld reads helper.plane and helper.size.
    plane0 = Plane(Vec3(0.0, 0.0, 1.0), -1.0)
    plane1 = Plane(normalize(Vec3(1.0, 2.0, 2.0)), 0.5)
    plh = PlaneHelper(plane0, 2.0; style=:threejs)
    Diff3D.helper_update!(plh, plane1, 3.0)
    @test _he_close(_he_world(plh), plane_line)
    @test _he_close(_he_world(_he_part(plh, "PlaneHelperMesh")), plane_mesh)
    plbox = PlaneHelper(plane0, 2.0)
    Diff3D.helper_update!(plbox, plane1, 3.0)
    @test plbox.geometry.positions == PlaneHelper(plane1, 3.0).geometry.positions

    # AxesHelper.js:59 setColors writes both vertices of each axis.
    ax = AxesHelper(2.0)
    Diff3D.helper_set_colors!(ax, Color3(0.1, 0.2, 0.3), Color3(0.4, 0.5, 0.6), Color3(0.7, 0.8, 0.9))
    @test _he_close(get_attribute(ax.geometry, :color).data, axes_colors)
    # An AxesHelper shows no subject.
    @test_throws ArgumentError Diff3D.helper_update!(ax, Object3D())

    # ArrowHelper.js:91 setDirection, :122 setLength, :138 setColor.
    arrow = ArrowHelper(Vec3(0.0, 0.0, 1.0), Vec3(1.0, 2.0, 3.0), 2.0)
    line, cone = _he_part(arrow, "ArrowHelperLine"), _he_part(arrow, "ArrowHelperCone")
    @test Diff3D.helper_set_direction!(arrow, normalize(Vec3(1.0, 2.0, -2.0))) === arrow
    Diff3D.helper_set_length!(arrow, 3.0; head_length=0.5, head_width=0.25)
    Diff3D.helper_set_color!(arrow, Color3(0.2, 0.3, 0.4))
    @test _he_part(arrow, "ArrowHelperLine") === line
    @test _he_close(_he_world(line), arrow_line)
    @test _he_cone_close(_he_world(cone), arrow_cone)
    @test _he_close([cone.material.color.r, cone.material.color.g, cone.material.color.b],
                    arrow_color)
    @test line.material.color == cone.material.color
    Diff3D.helper_set_length!(arrow, 1.5)
    @test _he_close(_he_world(line), arrow_line2)
    @test _he_cone_close(_he_world(cone), arrow_cone2)
    Diff3D.helper_set_direction!(arrow, Vec3(0.0, -1.0, 0.0))
    @test _he_cone_close(_he_world(cone), arrow_cone3)

    # VertexNormalsHelper.js:94 and VertexTangentsHelper.js:78 update.
    g = BufferGeometry(Float64[0, 0, 0, 1, 0, 0, 0, 1, 0], Float64[0, 0, 1, 0, 0.6, 0.8, 0.6, 0, 0.8],
                       Float64[], [1, 2, 3], 3, 1)
    set_attribute!(g, :tangent, Float64[1, 0, 0, 1, 0, 1, 0, 1, 0.6, 0.8, 0, -1], 4)
    m = Mesh(g, MeshBasicMaterial())
    m.position = Vec3(1.0, 0.0, 0.0)
    hn = VertexNormalsHelper(m, 0.5)
    ht = VertexTangentsHelper(m, 0.5)
    m.position = Vec3(-1.0, 2.0, 0.5)
    m.rotation = Euler(0.4, -0.2, 0.7)
    m.scale = Vec3(1.0, 2.0, 0.5)
    Diff3D.helper_update!(hn, m, 0.5); Diff3D.helper_update!(ht, m, 0.5)
    @test _he_close(_he_world(hn), normals)
    @test _he_close(_he_world(ht), tangents)

    # RectAreaLightHelper.js:74 updateMatrixWorld: size, frame and the colour
    # light.color * intensity scaled to at most 1.
    rl = RectAreaLight(width=2.0, height=1.0)
    rl.position = Vec3(0.0, 2.0, 3.0)
    rh = RectAreaLightHelper(rl)
    rl.position = Vec3(1.0, 3.0, -2.0)
    rl.target = Vec3(0.5, 0.0, 0.0)
    rl.width = 3.0
    rl.height = 0.5
    rl.color = Color3(0.8, 0.4, 0.2)
    rl.intensity = 2.0
    Diff3D.helper_update!(rh, rl)
    @test _he_close(_he_world(rh), rect_line)
    @test _he_close(_he_world(_he_part(rh, "RectAreaLightHelperMesh")), rect_mesh)
    @test _he_close([rh.material.color.r, rh.material.color.g, rh.material.color.b], rect_color)
end

@testset "Helper updates keep the helper's objects and reject what they cannot show" begin
    light = PointLight()
    helper = PointLightHelper(light, 0.5; color=Color3(1.0, 0.0, 0.0))
    material_opacity = LineBasicMaterial(color=Color3(1.0, 0.0, 0.0), opacity=0.5)
    helper.material = material_opacity
    helper.position = Vec3(0.0, 0.0, 1.0)
    light.color = Color3(0.0, 0.0, 1.0)
    geometry, positions = helper.geometry, helper.geometry.positions
    # An explicit colour given again is kept (PointLightHelper.js:85
    # `this.color`), and so are the material, the geometry, its buffer and
    # the helper's own transform.
    Diff3D.helper_update!(helper, light, 0.5; color=Color3(1.0, 0.0, 0.0))
    @test helper.material === material_opacity
    @test helper.geometry === geometry && helper.geometry.positions === positions
    @test helper.position == Vec3(0.0, 0.0, 1.0)
    # Without `color` the light's colour is taken (PointLightHelper.js:91)
    # and only the colour of the material changes.
    Diff3D.helper_update!(helper, light, 0.5)
    @test helper.material.color == Color3(0.0, 0.0, 1.0)
    @test helper.material.opacity == 0.5
    @test_throws ArgumentError Diff3D.helper_update!(helper, DirectionalLight())
    @test_throws ArgumentError Diff3D.helper_update!(helper, light, 0.5, 2.0)
    @test_throws ArgumentError Diff3D.helper_update!(helper, light; segments=3)
    @test_throws ArgumentError Diff3D.helper_update!(helper, light; color=:red)
    @test_throws ArgumentError Diff3D.helper_update!(helper, light, Inf)
    @test_throws ArgumentError Diff3D.helper_update!(
        LineSegments(BufferGeometry(), LineBasicMaterial()), PointLight())
    renamed = PointLightHelper(light)
    renamed.name = "lamp"
    @test_throws ArgumentError Diff3D.helper_update!(renamed, light)
    for shows_nothing in (GridHelper(), PolarGridHelper(), AxesHelper(), ArrowHelper())
        @test_throws ArgumentError Diff3D.helper_update!(shows_nothing, light)
    end
    @test_throws ArgumentError Diff3D.helper_set_colors!(GridHelper(), Color3(1.0, 0.0, 0.0))
    @test_throws ArgumentError Diff3D.helper_set_colors!(AxesHelper(), Color3(1.0, 0.0, 0.0))
    @test_throws ArgumentError Diff3D.helper_set_colors!(
        SkeletonHelper(Skeleton([Bone(), Bone()]); color=Color3(1.0, 0.0, 0.0)),
        Color3(1.0, 0.0, 0.0), Color3(0.0, 1.0, 0.0))
    @test_throws ArgumentError Diff3D.helper_set_direction!(AxesHelper(), Vec3(1.0, 0.0, 0.0))
    @test_throws ArgumentError Diff3D.helper_set_direction!(ArrowHelper(), Vec3(0.0, 0.0, 0.0))
    @test_throws ArgumentError Diff3D.helper_set_length!(ArrowHelper(), NaN)
    @test_throws ArgumentError Diff3D.helper_set_color!(Group(), Color3(1.0, 0.0, 0.0))
    # A rejected update leaves the helper as it was.
    plane0 = Plane(Vec3(0.0, 0.0, 1.0), -1.0)
    plane = PlaneHelper(plane0, 2.0)
    before = copy(plane.geometry.positions)
    @test_throws ArgumentError Diff3D.helper_update!(plane, Plane(Vec3(0.0, 0.0, 0.0), 0.0))
    @test_throws ArgumentError Diff3D.helper_update!(plane, plane0, Inf)
    @test plane.geometry.positions == before
    Diff3D.helper_update!(plane, plane0, 2.0)
    @test plane.geometry.positions == before
    box_mesh = Mesh(BoxGeometry(), MeshBasicMaterial())
    box = BoxHelper(box_mesh)
    before = copy(box.geometry.positions)
    @test_throws ArgumentError Diff3D.helper_update!(box, Group())
    @test box.geometry.positions == before
    # A SkeletonHelper's vertex colours belong to its bone links.
    bones = [Bone(), Bone(), Bone()]
    add!(bones[1], bones[2]); add!(bones[2], bones[3])
    skh = SkeletonHelper(Skeleton(bones[1:2]))
    @test_throws ArgumentError Diff3D.helper_update!(skh, Skeleton(bones))
    @test skh.geometry.n_vertices == 2
    # LightProbeHelper: helper_update! is light_probe_helper_update!.
    probe = LightProbe()
    lp = LightProbeHelper(probe, 2.0)
    expected = copy(get_attribute(lp.geometry, :color).data)
    probe.intensity = 3.0
    Diff3D.helper_update!(lp, probe, 2.0)
    @test get_attribute(lp.geometry, :color).data ≈ 3 .* expected
    @test lp.scale == Vec3(2.0, 2.0, 2.0)
end

# Builds a light with a helper in a scene and returns weak references only.
function _he_helper_scene()
    scene = Scene()
    light = SpotLight()
    helper = SpotLightHelper(light)
    add!(scene, light)
    add!(scene, helper)
    child = PointLight()
    child_helper = PointLightHelper(child)
    add!(child, child_helper)
    return WeakRef(scene), WeakRef(light), WeakRef(helper), WeakRef(child), WeakRef(child_helper)
end

function _he_orphan_helper()
    light = PointLight()
    return PointLightHelper(light), WeakRef(light)
end

@testset "Helpers keep no reference to their subjects" begin
    refs = _he_helper_scene()
    GC.gc(); GC.gc()
    @test all(r -> r.value === nothing, refs)
    helper, light_ref = _he_orphan_helper()
    GC.gc(); GC.gc()
    @test light_ref.value === nothing
    # The update is given the subject.
    light = PointLight()
    light.position = Vec3(2.0, 0.0, 0.0)
    Diff3D.helper_update!(helper, light)
    @test _he_bounds(helper.geometry.positions) ≈ [1.0, -1.0, -1.0, 3.0, 1.0, 1.0]
end

@testset "Helpers can be built and updated from several threads" begin
    lights = [PointLight() for _ in 1:64]
    helpers = Vector{Any}(undef, 64)
    Threads.@threads for i in 1:64
        helpers[i] = PointLightHelper(lights[i], 0.25)
        lights[i].position = Vec3(Float64(i), 0.0, 0.0)
        Diff3D.helper_update!(helpers[i], lights[i], 0.25)
        GC.safepoint()
    end
    @test all(i -> _he_bounds(helpers[i].geometry.positions)[1] ≈ i - 0.25, 1:64)
end

@testset "Change tracking starts with the first listener" begin
    # three.js r186 under Node (the DOM of the event scenarios): the controls
    # move the camera with no listener, a listener is added, an update that
    # moves nothing dispatches nothing and the next move dispatches change;
    # the logs are "| change" for all three.
    log = String[]
    listen!(c) = Diff3D.add_event_listener!(c, :change, e -> push!(log, "change"))
    oc = OrbitControls(_he_camera(:persp); element_width=400, element_height=300,
                       auto_rotate=true)
    orbit_update!(oc, 1 / 60); orbit_update!(oc, 1 / 60)
    listen!(oc)
    oc.auto_rotate = false
    orbit_update!(oc); orbit_update!(oc)
    push!(log, "|")
    oc.auto_rotate = true
    orbit_update!(oc, 1 / 60)
    @test join(log, " ") == "| change"
    empty!(log)
    tb = TrackballControls(_he_camera(:persp); element_width=400, element_height=300)
    tb.camera.position += Vec3(0.5, 0.0, 0.0)
    trackball_update!(tb); trackball_update!(tb)
    listen!(tb)
    trackball_update!(tb)
    push!(log, "|")
    tb.camera.position += Vec3(0.5, 0.0, 0.0)
    trackball_update!(tb)
    @test join(log, " ") == "| change"
    empty!(log)
    fc = FlyControls(_he_camera(:persp); movement_speed=2.0)
    fly_update!(fc, 0.1)
    fly_key_down!(fc, "KeyW"); fly_update!(fc, 0.1)
    listen!(fc)
    fly_key_up!(fc, "KeyW"); fly_update!(fc, 0.1)
    push!(log, "|")
    fly_key_down!(fc, "KeyW"); fly_update!(fc, 0.1)
    @test join(log, " ") == "| change"
end

@testset "PointerLock dispatches lock and unlock only when the lock changes" begin
    # A browser fires pointerlockchange only when the lock state changes, so
    # three.js's lock()/unlock() repeated dispatch nothing the second time.
    pc = PointerLockControls(_he_camera(:persp))
    log = String[]
    for t in (:lock, :unlock)
        Diff3D.add_event_listener!(pc, t, e -> push!(log, String(e.type)))
    end
    pointerlock_unlock!(pc)
    pointerlock_lock!(pc); pointerlock_lock!(pc)
    @test pc.is_locked
    pointerlock_unlock!(pc); pointerlock_unlock!(pc)
    @test !pc.is_locked
    @test log == ["lock", "unlock"]
end

@testset "ArcballControls calls that roll back dispatch no events" begin
    cam = _he_camera(:persp)
    ac = Diff3D.ArcballControls(cam; element_width=400, element_height=300)
    log = Any[]
    for t in (:change, :start, :end)
        Diff3D.add_event_listener!(ac, t, e -> push!(log, (e.type, ac.camera.position)))
    end
    before = cam.position
    # A wheel step that overflows the zoom raises after the wheel handler's
    # start: the call is undone and so are its events.
    @test_throws ArgumentError Diff3D.arcball_wheel!(ac, 1e308; x=200, y=150)
    @test isempty(log) && cam.position == before && ac.event_queue === nothing
    @test_throws ArgumentError Diff3D.arcball_set_tb_radius!(ac, NaN)
    @test isempty(log)
    # A call that completes dispatches its events in order, after the camera
    # has taken the pose the call leaves.
    Diff3D.arcball_wheel!(ac, -125.0; x=200, y=150)
    @test first.(log) == [:start, :change, :end]
    @test all(e -> e[2] == cam.position, log) && cam.position != before
    # A listener that throws ends the dispatch with its exception; the call
    # itself has completed.
    empty!(log)
    Diff3D.add_event_listener!(ac, :start, e -> error("listener"))
    moved = cam.position
    @test_throws ErrorException Diff3D.arcball_wheel!(ac, -125.0; x=200, y=150)
    @test first.(log) == [:start] && cam.position != moved && ac.event_queue === nothing
end

@testset "CCDIKHelper follows its solver" begin
    bones = [Bone(; name="b$i") for i in 0:3]
    for i in 2:4
        bones[i].position = Vec3(0.1 * i, 1.0, -0.05 * i)
        add!(bones[i - 1], bones[i])
    end
    target = Bone(; name="target")
    target.position = Vec3(1.2, 1.5, 0.4)
    add!(bones[1], target)
    push!(bones, target)
    geometry = BufferGeometry([0.0, 0.0, 0.0], Float64[], Float64[], Int[], 1, 0)
    mesh = SkinnedMesh(geometry, MeshBasicMaterial(), Skeleton(bones), [(1, 1, 1, 1)],
                       [(1.0, 0.0, 0.0, 0.0)])
    mesh.position = Vec3(0.3, -0.2, 0.5)
    mesh.rotation = Euler(0.2, -0.4, 0.1)
    add!(mesh, bones[1])
    iks = [(; target=5, effector=4, links=[(; index=3), (; index=2), (; index=1)], iteration=6)]
    solver = Diff3D.CCDIKSolver(mesh, iks)
    helper = Diff3D.CCDIKHelper(solver; sphere_size=0.1)
    parts = copy(helper.children)
    line_positions = helper.children[end].geometry.positions
    before = [[c.position.x, c.position.y, c.position.z] for c in parts[1:4]]
    Diff3D.ccd_ik_update!(solver)
    mesh.position = Vec3(-0.4, 0.6, 0.0)
    @test Diff3D.helper_update!(helper, solver) === helper
    # CCDIKHelper.updateMatrixWorld (CCDIKSolver.js:420-479) computes what the
    # constructor does for the current pose, the helper matrix included.
    fresh = Diff3D.CCDIKHelper(solver; sphere_size=0.1)
    @test helper.children == parts && helper.children[end].geometry.positions === line_positions
    xyz(o) = [o.position.x, o.position.y, o.position.z]
    @test all(i -> xyz(helper.children[i]) ≈ xyz(fresh.children[i]), 1:4)
    @test any(i -> !(xyz(helper.children[i]) ≈ before[i]), 1:4)
    @test helper.children[end].geometry.positions == fresh.children[end].geometry.positions
    @test collect(compute_world_matrix(helper).e) ≈ collect(compute_world_matrix(fresh).e)
    other = Diff3D.CCDIKSolver(mesh, [(; target=5, effector=4, links=[(; index=3)])])
    @test_throws ArgumentError Diff3D.helper_update!(helper, other)
    @test_throws ArgumentError Diff3D.helper_update!(Group(; name="CCDIKHelper"), solver)
end

@testset "Updating a helper allocates no more than building it" begin
    mesh = Mesh(BoxGeometry(width=1.0, height=2.0, depth=0.5), MeshBasicMaterial())
    cam = PerspectiveCamera(fov=0.8, aspect=1.3, near=0.2, far=30.0)
    dl, pl, sl = DirectionalLight(), PointLight(), SpotLight()
    hl = HemisphereLight(color=Color3(0.6, 0.7, 1.0), ground_color=Color3(0.4, 0.3, 0.1))
    rl = RectAreaLight(width=2.0, height=1.0)
    plane = Plane(Vec3(0.3, 0.9, 0.2), -1.5)
    box = Box3(Vec3(-1.0, -0.5, 0.0), Vec3(2.0, 1.0, 3.0))
    bones = [Bone(), Bone(), Bone()]
    add!(bones[1], bones[2]); add!(bones[2], bones[3])
    skel = Skeleton(bones)
    cases = (
        (() -> BoxHelper(mesh), h -> Diff3D.helper_update!(h, mesh)),
        (() -> CameraHelper(cam), h -> Diff3D.helper_update!(h, cam)),
        (() -> CameraHelper(cam; style=:threejs), h -> Diff3D.helper_update!(h, cam)),
        (() -> DirectionalLightHelper(dl, 0.5), h -> Diff3D.helper_update!(h, dl, 0.5)),
        (() -> PointLightHelper(pl, 0.5), h -> Diff3D.helper_update!(h, pl, 0.5)),
        (() -> SpotLightHelper(sl), h -> Diff3D.helper_update!(h, sl)),
        (() -> HemisphereLightHelper(hl, 1.0), h -> Diff3D.helper_update!(h, hl, 1.0)),
        (() -> RectAreaLightHelper(rl), h -> Diff3D.helper_update!(h, rl)),
        (() -> PlaneHelper(plane, 2.0), h -> Diff3D.helper_update!(h, plane, 2.0)),
        (() -> PlaneHelper(plane, 2.0; style=:threejs), h -> Diff3D.helper_update!(h, plane, 2.0)),
        (() -> Box3Helper(box), h -> Diff3D.helper_update!(h, box)),
        (() -> SkeletonHelper(skel), h -> Diff3D.helper_update!(h, skel)),
        (() -> VertexNormalsHelper(mesh, 0.3), h -> Diff3D.helper_update!(h, mesh, 0.3)),
    )
    for (build, update) in cases
        helper = build()
        built = _he_allocations(build)
        updated = _he_allocations(() -> update(helper))
        @test (helper.name, updated <= built) == (helper.name, true)
    end
end
