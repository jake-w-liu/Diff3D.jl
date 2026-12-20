using Test, Diff3D

# Material state and maps (three.js r186, 0.186.0). Pixel oracles come from
# three.js r186 rendered by headless Chromium (WebGLRenderer, antialias off,
# 64x64 canvas, default sRGB output, no tone mapping unless stated) and read
# back from the page screenshot; each expectation cites the three.js source it
# exercises.

const _MS_RED = Color3(1.0, 0.0, 0.0)
const _MS_GREEN = Color3(0.0, 1.0, 0.0)
const _MS_WHITE = Color3(1.0, 1.0, 1.0)

function _ms_quad!(scene, w, h, color; pos=(0.0, 0.0, 0.0), order=0.0, rot=0.0, kw...)
    mesh = Mesh(PlaneGeometry(width=w, height=h), MeshBasicMaterial(; color=color, kw...))
    mesh.position = Vec3(pos...)
    mesh.render_order = order
    rot != 0 && (mesh.rotation = Euler(0.0, rot, 0.0))
    add!(scene, mesh)
    return mesh
end

function _ms_camera()
    camera = PerspectiveCamera(fov=pi / 4, aspect=1.0, near=0.1, far=100.0)
    camera.position = Vec3(0.0, 0.0, 3.0)
    return camera
end

_ms_srgb8(x) = round(Int, 255 * linear_to_srgb(clamp(x, 0.0, 1.0)))
_ms_pixel(rt, r, c) = Tuple(_ms_srgb8(rt.color[r, c, k]) for k in 1:3)

# The scenes of the three.js oracle page, by case name.
function _ms_scene(name)
    scene = Scene(background=Color3(0.0, 0.0, 0.0))
    if name == "depthfunc"
        _ms_quad!(scene, 1.0, 1.0, _MS_RED; pos=(-0.2, 0.0, 0.0))
        _ms_quad!(scene, 1.0, 1.0, _MS_GREEN; pos=(0.2, 0.0, -0.5), order=1.0,
                  depth_func=:greater)
    elseif name == "colorwrite"
        _ms_quad!(scene, 1.0, 1.0, _MS_WHITE; pos=(-0.3, 0.0, 0.5), color_write=false)
        _ms_quad!(scene, 1.0, 1.0, _MS_RED; order=1.0)
    elseif name == "offset_less"
        _ms_quad!(scene, 1.0, 1.0, _MS_RED)
        _ms_quad!(scene, 1.0, 1.0, _MS_GREEN; order=1.0, depth_func=:less)
    elseif name == "offset_pull"
        _ms_quad!(scene, 1.0, 1.0, _MS_RED)
        _ms_quad!(scene, 1.0, 1.0, _MS_GREEN; order=1.0, depth_func=:less,
                  polygon_offset=true, polygon_offset_factor=-1.0,
                  polygon_offset_units=-1.0)
    elseif name == "offset_push"
        _ms_quad!(scene, 1.0, 1.0, _MS_RED)
        _ms_quad!(scene, 1.0, 1.0, _MS_GREEN; order=1.0, polygon_offset=true,
                  polygon_offset_factor=1.0, polygon_offset_units=1.0)
    elseif name == "offset_tilt"
        _ms_quad!(scene, 1.5, 1.5, _MS_RED; rot=1.0)
        _ms_quad!(scene, 1.5, 1.5, _MS_GREEN; rot=1.0, order=1.0, depth_func=:less,
                  polygon_offset=true, polygon_offset_factor=-2.0)
    elseif name == "fog"
        scene.fog = Fog(_MS_RED, 1.0, 5.0)
        _ms_quad!(scene, 0.8, 0.8, _MS_WHITE; pos=(-0.5, 0.0, 0.0))
        _ms_quad!(scene, 0.8, 0.8, _MS_WHITE; pos=(0.5, 0.0, 0.0), fog=false)
    elseif name == "clipint"
        _ms_quad!(scene, 2.0, 2.0, _MS_WHITE;
                  clipping_planes=[Plane(Vec3(1.0, 0.0, 0.0), 0.0),
                                   Plane(Vec3(0.0, 1.0, 0.0), 0.0)],
                  clip_intersection=true)
    elseif name == "visible"
        _ms_quad!(scene, 1.0, 1.0, _MS_RED; pos=(-0.3, 0.0, 0.0), visible=false)
        _ms_quad!(scene, 1.0, 1.0, _MS_GREEN; pos=(0.3, 0.0, 0.0))
    else
        error("unknown case $name")
    end
    return scene
end


