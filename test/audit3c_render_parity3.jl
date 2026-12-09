using Test, Diff3D

# ---------------------------------------------------------------------------
# alphaToCoverage (MaterialState.alpha_to_coverage)
# ---------------------------------------------------------------------------

# three.js r186 in headless Chromium (SwiftShader), WebGLRenderer
# {antialias: true} (4 samples): white MeshBasicMaterial({alphaToCoverage:
# true}) bands on black under an orthographic camera, one band per alpha, the
# alpha given by `opacity` (upper row) or by a 1x1 map texel round(255·alpha)
# (lower row, opacity 1). Values are the resolved red byte, constant over each
# band. Opaque bands resolve to coverage/4 = min(4, floor(5·alpha))/4; a blue
# plane behind them stays 255 in blue on every band (uncovered samples keep
# its colour and depth); transparent bands resolve to coverage/4 · alpha.
# With {antialias: false} every opaque band is 255 (no sample buffers, no mask).
const _A2C_ALPHAS = [0.0, 0.05, 0.19, 0.21, 0.3, 0.39, 0.41, 0.5, 0.59, 0.61,
                     0.7, 0.79, 0.81, 0.9, 0.99, 1.0, 0.15, 0.45, 0.65, 0.85]
const _A2C_THREE_OPAQUE = [0, 0, 0, 64, 64, 64, 128, 128, 128, 191,
                           191, 191, 255, 255, 255, 255, 0, 128, 191, 255]
const _A2C_THREE_TRANSPARENT_OPACITY = [0, 0, 0, 14, 19, 25, 53, 64, 75, 117,
                                        134, 151, 207, 229, 252, 255, 0, 58, 124, 217]
const _A2C_THREE_TRANSPARENT_MAP = [0, 0, 0, 14, 19, 25, 53, 64, 75, 117,
                                    134, 151, 207, 230, 252, 255, 0, 58, 124, 217]

# The bands as above, 2x2 pixels each: row 1 (top) opacity, row 2 map alpha.
const _A2C_N = length(_A2C_ALPHAS)
const _A2C_W, _A2C_H = 2 * _A2C_N, 4
function _a2c_scene(; transparent=false, behind=false, extra...)
    scene = Scene(); scene.background = Color3(0.0, 0.0, 0.0)
    for (k, a) in enumerate(_A2C_ALPHAS)
        top = Mesh(PlaneGeometry(width=2.0, height=2.0),
                   MeshBasicMaterial(; opacity=a, transparent, alpha_to_coverage=true, extra...))
        top.position = Vec3(2k - 1.0, 3.0, 0.0)
        add!(scene, top)
        texel = ones(1, 1, 4); texel[1, 1, 4] = round(255a) / 255
        bottom = Mesh(PlaneGeometry(width=2.0, height=2.0),
                      MeshBasicMaterial(; map=Texture(texel; filter=:nearest, colorspace=:linear),
                                        transparent, alpha_to_coverage=true, extra...))
        bottom.position = Vec3(2k - 1.0, 1.0, 0.0)
        add!(scene, bottom)
    end
    if behind
        back = Mesh(PlaneGeometry(width=Float64(_A2C_W), height=Float64(_A2C_H)),
                    MeshBasicMaterial(color=Color3(0.0, 0.0, 1.0)))
        back.position = Vec3(_A2C_W / 2, _A2C_H / 2, -1.0)
        add!(scene, back)
    end
    return scene
end
function _a2c_camera()
    camera = OrthographicCamera(left=0.0, right=Float64(_A2C_W), top=Float64(_A2C_H),
                                bottom=0.0, near=0.1, far=10.0)
    camera.position = Vec3(0.0, 0.0, 5.0)
    return camera
