using Test, Diff3D

# Render parity, round 2: the CPU renderers and the exported WebGL viewer against three.js
# r186. Pixel differences cited beside the expectations were measured in headless Chromium
# (SwiftShader) against a hand-written three.js r186 page of the same scene, comparing the
# interior pixels (5x5 neighbourhood inside the object) of 200x200 images; the viewer and
# three.js both antialias, render! does not.

# The exported page for `cases`, as save_webgl_html writes it.
function _rp2_page(cases)
    mktempdir() do dir
        path = joinpath(dir, "page.html")
        save_webgl_html(path, cases; chrome=false)
        return read(path, String)
    end
end

# A uniform normal-map texture holding the tangent-space normal `n` (each component in
# [-1, 1], stored as n*0.5+0.5).
_rp2_normal_texture(n; kwargs...) =
    Texture(cat(fill(0.5 + 0.5 * n[1], 4, 4), fill(0.5 + 0.5 * n[2], 4, 4),
                fill(0.5 + 0.5 * n[3], 4, 4); dims=3); colorspace=:linear, kwargs...)

# Centre pixel of a 2x2 plane facing a camera on +z (looking down -z, so world equals view
# space), lit by one directional light, drawn with `material`; and the colour shade_face
# gives the same material for the normal `expected`.
function _rp2_plane_pixel(material; scale=Vec3(1.0, 1.0, 1.0), tangent=nothing,
                          shading=:smooth)
    geo = PlaneGeometry(width=2.0, height=2.0)
    if tangent !== nothing
        compute_tangents!(geo)
        attr = get_attribute(geo, :tangent)
        for i in 1:geo.n_vertices
            attr.data[4i-3:4i] .= tangent
        end
    end
    scene = Scene()
    light = DirectionalLight(position=Vec3(0.3, 0.5, 1.0), intensity=1.0)
    add!(scene, light)
    mesh = Mesh(geo, material)
    mesh.scale = scale
    add!(scene, mesh)
    camera = PerspectiveCamera(fov=0.8, aspect=1.0, near=0.1, far=100.0)
    camera.position = Vec3(0.0, 0.0, 3.0)
    look_at!(camera, Vec3(0.0, 0.0, 0.0))
    rt = RenderTarget(17, 17)
    render!(rt, scene, camera; shading=shading)
    return rt.color[9, 9, :], light
end

_rp2_shade(material, light, n) =
    shade_face(normalize(n), Vec3(0.0, 0.0, 1.0), Vec3(0.0, 0.0, 0.0), material,
               AbstractLight[light])

@testset "CPU normal maps use three.js r186 tangent frames" begin
    # normalmap_pars_fragment.glsl.js:16-37 getTangentFrame: T = q1perp*st0.x+q0perp*st1.x,
    # B = q1perp*st0.y+q0perp*st1.y, both scaled by inversesqrt(max(T.T, B.B)). On the
    # plane, uv = ((x+1)/2, (y+1)/2); repeat (3, 1) makes the normal-map UV (1.5x, 0.5y)+c
    # (vNormalMapUv carries the map transform), so T = (1,0,0) and B = (0,1/3,0), and
    # mapN = (0, 0.6, 0.4) gives normalize(0, 0.2, 0.4). The 2.1 frame was orthonormal
    # (normalize(0, 0.6, 0.4)).
    tex = _rp2_normal_texture((0.0, 0.6, 0.4); repeat=Vec2(3.0, 1.0))
    for shading in (:smooth, :flat)
        mat = MeshLambertMaterial(normal_map=tex)
        px, light = _rp2_plane_pixel(mat; shading=shading)
        expected = _rp2_shade(mat, light, Vec3(0.0, 0.2, 0.4))
        @test px ≈ [expected.r, expected.g, expected.b] atol = 1e-6
        @test !isapprox(px, [_rp2_shade(mat, light, Vec3(0.0, 0.6, 0.4)).r,
                             _rp2_shade(mat, light, Vec3(0.0, 0.6, 0.4)).g,
                             _rp2_shade(mat, light, Vec3(0.0, 0.6, 0.4)).b]; atol=1e-3)
    end
    # A mirrored mesh (scale x = -1): the visible faces wind clockwise in the window, and the
    # frame follows the surface: T = -grad(u)/|grad u| points along -x in world, B = +y,
    # so mapN = (0, 0.6, 0.4) stays normalize(0, 0.6, 0.4); 2.1 flipped B (normalize(0, -0.6, 0.4)).
    tex = _rp2_normal_texture((0.0, 0.6, 0.4))
    for shading in (:smooth, :flat)
        mat = MeshLambertMaterial(normal_map=tex)
        px, light = _rp2_plane_pixel(mat; scale=Vec3(-1.0, 1.0, 1.0), shading=shading)
        expected = _rp2_shade(mat, light, Vec3(0.0, 0.6, 0.4))
        @test px ≈ [expected.r, expected.g, expected.b] atol = 1e-6
    end
    # With a tangent attribute (USE_TANGENT) the frame is (normalize(vTangent),
    # normalize(vBitangent), N) with vBitangent = normalize(cross(vNormal, vTangent) * w)
    # (normal_vertex.glsl.js). A tangent (0, 1, 0, 1) gives B = cross(z, y) = -x, so
    # mapN = (0.6, 0, 0.4) is normalize(0, 0.6, 0.4); 2.1 ignored the attribute
    # (normalize(0.6, 0, 0.4)).
    tex = _rp2_normal_texture((0.6, 0.0, 0.4))
    for shading in (:smooth, :flat)
        mat = MeshLambertMaterial(normal_map=tex)
        px, light = _rp2_plane_pixel(mat; tangent=[0.0, 1.0, 0.0, 1.0], shading=shading)
        expected = _rp2_shade(mat, light, Vec3(0.0, 0.6, 0.4))
        @test px ≈ [expected.r, expected.g, expected.b] atol = 1e-6
    end
    # The frame seed rescales by powers of two, so extreme finite positions keep a finite,
    # scale-free frame.
    seed = Diff3D._cotangent_frame_seed(Vec3(1e300, 0.0, 0.0), Vec3(-1e300, 0.0, 0.0),
                                        Vec3(1e300, 1e300, 0.0), (0.0, 0.0), (1.0, 0.0), (0.0, 1.0))
    n = Diff3D._apply_normal_map_cotangent(Vec3(0.0, 0.0, 1.0), tex, 0.5, 0.5, seed, 1.0, 1.0)
    @test all(isfinite, (n.x, n.y, n.z))
    # Headless Chromium against three.js r186, a 48x32 sphere (radius 0.9) with an 8x8
    # normal map, MeshStandard (roughness 0.6) and MeshPhong, one directional light:
    # without tangents render! was up to 78/255 from three.js (mean 17.9) and is now within
    # 23/255 of three.js without antialiasing (mean 0.6; the few large differences sit on the
    # sliver triangles at the pole); with computeTangents it was up to 12/255 and is now
    # within 2/255. A mirrored sphere went from 207/255 to 8/255.
