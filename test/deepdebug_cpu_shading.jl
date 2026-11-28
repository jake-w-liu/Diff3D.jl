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
            ("clipping planes", MeshBasicMaterial(color=red,
                                                  clipping_planes=[Plane(Vec3(-1.0, 0.0, 0.0), 0.0)])),
            ("alpha_test with alpha map", MeshBasicMaterial(color=red, alpha_test=0.5, alpha_map=alpha)))
        @testset "$label" begin
            @test_throws ArgumentError soft_vs_hard(red_plane(material))
        end
    end
end
