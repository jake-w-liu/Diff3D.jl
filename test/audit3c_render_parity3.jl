using Test, Diff3D

# ---------------------------------------------------------------------------
# alphaToCoverage (MaterialState.alpha_to_coverage)
# ---------------------------------------------------------------------------

# Sixteen white 16x64 bands on black under an orthographic camera, band k
# (0-based) at opacity (k + 1/2)/16, every band alphaToCoverage.
const _A2C_W, _A2C_H = 256, 64
function _a2c_scene(; transparent=false, alpha_test=0.0, extra...)
    scene = Scene(); scene.background = Color3(0.0, 0.0, 0.0)
    for k in 0:15
        mesh = Mesh(PlaneGeometry(width=_A2C_W / 16, height=Float64(_A2C_H)),
                    MeshBasicMaterial(; color=Color3(1.0, 1.0, 1.0), opacity=(k + 0.5) / 16,
                                      transparent, alpha_test, alpha_to_coverage=true,
                                      extra...))
        mesh.position = Vec3((k + 0.5) * _A2C_W / 16, _A2C_H / 2, 0.0)
        add!(scene, mesh)
    end
    camera = OrthographicCamera(left=0.0, right=Float64(_A2C_W), top=Float64(_A2C_H), bottom=0.0, near=0.1, far=10.0)
    camera.position = Vec3(0.0, 0.0, 5.0)
    return scene, camera
end
# Mean red of the inner 8x48 pixels of each band.
_a2c_bands(img) = [sum(img[9:_A2C_H-8, (k*16+5):(k*16+12), 1]) / (8 * (_A2C_H - 16))
                   for k in 0:15]

# three.js r186 in headless Chromium (SwiftShader), WebGLRenderer
# {antialias: true} (4 samples), the same sixteen opacities on 4-pixel bands:
# the resolved byte of each band (constant over the band). Opaque materials
# resolve to coverage/4 = min(4, floor(alpha·5))/4, transparent ones to
# coverage/4 · alpha (the covered samples still blend, WebGLState.js:786-788).
# With {antialias: false} every opaque band is 255: no sample buffers, no mask.
const _A2C_THREE_OPAQUE = [0, 0, 0, 64, 64, 64, 128, 128, 128, 128, 191, 191, 191, 255, 255, 255]
const _A2C_THREE_TRANSPARENT = [0, 0, 0, 14, 18, 22, 52, 60, 68, 76, 125, 137, 149, 215, 231, 247]

@testset "alpha_to_coverage is a MaterialState field (Material.alphaToCoverage)" begin
    s = Diff3D.MaterialState()
    @test s.alpha_to_coverage === false
    on = Diff3D.MaterialState(alpha_to_coverage=true)
    @test on.alpha_to_coverage && on != s && hash(on) != hash(s)
    # The 13-argument positional form of 2.0 still builds the default state,
    # and states without the new field hash as before it existed.
    old = Diff3D.MaterialState("", true, true, true, :lequal, false, 0.0, 0.0, nothing,
                               false, true, false, true)
    @test old == s && hash(old) == hash(s) && !old.alpha_to_coverage
    @test material_state(MeshBasicMaterial()) === s
    @test_throws ArgumentError Diff3D.MaterialState(alpha_to_coverage=1)
    for M in (MeshBasicMaterial, MeshLambertMaterial, MeshPhongMaterial, MeshStandardMaterial,
              MeshPhysicalMaterial, MeshToonMaterial, MeshNormalMaterial, MeshDepthMaterial,
              MeshMatcapMaterial, LineBasicMaterial, LineDashedMaterial, PointsMaterial,
              SpriteMaterial, ShadowMaterial, MeshDistanceMaterial)
        m = M(alpha_to_coverage=true)
        @test material_state(m).alpha_to_coverage
        @test material_state(clone(m)).alpha_to_coverage
        @test !material_state(M()).alpha_to_coverage
    end
    m = MeshBasicMaterial(alpha_to_coverage=true, name="leaf")
    @test material_state(m).name == "leaf" && material_state(m).alpha_to_coverage
end