# Sample pixels (row, column) of the 64x64 three.js r186 screenshots and their
# sRGB bytes.
const _MS_ORACLES = [
    # WebGLState.js:769 depthBuffer.setFunc(material.depthFunc); GreaterDepth
    # passes only behind the red quad (the cleared depth 1 is never greater).
    ("depthfunc", [((32, 20), (255, 0, 0)), ((32, 32), (0, 255, 0)), ((32, 44), (0, 0, 0))]),
    # WebGLState.js:772 colorBuffer.setMask(material.colorWrite): the hidden
    # white quad still writes depth and hides the red one behind it.
    ("colorwrite", [((32, 12), (0, 0, 0)), ((32, 30), (0, 0, 0)), ((32, 42), (255, 0, 0))]),
    # WebGLState.js:784 setPolygonOffset: a coplanar LessDepth quad fails,
    # passes when pulled forward by factor/units -1 and fails when pushed back.
    ("offset_less", [((32, 32), (255, 0, 0))]),
    ("offset_pull", [((32, 32), (0, 255, 0))]),
    ("offset_push", [((32, 32), (255, 0, 0))]),
    # The slope term alone (factor -2, units 0) on a quad turned 1 rad.
    ("offset_tilt", [((32, 32), (0, 255, 0)), ((32, 28), (0, 255, 0)),
                     ((32, 36), (0, 255, 0)), ((20, 32), (0, 255, 0))]),
    # MeshBasicMaterial.js:231 fog; WebGLPrograms.js:316 useFog. Only the
    # fog=false quad is compared: three.js mixes the fog in the output colour
    # space (meshbasic.glsl.js:110-111), the CPU renderers in linear colour.
    ("fog", [((32, 46), (255, 255, 255))]),
    # WebGLClipping.js:101 numIntersection; clipping_planes_fragment.glsl.js:58-71
    # discards only outside both planes (the lower-left quadrant).
    ("clipint", [((20, 20), (255, 255, 255)), ((44, 20), (0, 0, 0)),
                 ((44, 44), (255, 255, 255)), ((20, 44), (255, 255, 255))]),
    # WebGLRenderer.js:1956 draws a mesh only when material.visible.
    ("visible", [((32, 20), (0, 0, 0)), ((32, 40), (0, 255, 0))]),
]

@testset "MaterialState fragment operations match three.js r186" begin
    camera = _ms_camera()
    for (name, samples) in _MS_ORACLES, shading in (:flat, :smooth)
        rt = RenderTarget(64, 64)
        render!(rt, _ms_scene(name), camera; shading=shading)
        for (pixel, expected) in samples
            got = _ms_pixel(rt, pixel...)
            @test all(abs.(got .- expected) .<= 1) || (name, shading, pixel, got, expected)
        end
    end
    # The fogged quad keeps the scene fog.
    rt = RenderTarget(64, 64)
    render!(rt, _ms_scene("fog"), camera)
    @test _ms_pixel(rt, 32, 18)[1] == 255 && _ms_pixel(rt, 32, 18)[2] < 255
end

@testset "Stencil state validates and survives material copies" begin
    for constructor in (MeshBasicMaterial, MeshLambertMaterial, MeshPhongMaterial,
                        MeshToonMaterial, MeshMatcapMaterial, MeshNormalMaterial,
                        MeshDepthMaterial, MeshDistanceMaterial, MeshStandardMaterial,
                        MeshPhysicalMaterial, LineBasicMaterial, LineDashedMaterial,
                        PointsMaterial, SpriteMaterial, ShadowMaterial, ShaderMaterial)
        material = constructor(stencil_write=true, stencil_ref=0xbd,
                               stencil_func=:greater, stencil_z_pass=:replace)
        state = material_state(material)
        @test state.stencil_write && state.stencil_ref === 0xbd
        @test state.stencil_func === :greater && state.stencil_z_pass === :replace
        @test material_state(constructor()).stencil_write === false
    end
    material = MeshBasicMaterial(stencil_ref=3, stencil_write=true)
    @test material_state(clone(material)) == material_state(material)
    @test hash(material_state(clone(material))) == hash(material_state(material))
    @test_throws ArgumentError MaterialState(stencil_write=1)
    @test_throws ArgumentError MaterialState(stencil_ref=-1)
    @test_throws ArgumentError MaterialState(stencil_write_mask=256)
    @test_throws ArgumentError MaterialState(stencil_func_mask=true)
    @test_throws ArgumentError MaterialState(stencil_func=:bad)
    @test_throws ArgumentError MaterialState(stencil_z_fail=:bad)
end

