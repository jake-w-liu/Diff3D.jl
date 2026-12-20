using Test, Diff3D, ForwardDiff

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
    # NormalBlending itself is accepted. The layer is opaque: soft_render_scene
    # rejects a transparent material at opacity < 1, which it used to draw as an
    # opaque face (XB-9).
    normal_scene, _ = _blend_scene([(blending=:normal, transparent=false)])
    @test size(soft_render_scene(normal_scene, camera, 8, 8)) == (8, 8, 3)
    transparent_scene, _ = _blend_scene([(blending=:normal,)])
    @test_throws ArgumentError soft_render_scene(transparent_scene, camera, 8, 8)

    json(layers) = Diff3D._web_case_json(
        WebGLExportCase("b", "B", "", first(_blend_scene(layers)); camera=camera))
    # Default NormalBlending writes no blend fields, so the data and the viewer
    # stay those of an export without blend settings.
    @test !occursin("premultiplyColor", json([(blending=:normal,)]))
    @test !occursin("\"blend\"", json([(blending=:normal,)]))
    # WebGLState.setBlending:660 AdditiveBlending → blendFunc(SRC_ALPHA, ONE).
    @test occursin("\"blend\":{\"equation\":32774,\"src\":770,\"dst\":1,",
                   json([(blending=:additive,)]))
    # :684 premultiplied MultiplyBlending → blendFunc(DST_COLOR, ONE_MINUS_SRC_ALPHA),
    # with the colour premultiplied in the shader (premultiplied_alpha_fragment).
    @test occursin("\"premultiplyColor\":true,\"blend\":{\"equation\":32774,\"src\":774,\"dst\":771,",
                   json([(blending=:multiply, premultiplied_alpha=true)]))
    # sprite.glsl.js has no premultiplied_alpha_fragment.
    sprite_json = json([(kind=:sprite, blending=:multiply, premultiplied_alpha=true)])
    @test !occursin("premultiplyColor", sprite_json)
    @test occursin("\"blend\":{\"equation\":32774,\"src\":774,\"dst\":771,", sprite_json)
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

# ---------------------------------------------------------------------------
# (b) envMap on MeshBasic/Lambert/Phong
# ---------------------------------------------------------------------------

# Solid 4×4 faces +x red, -x green, +y blue, -y yellow, +z cyan, -z magenta,
# nearest filtered, linear (three.js NoColorSpace) texels.
function _env_cube()
    face(c) = Texture(repeat(reshape(Float64[c...], 1, 1, 3), 4, 4, 1); filter=:nearest)
    return CubeTexture((face((1, 0, 0)), face((0, 1, 0)), face((0, 0, 1)),
                        face((1, 1, 0)), face((0, 1, 1)), face((1, 0, 1))))
end

# Oracle scenes: an orthographic camera at z = 5 looking down -z at a 4×4 plane
# rotated by (angle_x, angle_y), linear background (0.2, 0.4, 0.6), colour
# (0.5, 0.6, 0.7), optional white AmbientLight; three.js r186 readPixels(4, 4).
const _ENV_CASES = [
    # name, material kind, keywords, ambient, angle_x, angle_y, three.js bytes
    ("b_mul_z", :basic, (;), 0.0, 0.0, 0.0, [0, 153, 178]),
    ("b_mul_px", :basic, (;), 0.0, 0.0, pi / 4, [0, 153, 0]),
    ("b_mul_nx", :basic, (;), 0.0, 0.0, -pi / 4, [128, 0, 0]),
    ("b_mul_py", :basic, (;), 0.0, -pi / 4, 0.0, [0, 0, 178]),
    ("b_mul_ny", :basic, (;), 0.0, pi / 4, 0.0, [128, 153, 0]),
    ("b_mix_half", :basic, (combine=:mix, reflectivity=0.5), 0.0, 0.0, 0.0, [64, 204, 217]),
    ("b_add", :basic, (combine=:add, reflectivity=0.25), 0.0, 0.0, pi / 4, [128, 217, 178]),
    ("b_refr", :basic, (envmap_mode=:refraction,), 0.0, 0.0, 0.0, [128, 0, 178]),
    ("b_refr80", :basic, (envmap_mode=:refraction, refraction_ratio=0.5), 0.0, 0.0,
     deg2rad(80), [128, 0, 0]),
    ("l_mul", :lambert, (;), 1.0, 0.0, pi / 4, [0, 49, 0]),
    ("l_mix", :lambert, (combine=:mix, reflectivity=0.3), 0.5, -pi / 4, 0.0, [14, 17, 96]),
    ("p_mix", :phong, (combine=:mix, reflectivity=0.7), 0.5, 0.0, pi / 4, [6, 186, 9]),
    ("p_add", :phong, (combine=:add, reflectivity=0.4), 0.5, 0.0, -pi / 4, [122, 24, 28]),
]

function _env_scene(kind, keywords, ambient, angle_x, angle_y; envmap=_env_cube())
    color = Color3(0.5, 0.6, 0.7)
    material = kind === :basic ? MeshBasicMaterial(; color=color, envmap=envmap, keywords...) :
               kind === :lambert ? MeshLambertMaterial(; color=color, envmap=envmap, keywords...) :
               MeshPhongMaterial(; color=color, specular=Color3(0.0, 0.0, 0.0),
                                 envmap=envmap, keywords...)
    scene = Scene(background=Color3(0.2, 0.4, 0.6))
    ambient > 0 && add!(scene, AmbientLight(intensity=ambient))
    mesh = Mesh(PlaneGeometry(width=4.0, height=4.0), material)
    mesh.rotation = Euler(angle_x, angle_y, 0.0)
    add!(scene, mesh)
    camera = OrthographicCamera(left=-1.0, right=1.0, top=1.0, bottom=-1.0,
                                near=0.1, far=10.0)
    camera.position = Vec3(0.0, 0.0, 5.0)
    return scene, camera
end

@testset "envmap keywords on MeshBasic/Lambert/Phong" begin
    # MeshBasicMaterial.js:146-185: envMap null, combine MultiplyOperation,
    # reflectivity 1, refractionRatio 0.98; reflection mapping by default.
    for Material in (MeshBasicMaterial, MeshLambertMaterial, MeshPhongMaterial)
        m = Material()
        @test m.envmap === nothing
        @test m.combine === :multiply
        @test m.reflectivity == 1.0
        @test m.refraction_ratio == 0.98
        @test m.envmap_mode === :reflection
        @test_throws ArgumentError Material(combine=:screen)
        @test_throws ArgumentError Material(envmap_mode=:equirect)
        @test_throws ArgumentError Material(reflectivity=NaN)
        @test_throws ArgumentError Material(refraction_ratio=Inf)
        @test_throws ArgumentError Material(envmap=Texture(ones(2, 2, 3)))
        # Per-instance colour copies keep the environment settings.
        env = _env_cube()
        tinted = Diff3D._with_vertex_color(
            Material(envmap=env, combine=:add, reflectivity=0.3, refraction_ratio=0.7,
                     envmap_mode=:refraction), Color3(0.5, 0.5, 0.5))
        @test tinted.envmap === env && tinted.combine === :add &&
              tinted.reflectivity == 0.3 && tinted.refraction_ratio == 0.7 &&
              tinted.envmap_mode === :refraction
    end
    # Positional constructors of the 2.0 field layout still build materials.
    old = MeshBasicMaterial(Color3(1.0, 0.0, 0.0), 1.0, false, false, :front, nothing,
                            nothing, nothing, nothing, 1.0, 1.0, false, 0.0, true, true,
                            Plane{Float64}[])
    @test old.envmap === nothing && old.combine === :multiply
end

