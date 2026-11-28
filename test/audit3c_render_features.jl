using Test, Diff3D

# Round-3 render features. Pixel oracles come from three.js r186 (0.186.0)
# rendered by headless Chromium (WebGLRenderer, antialias off,
# outputColorSpace = LinearSRGBColorSpace, no tone mapping) and read back with
# gl.readPixels; each expectation cites the three.js source it exercises.

# ---------------------------------------------------------------------------
# (a) Blending modes
# ---------------------------------------------------------------------------

# One blended layer description per three.js oracle case. Colour (0.3, 0.7, 0.9),
# opacity 0.6 over the linear background (0.2, 0.4, 0.6) unless overridden.
const _BLEND_CASES = [
    # name, layers, three.js RGB bytes at the sampled pixel
    ("none", [(blending=:none,)], [76, 178, 230]),
    ("none_premult", [(blending=:none, premultiplied_alpha=true)], [46, 107, 138]),
    ("normal", [(blending=:normal,)], [66, 148, 199]),
    ("normal_premult", [(blending=:normal, premultiplied_alpha=true)], [66, 148, 199]),
    ("additive", [(blending=:additive,)], [97, 209, 255]),
    ("additive_premult", [(blending=:additive, premultiplied_alpha=true)], [97, 209, 255]),
    ("subtractive", [(blending=:subtractive, premultiplied_alpha=true)], [42, 59, 70]),
    ("multiply", [(blending=:multiply, premultiplied_alpha=true)], [30, 84, 144]),
    ("additive_opaque", [(blending=:additive, transparent=false)], [97, 209, 255]),
    ("c_srccolor", [(blending=:custom, blend_equation=:add, blend_src=:src_color,
                     blend_dst=:one_minus_src_color)], [59, 156, 222]),
    ("c_subtract", [(blending=:custom, blend_equation=:subtract, blend_src=:one,
                     blend_dst=:one, color=Color3(0.9, 0.7, 0.3))], [178, 76, 0]),
    ("c_revsub", [(blending=:custom, blend_equation=:reverse_subtract, blend_src=:one,
                   blend_dst=:one)], [0, 0, 0]),
    ("c_min", [(blending=:custom, blend_equation=:min)], [51, 102, 153]),
    ("c_max", [(blending=:custom, blend_equation=:max)], [76, 178, 230]),
    ("c_dstcolor", [(blending=:custom, blend_src=:dst_color, blend_dst=:zero)],
     [15, 71, 138]),
    ("c_const", [(blending=:custom, blend_src=:constant_color,
                  blend_dst=:one_minus_constant_color,
                  blend_color=Color3(0.25, 0.5, 0.75))], [57, 140, 210]),
    ("c_constalpha", [(blending=:custom, blend_src=:constant_alpha,
                       blend_dst=:one_minus_constant_alpha, blend_alpha=0.3)],
     [59, 125, 176]),
    ("c_saturate", [(blending=:custom, blend_src=:src_alpha_saturate, blend_dst=:one)],
     [51, 102, 153]),
    ("c_dstalpha", [(blending=:custom, blend_src=:dst_alpha,
                     blend_dst=:one_minus_dst_alpha)], [76, 178, 230]),
    ("c_onemdst_premult", [(blending=:custom, blend_src=:one_minus_dst_color,
                            blend_dst=:src_alpha, premultiplied_alpha=true)],
     [67, 125, 147]),
    ("c_alphavariants", [(blending=:custom, blend_equation_alpha=:reverse_subtract,
                          blend_src_alpha=:zero, blend_dst_alpha=:dst_color)],
     [66, 148, 199]),
    ("stack_add_mul", [(blending=:additive,),
                       (blending=:multiply, premultiplied_alpha=true,
                        color=Color3(0.5, 0.25, 0.8))], [68, 115, 224]),
    ("points_additive", [(kind=:points, blending=:additive)], [97, 209, 255]),
    ("sprite_additive", [(kind=:sprite, blending=:additive)], [97, 209, 255]),
    # sprite.glsl.js has no premultiplied_alpha_fragment: only the factors change.
    ("sprite_multiply", [(kind=:sprite, blending=:multiply, premultiplied_alpha=true)],
     [36, 112, 199]),
    ("line_additive", [(kind=:line, blending=:additive)], [97, 209, 255]),
    ("line_custom", [(kind=:line, blending=:custom, blend_src=:dst_color, blend_dst=:one)],
     [66, 173, 255]),
]