@testset "render_msaa! masks samples by fragment alpha (three.js r186 MSAA)" begin
    scene, camera = _a2c_scene()
    for draw! in (rt -> render_msaa!(rt, scene, camera; samples=4),
                  rt -> render_msaa!(rt, scene, camera; samples=4, shading=:smooth),
                  rt -> render_msaa!(rt, scene, camera; samples=4, cache=RenderCache()))
        rt = RenderTarget(_A2C_W, _A2C_H)
        draw!(rt)
        bands = _a2c_bands(rt.color)
        # Worst difference from three.js: 8-bit quantization of the browser
        # byte (64/255 against 1/4), below 1/255.
        @test maximum(abs.(bands .- _A2C_THREE_OPAQUE ./ 255)) < 1 / 255
        # Each band is uniform: coverage is decided per pixel, not per frame.
        @test all(k -> all(==(rt.color[10, k*16+6, 1]), rt.color[9:_A2C_H-8, (k*16+5):(k*16+12), 1]), 0:15)
    end
    tscene, tcamera = _a2c_scene(transparent=true)
    rt = RenderTarget(_A2C_W, _A2C_H)
    render_msaa!(rt, tscene, tcamera; samples=4)
    # The CPU blends white over black in linear light, three.js in the output
    # encoding; white over black gives coverage·alpha in both.
    @test maximum(abs.(_a2c_bands(rt.color) .- _A2C_THREE_TRANSPARENT ./ 255)) < 1 / 255
    # Without alpha_to_coverage the opaque bands are white.
    plain, _ = _a2c_scene(alpha_to_coverage=false)
    rt = RenderTarget(_A2C_W, _A2C_H)
    render_msaa!(rt, plain, camera; samples=4)
    @test all(==(1.0), _a2c_bands(rt.color))
    # Coverage of n = s² samples is min(n, floor(alpha·(n + 1))) for other
    # sample counts too.
    for samples in (9, 16)
        n = (isqrt(samples - 1) + 1)^2
        rt = RenderTarget(_A2C_W, _A2C_H)
        render_msaa!(rt, scene, camera; samples)
        expected = [min(n, floor(Int, (k + 0.5) / 16 * (n + 1))) / n for k in 0:15]
        @test _a2c_bands(rt.color) ≈ expected atol=1e-12
    end
    # An uncovered sample keeps its depth too: a band behind a half-covered
    # band shows through on the uncovered samples.
    back = Mesh(PlaneGeometry(width=Float64(_A2C_W), height=Float64(_A2C_H)),
                MeshBasicMaterial(color=Color3(0.0, 0.0, 1.0)))
    back.position = Vec3(_A2C_W / 2, _A2C_H / 2, -1.0)
    add!(scene, back)
    rt = RenderTarget(_A2C_W, _A2C_H)
    render_msaa!(rt, scene, camera; samples=4)
    # White bands over blue: red is the coverage, blue stays 1 (it would be
    # the coverage too if uncovered samples wrote depth and kept black).
    blue = [sum(rt.color[9:_A2C_H-8, (k*16+5):(k*16+12), 3]) / (8 * (_A2C_H - 16)) for k in 0:15]
    @test _a2c_bands(rt.color) ≈ [min(4, floor(Int, (k + 0.5) / 16 * 5)) / 4 for k in 0:15] atol=1e-12
    @test all(≈(1.0; atol=1e-12), blue)
end

@testset "alpha_to_coverage without multisampling draws as without it" begin
    # three.js {antialias: false}: all sixteen opaque bands resolve to 255.
    scene, camera = _a2c_scene()
    plain, _ = _a2c_scene(alpha_to_coverage=false)
    for draw! in (rt -> render!(rt, scene, camera), rt -> render!(rt, scene, camera; shading=:smooth),
                  rt -> render_pooled!(rt, scene, camera, RenderCache()),
                  rt -> render_tiled!(rt, scene, camera; tiles=2),
                  rt -> render_msaa!(rt, scene, camera; samples=1))
        rt = RenderTarget(_A2C_W, _A2C_H)
        draw!(rt)
        @test all(==(1.0), _a2c_bands(rt.color))
    end
    for transparent in (false, true)
        a, cam = _a2c_scene(; transparent)
        b, _ = _a2c_scene(; transparent, alpha_to_coverage=false)
        ra = RenderTarget(_A2C_W, _A2C_H); render!(ra, a, cam)
        rb = RenderTarget(_A2C_W, _A2C_H); render!(rb, b, cam)
        @test ra.color == rb.color
    end
    @test soft_render_scene(scene, camera, 32, 8) == soft_render_scene(plain, camera, 32, 8)
end

