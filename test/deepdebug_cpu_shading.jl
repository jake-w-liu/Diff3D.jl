using Test, Diff3D

# A plane facing the camera at view depth 3 fills the centre of the image, so
# every centre fragment has view depth exactly 3.
function depth_plane_scene(material; flat_shading=true)
    scene = Scene()
    add!(scene, Mesh(PlaneGeometry(width=4.0, height=4.0), material;
                     flat_shading=flat_shading))
    return scene
end

function depth_plane_camera(kind::Symbol)
    camera = kind === :perspective ?
        PerspectiveCamera(fov=0.8, aspect=1.0, near=0.1, far=100.0) :
        OrthographicCamera(left=-1.0, right=1.0, bottom=-1.0, top=1.0,
                           near=0.1, far=100.0)
    camera.position = Vec3(0.0, 0.0, 3.0)
    look_at!(camera, Vec3(0.0, 0.0, 0.0))
    return camera
end

# Centre pixel of every CPU entry point that draws a MeshDepthMaterial mesh.
function depth_centre_pixels(material, camera)
    out = Dict{String,Vector{Float64}}()
    for flat in (true, false)
        tag = flat ? "flat" : "smooth"
        rt = RenderTarget(16, 16)
        render!(rt, depth_plane_scene(material; flat_shading=flat), camera;
                shading=flat ? :flat : :smooth)
        out["render! $tag"] = rt.color[8, 8, :]
        rt = RenderTarget(16, 16)
        render_pooled!(rt, depth_plane_scene(material; flat_shading=flat), camera,
                       RenderCache())
        out["render_pooled! $tag"] = rt.color[8, 8, :]
        rt = RenderTarget(16, 16)
        render_tiled!(rt, depth_plane_scene(material; flat_shading=flat), camera;
                      tiles=1, cache=[RenderCache()])
        out["render_tiled! $tag"] = rt.color[8, 8, :]
    end
    return out
end

@testset "MeshDepthMaterial encodes window depth like three.js" begin
    # three.js r186 ShaderLib/depth.glsl.js: BasicDepthPacking writes
    # 1 - fragCoordZ with fragCoordZ = 0.5 * z_clip / w_clip + 0.5. For a
    # perspective camera that is packing.glsl.js viewZToPerspectiveDepth:
    # far * (d - near) / ((far - near) * d) = 100 * 2.9 / (99.9 * 3)
    # = 0.96763430096763..., so the pixel is 1 - that = 0.0323656990323657.
    # (The pre-fix linear mapping gave 1 - 2.9 / 99.9 = 0.970970970970971.)
    perspective_basic = 0.0323656990323657
    # Orthographic: viewZToOrthographicDepth, linear: (3 - 0.1) / 99.9.
    orthographic_basic = 1 - 2.9 / 99.9
    material = MeshDepthMaterial(near=0.1, far=100.0)
    for (camera_kind, expected) in ((:perspective, perspective_basic),
                                    (:orthographic, orthographic_basic))
        for (path, px) in depth_centre_pixels(material, depth_plane_camera(camera_kind))
            @testset "$camera_kind $path" begin
                @test px ≈ fill(expected, 3) atol = 1e-9
            end
        end
    end

    # RGBADepthPacking packs fragCoordZ itself (depth.glsl.js 3201,
    # packing.glsl.js packDepthToRGBA). Its r, g, b channels hold the base-256
    # digits of fragCoordZ scaled by 256/255, so r*255/256 + g*255/256^2 +
    # b*255/256^3 recovers fragCoordZ to within 1/65536.
    rgba = MeshDepthMaterial(near=0.1, far=100.0, depth_packing=:rgba)
    for (path, px) in depth_centre_pixels(rgba, depth_plane_camera(:perspective))
        @testset "rgba perspective $path" begin
            decoded = px[1] * 255 / 256 + px[2] * 255 / 256^2 + px[3] * 255 / 256^3
            @test decoded ≈ 1 - perspective_basic atol = 2e-5
        end
    end
end

@testset "shade_mesh_faces depth follows the camera projection" begin
    geo = PlaneGeometry(width=4.0, height=4.0)
    material = MeshDepthMaterial(near=0.1, far=100.0)
    camera = depth_plane_camera(:perspective)
    colors = shade_mesh_faces(geo, Mat4(), material, AbstractLight[],
                              camera.position; camera_view=view_matrix(camera))
    @test all(c -> isapprox(c.r, 0.0323656990323657; atol=1e-12), colors)
    ortho = depth_plane_camera(:orthographic)
    colors = shade_mesh_faces(geo, Mat4(), material, AbstractLight[],
                              ortho.position; camera_view=view_matrix(ortho),
                              ortho_dir=Vec3(0.0, 0.0, 1.0))
    @test all(c -> isapprox(c.r, 1 - 2.9 / 99.9; atol=1e-12), colors)