end

@testset "Missing face normals follow winding across scales and reflections" begin
    # This slope faces (1, 0, 1) at every size. A reflection in Y preserves
    # its normal while reversing the winding of the world-space edges.
    for w in (1.0, 1e-8), sy in (1.0, -1.0)
        positions = w .* [-1.0, -1.0, 1.0, 1.0, -1.0, -1.0, 0.0, 1.0, 0.0]
        geo = BufferGeometry(positions, Float64[], Float64[], [1, 2, 3], 3, 1)
        scene = Scene()
        mesh = Mesh(geo, MeshLambertMaterial())
        mesh.scale = Vec3(1.0, sy, 1.0)
        add!(scene, mesh)
        add!(scene, DirectionalLight(position=Vec3(1.0, 0.0, 0.0), intensity=π))
        camera = OrthographicCamera(left=-w, right=w, bottom=-w, top=w, near=0.1, far=10.0)
        camera.position = Vec3(0.0, 0.0, 5.0)
        for shading in (:flat, :smooth)
            rt = render!(RenderTarget(21, 21), scene, camera; shading=shading)
            @test rt.color[11, 11, :] ≈ fill(inv(sqrt(2.0)), 3)
        end
    end
    for w in (nextfloat(0.0), 1e-200, 1e200, floatmax(Float64))
        @test Diff3D._winding_normal(Vec3(), Vec3(0.0, w, 0.0),
                                    Vec3(0.0, 0.0, w)) == Vec3(1.0, 0.0, 0.0)
    end
    @test Diff3D._winding_normal(Vec3(), Vec3(), Vec3()) == Vec3(0.0, 0.0, 1.0)

    # A large world scale shortens the inverse-transformed authored normal
    # without changing its direction. It still overrides the geometric normal.
    geo = PlaneGeometry()
    fill!(geo.normals, 0.0)
    geo.normals[1:3:end] .= 1.0
    normal_mat = Diff3D.mat4_scaling(1e-20, 1.0, 1.0)
    @test Diff3D._flat_face_normal(geo, 1, 2, 3, Vec3(), Vec3(1.0, 0.0, 0.0),
                                  Vec3(0.0, 1.0, 0.0), normal_mat, true) ==
          Vec3(1.0, 0.0, 0.0)
end

@testset "normal maps preserve direction across the Float64 range" begin
    x, y, z = Vec3(1.0, 0.0, 0.0), Vec3(0.0, 1.0, 0.0), Vec3(0.0, 0.0, 1.0)
    seed(a, b) = Diff3D._cotangent_frame_seed(
        Vec3(), x * a, y * a, (0.0, 0.0), (b, 0.0), (0.0, b))
    tiny = nextfloat(0.0)
    for scale in (tiny, ldexp(1.0, -1024), ldexp(1.0, -1023), ldexp(1.0, 1023))
        @test seed(scale, 1.0) == seed(1.0, 1.0)
        @test seed(1.0, scale) == seed(1.0, 1.0)
        @test Diff3D._frame_unit(x * scale) == x
    end
    tex = _rp2_normal_texture((0.5, 0.0, 0.0))
    for scale in (tiny, 1e-160, 1.0, 1e200, floatmax(Float64))
        @test Diff3D._apply_normal_map_cotangent(
            z, tex, 0.5, 0.5, seed(tiny, tiny), 1.0, scale) == x
        flipped = Diff3D._normal_from_frame(z, x, y, tex, 0.5, 0.5, Vec2(-scale, 1.0))
        @test (flipped.x, flipped.y, flipped.z) == (-1.0, 0.0, 0.0)
    end
    @test Diff3D._normal_from_frame(z, x, y, tex, 0.5, 0.5, 0.0) == z
    # The columns of a cotangent frame may point in the same direction.
    both = _rp2_normal_texture((1.0, 1.0, 0.0))
    @test Diff3D._normal_from_frame(z, x, x, both, 0.5, 0.5, floatmax(Float64)) == x
    for shading in (:smooth, :flat)
        mat = MeshLambertMaterial(normal_map=tex, normal_scale=1e200)
        pixel, light = _rp2_plane_pixel(mat; shading=shading)
        expected = _rp2_shade(mat, light, x)
        @test pixel ≈ [expected.r, expected.g, expected.b] atol=1e-6
    end
