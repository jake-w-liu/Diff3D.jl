using Test, Diff3D

# Material maps and modes (three.js r186, 0.186.0). Pixel oracles come from
# three.js r186 WebGLRenderer in headless Chromium (SwiftShader, antialias off,
# 64x64 canvas, sRGB output, no tone mapping) read back from the page
# screenshot; each expectation cites the three.js source it exercises.

_mm_srgb8(x) = round(Int, 255 * linear_to_srgb(clamp(x, 0.0, 1.0)))
_mm_pixel(rt::RenderTarget, r, c) = Tuple(_mm_srgb8(rt.color[r, c, k]) for k in 1:3)
_mm_pixel(img::AbstractArray, r, c) = Tuple(_mm_srgb8(img[r, c, k]) for k in 1:3)
_mm_close(a, b; tol=1) = all(abs.(a .- b) .<= tol)

function _mm_camera()
    camera = PerspectiveCamera(fov=pi / 4, aspect=1.0, near=0.1, far=100.0)
    camera.position = Vec3(0.0, 0.0, 3.0)
    return camera
end

# The oracle page's uniform cube map: every face the 8-bit (51, 153, 230),
# uploaded without colour-space decoding (CubeTexture's NoColorSpace).
const _MM_ENV = (51 / 255, 153 / 255, 230 / 255)
_mm_cube() = CubeTexture(ntuple(_ -> Texture(cat(fill(_MM_ENV[1], 2, 2), fill(_MM_ENV[2], 2, 2),
                                                 fill(_MM_ENV[3], 2, 2); dims=3);
                                             filter=:nearest, colorspace=:linear), 6))
# A 2x2 nearest specular map: left column (255, 0, 0), right column
# (64, 255, 255). Only the red channel is the specular strength.
_mm_specular_map() = Texture(cat([1.0 64/255; 1.0 64/255], [0.0 1.0; 0.0 1.0],
                                 [0.0 1.0; 0.0 1.0]; dims=3);
                             filter=:nearest, colorspace=:linear)

function _mm_specular_material(name; kw...)
    if name == "spec_basic"
        return MeshBasicMaterial(; color=Color3(1.0, 0.5, 0.25), envmap=_mm_cube(), combine=:mix,
                                 reflectivity=1.0, specular_map=_mm_specular_map(), kw...)
    elseif name == "spec_basic_nomap"
        return MeshBasicMaterial(; color=Color3(1.0, 0.5, 0.25), envmap=_mm_cube(), combine=:mix,
                                 reflectivity=0.5, kw...)
    elseif name == "spec_lambert"
        return MeshLambertMaterial(; color=Color3(1.0, 1.0, 1.0), envmap=_mm_cube(), combine=:add,
                                   reflectivity=0.8, specular_map=_mm_specular_map(), kw...)
    elseif name == "spec_phong"
        return MeshPhongMaterial(; color=Color3(0.5, 0.5, 0.5), envmap=_mm_cube(),
                                 combine=:multiply, reflectivity=1.0,
                                 specular_map=_mm_specular_map(),
                                 emissive=Color3(0.6, 0.3, 0.9), kw...)
    end
    error("unknown case $name")
end

# The same material with no specular map and the given reflectivity.
_mm_without_map(m::MeshBasicMaterial, reflectivity) =
    MeshBasicMaterial(color=m.color, envmap=m.envmap, combine=m.combine, reflectivity=reflectivity)
_mm_without_map(m::MeshLambertMaterial, reflectivity) =
    MeshLambertMaterial(color=m.color, envmap=m.envmap, combine=m.combine, reflectivity=reflectivity)
_mm_without_map(m::MeshPhongMaterial, reflectivity) =
    MeshPhongMaterial(color=m.color, envmap=m.envmap, combine=m.combine, reflectivity=reflectivity,
                      emissive=m.emissive)

function _mm_plane_scene(material)
    scene = Scene(background=Color3(0.0, 0.0, 0.0))
    add!(scene, Mesh(PlaneGeometry(width=2.0, height=2.0), material))
    return scene
end

