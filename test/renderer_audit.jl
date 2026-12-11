using Test
using Diff3D

function renderer_audit_ortho()
    camera = OrthographicCamera(left=-1.0, right=1.0, bottom=-1.0, top=1.0,
                                near=0.1, far=10.0)
    camera.position = Vec3(0.0, 0.0, 2.0)
    return camera
end

function renderer_audit_center(object; draw=render!, background=Color3(0.0, 0.0, 1.0))
    scene = Scene(background=background)
    add!(scene, object)
    target = RenderTarget(32, 32)
    clear!(target, background)
    draw(target, scene, renderer_audit_ortho())
    return target.color[16, 16, :]
end

function renderer_audit_points(positions...)
    geometry = BufferGeometry()
    geometry.positions = Float64[p for v in positions for p in v]
    geometry.n_vertices = length(positions)
    return geometry
end

@testset "Sprites and lines keep independent stamps in a shared frame" begin
    scene = Scene()
    camera = renderer_audit_ortho()
    geometry = renderer_audit_points((-0.75, 0.0, 0.0), (0.75, 0.0, 0.0))
    red = Color3(1.0, 0.0, 0.0)
    base = Color3(0.25, 0.0, 0.0)
    opaque = Sprite(SpriteMaterial(color=base, transparent=false))
    opaque.position = Vec3(0.0, 0.0, -0.5)
    add!(scene, opaque)
    opaque_lines = InstancedMesh(geometry, LineBasicMaterial(color=base, linewidth=3.0),
                                 1; draw_mode=:lines)
    opaque_lines.position = Vec3(0.0, 0.0, -0.25)
    add!(scene, opaque_lines)
    faded_sprite = SpriteMaterial(color=red, opacity=0.5, depth_write=false)
    faded_line = LineBasicMaterial(color=red, linewidth=3.0, opacity=0.5, depth_write=false)
    add!(scene, Sprite(faded_sprite))
    add!(scene, LineObject(geometry, faded_line))
    last_sprite = Sprite(faded_sprite)
    last_sprite.render_order = 1.0
    add!(scene, last_sprite)
    add!(scene, LineSegments(geometry, faded_line))
    add!(scene, InstancedMesh(geometry, faded_line, 2; draw_mode=:lines))

    # Each transparent layer halves the remaining distance to full red.
    expected = [1.0 - (1.0 - base.r) / 2^6, 0.0, 0.0]
    for cache in (nothing, RenderCache())
        target = RenderTarget(32, 32)
        render!(target, scene, camera; cache)
        @test target.color[16, 16, :] ≈ expected
        color, depth = copy(target.color), copy(target.depth)
        stamp = cache === nothing ? nothing : cache.primitive_stamp
        render_sprites!(target, scene, camera; cache)
        render!(target, scene, camera; cache)
        @test target.color == color && target.depth == depth
        if cache !== nothing
            @test cache.primitive_stamp === stamp
        end

        center = last_sprite.center
        last_sprite.center = Vec2(NaN, center.y)
        @test_throws ArgumentError render!(target, scene, camera; cache)
        @test base.r < target.color[16, 16, 1] < expected[1]
        last_sprite.center = center
        render!(target, scene, camera; cache)
        @test target.color == color && target.depth == depth

        resized = RenderTarget(40, 28)
        fill!(resized.color, 0.375)
        render!(resized, scene, camera; cache, scissor_test=true, scissor=(12, 10, 12, 8))
        @test resized.color[14, 20, :] ≈ expected
        @test resized.color[1, 1, :] == fill(0.375, 3)
        if cache !== nothing
            @test size(cache.primitive_stamp) == (28, 40)
            @test cache.primitive_stamp !== stamp
        end
    end

    stamp = fill(7, 2, 3)
    @test Diff3D._next_primitive_stamp!(stamp, 7) == 8
    @test all(==(7), stamp)
    @test Diff3D._next_primitive_stamp!(stamp, typemax(Int)) == 1
    @test all(iszero, stamp)
end

