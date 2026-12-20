using Test
using Diff3D

# `render!`'s banded per-pixel pass (more than one thread) must reproduce the
# serial image exactly. CI runs this file with 4 threads.

function _banded_test_scene(tex)
    scene = Scene(background=Color3(0.1, 0.1, 0.1))
    sphere = Mesh(SphereGeometry(radius=0.8, width_segments=24, height_segments=16),
                  MeshStandardMaterial(map=tex, roughness=0.4))
    sphere.cast_shadow = true
    add!(scene, sphere)
    ground = Mesh(PlaneGeometry(width=4.0, height=4.0),
                  MeshLambertMaterial(color=Color3(0.5, 0.5, 0.5)))
    ground.position = Vec3(0.0, -0.9, 0.0)
    ground.rotation = Euler(-π / 2, 0.0, 0.0)
    ground.receive_shadow = true
    add!(scene, ground)
    light = DirectionalLight(intensity=1.0, position=Vec3(1.0, 2.0, 5.0))
    light.cast_shadow = true
    add!(scene, light)
    add!(scene, AmbientLight(intensity=0.3))
    camera = PerspectiveCamera(fov=π / 4, aspect=1.0, near=0.1, far=100.0)
    camera.position = Vec3(0.0, 0.5, 3.0)
    return scene, camera
end

@testset "Banded per-pixel render! matches the serial image" begin
    tex = Texture(reshape(Float64[mod(i * 7, 256) / 255 for i in 1:(16 * 16 * 3)], 16, 16, 3))
    scene, camera = _banded_test_scene(tex)
    cache = RenderCache()
    # 40 rows make three bands and 97 rows seven, each set ending in a partial band.
    for size in (40, 97)
        tex.rotation = 0.1 * size    # a stale UV matrix, refreshed before the bands start
        serial = RenderTarget(size, size)
        banded = RenderTarget(size, size)
        render!(serial, scene, camera; shading=:smooth, shadows=true, threaded=false)
        for frame_cache in (nothing, cache)
            render!(banded, scene, camera; shading=:smooth, shadows=true, cache=frame_cache)
            @test banded.color == serial.color
            @test banded.depth == serial.depth
        end
        if Threads.nthreads() > 1
            # Each worker gets a band even when another worker finishes
            # first. Its dispatch slots should survive for the next frame.
            @test all(b -> !isempty(b.calls.slots), cache.smooth_bands)
            first_slots = [first(b.calls.slots) for b in cache.smooth_bands]
            render!(banded, scene, camera; shading=:smooth, shadows=true, cache=cache)
            @test all(i -> first(cache.smooth_bands[i].calls.slots) === first_slots[i],
                      eachindex(first_slots))
            @test banded.color == serial.color && banded.depth == serial.depth
        end
        box = (3, 5, size - 9, size - 12)
        render!(serial, scene, camera; shading=:smooth, scissor=box, scissor_test=true,
                threaded=false)
        render!(banded, scene, camera; shading=:smooth, scissor=box, scissor_test=true,
                cache=cache)
        @test banded.color == serial.color
    end
    @test length(cache.smooth_bands) == (Threads.nthreads() > 1 ? min(Threads.nthreads(), 7) : 0)
end

@testset "A failing band rethrows the draw's own exception" begin
    tex = Texture(reshape(fill(0.5, 8 * 8 * 3), 8, 8, 3))
    scene, camera = _banded_test_scene(tex)
    tex.wrap_s = :unsupported
    cache = RenderCache()
    @test_throws ArgumentError render!(RenderTarget(64, 64), scene, camera;
                                       shading=:smooth, cache=cache)
    @test all(isnothing, cache.smooth_band_failures)
    tex.wrap_s = :repeat
    banded = render!(RenderTarget(64, 64), scene, camera; shading=:smooth, cache=cache)
    serial = render!(RenderTarget(64, 64), scene, camera; shading=:smooth, threaded=false)
    @test banded.color == serial.color && banded.depth == serial.depth
end

@testset "Band and scissor culling survive a cancelling translation" begin
    # In view space the triangle spans y = -2 to +2 exactly. Applying the
    # projection before cancelling the translation can move it by many rows.
    y = 1e16
    positions = [-0.7, y-2, 0.0, 0.7, y-2, 0.0, 0.0, y+2, 0.0]
    geometry = BufferGeometry(positions, Float64[], Float64[], [1, 2, 3], 3, 1)
    mesh = Mesh(geometry, MeshBasicMaterial(side=:double))
    mesh.position = Vec3(0.0, -y, 0.0)
    scene = Scene()
    add!(scene, mesh)
    for scale in (2.1, 7.5)
        camera = OrthographicCamera(left=-1.0, right=1.0, bottom=-scale, top=scale,
                                    near=0.1, far=10.0)
        camera.position = Vec3(0.0, 0.0, 2.0)
        serial = render!(RenderTarget(64, 128), scene, camera;
                         shading=:smooth, threaded=false, frustum_cull=false)
        @test any(isfinite, serial.depth)
        banded = render!(RenderTarget(64, 128), scene, camera;
                         shading=:smooth, threaded=true, frustum_cull=false)
        @test banded.depth == serial.depth
        @test banded.color == serial.color
        # Exercise the same cull on a single Julia thread.
        cropped = RenderTarget(64, 128)
        for top in 0:16:112
            render!(cropped, scene, camera; shading=:smooth, threaded=false,
                    frustum_cull=false, scissor=(0, top, 64, 16), scissor_test=true)
        end
        @test cropped.depth == serial.depth
        @test cropped.color == serial.color
    end
end