# three.js r186 bytes at (row 32, column 16) and (row 32, column 48): the left
# and right columns of the specular map.
const _MM_SPECULAR_ORACLES = [
    # specularmap_fragment.glsl.js: specularStrength = texelSpecular.r;
    # envmap_fragment.glsl.js:47 MixOperation: mix(outgoingLight, envColor,
    # specularStrength * reflectivity). Left: the env colour; right: a quarter.
    ("spec_basic", (124, 203, 244), (231, 192, 172)),
    # Without a map specularStrength is 1 (reflectivity 0.5 on both sides).
    ("spec_basic_nomap", (203, 196, 200), (203, 196, 200)),
    # MeshLambertMaterial.js:248 specularMap; AddOperation (envmap_fragment.glsl.js:51)
    # adds envColor * specularStrength * reflectivity to the unlit (black) surface.
    ("spec_lambert", (111, 184, 221), (56, 97, 118)),
    # MeshPhong: MultiplyOperation on the emissive outgoing light.
    ("spec_phong", (97, 118, 233), (184, 142, 241)),
]

@testset "specular_map on MeshBasic/MeshLambert scales the environment map (three.js r186)" begin
    camera = _mm_camera()
    for (name, left, right) in _MM_SPECULAR_ORACLES
        scene = _mm_plane_scene(_mm_specular_material(name))
        for shading in (:flat, :smooth)
            rt = RenderTarget(64, 64)
            render!(rt, scene, camera; shading=shading)
            @test _mm_close(_mm_pixel(rt, 32, 16), left) || (name, shading, _mm_pixel(rt, 32, 16))
            @test _mm_close(_mm_pixel(rt, 32, 48), right) || (name, shading, _mm_pixel(rt, 32, 48))
        end
        rt = RenderTarget(64, 64)
        render!(rt, scene, camera)
        reference = copy(rt.color)
        msaa = RenderTarget(64, 64)
        render_msaa!(msaa, scene, camera; samples=4)
        @test _mm_close(_mm_pixel(msaa, 32, 16), left) && _mm_close(_mm_pixel(msaa, 32, 48), right)
        pooled = RenderTarget(64, 64)
        render_pooled!(pooled, scene, camera, RenderCache())
        @test pooled.color == reference
        for tiles in (1, 3)
            tiled = RenderTarget(64, 64)
            render_tiled!(tiled, scene, camera; tiles=tiles)
            @test tiled.color == reference
        end
        # soft_render_scene shades per face as render! does, but its soft
        # coverage blends in the background, so it is compared with the same
        # material without the map and reflectivity scaled by the strength.
        soft = soft_render_scene(scene, camera, 64, 64; sigma=1e-4)
        for (column, strength) in ((16, 1.0), (48, 64 / 255))
            plain = _mm_specular_material(name)
            name == "spec_basic_nomap" && (strength = 1.0)
            unmapped = _mm_without_map(plain, plain.reflectivity * strength)
            reference = soft_render_scene(_mm_plane_scene(unmapped), camera, 64, 64; sigma=1e-4)
            @test _mm_pixel(soft, 32, column) == _mm_pixel(reference, 32, column)
        end
    end
    # Vertex colours rebuild the material per fragment (`_with_vertex_color`),
    # which keeps the specular map: mix(color * vColor, env, s * reflectivity).
    geo = PlaneGeometry(width=2.0, height=2.0)
    set_attribute!(geo, :color, fill(0.5, 3 * geo.n_vertices), 3)
    scene = Scene(background=Color3(0.0, 0.0, 0.0))
    add!(scene, Mesh(geo, _mm_specular_material("spec_basic"; vertex_colors=true)))
    s = 64 / 255
    expected = Tuple(_mm_srgb8((1 - s) * c * 0.5 + s * e) for (c, e) in zip((1.0, 0.5, 0.25), _MM_ENV))
    for shading in (:flat, :smooth)
        rt = RenderTarget(64, 64)
        render!(rt, scene, camera; shading=shading)
        @test _mm_close(_mm_pixel(rt, 32, 48), expected)
        @test _mm_close(_mm_pixel(rt, 32, 16), (124, 203, 244))
    end