end

# Toon response of a +z facing surface to one directional light whose direction
# makes `dotnl` with the normal.
function toon_face(material, dotnl)
    light_dir = Vec3(sqrt(1 - dotnl^2), 0.0, dotnl)
    light = DirectionalLight(position=light_dir, intensity=2.0)
    return shade_face(Vec3(0.0, 0.0, 1.0), Vec3(0.0, 0.0, 1.0), Vec3(0.0, 0.0, 0.0),
                      material, AbstractLight[light])
end

@testset "Default MeshToonMaterial uses the three.js two-tone gradient" begin
    # three.js r186 gradientmap_pars_fragment.glsl.js getGradientIrradiance
    # without a gradientMap: coord = dotNL * 0.5 + 0.5 and irradiance
    # mix(0.7, 1.0, smoothstep(0.7 - fw, 0.7 + fw, coord)); RE_Direct_Toon
    # adds irradiance * lightColor * BRDF_Lambert(diffuse) = irr * 2 * c / pi.
    # Headless three.js r186 renders the dotNL = 0.577 case of colour
    # (0.8, 0.6, 0.4) with irradiance 1.0 (sRGB (189, 166, 138); the former
    # three ceil bands gave 2/3 and (157, 138, 114)).
    color = Color3(0.8, 0.6, 0.4)
    toon = MeshToonMaterial(color=color)
    @test toon.gradient_steps == 0
    for (dotnl, irradiance) in ((0.577, 1.0),   # coord 0.7885 > 0.7
                                (0.2, 0.7),     # coord 0.6 < 0.7
                                (-0.5, 0.7))    # back-lit: coord 0.25, still 0.7
        c = toon_face(toon, dotnl)
        @test [c.r, c.g, c.b] ≈ [color.r, color.g, color.b] .* (irradiance * 2 / π) atol = 1e-12
    end
    # An explicit gradient_steps keeps Diff3D's quantized bands
    # ceil(max(N.L, 0) * steps) / steps: ceil(0.577 * 3) / 3 = 2/3, and 0 below
    # the horizon.
    banded = MeshToonMaterial(color=color, gradient_steps=3)
    @test banded.gradient_steps == 3
    @test toon_face(banded, 0.577).r ≈ 0.8 * (2 / 3) * 2 / π atol = 1e-12
    @test toon_face(banded, -0.5).r == 0.0
    @test_throws ArgumentError MeshToonMaterial(gradient_steps=0)
    # Clone and positional reconstruction keep the default marker.
    @test Diff3D.clone(toon).gradient_steps == 0
    # Same in a full render of a lit plane (flat and smooth CPU paths).
    for shading in (:flat, :smooth)
        scene = Scene(background=Color3(0.0, 0.0, 0.0))
        add!(scene, DirectionalLight(position=Vec3(sqrt(1 - 0.2^2), 0.0, 0.2),
                                     intensity=2.0))
        add!(scene, Mesh(PlaneGeometry(width=4.0, height=4.0), toon;
                         flat_shading=shading === :flat))
        rt = RenderTarget(16, 16)
        render!(rt, scene, depth_plane_camera(:perspective); shading=shading)
        @test rt.color[8, 8, :] ≈ [0.8, 0.6, 0.4] .* (0.7 * 2 / π) atol = 1e-9
    end
end

# Interior pixel of a red plane in front of a black background, for render!
# and for soft_render_scene at a sharpness where soft interior pixels match
# the hard image (test/audit3b_reverse_ad.jl relies on the same agreement).
function soft_vs_hard(object)
    camera = PerspectiveCamera(fov=0.8, aspect=1.0, near=0.1, far=50.0)
    camera.position = Vec3(0.0, 0.0, 4.0)
    look_at!(camera, Vec3(0.0, 0.0, 0.0))
    scene = Scene(background=Color3(0.0, 0.0, 0.0))
    add!(scene, object)
    rt = RenderTarget(24, 24)
    render!(rt, scene, camera)
    soft = soft_render_scene(scene, camera, 24, 24; sigma=1e-4, gamma=1e-4)
    return rt.color[12, 16, :], soft[12, 16, :]
end

