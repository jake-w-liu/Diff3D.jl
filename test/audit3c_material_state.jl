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
    # A supersampled frame cannot reproduce per-pixel dithering or the slope
    # term of a polygon offset; the depth function and colour mask still apply.
    msaa = RenderTarget(64, 64)
    render_msaa!(msaa, _ms_scene("depthfunc"), camera; samples=4)
    @test _ms_pixel(msaa, 32, 32) == (0, 255, 0)
    dither_scene = Scene()
    _ms_quad!(dither_scene, 1.0, 1.0, _MS_WHITE; dithering=true)
    @test_throws ArgumentError render_msaa!(RenderTarget(8, 8), dither_scene, camera)
    @test_throws ArgumentError render_msaa!(RenderTarget(8, 8), _ms_scene("offset_tilt"), camera)
    # Pooled and tiled clip by the union of a material's planes.
    @test_throws ArgumentError render_pooled!(RenderTarget(8, 8), _ms_scene("clipint"),
                                              camera, RenderCache())
    @test_throws ArgumentError render_tiled!(RenderTarget(8, 8), _ms_scene("clipint"), camera)
    # soft_render_scene has no depth buffer, colour mask or dithering.
    for kw in ((depth_func=:greater,), (polygon_offset=true,), (color_write=false,),
               (dithering=true,))
        scene = Scene()
        _ms_quad!(scene, 1.0, 1.0, _MS_WHITE; kw...)
        @test_throws ArgumentError soft_render_scene(scene, camera, 8, 8)
    end
    @test_throws ArgumentError soft_render_scene(_ms_scene("clipint"), camera, 8, 8)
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
        @test fieldnames(T)[end] === :state
        old_args = [getfield(material, i) for i in 1:(fieldcount(T) - 1)]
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