@testset "CPU stencil masking, clear, and fragment-test order" begin
    camera = OrthographicCamera(left=-1., right=1., bottom=-1., top=1.)
    scene = Scene()
    _ms_quad!(scene, 1., 2., _MS_RED; pos=(-0.5, 0., 0.), depth_write=false,
              color_write=false, stencil_write=true, stencil_ref=0xb5,
              stencil_write_mask=0x0f, stencil_z_pass=:replace)
    _ms_quad!(scene, 2., 2., _MS_GREEN; order=1, stencil_write=true,
              stencil_func=:equal, stencil_ref=0xa5, stencil_func_mask=0x0f)
    W = H = 40
    left = (16, 7)
    right = (16, 34)
    cache = RenderCache()
    tiled = [RenderCache() for _ in 1:Threads.nthreads()]
    for draw! in (rt -> render!(rt, scene, camera; threaded=false),
                  rt -> render!(rt, scene, camera; shading=:smooth, cache),
                  rt -> render_pooled!(rt, scene, camera, cache),
                  rt -> render_tiled!(rt, scene, camera; tiles=4, cache=tiled),
                  rt -> render_msaa!(rt, scene, camera; cache))
        rt = RenderTarget(W, H; stencil=true)
        fill!(rt.stencil, 0xff)
        draw!(rt)
        @test _ms_pixel(rt, left...) == (0, 255, 0)
        @test _ms_pixel(rt, right...) == (0, 0, 0)
        @test rt.stencil[left...] == 0x05
        @test rt.stencil[right...] == 0x00
    end
    @test_throws ArgumentError render!(RenderTarget(W, H), scene, camera)
    @test_throws ArgumentError render_tiled!(RenderTarget(W, H), scene, camera; tiles=4)
    @test_throws ArgumentError soft_render_scene(scene, camera, 8, 8)
    aa = render_aa(scene, camera, W, H; stencil=true)
    @test aa[left..., 2] == 1.0

    rt = RenderTarget(W, H; stencil=true)
    fill!(rt.stencil, 0xfe)
    render!(rt, scene, camera; scissor_test=true, scissor=(0, 0, W ÷ 2, H))
    @test rt.stencil[left...] == 0x05
    @test rt.stencil[right...] == 0xfe
    clear!(rt, _MS_WHITE)
    @test all(iszero, rt.stencil)

    failures = Scene()
    _ms_quad!(failures, 2., 2., _MS_RED)
    _ms_quad!(failures, 2., 2., _MS_WHITE; pos=(0., 0., -1.), order=1,
              stencil_write=true, stencil_ref=7, stencil_z_fail=:replace,
              clipping_planes=[Plane(Vec3(-1., 0., 0.), 0.0)])
    _ms_quad!(failures, 2., 2., _MS_WHITE; order=2, stencil_write=true,
              stencil_func=:never, stencil_ref=9, stencil_fail=:replace,
              clipping_planes=[Plane(Vec3(1., 0., 0.), 0.0)])
    for shading in (:flat, :smooth)
        render!(rt, failures, camera; shading)
        @test _ms_pixel(rt, left...) == _ms_pixel(rt, right...) == (255, 0, 0)
        @test rt.stencil[left...] == 7
        @test rt.stencil[right...] == 9
    end

    multisampled = Scene()
    _ms_quad!(multisampled, 2., 2., _MS_RED; opacity=0.5, alpha_to_coverage=true,
              color_write=false, depth_write=false, stencil_write=true,
              stencil_ref=1, stencil_z_pass=:replace)
    _ms_quad!(multisampled, 2., 2., _MS_GREEN; order=1, stencil_write=true,
              stencil_func=:equal, stencil_ref=1)
    for shading in (:flat, :smooth)
        render_msaa!(rt, multisampled, camera; shading, cache)
        @test rt.color[left..., 2] == 0.5
        @test rt.stencil[left...] == 0x01
    end
end

@testset "Stencil sample operations use eight-bit saturation and wrap" begin
    rt = RenderTarget(1, 1; stencil=true)
    for (operation, initial, expected) in
            ((:keep, 0xff, 0xff), (:zero, 0xff, 0x00), (:replace, 0xff, 0x19),
             (:invert, 0x0f, 0xf0), (:increment, 0x80, 0x81), (:increment, 0xff, 0xff),
             (:decrement, 0x80, 0x7f), (:decrement, 0x00, 0x00),
             (:increment_wrap, 0xff, 0x00), (:decrement_wrap, 0x00, 0xff))
        state = MaterialState(stencil_write=true, stencil_ref=0x19, stencil_z_pass=operation)
        ops = Diff3D._material_fragment_ops(state)
        rt.stencil[1, 1] = initial
        @test Diff3D._fragment_passes!(rt, ops, true, 1, 1)
        @test rt.stencil[1, 1] === expected
    end
    for (comparison, pass) in ((:less, true), (:greater, false))
        state = MaterialState(stencil_write=true, stencil_ref=0x13,
                              stencil_func=comparison, stencil_func_mask=0x0f)
        rt.stencil[1, 1] = 0x05
        @test Diff3D._fragment_passes!(rt, Diff3D._material_fragment_ops(state),
                                      true, 1, 1) == pass
    end
    sample_depth = [0.5 0.2; -0.5 Inf]
    sample_stencil = UInt8[1 2; 3 4]
    Diff3D._resolve_min_depth!(rt.depth, sample_depth, 2, rt.stencil, sample_stencil)
    @test rt.depth[1, 1] == -0.5
    @test rt.stencil[1, 1] == 0x03
end