end

@testset "near clipping preserves the tangent frame of a narrow triangle" begin
    function clipped_plane(width, z)
        positions = [0.0, -width, z[1], width, width, z[2], -width, width, z[3]]
        geo = BufferGeometry(positions, repeat([0.0, 0.0, 1.0], 3),
                             [0.0, 0.0, 1.0, 1.0, 0.0, 1.0], [1, 2, 3], 3, 1)
        set_attribute!(geo, :tangent, [1.0, 0.0, 0.0, 1.0,
                                       0.0, 1.0, 0.0, 1.0,
                                       0.0, 1.0, 0.0, 1.0], 4)
        scene = Scene()
        mat = MeshLambertMaterial(normal_map=_rp2_normal_texture((1.0, 0.0, 0.0)))
        add!(scene, Mesh(geo, mat))
        add!(scene, DirectionalLight(position=Vec3(0.0, 1.0, 0.0), intensity=π))
        camera = OrthographicCamera(left=-width, right=width, bottom=-width, top=width,
                                    near=1.0, far=6.0)
        camera.position = Vec3(0.0, 0.0, 5.0)
        return render!(RenderTarget(24, 24), scene, camera; shading=:smooth)
    end
    # Matching the orthographic bounds to the XY extent preserves the projected
    # triangle and all its varyings. The near plane at z=4 cuts one or two vertices.
    for z in ((4.5, 3.5, 3.5), (3.5, 4.5, 4.5))
        reference = clipped_plane(1.0, z)
        narrow = clipped_plane(2.0^-32, z)
        @test maximum(reference.color) > 0.5
        @test narrow.color ≈ reference.color
        @test narrow.depth == reference.depth
    end
end

@testset "exported normal maps use three.js r186 tangent frames" begin
    tex = _rp2_normal_texture((0.0, 0.6, 0.4))
    scene = Scene()
    add!(scene, Mesh(SphereGeometry(), MeshStandardMaterial(normal_map=tex)))
    page = _rp2_page([WebGLExportCase("n", "N", "", scene)])
    # getTangentFrame (normalmap_pars_fragment.glsl.js:16-37) on the world position, on
    # both faces; a back face negates T and B (DOUBLE_SIDED: normal_fragment_begin.glsl.js:42-47;
    # BackSide: the negated normalScale, WebGLMaterials.js:186-198).
    @test occursin("mat3 tangentFrame(vec3 n, vec2 uv){ vec3 q0=dFdx(vWorld), q1=dFdy(vWorld); vec2 st0=dFdx(uv), st1=dFdy(uv); vec3 q1perp=cross(q1,n), q0perp=cross(n,q0); vec3 T=q1perp*st0.x+q0perp*st1.x; vec3 B=q1perp*st0.y+q0perp*st1.y; float det=max(dot(T,T),dot(B,B)); float scale=det==0.0?0.0:inversesqrt(det); return mat3(T*scale,B*scale,n); }", page)
    @test count("mat3 f=tangentFrame(n,uv); if(!gl_FrontFacing){ f[0]=-f[0]; f[1]=-f[1]; } return normalize(f*map); }", page) == 3
    # The clearcoat normal map uses the tangent attribute only with a normal map
    # (WebGLPrograms.js vertexTangents).
    @test count("map.xy*=uClearcoatNormalScale; if(uUseTangents==1&&uUseNormalMap>0.5){", page) == 2
    # Exports without a normal map keep the 2.1 page; a bump map in the normal-map slot
    # does not switch the group on.
    plain = _rp2_page([WebGLExportCase("p", "P", "", (s = Scene(); add!(s, Mesh(SphereGeometry(), MeshStandardMaterial())); s))])
    @test !occursin("tangentFrame", plain) && occursin("tangentFrame", page)
    bump = Scene(); add!(bump, Mesh(PlaneGeometry(), MeshStandardMaterial(bump_map=tex)))
    features(sc) = Diff3D._web_cases_viewer_features([WebGLExportCase("f", "F", "", sc)])
    @test !features(Scene()).normal_maps && !features(bump).normal_maps &&
          features(scene).normal_maps
    io = IOBuffer(); Diff3D._web_write_data_json(io, [WebGLExportCase("n", "N", "", scene)])
    @test Diff3D._web_data_viewer_features(String(take!(io))).normal_maps
    # Headless Chromium against three.js r186 (the sphere cases above): without tangents the
    # export was up to 86/255 from three.js (mean 18.5) and is now within 1/255 (a mirrored
    # sphere: 207/255, now 1/255); with tangents it was and stays within 1/255.
end