function red_plane(material; flip=false, mirror=false)
    mesh = Mesh(PlaneGeometry(width=2.0, height=2.0), material)
    flip && (mesh.rotation = Euler(0.0, Float64(pi), 0.0))
    mirror && (mesh.scale = Vec3(-1.0, 1.0, 1.0))
    return mesh
end

@testset "soft_render_scene extracts only what render! draws as opaque faces" begin
    red = Color3(1.0, 0.0, 0.0)
    black = [0.0, 0.0, 0.0]
    # Culled by material side (render! draws the background there).
    for (label, object) in (
            ("front side seen from behind", red_plane(MeshBasicMaterial(color=red); flip=true)),
            ("back side seen from the front", red_plane(MeshBasicMaterial(color=red, side=:back))),
            ("alpha_test above opacity", red_plane(MeshBasicMaterial(color=red, opacity=0.3, alpha_test=0.5))),
            # alphatest_fragment.glsl.js discards before blending, so a transparent
            # material below its alpha_test draws nothing either.
            ("transparent below alpha_test",
             red_plane(MeshBasicMaterial(color=red, transparent=true, opacity=0.3, alpha_test=0.5))),
            ("instanced back side seen from the front",
             InstancedMesh(PlaneGeometry(width=2.0, height=2.0),
                           MeshBasicMaterial(color=red, side=:back), 1)))
        @testset "$label" begin
            hard, soft = soft_vs_hard(object)
            @test hard == black
            @test soft ≈ black atol = 1e-6
        end
    end
    # Drawn: back side seen from behind, double side, a mirrored object matrix
    # (WebGLRenderer frontFaceCW keeps it front-facing), and a transparent
    # material that blends at opacity 1.
    for (label, object) in (
            ("back side seen from behind", red_plane(MeshBasicMaterial(color=red, side=:back); flip=true)),
            ("double side seen from behind", red_plane(MeshBasicMaterial(color=red, side=:double); flip=true)),
            ("mirrored object matrix", red_plane(MeshBasicMaterial(color=red); mirror=true)),
            ("transparent at opacity 1", red_plane(MeshBasicMaterial(color=red, transparent=true))))
        @testset "$label" begin
            hard, soft = soft_vs_hard(object)
            @test hard ≈ [1.0, 0.0, 0.0] atol = 1e-12
            @test soft ≈ [1.0, 0.0, 0.0] atol = 1e-3
        end
    end
    # render! draws these some other way than opaque filled faces; the soft
    # image model cannot, so extraction refuses them.
    alpha = Texture(fill(0.5, 2, 2, 3); filter=:nearest, colorspace=:linear)
    for (label, material) in (
            ("transparent opacity 0.25", MeshBasicMaterial(color=red, transparent=true, opacity=0.25)),
            ("transparent alpha map", MeshBasicMaterial(color=red, transparent=true, alpha_map=alpha)),
            ("wireframe", MeshBasicMaterial(color=red, wireframe=true)),
            ("alpha_test with alpha map", MeshBasicMaterial(color=red, alpha_test=0.5, alpha_map=alpha)))
        @testset "$label" begin
            @test_throws ArgumentError soft_vs_hard(red_plane(material))
        end
    end
end

@testset "soft_render_scene clips faces by material clipping planes" begin
    # three.js clipping_planes_fragment.glsl.js discards a fragment with
    # dot(plane.normal, p) + constant < 0 for any plane (clipIntersection false),
    # as render! does. Extraction clips each face to the kept region instead, so
    # at a sharp sigma/gamma the soft image keeps exactly the pixels render! keeps.
    camera = PerspectiveCamera(fov=0.8, aspect=1.0, near=0.1, far=50.0)
    camera.position = Vec3(0.0, 0.0, 4.0)
    look_at!(camera, Vec3(0.0, 0.0, 0.0))
    red = Color3(1.0, 0.0, 0.0)
    for planes in ([Plane(Vec3(-1.0, 0.0, 0.0), 0.0)],                   # keep x <= 0
                   [Plane(Vec3(-1.0, 0.0, 0.0), 0.3), Plane(Vec3(0.0, 1.0, 0.0), 0.2)],
                   [Plane(Diff3D.normalize(Vec3(1.0, 1.0, 0.0)), 0.1)])
        for object in (Mesh(PlaneGeometry(width=2.0, height=2.0, width_segments=3,
                                          height_segments=2),
                            MeshBasicMaterial(color=red, clipping_planes=planes)),
                       InstancedMesh(PlaneGeometry(width=2.0, height=2.0),
                                     MeshBasicMaterial(color=red, clipping_planes=planes), 1))
            scene = Scene(background=Color3(0.0, 0.0, 0.0))
            add!(scene, object)
            rt = RenderTarget(24, 24)
            render!(rt, scene, camera)
            soft = soft_render_scene(scene, camera, 24, 24; sigma=1e-4, gamma=1e-4)
            hard = rt.color[:, :, 1]
            # Pixels whose centre lies within a pixel of a clip line can differ by
            # the soft edge; every other pixel agrees.
            interior = [all(hard[max(i - 1, 1):min(i + 1, 24), max(j - 1, 1):min(j + 1, 24)] .==
                            hard[i, j]) for i in 1:24, j in 1:24]
            @test count(interior) > 300
            @test count(>(0.5), hard) > 20
            @test all(abs.(soft[:, :, 1] .- hard)[interior] .< 1e-3)
        end
    end
    # Fully clipped away: nothing but the background.
    scene = Scene(background=Color3(0.0, 0.0, 0.0))
    add!(scene, Mesh(PlaneGeometry(), MeshBasicMaterial(color=red,
                                                        clipping_planes=[Plane(Vec3(1.0, 0.0, 0.0), -10.0)])))
    @test all(iszero, soft_render_scene(scene, camera, 8, 8))
