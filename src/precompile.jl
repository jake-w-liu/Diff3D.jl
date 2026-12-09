# Precompile workload: renders small scenes with the common materials so the
# package image caches their render paths and a session's first `render!` does
# not compile them. Each draw compiles only its own material and map combination
# (`_dispatch_refs`), so the workload lists the combinations worth caching.
# Disable it with the PrecompileTools preference `precompile_workload = false`.
@setup_workload begin
    colour = reshape(Float64[mod(i, 7) / 7 for i in 1:(4 * 4 * 3)], 4, 4, 3)
    @compile_workload begin
        texture = Texture(copy(colour))
        materials = (MeshBasicMaterial(), MeshBasicMaterial(map=texture),
                     MeshLambertMaterial(), MeshLambertMaterial(map=texture),
                     MeshPhongMaterial(), MeshPhongMaterial(map=texture),
                     MeshStandardMaterial(), MeshStandardMaterial(map=texture),
                     MeshPhysicalMaterial())
        camera = PerspectiveCamera(fov=π / 4, aspect=1.0, near=0.1, far=100.0)
        camera.position = Vec3(0.0, 0.0, 3.0)
        target = RenderTarget(8, 8)
        cache = RenderCache()
        for material in materials
            scene = Scene(background=Color3(0.0, 0.0, 0.0))
            add!(scene, Mesh(SphereGeometry(radius=0.8, width_segments=6,
                                            height_segments=4), material))
            add!(scene, AmbientLight(intensity=0.3))
            add!(scene, DirectionalLight(intensity=1.0, position=Vec3(1.0, 2.0, 5.0)))
            add!(scene, PointLight(intensity=1.0, position=Vec3(-1.0, 1.0, 2.0)))
            for shading in (:flat, :smooth)
                render!(target, scene, camera; shading=shading)
                render!(target, scene, camera; shading=shading, cache=cache)
            end
        end
    end
end