end
# Per band: the 2x2 pixels of `rows` in channel `ch` (all equal when the
# coverage is decided per pixel), as bytes.
_a2c_band_pixels(img, rows, ch) = [255 .* vec(img[rows, (2k-1):(2k), ch]) for k in 1:_A2C_N]
_a2c_worst(img, rows, ch, expected) =
    maximum(maximum(abs.(p .- e)) for (p, e) in zip(_a2c_band_pixels(img, rows, ch), expected))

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
        @test_throws ArgumentError M(alpha_to_coverage=1)
    end
    m = MeshBasicMaterial(alpha_to_coverage=true, name="leaf")
    @test material_state(m).name == "leaf" && material_state(m).alpha_to_coverage
end

# Must run before any alpha_to_coverage frame in this process: the kernels take
# the coverage path only in their `Val(true)` variants, entered through an
# inference barrier, so frames without the flag compile none of it and keep the
# first-call compile time they had before the field existed.
@testset "frames without alpha_to_coverage compile none of its code" begin
    plain = _a2c_scene(alpha_to_coverage=false, behind=true)
    rt = RenderTarget(_A2C_W, _A2C_H)
    render_msaa!(rt, plain, _a2c_camera(); samples=4)
    @test all(==(1.0), rt.color[:, :, 1])    # no mask: every band white
    # (Methods with concrete signatures, such as `_coverage_on(::Val{true}, _)`,
    # get a MethodInstance when the package loads, so they cannot tell.)
    for f in (Diff3D._coverage_keep, Diff3D._check_alpha_to_coverage)
        @test all(mi -> mi === nothing, Base.specializations(only(methods(f))))
    end
end

@testset "render_msaa! masks samples by fragment alpha (three.js r186 MSAA)" begin
    camera = _a2c_camera()
    scene = _a2c_scene(behind=true)
    for kw in ((;), (; shading=:smooth), (; cache=RenderCache()))
        rt = RenderTarget(_A2C_W, _A2C_H)
        render_msaa!(rt, scene, camera; samples=4, kw...)
        # Worst difference from three.js: 8-bit quantization (64 against
        # 63.75), so at most 1 byte, on both rows.
        @test _a2c_worst(rt.color, 1:2, 1, _A2C_THREE_OPAQUE) <= 1
        @test _a2c_worst(rt.color, 3:4, 1, _A2C_THREE_OPAQUE) <= 1
        # The blue plane behind shows through the uncovered samples: blue is 1
        # on every band (it would be the coverage if they wrote depth).
        @test all(==(1.0), rt.color[:, :, 3])
    end
    rt = RenderTarget(_A2C_W, _A2C_H)
    render_msaa!(rt, _a2c_scene(transparent=true), camera; samples=4)
    # White over black: coverage·alpha in the CPU's linear blend and in
    # three.js's encoded one alike.
    @test _a2c_worst(rt.color, 1:2, 1, _A2C_THREE_TRANSPARENT_OPACITY) <= 1
    @test _a2c_worst(rt.color, 3:4, 1, _A2C_THREE_TRANSPARENT_MAP) <= 1
    # Coverage of the n = s² samples is min(n, floor(alpha·(n + 1))) for other
    # sample counts too (SwiftShader offers only 4x; this extends its rule).
    for samples in (9, 16)
        n = (isqrt(samples - 1) + 1)^2
        rt = RenderTarget(_A2C_W, _A2C_H)
        render_msaa!(rt, scene, camera; samples)
        expected = [fill(255 * min(n, floor(Int, a * (n + 1))) / n, 4) for a in _A2C_ALPHAS]
        @test _a2c_worst(rt.color, 1:2, 1, expected) < 1e-9
    end
    # render_aa's supersampled frame masks as render_msaa! with samples = ss².
    rt = RenderTarget(_A2C_W, _A2C_H)
    render_msaa!(rt, scene, camera; samples=4)
    @test render_aa(scene, camera, _A2C_W, _A2C_H; ss=2) == rt.color
    # An InstancedMesh is masked as well, flat and smooth.
    half = InstancedMesh(PlaneGeometry(width=Float64(_A2C_W), height=Float64(_A2C_H)),
                         MeshBasicMaterial(opacity=0.5, alpha_to_coverage=true),
                         [Diff3D.mat4_translation(_A2C_W / 2, _A2C_H / 2, 0.0)])
    instanced = Scene(); instanced.background = Color3(0.0, 0.0, 0.0); add!(instanced, half)
    for shading in (:flat, :smooth)
        rt = RenderTarget(_A2C_W, _A2C_H)
        render_msaa!(rt, instanced, camera; samples=4, shading)
        @test all(==(0.5), rt.color[:, :, 1])    # floor(0.5·5) = 2 of 4 samples
    end