@testset "CPU envmap combine matches three.js envmap_fragment" begin
    for (name, kind, keywords, ambient, ax, ay, expected) in _ENV_CASES
        scene, camera = _env_scene(kind, keywords, ambient, ax, ay)
        for (shading, msaa) in ((:flat, false), (:smooth, false), (:flat, true))
            target = RenderTarget(8, 8)
            msaa ? render_msaa!(target, scene, camera; samples=4, shading=shading) :
                   render!(target, scene, camera; shading=shading)
            got = Int.(render_to_rgb8(target)[4, 5, :])
            @test maximum(abs.(got .- expected)) <= 1 ||
                  (println("env case $name $shading msaa=$msaa: $got vs $expected"); false)
        end
        # render_pooled!/render_tiled! shade flat opaque meshes the same way.
        flat = RenderTarget(8, 8)
        render!(flat, scene, camera)
        pooled = RenderTarget(8, 8)
        render_pooled!(pooled, scene, camera, RenderCache())
        tiled = RenderTarget(8, 8)
        render_tiled!(tiled, scene, camera; tiles=2)
        @test pooled.color == flat.color
        @test tiled.color == flat.color
    end
    # soft_render_scene shades faces through the same flat path. Pixel (2, 2)
    # lies inside one triangle; on the shared diagonal of the tilted plane the
    # tiny-gamma depth softmax favours the background.
    scene, camera = _env_scene(:basic, (;), 0.0, 0.0, pi / 4)
    soft = soft_render_scene(scene, camera, 8, 8; sigma=1e-4, gamma=1e-4)
    @test isapprox(soft[2, 2, :], [0.0, 0.6, 0.0]; atol=1e-3)
    # Without an envmap the combine settings do not change the image.
    plain, camera = _env_scene(:phong, (combine=:add, reflectivity=0.4), 0.5, 0.0, 0.0;
                               envmap=nothing)
    reference, _ = _env_scene(:phong, (;), 0.5, 0.0, 0.0; envmap=nothing)
    a = RenderTarget(8, 8); render!(a, plain, camera; shading=:smooth)
    b = RenderTarget(8, 8); render!(b, reference, camera; shading=:smooth)
    @test a.color == b.color
end

@testset "WebGL export carries classic envmap settings" begin
    scene, camera = _env_scene(:basic, (combine=:mix, reflectivity=0.25,
                                        envmap_mode=:refraction, refraction_ratio=0.5),
                               0.0, 0.0, 0.0)
    json = Diff3D._web_case_json(WebGLExportCase("e", "E", "", scene; camera=camera))
    @test occursin("\"envCombine\":2,\"reflectivity\":0.25,\"refractionRatio\":0.5,\"envRefraction\":true", json)
    plain, _ = _env_scene(:basic, (;), 0.0, 0.0, 0.0; envmap=nothing)
    @test !occursin("envCombine", Diff3D._web_case_json(
        WebGLExportCase("e", "E", "", plain; camera=camera)))
end

@testset "MeshBasic env maps reflect per vertex like three.js envmap_vertex" begin
    # MeshBasicMaterial has no ENV_WORLDPOS (envmap_pars_fragment.glsl.js:6-10):
    # three.js reflects the camera-to-vertex ray at each vertex and samples the
    # interpolated vReflect, so near the cube-face seams of a coarse sphere the
    # face it picks differs from a per-pixel reflection. Expected bytes: three.js
    # r186 of this scene (headless Chromium, SwiftShader, antialias false,
    # linear output, 96×96); a per-pixel reflection gives [25, 235, 36] at the
    # first two pixels.
    camera = PerspectiveCamera(fov=deg2rad(50), aspect=1.0, near=0.1, far=20.0)
    camera.position = Vec3(0.4, 0.6, 3.0)
    look_at!(camera, Vec3(0.0, 0.0, 0.0))
    scene = Scene(background=Color3(0.1, 0.1, 0.15))
    mesh = Mesh(SphereGeometry(radius=1.0, width_segments=10, height_segments=7),
                MeshBasicMaterial(color=Color3(0.5, 0.6, 0.7), envmap=_env_cube(),
                                  combine=:mix, reflectivity=0.8))
    mesh.rotation = Euler(0.3, 0.4, 0.0)
    add!(scene, mesh)
    target = RenderTarget(96, 96)
    render!(target, scene, camera; shading=:smooth)
    image = Int.(render_to_rgb8(target))
    for (y, x, expected) in ((67, 74, [230, 235, 36]), (67, 68, [230, 235, 36]),
                             (30, 48, [25, 31, 240]), (48, 48, [25, 235, 240]))
        @test maximum(abs.(image[y, x, :] .- expected)) <= 2 ||
              (println("basic env ($y, $x): ", image[y, x, :], " vs ", expected); false)
    end
    # BackSide negates the vertex normal (FLIP_SIDED); DoubleSide does not.
    for (side, sign) in ((:front, 1.0), (:double, 1.0), (:back, -1.0))
        material = MeshBasicMaterial(envmap=_env_cube(), side=side)
        position = Vec3(0.3, -0.2, 0.5)
        normal = Vec3(0.0, 0.0, 2.0)
        incident = normalize(position - camera.position)
        n = Vec3(0.0, 0.0, sign)
        ray = Diff3D._classic_env_vertex_ray(position, normal, camera.position, material)
        @test norm(ray - (incident - n * (2 * dot(n, incident)))) < 1e-12
    end
    # The viewer forms the same per-vertex ray for basic materials only.
    html = mktempdir() do dir
        path = joinpath(dir, "basic_env.html")
        save_webgl_html(path, [WebGLExportCase("b", "B", "", scene; camera=camera)])
        read(path, String)
    end
    @test occursin("bc=classicEnvRay(bc,vClassicReflect,1.0)", html)
    @test occursin("vClassicReflect=uClassicEnvVertex.y>0.5?refract(ci,cn,uClassicEnvVertex.z):reflect(ci,cn)", html)
    @test occursin("uniform4v(p,\"uClassicEnvVertex\",[o.materialType===\"basic\"&&o.envCombine?1:0", html)
end

function _blend_pixel_allocations(rt, state)
    col = Color3(0.2, 0.4, 0.6)
    Diff3D._blend_pixel!(rt, 1, 1, col, 0.5, state)
    return @allocated Diff3D._blend_pixel!(rt, 1, 1, col, 0.5, state)
end

function _classic_env_allocations(material, env)
    color = Color3(0.5, 0.6, 0.7)
    n = Vec3(0.0, 0.0, 1.0)
    v = normalize(Vec3(0.3, 0.1, 1.0))
    Diff3D._classic_env_combine(color, env, n, v, material, 1.0)
    return @allocated Diff3D._classic_env_combine(color, env, n, v, material, 1.0)
end

@testset "Blend and classic envmap fragments are allocation-free" begin
    if Base.JLOptions().opt_level > 0
        rt = RenderTarget(2, 2)
        for keywords in ((;), (blending=:additive,), (blending=:multiply, premultiplied_alpha=true),
                         (blending=:custom, blend_equation=:max, blend_src=:constant_color,
                          blend_color=Color3(0.25, 0.5, 1.0)))
            state = Diff3D._blend_state(MeshBasicMaterial(; transparent=true, keywords...))
            @test _blend_pixel_allocations(rt, state) == 0
        end
        env = _env_cube()
        for combine in (:multiply, :mix, :add), mode in (:reflection, :refraction)
            material = MeshPhongMaterial(envmap=env, combine=combine, envmap_mode=mode)
            @test _classic_env_allocations(material, env) == 0
        end
    end
end

# ---------------------------------------------------------------------------
# (c) Bump maps
# ---------------------------------------------------------------------------

# Height textures of the three.js oracle (DataTexture, flipY false, linear
# filter, clamp): three.js data row y is v = (y + 0.5) / h from the bottom,
# Diff3D storage row r counts from the top, so r = h - y.
function _bump_texture(kind::Symbol; colorspace=:srgb)
    n = kind === :wave ? 64 : 256
    data = zeros(n, n, 3)
    for r in 1:n, c in 1:n
        x = c - 1
        y = n - r
        value = kind === :ramp_u ? x : kind === :ramp_v ? y :
            floor(128.0 + 127.5 * sin(2pi * (x + 0.5) / 64) * cos(2pi * (y + 0.5) / 64)) # Math.round
        data[r, c, :] .= value / 255
    end
    return Texture(data; wrap_s=:clamp, wrap_t=:clamp, filter=:bilinear, colorspace=colorspace)