@testset "exports take three.js r186 tone mappings" begin
    scene = Scene()
    add!(scene, Mesh(SphereGeometry(), MeshStandardMaterial()))
    # WebGLRenderer.js toneMapping: CineonToneMapping, ACESFilmicToneMapping,
    # AgXToneMapping and NeutralToneMapping, exported as modes 4-7; `:aces` keeps the
    # Narkowicz fit (mode 3).
    for (mode, id) in ((:cineon, 4), (:aces_filmic, 5), (:agx, 6), (:neutral, 7))
        case = WebGLExportCase("t", "T", "", scene; tone_mapping=mode, tone_exposure=1.3)
        page = _rp2_page([case])
        @test Diff3D._web_cases_viewer_features([case]).three_tone_mapping
        io = IOBuffer(); Diff3D._web_write_data_json(io, [case])
        data = String(take!(io))
        @test occursin("\"toneMappingMode\":$id", data)
        @test Diff3D._web_data_viewer_features(data).three_tone_mapping
        # tonemapping_pars_fragment.glsl.js:25-197, in each of the four toneMap copies
        # (mesh, line, point and sprite programs).
        @test count("vec3 toneMap(vec3 c){ if(uToneMapping>3) return threeToneMap(c*uToneExposure);", page) == 4
        @test occursin("if(uToneMapping==4){ color=max(vec3(0.0),color-0.004); return pow((color*(6.2*color+0.5))/(color*(6.2*color+1.7)+0.06),vec3(2.2)); }", page)
        @test occursin("if(uToneMapping==5){ color=ACESOutputMat*RRTAndODTFit(ACESInputMat*(color/0.6)); return clamp(color,0.0,1.0); }", page)
        @test occursin("color=(color-(-12.47393))/(4.026069-(-12.47393));", page)
        @test occursin("float newPeak=1.0-d*d/(peak+d-0.76);", page)
    end
    # The 2.0 modes keep their page.
    agx = _rp2_page([WebGLExportCase("t", "T", "", scene; tone_mapping=:agx)])
    for mode in (:none, :linear, :reinhard, :aces)
        case = WebGLExportCase("t", "T", "", scene; tone_mapping=mode)
        @test !occursin("threeToneMap", _rp2_page([case])) && occursin("threeToneMap", agx)
        @test !Diff3D._web_cases_viewer_features([case]).three_tone_mapping
    end
    # Material state (toneMapped, fog, dithering) rewrites the same head of toneMap, and the
    # page writer applies one rewrite per anchor, so an export needing both gets a combined
    # rewrite: the operators, skipped for a toneMapped = false material.
    for state in ((polygon_offset=true, polygon_offset_factor=1.0), (tone_mapped=false,))
        state_scene = Scene()
        add!(state_scene, Mesh(SphereGeometry(), MeshStandardMaterial(; state...)))
        page = _rp2_page([WebGLExportCase("t", "T", "", state_scene; tone_mapping=:agx)])
        @test occursin("\"materialState\":", page)
        @test count("vec3 toneMap(vec3 c){ if(uToneMapping>3&&uMatToneMapped>0.5) return threeToneMap(c*uToneExposure); c=max(c,vec3(0.0)); if(uToneMapping==0||uMatToneMapped<0.5) return c;", page) == 4
    end
    # Headless Chromium against three.js r186 (a lit MeshStandard sphere, exposures 0.7 and
    # 1.6): the four modes, which WebGLExportCase rejected in 2.1, are within 1/255 of
    # three.js (mean 0.0).
end

# A 2x2 plane in z = 0 under an orthographic camera on +z (frustum [-1, 1]^2, so one pixel
# of a 20x20 target is 0.1 world units and world equals view space), its vertex normals
# set to (k*x, 0, 1): the per-pixel normal N = (k*x, 0, 1)/s, s = sqrt(1 + k^2 x^2), has
# dN/dx = (k, 0, -k^2 x)/s^3, so lights_physical_fragment.glsl.js:7-8 gives
# geometryRoughness = 0.1*k/s^3 at x.
function _rp2_curved_plane_scene(material; k=0.5)
    geo = PlaneGeometry(width=2.0, height=2.0)
    for i in 1:geo.n_vertices
        p = get_vertex(geo, i)
        geo.normals[3i-2:3i] .= (k * p.x, 0.0, 1.0) ./ sqrt(1 + (k * p.x)^2)
    end
    scene = Scene()
    light = DirectionalLight(position=Vec3(0.3, 0.0, 1.0), intensity=0.05)
    add!(scene, light)
    add!(scene, Mesh(geo, material))
    camera = OrthographicCamera(left=-1.0, right=1.0, bottom=-1.0, top=1.0, near=0.1, far=10.0)
    camera.position = Vec3(0.0, 0.0, 3.0)
    look_at!(camera, Vec3(0.0, 0.0, 0.0))
    return scene, camera, light
end

# The colour shade_face gives at world point (x, y, 0) with roughness `r` (and clearcoat
# roughness `cr` for MeshPhysicalMaterial).
function _rp2_curved_expected(material, light, x, y, roughness_add; k=0.5)
    n = normalize(Vec3(k * x, 0.0, 1.0))
    p = Vec3(x, y, 0.0)
    m = material isa MeshPhysicalMaterial ?
        MeshPhysicalMaterial(color=material.color, roughness=material.roughness + roughness_add,
                             clearcoat=material.clearcoat,
                             clearcoat_roughness=material.clearcoat_roughness + roughness_add) :
        MeshStandardMaterial(color=material.color, roughness=material.roughness + roughness_add)
    c = shade_face(n, normalize(Vec3(0.0, 0.0, 3.0) - p), p, m, AbstractLight[light])
    return [c.r, c.g, c.b]
end

_rp2_geometry_roughness(x; k=0.5, pixel=0.1) = pixel * k / (1 + (k * x)^2)^1.5