@testset "MaterialState on render_pooled!, render_tiled! and render_msaa!" begin
    camera = _ms_camera()
    for name in ("depthfunc", "colorwrite", "offset_pull", "offset_push", "offset_tilt",
                 "fog", "visible")
        scene = _ms_scene(name)
        reference = RenderTarget(48, 48)
        render!(reference, scene, camera)
        pooled = RenderTarget(48, 48)
        render_pooled!(pooled, scene, camera, RenderCache())
        @test pooled.color == reference.color
        @test pooled.depth == reference.depth
        for cache in (nothing, [RenderCache() for _ in 1:max(Threads.nthreads(), 1)])
            tiled = RenderTarget(48, 48)
            render_tiled!(tiled, scene, camera; tiles=4, cache=cache)
            @test tiled.color == reference.color
        end
    end
    msaa = RenderTarget(64, 64)
    render_msaa!(msaa, _ms_scene("depthfunc"), camera; samples=4)
    @test _ms_pixel(msaa, 32, 32) == (0, 255, 0)
    # A supersampled frame resolves to the canvas the browser draws, so the
    # dither hash takes the output pixel's gl_FragCoord and the polygon-offset
    # slope is per output pixel (GL ES 3.0 §3.6.5 on the multisampled canvas):
    # in a covered interior every sample matches render!. The grey sits on an
    # 8-bit rounding boundary, so the resolve's floating-point average may flip
    # a rare pixel by one level; a per-sample dither would disagree on about
    # half of them.
    grey = srgb_to_linear(0.5)
    dither_scene = Scene(background=Color3(0.0, 0.0, 0.0))
    _ms_quad!(dither_scene, 3.0, 3.0, Color3(grey, grey, grey); dithering=true)
    single = RenderTarget(32, 32)
    render!(single, dither_scene, camera)
    reference = [_ms_pixel(single, r, c) for r in 1:32, c in 1:32]
    function agrees(pixels)
        all(i -> all(abs.(pixels[i] .- reference[i]) .<= 1), eachindex(pixels)) &&
            count(i -> pixels[i] == reference[i], eachindex(pixels)) >= 1000
    end
    for (samples, cache) in ((4, nothing), (9, RenderCache()))
        rt = RenderTarget(32, 32)
        render_msaa!(rt, dither_scene, camera; samples=samples, cache=cache)
        @test agrees([_ms_pixel(rt, r, c) for r in 1:32, c in 1:32])
    end
    aa = Diff3D.render_aa(dither_scene, camera, 32, 32; ss=3)
    @test agrees([Tuple(_ms_srgb8(aa[r, c, k]) for k in 1:3) for r in 1:32, c in 1:32])
    tilt = RenderTarget(64, 64)
    render_msaa!(tilt, _ms_scene("offset_tilt"), camera; samples=4)
    for (pixel, expected) in _MS_ORACLES[findfirst(o -> o[1] == "offset_tilt", _MS_ORACLES)][2]
        @test _ms_pixel(tilt, pixel...) == expected
    end
    # Pooled and tiled clip by the intersection of a material's planes
    # (clipping_planes_fragment.glsl.js:58-71), like render!.
    clip_reference = RenderTarget(48, 48)
    render!(clip_reference, _ms_scene("clipint"), camera)
    pooled = RenderTarget(48, 48)
    render_pooled!(pooled, _ms_scene("clipint"), camera, RenderCache())
    @test pooled.color == clip_reference.color
    for tiles in (1, 3, 4), cache in (nothing, [RenderCache() for _ in 1:max(Threads.nthreads(), 1)])
        tiled = RenderTarget(48, 48)
        render_tiled!(tiled, _ms_scene("clipint"), camera; tiles=tiles, cache=cache)
        @test tiled.color == clip_reference.color
    end
    # soft_render_scene has no depth buffer, colour mask or dithering.
    for kw in ((depth_func=:greater,), (polygon_offset=true,), (color_write=false,),
               (dithering=true,))
        scene = Scene()
        _ms_quad!(scene, 1.0, 1.0, _MS_WHITE; kw...)
        @test_throws ArgumentError soft_render_scene(scene, camera, 8, 8)
    end
    # ... but it clips by the intersection of the planes: only the lower-left
    # quadrant is discarded.
    soft = soft_render_scene(_ms_scene("clipint"), camera, 64, 64; sigma=1e-4)
    for (pixel, expected) in _MS_ORACLES[findfirst(o -> o[1] == "clipint", _MS_ORACLES)][2]
        @test (soft[pixel..., 1] > 0.25) == (expected[1] > 128)
    end
    hard = RenderTarget(64, 64)
    render!(hard, _ms_scene("clipint"), camera)
    @test count(i -> (soft[i] > 0.25) != (hard.color[i] > 0.5), eachindex(hard.color)) == 0
    # An invisible material draws nothing in the soft renderer either.
    hidden = Scene()
    _ms_quad!(hidden, 1.0, 1.0, _MS_WHITE; visible=false)
    @test all(iszero, soft_render_scene(hidden, camera, 8, 8))
end

