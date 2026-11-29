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
