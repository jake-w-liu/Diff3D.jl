using Test, Diff3D
function lifetime_render!(mode, cache, scene; shadows=false, frustum=false)
    camera=PerspectiveCamera(); camera.position=Vec3(0.0,0.0,2.0)
    if mode===:soft
        soft_render_scene(scene,camera,2,2;workspace=cache)
    else
        target=RenderTarget(2,2)
        if mode===:hard
            render!(target,scene,camera;cache,shadows,shadow_resolution=2,frustum_cull=frustum)
        elseif mode===:pooled
            render_pooled!(target,scene,camera,cache)
        elseif mode===:tiled
            render_tiled!(target,scene,camera;tiles=1,cache=[cache])
        else
            error("unknown renderer")
        end
    end
    return nothing
end
@noinline function lifetime_seed!(mode,cache,kind;shadows=false,frustum=false)
    scene=Scene(); geometry=PlaneGeometry(); texture=Texture(fill(0.8,1,1,3))
    material=MeshBasicMaterial(map=texture,transparent=kind===:transparent,opacity=kind===:transparent ? 0.5 : 1.0)
    if kind===:morph
        set_attribute!(geometry,:morphPosition0,repeat([0.1,0.0,0.0],geometry.n_vertices),3)
        object=Mesh(geometry,material;morph_target_influences=[1.0])
    elseif kind===:skin
        bone=Bone()
        object=SkinnedMesh(geometry,material,Skeleton([bone],[Mat4()]),
            fill((1,1,1,1),geometry.n_vertices),fill((1.0,0.0,0.0,0.0),geometry.n_vertices))
    elseif kind===:instance
        object=InstancedMesh(geometry,material,1)
    else
        object=Mesh(geometry,material)
    end
    add!(scene,object)
    shadows && add!(scene,DirectionalLight(cast_shadow=true))
    lifetime_render!(mode,cache,scene;shadows,frustum)
    return (scene=WeakRef(scene),object=WeakRef(object),geometry=WeakRef(geometry),texture=WeakRef(texture))
end

function lifetime_collected(refs)
    GC.gc(true)
    GC.gc(true)
    return map(reference -> reference.value === nothing, refs)
end

@testset "Rendering drops obsolete scene ownership" begin
    for mode in (:soft, :hard, :pooled, :tiled), kind in (:morph, :skin, :instance)
        cache = mode === :soft ? SoftRenderSceneWorkspace() : RenderCache()
        refs = lifetime_seed!(mode, cache, kind)
        lifetime_render!(mode, cache, Scene())
        collected = GC.@preserve cache lifetime_collected(refs)
        @test all(collected)
    end
end

@testset "Changing render paths releases inactive caches" begin
    for next_mode in (:hard, :pooled, :tiled), kind in (:mesh, :transparent),
        feature in (:shadows, :frustum)
        cache = RenderCache()
        refs = lifetime_seed!(:hard, cache, kind;
                              shadows=feature === :shadows, frustum=feature === :frustum)
        lifetime_render!(next_mode, cache, Scene())
        collected = GC.@preserve cache lifetime_collected(refs)
        @test all(collected)
    end
end

@noinline function seed_smooth_bands!(cache)
    scene = Scene()
    geometry = PlaneGeometry()
    add!(scene, Mesh(geometry, MeshBasicMaterial()))
    render!(RenderTarget(16, 40), scene, PerspectiveCamera(); cache, shading=:smooth)
    return (scene=WeakRef(scene), geometry=WeakRef(geometry))
end

@testset "Switching renderers releases smooth workers' draw arguments" begin
    for mode in (:pooled, :tiled)
        cache = RenderCache()
        refs = seed_smooth_bands!(cache)
        if Threads.nthreads() > 1
            @test any(b -> !isempty(b.calls.slots), cache.smooth_bands)
        end
        lifetime_render!(mode, cache, Scene())
        @test all(b -> isempty(b.calls.slots), cache.smooth_bands)
        collected = GC.@preserve cache lifetime_collected(refs)
        @test all(collected)
    end
end