end

# Centre pixel of a camera-facing plane under heavy fog, for every CPU path.
function fogged_centre_pixels(material)
    scene = Scene(background=Color3(0.0, 0.0, 0.0))
    scene.fog = FogExp2(color=Color3(1.0, 0.0, 0.0), density=0.3)
    mesh = Mesh(PlaneGeometry(width=4.0, height=4.0), material)
    add!(scene, mesh)
    camera = depth_plane_camera(:perspective)
    out = Dict{String,Vector{Float64}}()
    for flat in (nothing, false)
        mesh.flat_shading = flat
        tag = flat === nothing ? "flat" : "per-pixel"
        for shading in (:flat, :smooth)
            rt = RenderTarget(16, 16)
            render!(rt, scene, camera; shading=shading)
            out["render! $shading $tag"] = rt.color[8, 8, :]
            rt = RenderTarget(16, 16)
            render!(rt, scene, camera; shading=shading, cache=RenderCache())
            out["render! cached $shading $tag"] = rt.color[8, 8, :]
            rt = RenderTarget(16, 16)
            render!(rt, scene, camera; shading=shading, logarithmic_depth=true)
            out["render! log depth $shading $tag"] = rt.color[8, 8, :]
        end
        rt = RenderTarget(16, 16)
        render_msaa!(rt, scene, camera; samples=4)
        out["render_msaa! $tag"] = rt.color[8, 8, :]
        rt = RenderTarget(16, 16)
        render_pooled!(rt, scene, camera, RenderCache())
        out["render_pooled! $tag"] = rt.color[8, 8, :]
        rt = RenderTarget(16, 16)
        render_tiled!(rt, scene, camera; tiles=2, cache=[RenderCache(), RenderCache()])
        out["render_tiled! $tag"] = rt.color[8, 8, :]
    end
    mesh.flat_shading = nothing
    return out
end

@testset "MeshDepthMaterial and MeshNormalMaterial ignore scene fog" begin
    # three.js r186: neither material has a `fog` property, so WebGLPrograms sets
    # useFog false, and depth.glsl.js / meshnormal.glsl.js include no fog chunk.
    # Headless three.js r186 renders both unchanged under FogExp2(red, 0.3).
    # Depth at view depth 3 (near 0.1, far 100): 1 - fragCoordZ = 0.0323656990323657;
    # a camera-facing normal: packNormalToRGB((0, 0, 1)) = (0.5, 0.5, 1).
    for (material, expected) in ((MeshDepthMaterial(near=0.1, far=100.0), fill(0.0323656990323657, 3)),
                                 (MeshNormalMaterial(), [0.5, 0.5, 1.0]))
        for (path, px) in fogged_centre_pixels(material)
            @testset "$(nameof(typeof(material))) $path" begin
                @test px ≈ expected atol = 1e-9
            end
        end
    end
    # Their wireframes are not fogged either: a MeshNormalMaterial wireframe
    # draws its camera-facing normal's colour with or without fog.
    for fog in (nothing, FogExp2(color=Color3(1.0, 0.0, 0.0), density=0.3))
        scene = Scene(background=Color3(0.0, 0.0, 0.0))
        scene.fog = fog
        add!(scene, Mesh(PlaneGeometry(width=2.0, height=2.0), MeshNormalMaterial(wireframe=true)))
        rt = RenderTarget(16, 16)
        render!(rt, scene, depth_plane_camera(:perspective))
        drawn = [rt.color[i, j, :] for i in 1:16, j in 1:16 if any(>(0.0), rt.color[i, j, :])]
        @test !isempty(drawn)
        @test all(c -> c ≈ [0.5, 0.5, 1.0], drawn)
    end
    # Materials with fog stay fogged (fog_fragment.glsl.js): a black Basic plane
    # at depth 3 takes f = 1 - exp(-(0.3 * 3)^2) of the fog colour.
    for (path, px) in fogged_centre_pixels(MeshBasicMaterial(color=Color3(0.0, 0.0, 0.0)))
        @testset "Basic $path" begin
            @test px ≈ [1 - exp(-0.81), 0.0, 0.0] atol = 1e-9
        end
    end