end

function _bump_scene(; kind=:lambert, tex=:ramp_u, scale=3.0, light=(1.0, 0.3, 1.0),
                     angle_x=0.0, angle_y=0.0, perspective=false, camera_z=5.0)
    keywords = (color=Color3(0.8, 0.8, 0.8), bump_map=_bump_texture(tex), bump_scale=scale)
    material = kind === :phong ?
        MeshPhongMaterial(; specular=Color3(0.0, 0.0, 0.0), keywords...) :
        kind === :standard ? MeshStandardMaterial(; roughness=1.0, metalness=0.0, keywords...) :
        MeshLambertMaterial(; keywords...)
    scene = Scene(background=Color3(0.0, 0.0, 0.0))
    add!(scene, DirectionalLight(position=Vec3(light...), intensity=1.0))
    mesh = Mesh(PlaneGeometry(width=4.0, height=4.0), material)
    mesh.rotation = Euler(angle_x, angle_y, 0.0)
    add!(scene, mesh)
    camera = perspective ?
        PerspectiveCamera(fov=deg2rad(50.0), aspect=1.0, near=0.1, far=20.0) :
        OrthographicCamera(left=-1.0, right=1.0, top=1.0, bottom=-1.0, near=0.1, far=20.0)
    camera.position = Vec3(0.0, 0.0, camera_z)
    look_at!(camera, Vec3(0.0, 0.0, 0.0))
    return scene, camera, mesh
end

# three.js r186 oracle: 16×16 canvas, red bytes of image rows 8 and 9
# (columns 5-12); bumpmap_pars_fragment.glsl.js:9-46.
const _BUMP_CASES = [
    ("ramp_u", (;), [41, 41, 41, 41, 41, 41, 41, 41], [41, 41, 41, 41, 41, 41, 41, 41]),
    ("ramp_u_neg", (scale=-3.0,), [49, 49, 49, 49, 49, 49, 49, 49],
     [49, 49, 49, 49, 49, 49, 49, 49]),
    ("ramp_v", (tex=:ramp_v, light=(0.2, 1.0, 1.0)), [41, 41, 41, 41, 41, 41, 41, 41],
     [41, 41, 41, 41, 41, 41, 41, 41]),
    ("ramp_u_phong", (kind=:phong,), [41, 41, 41, 41, 41, 41, 41, 41],
     [41, 41, 41, 41, 41, 41, 41, 41]),
    ("ramp_u_std", (kind=:standard,), [40, 40, 40, 40, 40, 40, 40, 40],
     [40, 40, 40, 40, 40, 40, 40, 40]),
    ("wave", (tex=:wave, scale=2.0), [37, 36, 36, 35, 36, 36, 37, 39],
     [37, 36, 36, 35, 36, 36, 37, 38]),
    ("wave_persp", (tex=:wave, scale=2.0, perspective=true, camera_z=4.0, angle_y=0.3),
     [49, 46, 43, 42, 43, 47, 53, 58], [51, 47, 44, 43, 43, 46, 52, 57]),
    ("ramp_tilted", (angle_y=0.5, angle_x=0.3, light=(-0.5, 0.2, 1.0)),
     [36, 36, 36, 36, 36, 36, 36, 36], [36, 36, 36, 36, 36, 36, 36, 36]),
]

@testset "bump_map keywords" begin
    # MeshLambertMaterial.js / MeshPhongMaterial.js / MeshStandardMaterial.js:
    # bumpMap null, bumpScale 1.
    for Material in (MeshLambertMaterial, MeshPhongMaterial, MeshStandardMaterial,
                     MeshPhysicalMaterial)
        m = Material()
        @test m.bump_map === nothing
        @test m.bump_scale == 1.0
        @test_throws ArgumentError Material(bump_map=_bump_texture(:ramp_u), bump_scale=NaN)
        @test_throws ArgumentError Material(bump_map=ones(2, 2, 3))
        tinted = Diff3D._with_vertex_color(
            Material(bump_map=_bump_texture(:ramp_u), bump_scale=2.5), Color3(0.5, 0.5, 0.5))
        @test tinted.bump_map isa Texture && tinted.bump_scale == 2.5
    end
end

@testset "CPU bump mapping matches three.js perturbNormalArb" begin
    # The rasterizer forms dFdx/dFdy of the bump UV and position from the
    # triangle's screen Jacobian (analytic one-pixel steps) where the GPU uses
    # finite differences across a 2×2 quad; both agree for these planar
    # scenes up to the 8-bit framebuffer quantisation and the perspective
    # second-order term, hence a 2-byte tolerance.
    for (name, keywords, row8, row9) in _BUMP_CASES
        scene, camera, _ = _bump_scene(; keywords...)
        target = RenderTarget(16, 16)
        render!(target, scene, camera)       # bump forces per-pixel shading
        image = Int.(render_to_rgb8(target))
        got8 = image[8, 5:12, 1]
        got9 = image[9, 5:12, 1]
        @test maximum(abs.(got8 .- row8)) <= 2 && maximum(abs.(got9 .- row9)) <= 2 ||
              (println("bump case $name: $got8 / $got9 vs $row8 / $row9"); false)
        smooth = RenderTarget(16, 16)
        render!(smooth, scene, camera; shading=:smooth)
        @test smooth.color == target.color
        pooled = RenderTarget(16, 16)
        render_pooled!(pooled, scene, camera, RenderCache())
        @test pooled.color == target.color
        tiled = RenderTarget(16, 16)
        render_tiled!(tiled, scene, camera; tiles=3)
        @test tiled.color == target.color
    end
    # Heights are data: like normal-map texels they are read raw whatever the
    # texture's colorspace (the oracle's DataTexture uses NoColorSpace).
    srgb_scene, srgb_camera, _ = _bump_scene(tex=:wave, scale=2.0)
    linear_scene, _, linear_mesh = _bump_scene(tex=:wave, scale=2.0)
    linear_mesh.material = MeshLambertMaterial(color=Color3(0.8, 0.8, 0.8),
        bump_map=_bump_texture(:wave; colorspace=:linear), bump_scale=2.0)
    a = RenderTarget(16, 16); render!(a, srgb_scene, srgb_camera)
    b = RenderTarget(16, 16); render!(b, linear_scene, srgb_camera)
    @test a.color == b.color
    # A normal map takes precedence (normal_fragment_maps.glsl.js:35).
    scene, camera, mesh = _bump_scene()
    flat_normal = Texture(fill(0.5, 2, 2, 3) .+ reshape([0.0, 0.0, 0.5], 1, 1, 3))
    with_normal = Mesh(mesh.geometry, MeshLambertMaterial(color=Color3(0.8, 0.8, 0.8),
                       normal_map=flat_normal, bump_map=_bump_texture(:ramp_u),
                       bump_scale=3.0))
    without_bump = Mesh(mesh.geometry, MeshLambertMaterial(color=Color3(0.8, 0.8, 0.8),
                        normal_map=flat_normal))
    function single(object)
        s = Scene(background=Color3(0.0, 0.0, 0.0))
        add!(s, DirectionalLight(position=Vec3(1.0, 0.3, 1.0)))
        add!(s, object)
        t = RenderTarget(16, 16)
        render!(t, s, camera; shading=:smooth)
        return t.color
    end
    @test single(with_normal) == single(without_bump)
end

@testset "bump_map outside the per-pixel CPU path is rejected" begin
    scene, camera, mesh = _bump_scene()
    @test_throws ArgumentError render_msaa!(RenderTarget(8, 8), scene, camera; samples=4)
    @test_throws ArgumentError soft_render_scene(scene, camera, 8, 8)
    # The WebGL export perturbs the normal per pixel as well (test/deepdebug_viewer.jl).
    @test occursin("\"bumpScale\":", Diff3D._web_case_json(
        WebGLExportCase("b", "B", "", scene; camera=camera)))
    mesh.flat_shading = true
    @test_throws ArgumentError render!(RenderTarget(8, 8), scene, camera)
    instanced_scene = Scene()
    add!(instanced_scene, InstancedMesh(PlaneGeometry(width=1.0, height=1.0),
                                        MeshLambertMaterial(bump_map=_bump_texture(:ramp_u)), 2))
    @test_throws ArgumentError render!(RenderTarget(8, 8), instanced_scene, camera)
    @test_throws ArgumentError render_pooled!(RenderTarget(8, 8), instanced_scene, camera,
                                              RenderCache())
    @test_throws ArgumentError render_tiled!(RenderTarget(8, 8), instanced_scene, camera)