@testset "alpha_to_coverage raises where three.js forms fwidth or no mask applies" begin
    camera = OrthographicCamera(left=0.0, right=Float64(_A2C_W), top=Float64(_A2C_H), bottom=0.0, near=0.1, far=10.0)
    camera.position = Vec3(0.0, 0.0, 5.0)
    # alphatest_fragment.glsl.js / clipping_planes_fragment.glsl.js smoothstep
    # over fwidth under ALPHA_TO_COVERAGE.
    for (scene, _) in (_a2c_scene(alpha_test=0.25),
                       _a2c_scene(clipping_planes=[Plane(Vec3(1.0, 0.0, 0.0), 0.0)]))
        for draw! in (rt -> render!(rt, scene, camera), rt -> render_msaa!(rt, scene, camera),
                      rt -> render_pooled!(rt, scene, camera, RenderCache()),
                      rt -> render_tiled!(rt, scene, camera; tiles=2))
            @test_throws ArgumentError draw!(RenderTarget(_A2C_W, _A2C_H))
        end
        @test_throws ArgumentError soft_render_scene(scene, camera, 16, 4)
        @test_throws ArgumentError save_webgl_html(tempname() * ".html",
            [WebGLExportCase("a", "A", "", scene; camera=camera)]; chrome=false)
    end
    scene, _ = _a2c_scene()
    @test_throws ArgumentError render!(RenderTarget(_A2C_W, _A2C_H), scene, camera;
                                       clipping_planes=[Plane(Vec3(1.0, 0.0, 0.0), 0.0)])
    @test_throws ArgumentError save_webgl_html(tempname() * ".html",
        [WebGLExportCase("a", "A", "", scene; camera=camera,
                         clipping_planes=[Plane(Vec3(1.0, 0.0, 0.0), 0.0)])]; chrome=false)
    # glTF materials cannot carry it (GLTFExporter writes no alphaToCoverage).
    @test_throws ArgumentError save_glb(tempname() * ".glb", scene)
    # render_msaa! masks mesh samples only.
    geo = BufferGeometry(Float64[10, 10, 0, 200, 50, 0], Float64[], Float64[], Int[], 2, 0)
    for object in (LineObject(geo, LineBasicMaterial(alpha_to_coverage=true)),
                   PointsObject(geo, PointsMaterial(size=4.0, alpha_to_coverage=true)),
                   Sprite(SpriteMaterial(alpha_to_coverage=true)),
                   Mesh(PlaneGeometry(), MeshBasicMaterial(wireframe=true, alpha_to_coverage=true)))
        s = Scene(); add!(s, object)
        object isa Sprite && (object.position = Vec3(50.0, 30.0, 0.0); object.scale = Vec3(10.0, 10.0, 1.0))
        object isa Mesh && (object.position = Vec3(50.0, 30.0, 0.0); object.scale = Vec3(10.0, 10.0, 1.0))
        @test_throws ArgumentError render_msaa!(RenderTarget(_A2C_W, _A2C_H), s, camera)
        rt = RenderTarget(_A2C_W, _A2C_H)
        render!(rt, s, camera)
        @test any(!=(0.0), rt.color)
    end
end

function _a2c_shadow_scene(a2c::Bool)
    scene = Scene(background=Color3(0.5, 0.5, 0.5))
    # Slanted light: the shadow falls at x in [0.1, 1.1], beside the caster's
    # own image.
    light = DirectionalLight(position=Vec3(-3.0, 5.0, 0.0), intensity=1.0)
    light.cast_shadow = true
    add!(scene, light)
    # Flat shading takes the shadow per face: segment the floor.
    floor_mesh = Mesh(PlaneGeometry(width=4.0, height=4.0, width_segments=16, height_segments=16),
                      MeshLambertMaterial())
    floor_mesh.rotation = Euler(-pi / 2, 0.0, 0.0)
    floor_mesh.receive_shadow = true
    add!(scene, floor_mesh)
    # Map alpha 0.3 everywhere: above 0 (no alpha test without
    # alphaToCoverage) and below the shadow pass's 0.5 with it.
    data = zeros(2, 2, 4); data[:, :, 1:3] .= 1.0; data[:, :, 4] .= 0.3
    map = Texture(data; wrap_s=:clamp, wrap_t=:clamp, filter=:nearest, colorspace=:linear)
    caster = Mesh(PlaneGeometry(width=1.0, height=1.0),
                  MeshBasicMaterial(map=map, side=:double, alpha_to_coverage=a2c))
    caster.rotation = Euler(-pi / 2, 0.0, 0.0)
    caster.position = Vec3(0.0, 1.0, 0.0)
    caster.cast_shadow = true
    add!(scene, caster)
    camera = PerspectiveCamera(fov=pi / 3, aspect=1.0, near=0.1, far=100.0)
    camera.position = Vec3(0.0, 4.0, 0.01)
    look_at!(camera, Vec3(1.2, 0.0, 0.0))
    return scene, camera