end

@testset "specular_map construction, compatibility and export" begin
    map = _mm_specular_map()
    basic = MeshBasicMaterial(specular_map=map)
    lambert = MeshLambertMaterial(specular_map=map)
    @test basic.specular_map === map && lambert.specular_map === map
    @test MeshBasicMaterial().specular_map === nothing
    @test MeshLambertMaterial().specular_map === nothing
    @test_throws ArgumentError MeshBasicMaterial(specular_map=1.0)
    @test_throws ArgumentError MeshLambertMaterial(specular_map=_mm_cube())
    # The positional constructors of the 2.1 field lists keep working.
    for (M, n) in ((MeshBasicMaterial, 24), (MeshLambertMaterial, 34))
        source = M(color=Color3(0.2, 0.3, 0.4))
        old = M(ntuple(i -> getfield(source, i), n)...)
        @test all(i -> isequal(getfield(old, i), getfield(source, i)), 1:n)
        @test old.specular_map === nothing
    end
    @test clone(basic).specular_map === map && clone(lambert).specular_map === map
    # A per-fragment vertex-colour rebuild keeps the specular map.
    for mat in (basic, lambert)
        rebuilt = Diff3D._with_vertex_color(mat, Color3(0.5, 0.25, 0.75))
        @test rebuilt.specular_map === map && rebuilt.color != mat.color
    end
    # glTF has no specular-map slot (GLTFExporter.js writes none).
    for mat in (basic, lambert)
        scene = Scene()
        add!(scene, Mesh(BoxGeometry(), mat))
        @test_throws ArgumentError save_gltf(tempname() * ".glb", scene)
    end
    # The exported viewer samples the specular map's red channel for MeshBasic's
    # environment term only when an export needs it; other exports keep their page.
    camera = _mm_camera()
    mktempdir() do dir
        page(material) = begin
            path = joinpath(dir, "p.html")
            save_webgl_html(path, [WebGLExportCase("c", "C", "", _mm_plane_scene(material); camera=camera)];
                            chrome=false)
            read(path, String)
        end
        sampled = "bc=classicEnvRay(bc,vClassicReflect,uUseSpecularColorMap>0.5?colorTex(uSpecularColorMap,specularColorUv,uSpecularColorSpace).r:1.0);"
        with_map = page(_mm_specular_material("spec_basic"))
        @test occursin(sampled, with_map) && occursin("\"specularColorTexture\":{", with_map)
        without = page(_mm_specular_material("spec_basic_nomap"))
        @test !occursin(sampled, without) &&
              occursin("bc=classicEnvRay(bc,vClassicReflect,1.0);", without)
        # A Lambert material uses the lit path's classicEnv, which samples it already.
        @test !occursin(sampled, page(_mm_specular_material("spec_lambert")))
    end
end