end

@testset "alpha_to_coverage without multisampling draws as without it" begin
    # three.js {antialias: false}: every opaque band resolves to 255.
    camera = _a2c_camera()
    for transparent in (false, true)
        scene = _a2c_scene(; transparent)
        plain = _a2c_scene(; transparent, alpha_to_coverage=false)
        for draw! in ((rt, s) -> render!(rt, s, camera),
                      (rt, s) -> render!(rt, s, camera; shading=:smooth),
                      (rt, s) -> render_pooled!(rt, s, camera, RenderCache()),
                      (rt, s) -> render_tiled!(rt, s, camera; tiles=2),
                      (rt, s) -> render_msaa!(rt, s, camera; samples=1))
            a = RenderTarget(_A2C_W, _A2C_H); draw!(a, scene)
            b = RenderTarget(_A2C_W, _A2C_H); draw!(b, plain)
            @test a.color == b.color
            transparent || @test all(==(1.0), a.color[:, :, 1])
        end
        # soft_render_scene draws opaque faces only (it raises for blending).
        transparent ||
            @test soft_render_scene(scene, camera, 8, 4) == soft_render_scene(plain, camera, 8, 4)
    end
end

@testset "alpha_to_coverage raises where three.js forms fwidth or no mask applies" begin
    camera = _a2c_camera()
    # alphatest_fragment.glsl.js / clipping_planes_fragment.glsl.js smoothstep
    # over fwidth under ALPHA_TO_COVERAGE.
    for scene in (_a2c_scene(alpha_test=0.25),
                  _a2c_scene(clipping_planes=[Plane(Vec3(1.0, 0.0, 0.0), 0.0)]))
        for draw! in (rt -> render!(rt, scene, camera), rt -> render_msaa!(rt, scene, camera),
                      rt -> render_pooled!(rt, scene, camera, RenderCache()),
                      rt -> render_tiled!(rt, scene, camera; tiles=2))
            @test_throws ArgumentError draw!(RenderTarget(_A2C_W, _A2C_H))
        end
        @test_throws ArgumentError soft_render_scene(scene, camera, 8, 4)
        @test_throws ArgumentError save_webgl_html(tempname() * ".html",
            [WebGLExportCase("a", "A", "", scene; camera=camera)]; chrome=false)
    end
    scene = _a2c_scene()
    @test_throws ArgumentError render!(RenderTarget(_A2C_W, _A2C_H), scene, camera;
                                       clipping_planes=[Plane(Vec3(1.0, 0.0, 0.0), 0.0)])
    @test_throws ArgumentError save_webgl_html(tempname() * ".html",
        [WebGLExportCase("a", "A", "", scene; camera=camera,
                         clipping_planes=[Plane(Vec3(1.0, 0.0, 0.0), 0.0)])]; chrome=false)
    # glTF materials cannot carry it (GLTFExporter writes no alphaToCoverage).
    @test_throws ArgumentError save_glb(tempname() * ".glb", scene)
    # render_msaa! masks mesh samples only.
    geo = BufferGeometry(Float64[2, 1, 0, 30, 3, 0], Float64[], Float64[], Int[], 2, 0)
    for object in (LineObject(geo, LineBasicMaterial(alpha_to_coverage=true)),
                   PointsObject(geo, PointsMaterial(size=2.0, alpha_to_coverage=true)),
                   Sprite(SpriteMaterial(alpha_to_coverage=true)),
                   Mesh(PlaneGeometry(), MeshBasicMaterial(wireframe=true, alpha_to_coverage=true)))
        s = Scene(); add!(s, object)
        object isa Union{Sprite,Mesh} &&
            (object.position = Vec3(20.0, 2.0, 0.0); object.scale = Vec3(3.0, 3.0, 1.0))
        @test_throws ArgumentError render_msaa!(RenderTarget(_A2C_W, _A2C_H), s, camera)
        rt = RenderTarget(_A2C_W, _A2C_H)
        render!(rt, s, camera)
        @test any(!=(0.0), rt.color)
    end