function _blend_material(layer)
    get_or(key, default) = haskey(layer, key) ? layer[key] : default
    kind = get_or(:kind, :mesh)
    keywords = (color=get_or(:color, Color3(0.3, 0.7, 0.9)), opacity=0.6,
                blending=get_or(:blending, :normal),
                blend_equation=get_or(:blend_equation, :add),
                blend_src=get_or(:blend_src, :src_alpha),
                blend_dst=get_or(:blend_dst, :one_minus_src_alpha),
                blend_equation_alpha=get_or(:blend_equation_alpha, nothing),
                blend_src_alpha=get_or(:blend_src_alpha, nothing),
                blend_dst_alpha=get_or(:blend_dst_alpha, nothing),
                blend_color=get_or(:blend_color, Color3(0.0, 0.0, 0.0)),
                blend_alpha=get_or(:blend_alpha, 0.0),
                premultiplied_alpha=get_or(:premultiplied_alpha, false))
    transparent = get_or(:transparent, true)
    kind === :mesh && return MeshBasicMaterial(; transparent=transparent, keywords...)
    kind === :points && return PointsMaterial(; transparent=transparent, size=8.0,
                                              size_attenuation=false, keywords...)
    kind === :sprite && return SpriteMaterial(; transparent=transparent, keywords...)
    # LineBasicMaterial has no `transparent` flag; opacity 0.6 makes it blend.
    return LineBasicMaterial(; keywords...)
end

function _blend_scene(layers)
    scene = Scene(background=Color3(0.2, 0.4, 0.6))
    for (index, layer) in enumerate(layers)
        kind = haskey(layer, :kind) ? layer.kind : :mesh
        material = _blend_material(layer)
        object = if kind === :mesh
            Mesh(PlaneGeometry(width=4.0, height=4.0), material)
        elseif kind === :points
            PointsObject(BufferGeometry([0.0, 0.0, 0.0], Float64[], Float64[], Int[], 1, 0),
                         material)
        elseif kind === :sprite
            sprite = Sprite(material)
            sprite.scale = Vec3(4.0, 4.0, 1.0)
            sprite
        else
            LineSegments(BufferGeometry([-2.0, 0.125, 0.0, 2.0, 0.125, 0.0], Float64[],
                                        Float64[], Int[], 2, 0), material)
        end
        object.position = Vec3(0.0, 0.0, 0.5 * (index - 1))
        add!(scene, object)
    end
    camera = OrthographicCamera(left=-1.0, right=1.0, top=1.0, bottom=-1.0,
                                near=0.1, far=10.0)
    camera.position = Vec3(0.0, 0.0, 5.0)
    return scene, camera
end

# gl.readPixels(4, 4) of the 8×8 oracle canvas is image row 4, column 5.
function _blend_pixel_bytes(layers; shading=:flat, msaa=false)
    scene, camera = _blend_scene(layers)
    target = RenderTarget(8, 8)
    msaa ? render_msaa!(target, scene, camera; samples=4, shading=shading) :
           render!(target, scene, camera; shading=shading)
    return Int.(render_to_rgb8(target)[4, 5, :])
end

@testset "MaterialBlending keywords follow three.js Material defaults" begin
    # Material.js:72-169: blending NormalBlending, blendSrc SrcAlphaFactor,
    # blendDst OneMinusSrcAlphaFactor, blendEquation AddEquation, *Alpha null,
    # blendColor (0, 0, 0), blendAlpha 0, premultipliedAlpha false.
    for Material in (MeshBasicMaterial, MeshLambertMaterial, MeshPhongMaterial,
                     MeshStandardMaterial, MeshPhysicalMaterial, MeshToonMaterial,
                     MeshMatcapMaterial, MeshNormalMaterial, MeshDepthMaterial,
                     LineBasicMaterial, LineDashedMaterial, PointsMaterial,
                     SpriteMaterial)
        blending = Diff3D.material_blending(Material())
        @test blending.mode === :normal
        @test blending.equation === :add
        @test blending.src === :src_alpha
        @test blending.dst === :one_minus_src_alpha
        @test blending.equation_alpha === nothing
        @test blending.src_alpha === nothing
        @test blending.dst_alpha === nothing
        @test blending.color == Color3(0.0, 0.0, 0.0)
        @test blending.alpha == 0.0
        @test blending.premultiplied_alpha == false
        custom = Material(blending=:custom, blend_equation=:max, blend_src=:one,
                          blend_dst=:dst_color, blend_color=Color3(0.1, 0.2, 0.3),
                          blend_alpha=0.4, premultiplied_alpha=true)
        @test Diff3D.material_blending(custom) == Diff3D.MaterialBlending(
            blending=:custom, blend_equation=:max, blend_src=:one, blend_dst=:dst_color,
            blend_color=Color3(0.1, 0.2, 0.3), blend_alpha=0.4, premultiplied_alpha=true)
        # A copied MaterialBlending is accepted as `blending`.
        @test Diff3D.material_blending(
            Material(blending=Diff3D.material_blending(custom))) ==
            Diff3D.material_blending(custom)
    end
    @test Diff3D.material_blending(ShaderMaterial()).mode === :normal
    # WebGLState.setBlending:682-688: Subtractive and Multiply need premultipliedAlpha.
    @test_throws ArgumentError MeshBasicMaterial(blending=:subtractive)
    @test_throws ArgumentError MeshBasicMaterial(blending=:multiply)
    @test_throws ArgumentError MeshBasicMaterial(blending=:screen)
    @test_throws ArgumentError MeshBasicMaterial(blending=:custom, blend_src=:half)
    @test_throws ArgumentError MeshBasicMaterial(blending=:custom, blend_equation=:mul)
    @test_throws ArgumentError MeshBasicMaterial(blend_src_alpha=:none)
    @test_throws ArgumentError MeshBasicMaterial(blend_alpha=NaN)
    @test_throws ArgumentError MeshBasicMaterial(blend_color=Color3(Inf, 0.0, 0.0))
    # WebGL 1.0 §6.13: constant colour and constant alpha cannot share a pair.
    @test_throws ArgumentError MeshBasicMaterial(blending=:custom,
                                                 blend_src=:constant_color,
                                                 blend_dst=:one_minus_constant_alpha)
    @test_throws ArgumentError MeshBasicMaterial(
        blending=Diff3D.MaterialBlending(blending=:additive), blend_src=:one)
    # Positional constructors of the 2.0 field layout still build materials.
    old = MeshBasicMaterial(Color3(1.0, 0.0, 0.0), 1.0, false, false, :front, nothing,
                            nothing, nothing, nothing, 1.0, 1.0, false, 0.0, true, true,
                            Plane{Float64}[])
    @test Diff3D.material_blending(old).mode === :normal
    # is_transparent_material follows WebGLState.setMaterial:765-767: a
    # non-normal blending blends even when `transparent` is false.
    @test is_transparent_material(MeshBasicMaterial(blending=:additive))
    @test !is_transparent_material(MeshBasicMaterial(blending=:normal))