@testset "Primitives blend only when their material is transparent" begin
    red = Color3(1.0, 0.0, 0.0)
    rgba = zeros(1, 1, 4); rgba[:, :, 1] .= 1.0; rgba[:, :, 4] .= 0.5
    half_alpha = Texture(rgba; filter=:nearest, colorspace=:linear)
    mask = ones(1, 1, 3); mask[:, :, 2] .= 0.5
    half_mask = Texture(mask; filter=:nearest, colorspace=:linear)
    point_geo = renderer_audit_points((0.0, 0.0, 0.0))
    builders = (
        transparent -> PointsObject(point_geo, PointsMaterial(
            color=red, size=5.0, opacity=0.5, transparent=transparent)),
        transparent -> PointsObject(point_geo, PointsMaterial(
            size=5.0, map=half_alpha, transparent=transparent)),
        transparent -> PointsObject(point_geo, PointsMaterial(
            color=red, size=5.0, alpha_map=half_mask, transparent=transparent)),
        transparent -> InstancedMesh(point_geo, PointsMaterial(
            color=red, size=5.0, opacity=0.5, transparent=transparent), 1;
            draw_mode=:points),
        transparent -> Sprite(SpriteMaterial(
            color=red, opacity=0.5, transparent=transparent)),
        transparent -> Sprite(SpriteMaterial(map=half_alpha, transparent=transparent)),
        transparent -> Sprite(SpriteMaterial(
            color=red, alpha_map=half_mask, transparent=transparent)),
        transparent -> Mesh(PlaneGeometry(width=1.5, height=1.5), MeshBasicMaterial(
            color=red, wireframe=true, opacity=0.5, transparent=transparent)),
        transparent -> InstancedMesh(PlaneGeometry(width=1.5, height=1.5),
            MeshBasicMaterial(color=red, wireframe=true, opacity=0.5,
                              transparent=transparent), 1),
    )
    # WebGLRenderLists.push sends only `material.transparent === true` items to
    # the blended list; WebGLState.setMaterial selects NoBlending otherwise.
    function red_pixels(object, draw)
        scene = Scene(background=Color3(0.0, 0.0, 1.0)); add!(scene, object)
        target = RenderTarget(32, 32); clear!(target, Color3(0.0, 0.0, 1.0))
        draw(target, scene, renderer_audit_ortho())
        return [(target.color[i, j, 1], target.color[i, j, 3])
                for i in 1:32, j in 1:32 if target.color[i, j, 1] > 0.0]
    end
    for build in builders
        object = build(false)
        direct = object isa Sprite ? render_sprites! :
                 object isa PointsObject || (object isa InstancedMesh &&
                     !material_wireframe(object.material)) ? render_points! : nothing
        for draw in (direct === nothing ? (render!,) : (render!, direct))
            reds = red_pixels(object, draw)
            @test !isempty(reds)
            @test all(==((1.0, 0.0)), reds)
        end
        reds = red_pixels(build(true), render!)
        @test all(c -> c[2] > 0.0, reds)
        @test any(c -> c[1] ≈ 0.5 && c[2] ≈ 0.5, reds)
    end
    # alphaTest still discards opaque primitives using opacity × texture alpha.
    tested = PointsObject(point_geo, PointsMaterial(
        size=5.0, map=half_alpha, alpha_test=0.75))
    @test renderer_audit_center(tested) == [0.0, 0.0, 1.0]
    # SpriteMaterial.js:107 makes sprites transparent by default, so the
    # opaque alphaTest cases opt out explicitly.
    tested_sprite = Sprite(SpriteMaterial(color=red, opacity=0.4, alpha_test=0.5,
                                          transparent=false))
    @test renderer_audit_center(tested_sprite) == [0.0, 0.0, 1.0]
    kept_sprite = Sprite(SpriteMaterial(color=red, opacity=0.6, alpha_test=0.5,
                                        transparent=false))
    @test renderer_audit_center(kept_sprite) == [1.0, 0.0, 0.0]
    @test !Diff3D._render_primitive_blends(Sprite(SpriteMaterial(map=half_alpha,
                                                                 transparent=false)))
    @test Diff3D._render_primitive_blends(Sprite(SpriteMaterial(map=half_alpha)))
    # Line materials expose no `transparent` flag; opacity keeps selecting blending.
    line = LineObject(renderer_audit_points((-0.75, 0.0, 0.0), (0.75, 0.0, 0.0)),
                      LineBasicMaterial(color=red, linewidth=3.0, opacity=0.5))
    @test renderer_audit_center(line) ≈ [0.5, 0.0, 0.5]