end

# A uniform tangent-space normal map whose green (tangent y) channel is `g`.
normal_map_texture(g) = Texture(cat(fill(0.75, 2, 2), fill(g, 2, 2), fill(1.0, 2, 2); dims=3);
                                filter=:nearest, colorspace=:linear)

# Centre pixel of a normal-mapped plane lit from +y/+z by one directional light.
function normal_mapped_pixel(material; shading)
    scene = Scene(background=Color3(0.0, 0.0, 0.0))
    add!(scene, DirectionalLight(position=Vec3(0.0, 1.0, 1.0), intensity=2.0))
    add!(scene, Mesh(PlaneGeometry(width=4.0, height=4.0), material;
                     flat_shading=shading === :flat))
    rt = RenderTarget(16, 16)
    render!(rt, scene, depth_plane_camera(:perspective); shading=shading)
    return rt.color[8, 8, :]
end

@testset "normal_scale and clearcoat_normal_scale accept a three.js Vector2" begin
    # three.js r186 MeshStandardMaterial.normalScale = new Vector2(1, 1)
    # (MeshStandardMaterial.js), applied as mapN.xy *= normalScale
    # (normal_fragment_maps.glsl.js); a negative y flips a left-handed map.
    flip = Vec2(1.0, -1.0)
    for Material in (MeshLambertMaterial, MeshPhongMaterial, MeshStandardMaterial,
                     MeshPhysicalMaterial, MeshToonMaterial, MeshMatcapMaterial)
        @test Material(normal_scale=flip).normal_scale === flip
        # A Real keeps its Float64 storage and meaning (both axes).
        @test Material(normal_scale=0.35).normal_scale === 0.35
        @test Diff3D.clone(Material(normal_scale=flip)).normal_scale === flip
        @test_throws ArgumentError Material(normal_scale=Vec2(1.0, Inf))
        @test_throws ArgumentError Material(normal_scale="1")
    end
    @test MeshPhysicalMaterial(clearcoat_normal_scale=flip).clearcoat_normal_scale === flip

    # Per-axis: scale (1, -1) on a map with tangent y = 0.75 * 2 - 1 = 0.5 is the
    # scalar-1 response of the map with tangent y = 0.25 * 2 - 1 = -0.5. The
    # plane's tangent frame is (+x, +y, +z), so the shading normal is
    # normalize(0.5, -0.5, 1) and Lambert gives 2 * 0.8 / pi * N.L with
    # N.L = 0.5 / (sqrt(1.5) * sqrt(2)).
    lambert(ns, g) = MeshLambertMaterial(color=Color3(0.8, 0.8, 0.8),
                                         normal_map=normal_map_texture(g),
                                         normal_scale=ns)
    expected = 0.8 * 2 / π * 0.5 / (sqrt(1.5) * sqrt(2.0))
    for shading in (:flat, :smooth)
        flipped = normal_mapped_pixel(lambert(flip, 0.75); shading=shading)
        @test flipped ≈ normal_mapped_pixel(lambert(1.0, 0.25); shading=shading) atol = 1e-12
        @test flipped ≈ fill(expected, 3) atol = 1e-9
        unflipped = normal_mapped_pixel(lambert(1.0, 0.75); shading=shading)
        @test unflipped[1] > flipped[1] + 0.1
        # Equal components reproduce the scalar exactly.
        @test normal_mapped_pixel(lambert(Vec2(0.35, 0.35), 0.75); shading=shading) ==
              normal_mapped_pixel(lambert(0.35, 0.75); shading=shading)
        clearcoat(ns, g) = MeshPhysicalMaterial(color=Color3(0.8, 0.8, 0.8), roughness=0.5,
                                                clearcoat=1.0, clearcoat_roughness=0.2,
                                                clearcoat_normal_map=normal_map_texture(g),
                                                clearcoat_normal_scale=ns)
        @test normal_mapped_pixel(clearcoat(flip, 0.75); shading=shading) ≈
              normal_mapped_pixel(clearcoat(1.0, 0.25); shading=shading) atol = 1e-12
    end

    # The browser export writes one number for equal components and a pair
    # otherwise; glTF has a single scale factor and refuses different ones.
    function export_json(material)
        scene = Scene()
        add!(scene, Mesh(PlaneGeometry(), material))
        return Diff3D._web_case_json(WebGLExportCase("n", "N", "", scene;
                                                     camera=depth_plane_camera(:perspective)))
    end
    @test occursin("\"normalScale\":0.5", export_json(lambert(Vec2(0.5, 0.5), 0.75)))
    exported(material) = only(Diff3D._json_parse(export_json(material))["objects"])
    @test exported(lambert(flip, 0.75))["normalScale"] == [1.0, -1.0]
    @test exported(MeshPhysicalMaterial(clearcoat=1.0, clearcoat_normal_scale=flip))[
        "clearcoatNormalScale"] == [1.0, -1.0]
    mktempdir() do dir
        gltf_scene(material) = (scene = Scene(); add!(scene, Mesh(PlaneGeometry(), material)); scene)
        standard(ns) = MeshStandardMaterial(normal_map=normal_map_texture(0.75), normal_scale=ns)
        path = joinpath(dir, "n.gltf")
        save_gltf(path, gltf_scene(standard(Vec2(0.5, 0.5))))
        @test occursin("\"scale\":0.5", replace(read(path, String), r"\s" => ""))
        @test_throws ArgumentError save_gltf(path, gltf_scene(standard(flip)))
    end