@testset "dithering follows dithering_pars_fragment.glsl.js" begin
    # A grey whose sRGB value is 127.5: the dither shift
    # mix(2s, -2s, rand(gl_FragCoord.xy)), s = (0.25, -0.25, 0.25)/255
    # (dithering_pars_fragment.glsl.js:7-13, common.glsl.js:24-30), rounds every
    # pixel to (128, 127, 128) or (127, 128, 127). three.js r186 in Chromium:
    # 2098 and 1984 of the 4096 pixels, and 14 at (128, 128, 128). The GLSL
    # sin precision is implementation defined, so which pixel takes which value
    # depends on the GPU; the CPU evaluates the formula in Float32.
    grey = srgb_to_linear(0.5)
    scene = Scene(background=Color3(0.0, 0.0, 0.0))
    _ms_quad!(scene, 3.0, 3.0, Color3(grey, grey, grey); dithering=true)
    rt = RenderTarget(64, 64)
    render!(rt, scene, _ms_camera())
    pixels = [_ms_pixel(rt, r, c) for r in 1:64, c in 1:64]
    @test all(p -> p in ((128, 127, 128), (127, 128, 127), (128, 128, 128)), pixels)
    high = count(==((128, 127, 128)), pixels)
    @test 1800 <= high <= 2300
    # The Float32 evaluation at gl_FragCoord = (column - 0.5, 64 - row + 0.5).
    for (pixel, expected) in (((1, 1), (127, 128, 127)), ((1, 2), (128, 127, 128)),
                              ((1, 3), (128, 127, 128)), ((32, 32), (127, 128, 127)),
                              ((64, 64), (128, 127, 128)), ((10, 50), (127, 128, 127)),
                              ((50, 10), (127, 128, 127)))
        @test pixels[pixel...] == expected
    end
    plain = Scene(background=Color3(0.0, 0.0, 0.0))
    _ms_quad!(plain, 3.0, 3.0, Color3(grey, grey, grey))
    rt_plain = RenderTarget(64, 64)
    render!(rt_plain, plain, _ms_camera())
    @test all(c -> c == (128, 128, 128), (_ms_pixel(rt_plain, r, c) for r in 1:64, c in 1:64))
end

@testset "MaterialState construction, equality and compatibility" begin
    state = Diff3D.MaterialState()
    @test state == Diff3D.material_state(MeshBasicMaterial())
    @test Diff3D.material_state(MeshNormalMaterial()).fog == false
    @test Diff3D.material_state(MeshDepthMaterial()).fog == false
    m = MeshStandardMaterial(name="Brass", depth_func=:greater, polygon_offset=true,
                             polygon_offset_factor=1.5, polygon_offset_units=-2.0,
                             shadow_side=:back, clip_intersection=true,
                             clip_shadows=false, dithering=true, fog=false,
                             tone_mapped=false, color_write=false, visible=false)
    s = Diff3D.material_state(m)
    @test (s.name, s.depth_func, s.polygon_offset, s.polygon_offset_factor,
           s.polygon_offset_units, s.shadow_side, s.clip_intersection, s.clip_shadows,
           s.dithering, s.fog, s.tone_mapped, s.color_write, s.visible) ==
          ("Brass", :greater, true, 1.5, -2.0, :back, true, false, true, false, false,
           false, false)
    @test s == Diff3D.MaterialState(name="Brass", depth_func=:greater, polygon_offset=true,
                                    polygon_offset_factor=1.5, polygon_offset_units=-2.0,
                                    shadow_side=:back, clip_intersection=true,
                                    clip_shadows=false, dithering=true, fog=false,
                                    tone_mapped=false, color_write=false, visible=false)
    @test isequal(Diff3D.material_state(MeshBasicMaterial(name="a")),
                  Diff3D.material_state(MeshBasicMaterial(name="a")))
    @test Diff3D.material_state(MeshBasicMaterial(name="a")) !=
          Diff3D.material_state(MeshBasicMaterial(name="b"))
    @test_throws ArgumentError MeshBasicMaterial(depth_func=:sometimes)
    @test_throws ArgumentError MeshBasicMaterial(shadow_side=:left)
    @test_throws ArgumentError MeshBasicMaterial(visible=1)
    @test_throws ArgumentError MeshBasicMaterial(polygon_offset_factor=NaN)
    @test_throws ArgumentError MeshBasicMaterial(name=:symbol)
    # Every positional arity from before the state field still constructs the
    # same material with the default state.
    for T in (MeshBasicMaterial, SpriteMaterial, MeshLambertMaterial, MeshPhongMaterial,
              MeshStandardMaterial, MeshPhysicalMaterial, MeshNormalMaterial,
              LineBasicMaterial, LineDashedMaterial, PointsMaterial, MeshToonMaterial,
              MeshMatcapMaterial, MeshDepthMaterial)
        material = T()
        # Fields added after `state` (with defaults) keep this arity working.
        state_index = findfirst(==(:state), fieldnames(T))
        @test state_index !== nothing
        old_args = [getfield(material, i) for i in 1:(state_index - 1)]
        rebuilt = T(old_args...)
        @test all(i -> isequal(getfield(rebuilt, i), getfield(material, i)), 1:fieldcount(T))
    end
end