# three.js r186 bytes for a black MeshPhongMaterial (specular (1, 0.8, 0.6),
# shininess 4) lit by DirectionalLight(intensity 2) from +Z, with the specular
# map above: specularmap_fragment.glsl.js takes texelSpecular.r and
# lights_phong_pars_fragment.glsl.js:20 scales the highlight by it, so the right
# column is the left one times 64/255 in every channel.
@testset "MeshPhong specular_map scales the highlight by its red channel (three.js r186)" begin
    camera = _mm_camera()
    phong(; kw...) = begin
        local lit = Scene(background=Color3(0.0, 0.0, 0.0))
        add!(lit, Mesh(PlaneGeometry(width=2.0, height=2.0),
                       MeshPhongMaterial(; color=Color3(0.0, 0.0, 0.0), shininess=4.0, kw...)))
        add!(lit, DirectionalLight(position=Vec3(0.0, 0.0, 1.0), intensity=2.0))
        lit
    end
    map = _mm_specular_map()
    scene = phong(specular=Color3(1.0, 0.8, 0.6), specular_map=map)
    for shading in (:flat, :smooth)
        rt = render!(RenderTarget(64, 64), scene, camera; shading=shading)
        @test _mm_close(_mm_pixel(rt, 32, 16), (182, 164, 144)) || (shading, _mm_pixel(rt, 32, 16))
        @test _mm_close(_mm_pixel(rt, 32, 48), (96, 86, 75)) || (shading, _mm_pixel(rt, 32, 48))
    end
    # A specular map that is also the glossiness map is a KHR spec-gloss texture
    # (Diff3D's glTF spec-gloss path; three.js r186 no longer loads it): its RGB
    # multiplies the specular colour per channel.
    white = Texture(ones(2, 2, 3); filter=:nearest, colorspace=:linear)
    packed = render!(RenderTarget(64, 64), phong(specular=Color3(1.0, 0.8, 0.6), specular_map=map,
                                                 glossiness_map=map), camera)
    expected = render!(RenderTarget(64, 64), phong(specular=Color3(64 / 255, 0.8, 0.6),
                                                   specular_map=white, glossiness_map=white), camera)
    @test packed.color[32, 48, :] == expected.color[32, 48, :]
    @test packed.color[32, 48, 2] > packed.color[32, 48, 1]
    # The viewer takes the red channel only when an export has such a MeshPhong.
    mktempdir() do dir
        page(exported) = begin
            path = joinpath(dir, "p.html")
            save_webgl_html(path, [WebGLExportCase("c", "C", "", exported; camera=camera)]; chrome=false)
            read(path, String)
        end
        @test occursin("specularTexel.rrr", page(scene))
        @test !occursin("specularTexel", page(phong(specular_map=map, glossiness_map=map)))
        @test !occursin("specularTexel", page(phong()))
    end
end

# ---------------------------------------------------------------- env_map_rotation

# The oracle page's cube: one 8-bit colour per face, in the order
# +X, -X, +Y, -Y, +Z, -Z (CubeTexture.images), uploaded as NoColorSpace.
const _MM_FACES = ((230, 40, 40), (40, 230, 230), (40, 230, 40), (230, 40, 230),
                   (40, 40, 230), (230, 230, 40))
_mm_face_texture(rgb) = Texture(cat((fill(c / 255, 2, 2) for c in rgb)...; dims=3);
                                filter=:nearest, colorspace=:linear)
_mm_faces_cube(faces=_MM_FACES) = CubeTexture(ntuple(i -> _mm_face_texture(faces[i]), 6))

function _mm_rotation_material(name)
    rotated(x, y, z, order=:XYZ) =
        MeshBasicMaterial(color=Color3(1.0, 1.0, 1.0), envmap=_mm_faces_cube(), combine=:mix,
                          reflectivity=1.0, env_map_rotation=Euler(x, y, z, order))
    name == "rot_none" && return rotated(0.0, 0.0, 0.0)
    name == "rot_y90" && return rotated(0.0, pi / 2, 0.0)
    name == "rot_x90" && return rotated(pi / 2, 0.0, 0.0)
    name == "rot_xy" && return rotated(pi / 2, pi / 2, 0.0)
    name == "rot_xy_zyx" && return rotated(pi / 2, pi / 2, 0.0, :ZYX)
    name == "rot_z30" && return rotated(0.0, 0.9, 0.5)
    name == "rot_lambert" &&
        return MeshLambertMaterial(color=Color3(1.0, 1.0, 1.0), envmap=_mm_faces_cube(), combine=:add,
                                   reflectivity=1.0, env_map_rotation=Euler(0.0, -pi / 2, 0.0, :XYZ))
    name == "rot_phong" &&
        return MeshPhongMaterial(color=Color3(0.0, 0.0, 0.0), envmap=_mm_faces_cube(), combine=:add,
                                 reflectivity=1.0, env_map_rotation=Euler(pi, 0.0, 0.0, :XYZ))
    error("unknown case $name")
end