end

@testset "alpha_to_coverage casts shadows through alphaTest 0.5 (WebGLShadowMap.js:493)" begin
    function shadow_at_floor(a2c::Bool)
        scene = Scene()
        light = DirectionalLight(position=Vec3(0.0, 5.0, 0.0), intensity=1.0)
        light.cast_shadow = true
        add!(scene, light)
        # Map alpha 0.3 everywhere: no alpha test without alphaToCoverage (the
        # caster casts), below the shadow pass's 0.5 with it (it does not).
        data = zeros(2, 2, 4); data[:, :, 1:3] .= 1.0; data[:, :, 4] .= 0.3
        map = Texture(data; wrap_s=:clamp, wrap_t=:clamp, filter=:nearest, colorspace=:linear)
        caster = Mesh(PlaneGeometry(width=1.0, height=1.0),
                      MeshBasicMaterial(map=map, side=:double, alpha_to_coverage=a2c))
        caster.rotation = Euler(-pi / 2, 0.0, 0.0)
        caster.position = Vec3(0.0, 1.0, 0.0)
        caster.cast_shadow = true
        add!(scene, caster)
        # A floor that receives only, so the light's frustum reaches y = 0.
        floor_mesh = Mesh(PlaneGeometry(width=4.0, height=4.0), MeshBasicMaterial())
        floor_mesh.rotation = Euler(-pi / 2, 0.0, 0.0)
        add!(scene, floor_mesh)
        sm = compute_shadow_map(scene, light; resolution=32)
        return shadow_visibility(sm, Vec3(0.1, 0.0, 0.1))
    end
    @test shadow_at_floor(false) == 0.0
    @test shadow_at_floor(true) == 1.0
end

@testset "browser export enables SAMPLE_ALPHA_TO_COVERAGE per material" begin
    # Screenshots of these pages in headless Chromium (SwiftShader, the
    # viewer's antialiased context) against the three.js bytes above: worst
    # difference 0 bytes opaque (also with the blue plane behind) and 1 byte
    # transparent.
    camera = _a2c_camera()
    path = tempname() * ".html"
    save_webgl_html(path, [WebGLExportCase("a", "A", "", _a2c_scene(behind=true); camera=camera)];
                    chrome=false)
    html = read(path, String)
    @test occursin("\"alphaToCoverage\":true", html)
    @test occursin("if(s.alphaToCoverage) gl.enable(gl.SAMPLE_ALPHA_TO_COVERAGE);", html)
    @test occursin("gl.polygonOffset(0,0); gl.disable(gl.SAMPLE_ALPHA_TO_COVERAGE); }", html)
    @test occursin("uShadowAlphaTest\",shadowA2c?0.5:", html)
    save_webgl_html(path, [WebGLExportCase("a", "A", "", _a2c_scene(alpha_to_coverage=false);
                                           camera=camera)]; chrome=false)
    # (The viewer already names SAMPLE_ALPHA_TO_COVERAGE when it saves and
    # restores GL state, so look for the new code itself.)
    @test !occursin("\"alphaToCoverage\":true", read(path, String))
    # A page with other material state (dithering) but no alphaToCoverage
    # material keeps the viewer it had before: none of the new code, and each
    # anchor of the extra edits is in it once.
    save_webgl_html(path, [WebGLExportCase("a", "A", "",
                                           _a2c_scene(alpha_to_coverage=false, dithering=true);
                                           camera=camera)]; chrome=false)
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
