using Test, Diff3D

# Deep-debug fixes of the CPU render pipeline (Diff3D 2.1): render_tiled!
# per-frame work, render_pooled!/render_tiled! parity with render!, cached
# allocation bounds, world-matrix reuse, line and point shadow casters and
# per-object layer masks.

const _PIPELINE_ALLOC_CHECKS = Base.JLOptions().opt_level > 0

const _SHADER_CALLS = Threads.Atomic{Int}(0)

function _counting_shader(normal, view_dir, position, uniforms)
    Threads.atomic_add!(_SHADER_CALLS, 1)
    return Color3(0.5 + 0.5normal.x, 0.5 + 0.5normal.y, 0.5 + 0.5normal.z)
end

function _pipeline_camera(; z=5.0)
    camera = PerspectiveCamera(fov=0.9, aspect=1.0, near=0.1, far=50.0)
    camera.position = Vec3(0.0, 0.0, z)
    return camera
end

function _tiled_shader_scene()
    scene = Scene()
    add!(scene, AmbientLight(intensity=0.3))
    for index in 1:3
        mesh = Mesh(SphereGeometry(radius=0.6, width_segments=12, height_segments=8),
                    ShaderMaterial(program=_counting_shader))
        mesh.position = Vec3(-1.2 + 1.2(index - 1), 0.3(index - 2), -0.4index)
        add!(scene, mesh)
    end
    instances = InstancedMesh(BoxGeometry(width=0.3, height=0.3, depth=0.3),
                              ShaderMaterial(program=_counting_shader), 4)
    for index in 1:4
        set_instance_matrix!(instances, index, mat4_translation(-1.5 + index, -1.2, 0.0))
    end
    add!(scene, instances)
    return scene
end

function _shader_calls(render)
    _SHADER_CALLS[] = 0
    render()
    return _SHADER_CALLS[]
end

function _tiled_frame_allocations(target, scene, camera, tiles, caches)
    render_tiled!(target, scene, camera; tiles=tiles, cache=caches)
    return @allocated render_tiled!(target, scene, camera; tiles=tiles, cache=caches)
end

@testset "render_tiled! shades every flat face once per frame (RP-1)" begin
    # A flat ShaderMaterial face runs its CPU program once per drawn face
    # (rasterizer.jl `_shade_flat_shader_face`), so the call count measures the
    # per-frame shading work. Row bands split pixels only: the work and the image
    # must not depend on `tiles`.
    scene = _tiled_shader_scene()
    camera = _pipeline_camera()
    reference = RenderTarget(40, 36)
    one_band = _shader_calls(() -> render_tiled!(reference, scene, camera; tiles=1))
    @test one_band > 0
    @test maximum(reference.color) > 0.5
    for tiles in (2, 3, 7, 36, 50)
        target = RenderTarget(40, 36)
        caches = [RenderCache() for _ in 1:Threads.nthreads()]
        calls = _shader_calls(() -> render_tiled!(target, scene, camera; tiles=tiles,
                                                  cache=caches))
        @test calls == one_band
        @test target.color == reference.color
        @test isequal(target.depth, reference.depth)
    end
    # Fogged flat meshes take the recorded path too, and its records are reused,
    # so a frame allocates the same whatever the mesh count. (A ShaderMaterial
    # program call allocates its result per face in the shader itself, so the
    # budget uses built-in materials.)
    budgets = Int[]
    for count in (4, 32)
        scene = Scene()
        add!(scene, DirectionalLight())
        add!(scene, AmbientLight(intensity=0.2))
        scene.fog = Fog(color=Color3(0.5, 0.5, 0.5), near=2.0, far=8.0)
        for index in 1:count
            mesh = Mesh(BoxGeometry(width=0.2, height=0.2, depth=0.2),
                        isodd(index) ? MeshLambertMaterial() : MeshBasicMaterial())
            mesh.position = Vec3(-1.5 + 3index / count, 0.1sin(index), -0.05index)
            add!(scene, mesh)
        end
        target = RenderTarget(32, 32)
        caches = [RenderCache() for _ in 1:Threads.nthreads()]
        expected = RenderTarget(32, 32)
        render_tiled!(expected, scene, camera; tiles=1, cache=[RenderCache()])
        render_tiled!(target, scene, camera; tiles=4, cache=caches)
        @test target.color == expected.color
        if _PIPELINE_ALLOC_CHECKS
            _tiled_frame_allocations(target, scene, camera, 4, caches)
            push!(budgets, _tiled_frame_allocations(target, scene, camera, 4, caches))
        end
    end
    if _PIPELINE_ALLOC_CHECKS
        # Threaded runs spawn one task set for the pre-pass and one for the
        # bands; neither grows with the mesh count.
        @test budgets[2] <= budgets[1] + 256
        @test budgets[2] <= 32768
    end
end