end

function _bump_perturb_allocations(texture)
    n = Vec3(0.0, 0.0, 1.0)
    dx = Vec3(0.125, 0.0, 0.0)
    dy = Vec3(0.0, 0.125, 0.0)
    Diff3D._perturb_normal_bump(n, texture, 2.0, 0.4, 0.6, 1 / 32, 0.0, 0.0, 1 / 32, dx, dy, 1.0)
    return @allocated Diff3D._perturb_normal_bump(n, texture, 2.0, 0.4, 0.6, 1 / 32, 0.0,
                                                   0.0, 1 / 32, dx, dy, 1.0)
end

@testset "Bump perturbation is allocation-free and generic" begin
    texture = _bump_texture(:wave)
    if Base.JLOptions().opt_level > 0
        @test _bump_perturb_allocations(texture) == 0
    end
    # A degenerate footprint keeps a finite normal instead of NaN.
    zero_step = Vec3(0.0, 0.0, 0.0)
    flat = Diff3D._perturb_normal_bump(Vec3(0.0, 0.0, 1.0), texture, 2.0, 0.4, 0.6,
                                       0.0, 0.0, 0.0, 0.0, zero_step, zero_step, 1.0)
    @test all(isfinite, (flat.x, flat.y, flat.z))
end

# ---------------------------------------------------------------------------
# (d) Displacement maps
# ---------------------------------------------------------------------------

# 3×3 height texture of the three.js oracle (DataTexture, NoColorSpace, linear
# filter, clamp). Data row y (from the bottom, v = 0) holds these bytes;
# Diff3D storage rows count from the top. A 2×2-segment plane's vertices sit
# exactly on texel centres or clamped edges, so each vertex reads one byte.
const _DISP_ROWS = [[0, 128, 255], [64, 255, 32], [200, 10, 100]]

function _displacement_texture()
    data = zeros(3, 3, 3)
    for y in 0:2, x in 0:2
        data[3 - y, x + 1, :] .= _DISP_ROWS[y + 1][x + 1] / 255
    end
    return Texture(data; wrap_s=:clamp, wrap_t=:clamp, filter=:bilinear)
end

# The positions displacementmap_vertex.glsl.js produces for that plane.
function _manually_displaced_plane(scale, bias)
    geo = PlaneGeometry(width=2.0, height=2.0, width_segments=2, height_segments=2)
    positions = copy(geo.positions)
    for i in 1:geo.n_vertices
        x = round(Int, 2 * geo.uvs[2i - 1])
        y = round(Int, 2 * geo.uvs[2i])
        positions[3i] += _DISP_ROWS[y + 1][x + 1] / 255 * scale + bias
    end
    return BufferGeometry(positions, copy(geo.normals), copy(geo.uvs), copy(geo.indices),
                          geo.n_vertices, geo.n_faces)
end

function _displacement_camera()
    camera = PerspectiveCamera(fov=deg2rad(50.0), aspect=1.0, near=0.1, far=20.0)
    camera.position = Vec3(2.5, 1.5, 3.0)
    look_at!(camera, Vec3(0.0, 0.0, 0.0))
    return camera
end

# three.js r186 oracle: 32×32 red-channel masks (> 128) of an emissive
# MeshLambertMaterial plane, PlaneGeometry(2, 2, 2, 2), side DoubleSide.
const _DISP_ORACLE = Dict(
    (0.8, -0.1) => ["00000000000000000000000000000000",
 "00000000000000000000000000000000",
 "00000000000000000000000000000000",
 "00000000000000000000000000000000",
 "00000000000000000000000000000000",
 "00000000000000000000000000000000",
 "00000000000000000000000000000000",
 "00000001111110000000000000000000",
 "00000001111111111111100000000000",
 "00000000111111111111111000000000",
 "00000000111111111111111000000000",
 "00000000011111111111111000000000",
 "00000000011111111111111000000000",
 "00000000011111111111111000000000",
 "00000000001111111111111000000000",
 "00000000001111111111111000000000",
 "00000000001111111111111000000000",
 "00000000000111111111111000000000",
 "00000000000111111111111000000000",
 "00000000000111111111111000000000",
 "00000000000111111111111000000000",
 "00000000000011111111110000000000",
 "00000000000001111111110000000000",
 "00000000000000111111100000000000",
 "00000000000000011111100000000000",
 "00000000000000001111100000000000",
 "00000000000000000111000000000000",
 "00000000000000000111000000000000",
 "00000000000000000011000000000000",
 "00000000000000000000000000000000",
 "00000000000000000000000000000000",
 "00000000000000000000000000000000"],
    (-0.6, 0.2) => ["00000000000000000000000000000000",
 "00000000000000000000000000000000",
 "00000000000000000000000000000000",
 "00000000000000000000000000000000",
 "00000000000000000000000000000000",
 "00000000000000000000000000000000",
 "00000000000000000000000000000000",
 "00000000000111000000000000000000",
 "00000000000111111111111100000000",
 "00000000000111111111111100000000",
 "00000000000111111111111100000000",
 "00000000000111111111111100000000",
 "00000000000111111111111100000000",
 "00000000001111111111111100000000",
 "00000000001111111111111000000000",
 "00000000001111111111111000000000",
 "00000000001111111111111000000000",
 "00000000001111111111111000000000",
 "00000000001111111111111000000000",
 "00000000001111111111111000000000",
 "00000000001111111111111000000000",
 "00000000000111111111111100000000",
 "00000000000000011111111100000000",
 "00000000000000000000111100000000",
 "00000000000000000000000000000000",
 "00000000000000000000000000000000",
 "00000000000000000000000000000000",
 "00000000000000000000000000000000",
 "00000000000000000000000000000000",
 "00000000000000000000000000000000",
 "00000000000000000000000000000000",
 "00000000000000000000000000000000"]
)

@testset "displacement_map keywords" begin
    # MeshStandardMaterial.js / MeshLambertMaterial.js / MeshPhongMaterial.js:
    # displacementMap null, displacementScale 1, displacementBias 0.
    for Material in (MeshLambertMaterial, MeshPhongMaterial, MeshStandardMaterial,
                     MeshPhysicalMaterial)
        m = Material()
        @test m.displacement_map === nothing
        @test m.displacement_scale == 1.0 && m.displacement_bias == 0.0
        @test_throws ArgumentError Material(displacement_map=ones(2, 2, 3))
        @test_throws ArgumentError Material(displacement_scale=Inf)
        @test_throws ArgumentError Material(displacement_bias=NaN)
        tinted = Diff3D._with_vertex_color(
            Material(displacement_map=_displacement_texture(), displacement_scale=0.5,
                     displacement_bias=0.1), Color3(0.5, 0.5, 0.5))
        @test tinted.displacement_map isa Texture && tinted.displacement_scale == 0.5 &&
              tinted.displacement_bias == 0.1
    end
end

@testset "CPU displacement matches three.js displacementmap_vertex" begin
    camera = _displacement_camera()
    for ((scale, bias), oracle) in _DISP_ORACLE
        scene = Scene(background=Color3(0.0, 0.0, 0.0))
        add!(scene, Mesh(PlaneGeometry(width=2.0, height=2.0, width_segments=2,
                                       height_segments=2),
                         MeshLambertMaterial(color=Color3(0.0, 0.0, 0.0),
                                             emissive=Color3(1.0, 0.0, 0.0), side=:double,
                                             displacement_map=_displacement_texture(),
                                             displacement_scale=scale,
                                             displacement_bias=bias)))
        target = RenderTarget(32, 32)
        render!(target, scene, camera)
        image = render_to_rgb8(target)
        mismatches = sum(r -> count(c -> (image[r, c, 1] > 128) != (oracle[r][c] == '1'),
                                      1:32), 1:32)
        # Only silhouette pixels whose centre lies within rounding of an edge
        # may differ between the GL and CPU coverage rules.
        @test mismatches <= 3 || (println("displacement $scale/$bias: $mismatches"); false)
    end