@testset "MaterialState in the shadow pass (WebGLShadowMap.js)" begin
    function caster_scene(; kw...)
        scene = Scene()
        plane = Mesh(PlaneGeometry(width=2.0, height=2.0), MeshLambertMaterial(; kw...);
                     cast_shadow=true)
        add!(scene, plane)
        light = DirectionalLight(position=Vec3(0.0, 0.0, 5.0), cast_shadow=true)
        add!(scene, light)
        return scene, light
    end
    # WebGLShadowMap.js:556 renders a caster only when material.visible.
    scene, light = caster_scene(visible=false)
    @test all(isinf, compute_shadow_map(scene, light; resolution=32).depth)
    scene, light = caster_scene()
    @test any(isfinite, compute_shadow_map(scene, light; resolution=32).depth)
    # WebGLShadowMap.js:484-488: shadowSide picks the rasterized faces; the
    # plane's front faces look at the light.
    for (side, casts) in ((:front, true), (:back, false), (:double, true))
        scene, light = caster_scene(shadow_side=side)
        @test any(isfinite, compute_shadow_map(scene, light; resolution=32).depth) == casts
        scene, light = caster_scene(shadow_side=side, side=:double)
        @test any(isfinite, compute_shadow_map(scene, light; resolution=32).depth) == casts
    end
    # Only the object matrix determines frontFace. Reflection in an instance
    # matrix alone reverses the plane's facing in both the colour and depth pass.
    for object_x in (-1.0, 1.0), instance_x in (-1.0, 1.0), side in (:front, :back, :double)
        scene = Scene()
        material = MeshLambertMaterial(side=side, shadow_side=side)
        plane = InstancedMesh(PlaneGeometry(), material, [mat4_scaling(instance_x, 1.0, 1.0)];
                              cast_shadow=true)
        plane.scale = Vec3(object_x, 1.0, 1.0)
        add!(scene, plane)
        light = DirectionalLight(position=Vec3(0.0, 0.0, 5.0), cast_shadow=true)
        target = RenderTarget(16, 16)
        render!(target, scene, PerspectiveCamera())
        casts = side === :double || (side === :front) == (instance_x > 0)
        @test any(isfinite, target.depth) == casts
        @test any(isfinite, compute_shadow_map(scene, light; resolution=16).depth) == casts
    end
    # WebGLShadowMap.js:443 and :496: local planes clip the caster only with
    # clipShadows.
    planes = [Plane(Vec3(1.0, 0.0, 0.0), 0.0)]
    scene, light = caster_scene(clipping_planes=planes)
    clipped = count(isfinite, compute_shadow_map(scene, light; resolution=32).depth)
    scene, light = caster_scene(clipping_planes=planes, clip_shadows=false)
    unclipped = count(isfinite, compute_shadow_map(scene, light; resolution=32).depth)
    @test clipped < unclipped
    # clipIntersection removes only the quarter outside both planes.
    two = [Plane(Vec3(1.0, 0.0, 0.0), 0.0), Plane(Vec3(0.0, 1.0, 0.0), 0.0)]
    scene, light = caster_scene(clipping_planes=two)
    union_clip = count(isfinite, compute_shadow_map(scene, light; resolution=32).depth)
    scene, light = caster_scene(clipping_planes=two, clip_intersection=true)
    inter_clip = count(isfinite, compute_shadow_map(scene, light; resolution=32).depth)
    @test 2.5 * union_clip < inter_clip < unclipped
end

@testset "MaterialState in the browser viewer and glTF" begin
    camera = _ms_camera()
    mktempdir() do dir
        export_page(name, scene) = begin
            path = joinpath(dir, "$name.html")
            save_webgl_html(path, [WebGLExportCase("c", "c", "", scene; camera)]; chrome=false)
            read(path, String)
        end
        plain_scene = Scene()
        _ms_quad!(plain_scene, 1.0, 1.0, _MS_WHITE)
        named_scene = Scene()
        _ms_quad!(named_scene, 1.0, 1.0, _MS_WHITE; name="only a name")
        # The default state, and a name alone, add neither data nor viewer code.
        for html in (export_page("plain", plain_scene), export_page("named", named_scene))
            @test !occursin("materialState", html)
            @test !occursin("applyMaterialState", html)
        end
        # WebGLState.setMaterial: depthFunc 0x0204 is gl.GREATER.
        stated_html = export_page("stated", _ms_scene("depthfunc"))
        @test occursin("\"materialState\":{\"depthFunc\":516", stated_html)
        @test occursin("applyMaterialState(p,o);", stated_html)
        @test occursin("uMatToneMapped<0.5", stated_html)
        @test occursin("uniform int uClipIntersectFrom;", stated_html)
        hidden_scene = Scene()
        _ms_quad!(hidden_scene, 1.0, 1.0, _MS_WHITE; visible=false)
        @test occursin("\"materialVisible\":false", export_page("hidden", hidden_scene))

        # GLTFExporter writes material.name; GLTFLoader reads it back.
        scene = Scene()
        add!(scene, Mesh(BoxGeometry(), MeshStandardMaterial(name="Brass")))
        for (file, load) in (("named.gltf", load_gltf), ("named.glb", load_glb))
            path = Diff3D.save_gltf(joinpath(dir, file), scene)
            meshes = Mesh[]
            traverse(load(path), o -> o isa Mesh && push!(meshes, o))
            @test Diff3D.material_state(only(meshes).material).name == "Brass"
        end
        scene = Scene()
        add!(scene, Mesh(BoxGeometry(), MeshStandardMaterial(depth_func=:always)))
        @test_throws ArgumentError Diff3D.save_gltf(joinpath(dir, "state.glb"), scene)
    end