end

# Non-finite values in a render! of a lit sphere under one RectAreaLight.
function rect_light_nonfinite(width; height=10.0, shading=:smooth)
    camera = PerspectiveCamera(fov=pi / 3, aspect=1.0, near=0.1, far=100.0)
    camera.position = Vec3(0.0, 0.5, 3.0)
    look_at!(camera, Vec3(0.0, 0.0, 0.0))
    scene = Scene(background=Color3(0.1, 0.1, 0.1))
    add!(scene, Mesh(SphereGeometry(radius=1.0, width_segments=16, height_segments=10),
                     MeshStandardMaterial(roughness=0.5)))
    light = RectAreaLight(width=width, height=height)
    light.position = Vec3(1.0, 2.0, 3.0)
    add!(scene, light)
    rt = RenderTarget(24, 24)
    render!(rt, scene, camera; shading=shading)
    return count(!isfinite, rt.color)
end

# The 2.0 quadrature weight of one RectAreaLight Gauss sample, written out as
# shading.jl evaluated it before ARO-4 (intensity * hx*hy * w_x * w_y * cos / d^2).
rect_weight_2_0(intensity, hx, hy, wx, wy, emit, dist2) =
    intensity * (hx * hy) * wx * wy * emit / dist2

# The 3x3 Gauss-Legendre response of a Lambert surface at the origin facing +z
# to `light`, summed sample by sample exactly as _rect_area_response does.
function rect_lambert_sum(light, albedo)
    f = Diff3D.normalize(light.target - light.position)
    ref = abs(f.y) < 0.95 ? Vec3(0.0, 1.0, 0.0) : Vec3(1.0, 0.0, 0.0)
    u = Diff3D.normalize(Diff3D.cross(ref, f)); v = Diff3D.cross(f, u)
    hx = light.width * 0.5; hy = light.height * 0.5
    nodes = (-0.7745966692414834, 0.0, 0.7745966692414834)
    weights = (0.5555555555555556, 0.8888888888888888, 0.5555555555555556)
    total = 0.0
    for ix in 1:3, iy in 1:3
        q = light.position + u * (hx * nodes[ix]) + v * (hy * nodes[iy])
        d2 = Diff3D.dot(q, q)
        l = q / sqrt(d2)
        emit = max(Diff3D.dot(-l, f), 0.0)
        emit <= 0.0 && continue
        li = rect_weight_2_0(light.intensity, hx, hy, weights[ix], weights[iy], emit, d2)
        total += albedo / π * li * max(l.z, 0.0)
    end
    return total
end

