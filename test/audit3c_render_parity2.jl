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

@testset "exported normal maps use three.js r186 tangent frames" begin
    tex = _rp2_normal_texture((0.0, 0.6, 0.4))
    scene = Scene()
    add!(scene, Mesh(SphereGeometry(), MeshStandardMaterial(normal_map=tex)))
    page = _rp2_page([WebGLExportCase("n", "N", "", scene)])
    # getTangentFrame (normalmap_pars_fragment.glsl.js:16-37) on the world position, used
    # for front faces; back faces keep the 2.1 frame.
    @test occursin("mat3 tangentFrame(vec3 n, vec2 uv){ vec3 q0=dFdx(vWorld), q1=dFdy(vWorld); vec2 st0=dFdx(uv), st1=dFdy(uv); vec3 q1perp=cross(q1,n), q0perp=cross(n,q0); vec3 T=q1perp*st0.x+q0perp*st1.x; vec3 B=q1perp*st0.y+q0perp*st1.y; float det=max(dot(T,T),dot(B,B)); float scale=det==0.0?0.0:inversesqrt(det); return mat3(T*scale,B*scale,n); }", page)
    @test count("if(gl_FrontFacing) return normalize(tangentFrame(n,uv)*map);", page) == 3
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
    # Headless Chromium against three.js r186 (a lit MeshStandard sphere, exposures 0.7 and
    # 1.6): the four modes, which WebGLExportCase rejected in 2.1, are within 1/255 of
    # three.js (mean 0.0).
end