end

@testset "CPU blending matches three.js WebGLState.setBlending" begin
    # Oracle: three.js r186 in headless Chromium, readPixels bytes. CPU paths
    # render! (flat and smooth) and render_msaa! must agree within one byte
    # (the GL framebuffer quantises every layer to 8 bits).
    for (name, layers, expected) in _BLEND_CASES
        # render_msaa! draws lines one supersample wide, so a line covers only
        # part of its pixel's samples whatever the blending; lines are checked
        # on the single-sample paths.
        paths = any(layer -> get(layer, :kind, :mesh) === :line, layers) ?
            ((:flat, false), (:smooth, false)) :
            ((:flat, false), (:smooth, false), (:flat, true))
        for (shading, msaa) in paths
            got = _blend_pixel_bytes(layers; shading=shading, msaa=msaa)
            @test maximum(abs.(got .- expected)) <= 1 ||
                  (println("blend case $name $shading msaa=$msaa: $got vs $expected"); false)
        end
    end
end

@testset "Blending outside render!: soft rasterizer rejects, WebGL export carries it" begin
    scene, camera = _blend_scene([(blending=:additive,)])
    @test_throws ArgumentError soft_render_scene(scene, camera, 8, 8)
    normal_scene, _ = _blend_scene([(blending=:normal,)])
    @test size(soft_render_scene(normal_scene, camera, 8, 8)) == (8, 8, 3)

    json(layers) = Diff3D._web_case_json(
        WebGLExportCase("b", "B", "", first(_blend_scene(layers)); camera=camera))
    # Default NormalBlending keeps the viewer's built-in blend function.
    @test occursin("\"premultiplyColor\":false,\"blend\":null", json([(blending=:normal,)]))
    # WebGLState.setBlending:660 AdditiveBlending → blendFunc(SRC_ALPHA, ONE).
    @test occursin("\"blend\":{\"equation\":32774,\"src\":770,\"dst\":1,",
                   json([(blending=:additive,)]))
    # :684 premultiplied MultiplyBlending → blendFunc(DST_COLOR, ONE_MINUS_SRC_ALPHA),
    # with the colour premultiplied in the shader (premultiplied_alpha_fragment).
    @test occursin("\"premultiplyColor\":true,\"blend\":{\"equation\":32774,\"src\":774,\"dst\":771,",
                   json([(blending=:multiply, premultiplied_alpha=true)]))
    # sprite.glsl.js has no premultiplied_alpha_fragment.
    @test occursin("\"premultiplyColor\":false",
                   json([(kind=:sprite, blending=:multiply, premultiplied_alpha=true)]))
    @test occursin("\"blend\":{\"off\":true}", json([(blending=:none,)]))
    @test occursin("\"blend\":{\"equation\":32776,\"src\":32769,\"dst\":0,\"color\":[0.25,0.5,1,0.75]}",
                   json([(blending=:custom, blend_equation=:max, blend_src=:constant_color,
                          blend_dst=:zero, blend_color=Color3(0.25, 0.5, 1.5),
                          blend_alpha=0.75)]))
    # A non-normal blending blends even when `transparent` is false.
    @test occursin("\"transparent\":true",
                   json([(blending=:additive, transparent=false)]))
    # WebGL 1 accepts SRC_ALPHA_SATURATE only as a source factor.
    @test_throws ArgumentError json([(blending=:custom, blend_src=:one,
                                      blend_dst=:src_alpha_saturate)])
end