# three.js r186 bytes at (row, column) (10,10), (10,54), (32,32), (54,10), (54,54).
# WebGLMaterials.js:245-251: envMapRotation = mirrorX * transpose(R(euler));
# envmap_fragment.glsl.js:39 samples textureCube(envMap, envMapRotation * reflectVec).
const _MM_ROTATION_POINTS = ((10, 10), (10, 54), (32, 32), (54, 10), (54, 54))
const _MM_R, _MM_C, _MM_G, _MM_M, _MM_B, _MM_Y =
    (244, 110, 110), (110, 244, 244), (110, 244, 110), (244, 110, 244), (110, 110, 244), (244, 244, 110)
const _MM_ROTATION_ORACLES = [
    ("rot_none", ntuple(_ -> _MM_B, 5)),     # the +Z face, unrotated
    ("rot_y90", ntuple(_ -> _MM_R, 5)),
    ("rot_x90", ntuple(_ -> _MM_G, 5)),
    ("rot_xy", ntuple(_ -> _MM_G, 5)),       # Euler order XYZ (Matrix4.js makeRotationFromEuler)
    ("rot_xy_zyx", ntuple(_ -> _MM_R, 5)),   # the same angles in order ZYX
    ("rot_z30", (_MM_G, _MM_B, _MM_R, _MM_R, _MM_B)),
    ("rot_lambert", ntuple(_ -> _MM_C, 5)),  # MeshLambertMaterial.js envMapRotation, AddOperation
    ("rot_phong", ntuple(_ -> _MM_Y, 5)),    # MeshPhongMaterial.js envMapRotation
]
# The exported viewer, driven in headless Chromium, matches every byte above
# (worst difference 0 at these points; the 64x64 frames differ only on the
# antialiased silhouette, as the viewer antialiases and the oracle page does not).

@testset "env_map_rotation rotates the environment lookup (three.js r186)" begin
    camera = _mm_camera()
    for (name, expected) in _MM_ROTATION_ORACLES
        scene = _mm_plane_scene(_mm_rotation_material(name))
        # Diff3D's :flat mode evaluates MeshBasic's env ray once per face, so
        # the case whose lookup varies across the plane is checked smooth only.
        for shading in (name == "rot_z30" ? (:smooth,) : (:flat, :smooth))
            rt = RenderTarget(64, 64)
            render!(rt, scene, camera; shading=shading)
            for (point, want) in zip(_MM_ROTATION_POINTS, expected)
                @test _mm_close(_mm_pixel(rt, point...), want) || (name, shading, point, _mm_pixel(rt, point...))
            end
        end
        rt = RenderTarget(64, 64)
        render!(rt, scene, camera)
        msaa = RenderTarget(64, 64)
        render_msaa!(msaa, scene, camera; samples=4, shading=:smooth)
        @test all(_mm_close(_mm_pixel(msaa, p...), w) for (p, w) in zip(_MM_ROTATION_POINTS, expected))
        pooled = RenderTarget(64, 64)
        render_pooled!(pooled, scene, camera, RenderCache())
        @test pooled.color == rt.color
        for tiles in (1, 3)
            tiled = RenderTarget(64, 64)
            render_tiled!(tiled, scene, camera; tiles=tiles)
            @test tiled.color == rt.color
        end
    end
    # soft_render_scene shades with the same lookup; its coverage blends in the
    # background, so it is compared with an unrotated cube whose every face is
    # the one the rotation selects.
    for (name, face) in (("rot_y90", 1), ("rot_x90", 3), ("rot_xy_zyx", 1))
        soft = soft_render_scene(_mm_plane_scene(_mm_rotation_material(name)), camera, 64, 64; sigma=1e-4)
        plain = MeshBasicMaterial(color=Color3(1.0, 1.0, 1.0), combine=:mix, reflectivity=1.0,
                                  envmap=_mm_faces_cube(ntuple(_ -> _MM_FACES[face], 6)))
        reference = soft_render_scene(_mm_plane_scene(plain), camera, 64, 64; sigma=1e-4)
        @test _mm_pixel(soft, 32, 32) == _mm_pixel(reference, 32, 32)
    end
    # MeshStandard/Physical sample their environment along envMapRotation * ray
    # (envmap_physical_pars_fragment.glsl.js:33) with no x mirror for the PMREM
    # (WebGLMaterials.js:247). Rotating by y = 90 degrees therefore equals the
    # unrotated cube with its faces permuted by R^T = Ry(-90): +X <- +Z,
    # -X <- -Z, +Z <- -X, -Z <- +X.
    f = _MM_FACES
    permuted = _mm_faces_cube((f[5], f[6], f[3], f[4], f[2], f[1]))
    for M in (MeshStandardMaterial, MeshPhysicalMaterial)
        rotated = M(color=Color3(1.0, 1.0, 1.0), metalness=1.0, roughness=0.0,
                    envmap=_mm_faces_cube(), env_map_rotation=Euler(0.0, pi / 2, 0.0, :XYZ))
        plain = M(color=Color3(1.0, 1.0, 1.0), metalness=1.0, roughness=0.0, envmap=permuted)
        a = RenderTarget(64, 64); b = RenderTarget(64, 64)
        render!(a, _mm_plane_scene(rotated), camera)
        render!(b, _mm_plane_scene(plain), camera)
        @test a.color == b.color
        @test render!(RenderTarget(64, 64), _mm_plane_scene(M(color=Color3(1.0, 1.0, 1.0), metalness=1.0,
                      roughness=0.0, envmap=_mm_faces_cube())), camera).color != a.color
    end
    # Vertex colours rebuild the material per fragment and keep the rotation.
    geo = PlaneGeometry(width=2.0, height=2.0)
    set_attribute!(geo, :color, fill(0.5, 3 * geo.n_vertices), 3)
    scene = Scene(background=Color3(0.0, 0.0, 0.0))
    m = _mm_rotation_material("rot_y90")
    add!(scene, Mesh(geo, MeshBasicMaterial(color=m.color, envmap=m.envmap, combine=:mix,
                                            reflectivity=1.0, vertex_colors=true,
                                            env_map_rotation=m.env_map_rotation)))
    rt = RenderTarget(64, 64)
    render!(rt, scene, camera)
    @test _mm_close(_mm_pixel(rt, 32, 32), _MM_R)