@testset "CPU smooth shading adds three.js geometryRoughness" begin
    # Pixel (row 6, column 11) of the 20x20 target is centred on world (0.05, 0.45).
    for material in (MeshStandardMaterial(color=Color3(0.8, 0.6, 0.4), roughness=0.1),
                     MeshPhysicalMaterial(color=Color3(0.8, 0.6, 0.4), roughness=0.1,
                                          clearcoat=1.0, clearcoat_roughness=0.08))
        scene, camera, light = _rp2_curved_plane_scene(material)
        rt = RenderTarget(20, 20)
        render!(rt, scene, camera; shading=:smooth)
        g = _rp2_geometry_roughness(0.05)
        expected = _rp2_curved_expected(material, light, 0.05, 0.45, g)
        # The oracle is the hand-computed g and an unclamped (below 1) colour.
        @test isapprox(g, 0.04995316; atol=1e-8) && all(<(1.0), expected) &&
              isapprox(rt.color[6, 11, :], expected; atol=1e-9)
        @test !isapprox(rt.color[6, 11, :], _rp2_curved_expected(material, light, 0.05, 0.45, 0.0);
                        atol=1e-4)
        # render_msaa! forms the derivatives per output pixel: each of the four subsamples
        # (centres x = 0.025, 0.075 and y = 0.475, 0.425) gets 0.1*k/s^3, as three.js MSAA
        # shades with per-pixel dFdx.
        ms = RenderTarget(20, 20)
        render_msaa!(ms, scene, camera; samples=4, shading=:smooth)
        sub = sum(_rp2_curved_expected(material, light, x, y, _rp2_geometry_roughness(x))
                  for x in (0.025, 0.075), y in (0.475, 0.425)) / 4
        @test ms.color[6, 11, :] ≈ sub atol = 1e-9
    end
    # Constant vertex normals have zero geometryRoughness: the flat plane keeps the
    # material's roughness while the curved one gains it.
    flat = MeshStandardMaterial(color=Color3(0.8, 0.6, 0.4), roughness=0.1)
    scene = Scene()
    light = DirectionalLight(position=Vec3(0.3, 0.0, 1.0), intensity=0.05)
    add!(scene, light)
    add!(scene, Mesh(PlaneGeometry(width=2.0, height=2.0), flat))
    camera = OrthographicCamera(left=-1.0, right=1.0, bottom=-1.0, top=1.0, near=0.1, far=10.0)
    camera.position = Vec3(0.0, 0.0, 3.0)
    look_at!(camera, Vec3(0.0, 0.0, 0.0))
    rt = RenderTarget(20, 20)
    render!(rt, scene, camera; shading=:smooth)
    p = Vec3(0.05, 0.45, 0.0)
    c = shade_face(Vec3(0.0, 0.0, 1.0), normalize(Vec3(0.0, 0.0, 3.0) - p), p, flat,
                   AbstractLight[light])
    curved_scene, _, curved_light = _rp2_curved_plane_scene(flat)
    curved = RenderTarget(20, 20)
    render!(curved, curved_scene, camera; shading=:smooth)
    @test isapprox(rt.color[6, 11, :], [c.r, c.g, c.b]; atol=1e-12) &&
          isapprox(curved.color[6, 11, :],
                   _rp2_curved_expected(flat, curved_light, 0.05, 0.45,
                                        _rp2_geometry_roughness(0.05)); atol=1e-9)
    # Headless Chromium against three.js r186 (lit spheres, MeshStandard roughness 0.05 at
    # 16x12 segments and 0.2 at 48x32, a clearcoat MeshPhysical with clearcoatRoughness 0.03):
    # render! was up to 57/255 from three.js without antialiasing and is now within 6/255;
    # render_msaa! (4 samples) against three.js MSAA went from 42/255 to 28/255, the rest
    # being silhouette and triangle-edge coverage.
end

# A ray-traced oracle for geometryRoughness under perspective: the plane z = 0 with vertex
# normals (k*x, 0, 1)/sqrt(1 + k^2) at x = +-1 interpolates n = (k*x, 0, 1)/sqrt(1 + k^2),
# so N(x) = normalize(k*x, 0, 1) at the point where the ray through window position
# (wx, wy) (pixels, y down) meets the plane. A camera that looks at the plane obliquely
# makes x a projective function of (wx, wy); the derivative of the view-space N is taken
# by central differences of that ray-plane construction (lights_physical_fragment.glsl.js:7-8).
function _rp2_oblique_normal(camera, wx, wy, W, H; k=0.6)
    view = view_matrix(camera)
    inv_view = Diff3D.mat4_inverse(view)
    t = tan(camera.fov / 2)
    ndc_x = 2 * wx / W - 1
    ndc_y = 1 - 2 * wy / H
    d = Diff3D.mat4_transform_direction(inv_view, Vec3(ndc_x * t * camera.aspect, ndc_y * t, -1.0))
    o = camera.position
    s = -o.z / d.z
    x = o.x + s * d.x
    N = normalize(Vec3(k * x, 0.0, 1.0))
    return Diff3D.mat4_transform_direction(view, N), Vec3(x, o.y + s * d.y, 0.0)
end

@testset "CPU geometryRoughness follows the perspective-correct normal" begin
    k = 0.6
    geo = PlaneGeometry(width=2.0, height=2.0)
    for i in 1:geo.n_vertices
        p = get_vertex(geo, i)
        geo.normals[3i-2:3i] .= (k * p.x, 0.0, 1.0) ./ sqrt(1 + k^2)
    end
    material = MeshStandardMaterial(color=Color3(0.7, 0.6, 0.5), roughness=0.06, metalness=0.3)
    scene = Scene()
    light = DirectionalLight(position=Vec3(0.2, 0.4, 1.0), intensity=0.3)
    add!(scene, light)
    add!(scene, Mesh(geo, material))
    camera = PerspectiveCamera(fov=0.7, aspect=1.0, near=0.1, far=20.0)
    camera.position = Vec3(1.4, 0.3, 1.6)
    look_at!(camera, Vec3(0.0, 0.0, 0.0))
    W = H = 24
    rt = RenderTarget(W, H)
    render!(rt, scene, camera; shading=:smooth)
    checked = 0
    for (row, col) in ((12, 12), (8, 15), (16, 9), (11, 6))
        wx, wy = col - 0.5, row - 0.5
        N, p = _rp2_oblique_normal(camera, wx, wy, W, H; k=k)
        (abs(p.x) < 0.9 && abs(p.y) < 0.9) || continue
        h = 1e-4
        dx = (_rp2_oblique_normal(camera, wx + h, wy, W, H; k=k)[1] -
              _rp2_oblique_normal(camera, wx - h, wy, W, H; k=k)[1]) / (2h)
        dy = (_rp2_oblique_normal(camera, wx, wy + h, W, H; k=k)[1] -
              _rp2_oblique_normal(camera, wx, wy - h, W, H; k=k)[1]) / (2h)
        g = max(abs(dx.x), abs(dy.x), abs(dx.y), abs(dy.y), abs(dx.z), abs(dy.z))
        @test g > 0.01
        wn = normalize(Vec3(k * p.x, 0.0, 1.0))
        expected = shade_face(wn, normalize(camera.position - p), p,
                              MeshStandardMaterial(color=material.color,
                                                   roughness=material.roughness + g,
                                                   metalness=material.metalness),
                              AbstractLight[light])
        @test rt.color[row, col, :] ≈ [expected.r, expected.g, expected.b] rtol = 1e-6
        checked += 1
    end
    @test checked == 4