end

# Shaders without the dithering_fragment chunk (ShaderLib: linedashed,
# points, sprite, meshnormal, depth) ignore material.dithering; meshbasic
# (also drawn for LineBasicMaterial) has it.
@testset "dithering only where three.js shaders dither" begin
    camera = _ms_camera()
    grey = srgb_to_linear(0.5)
    render(scene) = (rt = RenderTarget(24, 24); render!(rt, scene, camera); rt.color)
    for M in (MeshNormalMaterial, MeshDepthMaterial)
        images = map((false, true)) do dithering
            scene = Scene(background=Color3(0.0, 0.0, 0.0))
            add!(scene, Mesh(SphereGeometry(radius=1.0), M(dithering=dithering)))
            render(scene)
        end
        @test images[1] == images[2]
    end
    g = BufferGeometry([-0.5, 0.0, 0.0, 0.5, 0.2, 0.0, 0.0, -0.4, 0.0],
                       Float64[], Float64[], Int[], 3, 0)
    for (O, M, dithers) in ((PointsObject, PointsMaterial, false),
                            (LineObject, LineDashedMaterial, false),
                            (LineObject, LineBasicMaterial, true))
        kw = M === PointsMaterial ? (size=3.0, size_attenuation=false) :
             M === LineDashedMaterial ? (dash_size=10.0, gap_size=0.0) : NamedTuple()
        images = map((false, true)) do dithering
            scene = Scene(background=Color3(0.0, 0.0, 0.0))
            add!(scene, O(g, M(; color=Color3(grey, grey, grey), dithering=dithering, kw...)))
            render(scene)
        end
        @test count(>(0), images[1]) > 30
        @test (images[1] != images[2]) == dithers
    end
    sprite_images = map((false, true)) do dithering
        scene = Scene(background=Color3(0.0, 0.0, 0.0))
        add!(scene, Sprite(SpriteMaterial(color=Color3(grey, grey, grey), dithering=dithering)))
        render(scene)
    end
    @test count(>(0), sprite_images[1]) > 30
    @test sprite_images[1] == sprite_images[2]
end

# three.js r186 in Chromium: a lone quad pushed past the far plane by
# polygonOffsetUnits is still drawn (the offset depth is clamped to the depth
# range, GL ES 3.0 §3.6.5, after clipping), and with logarithmicDepthBuffer a
# perspective draw ignores the offset (logdepthbuf_fragment.glsl.js writes
# gl_FragDepth) while an orthographic one keeps it.
@testset "polygon offset clamping and logarithmic depth" begin
    function lone(camera, units)
        scene = Scene(background=Color3(0.0, 0.0, 0.0))
        _ms_quad!(scene, 1.0, 1.0, _MS_GREEN; polygon_offset=true, polygon_offset_units=units)
        rt = RenderTarget(64, 64)
        render!(rt, scene, camera)
        return _ms_pixel(rt, 32, 32)
    end
    near_far = PerspectiveCamera(fov=pi / 4, aspect=1.0, near=0.1, far=10.0)
    near_far.position = Vec3(0.0, 0.0, 3.0)
    ortho = OrthographicCamera(left=-1.0, right=1.0, bottom=-1.0, top=1.0, near=0.1, far=10.0)
    ortho.position = Vec3(0.0, 0.0, 3.0)
    @test lone(near_far, 2.0e6) == (0, 255, 0)
    @test lone(ortho, 1.4e7) == (0, 255, 0)
    @test lone(ortho, -1.4e7) == (0, 255, 0)
    function decal(camera, factor, units, func)
        scene = Scene(background=Color3(0.0, 0.0, 0.0))
        _ms_quad!(scene, 1.6, 1.6, _MS_RED)
        _ms_quad!(scene, 1.0, 1.0, _MS_GREEN; order=1.0, depth_func=func, polygon_offset=true,
                  polygon_offset_factor=factor, polygon_offset_units=units)
        rt = RenderTarget(64, 64)
        render!(rt, scene, camera; logarithmic_depth=true)
        return _ms_pixel(rt, 32, 32)
    end
    for (camera, pulled, pushed) in ((_ms_camera(), (255, 0, 0), (0, 255, 0)),
                                     (ortho, (0, 255, 0), (255, 0, 0)))
        @test decal(camera, -1.0, -4.0, :less) == pulled
        @test decal(camera, 1.0, 4.0, :lequal) == pushed
    end
end