end

struct _MMReal <: Real
    v::Float64
end

@testset "env_map_rotation construction, compatibility and export" begin
    for M in (MeshBasicMaterial, MeshLambertMaterial, MeshPhongMaterial,
              MeshStandardMaterial, MeshPhysicalMaterial)
        @test M().env_map_rotation == Euler(0.0, 0.0, 0.0, :XYZ)
        m = M(env_map_rotation=Euler(0.1, 0.2, 0.3, :ZYX))
        @test m.env_map_rotation == Euler(0.1, 0.2, 0.3, :ZYX)
        @test M(env_map_rotation=Euler(1, 0, 0)).env_map_rotation === Euler(1.0, 0.0, 0.0, :XYZ)
        # A negative zero is stored as zero, so it is the unrotated default.
        @test M(env_map_rotation=Euler(-0.0, 0.0, -0.0, :XYZ)).env_map_rotation ===
              M().env_map_rotation
        @test m != M() && clone(m).env_map_rotation == m.env_map_rotation
        @test_throws ArgumentError M(env_map_rotation=(0.1, 0.2, 0.3))
        @test_throws ArgumentError M(env_map_rotation=Euler(NaN, 0.0, 0.0, :XYZ))
        @test_throws ArgumentError M(env_map_rotation=Euler(0.0, 0.0, 0.0, :XXY))
        # A Real that does not convert to Float64 (as ForwardDiff.Dual) is an ArgumentError.
        @test_throws ArgumentError M(env_map_rotation=Euler(_MMReal(0.1), _MMReal(0.0), _MMReal(0.0), :XYZ))
        # The positional constructor of the previous field list keeps working.
        n = fieldcount(M) - 1
        source = M(color=Color3(0.2, 0.3, 0.4))
        old = M(ntuple(i -> getfield(source, i), n)...)
        @test all(i -> isequal(getfield(old, i), getfield(source, i)), 1:fieldcount(M))
        # The full positional constructor stores the field as given; renderers
        # reject anything but a finite Euler{Float64}.
        bad = M(ntuple(i -> getfield(source, i), n)..., (0.1, 0.2, 0.3))
        @test_throws ArgumentError render!(RenderTarget(8, 8), _mm_plane_scene(bad), _mm_camera())
        bad_scene = Scene()
        add!(bad_scene, Mesh(BoxGeometry(), bad))
        @test_throws ArgumentError save_gltf(tempname() * ".glb", bad_scene)
        @test_throws ArgumentError save_webgl_html(tempname() * ".html",
            [WebGLExportCase("c", "C", "", bad_scene; camera=_mm_camera())]; chrome=false)
        # A per-fragment rebuild (vertex colours) keeps the rotation.
        rebuilt = Diff3D._with_vertex_color(M(env_map_rotation=Euler(0.0, 0.5, 0.0, :YXZ)),
                                            Color3(0.5, 0.25, 0.75))
        @test rebuilt.env_map_rotation == Euler(0.0, 0.5, 0.0, :YXZ)
        # So do the per-texel rebuilds of the mapped PBR and Phong paths.
        rotated = M(env_map_rotation=Euler(0.0, 0.5, 0.0, :YXZ))
        if M <: Union{MeshStandardMaterial,MeshPhysicalMaterial}
            @test Diff3D._apply_pbr_maps(rotated, nothing, nothing, 0.5, 0.5).env_map_rotation ==
                  rotated.env_map_rotation
            @test Diff3D._apply_pbr_maps(rotated, nothing, nothing, 0.5, 0.5, 0.5, 0.5).env_map_rotation ==
                  rotated.env_map_rotation
        elseif M === MeshPhongMaterial
            @test Diff3D._phong_with_maps(rotated, Color3(0.2, 0.2, 0.2), 1.0).env_map_rotation ==
                  rotated.env_map_rotation
        end
        # glTF has no environment-map rotation (GLTFExporter.js writes none);
        # an unrotated material still exports.
        scene = Scene()
        add!(scene, Mesh(BoxGeometry(), M(env_map_rotation=Euler(0.0, 0.5, 0.0, :XYZ))))
        @test_throws ArgumentError save_gltf(tempname() * ".glb", scene)
        plain = Scene()
        add!(plain, Mesh(BoxGeometry(), M()))
        path = tempname() * ".glb"
        save_gltf(path, plain)
        @test isfile(path)
    end
    # The viewer uploads the rotation and rotates every env lookup only when an
    # export has a rotated environment map; other exports keep their page.
    camera = _mm_camera()
    mktempdir() do dir
        page(material) = begin
            path = joinpath(dir, "p.html")
            save_webgl_html(path, [WebGLExportCase("c", "C", "", _mm_plane_scene(material); camera=camera)];
                            chrome=false)
            read(path, String)
        end
        uniform = "uniformMat3(p,\"uEnvMapRotation\",o.envMapRotation||IDENTITY3);"
        rotated = page(_mm_rotation_material("rot_y90"))
        @test occursin(uniform, rotated) && occursin("\"envMapRotation\":[", rotated)
        @test occursin("vec3 rd=uEnvMapRotation*d;", rotated)
        @test occursin("envColor(uEnvMapRotation*n,1.0)", rotated)
        for material in (_mm_rotation_material("rot_none"),
                         MeshBasicMaterial(env_map_rotation=Euler(0.0, 0.5, 0.0, :XYZ)))
            html = page(material)
            @test !occursin(uniform, html) && !occursin("envMapRotation\":", html)
        end
        standard = page(MeshStandardMaterial(envmap=_mm_faces_cube(),
                                             env_map_rotation=Euler(0.0, 0.5, 0.0, :XYZ)))
        @test occursin(uniform, standard) && occursin("envColor(uEnvMapRotation*n,1.0)", standard)
    end