end

# One centre pixel of a 2x2 plane facing a camera on +z (N·V = 1 there), drawn with
# `material` through `renderer`, lit only by `lights`.
function _rp2_light_map_pixel(material, renderer; lights=AbstractLight[], flat=false)
    scene = Scene()
    for light in lights
        add!(scene, light)
    end
    mesh = Mesh(PlaneGeometry(width=2.0, height=2.0), material)
    mesh.flat_shading = flat
    add!(scene, mesh)
    camera = PerspectiveCamera(fov=0.8, aspect=1.0, near=0.1, far=100.0)
    camera.position = Vec3(0.0, 0.0, 3.0)
    look_at!(camera, Vec3(0.0, 0.0, 0.0))
    rt = RenderTarget(9, 9)
    shading = flat ? :flat : :smooth
    if renderer === :render
        render!(rt, scene, camera; shading=shading)
    elseif renderer === :msaa
        render_msaa!(rt, scene, camera; shading=shading, samples=4)
    elseif renderer === :pooled
        render_pooled!(rt, scene, camera, RenderCache())
    else
        render_tiled!(rt, scene, camera; tiles=2)
    end
    return rt.color[5, 5, :]
end

_rp2_uniform_texture(c) =
    Texture(cat(fill(c[1], 2, 2), fill(c[2], 2, 2), fill(c[3], 2, 2); dims=3);
            colorspace=:linear)

# computeMultiscattering (lights_physical_pars_fragment.glsl.js:395-420) for F0 = 0.04 and
# F90 = 1 at roughness 0.53125 = 8.5/16 and N·V = 1, where texture2D(dfgLUT) reads texel
# (8, 15) exactly: (0.88916015625, 8.893013000488281e-5) (DFGLUTData.js, decoded with
# THREE.DataUtils.fromHalfFloat under Node). Returns singleScattering + multiScattering.
function _rp2_scatter_004()
    fx, fy = 0.88916015625, 8.893013000488281e-5
    fss = 0.04 * fx + fy
    ems = 1 - (fx + fy)
    favg = 0.04 + 0.96 * 0.047619
    return fss + fss * favg / (1 - ems * favg) * ems
end