end

@testset "Every CPU path and the shadow pass draw the displaced surface" begin
    texture = _displacement_texture()
    function scene_with(geometry, material)
        scene = Scene(background=Color3(0.1, 0.1, 0.1))
        add!(scene, AmbientLight(intensity=0.2))
        add!(scene, DirectionalLight(position=Vec3(1.0, 3.0, 2.0), cast_shadow=true))
        ground = Mesh(PlaneGeometry(width=6.0, height=6.0),
                      MeshLambertMaterial(color=Color3(0.8, 0.8, 0.8)); receive_shadow=true)
        ground.rotation = Euler(-pi / 2, 0.0, 0.0)
        ground.position = Vec3(0.0, -1.2, 0.0)
        add!(scene, ground)
        mesh = Mesh(geometry, material; cast_shadow=true)
        mesh.rotation = Euler(-1.1, 0.0, 0.2)
        add!(scene, mesh)
        return scene, mesh
    end
    camera = _displacement_camera()
    for Material in (MeshLambertMaterial, MeshStandardMaterial)
        displaced, displaced_mesh = scene_with(
            PlaneGeometry(width=2.0, height=2.0, width_segments=2, height_segments=2),
            Material(color=Color3(0.9, 0.5, 0.2), side=:double, displacement_map=texture,
                     displacement_scale=0.8, displacement_bias=-0.1))
        manual, _ = scene_with(_manually_displaced_plane(0.8, -0.1),
                               Material(color=Color3(0.9, 0.5, 0.2), side=:double))
        renders = (
            (t, s) -> render!(t, s, camera),
            (t, s) -> render!(t, s, camera; shading=:smooth),
            (t, s) -> render!(t, s, camera; shadows=true),
            (t, s) -> render!(t, s, camera; cache=RenderCache()),
            (t, s) -> render_pooled!(t, s, camera, RenderCache()),
            (t, s) -> render_tiled!(t, s, camera; tiles=3),
            (t, s) -> render_msaa!(t, s, camera; samples=4, shadows=true),
        )
        for draw in renders
            a = RenderTarget(24, 24); draw(a, displaced)
            b = RenderTarget(24, 24); draw(b, manual)
            @test a.color == b.color
        end
        @test soft_render_scene(displaced, camera, 12, 12) ==
              soft_render_scene(manual, camera, 12, 12)
        # Mesh.raycast tests the scene geometry, without displacement.
        # The undisplaced plane z = 0 lies 5 units below the ray origin (the
        # displaced vertices around (0.3, 0.15) move by 0.0004 to 0.7).
        upright = Mesh(displaced_mesh.geometry, displaced_mesh.material)
        hits = raycast(Raycaster(Vec3(0.3, 0.15, 5.0), Vec3(0.0, 0.0, -1.0)), upright)
        @test length(hits) == 1 && isapprox(hits[1].distance, 5.0; atol=1e-12)
    end
    # Without a map the scale and bias change nothing.
    plain, _ = scene_with(PlaneGeometry(width=2.0, height=2.0),
                          MeshLambertMaterial(displacement_scale=3.0, displacement_bias=1.0))
    reference, _ = scene_with(PlaneGeometry(width=2.0, height=2.0), MeshLambertMaterial())
    a = RenderTarget(16, 16); render!(a, plain, camera; shadows=true)
    b = RenderTarget(16, 16); render!(b, reference, camera; shadows=true)
    @test a.color == b.color
end

@testset "Displaced proxies keep the render order of their mesh" begin
    # Two overlapping transparent planes without depth testing, so the draw
    # order alone decides which lies on top; render_order draws the nearer one
    # first, against the back-to-front sort. A zero-scale displacement map
    # leaves the geometry unchanged, so the image must equal the undisplaced
    # one: a proxy that dropped render_order would be drawn in sort order.
    flat_map = Texture(fill(0.5, 2, 2, 3); colorspace=:linear, filter=:nearest)
    camera = PerspectiveCamera(fov=pi / 3, aspect=1.0, near=0.1, far=20.0)
    camera.position = Vec3(0.0, 0.0, 5.0)
    function layered(displaced::Bool)
        scene = Scene(background=Color3(0.0, 0.0, 0.0))
        kw = displaced ? (displacement_map=flat_map, displacement_scale=0.0) : (;)
        near = Mesh(PlaneGeometry(width=2.0, height=2.0),
                    MeshLambertMaterial(; color=Color3(1.0, 0.0, 0.0), opacity=0.5,
                                        transparent=true, depth_test=false,
                                        emissive=Color3(1.0, 0.0, 0.0), kw...))
        near.position = Vec3(0.0, 0.0, 1.0); near.render_order = -9
        far = Mesh(PlaneGeometry(width=2.0, height=2.0),
                   MeshBasicMaterial(color=Color3(0.0, 0.0, 1.0), opacity=0.5, transparent=true,
                                     depth_test=false))
        far.render_order = -5
        add!(scene, near); add!(scene, far)
        return scene
    end
    for draw in ((t, s) -> render!(t, s, camera),
                 (t, s) -> render!(t, s, camera; shading=:smooth),
                 (t, s) -> render!(t, s, camera; cache=RenderCache()))
        a = RenderTarget(16, 16); draw(a, layered(true))
        b = RenderTarget(16, 16); draw(b, layered(false))
        @test a.color == b.color
        # render_order -9 < -5: the near red plane is drawn first, blue over
        # it; at render order 0 the near plane would sort last.
        @test a.color[8, 8, 3] > a.color[8, 8, 1]
    end
    group = Group(); group.render_order = 4
    mesh = Mesh(PlaneGeometry(), MeshLambertMaterial(displacement_map=flat_map))
    mesh.render_order = -3
    add!(group, mesh)
    proxies = Diff3D._prepare_displaced_render_meshes!([mesh])
    @test proxies[1] !== mesh
    @test Diff3D._render_order_key(proxies[1]) == Diff3D._render_order_key(mesh) == (4.0, -3.0)
end

@testset "Displacement uses the direction of finite normals and the selected UV buffer" begin
    plane = PlaneGeometry()
    texture = _displacement_texture()
    material = MeshLambertMaterial(displacement_map=texture)
    plane.normals[3:3:end] .= [1e-300, 1e300, 0.0, -1.0]
    texture.tex_coord = 1
    # A UV2 texel with height 1 at every vertex, irrespective of primary UVs.
    set_attribute!(plane, :uv2, fill(0.5f0, 8), 2)
    @test Diff3D._displacement_heights(plane, material) == ones(4)
    @test Diff3D._displaced_geometry(plane, material).positions[3:3:end] ==
          [1.0, 1.0, 0.0, -1.0]
    @test all(iszero, plane.positions[3:3:end])
end

@testset "Renderers validate edited geometry before displacement or smooth draws" begin
    camera = PerspectiveCamera()
    target = RenderTarget(8, 8)
    material = MeshLambertMaterial(displacement_map=_displacement_texture())
    for object in (Mesh(PlaneGeometry(), material), InstancedMesh(PlaneGeometry(), material, 1))
        scene = Scene()
        add!(scene, object)
        pop!(object.geometry.positions)
        @test_throws ArgumentError render!(target, scene, camera)
        @test_throws ArgumentError render_pooled!(target, scene, camera, RenderCache())
        @test_throws ArgumentError render_tiled!(target, scene, camera; tiles=2)
        @test_throws ArgumentError soft_render_scene(scene, camera, 8, 8)
        @test_throws ArgumentError compute_shadow_map(scene, DirectionalLight(); resolution=8)
    end
    scene = Scene()
    plane = PlaneGeometry()
    add!(scene, Mesh(plane, MeshLambertMaterial(); flat_shading=false))
    cache = RenderCache()
    tiles = [RenderCache(), RenderCache()]
    render_pooled!(target, scene, camera, cache)
    render_tiled!(target, scene, camera; tiles=2, cache=tiles)
    plane.indices[1] = plane.n_vertices + 1
    @test_throws ArgumentError render_pooled!(target, scene, camera, cache)
    @test_throws ArgumentError render_tiled!(target, scene, camera; tiles=2, cache=tiles)
