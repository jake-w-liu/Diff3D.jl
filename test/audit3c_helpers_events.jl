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