end

# Adding `specular_map` and `env_map_rotation` grew MeshBasic/MeshLambert into a
# larger heap size class, and the renderers boxed a copy of the material once
# per mesh for the dynamic dispatch into their mapped loops. Without texture
# maps (environment map and/or vertex colours only) those calls are static, so
# a frame allocates the same whatever the number of such meshes.
@testset "env-mapped and vertex-coloured MeshBasic/MeshLambert meshes allocate nothing per mesh" begin
    camera = _mm_camera()
    env = _mm_faces_cube()
    function scene_of(n)
        scene = Scene(background=Color3(0.0, 0.0, 0.0))
        add!(scene, DirectionalLight(position=Vec3(1.0, 2.0, 3.0)))
        for k in 1:n, vertex_colors in (false, true)
            geo = SphereGeometry(radius=0.3, width_segments=8, height_segments=6)
            set_attribute!(geo, :color, fill(0.5, 3 * geo.n_vertices), 3)
            for material in (MeshBasicMaterial(envmap=env, combine=:mix, reflectivity=0.5,
                                               vertex_colors=vertex_colors),
                             MeshLambertMaterial(envmap=env, combine=:add, reflectivity=0.5,
                                                 vertex_colors=vertex_colors))
                mesh = Mesh(geo, material)
                mesh.position = Vec3(0.4k - 1.0, vertex_colors ? 0.4 : -0.4, 0.0)
                add!(scene, mesh)
            end
        end
        return scene
    end
    rt = RenderTarget(32, 32)
    frame(scene, cache, shading) = @allocated render!(rt, scene, camera; cache=cache, shading=shading)
    for shading in (:flat, :smooth)
        one, three = scene_of(1), scene_of(3)
        cache_one, cache_three = RenderCache(), RenderCache()
        frame(one, cache_one, shading); frame(three, cache_three, shading)
        @test frame(three, cache_three, shading) == frame(one, cache_one, shading)
    end