end

@testset "displacement_map in the WebGL export and on instances" begin
    texture = _displacement_texture()
    material = MeshLambertMaterial(displacement_map=texture, displacement_scale=0.8,
                                   displacement_bias=-0.1)
    camera = _displacement_camera()
    # Compared as numbers: the displaced zero coordinates are +0.0 where the
    # generator wrote -0.0 (GLSL's `transformed += ...` does the same).
    positions(json) = parse.(Float64, split(match(r"\"positions\":\[([^\]]*)\]", json)[1], ','))
    displaced = Scene()
    add!(displaced, Mesh(PlaneGeometry(width=2.0, height=2.0, width_segments=2,
                                       height_segments=2), material))
    manual = Scene()
    add!(manual, Mesh(_manually_displaced_plane(0.8, -0.1), MeshLambertMaterial()))
    @test positions(Diff3D._web_case_json(WebGLExportCase("d", "D", "", displaced;
                                                          camera=camera))) ==
          positions(Diff3D._web_case_json(WebGLExportCase("d", "D", "", manual;
                                                          camera=camera)))
    # A morphed mesh exports undisplaced positions and the height of each vertex.
    morphed = Scene()
    add!(morphed, Mesh(PlaneGeometry(), material; morph_target_influences=[0.0]))
    @test occursin("\"displacement\":[", Diff3D._web_case_json(
        WebGLExportCase("d", "D", "", morphed; camera=camera)))

    # Instances draw the displaced geometry: the same pixels as instances of the
    # plane displaced by hand, in colour, shadows and the export.
    function instances(geometry, mat)
        scene = Scene()
        mesh = InstancedMesh(geometry, mat, [mat4_translation(-0.4, 0.1, 0.0) * mat4_scaling(0.6, 0.6, 0.6),
                                             mat4_translation(0.5, -0.2, 0.3) * mat4_scaling(0.5, 0.5, 0.5)];
                             cast_shadow=true, receive_shadow=true)
        add!(scene, mesh)
        light = DirectionalLight(position=Vec3(1.0, 2.0, 3.0), cast_shadow=true)
        add!(scene, light)
        return scene, light
    end
    plane = PlaneGeometry(width=2.0, height=2.0, width_segments=2, height_segments=2)
    mapped, light = instances(plane, material)
    manual, manual_light = instances(_manually_displaced_plane(0.8, -0.1), MeshLambertMaterial())
    original = copy(plane.positions)
    draw(f, scene) = (target = RenderTarget(48, 48); f(target, scene); (copy(target.color), copy(target.depth)))
    for f in ((t, s) -> render!(t, s, camera; shadows=true),
              (t, s) -> render!(t, s, camera; cache=RenderCache()),
              (t, s) -> render_pooled!(t, s, camera, RenderCache()),
              (t, s) -> render_tiled!(t, s, camera; tiles=2))
        @test draw(f, mapped) == draw(f, manual)
    end
    flat, _ = instances(plane, MeshLambertMaterial())
    plain = (t, s) -> render!(t, s, camera)
    @test draw(plain, mapped) != draw(plain, flat)
    @test soft_render_scene(mapped, camera, 16, 16) == soft_render_scene(manual, camera, 16, 16)
    @test compute_shadow_map(mapped, light; resolution=64).depth ==
          compute_shadow_map(manual, manual_light; resolution=64).depth
    web(scene) = positions(Diff3D._web_case_json(WebGLExportCase("d", "D", "", scene; camera=camera)))
    @test web(mapped) == web(manual)
    @test plane.positions == original
    # A fresh displaced geometry must not discard the cached material for
    # every instance. In-place colour edits still need to affect the image.
    cache = RenderCache()
    cached = (t, s) -> render!(t, s, camera; cache)
    before = draw(cached, mapped)
    materials = only(cache.instanced_materials).materials
    batch = only(collect_instanced(mapped))
    set_instance_color!(batch, 1, Color3(0.25, 0.5, 0.75))
    after = draw(cached, mapped)
    @test after != before
    @test after == draw(plain, mapped)
    @test only(cache.instanced_materials).materials === materials
    points = Scene()
    add!(points, InstancedMesh(PlaneGeometry(), material, 2; draw_mode=:points))
    @test_throws ArgumentError render!(RenderTarget(8, 8), points, camera)
    # The same unsupported draw mode in a hidden subtree has no caster.
    hidden = Group()
    hidden.visible = false
    add!(hidden, only(collect_instanced(points)))
    add!(points, hidden)
    @test all(isinf, compute_shadow_map(points, light; resolution=8).depth)
end

# ---------------------------------------------------------------------------
# (e) alphaHash: alphahash_pars_fragment.glsl.js and alphahash_fragment.glsl.js
# (`if ( diffuseColor.a < getAlphaHashThreshold( vPosition ) ) discard;`, with
# vPosition = the undeformed `position` attribute, begin_vertex.glsl.js:6).
# ---------------------------------------------------------------------------

function _alpha_hash_scene(material; offset=Vec3(0.0, 0.0, 0.0))
    scene = Scene(background=Color3(0.0, 0.0, 0.0))
    mesh = Mesh(PlaneGeometry(width=2.0, height=2.0), material)
    mesh.position = offset
    add!(scene, mesh)
    camera = PerspectiveCamera(fov=deg2rad(50), aspect=1.0, near=0.1, far=20.0)
    camera.position = Vec3(0.0, 0.0, 2.2) + offset
    look_at!(camera, offset)
    return scene, camera
end

_alpha_hash_mask(rt) = [rt.color[y, x, 1] > 0.5 for y in 1:rt.height, x in 1:rt.width]

@testset "alpha_hash keywords" begin
    for M in (MeshBasicMaterial, MeshLambertMaterial, MeshPhongMaterial,
              MeshStandardMaterial, MeshPhysicalMaterial)
        @test M().alpha_hash === false           # Material.js: alphaHash = false
        material = M(alpha_hash=true, opacity=0.5)
        @test material.alpha_hash === true
        @test M((getfield(material, f) for f in fieldnames(M))...).alpha_hash === true
        @test_throws ArgumentError M(alpha_hash=1)
    end
    @test_throws ArgumentError MeshLambertMaterial(alpha_hash=true, wireframe=true)
end

@testset "alpha_hash threshold is three.js getAlphaHashThreshold" begin
    # Oracle: alphahash_pars_fragment.glsl.js transcribed line for line to
    # float64 JavaScript and run in Node (Math.sin, Math.floor, Math.log2).
    # hash2D multiplies a sine by 1e4 twice over, so last-bit differences
    # between libm and V8 sines grow to about 1e-8.
    cases = [((0.3, -0.2, 0.1), (0.03, 0.0, 0.0), (0.0, 0.02, 0.0), 0.82985495442522073),
             ((-0.71, 0.45, 0.0), (0.031, 0.002, 0.0), (0.001, -0.029, 0.0), 0.79093788884226024),
             ((1.25, 2.5, -0.75), (0.004, 0.0, 0.001), (0.0, 0.006, 0.0), 0.12101081358508037),
             ((0.05, 0.07, 0.0), (0.0625, 0.0, 0.0), (0.0, 0.0625, 0.0), 0.47681620740090730)]
    for (p, dx, dy, expected) in cases
        @test Diff3D._alpha_hash_threshold(Vec3(p...), Vec3(dx...), Vec3(dy...)) ≈ expected atol = 1e-7
    end
    @test Diff3D._alpha_hash_threshold(Vec3(0.1, 0.2, 0.3), Vec3(0.0, 0.0, 0.0),
                                       Vec3(0.0, 0.0, 0.0)) == 1.0e-6