@testset "Skipped instance batches release the prior slot owner" begin
    for mode in (:soft, :hard, :pooled, :tiled)
        cache = mode === :soft ? SoftRenderSceneWorkspace() : RenderCache()
        refs = lifetime_seed!(mode, cache, :instance)
        replacement = Scene()
        next_instance = InstancedMesh(PlaneGeometry(),
            MeshBasicMaterial(transparent=true, opacity=0.5), 1;
            draw_mode=mode === :hard ? :points : :triangles)
        mode === :soft && set_draw_range!(next_instance.geometry, 1, 0)
        add!(replacement, next_instance)
        lifetime_render!(mode, cache, replacement)
        collected = GC.@preserve cache lifetime_collected(refs)
        @test all(collected)
    end
end

@testset "Skipped batches release replaced materials" begin
    for mode in (:soft, :hard, :pooled, :tiled)
        cache = mode === :soft ? SoftRenderSceneWorkspace() : RenderCache()
        refs = lifetime_seed!(mode, cache, :instance)
        scene = refs.scene.value
        object = refs.object.value
        object.material = MeshBasicMaterial(transparent=true, opacity=0.5)
        if mode === :soft
            set_draw_range!(object.geometry, 1, 0)
        elseif mode === :hard
            object.draw_mode = :points
        end
        lifetime_render!(mode, cache, scene)
        collected = GC.@preserve cache scene object lifetime_collected((texture=refs.texture,))
        @test collected.texture
    end
end

@testset "Tiled workers release former scene owners" begin
    if Threads.nthreads() > 1
        caches = [RenderCache(), RenderCache()]
        refs = lifetime_seed!(:hard, caches[2], :morph)
        render_tiled!(RenderTarget(2, 2), Scene(), PerspectiveCamera(); tiles=2, cache=caches)
        collected = GC.@preserve caches lifetime_collected(refs)
        @test all(collected)
    end
end

@noinline function seed_tiled_workers!(caches)
    scene = Scene()
    geometry = PlaneGeometry()
    for _ in 1:2
        add!(scene, Mesh(geometry, MeshBasicMaterial(depth_func=:always)))
    end
    render_tiled!(RenderTarget(12, 12), scene, PerspectiveCamera(); tiles=2, cache=caches)
    # Inspect the slots here so the test expression itself cannot keep
    # their argument vector alive through the collection check.
    return (WeakRef(scene), WeakRef(geometry)), !isempty(only(caches[1].tiled_worker_calls).slots)
end

@testset "A smaller tiled frame releases the previous workers' draws" begin
    if Threads.nthreads() > 1
        caches = [RenderCache(), RenderCache()]
        refs, has_draws = seed_tiled_workers!(caches)
        @test has_draws
        @test isempty(caches[2].material_calls.slots)
        idle_generation = caches[2].material_calls.generation
        render_tiled!(RenderTarget(12, 12), Scene(), PerspectiveCamera(); tiles=1, cache=caches)
        @test caches[2].material_calls.generation == idle_generation
        @test isempty(only(caches[1].tiled_worker_calls).slots)
        collected = GC.@preserve caches lifetime_collected(refs)
        @test all(collected)
    end
end

@testset "Passes without a mesh traversal release previous scene references" begin
    target = RenderTarget(2, 2)
    camera = PerspectiveCamera()
    for (mode, kind) in ((:array, :morph), (:lines, :instance), (:points, :skin),
                         (:sprites, :transparent))
        cache = RenderCache()
        refs = lifetime_seed!(:hard, cache, kind; shadows=true, frustum=true)
        if mode === :array
            offscreen = ArrayCamera([camera], [(3, 0, 1, 1)])
            render!(target, Scene(), offscreen; cache)
        else
            draw = mode === :lines ? render_lines! :
                   mode === :points ? render_points! : render_sprites!
            draw(target, Scene(), camera; cache)
        end
        collected = GC.@preserve cache lifetime_collected(refs)
        @test all(collected)
    end
end

function instance_state_prepare_allocations(states, objects)
    Diff3D._prepare_instanced_material_states!(states, objects)
    return @allocated Diff3D._prepare_instanced_material_states!(states, objects)
end