end

@testset "alpha_to_coverage casts shadows through alphaTest 0.5 (WebGLShadowMap.js:493)" begin
    # The camera looks down at the floor; count the dark (shadowed) pixels.
    without, camera = _a2c_shadow_scene(false)
    with, _ = _a2c_shadow_scene(true)
    a = RenderTarget(48, 48); render!(a, without, camera; shadows=true)
    b = RenderTarget(48, 48); render!(b, with, camera; shadows=true)
    # Without it the map alpha 0.3 passes the (absent) alpha test and casts;
    # with it the depth material's alphaTest 0.5 discards the caster.
    @test count(<(0.05), a.color[:, :, 1]) > 20
    @test count(<(0.05), b.color[:, :, 1]) == 0
end

@testset "browser export enables SAMPLE_ALPHA_TO_COVERAGE per material" begin
    # Screenshot of this page (antialias on) in headless Chromium with
    # SwiftShader, bands as in _a2c_bands, against render_msaa! samples=4:
    # worst difference 0.0020 opaque (0.502 against 0.5) and 0.0020
    # transparent (0.4902 against 0.4922), below 1/255.
    scene, camera = _a2c_scene()
    path = tempname() * ".html"
    save_webgl_html(path, [WebGLExportCase("a", "A", "", scene; camera=camera)]; chrome=false)
    html = read(path, String)
    @test occursin("\"alphaToCoverage\":true", html)
    @test occursin("if(s.alphaToCoverage) gl.enable(gl.SAMPLE_ALPHA_TO_COVERAGE);", html)
    @test occursin("gl.polygonOffset(0,0); gl.disable(gl.SAMPLE_ALPHA_TO_COVERAGE); }", html)
    @test occursin("uShadowAlphaTest\",shadowA2c?0.5:", html)
    plain, _ = _a2c_scene(alpha_to_coverage=false)
    save_webgl_html(path, [WebGLExportCase("a", "A", "", plain; camera=camera)]; chrome=false)
    # (The viewer already names SAMPLE_ALPHA_TO_COVERAGE when it saves and
    # restores GL state, so look for the new code itself.)
    @test !occursin("\"alphaToCoverage\":true", read(path, String))
    # A page with other material state (dithering) but no alphaToCoverage
    # material keeps the viewer it had before: none of the new code, and each
    # anchor of the extra edits is in it once.
    dithered, _ = _a2c_scene(alpha_to_coverage=false, dithering=true)
    save_webgl_html(path, [WebGLExportCase("a", "A", "", dithered; camera=camera)]; chrome=false)
    page = read(path, String)
    @test occursin("uMatDither", page)
    @test !occursin("if(s.alphaToCoverage)", page) && !occursin("shadowA2c", page)
    @test !occursin("gl.polygonOffset(0,0); gl.disable(gl.SAMPLE_ALPHA_TO_COVERAGE); }", page)
    for (needle, replacement) in Diff3D._WEB_ALPHA_TO_COVERAGE_EXTRA_REWRITES
        @test count(needle, page) == 1
        @test occursin(replacement, html)
    end
end

@testset "an alphaTest track on an alpha_to_coverage material raises where it applies" begin
    scene = Scene()
    mesh = Mesh(PlaneGeometry(), MeshBasicMaterial(alpha_to_coverage=true))
    add!(scene, mesh)
    camera = PerspectiveCamera()
    clip = AnimationClip("cut", [NumberKeyframeTrack(mesh, "material.alphaTest", [0.0, 1.0], [0.0, 0.5])])
    @test_throws ArgumentError save_webgl_html(tempname() * ".html",
        [WebGLExportCase("a", "A", "", scene; camera=camera, animations=[clip])]; chrome=false)
    mixer = AnimationMixer(clip)
    mixer_set_time!(mixer, 0.5)
    @test mesh.material.alpha_test > 0
    @test_throws ArgumentError render!(RenderTarget(8, 8), scene, camera)
    # A track that keeps alpha_test at 0 exports.
    still = AnimationClip("still", [NumberKeyframeTrack(mesh, "material.opacity", [0.0, 1.0], [1.0, 0.5])])
    mesh.material = MeshBasicMaterial(alpha_to_coverage=true)
    path = tempname() * ".html"
    save_webgl_html(path, [WebGLExportCase("a", "A", "", scene; camera=camera, animations=[still])]; chrome=false)
    @test isfile(path)
end