@testset "RectAreaLight with a huge finite size stays finite" begin
    # ARO-4: 2.0 formed hx * hy and d^2 directly, so a width near floatmax
    # overflowed them to Inf (Inf/Inf = NaN off the centre column).
    for width in (1e100, 1e154, 1e155, 1e200, 1e308, floatmax(Float64)),
        shading in (:flat, :smooth)
        @test rect_light_nonfinite(width; shading=shading) == 0
        @test rect_light_nonfinite(10.0; height=width, shading=shading) == 0
    end
    for width in (1e100, 1e150, 1e154), shading in (:flat, :smooth)
        @test rect_light_nonfinite(width; height=width, shading=shading) == 0
    end
    w = 0.5555555555555556
    p = Vec3(0.0, 0.0, 0.0)
    # Every weight that 2.0 computed finitely is kept bit for bit, including the
    # near field of the default 10x10 light, which the quadrature overestimates.
    for (intensity, hx, hy, emit, q) in ((2.0, 0.5, 1.5, 0.9, Vec3(0.0, 0.0, 4.0)),
                                         (1.0, 5.0, 5.0, 1.0, Vec3(0.0, 0.0, 1.0)),
                                         (3.0, 1e150, 1e-150, 0.3, Vec3(1e-3, 0.0, 0.0)),
                                         (1.0, 1e100, 1e100, 0.5, Vec3(1e160, 0.0, 0.0)))
        d2 = max(Diff3D.dot(q, q), 1e-10)
        @test Diff3D._rect_area_sample_intensity(intensity, hx * hy, hx, hy, w, w, emit,
                                                 d2, p, q) ===
              rect_weight_2_0(intensity, hx, hy, w, w, emit, d2)
    end
    light = RectAreaLight()   # three.js defaults: 10 x 10, intensity 1
    light.position = Vec3(0.0, 0.0, 1.0)
    light.target = Vec3(0.0, 0.0, 0.0)
    response = Diff3D._rect_area_response(MeshLambertMaterial(color=Color3(0.8, 0.8, 0.8)),
                                          Vec3(0.0, 0.0, 1.0), Vec3(0.0, 0.0, 1.0), p, light)
    @test response.r === rect_lambert_sum(light, 0.8)
    # Where 2.0 overflowed, the same quadrature term is evaluated without the
    # overflow; the reference is the term in 256-bit BigFloat arithmetic.
    exact(intensity, hx, hy, wx, wy, emit, q) =
        Float64(big(intensity) * big(hx) * big(hy) * big(wx) * big(wy) * big(emit) /
                max(big(q.x)^2 + big(q.y)^2 + big(q.z)^2, big(1e-10)))
    for (intensity, hx, hy, emit, q) in ((1.0, 0.5e308, 5.0, 0.7, Vec3(0.0, 1.0, 3.0)),
                                         (2.0, 1e200, 1e200, 0.5, Vec3(0.0, 0.0, 1e200)),
                                         (1.0, 1e300, 1e10, 1e-3, Vec3(1e3, 0.0, 0.0)),
                                         (1.0, 1e300, 1e10, 0.25, Vec3(1e300, 1e300, 0.0)))
        d2 = Diff3D.dot(q, q)
        @test !isfinite(rect_weight_2_0(intensity, hx, hy, w, w, emit, max(d2, 1e-10)))
        @test Diff3D._rect_area_sample_intensity(intensity, hx * hy, hx, hy, w, w, emit,
                                                 max(d2, 1e-10), p, q) ≈
              exact(intensity, hx, hy, w, w, emit, q) rtol = 1e-15
    end
    # A zero intensity gave 0 * Inf = NaN; the term is 0.
    @test Diff3D._rect_area_sample_intensity(0.0, Inf, 1e200, 1e200, w, w, 0.5, 1.0,
                                             p, Vec3(0.0, 0.0, 1.0)) === 0.0
    # A term beyond Float64's range saturates at floatmax instead of Inf.
    @test Diff3D._rect_area_sample_intensity(1.0, Inf, 1e200, 1e200, w, w, 0.5, 1.0,
                                             p, Vec3(0.0, 0.0, 1.0)) === floatmax(Float64)
end

# A 2x2 plane filling most of a 16x16 view, rendered every CPU way.
function wire_plane_images(material)
    scene = Scene(background=Color3(0.0, 0.0, 0.0))
    add!(scene, DirectionalLight(position=Vec3(0.0, 0.0, 1.0)))
    add!(scene, Mesh(PlaneGeometry(width=2.0, height=2.0), material))
    camera = OrthographicCamera(left=-1.25, right=1.25, top=1.25, bottom=-1.25,
                                near=0.1, far=10.0)
    camera.position = Vec3(0.0, 0.0, 5.0)
    images = Dict{String,Array{Float64,3}}()
    for shading in (:flat, :smooth)
        rt = RenderTarget(16, 16)
        render!(rt, scene, camera; shading=shading)
        images["render! $shading"] = copy(rt.color)
    end
    rt = RenderTarget(16, 16)
    render_pooled!(rt, scene, camera, RenderCache())
    images["render_pooled!"] = copy(rt.color)
    rt = RenderTarget(16, 16)
    render_tiled!(rt, scene, camera; tiles=2, cache=[RenderCache(), RenderCache()])
    images["render_tiled!"] = copy(rt.color)
    return images