@testset "Instance cache preparation preserves warm storage" begin
    geometry = PlaneGeometry()
    material = MeshBasicMaterial()
    for count in (1, 100)
        objects = [InstancedMesh(geometry, material, 1) for _ in 1:count]
        states = Diff3D._InstancedMaterialState[]
        for (slot, object) in pairs(objects)
            Diff3D._instanced_materials!(states, slot, object, material, object.instance_colors)
        end
        materials = [state.materials for state in states]
        Diff3D._prepare_instanced_material_states!(states, objects)
        @test all(index -> states[index].materials === materials[index], eachindex(states))
        if Base.JLOptions().opt_level > 0
            instance_state_prepare_allocations(states, objects)
            @test instance_state_prepare_allocations(states, objects) <= 256
        end
        # Preparation must release owners without imposing a material type
        # assertion on an otherwise skipped batch.
        objects[1].material = nothing
        @test Diff3D._prepare_instanced_material_states!(states, objects) === states
        @test states[1].base_material === nothing
        @test isempty(states[1].materials)
    end
end

function scene_reset_allocations(cache)
    Diff3D._reset_render_cache_scene_refs!(cache)
    return @allocated Diff3D._reset_render_cache_scene_refs!(cache)
end

@testset "Clearing an empty scene cache reuses its storage" begin
    cache = RenderCache()
    @test Diff3D._reset_render_cache_scene_refs!(cache) === cache
    if Base.JLOptions().opt_level > 0
        scene_reset_allocations(cache)
        @test scene_reset_allocations(cache) == 0
    end
end

function repeated_fragment_frame_bytes(target, scene, camera, cache)
    render!(target, scene, camera; cache)
    return @allocated render!(target, scene, camera; cache)
end

@testset "Repeated fragment state reuses storage and tracks changes" begin
    scene = Scene()
    camera = PerspectiveCamera()
    camera.position = Vec3(0.0, 0.0, 2.0)
    target = RenderTarget(16, 16)
    cache = RenderCache()
    geometry = PlaneGeometry()
    for _ in 1:32
        add!(scene, Mesh(geometry, MeshBasicMaterial(depth_func=:always)))
    end
    repeated_fragment_frame_bytes(target, scene, camera, cache)
    if Base.JLOptions().opt_level > 0
        @test repeated_fragment_frame_bytes(target, scene, camera, cache) <= 256
    end
    @test all(isone, target.color[8, 8, :])
    scene.fog = Fog(color=Color3(0.0, 1.0, 0.0), near=0.1, far=1.0)
    render!(target, scene, camera; cache)
    @test target.color[8, 8, :] == [0.0, 1.0, 0.0]
    for mesh in scene.children
        mesh.material = MeshBasicMaterial(color_write=false)
    end
    render!(target, scene, camera; cache)
    @test all(iszero, target.color)
    primitives = Scene()
    add!(primitives, Sprite(SpriteMaterial(depth_func=:always)))
    render_sprites!(target, primitives, camera; cache)
    @test any(!iszero, target.color)
    @test !isempty(cache.material_calls.slots)
    render_sprites!(target, Scene(), camera; cache)
    @test isempty(cache.material_calls.slots)
end

function concurrent_cube_cache_reads(f::F) where {F}
    start = Base.Event()
    ready = Threads.Atomic{Int}(0)
    tasks = [Threads.@spawn begin
        Threads.atomic_add!(ready, 1)
        wait(start)
        f()
    end for _ in 1:4]
    while ready[] < length(tasks)
        yield()
    end
    notify(start)
    return fetch.(tasks)
end

@testset "Simultaneous cubemap consumers share each atlas" begin
    cube = CubeTexture(ntuple(i -> Texture(fill(i / 6, 16, 16, 3)), 6))
    maps = concurrent_cube_cache_reads(() -> Diff3D._cube_uv_map(cube))
    @test all(map -> map === maps[1], maps)

    data = fill(Float32(0.5), 512, 384, 3)
    map = Diff3D._CubeUVMap(data, 7, 128)
    textures = concurrent_cube_cache_reads(() -> Diff3D._cube_uv_texture(map))
    @test all(texture -> texture === textures[1], textures)
    @test all(==(0.5), textures[1].data)
end