end

# WebGLRenderer.js:2210: a material without an envMap shaded with
# scene.environment samples it along scene.environmentRotation; its own
# envMapRotation is not used.
@testset "env_map_rotation does not rotate scene.environment" begin
    camera = _mm_camera()
    function lit(material)
        scene = Scene(background=Color3(0.0, 0.0, 0.0))
        scene.environment = _mm_faces_cube()
        add!(scene, Mesh(PlaneGeometry(width=2.0, height=2.0), material))
        render!(RenderTarget(32, 32), scene, camera; shading=:smooth).color
    end
    plain = lit(MeshStandardMaterial(metalness=1.0, roughness=0.0))
    @test lit(MeshStandardMaterial(metalness=1.0, roughness=0.0,
                                   env_map_rotation=Euler(0.0, pi / 2, 0.0))) == plain
    @test maximum(plain) > 0.0
end

# The flat path looks the normal map's tangent attribute up once per mesh: looked up
# per face, its abstract type made every face's shading a dynamic call (4.5 MB per
# frame for a 2976-face normal-mapped sphere). A frame's allocation must not grow
# with the face count, with or without a tangent attribute.
@testset "flat normal-mapped meshes allocate nothing per face" begin
    camera = _mm_camera()
    normal_map = Texture(cat(fill(0.5, 4, 4), fill(0.6, 4, 4), fill(1.0, 4, 4); dims=3);
                         colorspace=:linear)
    function scene_of(segments, tangents)
        geo = SphereGeometry(radius=0.6, width_segments=segments, height_segments=segments)
        tangents && set_attribute!(geo, :tangent,
                                   repeat([1.0, 0.0, 0.0, 1.0], geo.n_vertices), 4)
        scene = Scene(background=Color3(0.0, 0.0, 0.0))
        add!(scene, DirectionalLight(position=Vec3(1.0, 2.0, 3.0)))
        add!(scene, Mesh(geo, MeshStandardMaterial(normal_map=normal_map)))
        return scene
    end
    rt = RenderTarget(32, 32)
    frame(scene, cache) = @allocated render!(rt, scene, camera; cache=cache, shading=:flat)
    for tangents in (false, true)
        coarse, fine = scene_of(8, tangents), scene_of(32, tangents)
        cache_coarse, cache_fine = RenderCache(), RenderCache()
        frame(coarse, cache_coarse); frame(fine, cache_fine)
        @test frame(fine, cache_fine) == frame(coarse, cache_coarse)
    end
end