end

@testset "CPU alpha_hash matches three.js coverage on every triangle path" begin
    # three.js r186 in headless Chrome (SwiftShader), MeshBasicMaterial({color:
    # 0xffffff, opacity, alphaHash:true}) on PlaneGeometry(2,2), 64x64 canvas,
    # PerspectiveCamera(50, 1, 0.1, 20) at (0,0,2.2): covered pixels in the
    # central 32x32 block. The per-pixel pattern itself depends on the GPU's
    # float32 sin (the CPU agrees with it no better than chance, in float64 or
    # emulated float32), so the comparison is the covered fraction.
    three_coverage = Dict(0.25 => 249 / 1024, 0.5 => 504 / 1024, 0.75 => 759 / 1024)
    masks = Dict{Float64,Matrix{Bool}}()
    for (alpha, expected) in three_coverage
        material = MeshBasicMaterial(color=Color3(1.0, 1.0, 1.0), opacity=alpha, alpha_hash=true)
        scene, camera = _alpha_hash_scene(material)
        smooth = RenderTarget(64, 64); render!(smooth, scene, camera; shading=:smooth)
        mask = _alpha_hash_mask(smooth)
        masks[alpha] = mask
        @test abs(count(mask[17:48, 17:48]) / 1024 - expected) <= 0.04
        # alpha_hash forces the per-pixel path, so flat shading draws the same.
        flat = RenderTarget(64, 64); render!(flat, scene, camera; shading=:flat)
        @test flat.color == smooth.color
        pooled = RenderTarget(64, 64); render_pooled!(pooled, scene, camera, RenderCache())
        @test pooled.color == flat.color
        tiled = RenderTarget(64, 64); render_tiled!(tiled, scene, camera)
        @test tiled.color == flat.color
        cached = RenderTarget(64, 64); render!(cached, scene, camera; cache=RenderCache())
        @test cached.color == flat.color
        # Hashed in object space: moving the mesh and camera together keeps
        # the pattern (up to rounding at cell boundaries).
        moved_scene, moved_camera = _alpha_hash_scene(material; offset=Vec3(0.75, -0.5, 0.25))
        moved = RenderTarget(64, 64); render!(moved, moved_scene, moved_camera)
        @test count(_alpha_hash_mask(moved) .!= mask) <= 4
    end
    # One threshold per fragment: a higher alpha keeps every pixel a lower one did.
    @test all(masks[0.5] .>= masks[0.25]) && all(masks[0.75] .>= masks[0.5])
    # Lit materials discard the same fragments.
    lit = MeshLambertMaterial(color=Color3(0.0, 0.0, 0.0), emissive=Color3(1.0, 1.0, 1.0),
                              opacity=0.5, alpha_hash=true)
    scene, camera = _alpha_hash_scene(lit)
    rt = RenderTarget(64, 64); render!(rt, scene, camera)
    @test _alpha_hash_mask(rt) == masks[0.5]
end

@testset "alpha_hash is rejected where it cannot be honoured" begin
    material = MeshBasicMaterial(opacity=0.5, alpha_hash=true)
    scene, camera = _alpha_hash_scene(material)
    # render_msaa! would form the hash scale over subsamples.
    @test_throws "alpha_hash" render_msaa!(RenderTarget(8, 8), scene, camera; samples=2)
    @test_throws "alpha_hash" soft_render_scene(scene, camera, 8, 8)
    flat_mesh = Scene(); add!(flat_mesh, Mesh(PlaneGeometry(), material; flat_shading=true))
    @test_throws ArgumentError render!(RenderTarget(8, 8), flat_mesh, camera)
    instanced = Scene(); add!(instanced, InstancedMesh(PlaneGeometry(), material, 2))
    @test_throws ArgumentError render!(RenderTarget(8, 8), instanced, camera)
    @test_throws ArgumentError render_tiled!(RenderTarget(8, 8), instanced, camera)
    @test_throws ArgumentError Diff3D._web_case_json(
        WebGLExportCase("h", "H", "", instanced; camera=camera))
    # vPosition is the undeformed attribute; posed proxies would hash elsewhere.
    morphed = Scene()
    morph_geo = PlaneGeometry()
    set_attribute!(morph_geo, :morphPosition0, 2 .* morph_geo.positions, 3)
    add!(morphed, Mesh(morph_geo, material; morph_target_influences=[0.5]))
    displaced = Scene()
    add!(displaced, Mesh(PlaneGeometry(),
                         MeshLambertMaterial(alpha_hash=true, opacity=0.5,
                                             displacement_map=_displacement_texture())))
    for deformed in (morphed, displaced)
        @test_throws "alpha_hash is supported only" render!(RenderTarget(8, 8), deformed, camera)
        @test_throws "alpha_hash is supported only" render_pooled!(
            RenderTarget(8, 8), deformed, camera, RenderCache())
        @test_throws "alpha_hash is supported only" render_tiled!(
            RenderTarget(8, 8), deformed, camera)
        @test_throws "alpha_hash is supported only" Diff3D._web_case_json(
            WebGLExportCase("h", "H", "", deformed; camera=camera))
    end
end

@testset "alpha_hash in the WebGL export" begin
    scene, camera = _alpha_hash_scene(MeshBasicMaterial(opacity=0.5, alpha_hash=true))
    json = Diff3D._web_case_json(WebGLExportCase("h", "H", "", scene; camera=camera))
    @test occursin("\"alphaHash\":true", json)
    plain, _ = _alpha_hash_scene(MeshBasicMaterial(opacity=0.5))
    @test !occursin("alphaHash", Diff3D._web_case_json(WebGLExportCase("h", "H", "", plain;
                                                                       camera=camera)))
    # The viewer runs alphahash_pars_fragment verbatim on aPosition.
    html = mktempdir() do dir
        path = joinpath(dir, "hash.html")
        save_webgl_html(path, [WebGLExportCase("h", "H", "", scene; camera=camera)]; chrome=false)
        read(path, String)
    end
    @test occursin("float getAlphaHashThreshold(vec3 position)", html)
    @test occursin("vObjectPosition=aPosition;", html)
end

@testset "Exports without the round-3 material features keep the 2.1 viewer" begin
    page(scene; kw...) = mktempdir() do dir
        path = joinpath(dir, "p.html")
        save_webgl_html(path, [WebGLExportCase("p", "P", "", scene)]; kw...)
        read(path, String)
    end
    plain_scene() = (s = Scene(); add!(s, Mesh(BoxGeometry(), MeshPhongMaterial())); s)
    feature_scene(material) = (s = Scene(); g = Group(); add!(g, Mesh(BoxGeometry(), material));
                               add!(s, g); s)
    for chrome in (true, false)
        plain = page(plain_scene(); chrome=chrome)
        # Each feature splice has exactly one site in the 2.1 page, so the
        # rewrite neither misses nor duplicates code.
        for (needle, replacement) in Diff3D._WEB_MATERIAL_FEATURE_REWRITES
            @test count(needle, plain) == 1
            replacement isa AbstractString && @test !occursin(replacement, plain)
        end
        @test !occursin("uPremultipliedAlpha", plain)
        @test !occursin("getAlphaHashThreshold", plain)
        for material in (MeshBasicMaterial(blending=:additive),
                         MeshBasicMaterial(premultiplied_alpha=true),
                         MeshPhongMaterial(envmap=_env_cube()),
                         MeshLambertMaterial(opacity=0.5, alpha_hash=true))
            featured = page(feature_scene(material); chrome=chrome)
            for (needle, replacement) in Diff3D._WEB_MATERIAL_FEATURE_REWRITES
                replacement isa AbstractString && @test occursin(replacement, featured)
            end
            @test occursin("float getAlphaHashThreshold(vec3 position)", featured)
        end
    end
    # A default material deeper in the tree, or in an LOD level, does not
    # switch the viewer; a featured one there does.
    lod = LOD(); add_lod_level!(lod, 0.0, Mesh(BoxGeometry(), MeshBasicMaterial()))
    s = Scene(); add!(s, lod)
    @test !Diff3D._web_node_has_material_features(s)
    lod2 = LOD()
    add_lod_level!(lod2, 0.0, Mesh(BoxGeometry(), MeshBasicMaterial(blending=:multiply,
                                                                   premultiplied_alpha=true)))
    s2 = Scene(); add!(s2, lod2)
    @test Diff3D._web_node_has_material_features(s2)

    # One object can be shared across several thresholds. Nested levels
    # must be visited once through their scene links, including hidden levels
    # that the viewer can select later and ordinary children of an LOD.
    map = Texture(fill(0.65, 2, 2, 3); colorspace=:srgb)
    featured_level = Mesh(BoxGeometry(), MeshStandardMaterial(; map, dithering=true))
    featured_level.visible = false
    node = featured_level
    for _ in 1:8
        lod = LOD()
        add_lod_level!(lod, 0.0, node)
        add_lod_level!(lod, 1.0, node)
        node = lod
    end
    add!(node, Mesh(BoxGeometry(), MeshBasicMaterial()))
    nested = add!(Scene(), node)
    visits = Ref(0)
    found = Diff3D._web_node_any_material(nested) do _
        visits[] += 1
        false
    end
    @test !found
    @test visits[] == 2
    nested_page = page(nested)
    @test occursin("srgbUpload(t)", nested_page)
    @test occursin("uMatDither", nested_page)

    stale = LOD()
    push!(stale.levels, first(node.levels))
    @test_throws ArgumentError page(add!(Scene(), stale))