@testset "CPU light maps add three.js r186 indirect irradiance" begin
    L = (0.6, 0.3, 0.9)
    k = 1.5
    C = Color3(0.8, 0.55, 0.35)
    lm() = _rp2_uniform_texture(L)
    lambertian = [C.r * L[1] * k / π, C.g * L[2] * k / π, C.b * L[3] * k / π]
    scatter = _rp2_scatter_004()
    # IBLSheenBRDF (lights_physical_pars_fragment.glsl.js:366-379) at N·V = 1, roughness 0.5.
    sr = 0.5
    sheen_albedo = clamp(exp((-1.9362 + 1.0678sr + 0.4573sr^2 - 0.8469 / (sr + 0.1)) +
                             (-0.6014 + 0.5538sr - 0.4670sr^2 - 0.1255 / (sr + 0.1))), 0, 1)
    S = (0.4, 0.2, 0.6)
    sheen_comp = 1 - 0.6 * sheen_albedo   # 1 - max3(sheenColor) * sheenAlbedo
    # 1 - clearcoat * F_Schlick(0.04, 1, N·V = 1), with F_Schlick's exp2 fresnel
    # (common.glsl.js:116), which is not 0 at N·V = 1.
    fresnel = exp2(-5.55473 - 6.98316)
    layer = 1 - 0.5 * (0.04 * (1 - fresnel) + fresnel)
    cases = [
        # meshbasic.glsl.js: indirectDiffuse = lightMap * lightMapIntensity * RECIPROCAL_PI,
        # then *= diffuseColor (2.1 multiplied by lightMap * intensity: pi times brighter).
        (MeshBasicMaterial(color=C, light_map=lm(), light_map_intensity=k), lambertian),
        # lights_fragment_maps.glsl.js:4-11 adds lightMap * intensity to the irradiance;
        # RE_IndirectDiffuse_Lambert/BlinnPhong/Toon reflect it with BRDF_Lambert(diffuseColor)
        # (2.1 multiplied the lit colour by the light map: black without other lights).
        (MeshLambertMaterial(color=C, light_map=lm(), light_map_intensity=k), lambertian),
        (MeshPhongMaterial(color=C, light_map=lm(), light_map_intensity=k), lambertian),
        (MeshToonMaterial(color=C, light_map=lm(), light_map_intensity=k), lambertian),
        # RE_IndirectDiffuse_Physical (:549-581): irradiance * BRDF_Lambert(diffuseColor *
        # (1 - metalness)) * (1 - singleScattering - multiScattering), and no specular term.
        (MeshStandardMaterial(color=C, roughness=0.53125, metalness=0.25, light_map=lm(),
                              light_map_intensity=k),
         lambertian .* (0.75 * (1 - scatter))),
        # With sheen the diffuse part takes sheenEnergyComp and the indirect sheen lobe
        # irradiance * sheenColor * sheenAlbedo / pi joins it; meshphysical.glsl.js layers the
        # clearcoat over both.
        (MeshPhysicalMaterial(color=C, roughness=0.53125, metalness=0.0, light_map=lm(),
                              light_map_intensity=k, sheen=1.0, sheen_color=Color3(S...),
                              sheen_roughness=sr, clearcoat=0.5, clearcoat_roughness=0.3),
         [(lambertian[c] * (1 - scatter) * sheen_comp + L[c] * k * S[c] * sheen_albedo / π) *
          layer for c in 1:3]),
    ]
    for (material, expected) in cases, renderer in (:render, :msaa, :pooled, :tiled),
        flat in (false, true)
        renderer in (:pooled, :tiled) && !flat && continue
        # The expectations hold at N·V = 1, the centre pixel's view direction. Sheen and the
        # clearcoat Fresnel vary with N·V, and flat shading evaluates the view direction at
        # the face centre (N·V = 0.988 for these triangles) and MSAA averages samples off the
        # pixel centre, which moves MeshPhysicalMaterial by up to 1.3e-3 and 6e-5 there.
        tol = !(material isa MeshPhysicalMaterial) ? 1e-9 : flat ? 5e-3 :
              renderer === :msaa ? 1e-3 : 1e-9
        @test _rp2_light_map_pixel(material, renderer; flat=flat) ≈ expected rtol = tol
    end
    # The light map is indirect light: aoMap occludes it (aomap_fragment.glsl.js), and direct
    # light adds to it (Lambert under a light along the normal: BRDF_Lambert * intensity).
    ao = MeshLambertMaterial(color=C, light_map=lm(), light_map_intensity=k,
                             ao_map=_rp2_uniform_texture((0.4, 0.4, 0.4)))
    lit = MeshLambertMaterial(color=C, light_map=lm(), light_map_intensity=k)
    light = DirectionalLight(position=Vec3(0.0, 0.0, 1.0), intensity=0.7)
    for flat in (false, true)
        @test _rp2_light_map_pixel(ao, :render; flat=flat) ≈ 0.4 .* lambertian rtol = 1e-9
        @test _rp2_light_map_pixel(lit, :render; lights=AbstractLight[light], flat=flat) ≈
              lambertian .+ [C.r, C.g, C.b] .* (0.7 / π) rtol = 1e-9
        # A light map that is not a Texture is rejected, not silently dropped.
        @test_throws ArgumentError _rp2_light_map_pixel(
            MeshStandardMaterial(light_map=Color3(0.5, 0.5, 0.5)), :render; flat=flat)
    end
    # Headless Chromium against three.js r186 (a 40x24 sphere, 4x4 light map at intensity 1.7,
    # with and without a DirectionalLight, sRGB output, interior pixels): 2.1 was up to
    # 102/255 from three.js for MeshBasicMaterial, 164 for Lambert and Phong, 134 for
    # Standard, 133 for Physical (clearcoat and sheen) and 104 with an aoMap; render! is now
    # within 2/255 and render_msaa! within 6/255 of three.js.
end

# The least of three calls, so a one-off allocation of the runtime (a GC or a
# late method-cache entry, seen once on a Windows runner) is not counted.
function _rp2_msaa_allocations(scene, camera, cache)
    rt = RenderTarget(12, 12)
    if cache === nothing
        render_msaa!(rt, scene, camera; shading=:smooth)
        return minimum(_ -> @allocated(render_msaa!(rt, scene, camera; shading=:smooth)), 1:3)
    end
    render_msaa!(rt, scene, camera; shading=:smooth, cache=cache)
    return minimum(_ -> @allocated(render_msaa!(rt, scene, camera; shading=:smooth, cache=cache)), 1:3)
end

function _rp2_wrap_allocations(target, scale)
    Diff3D._render_msaa_target(target, scale)
    return @allocated Diff3D._render_msaa_target(target, scale)
end

@testset "cached smooth rendering keeps vertex tangent frames allocation-free" begin
    scene = Scene()
    camera = PerspectiveCamera()
    camera.position = Vec3(0.0, 0.0, 3.0)
    geo = PlaneGeometry(width_segments=8, height_segments=8)
    compute_tangents!(geo)
    mat = MeshPhysicalMaterial(normal_map=_rp2_normal_texture((0.6, 0.0, 0.8)),
                               clearcoat=0.7,
                               clearcoat_normal_map=_rp2_normal_texture((0.0, 0.6, 0.8)))
    mesh = Mesh(geo, mat)
    mesh.flat_shading = false
    add!(scene, mesh)
    add!(scene, DirectionalLight(position=Vec3(1.0, 1.0, 1.0)))
    @test _rp2_msaa_allocations(scene, camera, RenderCache()) == 0
end