# Loaders name their materials as three.js r186 does.
_ms_chunk(id, parts...) = (body = reduce(vcat, [collect(UInt8, p) for p in parts]; init=UInt8[]);
                           vcat(reinterpret(UInt8, [htol(UInt16(id))]),
                                reinterpret(UInt8, [htol(UInt32(6 + length(body)))]), body))
_ms_cstr(s) = UInt8[codeunits(s)..., 0x00]

@testset "loaders set material names (three.js r186)" begin
    mktempdir() do dir
        # MTLLoader createMaterial_ `params.name`; a usemtl the library lacks
        # gets a default material of that name; OBJLoader's own defaults take
        # the usemtl name (OBJLoader.js `material.name = sourceMaterial.name`).
        write(joinpath(dir, "m.mtl"), "newmtl Brass\nKd 0.8 0.6 0.2\n")
        write(joinpath(dir, "a.obj"), "mtllib m.mtl\nv 0 0 0\nv 1 0 0\nv 0 1 0\nv 1 1 0\n" *
                                      "usemtl Brass\nf 1 2 3\nusemtl Absent\nf 2 4 3\nl 1 4\n")
        @test Diff3D.material_state(load_mtl(joinpath(dir, "m.mtl"))["Brass"]).name == "Brass"
        names = [Diff3D.material_state(o.material).name for o in load_obj_scene(joinpath(dir, "a.obj")).children]
        # The line takes the active usemtl material, copied onto a
        # LineBasicMaterial with its name (Material.prototype.copy).
        @test names == ["Brass", "Absent", "Absent"]
        write(joinpath(dir, "b.obj"), "v 0 0 0\nv 1 0 0\nv 0 1 0\nusemtl Plain\nf 1 2 3\n")
        @test Diff3D.material_state(only(load_obj_scene(joinpath(dir, "b.obj")).children).material).name == "Plain"
        # ColladaComposer.js:1185 `material.name = data.name || ''`.
        dae = """<?xml version="1.0"?>
        <COLLADA xmlns="http://www.collada.org/2005/11/COLLADASchema" version="1.4.1">
        <asset><unit meter="1"/><up_axis>Y_UP</up_axis></asset>
        <library_effects><effect id="fx"><profile_COMMON><technique sid="common"><lambert/></technique></profile_COMMON></effect></library_effects>
        <library_materials><material id="m" name="Steel"><instance_effect url="#fx"/></material></library_materials>
        <library_geometries><geometry id="g"><mesh>
        <source id="p"><float_array id="pa" count="9">0 0 0 1 0 0 0 1 0</float_array><technique_common><accessor source="#pa" count="3" stride="3"><param name="X" type="float"/><param name="Y" type="float"/><param name="Z" type="float"/></accessor></technique_common></source>
        <vertices id="v"><input semantic="POSITION" source="#p"/></vertices>
        <triangles material="mat" count="1"><input semantic="VERTEX" source="#v" offset="0"/><p>0 1 2</p></triangles>
        </mesh></geometry></library_geometries>
        <library_visual_scenes><visual_scene id="vs">
        <node id="n" name="tri"><instance_geometry url="#g"><bind_material><technique_common><instance_material symbol="mat" target="#m"/></technique_common></bind_material></instance_geometry></node>
        </visual_scene></library_visual_scenes>
        <scene><instance_visual_scene url="#vs"/></scene>
        </COLLADA>"""
        meshes = Mesh[]
        traverse(parse_collada(dae).scene, o -> o isa Mesh && push!(meshes, o))
        @test Diff3D.material_state(only(meshes).material).name == "Steel"
        # FBXLoader.js:563 `material.name = name`.
        fbx = "; FBX 7.4.0 project file\nFBXHeaderExtension:  {\n\tFBXHeaderVersion: 1003\n\tFBXVersion: 7400\n}\n" *
              "Objects:  {\n\tGeometry: 10, \"Geometry::G\", \"Mesh\" {\n\t\tVertices: *9 {\n\t\t\ta: 0,0,0,1,0,0,0,1,0\n\t\t}\n" *
              "\t\tPolygonVertexIndex: *3 {\n\t\t\ta: 0,1,-3\n\t\t}\n\t}\n\tModel: 20, \"Model::Tri\", \"Mesh\" {\n\t}\n" *
              "\tMaterial: 30, \"Material::Copper\", \"\" {\n\t\tShadingModel: \"phong\"\n\t}\n}\n" *
              "Connections:  {\n\tC: \"OO\",20,0\n\tC: \"OO\",10,20\n\tC: \"OO\",30,20\n}\n"
        meshes = Mesh[]
        traverse(parse_fbx(Vector{UInt8}(fbx)).scene, o -> o isa Mesh && push!(meshes, o))
        @test Diff3D.material_state(only(meshes).material).name == "Copper"
        # TDSLoader.js:267 `material.name = next.readString()`.
        tds = _ms_chunk(0x4D4D, _ms_chunk(0x3D3D, _ms_chunk(0xAFFF, _ms_chunk(0xA000, _ms_cstr("Tin")))))
        @test Diff3D.material_state(parse_3ds(tds, dir).materials["Tin"]).name == "Tin"
    end
end