end

# ---------------------------------------------------------------------------
# (g) Smaller parity items.
# ---------------------------------------------------------------------------

@testset "IES angle gradients are finite on the luminaire axis" begin
    # A knot below 0 degrees puts the on-axis angle inside the interpolated
    # range, where acosd(1)'s infinite partial used to give NaN gradients.
    profile = IESProfile([-10.0, 0.0, 30.0, 90.0], [80.0, 100.0, 60.0, 0.0])
    spot = SpotLight(position=Vec3(0.0, 2.0, 0.0), target=Vec3(0.0, 0.0, 0.0),
                     angle=1.2, ies_profile=profile)
    point = PointLight(position=Vec3(0.0, 2.0, 0.0), ies_profile=profile)
    for light in (spot, point)
        f(x) = light_contribution(light, Vec3(x, 0.0, 0.0))[2]
        # On the axis the angle is a cone point; f is even in x, so its central
        # difference, and the gradient, are 0.
        @test ForwardDiff.derivative(f, 0.0) == 0.0
        @test reverse_gradient(v -> f(v[1]), [0.0])[1] == 0.0
        h = 1e-6
        for x0 in (1e-9, 1e-4, 0.3, 0.7)
            # The central difference must not straddle the axis, so x0 = 1e-9
            # is checked against the analytic slope below instead.
            forward = ForwardDiff.derivative(f, x0)
            @test isfinite(forward)
            @test forward ≈ reverse_gradient(v -> f(v[1]), [x0])[1] rtol = 1e-10
            if x0 > h
                fd = (f(x0 + h) - f(x0 - h)) / (2h)
                @test forward ≈ fd rtol = 1e-5
            end
        end
        # Just off the axis: θ = atand(x, 2) grows at (180 / π) / 2 degrees per
        # unit x, the normalized candela falls (100 - 60) / 30 / 100 per degree
        # on the [0, 30] knot interval, and the falloff is 1 / 2^2.
        slope = -(40.0 / 30.0) / 100.0 * (180 / π) / 2 / 4
        @test ForwardDiff.derivative(f, 1e-9) ≈ slope rtol = 1e-6
        # The angle itself is unchanged away from the axis.
        @test f(0.7) ≈ ies_intensity(profile, atand(0.7, 2.0)) /
                      (0.7^2 + 4.0) rtol = 1e-12
    end
end

@testset "IES angles of plain floats are the 2.0 acosd, bit for bit" begin
    # The atan form serves derivative types only; Float64 light directions keep
    # the 2.0 expression so IES-lit images do not move by rounding.
    mismatches = 0
    for i in 1:2000
        t, p = 0.37 * i, 0.91 * i
        a = normalize(Vec3(sin(t) * cos(p), sin(t) * sin(p), cos(t)))
        b = normalize(Vec3(cos(1.3i), -0.2 + sin(0.7i), 0.4))
        Diff3D._ies_vertical_angle(a, b) === acosd(clamp(dot(a, b), -1.0, 1.0)) ||
            (mismatches += 1)
    end
    @test mismatches == 0
    a32 = normalize(Vec3{Float32}(0.3f0, -0.8f0, 0.5f0))
    b64 = normalize(Vec3(0.1, -1.0, 0.2))
    @test Diff3D._ies_vertical_angle(a32, b64) === acosd(clamp(dot(a32, b64), -1.0, 1.0))
end

function _instanced_alloc_scene(n_objects, material)
    scene = Scene()
    for k in 1:n_objects
        im = InstancedMesh(BoxGeometry(), material, 3)
        for i in 1:3
            set_instance_matrix!(im, i, mat4_translation(0.3 * i - 1.0, 0.2 * k - 0.5, 0.0))
        end
        add!(scene, im)
    end
    add!(scene, DirectionalLight(position=Vec3(1.0, 2.0, 3.0)))
    camera = PerspectiveCamera(fov=deg2rad(60), aspect=1.0, near=0.1, far=50.0)
    camera.position = Vec3(0.0, 0.0, 6.0)
    look_at!(camera, Vec3(0.0, 0.0, 0.0))
    return scene, camera
end

function _instanced_frame_bytes(n_objects, material, shading)
    scene, camera = _instanced_alloc_scene(n_objects, material)
    rt = RenderTarget(48, 48)
    cache = RenderCache()
    frame() = (render!(rt, scene, camera; shading=shading, cache=cache); nothing)
    frame(); frame()
    return minimum(@allocated(frame()) for _ in 1:5)
end

@testset "Opaque InstancedMesh draws add no per-object allocation" begin
    # The untyped InstancedMesh material used to reach the draw through a
    # dynamic call that boxed its matrices and scalars: 784 B per
    # InstancedMesh per frame on Julia 1.13, flat and smooth alike.
    if Base.JLOptions().opt_level > 0
        for material in (MeshLambertMaterial(), MeshStandardMaterial(), MeshBasicMaterial()),
            shading in (:flat, :smooth)
            @test _instanced_frame_bytes(4, material, shading) ==
                  _instanced_frame_bytes(1, material, shading)
        end
    end
end

function _texture_track_bytes(material)
    times = collect(range(0.0, 2.0; length=24))
    mesh = Mesh(BoxGeometry(), material)
    track = NumberKeyframeTrack(mesh, "material.map.offset.x", times, sin.(times))
    mixer = AnimationMixer(AnimationClip("offset", AbstractKeyframeTrack[track]))
    mixer_update!(mixer, 0.016)
    mixer_update!(mixer, 0.016)
    return @allocated mixer_update!(mixer, 0.016)
end

@testset "Texture-transform tracks do not allocate on any mesh material" begin
    # The 2.1 fields take MeshLambert/Phong/Standard past 32 fields, where
    # hasproperty's scan of the propertynames tuple is no longer folded and
    # allocated on every update (272-544 B; MeshPhysicalMaterial already did).
    if Base.JLOptions().opt_level > 0
        for Material in (MeshBasicMaterial, MeshLambertMaterial, MeshPhongMaterial,
                         MeshStandardMaterial, MeshPhysicalMaterial)
            @test _texture_track_bytes(Material(map=Texture(ones(2, 2, 3)))) == 0
        end
    end
    @test Diff3D._material_has_field(MeshPhysicalMaterial(), :map)
    @test Diff3D._material_has_field(MeshStandardMaterial(), :displacement_map)
    @test !Diff3D._material_has_field(MeshBasicMaterial(), :roughness_map)
end