@testset "geometryRoughness adds no per-frame allocation" begin
    camera = PerspectiveCamera(fov=0.8, aspect=1.0, near=0.1, far=20.0)
    camera.position = Vec3(0.3, 0.4, 3.0)
    look_at!(camera, Vec3(0.0, 0.0, 0.0))
    bytes = Dict{Symbol,Vector{Int}}()
    for (name, material) in ((:phong, MeshPhongMaterial()),
                             (:standard, MeshStandardMaterial(roughness=0.1)),
                             (:physical, MeshPhysicalMaterial(roughness=0.1, clearcoat=1.0)))
        scene = Scene()
        add!(scene, DirectionalLight(position=Vec3(1.0, 1.0, 1.0)))
        mesh = Mesh(SphereGeometry(width_segments=12, height_segments=8), material)
        mesh.flat_shading = false
        add!(scene, mesh)
        bytes[name] = [_rp2_msaa_allocations(scene, camera, nothing),
                       _rp2_msaa_allocations(scene, camera, RenderCache())]
    end
    # The curved Standard and Physical spheres take the geometryRoughness path and Phong does
    # not. With a cache no frame allocates; an uncached frame allocates its supersampled
    # target, whose byte count the allocator rounds per platform (a Windows runner counted
    # 25774 bytes for Physical and 25790 for Phong), so those agree to 1%.
    for name in (:phong, :standard, :physical)
        @test bytes[name][2] == 0
        @test isapprox(bytes[name][1], bytes[:phong][1]; rtol=0.01)
    end
    # Wrapping the uncached supersampled target with its pixel scale allocates nothing
    # (a first review measured 208 bytes per uncached render_msaa! call for a new state).
    target = RenderTarget(8, 8)
    @test _rp2_wrap_allocations(target, 2) == 0 && _rp2_wrap_allocations(target, 3) == 0
    @test Diff3D._render_msaa_target(target, 3).view_state.pixel_scale == 3.0
end

@testset "geometryRoughness pixels of a UV-less mesh ignore physical maps" begin
    # The renderer samples no texture map on a mesh without UVs; geometryRoughness changes
    # only the roughness, so a clearcoat map must not reach those pixels either (it did on
    # the environment-mapped path, which built per-pixel mapped terms).
    camera = PerspectiveCamera(fov=0.8, aspect=1.0, near=0.1, far=20.0)
    camera.position = Vec3(0.3, 0.5, 3.2)
    look_at!(camera, Vec3(0.0, 0.0, 0.0))
    env = CubeTexture(ntuple(i -> Texture(fill(0.1 * i, 2, 2, 3); filter=:nearest), 6))
    function uvless_render(material)
        scene = Scene()
        add!(scene, DirectionalLight(position=Vec3(1.0, 2.0, 1.5), intensity=2.0))
        geometry = SphereGeometry(width_segments=16, height_segments=12)
        geometry.uvs = Float64[]
        mesh = Mesh(geometry, material)
        mesh.flat_shading = false
        add!(scene, mesh)
        rt = RenderTarget(32, 32)
        render!(rt, scene, camera; shading=:smooth)
        return rt.color
    end
    common = (color=Color3(0.3, 0.5, 0.7), roughness=0.3, clearcoat=0.8,
              clearcoat_roughness=0.1, envmap=env)
    mapped = uvless_render(MeshPhysicalMaterial(; common...,
                                                clearcoat_map=Texture(zeros(2, 2, 3))))
    @test mapped == uvless_render(MeshPhysicalMaterial(; common...))
end

@testset "exported viewer runs without OES_standard_derivatives" begin
    scene = Scene()
    add!(scene, Mesh(SphereGeometry(), MeshStandardMaterial()))
    page = _rp2_page([WebGLExportCase("d", "D", "", scene)])
    # Without the extension the fragment shaders drop the directive and define the derivative
    # functions as zero (WebGL 1 compiles dFdx/dFdy/fwidth only with GL_OES_standard_derivatives).
    @test occursin("let derivativesExt=gl.getExtension(\"OES_standard_derivatives\");", page)
    @test occursin("derivativesExt=gl.getExtension(\"OES_standard_derivatives\");\n    warnMissingDerivatives();", page)
    @test occursin("const NO_DERIVATIVES_GLSL=\"#define dFdx(x) ((x)*0.0)\\n#define dFdy(x) ((x)*0.0)\\n#define fwidth(x) (abs(x)*0.0+1e-4)\";", page)
    @test occursin("function program(vs,fs){\n    fs=derivativeShader(fs);", page)
    # Flat shading, tangent-less normal maps and bump maps fall back instead of producing
    # NaN normals from zero derivatives.
    @test occursin("uniform1f(p,\"uFlatShading\",o.flatShading&&derivativesExt?1:0);", page)
    @test occursin("uniform1f(p,\"uUseNormalMap\",o.normalTex&&(derivativesExt||o.hasTangents&&o.bumpScale==null)?1:0);", page)
    @test occursin("console.warn(\"Diff3D viewer: this WebGL context lacks OES_standard_derivatives;", page)
    # Alpha hashing and bump maps (the material-feature group) fall back too.
    hashed = Scene()
    add!(hashed, Mesh(SphereGeometry(), MeshStandardMaterial(opacity=0.5, alpha_hash=true)))
    @test occursin("uniform1f(p,\"uAlphaHash\",o.alphaHash&&derivativesExt?1:0); uniform1f(p,\"uUseBumpMap\",o.bumpScale==null||!derivativesExt?0:1);",
                   _rp2_page([WebGLExportCase("h", "H", "", hashed)]))
    # Headless Chromium with getExtension("OES_standard_derivatives") returning null: the 2.1
    # page failed to link its mesh program ('dFdx' : no matching overloaded function) for every
    # scene; now smooth, toon and tangent-normal-mapped spheres render (within 12/255, 15/255
    # and 2/255 of the page with the extension; the difference is geometryRoughness and the
    # toon step's smoothing), and flat, bump, tangent-less normal-map and alpha-hash scenes
    # render their fallback with one console warning.
end