end

@testset "Opaque mesh alphaTest uses material opacity" begin
    red = Color3(1.0, 0.0, 0.0)
    blue = [0.0, 0.0, 1.0]
    rgba = ones(1, 1, 4); rgba[:, :, 2:3] .= 0.0; rgba[:, :, 4] .= 0.5
    half_alpha = Texture(rgba; filter=:nearest, colorspace=:linear)
    function center_with(material; mode=:flat, instanced=false)
        geometry = PlaneGeometry(width=1.5, height=1.5)
        object = instanced ? InstancedMesh(geometry, material, 1) : Mesh(geometry, material)
        scene = Scene(background=Color3(0.0, 0.0, 1.0)); add!(scene, object)
        target = RenderTarget(32, 32)
        camera = renderer_audit_ortho()
        if mode === :pooled
            render_pooled!(target, scene, camera, RenderCache())
        elseif mode === :tiled
            render_tiled!(target, scene, camera; tiles=2)
        else
            render!(target, scene, camera; shading=mode)
        end
        return target.color[16, 16, :]
    end
    # three.js: diffuseColor.a = opacity · map.a · alphaMap; discard if below alphaTest.
    for mode in (:flat, :smooth, :pooled, :tiled), instanced in (false, true)
        @test center_with(MeshBasicMaterial(color=red, opacity=0.3, alpha_test=0.5);
                          mode, instanced) == blue
        @test center_with(MeshBasicMaterial(color=red, opacity=0.6, alpha_test=0.5);
                          mode, instanced) == [1.0, 0.0, 0.0]
        @test center_with(MeshBasicMaterial(map=half_alpha, opacity=0.9);
                          mode, instanced) == [1.0, 0.0, 0.0]
        @test center_with(MeshBasicMaterial(map=half_alpha, opacity=0.9, alpha_test=0.5);
                          mode, instanced) == blue
        @test center_with(MeshBasicMaterial(map=half_alpha, alpha_test=0.4);
                          mode, instanced) == [1.0, 0.0, 0.0]
    end
end

function renderer_audit_pooled_allocations(target, scene, camera, cache; kwargs...)
    render_pooled!(target, scene, camera, cache; kwargs...)
    return @allocated render_pooled!(target, scene, camera, cache; kwargs...)
end

@testset "Pooled and tiled renders honor per-mesh smooth shading" begin
    scene = Scene(background=Color3(0.0, 0.0, 0.0))
    smooth = Mesh(SphereGeometry(radius=0.6, width_segments=12, height_segments=8),
                  MeshLambertMaterial(color=Color3(1.0, 1.0, 1.0)))
    smooth.flat_shading = false
    smooth.position = Vec3(-0.6, 0.0, 0.0)
    flat = Mesh(SphereGeometry(radius=0.6, width_segments=12, height_segments=8),
                MeshLambertMaterial(color=Color3(0.8, 0.6, 0.2)))
    flat.position = Vec3(0.6, 0.0, 0.0)
    add!(scene, smooth); add!(scene, flat)
    add!(scene, DirectionalLight(intensity=1.0, position=Vec3(1.0, 1.0, 1.0)))
    camera = PerspectiveCamera(fov=pi / 3, aspect=1.0, near=0.1, far=10.0)
    camera.position = Vec3(0.0, 0.0, 3.0)
    for logarithmic_depth in (false, true)
        expected = RenderTarget(48, 48)
        render!(expected, scene, camera; logarithmic_depth)
        pooled = RenderTarget(48, 48)
        cache = RenderCache()
        render_pooled!(pooled, scene, camera, cache; logarithmic_depth)
        @test pooled.color == expected.color
        @test pooled.depth == expected.depth
        for tiles in (1, 5)
            tiled = RenderTarget(48, 48)
            render_tiled!(tiled, scene, camera; tiles, logarithmic_depth)
            @test tiled.color == expected.color
        end
        @test renderer_audit_pooled_allocations(pooled, scene, camera, cache;
                                                logarithmic_depth) <= 512
    end
end