end

@testset "Standard, Physical, Toon and Normal materials draw wireframes" begin
    # three.js r186: Material.wireframe (MeshStandardMaterial.js, MeshPhysicalMaterial
    # via MeshStandardMaterial, MeshToonMaterial.js, MeshNormalMaterial.js all
    # declare `this.wireframe = false`); WebGLRenderer draws the triangles as lines.
    colour = Color3(0.2, 0.6, 0.9)
    phong = wire_plane_images(MeshPhongMaterial(color=colour, wireframe=true))
    # The plane's border and diagonal are drawn, its interior is not.
    @test phong["render! flat"][1, 1, :] == zeros(3)
    @test count(>(0.0), phong["render! flat"][:, :, 3]) > 0
    for Material in (MeshStandardMaterial, MeshPhysicalMaterial, MeshToonMaterial)
        @test Material().wireframe === false
        @test Material(color=colour, wireframe=true).wireframe === true
        @test Diff3D.clone(Material(wireframe=true)).wireframe === true
        images = wire_plane_images(Material(color=colour, wireframe=true))
        drawn_pixels(image) = dropdims(sum(image; dims=3); dims=3) .> 0.0
        for (path, image) in images
            # The CPU wireframe pass draws every material's edges, lit by the
            # material (`_wireframe_shaded`), over the same pixels as Phong's.
            @test drawn_pixels(image) == drawn_pixels(phong[path])
        end
        solid = wire_plane_images(Material(color=colour))
        @test solid["render! flat"] != images["render! flat"]
    end
    @test MeshNormalMaterial().wireframe === false
    normal_wire = wire_plane_images(MeshNormalMaterial(wireframe=true))
    normal_solid = wire_plane_images(MeshNormalMaterial())
    drawn(image) = dropdims(sum(image; dims=3); dims=3) .> 0.0
    for (path, image) in normal_wire
        # The same edge pixels as Phong's wireframe are drawn, and nothing else.
        @test drawn(image) == drawn(phong[path])
        @test drawn(normal_solid[path]) != drawn(image)
    end

    # Positional constructors with the field lists from before keep working.
    standard = MeshStandardMaterial(color=colour)
    @test MeshStandardMaterial(ntuple(i -> getfield(standard, i), 33)...).wireframe === false
    physical = MeshPhysicalMaterial(color=colour)
    @test MeshPhysicalMaterial(ntuple(i -> getfield(physical, i), 65)...).wireframe === false
    normal = MeshNormalMaterial()
    @test MeshNormalMaterial(ntuple(i -> getfield(normal, i), 7)...).wireframe === false
    toon = MeshToonMaterial(color=colour)
    @test MeshToonMaterial(ntuple(i -> getfield(toon, i), 23)...).wireframe === false
    @test_throws ArgumentError MeshStandardMaterial(wireframe=true, alpha_hash=true)
    @test_throws ArgumentError MeshPhysicalMaterial(wireframe=true, alpha_hash=true)

    # soft_render_scene refuses wireframes; the WebGL export draws them with the
    # mesh program as lines, exactly as it does Phong.
    function wire_json(material)
        scene = Scene()
        add!(scene, Mesh(PlaneGeometry(), material))
        return Diff3D._web_case_json(WebGLExportCase("w", "W", "", scene;
                                                     camera=depth_plane_camera(:perspective)))
    end
    for material in (MeshStandardMaterial(wireframe=true), MeshPhysicalMaterial(wireframe=true),
                     MeshToonMaterial(wireframe=true), MeshNormalMaterial(wireframe=true))
        scene = Scene()
        add!(scene, Mesh(PlaneGeometry(), material))
        @test_throws ArgumentError soft_render_scene(scene, depth_plane_camera(:perspective), 8, 8)
        @test occursin("\"mode\":\"triangles\",\"wireframe\":true", wire_json(material))
        @test !occursin("\"mode\":\"lines\"", wire_json(material))
    end
    @test occursin("\"mode\":\"triangles\"", wire_json(MeshStandardMaterial()))
end
