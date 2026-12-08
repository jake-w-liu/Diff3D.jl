# --------------------------------------------------------------------------
# Renderer extras: tone mapping + sRGB output encoding, supersample anti-
# aliasing, line/point rasterization, a small post-processing EffectComposer,
# and a tiled (optionally threaded) rasterizer.
# --------------------------------------------------------------------------

# ========================== Tone mapping / sRGB ==========================

"""Reinhard tone map `c/(1+c)`, mapping HDR radiance into [0,1)."""
@inline function _tone_map_reinhard_value(value)
    x = Float64(value)
    xc = x <= 0.0 ? 0.0 : x
    return xc == Inf ? 1.0 : xc / (1 + xc)
end

function tone_map_reinhard(img::AbstractArray)
    out = Array{Float64}(undef, size(img))
    @inbounds for i in eachindex(img)
        out[i] = _tone_map_reinhard_value(img[i])
    end
    return out
end

"""ACES filmic tone map (Narkowicz approximation)."""
@inline function _tone_map_aces_value(value)
    a, b, c, d, e = 2.51, 0.03, 2.43, 0.59, 0.14
    x = Float64(value)
    xc = x <= 0.0 ? 0.0 : x
    isinf(xc) && return 1.0
    mapped = (xc * (a*xc + b)) /
             (xc * (c*xc + d) + e)
    if !isfinite(mapped) && isfinite(xc) && xc > 0.0
        # Divide the quadratic numerator and denominator by x². This retains
        # the finite a/c limit without ever forming x² for extreme HDR input.
        mapped = (a + b / xc) /
                 (c + d / xc + (e / xc) / xc)
    end
    return clamp(mapped, 0.0, 1.0)
end

function tone_map_aces(img::AbstractArray)
    out = Array{Float64}(undef, size(img))
    @inbounds for i in eachindex(img)
        # Clamp unphysical negative radiance to black first (the ACES rational is
        # positive for small negative x, so raw negatives map to spurious grays).
        out[i] = _tone_map_aces_value(img[i])
    end
    return out
end

linear_to_srgb(c) = c <= 0.0031308 ? 12.92*c : 1.055*c^(1/2.4) - 0.055
srgb_to_linear(c) = c <= 0.04045 ? c/12.92 : ((c + 0.055)/1.055)^2.4

"""Encode a linear-light image to sRGB for display/output."""
function srgb_encode(img::AbstractArray)
    out = Array{Float64}(undef, size(img))
    @inbounds for i in eachindex(img)
        out[i] = clamp(linear_to_srgb(clamp(Float64(img[i]), 0.0, 1.0)), 0.0, 1.0)
    end
    return out
end

# ------------- three.js tone mapping operators (tonemapping_pars_fragment) -------------
# Literal ports of three.js r186
# src/renderers/shaders/ShaderChunk/tonemapping_pars_fragment.glsl.js. GLSL
# `mat3(c0, c1, c2)` takes columns, so each product below sums column-scaled
# components. Scalars stay generic for ForwardDiff and `ADVar` inputs.

@inline _tm_saturate(x) = min(max(x, 0.0), 1.0)

@inline _tm_mat3(c0::NTuple{3,Float64}, c1::NTuple{3,Float64},
                 c2::NTuple{3,Float64}, r, g, b) =
    (c0[1] * r + c1[1] * g + c2[1] * b,
     c0[2] * r + c1[2] * g + c2[2] * b,
     c0[3] * r + c1[3] * g + c2[3] * b)

# LinearToneMapping, line 9.
@inline _tm_linear(r, g, b, e) =
    (_tm_saturate(e * r), _tm_saturate(e * g), _tm_saturate(e * b))

# ReinhardToneMapping, line 16.
@inline function _tm_reinhard(r, g, b, e)
    r, g, b = r * e, g * e, b * e
    return (_tm_saturate(r / (1.0 + r)), _tm_saturate(g / (1.0 + g)),
            _tm_saturate(b / (1.0 + b)))
end

# CineonToneMapping, line 24.
@inline function _tm_cineon_channel(x, e)
    x = max(0.0, x * e - 0.004)
    return ((x * (6.2 * x + 0.5)) / (x * (6.2 * x + 1.7) + 0.06))^2.2
end
@inline _tm_cineon(r, g, b, e) =
    (_tm_cineon_channel(r, e), _tm_cineon_channel(g, e), _tm_cineon_channel(b, e))

# RRTAndODTFit, line 34.
@inline _tm_rrt_odt(v) =
    (v * (v + 0.0245786) - 0.000090537) / (v * (0.983729 * v + 0.4329510) + 0.238081)

# ACESFilmicToneMapping, line 45 (including three.js's 1/0.6 exposure scale).
@inline function _tm_aces_filmic(r, g, b, e)
    s = e / 0.6
    r, g, b = _tm_mat3((0.59719, 0.07600, 0.02840),
                       (0.35458, 0.90834, 0.13383),
                       (0.04823, 0.01566, 0.83777), r * s, g * s, b * s)
    r, g, b = _tm_rrt_odt(r), _tm_rrt_odt(g), _tm_rrt_odt(b)
    r, g, b = _tm_mat3((1.60475, -0.10208, -0.00327),
                       (-0.53108, 1.10813, -0.07276),
                       (-0.07367, -0.00605, 1.07602), r, g, b)
    return (_tm_saturate(r), _tm_saturate(g), _tm_saturate(b))
end

# agxDefaultContrastApprox, line 92.
@inline function _tm_agx_contrast(x)
    x2 = x * x
    x4 = x2 * x2
    return 15.5 * x4 * x2 - 40.14 * x4 * x + 31.96 * x4 - 6.868 * x2 * x +
           0.4298 * x2 + 0.1191 * x - 0.00232
end

@inline function _tm_agx_encode(x)
    # Log2 encoding between AgxMinEv = -12.47393 and AgxMaxEv = 4.026069.
    x = (log2(max(x, 1e-10)) - -12.47393) / (4.026069 - -12.47393)
    return _tm_agx_contrast(min(max(x, 0.0), 1.0))
end

# AgXToneMapping, line 112.
@inline function _tm_agx(r, g, b, e)
    r, g, b = _tm_mat3((0.6274, 0.0691, 0.0164), (0.3293, 0.9195, 0.0880),
                       (0.0433, 0.0113, 0.8956), r * e, g * e, b * e)
    r, g, b = _tm_mat3((0.856627153315983, 0.137318972929847, 0.11189821299995),
                       (0.0951212405381588, 0.761241990602591, 0.0767994186031903),
                       (0.0482516061458583, 0.101439036467562, 0.811302368396859),
                       r, g, b)
    r, g, b = _tm_agx_encode(r), _tm_agx_encode(g), _tm_agx_encode(b)
    r, g, b = _tm_mat3((1.1271005818144368, -0.1413297634984383, -0.14132976349843826),
                       (-0.11060664309660323, 1.157823702216272, -0.11060664309660294),
                       (-0.016493938717834573, -0.016493938717834257, 1.2519364065950405),
                       r, g, b)
    r, g, b = max(0.0, r)^2.2, max(0.0, g)^2.2, max(0.0, b)^2.2
    r, g, b = _tm_mat3((1.6605, -0.1246, -0.0182), (-0.5876, 1.1329, -0.1006),
                       (-0.0728, -0.0083, 1.1187), r, g, b)
    return (_tm_saturate(r), _tm_saturate(g), _tm_saturate(b))
end

# NeutralToneMapping, line 174.
@inline function _tm_neutral(r, g, b, e)
    start_compression = 0.8 - 0.04
    desaturation = 0.15
    r, g, b = r * e, g * e, b * e
    x = min(r, min(g, b))
    offset = x < 0.08 ? x - 6.25 * x * x : 0.04
    r, g, b = r - offset, g - offset, b - offset
    peak = max(r, max(g, b))
    peak < start_compression && return (r, g, b)
    d = 1.0 - start_compression
    new_peak = 1.0 - d * d / (peak + d - start_compression)
    scale = new_peak / peak
    r, g, b = r * scale, g * scale, b * scale
    w = 1.0 - 1.0 / (desaturation * (peak - new_peak) + 1.0)
    # GLSL mix(x, y, a) = x * (1 - a) + y * a.
    return (r * (1.0 - w) + new_peak * w, g * (1.0 - w) + new_peak * w,
            b * (1.0 - w) + new_peak * w)
end

@inline function _tone_map_rgb(mode::Symbol, r, g, b, exposure)
    mode === :linear && return _tm_linear(r, g, b, exposure)
    mode === :reinhard && return _tm_reinhard(r, g, b, exposure)
    mode === :cineon && return _tm_cineon(r, g, b, exposure)
    mode === :aces_filmic && return _tm_aces_filmic(r, g, b, exposure)
    mode === :agx && return _tm_agx(r, g, b, exposure)
    mode === :neutral && return _tm_neutral(r, g, b, exposure)
    return (r, g, b)   # :none (three.js NoToneMapping)
end

const _TONE_MAPPING_MODES = (:none, :linear, :reinhard, :cineon, :aces_filmic, :agx, :neutral)

function _validated_tone_mapping(mode::Symbol, exposure::Real, label::AbstractString)
    mode in _TONE_MAPPING_MODES || throw(ArgumentError(
        "$label tone mapping must be one of $(join(_TONE_MAPPING_MODES, ", ")); got :$mode"))
    exposure isa Bool && throw(ArgumentError("$label exposure must be a finite real number"))
    isfinite(exposure) || throw(ArgumentError("$label exposure must be finite"))
    return nothing
end

"""
    tone_map(img, mode::Symbol; exposure=1.0)
    tone_map(color::Color3, mode::Symbol; exposure=1.0)

Apply a three.js tone mapping operator to a linear-light H×W×3 image (or one
colour) and return a new image (or `Color3`). `mode` selects the r186 shader
function of the same name in `tonemapping_pars_fragment`:

| `mode` | three.js constant |
|---|---|
| `:none` | `NoToneMapping` (copy) |
| `:linear` | `LinearToneMapping` |
| `:reinhard` | `ReinhardToneMapping` |
| `:cineon` | `CineonToneMapping` |
| `:aces_filmic` | `ACESFilmicToneMapping` |
| `:agx` | `AgXToneMapping` |
| `:neutral` | `NeutralToneMapping` |

`exposure` is `renderer.toneMappingExposure` and must be finite. ACES Filmic,
AgX, and Neutral mix the colour channels, so the input must have three channels.
The operators are the shader formulas evaluated in the input's precision; they
are generic, so ForwardDiff duals and `ADVar` values propagate through them.
[`tone_map_aces`](@ref) remains the separate Narkowicz ACES fit.
"""
function tone_map(img::AbstractArray{<:Real}, mode::Symbol; exposure::Real=1.0)
    _validated_tone_mapping(mode, exposure, "tone_map")
    H, W = _rgb_image_size(img, "tone_map")
    T = promote_type(eltype(img), typeof(exposure), Float64)
    out = Array{T}(undef, H, W, 3)
    @inbounds for j in 1:W, i in 1:H
        r, g, b = _tone_map_rgb(mode, img[i, j, 1], img[i, j, 2], img[i, j, 3], exposure)
        out[i, j, 1] = r; out[i, j, 2] = g; out[i, j, 3] = b
    end
    return out
end

function tone_map(color::Color3, mode::Symbol; exposure::Real=1.0)
    _validated_tone_mapping(mode, exposure, "tone_map")
    r, g, b = _tone_map_rgb(mode, color.r, color.g, color.b, exposure)
    T = promote_type(typeof(r), typeof(g), typeof(b))
    return Color3{T}(r, g, b)
end

"""
    output_pass(; tone_mapping=:none, exposure=1.0, output_color_space=:srgb)

[`EffectComposer`](@ref) pass equivalent to three.js `OutputPass`
(`examples/jsm/shaders/OutputShader.js`): apply [`tone_map`](@ref) with
`tone_mapping` and `exposure`, then, for `output_color_space=:srgb`, the sRGB
transfer function [`linear_to_srgb`](@ref) per channel. `:linear` output skips
the transfer. Like the shader, the pass does not clamp values that the selected
operator leaves outside `[0, 1]`; [`render_to_rgb8`](@ref) clamps on
quantization. Returns an `img -> img` closure producing a new H×W×3 array.
"""
function output_pass(; tone_mapping::Symbol=:none, exposure::Real=1.0,
                     output_color_space::Symbol=:srgb)
    _validated_tone_mapping(tone_mapping, exposure, "output_pass")
    (output_color_space === :srgb || output_color_space === :linear) ||
        throw(ArgumentError("output_pass output_color_space must be :srgb or :linear"))
    srgb = output_color_space === :srgb
    return function (img::AbstractArray)
        out = tone_map(img, tone_mapping; exposure=exposure)
        if srgb
            @inbounds for i in eachindex(out)
                out[i] = linear_to_srgb(out[i])
            end
        end
        return out
    end
end

# ========================== Supersample (MSAA) ==========================

"""Box-average downsample an H·ss × W·ss image to H × W."""
function downsample(img::AbstractArray, ss::Int)
    ss > 0 || throw(ArgumentError("downsample scale must be positive"))
    Hb, Wb = _rgb_image_size(img, "downsample")
    (Hb % ss == 0 && Wb % ss == 0) ||
        throw(ArgumentError("downsample image dimensions must be divisible by scale"))
    H, W = Hb ÷ ss, Wb ÷ ss
    out = Array{Float64}(undef, H, W, 3)
    downsample!(out, img, ss)
    return out
end

function downsample!(out::AbstractArray, img::AbstractArray, ss::Int)
    ss > 0 || throw(ArgumentError("downsample scale must be positive"))
    Hb, Wb = _rgb_image_size(img, "downsample")
    (Hb % ss == 0 && Wb % ss == 0) ||
        throw(ArgumentError("downsample image dimensions must be divisible by scale"))
    H, W = Hb ÷ ss, Wb ÷ ss
    Ho, Wo = _rgb_image_size(out, "downsample output")
    (Ho == H && Wo == W) ||
        throw(ArgumentError("downsample output dimensions must match input ÷ scale"))
    # Convert before multiplication: `ss * ss` can overflow Int even though
    # the reciprocal is representable and the input dimensions already prove
    # every loop/index product is in range.
    inv = 1.0 / (Float64(ss) * Float64(ss))
    @inbounds for c in 1:3, j in 1:W, i in 1:H
        s = 0.0
        finite_samples = true
        for di in 0:ss-1, dj in 0:ss-1
            sample =
                Float64(img[(i-1)*ss + di + 1,
                            (j-1)*ss + dj + 1, c])
            s += sample
            finite_samples &= isfinite(sample)
        end
        average = s * inv
        if !isfinite(average) && finite_samples
            represented_sum =
                _float_zero_representation(Float64)
            for di in 0:ss-1, dj in 0:ss-1
                sample =
                    Float64(img[(i-1)*ss + di + 1,
                                (j-1)*ss + dj + 1, c])
                represented_sum = _float_representation_add(
                    represented_sum,
                    _float_value_representation(sample),
                )
            end
            represented_average = _float_representation_multiply(
                represented_sum,
                _float_value_representation(inv),
            )
            average =
                _float_representation_value(represented_average)
        end
        out[i, j, c] = average
    end
    return out
end

function _resolve_min_depth!(out::AbstractMatrix, depth::AbstractMatrix, ss::Int)
    ss > 0 || throw(ArgumentError("depth resolve scale must be positive"))
    Hb, Wb = size(depth)
    (Hb % ss == 0 && Wb % ss == 0) ||
        throw(ArgumentError("depth dimensions must be divisible by scale"))
    H, W = Hb ÷ ss, Wb ÷ ss
    size(out) == (H, W) ||
        throw(ArgumentError("depth output dimensions must match input ÷ scale"))
    @inbounds for j in 1:W, i in 1:H
        d = eltype(out)(Inf)
        for dj in 0:ss-1, di in 0:ss-1
            sample = depth[(i - 1) * ss + di + 1, (j - 1) * ss + dj + 1]
            sample < d && (d = sample)
        end
        out[i, j] = d
    end
    return out
end

"""Render at `ss`× resolution and box-downsample — supersampled anti-aliasing."""
function render_aa(scene::Scene, camera::AbstractCamera, width::Int, height::Int;
                   ss::Int=2, shading::Symbol=:flat, shadows::Bool=false,
                   logarithmic_depth::Bool=false)
    ss > 0 || throw(ArgumentError("render_aa ss must be positive"))
    (width > 0 && height > 0) ||
        throw(ArgumentError("render_aa dimensions must be positive"))
    big_w = _render_checked_mul(width, ss, "render_aa supersampled width")
    big_h = _render_checked_mul(height, ss, "render_aa supersampled height")
    rt = RenderTarget(big_w, big_h)
    # Dithering and the polygon offset slope follow the output pixels.
    _object_tree_has_per_pixel_state(scene) && (rt = _supersampled_target(rt, ss))
    render!(rt, scene, camera; shading=shading, shadows=shadows,
            logarithmic_depth=logarithmic_depth)
    return downsample(rt.color, ss)
end

"""
    render_msaa!(rt, scene, camera; samples=4, shading=:flat, shadows=false, cache=nothing)

In-renderer multisample anti-aliasing: render an internal ⌈√samples⌉× target and
box-downsample into `rt.color`. Unlike `render_aa` (which returns an array), this
fills the supplied `RenderTarget`, so the renderer itself yields an AA frame.
Pass `cache=RenderCache()` to reuse the internal high-resolution render target
and renderer scratch buffers across frames.
"""
function render_msaa!(rt::RenderTarget, scene::Scene, camera::AbstractCamera;
                      samples::Int=4, shading::Symbol=:flat, shadows::Bool=false,
                      cache=nothing, logarithmic_depth::Bool=false)
    samples > 0 || throw(ArgumentError("render_msaa! samples must be positive"))
    # Exact integer ceil(sqrt(samples)); avoids Float64 rounding at large Ints.
    ss = isqrt(samples - 1) + 1
    ss == 1 && return render!(rt, scene, camera; shading=shading, shadows=shadows,
                              logarithmic_depth=logarithmic_depth,
                              cache=cache)
    # Supersampling would take the bump map's and alpha_hash's screen
    # derivatives over subsamples, flattening the bump and refining the hash
    # scale by the supersampling factor; a GPU forms them per pixel.
    _object_tree_has_bump(scene) && throw(ArgumentError(
        "render_msaa! supersamples and cannot reproduce the per-pixel derivatives of bump_map or alpha_hash; use render!"))
    big_w = _render_checked_mul(
        rt.width, ss, "render_msaa! supersampled width")
    big_h = _render_checked_mul(
        rt.height, ss, "render_msaa! supersampled height")
    # The supersampled target carries the factor, so the smooth rasterizers' screen
    # derivatives (geometryRoughness) span one output pixel, as the GPU's do under MSAA.
    big = cache === nothing ? _render_msaa_target(RenderTarget(big_w, big_h), ss) :
          _render_cache_msaa_target!(cache, big_w, big_h, ss)
    # A GPU runs the fragment shader once per pixel under MSAA: dithering hashes
    # the pixel's gl_FragCoord and the polygon offset's slope is per pixel, so
    # the supersampled frame takes both from the output pixel.
    _object_tree_has_per_pixel_state(scene) && (big = _supersampled_target(big, ss))
    render!(big, scene, camera; shading=shading, shadows=shadows,
            logarithmic_depth=logarithmic_depth,
            cache=cache === nothing ? nothing : cache)
    downsample!(rt.color, big.color, ss)
    _resolve_min_depth!(rt.depth, big.depth, ss)
    return rt
end

@noinline function _material_per_pixel_state(material::AbstractMaterial)
    state = material_state(material)
    return _material_dithers(material) ||
           (state.polygon_offset && state.polygon_offset_factor != 0)
end

function _object_tree_has_per_pixel_state(object)
    if hasproperty(object, :material)
        material = getproperty(object, :material)
        material isa AbstractMaterial && _material_per_pixel_state(material) && return true
    end
    for child in object.children
        _object_tree_has_per_pixel_state(child) && return true
    end
    return false
end

function _object_tree_has_bump(object)
    if hasproperty(object, :material)
        material = getproperty(object, :material)
        material isa AbstractMaterial && _material_needs_pixel_derivatives(material) &&
            return true
    end
    for child in object.children
        _object_tree_has_bump(child) && return true
    end
    return false
end

# ========================== Pooled rendering (bounded allocation) ==========================

mutable struct _SpriteRenderState
    stamp::Union{Nothing,Matrix{Int}}
    stamp_id::Int
end

mutable struct _RenderPrimitiveFlags
    sprites::Bool
    lines::Bool
    points::Bool
end

_RenderPrimitiveFlags() = _RenderPrimitiveFlags(false, false, false)

@inline function _reset_render_primitive_flags!(flags::_RenderPrimitiveFlags)
    flags.sprites = false
    flags.lines = false
    flags.points = false
    return flags
end

mutable struct _InstancedMaterialState
    mesh::Union{Nothing,InstancedMesh}
    base_material::Any
    colors::Vector{Color3{Float64}}
    materials::Any
end

_InstancedMaterialState() =
    _InstancedMaterialState(nothing, nothing, Color3{Float64}[], AbstractMaterial[])

# One screen-space triangle that `render_tiled!` transforms, clips, projects and
# shades once per frame, then rasterizes in every row band it overlaps.
# `ymin:ymax` is the row range `_rasterize_tri!` would clamp it to before
# applying a band's limits.
struct _TiledTri
    s1x::Float64
    s1y::Float64
    z1::Float64
    s2x::Float64
    s2y::Float64
    z2::Float64
    s3x::Float64
    s3y::Float64
    z3::Float64
    color::Color3{Float64}
    ymin::Int
    ymax::Int
end

# A `_TiledTri` with the perspective-correct varyings that per-fragment
# clipping planes, fog and alpha testing interpolate.
struct _TiledAttrTri
    tri::_TiledTri
    wp1::Vec3{Float64}
    wp2::Vec3{Float64}
    wp3::Vec3{Float64}
    iw1::Float64
    iw2::Float64
    iw3::Float64
    uv1::Vec2{Float64}
    uv2::Vec2{Float64}
    uv3::Vec2{Float64}
    uv2_1::Vec2{Float64}
    uv2_2::Vec2{Float64}
    uv2_3::Vec2{Float64}
end

const _TILED_PLAIN_DRAW = 0x00
const _TILED_WORLD_DRAW = 0x01
const _TILED_ALPHA_DRAW = 0x02

# The recorded triangles of one opaque flat mesh or instance: records
# `first:last` of worker `worker`'s buffer (`tiled_attr_tris` unless `mode` is
# `_TILED_PLAIN_DRAW`), with the fragment state the band rasterizer needs.
struct _TiledFlatDraw
    worker::Int
    first::Int
    last::Int
    mode::UInt8
    depth_test::Bool
    depth_write::Bool
    alpha_test::Float64
    alpha_base::Float64
    planes::Vector{Plane{Float64}}
    albedo_map::Union{Nothing,Texture}
    alpha_map::Union{Nothing,Texture}
    # The material draws without scene fog (MeshDepthMaterial and
    # MeshNormalMaterial, see `_material_fog_target`).
    fogless::Bool
    # The material's depth function, colour mask, dithering and polygon offset.
    ops::_FragmentOps
    # MaterialState.clip_intersection with more than one plane: `planes` clip
    # only where a fragment is outside all of them.
    clip_intersection::Bool
end

_TiledFlatDraw() = _TiledFlatDraw(1, 1, 0, _TILED_PLAIN_DRAW, true, true, 0.0, 1.0,
                                  _NO_PLANES, nothing, nothing, false,
                                  _DEFAULT_FRAGMENT_OPS, false)

"""
Reusable scratch buffers for the flat opaque path, so repeated frames allocate a
bounded amount (independent of frame count). Mesh/light lists and the per-face
colour buffer are reused via [`render_pooled!`].
"""
mutable struct RenderCache
    meshes::Vector{Mesh}
    lights::Vector{SceneLight}
    instanced::Vector{InstancedMesh}
    instanced_materials::Vector{_InstancedMaterialState}
    skinned::Vector{SkinnedMesh}
    skinned_meshes::Vector{Mesh}
    morph_meshes::Vector{Mesh}
    mesh_worlds::Vector{Mat4{Float64}}
    instanced_worlds::Vector{Mat4{Float64}}
    primitives::Vector{AbstractObject3D}
    primitive_worlds::Vector{Mat4{Float64}}
    transparent::Vector{Mesh}
    transparent_worlds::Vector{Mat4{Float64}}
    opaque_flat::Vector{Mesh}
    opaque_flat_worlds::Vector{Mat4{Float64}}
    smooth_meshes::Vector{Mesh}
    smooth_worlds::Vector{Mat4{Float64}}
    wireframe_meshes::Vector{Mesh}
    wireframe_worlds::Vector{Mat4{Float64}}
    tri::Vector{Vec4{Float64}}
    clipped::Vector{Vec4{Float64}}
    sx::Vector{Float64}
    sy::Vector{Float64}
    sz::Vector{Float64}
    colors::Vector{Color3{Float64}}
    stamp::Matrix{Int}
    primitive_stamp::Matrix{Int}
    wire_stamp::Matrix{Int}
    wire_stamp_id::Int
    wire_edges::Set{Tuple{Int,Int}}
    sprite_state::_SpriteRenderState
    primitive_flags::_RenderPrimitiveFlags
    smooth_tri::Vector{ShadeVtx}
    smooth_clipped::Vector{ShadeVtx}
    smooth_iw::Vector{Float64}
    msaa_target::Union{Nothing,RenderTarget{Float64}}
    bound_geometries::Vector{BufferGeometry}
    bounds::Vector{BoundingSphere{Float64}}
    shadow_depths::Vector{Matrix{Float64}}
    shadow_maps::IdDict{AbstractLight,ShadowMap}
    mesh_depths::Vector{Float64}
    transparent_items::Vector{_TransparentRenderItem}
    skinned_matrices::Vector{Mat4{Float64}}
    morph_positions::Vector{Vec3{Float64}}
    # `render_tiled!` per-frame triangle records: each worker owns the records
    # it produced; the first cache holds the draw table shared by every band.
    tiled_tris::Vector{_TiledTri}
    tiled_attr_tris::Vector{_TiledAttrTri}
    tiled_draws::Vector{_TiledFlatDraw}
    tiled_jobs::Vector{NTuple{2,Int}}
    tiled_job_weights::Vector{Int}
    tiled_worker_starts::Vector{Int}
    tiled_steps::Vector{Tuple{UInt8,Int}}
end
function RenderCache()
    cl = Vector{Vec4{Float64}}(undef, 0); sizehint!(cl, 6)
    scl = Vector{ShadeVtx}(undef, 0); sizehint!(scl, 6)
    RenderCache(Mesh[], SceneLight[], InstancedMesh[], _InstancedMaterialState[],
                SkinnedMesh[],
                Mesh[], Mesh[], Mat4{Float64}[], Mat4{Float64}[],
                AbstractObject3D[], Mat4{Float64}[],
                Mesh[], Mat4{Float64}[], Mesh[], Mat4{Float64}[],
                Mesh[], Mat4{Float64}[], Mesh[], Mat4{Float64}[],
                Vector{Vec4{Float64}}(undef, 3), cl,
                Vector{Float64}(undef, 8), Vector{Float64}(undef, 8), Vector{Float64}(undef, 8),
                Color3{Float64}[], zeros(Int, 0, 0), zeros(Int, 0, 0),
                zeros(Int, 0, 0), 0,
                Set{Tuple{Int,Int}}(),
                _SpriteRenderState(nothing, 0), _RenderPrimitiveFlags(),
                Vector{ShadeVtx}(undef, 3), scl, Vector{Float64}(undef, 8), nothing,
                BufferGeometry[], BoundingSphere{Float64}[],
                Matrix{Float64}[], IdDict{AbstractLight,ShadowMap}(),
                Float64[], _TransparentRenderItem[], Mat4{Float64}[],
                Vec3{Float64}[], _TiledTri[], _TiledAttrTri[], _TiledFlatDraw[],
                NTuple{2,Int}[], Int[], Int[], Tuple{UInt8,Int}[])
end

function _reset_render_cache_scene_refs!(cache::RenderCache)
    # Render entry points use different subsets of these lists. Release prior
    # scene owners even when the next path does not use that list or feature.
    empty!(cache.meshes)
    empty!(cache.mesh_worlds)
    empty!(cache.lights)
    empty!(cache.instanced)
    empty!(cache.instanced_worlds)
    empty!(cache.skinned)
    empty!(cache.primitives)
    empty!(cache.primitive_worlds)
    empty!(cache.transparent)
    empty!(cache.transparent_worlds)
    empty!(cache.opaque_flat)
    empty!(cache.opaque_flat_worlds)
    empty!(cache.smooth_meshes)
    empty!(cache.smooth_worlds)
    empty!(cache.wireframe_meshes)
    empty!(cache.wireframe_worlds)
    empty!(cache.bound_geometries)
    empty!(cache.bounds)
    isempty(cache.shadow_maps) || empty!(cache.shadow_maps)
    # Draw records reference material planes and textures.
    empty!(cache.tiled_draws)
    return cache
end

# The cached supersampled target owns its view state (only the pixel scale changes
# between calls), so `render_msaa!` with a cache allocates nothing per frame.
function _render_cache_msaa_target!(cache::RenderCache, width::Int, height::Int,
                                    pixel_scale::Int=1)
    target = cache.msaa_target
    if target === nothing || target.width != width || target.height != height ||
       target.view_state === nothing
        target = _render_msaa_target(RenderTarget(width, height),
                                     _RenderViewState(nothing, Mat4(), 0.0, 1.0))
        cache.msaa_target = target
    end
    target.view_state.pixel_scale = Float64(pixel_scale)
    return target
end

# View states carrying only a supersampling factor of 2-8 (`samples` up to 64), shared
# by uncached `render_msaa!` calls so they allocate no state. Never mutated: the cached
# target above owns its own.
const _PIXEL_SCALE_STATES = Tuple(_RenderViewState(nothing, Mat4(), 0.0, Float64(k))
                                  for k in 1:8)

_render_msaa_target(target::RenderTarget, pixel_scale::Int) =
    _render_msaa_target(target, 1 <= pixel_scale <= length(_PIXEL_SCALE_STATES) ?
                        _PIXEL_SCALE_STATES[pixel_scale] :
                        _RenderViewState(nothing, Mat4(), 0.0, Float64(pixel_scale)))
_render_msaa_target(target::RenderTarget{T}, state::_RenderViewState) where {T} =
    RenderTarget{T}(target.width, target.height, target.color, target.depth, state)

@inline _instanced_geometry(mesh::InstancedMesh)::BufferGeometry = mesh.geometry
@inline _instanced_material(mesh::InstancedMesh)::AbstractMaterial = mesh.material
@inline _line_geometry(obj::LineObject)::BufferGeometry = obj.geometry
@inline _line_geometry(obj::LineSegments)::BufferGeometry = obj.geometry
@inline _line_geometry(obj::LineLoop)::BufferGeometry = obj.geometry
@inline _points_geometry(obj::PointsObject)::BufferGeometry = obj.geometry

@inline _render_primitive_material(object::Sprite)::AbstractMaterial =
    object.material
@inline _render_primitive_material(object::LineObject)::AbstractMaterial =
    object.material
@inline _render_primitive_material(object::LineSegments)::AbstractMaterial =
    object.material
@inline _render_primitive_material(object::LineLoop)::AbstractMaterial =
    object.material
@inline _render_primitive_material(object::PointsObject)::AbstractMaterial =
    object.material
@inline _render_primitive_material(object::InstancedMesh)::AbstractMaterial =
    _instanced_material(object)

@inline _render_primitive_item_kind(::Sprite) =
    _TRANSPARENT_SPRITE_ITEM
@inline _render_primitive_item_kind(
    ::Union{LineObject,LineSegments,LineLoop}) =
    _TRANSPARENT_LINE_ITEM
@inline _render_primitive_item_kind(::PointsObject) =
    _TRANSPARENT_POINT_ITEM

@inline _same_instanced_base_material(a, b) = a === b || a == b

function _instanced_material_state!(states::Vector{_InstancedMaterialState}, slot::Int)
    @inbounds while length(states) < slot
        push!(states, _InstancedMaterialState())
    end
    return states[slot]
end

function _prepare_instanced_material_states!(states::Vector{_InstancedMaterialState},
                                             objects::Vector{InstancedMesh})
    length(states) > length(objects) && resize!(states, length(objects))
    for slot in eachindex(states)
        state = states[slot]
        object = objects[slot]
        if state.mesh !== object ||
           (state.base_material !== nothing &&
            !_same_instanced_base_material(state.base_material, object.material))
            # Skipped batches may never reach _instanced_materials! this frame.
            state.mesh = object
            state.base_material = nothing
            empty!(state.colors)
            empty!(state.materials)
        end
    end
    return states
end

function _instanced_materials!(states::Vector{_InstancedMaterialState}, slot::Int,
                               mesh::InstancedMesh, mat,
                               colors::Vector{Color3{Float64}})
    state = _instanced_material_state!(states, slot)
    n = length(colors)
    M = typeof(mat)
    same_base = state.mesh === mesh &&
                _same_instanced_base_material(state.base_material, mat) &&
                state.materials isa Vector{M}
    if !same_base
        state.mesh = mesh
        state.base_material = mat
        resize!(state.colors, n)
        materials = Vector{M}(undef, n)
        state.materials = materials
        @inbounds for i in 1:n
            c = colors[i]
            state.colors[i] = c
            materials[i] = _with_vertex_color(mat, c)
        end
        return materials
    end
    materials = state.materials::Vector{M}
    initialized_n = min(length(state.colors), length(materials))
    length(state.colors) == n || resize!(state.colors, n)
    length(materials) == n || resize!(materials, n)
    @inbounds for i in 1:n
        c = colors[i]
        if i > initialized_n || state.colors[i] != c
            state.colors[i] = c
            materials[i] = _with_vertex_color(mat, c)
        end
    end
    return materials
end

@inline function _cached_instanced_material_at(
        states::Vector{_InstancedMaterialState}, slot::Int,
        instance_index::Int, ::M) where {M<:AbstractMaterial}
    materials = states[slot].materials::Vector{M}
    return materials[instance_index]
end

function _rasterize_flat_mesh_cached!(rt::RenderTarget, geo::BufferGeometry,
                                      mat::AbstractMaterial, mesh::Mesh, world::Mat4,
                                      lights, proj::Mat4, view::Mat4, near,
                                      cam_pos::Vec3, tri, clipped, sx, sy, sz,
                                      colorbuf::Vector{Color3{Float64}},
                                      alpha, stamp, stamp_id::Int, shadow_fn,
                                      xlo::Int, xhi::Int, ylo::Int, yhi::Int,
                                      clipping_planes, log_depth::Bool,
                                      inv_log_far::Float64, ortho_dir,
                                      flat_attr_tri=nothing,
                                      flat_attr_clipped=nothing,
                                      flat_iw=nothing)
    mesh_shadow_fn = shadow_fn === nothing ? nothing : (mesh.receive_shadow ? shadow_fn : nothing)
    mesh_clipping_planes = _combined_clipping_planes(clipping_planes,
                                                     material_clipping_planes(mat),
                                                     _material_clip_intersection(mat))
    _rasterize_geo_flat!(rt, geo, world, _world_mirrors_faces(world), mat, lights,
                         proj, view, near, cam_pos,
                         tri, clipped, sx, sy, sz; alpha=alpha, stamp=stamp,
                         stamp_id=stamp_id, shadow_fn=mesh_shadow_fn, xlo=xlo, xhi=xhi,
                         ylo=ylo, yhi=yhi, colorbuf=colorbuf,
                         clipping_planes=mesh_clipping_planes, log_depth=log_depth,
                         inv_log_far=inv_log_far, ortho_dir=ortho_dir,
                         flat_attr_tri=flat_attr_tri,
                         flat_attr_clipped=flat_attr_clipped,
                         flat_iw=flat_iw)
end

function _rasterize_flat_mesh_from_mesh!(rt::RenderTarget, mesh::Mesh, world::Mat4,
                                         lights, proj::Mat4, view::Mat4, near,
                                         cam_pos::Vec3, tri, clipped, sx, sy, sz,
                                         colorbuf::Vector{Color3{Float64}},
                                         alpha, stamp, stamp_id::Int, shadow_fn,
                                         xlo::Int, xhi::Int, ylo::Int, yhi::Int,
                                         clipping_planes, log_depth::Bool,
                                         inv_log_far::Float64, ortho_dir,
                                         flat_attr_tri=nothing,
                                         flat_attr_clipped=nothing,
                                         flat_iw=nothing)
    geo = _mesh_geometry(mesh)
    mat = mesh.material
    if mat isa MeshBasicMaterial
        _rasterize_flat_mesh_cached!(rt, geo, mat, mesh, world, lights, proj, view, near,
                                     cam_pos, tri, clipped, sx, sy, sz, colorbuf,
                                     alpha, stamp, stamp_id, shadow_fn, xlo, xhi,
                                     ylo, yhi, clipping_planes, log_depth, inv_log_far,
                                     ortho_dir, flat_attr_tri, flat_attr_clipped,
                                     flat_iw)
    elseif mat isa MeshLambertMaterial
        _rasterize_flat_mesh_cached!(rt, geo, mat, mesh, world, lights, proj, view, near,
                                     cam_pos, tri, clipped, sx, sy, sz, colorbuf,
                                     alpha, stamp, stamp_id, shadow_fn, xlo, xhi,
                                     ylo, yhi, clipping_planes, log_depth, inv_log_far,
                                     ortho_dir, flat_attr_tri, flat_attr_clipped,
                                     flat_iw)
    elseif mat isa MeshPhongMaterial
        _rasterize_flat_mesh_cached!(rt, geo, mat, mesh, world, lights, proj, view, near,
                                     cam_pos, tri, clipped, sx, sy, sz, colorbuf,
                                     alpha, stamp, stamp_id, shadow_fn, xlo, xhi,
                                     ylo, yhi, clipping_planes, log_depth, inv_log_far,
                                     ortho_dir, flat_attr_tri, flat_attr_clipped,
                                     flat_iw)
    elseif mat isa MeshStandardMaterial
        _rasterize_flat_mesh_cached!(rt, geo, mat, mesh, world, lights, proj, view, near,
                                     cam_pos, tri, clipped, sx, sy, sz, colorbuf,
                                     alpha, stamp, stamp_id, shadow_fn, xlo, xhi,
                                     ylo, yhi, clipping_planes, log_depth, inv_log_far,
                                     ortho_dir, flat_attr_tri, flat_attr_clipped,
                                     flat_iw)
    elseif mat isa MeshNormalMaterial
        _rasterize_flat_mesh_cached!(rt, geo, mat, mesh, world, lights, proj, view, near,
                                     cam_pos, tri, clipped, sx, sy, sz, colorbuf,
                                     alpha, stamp, stamp_id, shadow_fn, xlo, xhi,
                                     ylo, yhi, clipping_planes, log_depth, inv_log_far,
                                     ortho_dir, flat_attr_tri, flat_attr_clipped,
                                     flat_iw)
    elseif mat isa MeshPhysicalMaterial
        _rasterize_flat_mesh_cached!(rt, geo, mat, mesh, world, lights, proj, view, near,
                                     cam_pos, tri, clipped, sx, sy, sz, colorbuf,
                                     alpha, stamp, stamp_id, shadow_fn, xlo, xhi,
                                     ylo, yhi, clipping_planes, log_depth, inv_log_far,
                                     ortho_dir, flat_attr_tri, flat_attr_clipped,
                                     flat_iw)
    elseif mat isa MeshToonMaterial
        _rasterize_flat_mesh_cached!(rt, geo, mat, mesh, world, lights, proj, view, near,
                                     cam_pos, tri, clipped, sx, sy, sz, colorbuf,
                                     alpha, stamp, stamp_id, shadow_fn, xlo, xhi,
                                     ylo, yhi, clipping_planes, log_depth, inv_log_far,
                                     ortho_dir, flat_attr_tri, flat_attr_clipped,
                                     flat_iw)
    elseif mat isa MeshMatcapMaterial
        _rasterize_flat_mesh_cached!(rt, geo, mat, mesh, world, lights, proj, view, near,
                                     cam_pos, tri, clipped, sx, sy, sz, colorbuf,
                                     alpha, stamp, stamp_id, shadow_fn, xlo, xhi,
                                     ylo, yhi, clipping_planes, log_depth, inv_log_far,
                                     ortho_dir, flat_attr_tri, flat_attr_clipped,
                                     flat_iw)
    elseif mat isa MeshDepthMaterial
        _rasterize_flat_mesh_cached!(rt, geo, mat, mesh, world, lights, proj, view, near,
                                     cam_pos, tri, clipped, sx, sy, sz, colorbuf,
                                     alpha, stamp, stamp_id, shadow_fn, xlo, xhi,
                                     ylo, yhi, clipping_planes, log_depth, inv_log_far,
                                     ortho_dir, flat_attr_tri, flat_attr_clipped,
                                     flat_iw)
    elseif mat isa ShaderMaterial
        _rasterize_flat_mesh_cached!(rt, geo, mat, mesh, world, lights, proj, view, near,
                                     cam_pos, tri, clipped, sx, sy, sz, colorbuf,
                                     alpha, stamp, stamp_id, shadow_fn, xlo, xhi,
                                     ylo, yhi, clipping_planes, log_depth, inv_log_far,
                                     ortho_dir, flat_attr_tri, flat_attr_clipped,
                                     flat_iw)
    else
        _rasterize_flat_mesh_cached!(rt, geo, mat::AbstractMaterial, mesh, world, lights,
                                     proj, view, near, cam_pos, tri, clipped, sx, sy,
                                     sz, colorbuf, alpha, stamp, stamp_id, shadow_fn,
                                     xlo, xhi, ylo, yhi, clipping_planes, log_depth,
                                     inv_log_far, ortho_dir, flat_attr_tri,
                                     flat_attr_clipped, flat_iw)
    end
end

function _rasterize_flat_mesh_material_opacity_cached!(rt::RenderTarget,
                                                       geo::BufferGeometry,
                                                       mat::AbstractMaterial,
                                                       mesh::Mesh, world::Mat4,
                                                       lights, proj::Mat4, view::Mat4,
                                                       near, cam_pos::Vec3, tri,
                                                       clipped, sx, sy, sz,
                                                       colorbuf::Vector{Color3{Float64}},
                                                       stamp, stamp_id::Int, shadow_fn,
                                                       xlo::Int, xhi::Int, ylo::Int,
                                                       yhi::Int, clipping_planes,
                                                       log_depth::Bool,
                                                       inv_log_far::Float64,
                                                       ortho_dir,
                                                       flat_attr_tri=nothing,
                                                       flat_attr_clipped=nothing,
                                                       flat_iw=nothing)
    _rasterize_flat_mesh_cached!(rt, geo, mat, mesh, world, lights, proj, view,
                                 near, cam_pos, tri, clipped, sx, sy, sz,
                                 colorbuf, Float64(material_opacity(mat)), stamp,
                                 stamp_id, shadow_fn, xlo, xhi, ylo, yhi,
                                 clipping_planes, log_depth, inv_log_far, ortho_dir,
                                 flat_attr_tri, flat_attr_clipped, flat_iw)
end

function _rasterize_flat_mesh_material_opacity_from_mesh!(rt::RenderTarget,
                                                          mesh::Mesh, world::Mat4,
                                                          lights, proj::Mat4, view::Mat4,
                                                          near, cam_pos::Vec3, tri,
                                                          clipped, sx, sy, sz,
                                                          colorbuf::Vector{Color3{Float64}},
                                                          stamp, stamp_id::Int, shadow_fn,
                                                          xlo::Int, xhi::Int, ylo::Int,
                                                          yhi::Int, clipping_planes,
                                                          log_depth::Bool,
                                                          inv_log_far::Float64,
                                                          ortho_dir,
                                                          flat_attr_tri=nothing,
                                                          flat_attr_clipped=nothing,
                                                          flat_iw=nothing)
    geo = _mesh_geometry(mesh)
    mat = mesh.material
    if mat isa MeshBasicMaterial
        _rasterize_flat_mesh_material_opacity_cached!(
            rt, geo, mat, mesh, world, lights, proj, view, near, cam_pos, tri,
            clipped, sx, sy, sz, colorbuf, stamp, stamp_id, shadow_fn, xlo, xhi,
            ylo, yhi, clipping_planes, log_depth, inv_log_far, ortho_dir,
            flat_attr_tri, flat_attr_clipped, flat_iw)
    elseif mat isa MeshLambertMaterial
        _rasterize_flat_mesh_material_opacity_cached!(
            rt, geo, mat, mesh, world, lights, proj, view, near, cam_pos, tri,
            clipped, sx, sy, sz, colorbuf, stamp, stamp_id, shadow_fn, xlo, xhi,
            ylo, yhi, clipping_planes, log_depth, inv_log_far, ortho_dir,
            flat_attr_tri, flat_attr_clipped, flat_iw)
    elseif mat isa MeshPhongMaterial
        _rasterize_flat_mesh_material_opacity_cached!(
            rt, geo, mat, mesh, world, lights, proj, view, near, cam_pos, tri,
            clipped, sx, sy, sz, colorbuf, stamp, stamp_id, shadow_fn, xlo, xhi,
            ylo, yhi, clipping_planes, log_depth, inv_log_far, ortho_dir,
            flat_attr_tri, flat_attr_clipped, flat_iw)
    elseif mat isa MeshStandardMaterial
        _rasterize_flat_mesh_material_opacity_cached!(
            rt, geo, mat, mesh, world, lights, proj, view, near, cam_pos, tri,
            clipped, sx, sy, sz, colorbuf, stamp, stamp_id, shadow_fn, xlo, xhi,
            ylo, yhi, clipping_planes, log_depth, inv_log_far, ortho_dir,
            flat_attr_tri, flat_attr_clipped, flat_iw)
    elseif mat isa MeshNormalMaterial
        _rasterize_flat_mesh_material_opacity_cached!(
            rt, geo, mat, mesh, world, lights, proj, view, near, cam_pos, tri,
            clipped, sx, sy, sz, colorbuf, stamp, stamp_id, shadow_fn, xlo, xhi,
            ylo, yhi, clipping_planes, log_depth, inv_log_far, ortho_dir,
            flat_attr_tri, flat_attr_clipped, flat_iw)
    elseif mat isa MeshPhysicalMaterial
        _rasterize_flat_mesh_material_opacity_cached!(
            rt, geo, mat, mesh, world, lights, proj, view, near, cam_pos, tri,
            clipped, sx, sy, sz, colorbuf, stamp, stamp_id, shadow_fn, xlo, xhi,
            ylo, yhi, clipping_planes, log_depth, inv_log_far, ortho_dir,
            flat_attr_tri, flat_attr_clipped, flat_iw)
    elseif mat isa MeshToonMaterial
        _rasterize_flat_mesh_material_opacity_cached!(
            rt, geo, mat, mesh, world, lights, proj, view, near, cam_pos, tri,
            clipped, sx, sy, sz, colorbuf, stamp, stamp_id, shadow_fn, xlo, xhi,
            ylo, yhi, clipping_planes, log_depth, inv_log_far, ortho_dir,
            flat_attr_tri, flat_attr_clipped, flat_iw)
    elseif mat isa MeshMatcapMaterial
        _rasterize_flat_mesh_material_opacity_cached!(
            rt, geo, mat, mesh, world, lights, proj, view, near, cam_pos, tri,
            clipped, sx, sy, sz, colorbuf, stamp, stamp_id, shadow_fn, xlo, xhi,
            ylo, yhi, clipping_planes, log_depth, inv_log_far, ortho_dir,
            flat_attr_tri, flat_attr_clipped, flat_iw)
    elseif mat isa MeshDepthMaterial
        _rasterize_flat_mesh_material_opacity_cached!(
            rt, geo, mat, mesh, world, lights, proj, view, near, cam_pos, tri,
            clipped, sx, sy, sz, colorbuf, stamp, stamp_id, shadow_fn, xlo, xhi,
            ylo, yhi, clipping_planes, log_depth, inv_log_far, ortho_dir,
            flat_attr_tri, flat_attr_clipped, flat_iw)
    elseif mat isa ShaderMaterial
        _rasterize_flat_mesh_material_opacity_cached!(
            rt, geo, mat, mesh, world, lights, proj, view, near, cam_pos, tri,
            clipped, sx, sy, sz, colorbuf, stamp, stamp_id, shadow_fn, xlo, xhi,
            ylo, yhi, clipping_planes, log_depth, inv_log_far, ortho_dir,
            flat_attr_tri, flat_attr_clipped, flat_iw)
    else
        _rasterize_flat_mesh_material_opacity_cached!(
            rt, geo, mat::AbstractMaterial, mesh, world, lights, proj, view, near,
            cam_pos, tri, clipped, sx, sy, sz, colorbuf, stamp, stamp_id,
            shadow_fn, xlo, xhi, ylo, yhi, clipping_planes, log_depth,
            inv_log_far, ortho_dir, flat_attr_tri, flat_attr_clipped,
            flat_iw)
    end
    return nothing
end

function _rasterize_flat_mesh_pooled_from_mesh!(rt::RenderTarget, mesh::Mesh, world::Mat4,
                                                lights, proj::Mat4, view::Mat4, near,
                                                cam_pos::Vec3, tri, clipped, sx, sy, sz,
                                                colorbuf::Vector{Color3{Float64}},
                                                xlo::Int, xhi::Int, ylo::Int, yhi::Int,
                                                ortho_dir,
                                                flat_attr_tri=nothing,
                                                flat_attr_clipped=nothing,
                                                flat_iw=nothing)
    geo = _mesh_geometry(mesh)
    mat = mesh.material
    if mat isa MeshBasicMaterial
        _rasterize_geo_flat_pooled!(rt, geo, world, mat, lights, proj, view, near,
                                    cam_pos, tri, clipped, sx, sy, sz, colorbuf;
                                    xlo=xlo, xhi=xhi, ylo=ylo, yhi=yhi,
                                    ortho_dir=ortho_dir,
                                    flat_attr_tri=flat_attr_tri,
                                    flat_attr_clipped=flat_attr_clipped,
                                    flat_iw=flat_iw)
    elseif mat isa MeshLambertMaterial
        _rasterize_geo_flat_pooled!(rt, geo, world, mat, lights, proj, view, near,
                                    cam_pos, tri, clipped, sx, sy, sz, colorbuf;
                                    xlo=xlo, xhi=xhi, ylo=ylo, yhi=yhi,
                                    ortho_dir=ortho_dir,
                                    flat_attr_tri=flat_attr_tri,
                                    flat_attr_clipped=flat_attr_clipped,
                                    flat_iw=flat_iw)
    elseif mat isa MeshPhongMaterial
        _rasterize_geo_flat_pooled!(rt, geo, world, mat, lights, proj, view, near,
                                    cam_pos, tri, clipped, sx, sy, sz, colorbuf;
                                    xlo=xlo, xhi=xhi, ylo=ylo, yhi=yhi,
                                    ortho_dir=ortho_dir,
                                    flat_attr_tri=flat_attr_tri,
                                    flat_attr_clipped=flat_attr_clipped,
                                    flat_iw=flat_iw)
    elseif mat isa MeshStandardMaterial
        _rasterize_geo_flat_pooled!(rt, geo, world, mat, lights, proj, view, near,
                                    cam_pos, tri, clipped, sx, sy, sz, colorbuf;
                                    xlo=xlo, xhi=xhi, ylo=ylo, yhi=yhi,
                                    ortho_dir=ortho_dir,
                                    flat_attr_tri=flat_attr_tri,
                                    flat_attr_clipped=flat_attr_clipped,
                                    flat_iw=flat_iw)
    elseif mat isa MeshNormalMaterial
        _rasterize_geo_flat_pooled!(rt, geo, world, mat, lights, proj, view, near,
                                    cam_pos, tri, clipped, sx, sy, sz, colorbuf;
                                    xlo=xlo, xhi=xhi, ylo=ylo, yhi=yhi,
                                    ortho_dir=ortho_dir,
                                    flat_attr_tri=flat_attr_tri,
                                    flat_attr_clipped=flat_attr_clipped,
                                    flat_iw=flat_iw)
    elseif mat isa MeshPhysicalMaterial
        _rasterize_geo_flat_pooled!(rt, geo, world, mat, lights, proj, view, near,
                                    cam_pos, tri, clipped, sx, sy, sz, colorbuf;
                                    xlo=xlo, xhi=xhi, ylo=ylo, yhi=yhi,
                                    ortho_dir=ortho_dir,
                                    flat_attr_tri=flat_attr_tri,
                                    flat_attr_clipped=flat_attr_clipped,
                                    flat_iw=flat_iw)
    elseif mat isa MeshToonMaterial
        _rasterize_geo_flat_pooled!(rt, geo, world, mat, lights, proj, view, near,
                                    cam_pos, tri, clipped, sx, sy, sz, colorbuf;
                                    xlo=xlo, xhi=xhi, ylo=ylo, yhi=yhi,
                                    ortho_dir=ortho_dir,
                                    flat_attr_tri=flat_attr_tri,
                                    flat_attr_clipped=flat_attr_clipped,
                                    flat_iw=flat_iw)
    elseif mat isa MeshMatcapMaterial
        _rasterize_geo_flat_pooled!(rt, geo, world, mat, lights, proj, view, near,
                                    cam_pos, tri, clipped, sx, sy, sz, colorbuf;
                                    xlo=xlo, xhi=xhi, ylo=ylo, yhi=yhi,
                                    ortho_dir=ortho_dir,
                                    flat_attr_tri=flat_attr_tri,
                                    flat_attr_clipped=flat_attr_clipped,
                                    flat_iw=flat_iw)
    elseif mat isa MeshDepthMaterial
        _rasterize_geo_flat_pooled!(rt, geo, world, mat, lights, proj, view, near,
                                    cam_pos, tri, clipped, sx, sy, sz, colorbuf;
                                    xlo=xlo, xhi=xhi, ylo=ylo, yhi=yhi,
                                    ortho_dir=ortho_dir,
                                    flat_attr_tri=flat_attr_tri,
                                    flat_attr_clipped=flat_attr_clipped,
                                    flat_iw=flat_iw)
    elseif mat isa ShaderMaterial
        _rasterize_geo_flat_pooled!(rt, geo, world, mat, lights, proj, view, near,
                                    cam_pos, tri, clipped, sx, sy, sz, colorbuf;
                                    xlo=xlo, xhi=xhi, ylo=ylo, yhi=yhi,
                                    ortho_dir=ortho_dir,
                                    flat_attr_tri=flat_attr_tri,
                                    flat_attr_clipped=flat_attr_clipped,
                                    flat_iw=flat_iw)
    else
        _rasterize_geo_flat_pooled!(rt, geo, world, mat::AbstractMaterial, lights,
                                    proj, view, near, cam_pos, tri, clipped, sx, sy,
                                    sz, colorbuf; xlo=xlo, xhi=xhi, ylo=ylo, yhi=yhi,
                                    ortho_dir=ortho_dir,
                                    flat_attr_tri=flat_attr_tri,
                                    flat_attr_clipped=flat_attr_clipped,
                                    flat_iw=flat_iw)
    end
end

function _render_cache_stamp!(cache::RenderCache, H::Int, W::Int)
    if size(cache.stamp) != (H, W)
        cache.stamp = zeros(Int, H, W)
    else
        fill!(cache.stamp, 0)
    end
    return cache.stamp
end

function _render_cache_primitive_stamp!(cache::RenderCache, H::Int, W::Int)
    if size(cache.primitive_stamp) != (H, W)
        cache.primitive_stamp = zeros(Int, H, W)
    else
        fill!(cache.primitive_stamp, 0)
    end
    return cache.primitive_stamp
end

# Wireframe edge stamps take ids from a per-cache counter that only grows, so a
# wireframe never matches an id written by an earlier one and the matrix needs
# no per-draw clear. It is cleared only when resized or before the counter
# could overflow.
function _render_cache_wire_stamp!(cache::RenderCache, H::Int, W::Int, edges::Int)
    if size(cache.wire_stamp) != (H, W)
        cache.wire_stamp = zeros(Int, H, W)
        cache.wire_stamp_id = 0
    elseif cache.wire_stamp_id > typemax(Int) - edges
        fill!(cache.wire_stamp, 0)
        cache.wire_stamp_id = 0
    end
    # Reserve the whole id range up front, so a draw that throws part-way
    # cannot leave ids that a later wireframe would reuse.
    first_id = cache.wire_stamp_id
    cache.wire_stamp_id = first_id + edges
    return cache.wire_stamp, first_id
end

@inline function _render_parent_world(root::AbstractObject3D)::Mat4{Float64}
    parent = get_parent(root)
    return parent === nothing ? Mat4{Float64}() : compute_world_matrix(parent)
end

function _collect_meshes_worlds_visit!(out::Vector{Mesh},
                                       worlds::Vector{Mat4{Float64}},
                                       obj::AbstractObject3D,
                                       parent_world::Mat4{Float64})
    is_visible(obj) || return nothing
    children = get_children(obj)
    if !(obj isa Mesh) && isempty(children)
        return nothing
    end
    world = parent_world * compute_local_matrix(obj)
    if obj isa Mesh
        push!(out, obj)
        push!(worlds, world)
    end
    @inbounds for child in children
        _collect_meshes_worlds_visit!(out, worlds, child, world)
    end
    return nothing
end

# Collects the drawables and their world matrices in one traversal. Returns
# whether a Group that could be a collected drawable's nearest has a render
# order other than 0 (`group_orders` of `_render_order_buckets`), so the
# render-order keys need the walk to the nearest Group only then.
function _collect_render_drawables_worlds_into!(meshes::Vector{Mesh},
                                                mesh_worlds::Vector{Mat4{Float64}},
                                                instanced::Vector{InstancedMesh},
                                                instanced_worlds::Vector{Mat4{Float64}},
                                                root::AbstractObject3D,
                                                primitive_flags::Union{Nothing,_RenderPrimitiveFlags}=nothing,
                                                primitives::Union{Nothing,Vector{AbstractObject3D}}=nothing,
                                                primitive_worlds::Union{Nothing,Vector{Mat4{Float64}}}=nothing)
    empty!(meshes)
    empty!(mesh_worlds)
    empty!(instanced)
    empty!(instanced_worlds)
    primitive_flags === nothing || _reset_render_primitive_flags!(primitive_flags)
    primitives === nothing || empty!(primitives)
    primitive_worlds === nothing || empty!(primitive_worlds)
    group_orders = _collect_render_drawables_worlds_visit!(
        meshes, mesh_worlds, instanced, instanced_worlds, root, _render_parent_world(root),
        primitive_flags, primitives, primitive_worlds)
    return group_orders || _ancestor_group_order_nonzero(root)
end

@inline _is_render_primitive(obj::AbstractObject3D) =
    obj isa Sprite || obj isa LineObject || obj isa LineSegments ||
    obj isa LineLoop || obj isa PointsObject ||
    (obj isa InstancedMesh &&
     (_instanced_line_drawable(obj) || _instanced_point_drawable(obj)))

@inline _mark_render_primitive_flags!(::Nothing, obj::AbstractObject3D) = nothing

@inline function _mark_render_primitive_flags!(flags::_RenderPrimitiveFlags,
                                               obj::AbstractObject3D)
    if obj isa Sprite
        flags.sprites = true
    elseif obj isa PointsObject || (obj isa InstancedMesh && _instanced_point_drawable(obj))
        flags.points = true
    end
    if obj isa LineObject
        flags.lines |= _line_geometry_has_segment(_line_geometry(obj), :line_strip)
    elseif obj isa LineSegments
        flags.lines |= _line_geometry_has_segment(_line_geometry(obj), :lines)
    elseif obj isa LineLoop
        flags.lines |= _line_geometry_has_segment(_line_geometry(obj), :line_loop)
    elseif obj isa InstancedMesh && _instanced_line_drawable(obj)
        flags.lines |= _line_geometry_has_segment(_instanced_geometry(obj), obj.draw_mode)
    end
    return nothing
end

function _collect_render_drawables_worlds_visit!(meshes::Vector{Mesh},
                                                 mesh_worlds::Vector{Mat4{Float64}},
                                                 instanced::Vector{InstancedMesh},
                                                 instanced_worlds::Vector{Mat4{Float64}},
                                                 obj::AbstractObject3D,
                                                 parent_world::Mat4{Float64},
                                                 primitive_flags::Union{Nothing,_RenderPrimitiveFlags},
                                                 primitives::Union{Nothing,Vector{AbstractObject3D}},
                                                 primitive_worlds::Union{Nothing,Vector{Mat4{Float64}}})
    is_visible(obj) || return false
    children = get_children(obj)
    _mark_render_primitive_flags!(primitive_flags, obj)
    primitive = primitives !== nothing && _is_render_primitive(obj)
    if !(obj isa Mesh) && !(obj isa InstancedMesh) && !primitive && isempty(children)
        return false
    end
    group_orders = obj isa Group && !(obj.render_order == 0.0)
    world = parent_world * compute_local_matrix(obj)
    material_visible = _object_material_visible(obj)
    primitive &= material_visible
    if obj isa Mesh
        if material_visible
            push!(meshes, obj)
            push!(mesh_worlds, world)
        end
    elseif obj isa InstancedMesh
        if material_visible
            push!(instanced, obj)
            push!(instanced_worlds, world)
        end
    end
    if primitive
        push!(primitives, obj)
        push!(primitive_worlds, world)
    end
    @inbounds for child in children
        if child isa Mesh
            group_orders |= _collect_render_drawables_worlds_visit!(
                meshes, mesh_worlds, instanced, instanced_worlds, child,
                world, primitive_flags, primitives, primitive_worlds)
        elseif child isa InstancedMesh
            group_orders |= _collect_render_drawables_worlds_visit!(
                meshes, mesh_worlds, instanced, instanced_worlds, child,
                world, primitive_flags, primitives, primitive_worlds)
        elseif child isa Group
            group_orders |= _collect_render_drawables_worlds_visit!(
                meshes, mesh_worlds, instanced, instanced_worlds, child,
                world, primitive_flags, primitives, primitive_worlds)
        elseif child isa Object3D
            group_orders |= _collect_render_drawables_worlds_visit!(
                meshes, mesh_worlds, instanced, instanced_worlds, child,
                world, primitive_flags, primitives, primitive_worlds)
        elseif child isa Scene
            group_orders |= _collect_render_drawables_worlds_visit!(
                meshes, mesh_worlds, instanced, instanced_worlds, child,
                world, primitive_flags, primitives, primitive_worlds)
        elseif child isa LineObject
            group_orders |= _collect_render_drawables_worlds_visit!(
                meshes, mesh_worlds, instanced, instanced_worlds, child,
                world, primitive_flags, primitives, primitive_worlds)
        elseif child isa LineSegments
            group_orders |= _collect_render_drawables_worlds_visit!(
                meshes, mesh_worlds, instanced, instanced_worlds, child,
                world, primitive_flags, primitives, primitive_worlds)
        elseif child isa LineLoop
            group_orders |= _collect_render_drawables_worlds_visit!(
                meshes, mesh_worlds, instanced, instanced_worlds, child,
                world, primitive_flags, primitives, primitive_worlds)
        elseif child isa PointsObject
            group_orders |= _collect_render_drawables_worlds_visit!(
                meshes, mesh_worlds, instanced, instanced_worlds, child,
                world, primitive_flags, primitives, primitive_worlds)
        elseif child isa Sprite
            group_orders |= _collect_render_drawables_worlds_visit!(
                meshes, mesh_worlds, instanced, instanced_worlds, child,
                world, primitive_flags, primitives, primitive_worlds)
        elseif child isa SkinnedMesh
            group_orders |= _collect_render_drawables_worlds_visit!(
                meshes, mesh_worlds, instanced, instanced_worlds, child,
                world, primitive_flags, primitives, primitive_worlds)
        elseif isempty(get_children(child))
            continue
        else
            group_orders |= _collect_render_drawables_worlds_visit!(
                meshes, mesh_worlds, instanced, instanced_worlds, child,
                world, primitive_flags, primitives, primitive_worlds)
        end
    end
    return group_orders
end

function _append_skinned_render_meshes_worlds!(meshes::Vector{Mesh},
                                               worlds::Vector{Mat4{Float64}},
                                               scene::AbstractObject3D; layer_mask=nothing)
    skinned = SkinnedMesh[]
    start = length(meshes)
    _append_skinned_render_meshes!(meshes, scene, skinned; layer_mask=layer_mask)
    @inbounds for i in (start + 1):length(meshes)
        push!(worlds, compute_world_matrix(meshes[i]))
    end
    return meshes
end

function _append_skinned_render_meshes_worlds!(meshes::Vector{Mesh},
                                               worlds::Vector{Mat4{Float64}},
                                               scene::AbstractObject3D,
                                               skinned::Vector{SkinnedMesh},
                                               proxies::Vector{Mesh},
                                               mats_scratch::Union{Nothing,Vector{Mat4{Float64}}}=nothing,
                                               morph_scratch::Union{Nothing,Vector{Vec3{Float64}}}=nothing;
                                               layer_mask=nothing)
    start = length(meshes)
    _append_skinned_render_meshes!(meshes, scene, skinned, proxies,
                                   mats_scratch, morph_scratch; layer_mask=layer_mask)
    @inbounds for i in (start + 1):length(meshes)
        push!(worlds, compute_world_matrix(meshes[i]))
    end
    return meshes
end

function _collect_lights_into!(out::Vector{SceneLight}, root::AbstractObject3D,
                               layer_mask::Union{Nothing,UInt32}=nothing)
    empty!(out)
    _collect_lights!(out, root, layer_mask)
    return out
end

function _collect_instanced_into_visit!(out::Vector{InstancedMesh}, obj::AbstractObject3D)
    is_visible(obj) || return nothing
    obj isa InstancedMesh && push!(out, obj)
    @inbounds for child in get_children(obj)
        _collect_instanced_into_visit!(out, child)
    end
    return nothing
end

function _render_pooled_uses_fragment_alpha(geo::BufferGeometry, mat)
    has_uvs = length(geo.uvs) >= geo.n_vertices * 2
    has_uvs || return false
    material_alpha_test(mat) > 0.0 || return false
    return _has_texture_alpha(_material_field(mat, :map)) ||
           _has_alpha_map(_material_field(mat, :alpha_map))
end

function _rasterize_geo_flat_pooled!(rt::RenderTarget, geo::BufferGeometry, world_mat::Mat4, mat,
                                     lights, proj::Mat4, view::Mat4, near, cam_pos::Vec3,
                                     tri, clipped, sx, sy, sz, colorbuf::Vector{Color3{Float64}};
                                     xlo::Int=1, xhi::Int=rt.width,
                                     ylo::Int=1, yhi::Int=rt.height,
                                     ortho_dir=nothing,
                                     flat_attr_tri=nothing,
                                     flat_attr_clipped=nothing,
                                     flat_iw=nothing,
                                     mirrored::Union{Nothing,Bool}=nothing)
    rt = _material_fog_target(rt, mat)
    face_flip = mirrored === nothing ? _world_mirrors_faces(world_mat) : mirrored::Bool
    # Material clipping planes discard fragments per pixel, as `render!` does
    # (three.js material.clippingPlanes); the plain loop below has no plane test.
    planes = material_clipping_planes(mat)
    if _has_render_fog(rt.view_state) || !isempty(planes) ||
       _render_pooled_uses_fragment_alpha(geo, mat)
        inv_log_far = rt.view_state === nothing ? 0.0 : rt.view_state.inv_log_far
        # MaterialState.clip_intersection: several material planes clip only
        # where a fragment is outside all of them.
        if _material_clip_intersection(mat) && length(planes) > 1
            return _rasterize_geo_flat!(rt, geo, world_mat, face_flip, mat, lights, proj,
                                        view, near, cam_pos,
                                        tri, clipped, sx, sy, sz; colorbuf=colorbuf,
                                        clipping_planes=_CombinedClippingPlanes(
                                            _NO_PLANES, planes, true),
                                        log_depth=!iszero(inv_log_far),
                                        inv_log_far=inv_log_far,
                                        xlo=xlo, xhi=xhi, ylo=ylo, yhi=yhi,
                                        ortho_dir=ortho_dir,
                                        flat_attr_tri=flat_attr_tri,
                                        flat_attr_clipped=flat_attr_clipped,
                                        flat_iw=flat_iw)
        end
        return _rasterize_geo_flat!(rt, geo, world_mat, face_flip, mat, lights, proj, view,
                                    near, cam_pos,
                                    tri, clipped, sx, sy, sz; colorbuf=colorbuf,
                                    clipping_planes=planes,
                                    log_depth=!iszero(inv_log_far), inv_log_far=inv_log_far,
                                    xlo=xlo, xhi=xhi, ylo=ylo, yhi=yhi,
                                    ortho_dir=ortho_dir,
                                    flat_attr_tri=flat_attr_tri,
                                    flat_attr_clipped=flat_attr_clipped,
                                    flat_iw=flat_iw)
    end

    side = material_side(mat)
    depth_test = material_depth_test(mat)
    depth_write = material_depth_write(mat)
    has_normals = length(geo.normals) >= geo.n_vertices * 3
    normal_mat = mat4_transpose(mat4_inverse(world_mat))
    modelview = view * world_mat
    lazy_shader_faces = mat isa ShaderMaterial
    face_colors = lazy_shader_faces ? nothing :
                  _shade_mesh_faces_flip!(
                      colorbuf, geo, world_mat, mat, lights, cam_pos, face_flip;
                      camera_view=view,
                      ortho_dir=ortho_dir)
    Float64(material_opacity(mat)) >= material_alpha_test(mat) || return nothing

    @inbounds for fi in _draw_face_range(geo)
        i1, i2, i3 = get_face(geo, fi)
        v1 = get_vertex(geo, i1); v2 = get_vertex(geo, i2); v3 = get_vertex(geo, i3)
        if side !== :double
            w1 = mat4_transform_point(world_mat, v1)
            w2 = mat4_transform_point(world_mat, v2)
            w3 = mat4_transform_point(world_mat, v3)
            wc = _mean3_vec3(w1, w2, w3)
            front_facing = _face_front_facing(
                w1, w2, w3, wc, cam_pos, ortho_dir) != face_flip
            (side === :front ? !front_facing : front_facing) && continue
        end
        tri[1] = mat4_transform_vec4(modelview, Vec4(v1.x, v1.y, v1.z, 1.0))
        tri[2] = mat4_transform_vec4(modelview, Vec4(v2.x, v2.y, v2.z, 1.0))
        tri[3] = mat4_transform_vec4(modelview, Vec4(v3.x, v3.y, v3.z, 1.0))
        m = _clip_near!(clipped, tri, 3, near)
        m < 3 && continue
        for k in 1:m
            cv = mat4_transform_vec4(proj, clipped[k])
            invw = 1.0 / cv.w
            ndcx = cv.x * invw; ndcy = cv.y * invw; ndcz = cv.z * invw
            sx[k] = (ndcx + 1) * 0.5 * rt.width
            sy[k] = (1 - ndcy) * 0.5 * rt.height
            sz[k] = _render_encoded_depth(rt.view_state, ndcz, cv.w)
        end
        fc = lazy_shader_faces ?
             _shade_flat_shader_face(geo, fi, world_mat, mat, lights, cam_pos,
                                     normal_mat, has_normals;
                                     ortho_dir=ortho_dir, mirrored=face_flip) :
             face_colors[fi]
        for k in 2:(m - 1)
            if depth_test && depth_write
                _rasterize_tri!(rt, sx[1], sy[1], sz[1],
                                sx[k], sy[k], sz[k],
                                sx[k+1], sy[k+1], sz[k+1], fc, ylo, yhi;
                                xlo=xlo, xhi=xhi)
            else
                _rasterize_tri!(rt, sx[1], sy[1], sz[1],
                                sx[k], sy[k], sz[k],
                                sx[k+1], sy[k+1], sz[k+1], fc, ylo, yhi;
                                xlo=xlo, xhi=xhi,
                                depth_test=depth_test, depth_write=depth_write)
            end
        end
    end
    return nothing
end

function _rasterize_instanced_geo_flat_pooled_materials!(rt::RenderTarget, geo,
                                                         instance_materials::AbstractVector,
                                                         instance_matrices::Vector{Mat4{Float64}},
                                                         base::Mat4, lights, proj::Mat4,
                                                         view::Mat4, near, cam_pos::Vec3,
                                                         tri, clipped, sx, sy, sz,
                                                         colorbuf::Vector{Color3{Float64}},
                                                         ortho_dir;
                                                         xlo::Int=1, xhi::Int=rt.width,
                                                         ylo::Int=1, yhi::Int=rt.height,
                                                         flat_attr_tri=nothing,
                                                         flat_attr_clipped=nothing,
                                                         flat_iw=nothing)
    @boundscheck length(instance_materials) == length(instance_matrices) ||
        throw(ArgumentError("instance material count must match instance matrix count"))
    @inbounds for instance_index in eachindex(instance_matrices)
        _rasterize_geo_flat_pooled!(rt, geo, base * instance_matrices[instance_index],
                                    instance_materials[instance_index], lights, proj, view,
                                    near, cam_pos, tri, clipped, sx, sy, sz, colorbuf;
                                    xlo=xlo, xhi=xhi, ylo=ylo, yhi=yhi,
                                    ortho_dir=ortho_dir,
                                    flat_attr_tri=flat_attr_tri,
                                    flat_attr_clipped=flat_attr_clipped,
                                    flat_iw=flat_iw,
                                    mirrored=_world_mirrors_faces(base))
    end
    return nothing
end

function _rasterize_instanced_geo_flat_pooled_from_instanced_material!(
    rt::RenderTarget, im::InstancedMesh, mat::AbstractMaterial,
    instanced_slot::Int, base::Mat4, cache::RenderCache, proj::Mat4, view::Mat4,
    near, cam_pos::Vec3, ortho_dir;
    xlo::Int=1, xhi::Int=rt.width, ylo::Int=1, yhi::Int=rt.height)
    (_instanced_triangle_drawable(im) && !material_wireframe(mat)) || return nothing
    instance_materials = _instanced_materials!(cache.instanced_materials,
                                               instanced_slot, im, mat,
                                               im.instance_colors)
    _rasterize_instanced_geo_flat_pooled_materials!(
        rt, _instanced_geometry(im), instance_materials, im.instance_matrices,
        base, cache.lights, proj, view, near, cam_pos, cache.tri,
        cache.clipped, cache.sx, cache.sy, cache.sz, cache.colors, ortho_dir;
        xlo=xlo, xhi=xhi, ylo=ylo, yhi=yhi,
        flat_attr_tri=cache.smooth_tri,
        flat_attr_clipped=cache.smooth_clipped,
        flat_iw=cache.smooth_iw)
    return nothing
end

function _rasterize_instanced_geo_flat_pooled_from_instanced!(
    rt::RenderTarget, im::InstancedMesh, instanced_slot::Int, base::Mat4,
    cache::RenderCache, proj::Mat4, view::Mat4, near, cam_pos::Vec3, ortho_dir;
    xlo::Int=1, xhi::Int=rt.width, ylo::Int=1, yhi::Int=rt.height)
    mat = im.material
    if mat isa MeshBasicMaterial
        _rasterize_instanced_geo_flat_pooled_from_instanced_material!(
            rt, im, mat, instanced_slot, base, cache, proj, view, near, cam_pos,
            ortho_dir; xlo=xlo, xhi=xhi, ylo=ylo, yhi=yhi)
    elseif mat isa MeshLambertMaterial
        _rasterize_instanced_geo_flat_pooled_from_instanced_material!(
            rt, im, mat, instanced_slot, base, cache, proj, view, near, cam_pos,
            ortho_dir; xlo=xlo, xhi=xhi, ylo=ylo, yhi=yhi)
    elseif mat isa MeshPhongMaterial
        _rasterize_instanced_geo_flat_pooled_from_instanced_material!(
            rt, im, mat, instanced_slot, base, cache, proj, view, near, cam_pos,
            ortho_dir; xlo=xlo, xhi=xhi, ylo=ylo, yhi=yhi)
    elseif mat isa MeshStandardMaterial
        _rasterize_instanced_geo_flat_pooled_from_instanced_material!(
            rt, im, mat, instanced_slot, base, cache, proj, view, near, cam_pos,
            ortho_dir; xlo=xlo, xhi=xhi, ylo=ylo, yhi=yhi)
    elseif mat isa MeshNormalMaterial
        _rasterize_instanced_geo_flat_pooled_from_instanced_material!(
            rt, im, mat, instanced_slot, base, cache, proj, view, near, cam_pos,
            ortho_dir; xlo=xlo, xhi=xhi, ylo=ylo, yhi=yhi)
    elseif mat isa MeshPhysicalMaterial
        _rasterize_instanced_geo_flat_pooled_from_instanced_material!(
            rt, im, mat, instanced_slot, base, cache, proj, view, near, cam_pos,
            ortho_dir; xlo=xlo, xhi=xhi, ylo=ylo, yhi=yhi)
    elseif mat isa MeshToonMaterial
        _rasterize_instanced_geo_flat_pooled_from_instanced_material!(
            rt, im, mat, instanced_slot, base, cache, proj, view, near, cam_pos,
            ortho_dir; xlo=xlo, xhi=xhi, ylo=ylo, yhi=yhi)
    elseif mat isa MeshMatcapMaterial
        _rasterize_instanced_geo_flat_pooled_from_instanced_material!(
            rt, im, mat, instanced_slot, base, cache, proj, view, near, cam_pos,
            ortho_dir; xlo=xlo, xhi=xhi, ylo=ylo, yhi=yhi)
    elseif mat isa MeshDepthMaterial
        _rasterize_instanced_geo_flat_pooled_from_instanced_material!(
            rt, im, mat, instanced_slot, base, cache, proj, view, near, cam_pos,
            ortho_dir; xlo=xlo, xhi=xhi, ylo=ylo, yhi=yhi)
    elseif mat isa ShaderMaterial
        _rasterize_instanced_geo_flat_pooled_from_instanced_material!(
            rt, im, mat, instanced_slot, base, cache, proj, view, near, cam_pos,
            ortho_dir; xlo=xlo, xhi=xhi, ylo=ylo, yhi=yhi)
    else
        _rasterize_instanced_geo_flat_pooled_from_instanced_material!(
            rt, im, _instanced_material(im), instanced_slot, base, cache, proj,
            view, near, cam_pos, ortho_dir; xlo=xlo, xhi=xhi, ylo=ylo, yhi=yhi)
    end
    return nothing
end

function _rasterize_tiled_instanced_geo_flat_pooled_from_instanced_material!(
    rt::RenderTarget, im::InstancedMesh, mat::M, instanced_slot::Int,
    base::Mat4, instanced_material_states, lights, proj::Mat4, view::Mat4,
    near, cam_pos::Vec3, tri, clipped, sx, sy, sz,
    colorbuf::Vector{Color3{Float64}}, ortho_dir, ylo::Int, yhi::Int,
    flat_attr_tri, flat_attr_clipped, flat_iw) where {M<:AbstractMaterial}
    instance_materials = instanced_material_states[instanced_slot].materials::Vector{M}
    _rasterize_instanced_geo_flat_pooled_materials!(
        rt, _instanced_geometry(im), instance_materials, im.instance_matrices,
        base, lights, proj, view, near, cam_pos, tri, clipped, sx, sy, sz,
        colorbuf, ortho_dir; ylo=ylo, yhi=yhi,
        flat_attr_tri=flat_attr_tri,
        flat_attr_clipped=flat_attr_clipped,
        flat_iw=flat_iw)
    return nothing
end

function _rasterize_tiled_instanced_geo_flat_pooled_from_instanced!(
    rt::RenderTarget, im::InstancedMesh, instanced_slot::Int, base::Mat4,
    instanced_material_states, lights, proj::Mat4, view::Mat4, near,
    cam_pos::Vec3, tri, clipped, sx, sy, sz, colorbuf::Vector{Color3{Float64}},
    ortho_dir, ylo::Int, yhi::Int, flat_attr_tri, flat_attr_clipped, flat_iw)
    mat = im.material
    if mat isa MeshBasicMaterial
        _rasterize_tiled_instanced_geo_flat_pooled_from_instanced_material!(
            rt, im, mat, instanced_slot, base, instanced_material_states, lights,
            proj, view, near, cam_pos, tri, clipped, sx, sy, sz, colorbuf,
            ortho_dir, ylo, yhi, flat_attr_tri, flat_attr_clipped, flat_iw)
    elseif mat isa MeshLambertMaterial
        _rasterize_tiled_instanced_geo_flat_pooled_from_instanced_material!(
            rt, im, mat, instanced_slot, base, instanced_material_states, lights,
            proj, view, near, cam_pos, tri, clipped, sx, sy, sz, colorbuf,
            ortho_dir, ylo, yhi, flat_attr_tri, flat_attr_clipped, flat_iw)
    elseif mat isa MeshPhongMaterial
        _rasterize_tiled_instanced_geo_flat_pooled_from_instanced_material!(
            rt, im, mat, instanced_slot, base, instanced_material_states, lights,
            proj, view, near, cam_pos, tri, clipped, sx, sy, sz, colorbuf,
            ortho_dir, ylo, yhi, flat_attr_tri, flat_attr_clipped, flat_iw)
    elseif mat isa MeshStandardMaterial
        _rasterize_tiled_instanced_geo_flat_pooled_from_instanced_material!(
            rt, im, mat, instanced_slot, base, instanced_material_states, lights,
            proj, view, near, cam_pos, tri, clipped, sx, sy, sz, colorbuf,
            ortho_dir, ylo, yhi, flat_attr_tri, flat_attr_clipped, flat_iw)
    elseif mat isa MeshNormalMaterial
        _rasterize_tiled_instanced_geo_flat_pooled_from_instanced_material!(
            rt, im, mat, instanced_slot, base, instanced_material_states, lights,
            proj, view, near, cam_pos, tri, clipped, sx, sy, sz, colorbuf,
            ortho_dir, ylo, yhi, flat_attr_tri, flat_attr_clipped, flat_iw)
    elseif mat isa MeshPhysicalMaterial
        _rasterize_tiled_instanced_geo_flat_pooled_from_instanced_material!(
            rt, im, mat, instanced_slot, base, instanced_material_states, lights,
            proj, view, near, cam_pos, tri, clipped, sx, sy, sz, colorbuf,
            ortho_dir, ylo, yhi, flat_attr_tri, flat_attr_clipped, flat_iw)
    elseif mat isa MeshToonMaterial
        _rasterize_tiled_instanced_geo_flat_pooled_from_instanced_material!(
            rt, im, mat, instanced_slot, base, instanced_material_states, lights,
            proj, view, near, cam_pos, tri, clipped, sx, sy, sz, colorbuf,
            ortho_dir, ylo, yhi, flat_attr_tri, flat_attr_clipped, flat_iw)
    elseif mat isa MeshMatcapMaterial
        _rasterize_tiled_instanced_geo_flat_pooled_from_instanced_material!(
            rt, im, mat, instanced_slot, base, instanced_material_states, lights,
            proj, view, near, cam_pos, tri, clipped, sx, sy, sz, colorbuf,
            ortho_dir, ylo, yhi, flat_attr_tri, flat_attr_clipped, flat_iw)
    elseif mat isa MeshDepthMaterial
        _rasterize_tiled_instanced_geo_flat_pooled_from_instanced_material!(
            rt, im, mat, instanced_slot, base, instanced_material_states, lights,
            proj, view, near, cam_pos, tri, clipped, sx, sy, sz, colorbuf,
            ortho_dir, ylo, yhi, flat_attr_tri, flat_attr_clipped, flat_iw)
    elseif mat isa ShaderMaterial
        _rasterize_tiled_instanced_geo_flat_pooled_from_instanced_material!(
            rt, im, mat, instanced_slot, base, instanced_material_states, lights,
            proj, view, near, cam_pos, tri, clipped, sx, sy, sz, colorbuf,
            ortho_dir, ylo, yhi, flat_attr_tri, flat_attr_clipped, flat_iw)
    else
        _rasterize_tiled_instanced_geo_flat_pooled_from_instanced_material!(
            rt, im, _instanced_material(im), instanced_slot, base,
            instanced_material_states, lights, proj, view, near, cam_pos, tri,
            clipped, sx, sy, sz, colorbuf, ortho_dir, ylo, yhi, flat_attr_tri,
            flat_attr_clipped, flat_iw)
    end
    return nothing
end

# Opaque meshes whose `flat_shading = false` override selects per-pixel shading,
# drawn after the flat pass as `render!` does.
function _render_pooled_smooth_meshes!(rt::RenderTarget, meshes::Vector{Mesh},
                                       worlds::Vector{Mat4{Float64}}, lights,
                                       proj::Mat4, view::Mat4, near, cam_pos::Vec3,
                                       ortho_dir, scratch::RenderCache,
                                       ylo::Int, yhi::Int,
                                       order_keys::Vector{Float64}=_DEFAULT_RENDER_ORDER_KEYS,
                                       order_bucket::Int=1, order_count::Int=1)
    inv_log_far = rt.view_state === nothing ? 0.0 : rt.view_state.inv_log_far
    for i in eachindex(meshes)
        mesh = meshes[i]
        _in_render_order_bucket(mesh, order_keys, order_bucket, order_count) || continue
        mat = _mesh_material(mesh)
        (_mesh_is_flat(mesh, :flat) || is_transparent_material(mat) ||
         material_wireframe(mat)) && continue
        _render_smooth_mesh_from_mesh!(rt, mesh, worlds[i], lights, proj, view, near,
                                       cam_pos, nothing, scratch.smooth_tri,
                                       scratch.smooth_clipped, scratch.sx, scratch.sy,
                                       scratch.sz, scratch.smooth_iw, _NO_PLANES,
                                       1, rt.width, ylo, yhi, !iszero(inv_log_far),
                                       inv_log_far, ortho_dir, nothing, 0)
    end
    return nothing
end

# The opaque meshes `render_pooled!` and `render_tiled!` draw, split into the
# flat and per-pixel lists and sorted nearest first by bounding-sphere centre
# depth, then object id, exactly as `render!` sorts its opaque lists
# (three.js painterSortStable, WebGLRenderLists.js:1-29). With depth testing
# or writing disabled, or at equal depths, the draw order decides a pixel.
function _sorted_opaque_meshes!(cache::RenderCache, meshes::Vector{Mesh},
                                worlds::Vector{Mat4{Float64}}, view::Mat4)
    flat = cache.opaque_flat
    flat_worlds = cache.opaque_flat_worlds
    smooth = cache.smooth_meshes
    smooth_worlds = cache.smooth_worlds
    empty!(flat); empty!(flat_worlds); empty!(smooth); empty!(smooth_worlds)
    @inbounds for i in eachindex(meshes)
        mesh = meshes[i]
        mat = _mesh_material(mesh)
        (is_transparent_material(mat) || material_wireframe(mat)) && continue
        if _mesh_is_flat(mesh, :flat)
            push!(flat, mesh); push!(flat_worlds, worlds[i])
        else
            push!(smooth, mesh); push!(smooth_worlds, worlds[i])
        end
    end
    # Rebuilt each frame as in `render!`: geometry may change between frames.
    empty!(cache.bound_geometries)
    empty!(cache.bounds)
    bounds_cache = (cache.bound_geometries, cache.bounds)
    _sort_meshes_by_depth!(flat, flat_worlds, view, true, cache.mesh_depths, bounds_cache)
    _sort_meshes_by_depth!(smooth, smooth_worlds, view, true, cache.mesh_depths,
                           bounds_cache)
    return flat, flat_worlds, smooth, smooth_worlds
end

"""
    render_pooled!(rt, scene, camera, cache; shading=:flat)

Flat opaque meshes/instances are rasterized reusing `cache`'s buffers — the same
image as `render!` for opaque scenes, but with bounded per-frame allocation
across repeated calls. A mesh whose `flat_shading` is `false` is shaded per
pixel, as in `render!`. Blended meshes (`transparent`, or a `blending` other
than `:normal`; see [`MaterialBlending`](@ref)), wireframe meshes, lines,
points and sprites are skipped here.
"""
function render_pooled!(rt::RenderTarget, scene::Scene, camera::AbstractCamera,
                        cache::RenderCache; shading::Symbol=:flat,
                        logarithmic_depth::Bool=false)
    shading === :flat || throw(ArgumentError("render_pooled! supports only :flat shading"))
    clear!(rt, _scene_clear_color(scene))
    proj = projection_matrix(camera)
    camera_position, camera_target, camera_up = _camera_world_pose(camera)
    view = view_matrix(camera)
    _fill_scene_background!(rt, scene, proj, view, camera_position,
                            camera isa OrthographicCamera, nothing, 1, rt.width, 1, rt.height)
    original_target = rt
    rt = _with_render_state(rt, _scene_render_fog(scene), view,
                            _camera_log_depth_factor(camera, logarithmic_depth))
    near = _camera_near(camera)
    # Same orthographic back-face-culling direction as `render!`.
    ortho_dir = camera isa OrthographicCamera ?
        _camera_backward_from_view(view) : nothing
    _reset_render_cache_scene_refs!(cache)
    _update_scene_lods!(scene, camera)
    group_orders = _collect_render_drawables_worlds_into!(cache.meshes, cache.mesh_worlds,
                                                          cache.instanced,
                                                          cache.instanced_worlds, scene)
    layer_mask = _object_layer_mask(camera)
    _filter_object_layers!(cache.meshes, cache.mesh_worlds, layer_mask)
    _filter_object_layers!(cache.instanced, cache.instanced_worlds, layer_mask)
    _prepare_scene_environment!(cache.instanced, scene)
    _prepare_instanced_material_states!(cache.instanced_materials, cache.instanced)
    _prepare_morph_render_meshes!(cache.meshes, cache.morph_meshes, cache.morph_positions)
    _append_skinned_render_meshes_worlds!(cache.meshes, cache.mesh_worlds, scene,
                                          cache.skinned, cache.skinned_meshes,
                                          cache.skinned_matrices, cache.morph_positions; layer_mask=layer_mask)
    _prepare_displaced_render_meshes!(cache.meshes, scene)
    _prepare_scene_environment!(cache.meshes, scene)
    _collect_lights_into!(cache.lights, scene, layer_mask)
    try
        _arm_light_world_cache!(cache.lights)
        opaque_flat, opaque_flat_worlds, smooth_meshes, smooth_worlds =
            _sorted_opaque_meshes!(cache, cache.meshes, cache.mesh_worlds, view)
        # Ascending (group order, render order) as `render!` draws them, each
        # bucket front to back.
        order_count, order_keys = _render_order_buckets(cache.mesh_depths, cache.meshes,
                                                        cache.instanced, (), group_orders)
        for order_bucket in 1:order_count
            for i in eachindex(opaque_flat)
                mesh = opaque_flat[i]
                _in_render_order_bucket(mesh, order_keys, order_bucket, order_count) ||
                    continue
                _rasterize_flat_mesh_pooled_from_mesh!(rt, mesh, opaque_flat_worlds[i],
                                                       cache.lights, proj, view, near,
                                                       camera_position, cache.tri, cache.clipped,
                                                       cache.sx, cache.sy, cache.sz, cache.colors,
                                                       1, rt.width, 1, rt.height, ortho_dir,
                                                       cache.smooth_tri, cache.smooth_clipped,
                                                       cache.smooth_iw)
            end
            for (instanced_slot, im) in pairs(cache.instanced)
                _validate_instanced_mesh(im, "render_pooled!")
                _check_instanced_bump(_instanced_material(im), "render_pooled!")
                _check_instanced_per_face(_instanced_material(im), "render_pooled!")
                _in_render_order_bucket(im, order_keys, order_bucket, order_count) ||
                    continue
                mat = _instanced_material(im)
                (!is_transparent_material(mat) && !material_wireframe(mat)) ||
                    continue
                base = cache.instanced_worlds[instanced_slot]
                _rasterize_instanced_geo_flat_pooled_from_instanced!(
                    rt, im, instanced_slot, base, cache, proj, view, near, camera_position,
                    ortho_dir)
            end
            _render_pooled_smooth_meshes!(rt, smooth_meshes, smooth_worlds, cache.lights,
                                          proj, view, near, camera_position, ortho_dir, cache,
                                          1, rt.height, order_keys, order_bucket, order_count)
        end
    finally
        _disarm_light_world_cache!(cache.lights)
    end
    return original_target
end

# ========================== Line / point rasterization ==========================

@inline function _put_pixel!(rt::RenderTarget, x::Int, y::Int, z, col::Color3,
                             xlo::Int=1, xhi::Int=rt.width,
                             ylo::Int=1, yhi::Int=rt.height,
                             depth_test::Bool=true, depth_write::Bool=true,
                             alpha::Float64=1.0,
                             blending::_BlendState=_DEFAULT_BLEND_STATE)
    (1 <= x <= rt.width && 1 <= y <= rt.height && xlo <= x <= xhi && ylo <= y <= yhi) || return false
    (_inside_near_clip(z) && _inside_far_clip(z)) || return false
    ops = _fragment_ops(rt.view_state)
    @inbounds if !depth_test || _depth_passes(rt.depth, z, y, x, ops.depth_func)
        depth_write && (rt.depth[y, x] = z)
        col = _fragment_color(ops, col, x, y, rt.height)
        if !ops.color_write
        elseif !_default_blending(blending)
            # A non-default blend always runs its equation: unlike source-over,
            # it can change the pixel at alpha 0 or 1.
            _blend_pixel_general!(rt, y, x, col.r, col.g, col.b, alpha, blending)
        elseif alpha >= 1.0
            rt.color[y, x, 1] = col.r; rt.color[y, x, 2] = col.g; rt.color[y, x, 3] = col.b
        elseif alpha > 0.0
            ia = 1.0 - alpha
            rt.color[y, x, 1] = col.r * alpha + rt.color[y, x, 1] * ia
            rt.color[y, x, 2] = col.g * alpha + rt.color[y, x, 2] * ia
            rt.color[y, x, 3] = col.b * alpha + rt.color[y, x, 3] * ia
        end
        return true
    end
    return false
end

@inline function _put_stamped_pixel!(rt::RenderTarget, x::Int, y::Int, z, col::Color3,
                                     xlo::Int, xhi::Int, ylo::Int, yhi::Int,
                                     depth_test::Bool, depth_write::Bool,
                                     alpha::Float64, stamp, stamp_id::Int,
                                     blending::_BlendState=_DEFAULT_BLEND_STATE)
    if stamp !== nothing &&
       1 <= x <= rt.width && 1 <= y <= rt.height && xlo <= x <= xhi && ylo <= y <= yhi &&
       stamp[y, x] == stamp_id
        return false
    end
    wrote = _put_pixel!(rt, x, y, z, col, xlo, xhi, ylo, yhi, depth_test, depth_write, alpha,
                        blending)
    wrote && stamp !== nothing && (stamp[y, x] = stamp_id)
    return wrote
end

# The shadow pass draws casting lines through `_draw_line!` into a depth-only
# target: keep the nearest in-range NDC depth, as the triangle shadow raster
# does (`_raster_depth!`).
@inline function _put_stamped_pixel!(target::_ShadowDepthTarget, x::Int, y::Int, z,
                                     ::Color3, xlo::Int, xhi::Int, ylo::Int, yhi::Int,
                                     ::Bool, ::Bool, ::Float64, ::Nothing, ::Int,
                                     ::_BlendState=_DEFAULT_BLEND_STATE)
    (xlo <= x <= xhi && ylo <= y <= yhi) || return false
    _shadow_depth_in_range(z) || return false
    depth = target.depth
    @inbounds if z < depth[y, x]
        depth[y, x] = z
        return true
    end
    return false
end

# The major-axis line equation is used only to bound candidate pixels. Keeping
# its setup independent of the scissor makes coverage and depth crop invariant.
function _line_raster_equation(a0::Float64, b0::Float64, a1::Float64, b1::Float64)
    da, db = a1 - a0, b1 - b0
    if isfinite(da) && isfinite(db) &&
       isfinite(b0 * a1) && isfinite(b1 * a0)
        return db / da, _float_product_difference(b0, a1, b1, a0) / da
    end
    return setprecision(BigFloat, 256) do
        aa0, bb0, aa1, bb1 = BigFloat(a0), BigFloat(b0), BigFloat(a1), BigFloat(b1)
        delta = aa1 - aa0
        Float64((bb1 - bb0) / delta), Float64((bb0 * aa1 - bb1 * aa0) / delta)
    end
end

@noinline function _line_raster_fraction_scaled(a, b, a0, b0, a1, b1)
    return setprecision(BigFloat, 256) do
        aa0, bb0, aa1, bb1 = BigFloat(a0), BigFloat(b0), BigFloat(a1), BigFloat(b1)
        dx, dy = aa1 - aa0, bb1 - bb0
        fraction = ((BigFloat(a) - aa0) * dx + (BigFloat(b) - bb0) * dy) / (dx * dx + dy * dy)
        Float64(clamp(fraction, 0, 1))
    end
end

# Rasterize the circular stroke footprint once per pixel. Scissoring only bounds
# the scan; it does not resample the segment or change its interpolation.
function _draw_line!(rt::Union{RenderTarget,_ShadowDepthTarget},
                     x0, y0, z0, x1, y1, z1, col::Color3,
                     linewidth::Real=1.0,
                     xlo::Int=1, xhi::Int=rt.width,
                     ylo::Int=1, yhi::Int=rt.height,
                     depth_test::Bool=true, depth_write::Bool=true,
                     alpha::Float64=1.0,
                     stamp=nothing, stamp_id::Int=0, varyings=nothing,
                     blending::_BlendState=_DEFAULT_BLEND_STATE)
    width = _line_material_width(linewidth)
    (isfinite(x0) && isfinite(y0) && isfinite(x1) && isfinite(y1)) || return nothing
    x0, y0, x1, y1 = Float64(x0), Float64(y0), Float64(x1), Float64(y1)
    xlo, xhi = max(1, xlo), min(rt.width, xhi)
    ylo, yhi = max(1, ylo), min(rt.height, yhi)
    (xlo <= xhi && ylo <= yhi) || return nothing
    radius = max(0.5, width / 2)
    point_segment = x0 == x1 && y0 == y1
    scale = max(abs(x0), abs(y0), abs(x1), abs(y1))
    horizontal = point_segment ||
        abs(x1 / scale - x0 / scale) >= abs(y1 / scale - y0 / scale)
    a0, b0, a1, b1 = horizontal ? (x0, y0, x1, y1) : (y0, x0, y1, x1)
    alo, ahi, blo, bhi = horizontal ? (xlo, xhi, ylo, yhi) : (ylo, yhi, xlo, xhi)
    first_major = max(Float64(alo), min(a0, a1) - radius)
    last_major = min(Float64(ahi), max(a0, a1) + radius)
    first_major <= last_major || return nothing
    slope, intercept = point_segment ? (0.0, b0) : _line_raster_equation(a0, b0, a1, b1)
    normal_length = hypot(1.0, slope)
    extent = radius * normal_length
    major_delta = a1 - a0
    fraction_step = point_segment ? 0.0 : slope / major_delta / (1.0 + slope * slope)
    finite_delta = isfinite(major_delta)
    for a in ceil(Int, first_major):floor(Int, last_major)
        center = fma(slope, Float64(a), intercept)
        center_fraction = point_segment ? 0.0 : (a - a0) / major_delta
        first_minor = max(Float64(blo), center - extent)
        last_minor = min(Float64(bhi), center + extent)
        first_minor <= last_minor || continue
        for b in ceil(Int, first_minor):floor(Int, last_minor)
            fraction = fma(fraction_step, b - center, center_fraction)
            t = finite_delta && !isnan(fraction) ? clamp(fraction, 0.0, 1.0) :
                _line_raster_fraction_scaled(a, b, a0, b0, a1, b1)
            distance = if t == 0.0
                hypot(a - a0, b - b0)
            elseif t == 1.0
                hypot(a - a1, b - b1)
            else
                abs(b - center) / normal_length
            end
            distance <= radius || continue
            z = point_segment ? min(z0, z1) : _stable_lerp(z0, z1, t)
            color_parameter = point_segment && z1 < z0 ? 1.0 : t
            fragment_color = _line_fragment_color(col, varyings, color_parameter, rt.view_state)
            fragment_color === nothing && continue
            x, y = horizontal ? (a, b) : (b, a)
            _put_stamped_pixel!(rt, x, y, z, fragment_color, xlo, xhi, ylo, yhi,
                                depth_test, depth_write, alpha, stamp, stamp_id,
                                blending)
        end
    end
    return nothing
end

# Project a point; retain homogeneous w for perspective-correct line attributes.
@inline function _project(vp::Mat4, p::Vec3, W, H, state=nothing)
    c = mat4_transform_vec4(vp, Vec4(p.x, p.y, p.z, 1.0))
    c.w <= 1e-6 && return (0.0, 0.0, 0.0, c.w, false)
    iw = 1.0 / c.w
    ((c.x*iw + 1)*0.5*W, (1 - c.y*iw)*0.5*H,
     _render_encoded_depth(state, c.z*iw, c.w), c.w, true)
end

@inline function _line_fragment_color(col::Color3, ::Nothing, t, fog)
    return col
end

@inline function _line_fragment_color(col::Color3, varyings, t, fog)
    wa, wb = varyings.w
    # w is normalized once per segment, keeping this ratio bounded even when
    # the endpoint depths are large. Exact endpoints avoid a zero denominator
    # if the normalized smaller w underflows.
    perspective_t = t == 0.0 || t == 1.0 ? t :
        (t * wa) / ((1 - t) * wb + t * wa)
    parameter = _stable_lerp(varyings.range[1], varyings.range[2], perspective_t)
    attributes = varyings.attributes
    if attributes !== nothing && attributes.dash !== nothing
        d0, d1, scale, dash, gap = attributes.dash
        distance = _stable_lerp(d0, d1, parameter)
        _line_dash_visible(distance, scale, dash, gap) || return nothing
    end
    colors = attributes === nothing ? nothing : attributes.colors
    color = colors === nothing ? col :
        _modulate(col, _stable_color_lerp(colors[1], colors[2], parameter))
    fog === nothing && return color
    depth = _stable_lerp(varyings.depth[1],varyings.depth[2],perspective_t)
    return _render_fog_color(fog,color,depth)
end

@inline function _line_dash_visible(distance::Float64, scale::Float64,
                                    dash::Float64, gap::Float64)
    gap == 0.0 && return true
    total = dash + gap
    scaled = distance * scale
    if isfinite(total) && isfinite(scaled) && !issubnormal(scaled) &&
       (scaled != 0.0 || distance == 0.0)
        return mod(scaled, total) <= dash
    end
    return _line_dash_visible_scaled(distance, scale, dash, gap)
end

@noinline function _line_dash_visible_scaled(distance, scale, dash, gap)
    # This precision covers products and periods across Float64's full exponent
    # range, retaining the remainder without quantizing ordinary dash patterns.
    return setprecision(BigFloat, 4352) do
        mod(BigFloat(distance) * BigFloat(scale), BigFloat(dash) + BigFloat(gap)) <= BigFloat(dash)
    end
end

@inline function _primitive_vertex_color(attribute::BufferAttribute, index)
    color = _vertex_color(attribute, index)
    return Color3(
        _geometry_finite_float(color.r, "geometry :color components"),
        _geometry_finite_float(color.g, "geometry :color components"),
        _geometry_finite_float(color.b, "geometry :color components"),
    )
end

@inline function _line_vertex_distance(attribute, index)
    attribute === nothing && return 0.0
    value = attribute.data[(index - 1) * attribute.item_size + 1]
    value isa Real && !(value isa Bool) ||
        throw(ArgumentError("lineDistance values must be finite real numbers"))
    distance = Float64(value)
    isfinite(distance) ||
        throw(ArgumentError("lineDistance values must be finite real numbers"))
    return distance
end

@inline function _line_segment_attributes(color_attribute, distance_attribute,
                                          material, i1, i2)
    colors = color_attribute === nothing ? nothing :
        (_primitive_vertex_color(color_attribute, i1), _primitive_vertex_color(color_attribute, i2))
    dash = material isa LineDashedMaterial ?
        (_line_vertex_distance(distance_attribute, i1), _line_vertex_distance(distance_attribute, i2),
         material.scale, material.dash_size, material.gap_size) : nothing
    return colors === nothing && dash === nothing ? nothing : (; colors, dash)
end

# Clip a world-space segment against the view-space near plane (z ≤ -near,
# matching the mesh path's `_clip_near!`), then project and rasterize it.
# Segments straddling the plane are shortened instead of dropped, and clipped
# endpoints retain NDC z ≥ -1 before the screen-space stroke test.
function _draw_segment_near_clipped!(rt::RenderTarget, proj::Mat4, view::Mat4, near,
                                     a::Vec3, b::Vec3, col::Color3, linewidth::Real,
                                     xlo::Int, xhi::Int, ylo::Int, yhi::Int,
                                     depth_test::Bool=true, depth_write::Bool=true,
                                     alpha::Float64=1.0,
                                     stamp=nothing, stamp_id::Int=0, attributes=nothing,
                                     blending::_BlendState=_DEFAULT_BLEND_STATE)
    # Reversing a segment must not move a dash boundary by a rounding unit.
    # Choose one endpoint order before clipping/interpolation, keeping all
    # authored endpoint values paired with their positions.
    if attributes !== nothing && isless((b.x, b.y, b.z), (a.x, a.y, a.z))
        a, b = b, a
        colors, dash = attributes.colors, attributes.dash
        attributes = (
            colors=colors === nothing ? nothing : (colors[2], colors[1]),
            dash=dash === nothing ? nothing : (dash[2], dash[1], dash[3], dash[4], dash[5]),
        )
    end
    av = mat4_transform_point(view, a)
    bv = mat4_transform_point(view, b)
    a_in = av.z <= -near; b_in = bv.z <= -near
    (a_in || b_in) || return nothing
    ta, tb = 0.0, 1.0
    if a_in != b_in
        t = (-near - av.z) / (bv.z - av.z)
        c = Vec3(av.x + t*(bv.x - av.x), av.y + t*(bv.y - av.y), av.z + t*(bv.z - av.z))
        a_in ? (bv = c) : (av = c)
        a_in ? (tb = t) : (ta = t)
    end
    W, H = rt.width, rt.height
    (ax, ay, az, aw, oka) = _project(proj, av, W, H, rt.view_state)
    (bx, by, bz, bw, okb) = _project(proj, bv, W, H, rt.view_state)
    w_scale = max(aw, bw)
    varyings = attributes === nothing && !_has_render_fog(rt.view_state) ? nothing :
        (attributes=attributes, range=(ta, tb), w=(aw / w_scale, bw / w_scale),
         depth=(-av.z, -bv.z))
    (oka && okb) && _draw_line!(rt, ax, ay, az, bx, by, bz, col, linewidth,
                                xlo, xhi, ylo, yhi, depth_test, depth_write, alpha,
                                stamp, stamp_id, varyings, blending)
    return nothing
end

@inline function _line_geometry_has_segment(geo, line_mode::Symbol)
    entries = _draw_entry_range(geo)
    !isempty(entries) && last(entries) - first(entries) + 1 >= 2
end

function _draw_line_geometry_stamped!(rt::RenderTarget, geo, material, wm::Mat4,
                                      line_mode::Symbol, proj::Mat4, view::Mat4, near,
                                      xlo::Int, xhi::Int, ylo::Int, yhi::Int,
                                      stamp::Matrix{Int}, stamp_id::Int,
                                      morphed_positions, instance_color::Color3,
                                      color_attribute::C=_geometry_attribute_for_components(geo, :color, 3),
                                      distance_attribute::D=material isa LineDashedMaterial ?
                                          _geometry_attribute_for_components(geo, :lineDistance, 1) : nothing) where {C,D}
    _validate_material_parameters(material)
    rt = _material_fog_target(rt, material)
    col = _point_material_color(material, instance_color)
    linewidth = hasfield(typeof(material), :linewidth) ?
        _line_material_width(getfield(material, :linewidth)) : 1.0
    alpha = _primitive_blend_alpha(material)
    blending = _blend_state(material)
    depth_test = material_depth_test(material)
    depth_write = material_depth_write(material)
    stride = line_mode === :lines ? 2 : 1
    entries = _draw_entry_range(geo)
    isempty(entries) && return stamp_id
    first_entry = first(entries)
    last_entry = last(entries)
    i = first_entry
    while i + 1 <= last_entry
        i1 = _draw_vertex_index(geo, i)
        i2 = _draw_vertex_index(geo, i + 1)
        a = mat4_transform_point(wm, _geometry_vertex(geo, morphed_positions, i1))
        b = mat4_transform_point(wm, _geometry_vertex(geo, morphed_positions, i2))
        stamp_id += 1
        attributes = _line_segment_attributes(color_attribute, distance_attribute, material, i1, i2)
        _draw_segment_near_clipped!(rt, proj, view, near, a, b, col, linewidth,
                                    xlo, xhi, ylo, yhi, depth_test, depth_write, alpha,
                                    stamp, stamp_id, attributes, blending)
        i += stride
    end
    if line_mode === :line_loop && last_entry - first_entry + 1 > 2
        i1 = _draw_vertex_index(geo, last_entry)
        i2 = _draw_vertex_index(geo, first_entry)
        a = mat4_transform_point(wm, _geometry_vertex(geo, morphed_positions, i1))
        b = mat4_transform_point(wm, _geometry_vertex(geo, morphed_positions, i2))
        stamp_id += 1
        attributes = _line_segment_attributes(color_attribute, distance_attribute, material, i1, i2)
        _draw_segment_near_clipped!(rt, proj, view, near, a, b, col, linewidth,
                                    xlo, xhi, ylo, yhi, depth_test, depth_write, alpha,
                                    stamp, stamp_id, attributes, blending)
    end
    return stamp_id
end

@inline function _draw_line_geometry_from_material!(rt::RenderTarget, geo::BufferGeometry,
                                                    material, wm::Mat4, line_mode::Symbol,
                                                    proj::Mat4, view::Mat4, near,
                                                    xlo::Int, xhi::Int, ylo::Int, yhi::Int,
                                                    stamp::Matrix{Int}, stamp_id::Int,
                                                    morphed_positions, instance_color::Color3)
    if material isa LineBasicMaterial
        return _draw_line_geometry_stamped!(rt, geo, material, wm, line_mode, proj, view,
                                            near, xlo, xhi, ylo, yhi, stamp, stamp_id,
                                            morphed_positions, instance_color)
    elseif material isa LineDashedMaterial
        return _draw_line_geometry_stamped!(rt, geo, material, wm, line_mode, proj, view,
                                            near, xlo, xhi, ylo, yhi, stamp, stamp_id,
                                            morphed_positions, instance_color)
    elseif material isa MeshBasicMaterial
        return _draw_line_geometry_stamped!(rt, geo, material, wm, line_mode, proj, view,
                                            near, xlo, xhi, ylo, yhi, stamp, stamp_id,
                                            morphed_positions, instance_color)
    elseif material isa MeshLambertMaterial
        return _draw_line_geometry_stamped!(rt, geo, material, wm, line_mode, proj, view,
                                            near, xlo, xhi, ylo, yhi, stamp, stamp_id,
                                            morphed_positions, instance_color)
    elseif material isa MeshPhongMaterial
        return _draw_line_geometry_stamped!(rt, geo, material, wm, line_mode, proj, view,
                                            near, xlo, xhi, ylo, yhi, stamp, stamp_id,
                                            morphed_positions, instance_color)
    elseif material isa MeshStandardMaterial
        return _draw_line_geometry_stamped!(rt, geo, material, wm, line_mode, proj, view,
                                            near, xlo, xhi, ylo, yhi, stamp, stamp_id,
                                            morphed_positions, instance_color)
    elseif material isa MeshPhysicalMaterial
        return _draw_line_geometry_stamped!(rt, geo, material, wm, line_mode, proj, view,
                                            near, xlo, xhi, ylo, yhi, stamp, stamp_id,
                                            morphed_positions, instance_color)
    else
        return _draw_line_geometry_stamped!(rt, geo, material::AbstractMaterial, wm,
                                            line_mode, proj, view, near, xlo, xhi,
                                            ylo, yhi, stamp, stamp_id,
                                            morphed_positions, instance_color)
    end
end

"""Rasterize `LineObject` strips, `LineLoop` closed strips, and `LineSegments` pairs."""
function _draw_line_object!(rt::RenderTarget, obj::LineObject,
                            world::Mat4,
                            proj::Mat4, view::Mat4, near,
                            xlo::Int, xhi::Int, ylo::Int, yhi::Int,
                            stamp::Matrix{Int}, stamp_id::Int,
                            morph_scratch::Union{Nothing,Vector{Vec3{Float64}}}=nothing)
    geo = _line_geometry(obj)
    _validate_indexed_geometry(geo, "render_lines!")
    return _draw_line_geometry_from_material!(
        rt, geo, obj.material, world, :line_strip, proj, view,
        near, xlo, xhi, ylo, yhi, stamp, stamp_id,
        _object_morph_positions(obj, geo, morph_scratch),
        Color3(1.0,1.0,1.0))
end

function _draw_line_object!(rt::RenderTarget, obj::LineSegments,
                            world::Mat4,
                            proj::Mat4, view::Mat4, near,
                            xlo::Int, xhi::Int, ylo::Int, yhi::Int,
                            stamp::Matrix{Int}, stamp_id::Int,
                            morph_scratch::Union{Nothing,Vector{Vec3{Float64}}}=nothing)
    geo = _line_geometry(obj)
    _validate_indexed_geometry(geo, "render_lines!")
    return _draw_line_geometry_from_material!(
        rt, geo, obj.material, world, :lines, proj, view, near,
        xlo, xhi, ylo, yhi, stamp, stamp_id,
        _object_morph_positions(obj, geo, morph_scratch),
        Color3(1.0,1.0,1.0))
end

function _draw_line_object!(rt::RenderTarget, obj::LineLoop,
                            world::Mat4,
                            proj::Mat4, view::Mat4, near,
                            xlo::Int, xhi::Int, ylo::Int, yhi::Int,
                            stamp::Matrix{Int}, stamp_id::Int,
                            morph_scratch::Union{Nothing,Vector{Vec3{Float64}}}=nothing)
    geo = _line_geometry(obj)
    _validate_indexed_geometry(geo, "render_lines!")
    return _draw_line_geometry_from_material!(
        rt, geo, obj.material, world, :line_loop, proj, view, near,
        xlo, xhi, ylo, yhi, stamp, stamp_id,
        _object_morph_positions(obj, geo, morph_scratch),
        Color3(1.0,1.0,1.0))
end

function _draw_instanced_lines_geometry!(rt::RenderTarget, geo, material,
                                         instance_matrices::Vector{Mat4{Float64}},
                                         instance_colors::Vector{Color3{Float64}},
                                         base::Mat4, line_mode::Symbol,
                                         proj::Mat4, view::Mat4, near,
                                         xlo::Int, xhi::Int, ylo::Int, yhi::Int,
                                         stamp::Matrix{Int}, stamp_id::Int)
    @inbounds for instance_index in eachindex(instance_matrices)
        stamp_id = _draw_line_geometry_stamped!(rt, geo, material,
                                                base * instance_matrices[instance_index],
                                                line_mode, proj, view, near,
                                                xlo, xhi, ylo, yhi, stamp,
                                                stamp_id, nothing,
                                                instance_colors[instance_index])
    end
    return stamp_id
end

function _draw_instanced_lines!(rt::RenderTarget, obj::InstancedMesh,
                                base::Mat4,
                                proj::Mat4, view::Mat4, near,
                                xlo::Int, xhi::Int, ylo::Int, yhi::Int,
                                stamp::Matrix{Int}, stamp_id::Int)
    _validate_instanced_mesh(obj, "render_lines!")
    geo = _instanced_geometry(obj)
    _validate_indexed_geometry(geo, "render_lines!")
    _draw_instanced_lines_geometry!(rt, geo, _instanced_material(obj),
                                    obj.instance_matrices, obj.instance_colors,
                                    base, obj.draw_mode,
                                    proj, view, near, xlo, xhi, ylo, yhi,
                                    stamp, stamp_id)
end

@inline _object_has_children(obj::AbstractObject3D) = !isempty(get_children(obj))
@inline _object_has_children(obj::Object3D) = !isempty(obj.children)
@inline _object_has_children(obj::Scene) = !isempty(obj.children)
@inline _object_has_children(obj::Group) = !isempty(obj.children)
@inline _object_has_children(obj::Mesh) = !isempty(obj.children)
@inline _object_has_children(obj::LineObject) = !isempty(obj.children)
@inline _object_has_children(obj::PointsObject) = !isempty(obj.children)
@inline _object_has_children(obj::PerspectiveCamera) = !isempty(obj.children)
@inline _object_has_children(obj::OrthographicCamera) = !isempty(obj.children)
@inline _object_has_children(obj::AmbientLight) = !isempty(obj.children)
@inline _object_has_children(obj::DirectionalLight) = !isempty(obj.children)
@inline _object_has_children(obj::PointLight) = !isempty(obj.children)
@inline _object_has_children(obj::SpotLight) = !isempty(obj.children)
@inline _object_has_children(obj::HemisphereLight) = !isempty(obj.children)
@inline _object_has_children(obj::RectAreaLight) = !isempty(obj.children)
@inline _object_has_children(obj::LightProbe) = !isempty(obj.children)
@inline _object_has_children(obj::InstancedMesh) = !isempty(obj.children)
@inline _object_has_children(obj::LineSegments) = !isempty(obj.children)
@inline _object_has_children(obj::LineLoop) = !isempty(obj.children)
@inline _object_has_children(obj::Sprite) = !isempty(obj.children)
@inline _object_has_children(obj::LOD) = !isempty(obj.children)
@inline _object_has_children(obj::Bone) = !isempty(obj.children)
@inline _object_has_children(obj::SkinnedMesh) = !isempty(obj.children)

@inline _line_subtree_may_draw(obj::AbstractObject3D) =
    is_visible(obj) && (_object_has_children(obj) || obj isa LineObject ||
                        obj isa LineSegments || obj isa LineLoop ||
                        (obj isa InstancedMesh && _instanced_line_drawable(obj)))

function _line_subtree_has_drawable(obj::AbstractObject3D)
    is_visible(obj) || return false
    if obj isa LineObject
        _line_geometry_has_segment(_line_geometry(obj), :line_strip) && return true
    elseif obj isa LineSegments
        _line_geometry_has_segment(_line_geometry(obj), :lines) && return true
    elseif obj isa LineLoop
        _line_geometry_has_segment(_line_geometry(obj), :line_loop) && return true
    elseif obj isa InstancedMesh && _instanced_line_drawable(obj)
        _line_geometry_has_segment(_instanced_geometry(obj), obj.draw_mode) && return true
    end
    for child in get_children(obj)
        _line_subtree_has_drawable(child) && return true
    end
    return false
end

function _render_lines_visible_tree!(rt::RenderTarget, obj::AbstractObject3D,
                                     proj::Mat4, view::Mat4, near,
                                     parent_world::Mat4{Float64},
                                     xlo::Int, xhi::Int, ylo::Int, yhi::Int,
                                     cache::Union{Nothing,RenderCache},
                                     stamp::Union{Nothing,Matrix{Int}},
                                     stamp_id::Int, layer_mask::Union{Nothing,UInt32}=nothing)
    is_visible(obj) || return stamp, stamp_id
    world = parent_world * compute_local_matrix(obj)
    if (obj isa LineObject || obj isa LineSegments || obj isa LineLoop) &&
       _object_matches_layer_mask(obj, layer_mask)
        line_mode = obj isa LineSegments ? :lines :
                    obj isa LineLoop ? :line_loop : :line_strip
        if _line_geometry_has_segment(obj.geometry, line_mode)
            stamp === nothing &&
                (stamp = cache === nothing ? zeros(Int, rt.height, rt.width) :
                         _render_cache_stamp!(cache, rt.height, rt.width))
            stamp_id = _draw_line_object!(rt, obj, world, proj, view, near,
                                          xlo, xhi, ylo, yhi, stamp, stamp_id,
                                          cache === nothing ? nothing :
                                          cache.morph_positions)
        end
    elseif obj isa InstancedMesh && _instanced_line_drawable(obj) &&
           _object_matches_layer_mask(obj, layer_mask)
        if _line_geometry_has_segment(obj.geometry, obj.draw_mode)
            stamp === nothing &&
                (stamp = cache === nothing ? zeros(Int, rt.height, rt.width) :
                         _render_cache_stamp!(cache, rt.height, rt.width))
            stamp_id = _draw_instanced_lines!(rt, obj, world, proj, view, near,
                                              xlo, xhi, ylo, yhi, stamp, stamp_id)
        end
    end
    for child in get_children(obj)
        _line_subtree_may_draw(child) || continue
        # Keep drawable children type-narrowed; abstract recursive calls allocate
        # in scenes with many primitive objects.
        if child isa LineObject
            stamp, stamp_id = _render_lines_visible_tree!(rt, child, proj, view, near,
                                                          world,
                                                          xlo, xhi, ylo, yhi, cache,
                                                          stamp, stamp_id, layer_mask)
        elseif child isa LineSegments
            stamp, stamp_id = _render_lines_visible_tree!(rt, child, proj, view, near,
                                                          world,
                                                          xlo, xhi, ylo, yhi, cache,
                                                          stamp, stamp_id, layer_mask)
        elseif child isa LineLoop
            stamp, stamp_id = _render_lines_visible_tree!(rt, child, proj, view, near,
                                                          world,
                                                          xlo, xhi, ylo, yhi, cache,
                                                          stamp, stamp_id, layer_mask)
        elseif child isa InstancedMesh
            stamp, stamp_id = _render_lines_visible_tree!(rt, child, proj, view, near,
                                                          world,
                                                          xlo, xhi, ylo, yhi, cache,
                                                          stamp, stamp_id, layer_mask)
        else
            stamp, stamp_id = _render_lines_visible_tree!(rt, child, proj, view, near,
                                                          world,
                                                          xlo, xhi, ylo, yhi, cache,
                                                          stamp, stamp_id, layer_mask)
        end
    end
    return stamp, stamp_id
end

function _render_lines_visible_tree_cached!(rt::RenderTarget, obj::AbstractObject3D,
                                            proj::Mat4, view::Mat4, near,
                                            parent_world::Mat4{Float64},
                                            xlo::Int, xhi::Int, ylo::Int, yhi::Int,
                                            stamp::Matrix{Int}, stamp_id::Int,
                                            morph_scratch::Vector{Vec3{Float64}},
                                            layer_mask::Union{Nothing,UInt32}=nothing)
    is_visible(obj) || return stamp_id
    world = parent_world * compute_local_matrix(obj)
    if obj isa LineObject && _object_matches_layer_mask(obj, layer_mask)
        geo = _line_geometry(obj)
        _line_geometry_has_segment(geo, :line_strip) &&
            (stamp_id = _draw_line_object!(rt, obj, world, proj, view, near,
                                           xlo, xhi, ylo, yhi, stamp, stamp_id,
                                           morph_scratch))
    elseif obj isa LineSegments && _object_matches_layer_mask(obj, layer_mask)
        geo = _line_geometry(obj)
        _line_geometry_has_segment(geo, :lines) &&
            (stamp_id = _draw_line_object!(rt, obj, world, proj, view, near,
                                           xlo, xhi, ylo, yhi, stamp, stamp_id,
                                           morph_scratch))
    elseif obj isa LineLoop && _object_matches_layer_mask(obj, layer_mask)
        geo = _line_geometry(obj)
        _line_geometry_has_segment(geo, :line_loop) &&
            (stamp_id = _draw_line_object!(rt, obj, world, proj, view, near,
                                           xlo, xhi, ylo, yhi, stamp, stamp_id,
                                           morph_scratch))
    elseif obj isa InstancedMesh && _instanced_line_drawable(obj) &&
           _object_matches_layer_mask(obj, layer_mask)
        geo = _instanced_geometry(obj)
        if _line_geometry_has_segment(geo, obj.draw_mode)
            stamp_id = _draw_instanced_lines!(rt, obj, world, proj, view, near,
                                              xlo, xhi, ylo, yhi, stamp, stamp_id)
        end
    end
    for child in get_children(obj)
        _line_subtree_may_draw(child) || continue
        # Keep drawable children type-narrowed; abstract recursive calls allocate
        # in scenes with many primitive objects.
        if child isa LineObject
            stamp_id = _render_lines_visible_tree_cached!(rt, child, proj, view, near,
                                                          world,
                                                          xlo, xhi, ylo, yhi, stamp,
                                                          stamp_id, morph_scratch, layer_mask)
        elseif child isa LineSegments
            stamp_id = _render_lines_visible_tree_cached!(rt, child, proj, view, near,
                                                          world,
                                                          xlo, xhi, ylo, yhi, stamp,
                                                          stamp_id, morph_scratch, layer_mask)
        elseif child isa LineLoop
            stamp_id = _render_lines_visible_tree_cached!(rt, child, proj, view, near,
                                                          world,
                                                          xlo, xhi, ylo, yhi, stamp,
                                                          stamp_id, morph_scratch, layer_mask)
        elseif child isa InstancedMesh
            stamp_id = _render_lines_visible_tree_cached!(rt, child, proj, view, near,
                                                          world,
                                                          xlo, xhi, ylo, yhi, stamp,
                                                          stamp_id, morph_scratch, layer_mask)
        else
            stamp_id = _render_lines_visible_tree_cached!(rt, child, proj, view, near,
                                                          world,
                                                          xlo, xhi, ylo, yhi, stamp,
                                                          stamp_id, morph_scratch, layer_mask)
        end
    end
    return stamp_id
end

function render_lines!(rt::RenderTarget, scene::AbstractObject3D, camera::AbstractCamera;
                       xlo::Int=1, xhi::Int=rt.width,
                       ylo::Int=1, yhi::Int=rt.height,
                       cache::Union{Nothing,RenderCache}=nothing,
                       assume_drawable::Bool=false, logarithmic_depth::Bool=false)
    _update_scene_lods!(scene, camera)
    (assume_drawable || _line_subtree_has_drawable(scene)) || return rt
    proj = projection_matrix(camera)
    view = view_matrix(camera)
    original_target = rt
    rt = _with_render_state(rt, _scene_render_fog(scene), view,
                            _camera_log_depth_factor(camera, logarithmic_depth))
    near = _camera_near(camera)
    parent_world = _render_parent_world(scene)
    layer_mask = _object_layer_mask(camera)
    if cache === nothing
        _render_lines_visible_tree!(rt, scene, proj, view, near, parent_world,
                                    xlo, xhi, ylo, yhi, cache, nothing, 0, layer_mask)
    else
        stamp = _render_cache_stamp!(cache, rt.height, rt.width)
        _render_lines_visible_tree_cached!(rt, scene, proj, view, near,
                                           parent_world,
                                           xlo, xhi, ylo, yhi, stamp, 0,
                                           cache.morph_positions, layer_mask)
    end
    return original_target
end

function _render_wireframe_mesh_cached!(rt::RenderTarget, geo::BufferGeometry, mat::AbstractMaterial,
                                        world::Mat4, proj::Mat4, view::Mat4, near,
                                        xlo::Int, xhi::Int, ylo::Int, yhi::Int,
                                        cache::Union{Nothing,RenderCache},
                                        lights=nothing, cam_pos=nothing, shadow_fn=nothing)
    _validate_triangle_geometry_indices(geo, "wireframe_geometry")
    if lights !== nothing && _wireframe_shaded(mat)
        return _render_shaded_wireframe!(rt, geo, mat, world, proj, view, near,
                                         xlo, xhi, ylo, yhi, cache, lights,
                                         cam_pos::Vec3, shadow_fn)
    end
    rt = _material_fog_target(rt, mat)
    col = hasfield(typeof(mat), :color) ? mat.color : Color3(1.0, 1.0, 1.0)
    alpha = _primitive_blend_alpha(mat)
    blending = _blend_state(mat)
    depth_test = material_depth_test(mat)
    depth_write = material_depth_write(mat)
    face_range = _draw_face_range(geo)
    stamp, stamp_id = cache === nothing ? (zeros(Int, rt.height, rt.width), 0) :
        _render_cache_wire_stamp!(cache, rt.height, rt.width, 3 * length(face_range))
    seen = cache === nothing ? Set{Tuple{Int,Int}}() : cache.wire_edges
    empty!(seen)
    for fi in face_range
        first_entry = 3fi - 2
        i1 = _draw_vertex_index(geo, first_entry)
        i2 = _draw_vertex_index(geo, first_entry + 1)
        i3 = _draw_vertex_index(geo, first_entry + 2)
        for (ia, ib) in ((i1, i2), (i2, i3), (i3, i1))
            key = ia < ib ? (ia, ib) : (ib, ia)
            key in seen && continue
            push!(seen, key)
            a = mat4_transform_point(world, get_vertex(geo, ia))
            b = mat4_transform_point(world, get_vertex(geo, ib))
            stamp_id += 1
            _draw_segment_near_clipped!(rt, proj, view, near, a, b, col, 1.0,
                                        xlo, xhi, ylo, yhi, depth_test, depth_write, alpha,
                                        stamp, stamp_id, nothing, blending)
        end
    end
    return nothing
end

# three.js draws a wireframe with the mesh material's own program, as GL lines
# over the WireframeGeometry edges (WebGLRenderer.js renderBufferDirect:
# material.wireframe → renderer.setMode(_gl.LINES)), so the fragment shader
# runs on every line fragment. A lit material's edges are therefore lit, and
# a MeshNormalMaterial edge takes its normal's colour.
# The line fragment's varyings are the edge's endpoint attributes interpolated
# perspective-correctly; gl_FrontFacing is true for lines, so only FLIP_SIDED
# (side = :back, defaultnormal_vertex.glsl.js:48-52) turns the normal. Texture maps
# and environment maps are not applied to wireframe edges (the export does the same),
# so a MeshMatcapMaterial wireframe, whose colour is its matcap texture, keeps the
# unlit edge colour.
@inline _wireframe_shaded(mat) = mat isa Union{LitMaterial,MeshNormalMaterial}

# Per-segment state of a shaded wireframe edge: world positions, world normals
# and vertex colours at the two (unclipped) endpoints, and the clipped
# parameter range, normalized clip w and view depths `_draw_line!` interpolates.
struct _ShadedWireSegment{M,L,S,E,V,P,N,C,R,W,D}
    material::M
    lights::L
    shadow_fn::S
    cam_pos::E
    camera_view::V
    normal_sign::Float64
    use_vertex_colors::Bool
    pa::P
    pb::P
    na::N
    nb::N
    ca::C
    cb::C
    range::R
    w::W
    depth::D
end

@inline function _line_fragment_color(::Color3, s::_ShadedWireSegment, t, fog)
    wa, wb = s.w
    perspective_t = t == 0.0 || t == 1.0 ? t :
        (t * wa) / ((1 - t) * wb + t * wa)
    u = _stable_lerp(s.range[1], s.range[2], perspective_t)
    wp = Vec3(_stable_lerp(s.pa.x, s.pb.x, u), _stable_lerp(s.pa.y, s.pb.y, u),
              _stable_lerp(s.pa.z, s.pb.z, u))
    n = Vec3(_stable_lerp(s.na.x, s.nb.x, u), _stable_lerp(s.na.y, s.nb.y, u),
             _stable_lerp(s.na.z, s.nb.z, u))
    l2 = dot(n, n)
    wn = (l2 > 0 ? n / sqrt(l2) : n) * s.normal_sign
    vd = _direction_between(wp, s.cam_pos)
    col = if s.use_vertex_colors
        _shade_face_vertex_color_with_camera_view(
            wn, vd, wp, s.material, s.lights, _stable_color_lerp(s.ca, s.cb, u),
            s.camera_view, s.shadow_fn)
    else
        _shade_face_with_camera_view(wn, vd, wp, s.material, s.lights, s.camera_view,
                                     s.shadow_fn)
    end
    color = clamp_color(col)
    fog === nothing && return color
    return _render_fog_color(fog, color, _stable_lerp(s.depth[1], s.depth[2], perspective_t))
end

# `_draw_segment_near_clipped!` for a shaded edge between vertices `ia` and `ib`:
# the same clipping, projection and coverage, with the shaded fragment colour.
function _draw_shaded_wire_segment!(rt::RenderTarget, proj::Mat4, view::Mat4, near,
                                    a::Vec3, b::Vec3, na::Vec3, nb::Vec3,
                                    ca::Color3, cb::Color3, material, lights, shadow_fn,
                                    cam_pos::Vec3, normal_sign::Float64,
                                    use_vertex_colors::Bool,
                                    xlo::Int, xhi::Int, ylo::Int, yhi::Int,
                                    depth_test::Bool, depth_write::Bool, alpha::Float64,
                                    stamp, stamp_id::Int, blending::_BlendState)
    av = mat4_transform_point(view, a)
    bv = mat4_transform_point(view, b)
    a_in = av.z <= -near; b_in = bv.z <= -near
    (a_in || b_in) || return nothing
    ta, tb = 0.0, 1.0
    if a_in != b_in
        t = (-near - av.z) / (bv.z - av.z)
        c = Vec3(av.x + t*(bv.x - av.x), av.y + t*(bv.y - av.y), av.z + t*(bv.z - av.z))
        a_in ? (bv = c) : (av = c)
        a_in ? (tb = t) : (ta = t)
    end
    W, H = rt.width, rt.height
    (ax, ay, az, aw, oka) = _project(proj, av, W, H, rt.view_state)
    (bx, by, bz, bw, okb) = _project(proj, bv, W, H, rt.view_state)
    (oka && okb) || return nothing
    w_scale = max(aw, bw)
    segment = _ShadedWireSegment(material, lights, shadow_fn, cam_pos, view, normal_sign,
                                 use_vertex_colors, a, b, na, nb, ca, cb, (ta, tb),
                                 (aw / w_scale, bw / w_scale), (-av.z, -bv.z))
    _draw_line!(rt, ax, ay, az, bx, by, bz, Color3(1.0, 1.0, 1.0), 1.0,
                xlo, xhi, ylo, yhi, depth_test, depth_write, alpha,
                stamp, stamp_id, segment, blending)
    return nothing
end

# A shaded wireframe (see `_wireframe_shaded`): the edges `_render_wireframe_mesh_cached!`
# draws, each fragment shaded with the material's lighting. A vertex without a normal
# attribute takes the face normal of the first face that reaches the edge.
function _render_shaded_wireframe!(rt::RenderTarget, geo::BufferGeometry, mat::AbstractMaterial,
                                   world::Mat4, proj::Mat4, view::Mat4, near,
                                   xlo::Int, xhi::Int, ylo::Int, yhi::Int,
                                   cache::Union{Nothing,RenderCache}, lights,
                                   cam_pos::Vec3, shadow_fn)
    _validate_material_parameters(mat)
    # The edges take no environment map, the material's or the scene's (a Lambert or
    # Phong copy carries the scene irradiance in `envmap`, see
    # `_scene_environment_material`). Lambert and Phong have no `env_map_intensity`
    # field (the copy ignores the intensity argument for them).
    _envmap_field(mat) === nothing ||
        return _render_shaded_wireframe!(rt, geo,
                                         _material_with_environment(
                                             mat, nothing,
                                             hasfield(typeof(mat), :env_map_intensity) ?
                                             Float64(getfield(mat, :env_map_intensity)) :
                                             1.0),
                                         world, proj, view, near, xlo, xhi, ylo, yhi,
                                         cache, lights, cam_pos, shadow_fn)
    # alphatest_fragment.glsl.js: without maps every fragment has alpha = opacity.
    Float64(material_opacity(mat)) < material_alpha_test(mat) && return nothing
    rt = _material_fog_target(rt, mat)
    alpha = _primitive_blend_alpha(mat)
    blending = _blend_state(mat)
    depth_test = material_depth_test(mat)
    depth_write = material_depth_write(mat)
    normal_sign = material_side(mat) === :back ? -1.0 : 1.0
    normal_mat = mat4_transpose(mat4_inverse(world))
    has_normals = length(geo.normals) >= geo.n_vertices * 3
    color_attr = (_wants_vertex_colors(mat) && has_attribute(geo, :color)) ?
                 get_attribute(geo, :color) : nothing
    use_vertex_colors = color_attr !== nothing && color_attr.item_size >= 3 &&
                        length(color_attr.data) >= geo.n_vertices * color_attr.item_size
    face_range = _draw_face_range(geo)
    stamp, stamp_id = cache === nothing ? (zeros(Int, rt.height, rt.width), 0) :
        _render_cache_wire_stamp!(cache, rt.height, rt.width, 3 * length(face_range))
    seen = cache === nothing ? Set{Tuple{Int,Int}}() : cache.wire_edges
    empty!(seen)
    # Function barrier: the colour attribute's type is not inferable here, and an
    # uninferred vertex colour would make every segment's draw call dynamic.
    if use_vertex_colors
        _render_shaded_wire_edges!(rt, geo, mat, world, proj, view, near, xlo, xhi, ylo,
                                   yhi, lights, cam_pos, shadow_fn, normal_sign, normal_mat,
                                   has_normals, color_attr, face_range, stamp, stamp_id,
                                   seen, depth_test, depth_write, alpha, blending)
    else
        _render_shaded_wire_edges!(rt, geo, mat, world, proj, view, near, xlo, xhi, ylo,
                                   yhi, lights, cam_pos, shadow_fn, normal_sign, normal_mat,
                                   has_normals, nothing, face_range, stamp, stamp_id,
                                   seen, depth_test, depth_write, alpha, blending)
    end
    return nothing
end

# The edges of `_render_shaded_wireframe!`, with vertex colours from `color_attr` (or
# none when it is `nothing`).
function _render_shaded_wire_edges!(rt::RenderTarget, geo::BufferGeometry, mat, world::Mat4,
                                    proj::Mat4, view::Mat4, near, xlo::Int, xhi::Int,
                                    ylo::Int, yhi::Int, lights, cam_pos::Vec3, shadow_fn,
                                    normal_sign::Float64, normal_mat::Mat4,
                                    has_normals::Bool, color_attr, face_range, stamp,
                                    stamp_id::Int, seen, depth_test::Bool,
                                    depth_write::Bool, alpha::Float64,
                                    blending::_BlendState)
    use_vertex_colors = color_attr !== nothing
    white = Color3(1.0, 1.0, 1.0)
    for fi in face_range
        first_entry = 3fi - 2
        i1 = _draw_vertex_index(geo, first_entry)
        i2 = _draw_vertex_index(geo, first_entry + 1)
        i3 = _draw_vertex_index(geo, first_entry + 2)
        face_n = if has_normals
            Vec3(0.0, 0.0, 0.0)
        else
            p1 = mat4_transform_point(world, get_vertex(geo, i1))
            p2 = mat4_transform_point(world, get_vertex(geo, i2))
            p3 = mat4_transform_point(world, get_vertex(geo, i3))
            _frame_unit(cross(p2 - p1, p3 - p1))
        end
        for (ia, ib) in ((i1, i2), (i2, i3), (i3, i1))
            key = ia < ib ? (ia, ib) : (ib, ia)
            key in seen && continue
            push!(seen, key)
            a = mat4_transform_point(world, get_vertex(geo, ia))
            b = mat4_transform_point(world, get_vertex(geo, ib))
            na = has_normals ? mat4_transform_direction(normal_mat, get_normal(geo, ia)) : face_n
            nb = has_normals ? mat4_transform_direction(normal_mat, get_normal(geo, ib)) : face_n
            ca = color_attr === nothing ? white : _vertex_color(color_attr, ia)
            cb = color_attr === nothing ? white : _vertex_color(color_attr, ib)
            stamp_id += 1
            _draw_shaded_wire_segment!(rt, proj, view, near, a, b, na, nb, ca, cb, mat,
                                       lights, shadow_fn, cam_pos, normal_sign,
                                       use_vertex_colors, xlo, xhi, ylo, yhi,
                                       depth_test, depth_write, alpha, stamp, stamp_id,
                                       blending)
        end
    end
    return nothing
end

function _render_wireframe_mesh_from_mesh!(rt::RenderTarget, mesh::Mesh, world::Mat4,
                                           proj::Mat4, view::Mat4, near,
                                           xlo::Int, xhi::Int, ylo::Int, yhi::Int,
                                           cache::Union{Nothing,RenderCache},
                                           lights=nothing, cam_pos=nothing, shadow_fn=nothing)
    # Branch rather than pass `receives ? shadow_fn : nothing`: a union-typed
    # argument made the calls below dynamic on Julia 1.10.
    if shadow_fn !== nothing && !object_receives_shadow(mesh)
        return _render_wireframe_mesh_from_mesh!(rt, mesh, world, proj, view, near,
                                                 xlo, xhi, ylo, yhi, cache, lights,
                                                 cam_pos, nothing)
    end
    geo = _mesh_geometry(mesh)
    mat = mesh.material
    if mat isa MeshBasicMaterial
        _render_wireframe_mesh_cached!(rt, geo, mat, world, proj, view, near,
                                       xlo, xhi, ylo, yhi, cache, lights, cam_pos, shadow_fn)
    elseif mat isa MeshLambertMaterial
        _render_wireframe_mesh_cached!(rt, geo, mat, world, proj, view, near,
                                       xlo, xhi, ylo, yhi, cache, lights, cam_pos, shadow_fn)
    elseif mat isa MeshPhongMaterial
        _render_wireframe_mesh_cached!(rt, geo, mat, world, proj, view, near,
                                       xlo, xhi, ylo, yhi, cache, lights, cam_pos, shadow_fn)
    elseif mat isa MeshStandardMaterial
        _render_wireframe_mesh_cached!(rt, geo, mat, world, proj, view, near,
                                       xlo, xhi, ylo, yhi, cache, lights, cam_pos, shadow_fn)
    elseif mat isa MeshNormalMaterial
        _render_wireframe_mesh_cached!(rt, geo, mat, world, proj, view, near,
                                       xlo, xhi, ylo, yhi, cache, lights, cam_pos, shadow_fn)
    elseif mat isa MeshPhysicalMaterial
        _render_wireframe_mesh_cached!(rt, geo, mat, world, proj, view, near,
                                       xlo, xhi, ylo, yhi, cache, lights, cam_pos, shadow_fn)
    elseif mat isa MeshToonMaterial
        _render_wireframe_mesh_cached!(rt, geo, mat, world, proj, view, near,
                                       xlo, xhi, ylo, yhi, cache, lights, cam_pos, shadow_fn)
    elseif mat isa MeshMatcapMaterial
        _render_wireframe_mesh_cached!(rt, geo, mat, world, proj, view, near,
                                       xlo, xhi, ylo, yhi, cache, lights, cam_pos, shadow_fn)
    elseif mat isa MeshDepthMaterial
        _render_wireframe_mesh_cached!(rt, geo, mat, world, proj, view, near,
                                       xlo, xhi, ylo, yhi, cache, lights, cam_pos, shadow_fn)
    elseif mat isa ShaderMaterial
        _render_wireframe_mesh_cached!(rt, geo, mat, world, proj, view, near,
                                       xlo, xhi, ylo, yhi, cache, lights, cam_pos, shadow_fn)
    else
        _render_wireframe_mesh_cached!(rt, geo, mat::AbstractMaterial, world, proj, view, near,
                                       xlo, xhi, ylo, yhi, cache, lights, cam_pos, shadow_fn)
    end
end

# ========================== Sprite rasterization ==========================

# Project a camera-facing quad corner, returning screen x/y, ndc z, 1/w and
# the world position (for clipping). `ok=false` if behind the near plane.
@inline function _sprite_corner(wp::Vec3, vp::Mat4, W, H, state=nothing)
    c = mat4_transform_vec4(vp, Vec4(wp.x, wp.y, wp.z, 1.0))
    c.w <= 1e-6 && return (0.0, 0.0, 0.0, 0.0, wp, false)
    iw = 1.0 / c.w
    z = c.z * iw
    _inside_near_clip(z) || return (0.0, 0.0, 0.0, 0.0, wp, false)
    ((c.x*iw + 1)*0.5*W, (1 - c.y*iw)*0.5*H,
     _render_encoded_depth(state, z, c.w), iw, wp, true)
end

# Rasterize one sprite quad triangle with z-test, optional albedo/alpha textures
# (perspective-correct UV), tint colour, and world-space clipping planes.
@inline function _rasterize_sprite_tri!(rt::RenderTarget,
        s1x, s1y, z1, iw1, u1, v1, wp1::Vec3,
        s2x, s2y, z2, iw2, u2, v2, wp2::Vec3,
        s3x, s3y, z3, iw3, u3, v3, wp3::Vec3,
        tint::Color3, tex, clipping_planes,
        xlo::Int, xhi::Int, ylo::Int, yhi::Int,
        depth_test::Bool=true, depth_write::Bool=true,
        alpha::Float64=1.0,
        alpha_test::Float64=0.0,
        alpha_map=nothing,
        stamp=nothing, stamp_id::Int=0, blend::Bool=true,
        blending::_BlendState=_DEFAULT_BLEND_STATE)
    W, H = rt.width, rt.height
    # Reject non-finite projected corners (no well-defined raster footprint).
    (isfinite(s1x) && isfinite(s1y) && isfinite(s2x) && isfinite(s2y) &&
     isfinite(s3x) && isfinite(s3y)) || return nothing
    area = edge_function(s1x, s1y, s2x, s2y, s3x, s3y)
    (isfinite(area) && abs(area) >= 1e-10) || return nothing
    inv_area = 1.0 / area
    # Clamp the float screen-space extent into [1, W]/[1, H] BEFORE the Int
    # conversion so a finite-but-extreme corner cannot overflow floor/ceil(Int,…)
    # (InexactError) — matching the hardened mesh rasterizer _rasterize_tri!.
    fW = Float64(W); fH = Float64(H)
    min_x = max(floor(Int, clamp(min(s1x, s2x, s3x), 1.0, fW)), 1, xlo)
    max_x = min(ceil(Int,  clamp(max(s1x, s2x, s3x), 1.0, fW)), W, xhi)
    min_y = max(floor(Int, clamp(min(s1y, s2y, s3y), 1.0, fH)), 1, ylo)
    max_y = min(ceil(Int,  clamp(max(s1y, s2y, s3y), 1.0, fH)), H, yhi)
    (min_x <= max_x && min_y <= max_y) || return nothing
    ops = _fragment_ops(rt.view_state)
    zoff = _polygon_offset(rt.view_state, s1x, s1y, z1, s2x, s2y, z2,
                           s3x, s3y, z3)
    has_tex = tex !== nothing
    has_clip = !isempty(clipping_planes)
    has_fog = _has_render_fog(rt.view_state)
    has_alpha = (blend || alpha_test > 0.0) &&
                _needs_fragment_alpha(alpha_test, Float64(alpha), tex, alpha_map)
    needs_uv = has_tex || has_alpha
    @inbounds for py in min_y:max_y
        for px in min_x:max_x
            cx = px - 0.5; cy = py - 0.5
            b0 = edge_function(s2x, s2y, s3x, s3y, cx, cy) * inv_area
            b1 = edge_function(s3x, s3y, s1x, s1y, cx, cy) * inv_area
            b2 = edge_function(s1x, s1y, s2x, s2y, cx, cy) * inv_area
            (b0 >= 0 && b1 >= 0 && b2 >= 0) || continue
            stamp !== nothing && stamp[py, px] == stamp_id && continue
            z = b0 * z1 + b1 * z2 + b2 * z3
            (_inside_near_clip(z) && _inside_far_clip(z)) || continue
            z = _offset_depth(z, zoff)
            (!depth_test || _depth_passes(rt.depth, z, py, px, ops.depth_func)) || continue
            a0 = b0; a1 = b1; a2 = b2
            if has_clip || needs_uv || has_fog
                iw = b0*iw1 + b1*iw2 + b2*iw3
                a0 = b0*iw1/iw; a1 = b1*iw2/iw; a2 = b2*iw3/iw
                if has_clip || has_fog
                    wp = Vec3(a0*wp1.x + a1*wp2.x + a2*wp3.x,
                              a0*wp1.y + a1*wp2.y + a2*wp3.y,
                              a0*wp1.z + a1*wp2.z + a2*wp3.z)
                    has_clip && !_clip_keep(clipping_planes, wp) && continue
                end
            end
            u = a0*u1 + a1*u2 + a2*u3
            v = a0*v1 + a1*v2 + a2*v3
            frag_alpha = alpha
            col = tint
            if has_tex
                col = col * sample_texture_linear(tex, u, v)
            end
            if has_alpha
                frag_alpha = _fragment_alpha(Float64(alpha), tex, alpha_map, u, v, u, v)
                frag_alpha >= alpha_test || continue
            end
            col = clamp_color(col)
            has_fog && (col = _render_fog_color(rt.view_state,col,wp))
            col = _fragment_color(ops, col, px, py, H)
            depth_write && (rt.depth[py, px] = z)
            blend || (frag_alpha = 1.0)
            if !ops.color_write
            elseif !_default_blending(blending)
                _blend_pixel_general!(rt, py, px, col.r, col.g, col.b, frag_alpha, blending)
            elseif frag_alpha >= 1.0
                rt.color[py, px, 1] = col.r; rt.color[py, px, 2] = col.g; rt.color[py, px, 3] = col.b
            elseif frag_alpha > 0.0
                ia = 1.0 - frag_alpha
                rt.color[py, px, 1] = col.r * frag_alpha + rt.color[py, px, 1] * ia
                rt.color[py, px, 2] = col.g * frag_alpha + rt.color[py, px, 2] * ia
                rt.color[py, px, 3] = col.b * frag_alpha + rt.color[py, px, 3] * ia
            end
            stamp !== nothing && (stamp[py, px] = stamp_id)
        end
    end
    return nothing
end

function _draw_sprite_object!(rt::RenderTarget, obj::Sprite, world::Mat4,
                              camera::AbstractCamera, view::Mat4, vp::Mat4,
                              W::Int, H::Int, clipping_planes, xlo::Int, xhi::Int,
                              ylo::Int, yhi::Int,
                              cache::Union{Nothing,RenderCache},
                              state::_SpriteRenderState)
    mat = obj.material
    if mat isa SpriteMaterial
        return _draw_sprite_object_material!(rt, obj, mat::SpriteMaterial,
                                             world, camera, view, vp, W, H,
                                             clipping_planes, xlo, xhi, ylo, yhi,
                                             cache, state)
    end
    return _draw_sprite_object_material!(rt, obj, mat, world, camera, view, vp,
                                         W, H, clipping_planes, xlo, xhi, ylo,
                                         yhi, cache, state)
end

function _draw_sprite_object_material!(rt::RenderTarget, obj::Sprite, mat,
                                       world::Mat4,
                                       camera::AbstractCamera, view::Mat4,
                                       vp::Mat4, W::Int, H::Int, clipping_planes,
                                       xlo::Int, xhi::Int, ylo::Int, yhi::Int,
                                       cache::Union{Nothing,RenderCache},
                                       state::_SpriteRenderState)
    _validate_sprite_center(obj, "Sprite render")
    _validate_material_parameters(mat)
    rt = _material_fog_target(rt, mat)
    state.stamp_id += 1
    stamp_id = state.stamp_id
    tint = _material_field(mat, :color)
    tint === nothing && (tint = Color3(1.0, 1.0, 1.0))
    alpha = clamp(Float64(material_opacity(mat)), 0.0, 1.0)
    blend = _primitive_transparent(mat)
    blending = _blend_state(mat)
    tex = _material_field(mat, :map)
    alpha_test = material_alpha_test(mat)
    alpha_map = _material_field(mat, :alpha_map)
    depth_test = material_depth_test(mat)
    depth_write = material_depth_write(mat)
    corners = _sprite_quad_corners(obj,mat,camera,world,view)
    (s0x, s0y, z0, iw0, wp0, ok0) = _sprite_corner(corners[1], vp, W, H, rt.view_state)
    (s1x, s1y, z1, iw1, wp1, ok1) = _sprite_corner(corners[2], vp, W, H, rt.view_state)
    (s2x, s2y, z2, iw2, wp2, ok2) = _sprite_corner(corners[3], vp, W, H, rt.view_state)
    (s3x, s3y, z3, iw3, wp3, ok3) = _sprite_corner(corners[4], vp, W, H, rt.view_state)
    (ok0 && ok1 && ok2 && ok3) || return nothing
    stamp = state.stamp
    if stamp === nothing
        stamp = cache === nothing ? zeros(Int, H, W) : _render_cache_stamp!(cache, H, W)
        state.stamp = stamp
    end
    stamp_matrix = stamp::Matrix{Int}
    if tex isa Texture && alpha_map === nothing
        _draw_sprite_triangles!(rt, s0x, s0y, z0, iw0, wp0,
                                s1x, s1y, z1, iw1, wp1,
                                s2x, s2y, z2, iw2, wp2,
                                s3x, s3y, z3, iw3, wp3,
                                tint, tex, nothing, clipping_planes,
                                xlo, xhi, ylo, yhi, depth_test, depth_write,
                                alpha, alpha_test, stamp_matrix, stamp_id, blend,
                                blending)
    elseif tex === nothing && alpha_map isa Texture
        _draw_sprite_triangles!(rt, s0x, s0y, z0, iw0, wp0,
                                s1x, s1y, z1, iw1, wp1,
                                s2x, s2y, z2, iw2, wp2,
                                s3x, s3y, z3, iw3, wp3,
                                tint, nothing, alpha_map, clipping_planes,
                                xlo, xhi, ylo, yhi, depth_test, depth_write,
                                alpha, alpha_test, stamp_matrix, stamp_id, blend,
                                blending)
    elseif tex isa Texture && alpha_map isa Texture
        _draw_sprite_triangles!(rt, s0x, s0y, z0, iw0, wp0,
                                s1x, s1y, z1, iw1, wp1,
                                s2x, s2y, z2, iw2, wp2,
                                s3x, s3y, z3, iw3, wp3,
                                tint, tex, alpha_map, clipping_planes,
                                xlo, xhi, ylo, yhi, depth_test, depth_write,
                                alpha, alpha_test, stamp_matrix, stamp_id, blend,
                                blending)
    elseif tex === nothing && alpha_map === nothing
        _draw_sprite_triangles!(rt, s0x, s0y, z0, iw0, wp0,
                                s1x, s1y, z1, iw1, wp1,
                                s2x, s2y, z2, iw2, wp2,
                                s3x, s3y, z3, iw3, wp3,
                                tint, nothing, nothing, clipping_planes,
                                xlo, xhi, ylo, yhi, depth_test, depth_write,
                                alpha, alpha_test, stamp_matrix, stamp_id, blend,
                                blending)
    else
        _draw_sprite_triangles!(rt, s0x, s0y, z0, iw0, wp0,
                                s1x, s1y, z1, iw1, wp1,
                                s2x, s2y, z2, iw2, wp2,
                                s3x, s3y, z3, iw3, wp3,
                                tint, tex, alpha_map, clipping_planes,
                                xlo, xhi, ylo, yhi, depth_test, depth_write,
                                alpha, alpha_test, stamp_matrix, stamp_id, blend,
                                blending)
    end
    return nothing
end

@inline function _draw_sprite_triangles!(rt::RenderTarget,
        s0x, s0y, z0, iw0, wp0::Vec3,
        s1x, s1y, z1, iw1, wp1::Vec3,
        s2x, s2y, z2, iw2, wp2::Vec3,
        s3x, s3y, z3, iw3, wp3::Vec3,
        tint::Color3, tex, alpha_map, clipping_planes,
        xlo::Int, xhi::Int, ylo::Int, yhi::Int,
        depth_test::Bool, depth_write::Bool,
        alpha::Float64, alpha_test::Float64,
        stamp::Matrix{Int}, stamp_id::Int, blend::Bool,
        blending::_BlendState=_DEFAULT_BLEND_STATE)
    # Triangle (0,1,2): UVs (0,0),(1,0),(1,1).
    _rasterize_sprite_tri!(rt,
        s0x, s0y, z0, iw0, 0.0, 0.0, wp0,
        s1x, s1y, z1, iw1, 1.0, 0.0, wp1,
        s2x, s2y, z2, iw2, 1.0, 1.0, wp2,
        tint, tex, clipping_planes, xlo, xhi, ylo, yhi, depth_test, depth_write,
        alpha, alpha_test, alpha_map, stamp, stamp_id, blend, blending)
    # Triangle (0,2,3): UVs (0,0),(1,1),(0,1).
    _rasterize_sprite_tri!(rt,
        s0x, s0y, z0, iw0, 0.0, 0.0, wp0,
        s2x, s2y, z2, iw2, 1.0, 1.0, wp2,
        s3x, s3y, z3, iw3, 0.0, 1.0, wp3,
        tint, tex, clipping_planes, xlo, xhi, ylo, yhi, depth_test, depth_write,
        alpha, alpha_test, alpha_map, stamp, stamp_id, blend, blending)
    return nothing
end

@inline _sprite_subtree_may_draw(obj::AbstractObject3D) =
    is_visible(obj) && (_object_has_children(obj) || obj isa Sprite)

function _sprite_subtree_has_drawable(obj::AbstractObject3D)
    is_visible(obj) || return false
    obj isa Sprite && return true
    for child in get_children(obj)
        _sprite_subtree_has_drawable(child) && return true
    end
    return false
end

function _render_sprites_visible_tree!(rt::RenderTarget, obj::AbstractObject3D,
                                       camera::AbstractCamera, view::Mat4, vp::Mat4,
                                       W::Int, H::Int, clipping_planes,
                                       parent_world::Mat4{Float64},
                                       xlo::Int, xhi::Int, ylo::Int, yhi::Int,
                                       cache::Union{Nothing,RenderCache},
                                       state::_SpriteRenderState)
    is_visible(obj) || return nothing
    world = parent_world * compute_local_matrix(obj)
    if obj isa Sprite
        _draw_sprite_object!(rt, obj, world, camera, view, vp, W, H,
                             clipping_planes, xlo, xhi, ylo, yhi,
                             cache, state)
    end
    _render_sprite_children!(rt, obj, camera, view, vp, W, H, clipping_planes,
                             world, xlo, xhi, ylo, yhi, cache, state)
    return nothing
end

function _render_sprites_visible_tree!(rt::RenderTarget, obj::Sprite,
                                       camera::AbstractCamera, view::Mat4, vp::Mat4,
                                       W::Int, H::Int, clipping_planes,
                                       parent_world::Mat4{Float64},
                                       xlo::Int, xhi::Int, ylo::Int, yhi::Int,
                                       cache::Union{Nothing,RenderCache},
                                       state::_SpriteRenderState)
    is_visible(obj) || return nothing
    world = parent_world * compute_local_matrix(obj)
    if _object_matches_layer_mask(obj, _object_layer_mask(camera))
    _draw_sprite_object!(rt, obj, world, camera, view, vp, W, H,
                         clipping_planes, xlo, xhi, ylo, yhi, cache, state)
    end
    _render_sprite_children!(rt, obj, camera, view, vp, W, H, clipping_planes,
                             world, xlo, xhi, ylo, yhi, cache, state)
    return nothing
end

function _render_sprite_children!(rt::RenderTarget, obj::AbstractObject3D,
                                  camera::AbstractCamera, view::Mat4, vp::Mat4,
                                  W::Int, H::Int, clipping_planes,
                                  parent_world::Mat4{Float64},
                                  xlo::Int, xhi::Int, ylo::Int, yhi::Int,
                                  cache::Union{Nothing,RenderCache},
                                  state::_SpriteRenderState)
    for child in get_children(obj)
        _sprite_subtree_may_draw(child) || continue
        if child isa Sprite
            _render_sprites_visible_tree!(rt, child::Sprite, camera, view, vp,
                                          W, H, clipping_planes,
                                          parent_world,
                                          xlo, xhi, ylo, yhi,
                                          cache, state)
        else
            _render_sprites_visible_tree!(rt, child, camera, view, vp,
                                          W, H, clipping_planes,
                                          parent_world,
                                          xlo, xhi, ylo, yhi,
                                          cache, state)
        end
    end
    return nothing
end

"""
    render_sprites!(rt, scene, camera; clipping_planes=Plane[])

Rasterize every visible [`Sprite`](@ref) under `scene` as a camera-facing
billboard. Each sprite is a unit quad oriented by [`sprite_world_matrix`](@ref)
so it squarely faces the camera, shifted by `Sprite.center`, scaled by the
sprite's scale, projected, and drawn depth-tested. `SpriteMaterial.rotation` is
applied in the billboard plane, and `SpriteMaterial.size_attenuation=false`
keeps approximate screen size under perspective projection. Orthographic size
is independent of depth with either attenuation setting. The sprite
material's `map` texture (if any) is sampled per pixel and modulated by its
`color` tint; `alpha_map`, map alpha, and `alpha_test` mask the same fragments
as other CPU-rasterized materials. Without a map the flat tint colour is used.
"""
function render_sprites!(rt::RenderTarget, scene::AbstractObject3D, camera::AbstractCamera;
                         clipping_planes=_NO_PLANES,
                         xlo::Int=1, xhi::Int=rt.width,
                         ylo::Int=1, yhi::Int=rt.height,
                         cache::Union{Nothing,RenderCache}=nothing,
                         assume_drawable::Bool=false, logarithmic_depth::Bool=false)
    _update_scene_lods!(scene, camera)
    (assume_drawable || _sprite_subtree_has_drawable(scene)) || return rt
    view = view_matrix(camera)
    original_target = rt
    rt = _with_render_state(rt, _scene_render_fog(scene), view,
                            _camera_log_depth_factor(camera, logarithmic_depth))
    vp = projection_matrix(camera) * view
    W, H = rt.width, rt.height
    state = cache === nothing ? _SpriteRenderState(nothing, 0) : cache.sprite_state
    state.stamp = nothing
    state.stamp_id = 0
    _render_sprites_visible_tree!(rt, scene, camera, view, vp, W, H, clipping_planes,
                                  _render_parent_world(scene),
                                  xlo, xhi, ylo, yhi, cache, state)
    return original_target
end

@inline _point_material_color(material, ::Color3) =
    hasfield(typeof(material), :color) ? getfield(material, :color) : Color3(1.0,1.0,1.0)
@inline _point_material_color(material::LineBasicMaterial, vc::Color3) =
    _is_identity_vertex_color(vc) ? material.color : _modulate(material.color, vc)
@inline _point_material_color(material::LineDashedMaterial, vc::Color3) =
    _is_identity_vertex_color(vc) ? material.color : _modulate(material.color, vc)
@inline _point_material_color(material::PointsMaterial, vc::Color3) =
    _is_identity_vertex_color(vc) ? material.color : _modulate(material.color, vc)
@inline _point_material_color(material::MeshBasicMaterial, vc::Color3) =
    _is_identity_vertex_color(vc) ? material.color : _modulate(material.color, vc)
@inline _point_material_color(material::MeshLambertMaterial, vc::Color3) =
    _is_identity_vertex_color(vc) ? material.color : _modulate(material.color, vc)
@inline _point_material_color(material::MeshPhongMaterial, vc::Color3) =
    _is_identity_vertex_color(vc) ? material.color : _modulate(material.color, vc)
@inline _point_material_color(material::MeshStandardMaterial, vc::Color3) =
    _is_identity_vertex_color(vc) ? material.color : _modulate(material.color, vc)
@inline _point_material_color(material::MeshPhysicalMaterial, vc::Color3) =
    _is_identity_vertex_color(vc) ? material.color : _modulate(material.color, vc)

@inline function _point_pixel_range(center::Float64,half::Float64,low::Int,high::Int)
    left,right = center-half,center+half
    # Conservative candidates avoid losing a covered pixel when adding .5
    # rounds a boundary onto an integer. Resolve edge ties using the sum error.
    first_pixel = floor(Int,clamp(left+0.5,Float64(low),Float64(high)+1.0))
    last_pixel = ceil(Int,clamp(right+0.5,Float64(low)-1.0,Float64(high)))
    if first_pixel<=last_pixel
        first_center = first_pixel-0.5
        if first_center<left || (first_center==left && _float_two_sum_error(center,-half,left)>0)
            first_pixel += 1
        end
        last_center = last_pixel-0.5
        if last_center>right || (last_center==right && _float_two_sum_error(center,half,right)<=0)
            last_pixel -= 1
        end
    end
    return first_pixel:last_pixel
end

function _draw_points_geometry!(rt::RenderTarget, geo, material, wm::Mat4,
                                camera::AbstractCamera, proj::Mat4, view::Mat4,
                                near, W::Int, H::Int, xlo::Int, xhi::Int,
                                ylo::Int, yhi::Int, morphed_positions,
                                instance_color::Color3,
                                color_attribute::C=_geometry_attribute_for_components(geo, :color, 3)) where {C}
    _validate_material_parameters(material)
    rt = _material_fog_target(rt, material)
    base_color = _point_material_color(material, instance_color)
    alpha = clamp(Float64(material_opacity(material)), 0.0, 1.0)
    blend = _primitive_transparent(material)
    blending = _blend_state(material)
    depth_test = material_depth_test(material)
    depth_write = material_depth_write(material)
    alpha_test = material_alpha_test(material)
    albedo_map = _material_field(material, :map)
    alpha_map = _material_field(material, :alpha_map)
    use_color_map = albedo_map isa Texture
    use_fragment_alpha = (blend || alpha_test > 0.0) &&
                         (_has_texture_alpha(albedo_map) || _has_alpha_map(alpha_map))
    base_size = hasfield(typeof(material), :size) ?
        _point_material_size(getfield(material, :size)) : 1.0
    size_attenuation = _material_field(material, :size_attenuation)
    size_attenuation === nothing && (size_attenuation = true)
    reference_depth = if camera isa PerspectiveCamera
        camera_position, camera_target, _ = _camera_world_pose(camera)
        max(norm(camera_position - camera_target), near)
    else
        1.0
    end
    clip_xlo,clip_xhi = max(xlo,1),min(xhi,W)
    clip_ylo,clip_yhi = max(ylo,1),min(yhi,H)
    (clip_xlo>clip_xhi || clip_ylo>clip_yhi) && return nothing
    for entry in _draw_entry_range(geo)
        vi = _draw_vertex_index(geo, entry)
        col = color_attribute === nothing ? base_color :
            _modulate(base_color, _primitive_vertex_color(color_attribute, vi))
        pv = mat4_transform_point(view, mat4_transform_point(wm, _geometry_vertex(geo, morphed_positions, vi)))
        pv.z <= -near || continue      # near-plane cull, matching the mesh path
        (px, py, pz, _, ok) = _project(proj, pv, W, H, rt.view_state)
        ok || continue
        effective_size = base_size
        if size_attenuation && camera isa PerspectiveCamera
            effective_size *= reference_depth / max(1e-6, -pv.z)
        end
        (isfinite(effective_size) && effective_size >= 0.0) ||
            throw(ArgumentError("point size must be finite and non-negative"))
        effective_size <= Float64(typemax(Int) ÷ 4) ||
            throw(ArgumentError("point size is too large"))
        diameter = max(effective_size,1.0)
        half_size = diameter/2
        (isfinite(px) && isfinite(py)) || continue
        # Pixel centers are (x-.5,y-.5). Clip the half-open square before
        # converting bounds to integers, retaining its full extent for UVs.
        columns = _point_pixel_range(px,half_size,clip_xlo,clip_xhi)
        rows = _point_pixel_range(py,half_size,clip_ylo,clip_yhi)
        for y in rows, x in columns
            u = clamp(0.5+(x-0.5-px)/diameter,0.0,1.0)
            v = clamp(0.5-(y-0.5-py)/diameter,0.0,1.0)
            frag_alpha = use_fragment_alpha ?
                _fragment_alpha(alpha, albedo_map, alpha_map, u, v, u, v) : alpha
            frag_alpha >= alpha_test || continue
            point_col = col
            if use_color_map
                tex_col = sample_texture_linear(albedo_map, u, v)
                point_col = Color3(col.r * tex_col.r, col.g * tex_col.g, col.b * tex_col.b)
            end
            point_col = _render_fog_color(rt.view_state,point_col,-pv.z)
            _put_pixel!(rt, x, y, pz, point_col, xlo, xhi, ylo, yhi,
                        depth_test, depth_write, blend ? frag_alpha : 1.0, blending)
        end
    end
    return nothing
end

@inline function _draw_points_geometry_from_material!(rt::RenderTarget, geo::BufferGeometry,
                                                      material, wm::Mat4,
                                                      camera::AbstractCamera, proj::Mat4,
                                                      view::Mat4, near, W::Int, H::Int,
                                                      xlo::Int, xhi::Int, ylo::Int,
                                                      yhi::Int, morphed_positions,
                                                      instance_color::Color3)
    if material isa PointsMaterial
        _draw_points_geometry!(rt, geo, material, wm, camera, proj, view, near,
                               W, H, xlo, xhi, ylo, yhi, morphed_positions,
                               instance_color)
    elseif material isa MeshBasicMaterial
        _draw_points_geometry!(rt, geo, material, wm, camera, proj, view, near,
                               W, H, xlo, xhi, ylo, yhi, morphed_positions,
                               instance_color)
    elseif material isa MeshLambertMaterial
        _draw_points_geometry!(rt, geo, material, wm, camera, proj, view, near,
                               W, H, xlo, xhi, ylo, yhi, morphed_positions,
                               instance_color)
    elseif material isa MeshPhongMaterial
        _draw_points_geometry!(rt, geo, material, wm, camera, proj, view, near,
                               W, H, xlo, xhi, ylo, yhi, morphed_positions,
                               instance_color)
    elseif material isa MeshStandardMaterial
        _draw_points_geometry!(rt, geo, material, wm, camera, proj, view, near,
                               W, H, xlo, xhi, ylo, yhi, morphed_positions,
                               instance_color)
    elseif material isa MeshPhysicalMaterial
        _draw_points_geometry!(rt, geo, material, wm, camera, proj, view, near,
                               W, H, xlo, xhi, ylo, yhi, morphed_positions,
                               instance_color)
    else
        _draw_points_geometry!(rt, geo, material::AbstractMaterial, wm, camera,
                               proj, view, near, W, H, xlo, xhi, ylo, yhi,
                               morphed_positions, instance_color)
    end
    return nothing
end

function _draw_points_object!(rt::RenderTarget, obj::PointsObject,
                              world::Mat4,
                              camera::AbstractCamera, proj::Mat4, view::Mat4,
                              near, W::Int, H::Int, xlo::Int, xhi::Int,
                              ylo::Int, yhi::Int,
                              morph_scratch::Union{Nothing,Vector{Vec3{Float64}}}=nothing)
    geo = _points_geometry(obj)
    _validate_indexed_geometry(geo, "render_points!")
    _draw_points_geometry_from_material!(
        rt, geo, obj.material, world, camera, proj, view, near,
        W, H, xlo, xhi, ylo, yhi,
        _object_morph_positions(obj, geo, morph_scratch),
        Color3(1.0,1.0,1.0))
    return nothing
end

function _draw_instanced_points_geometry!(rt::RenderTarget, geo, material,
                                          instance_matrices::Vector{Mat4{Float64}},
                                          instance_colors::Vector{Color3{Float64}},
                                          base::Mat4, camera::AbstractCamera,
                                          proj::Mat4, view::Mat4, near,
                                          W::Int, H::Int, xlo::Int, xhi::Int,
                                          ylo::Int, yhi::Int)
    @inbounds for instance_index in eachindex(instance_matrices)
        _draw_points_geometry!(rt, geo, material, base * instance_matrices[instance_index],
                               camera, proj, view, near, W, H, xlo, xhi, ylo, yhi,
                               nothing, instance_colors[instance_index])
    end
    return nothing
end

function _draw_instanced_points!(rt::RenderTarget, obj::InstancedMesh,
                                 base::Mat4,
                                 camera::AbstractCamera, proj::Mat4, view::Mat4,
                                 near, W::Int, H::Int, xlo::Int, xhi::Int,
                                 ylo::Int, yhi::Int)
    _validate_instanced_mesh(obj, "render_points!")
    geo = _instanced_geometry(obj)
    _validate_indexed_geometry(geo, "render_points!")
    _draw_instanced_points_geometry!(rt, geo, _instanced_material(obj),
                                     obj.instance_matrices, obj.instance_colors,
                                     base, camera, proj, view,
                                     near, W, H, xlo, xhi, ylo, yhi)
    return nothing
end

@inline _point_subtree_may_draw(obj::AbstractObject3D) =
    is_visible(obj) && (_object_has_children(obj) || obj isa PointsObject ||
                        (obj isa InstancedMesh && _instanced_point_drawable(obj)))

function _point_subtree_has_drawable(obj::AbstractObject3D)
    is_visible(obj) || return false
    (obj isa PointsObject || (obj isa InstancedMesh && _instanced_point_drawable(obj))) &&
        return true
    for child in get_children(obj)
        _point_subtree_has_drawable(child) && return true
    end
    return false
end

function _render_points_visible_tree!(rt::RenderTarget, obj::AbstractObject3D,
                                      camera::AbstractCamera, proj::Mat4, view::Mat4,
                                      near, W::Int, H::Int,
                                      parent_world::Mat4{Float64},
                                      xlo::Int, xhi::Int, ylo::Int, yhi::Int,
                                      morph_scratch::Union{Nothing,Vector{Vec3{Float64}}})
    is_visible(obj) || return nothing
    world = parent_world * compute_local_matrix(obj)
    if obj isa PointsObject && _object_matches_layer_mask(obj, _object_layer_mask(camera))
        _draw_points_object!(rt, obj, world, camera, proj, view, near, W, H, xlo, xhi,
                             ylo, yhi, morph_scratch)
    elseif obj isa InstancedMesh && _instanced_point_drawable(obj) &&
           _object_matches_layer_mask(obj, _object_layer_mask(camera))
        _draw_instanced_points!(rt, obj, world, camera, proj, view, near, W, H, xlo, xhi, ylo, yhi)
    end
    for child in get_children(obj)
        _point_subtree_may_draw(child) || continue
        # Keep drawable children type-narrowed; abstract recursive calls allocate
        # in scenes with many primitive objects.
        if child isa PointsObject || child isa InstancedMesh
            _render_points_visible_tree!(rt, child, camera, proj, view, near, W, H,
                                         world,
                                         xlo, xhi, ylo, yhi, morph_scratch)
        else
            _render_points_visible_tree!(rt, child, camera, proj, view, near, W, H,
                                         world,
                                         xlo, xhi, ylo, yhi, morph_scratch)
        end
    end
    return nothing
end

"""Rasterize point objects and point instances as square sprites.
Material size is measured in render-target pixels, with a one-pixel minimum
after perspective depth attenuation. Textures and alpha maps can mask the square.
"""
function render_points!(rt::RenderTarget, scene::AbstractObject3D, camera::AbstractCamera;
                        xlo::Int=1, xhi::Int=rt.width,
                        ylo::Int=1, yhi::Int=rt.height,
                        cache::Union{Nothing,RenderCache}=nothing,
                        assume_drawable::Bool=false, logarithmic_depth::Bool=false)
    _update_scene_lods!(scene, camera)
    (assume_drawable || _point_subtree_has_drawable(scene)) || return rt
    proj = projection_matrix(camera)
    view = view_matrix(camera)
    original_target = rt
    rt = _with_render_state(rt, _scene_render_fog(scene), view,
                            _camera_log_depth_factor(camera, logarithmic_depth))
    near = _camera_near(camera)
    W, H = rt.width, rt.height

    _render_points_visible_tree!(rt, scene, camera, proj, view, near, W, H,
                                 _render_parent_world(scene),
                                 xlo, xhi, ylo, yhi,
                                 cache === nothing ? nothing : cache.morph_positions)
    return original_target
end

# ========================== EffectComposer (post-processing) ==========================

mutable struct EffectComposer
    passes::Vector{Function}     # each maps an H×W×3 image to an H×W×3 image
end
EffectComposer() = EffectComposer(Function[])
add_pass!(c::EffectComposer, f::Function) = (push!(c.passes, f); c)

@noinline function _throw_effect_pass_output(index::Int, dimensions::Bool)
    if dimensions
        throw(ArgumentError(
            "EffectComposer pass $index output dimensions must match its input"))
    end
    throw(ArgumentError("EffectComposer pass $index must return an H×W×3 array"))
end

"""Run the image through every pass in order."""
function compose(c::EffectComposer, img::AbstractArray)
    height, width = _rgb_image_size(img, "EffectComposer")
    out = img
    for (index, pass) in pairs(c.passes)
        result = pass(out)
        result isa AbstractArray && ndims(result) == 3 &&
            size(result, 3) == 3 ||
            _throw_effect_pass_output(index, false)
        size(result, 1) == height && size(result, 2) == width ||
            _throw_effect_pass_output(index, true)
        out = result
    end
    return out
end

# Built-in passes.
function grayscale_pass(img::AbstractArray)
    H, W = _rgb_image_size(img, "grayscale_pass")
    out = Array{Float64}(undef, H, W, 3)
    @inbounds for j in 1:W, i in 1:H
        g = 0.299*img[i,j,1] + 0.587*img[i,j,2] + 0.114*img[i,j,3]
        out[i,j,1] = g; out[i,j,2] = g; out[i,j,3] = g
    end
    return out
end
reinhard_pass(img) = tone_map_reinhard(img)
aces_pass(img) = tone_map_aces(img)
srgb_pass(img) = srgb_encode(img)

# --------------------------------------------------------------------------
# Additional post-processing passes.
#
# Convention: every pass consumed by [`EffectComposer`] is a `Function` that maps
# an H×W×3 colour image to an H×W×3 image (see `compose`). The colour-only passes
# below (`bloom_pass`, `fxaa_pass`) match the built-ins exactly; they are factory
# functions that read keyword parameters and return such a mapping. The passes
# that need scene depth (`outline_pass`, `ssao_pass`, `bokeh_pass`) capture a
# depth buffer (the `H×W` `RenderTarget.depth`, smaller = nearer, `Inf` =
# background) and likewise return an `img -> img` mapping, so they slot into the
# composer identically. No G-buffer normal channel exists, so the SSAO pass
# reconstructs view-space normals from the depth gradient (documented below).
# --------------------------------------------------------------------------

# Rec.601 luma of an RGB pixel at (i,j) — shared by several passes.
@inline _luma(img, i, j) = @inbounds 0.299*img[i,j,1] + 0.587*img[i,j,2] + 0.114*img[i,j,3]

function _rgb_image_size(img::AbstractArray, label::AbstractString)
    (ndims(img) == 3 && size(img, 3) == 3) ||
        throw(ArgumentError("$label expects an H×W×3 image"))
    H, W = size(img, 1), size(img, 2)
    (H > 0 && W > 0) || throw(ArgumentError("$label image dimensions must be positive"))
    return H, W
end

function _check_depth_size(depth::AbstractMatrix, H::Int, W::Int, label::AbstractString)
    size(depth) == (H, W) || throw(ArgumentError("$label depth dimensions must match image"))
    return nothing
end

function _postfx_finite_float(value, label::AbstractString)
    value isa Bool && throw(ArgumentError("$label must be finite"))
    result = try
        Float64(value)
    catch
        throw(ArgumentError("$label must be finite"))
    end
    isfinite(result) || throw(ArgumentError("$label must be finite"))
    return result
end

# Build a 1-D Gaussian kernel of the given integer radius (σ = radius/2, clamped),
# normalized to sum 1. Returned as an OffsetVector-free plain Vector indexed 1..2r+1
# (centre at r+1).
function _gaussian_kernel(radius::Integer)
    radius isa Bool &&
        throw(ArgumentError("Gaussian blur radius must be an integer"))
    radius <= (typemax(Int) - 1) ÷ 2 ||
        throw(ArgumentError("Gaussian blur radius is too large"))
    r = radius <= 0 ? 0 : Int(radius)
    σ = max(r / 2, 1e-3)
    k = Vector{Float64}(undef, 2r + 1)
    s = 0.0
    @inbounds for t in -r:r
        w = exp(-(t*t) / (2σ*σ)); k[t + r + 1] = w; s += w
    end
    inv = 1.0 / s
    @inbounds for t in eachindex(k); k[t] *= inv; end
    return k
end

"""
    bloom_pass(; threshold=0.8, intensity=0.6, radius=2)

Bloom post-process. Extracts a bright-pass image (pixels whose Rec.601 luma
exceeds `threshold`, keeping their colour), blurs it with a separable Gaussian of
the given pixel `radius`, and adds the blurred glow back to the original image
scaled by `intensity`. Returns a new H×W×3 image; the input is not mutated. The
returned closure matches the [`EffectComposer`] pass convention (`img -> img`).
"""
function bloom_pass(; threshold::Real=0.8, intensity::Real=0.6,
                    radius::Integer=2)
    thr = _postfx_finite_float(threshold, "bloom_pass threshold")
    inten = _postfx_finite_float(intensity, "bloom_pass intensity")
    radius isa Bool &&
        throw(ArgumentError("bloom_pass radius must be an integer"))
    radius <= (typemax(Int) - 1) ÷ 2 ||
        throw(ArgumentError("Gaussian blur radius is too large"))
    rad = radius <= 0 ? 0 : Int(radius)
    return function (img::AbstractArray)
        H, W = _rgb_image_size(img, "bloom_pass")
        if rad == 0
            out = Array{Float64}(undef, H, W, 3)
            @inbounds for j in 1:W, i in 1:H
                scale = _luma(img, i, j) > thr ? inten : 0.0
                out[i,j,1] = img[i,j,1] + scale * img[i,j,1]
                out[i,j,2] = img[i,j,2] + scale * img[i,j,2]
                out[i,j,3] = img[i,j,3] + scale * img[i,j,3]
            end
            return out
        end
        k = _gaussian_kernel(rad)
        tmp = Array{Float64}(undef, H, W, 3)
        out = Array{Float64}(undef, H, W, 3)
        @inbounds for j in 1:W, i in 1:H
            acc1 = 0.0
            acc2 = 0.0
            acc3 = 0.0
            for t in -rad:rad
                jj = clamp(j + t, 1, W)
                if _luma(img, i, jj) > thr
                    w = k[t + rad + 1]
                    acc1 += w * img[i, jj, 1]
                    acc2 += w * img[i, jj, 2]
                    acc3 += w * img[i, jj, 3]
                end
            end
            tmp[i, j, 1] = acc1
            tmp[i, j, 2] = acc2
            tmp[i, j, 3] = acc3
        end
        @inbounds for j in 1:W, i in 1:H
            acc1 = 0.0
            acc2 = 0.0
            acc3 = 0.0
            for t in -rad:rad
                ii = clamp(i + t, 1, H)
                w = k[t + rad + 1]
                acc1 += w * tmp[ii, j, 1]
                acc2 += w * tmp[ii, j, 2]
                acc3 += w * tmp[ii, j, 3]
            end
            out[i, j, 1] = img[i, j, 1] + inten * acc1
            out[i, j, 2] = img[i, j, 2] + inten * acc2
            out[i, j, 3] = img[i, j, 3] + inten * acc3
        end
        return out
    end
end

"""
    fxaa_pass()

Compact luma-based anti-aliasing (FXAA-style). For each pixel the Rec.601 luma of
the 4-neighbourhood is measured; where the local luma contrast (max − min)
exceeds an internal threshold, the pixel is blended toward its neighbours along
the dominant edge direction (horizontal or vertical, whichever has the larger
gradient). Colour-only: the depth buffer is not used. Returns a new H×W×3 image.
The returned closure matches the [`EffectComposer`] pass convention.
"""
function fxaa_pass()
    # Edge thresholds follow the original FXAA quality presets (relative + absolute).
    EDGE_MIN = 0.0312     # absolute luma floor below which no AA is applied
    EDGE_REL = 0.125      # contrast must exceed this fraction of the local max luma
    return function (img::AbstractArray)
        H, W = _rgb_image_size(img, "fxaa_pass")
        out = Float64.(img)
        @inbounds for j in 2:W-1, i in 2:H-1
            lC = _luma(img, i, j)
            lN = _luma(img, i-1, j); lS = _luma(img, i+1, j)
            lW = _luma(img, i, j-1); lE = _luma(img, i, j+1)
            lmax = max(lC, lN, lS, lW, lE)
            lmin = min(lC, lN, lS, lW, lE)
            contrast = lmax - lmin
            (contrast < max(EDGE_MIN, EDGE_REL*lmax)) && continue
            # Dominant edge direction: vertical gradient vs horizontal gradient.
            gv = abs(lN - lS); gh = abs(lW - lE)
            if gv >= gh
                # Edge is horizontal-ish → blend vertically (with N and S).
                for c in 1:3
                    out[i,j,c] = 0.5*img[i,j,c] + 0.25*img[i-1,j,c] + 0.25*img[i+1,j,c]
                end
            else
                # Edge is vertical-ish → blend horizontally (with W and E).
                for c in 1:3
                    out[i,j,c] = 0.5*img[i,j,c] + 0.25*img[i,j-1,c] + 0.25*img[i,j+1,c]
                end
            end
        end
        return out
    end
end

"""
    outline_pass(depth; threshold=0.1, color=Color3(0,0,0))

Edge outlining from the depth buffer. A Sobel gradient magnitude is computed on
the supplied `depth` matrix (the `H×W` `RenderTarget.depth`; smaller = nearer,
`Inf` = background). Wherever the normalized depth-gradient magnitude exceeds
`threshold`, the output pixel is set to `color`; elsewhere the original colour is
kept. Background/foreground silhouettes (finite↔`Inf` transitions) always count
as edges. Returns a new H×W×3 image. The returned closure matches the
[`EffectComposer`] pass convention; the depth buffer is captured here because the
composer only forwards the colour image.

The depth matrix is captured at construction time, so the returned pass can be
applied to any colour image of the matching size.
"""
function outline_pass(depth::AbstractMatrix; threshold::Real=0.1, color::Color3=Color3(0.0,0.0,0.0))
    thr = _postfx_finite_float(threshold, "outline_pass threshold")
    oc = (
        _postfx_finite_float(color.r, "outline_pass color.r"),
        _postfx_finite_float(color.g, "outline_pass color.g"),
        _postfx_finite_float(color.b, "outline_pass color.b"),
    )
    # Map a raw depth to a bounded finite value so Sobel differences are well
    # defined at silhouettes: Inf (background) → a large sentinel beyond any face.
    @inline function dval(d, value_scale)
        (isfinite(d) ? Float64(d) : 1.0e9) * value_scale
    end
    return function (img::AbstractArray)
        H, W = _rgb_image_size(img, "outline_pass")
        _check_depth_size(depth, H, W, "outline_pass")
        out = Float64.(img)
        (H >= 3 && W >= 3) || return out
        # Normalize the gradient by the finite depth range so `threshold` is scale-free.
        dmin = Inf; dmax = -Inf
        @inbounds for j in 1:W, i in 1:H
            d = depth[i,j]
            if isfinite(d)
                d < dmin && (dmin = d); d > dmax && (dmax = d)
            end
        end
        span = (isfinite(dmin) && dmax > dmin) ? (dmax - dmin) : 1.0
        value_scale = 1.0
        if isinf(span)
            endpoint_scale = max(abs(dmin), abs(dmax))
            value_scale = 1.0 / endpoint_scale
            span = dmax * value_scale - dmin * value_scale
        end
        invspan = 1.0 / span
        @inbounds for j in 2:W-1, i in 2:H-1
            d11 = dval(depth[i-1,j-1], value_scale)
            d12 = dval(depth[i-1,j], value_scale)
            d13 = dval(depth[i-1,j+1], value_scale)
            d21 = dval(depth[i  ,j-1], value_scale)
            d23 = dval(depth[i  ,j+1], value_scale)
            d31 = dval(depth[i+1,j-1], value_scale)
            d32 = dval(depth[i+1,j], value_scale)
            d33 = dval(depth[i+1,j+1], value_scale)
            gx = (d13 - d11) + 2 * (d23 - d21) + (d33 - d31)
            gy = (d31 - d11) + 2 * (d32 - d12) + (d33 - d13)
            mag = hypot(gx, gy) * 0.25 * invspan
            if mag > thr
                out[i,j,1] = oc[1]; out[i,j,2] = oc[2]; out[i,j,3] = oc[3]
            end
        end
        return out
    end
end

@inline function _postfx_depth_normal(dc::Float64, dx::Float64, dy::Float64)
    nx, ny = dc - dx, dc - dy
    if isfinite(nx) && isfinite(ny)
        n = normalize(Vec3(nx, ny, 1.0))
        return n.x, n.y, n.z
    end

    # Opposite finite depths can have an unrepresentable direct difference.
    # Scale the endpoints first; this preserves the normal direction.
    scale = max(max(abs(dc), abs(dx)), max(abs(dy), 1.0))
    n = normalize(Vec3(
        dc / scale - dx / scale,
        dc / scale - dy / scale,
        1.0 / scale,
    ))
    return n.x, n.y, n.z
end

const _POSTFX_MAX_SSAO_SAMPLES = 4096

"""
    ssao_pass(depth; radius=1.0, intensity=1.0, samples=8)

Screen-space ambient occlusion derived from the depth buffer alone (no G-buffer
normal channel exists in this rasterizer). For each foreground pixel the
view-space normal is reconstructed from the local depth gradient (finite
differences of `depth`, treated as a height field), then `samples` neighbours are
probed on the image-plane circle of the given pixel `radius`. A neighbour
contributes occlusion when it is nearer than the centre by more than a small bias
and lies in front of the reconstructed surface plane (its depth delta projects
onto the normal). The accumulated occlusion darkens the pixel by up to
`intensity`. Background pixels (`Inf` depth) are left unchanged. Returns a new
H×W×3 image. The returned closure matches the [`EffectComposer`] pass convention;
the depth buffer is captured here because the composer only forwards colour.
"""
function ssao_pass(depth::AbstractMatrix; radius::Real=1.0,
                   intensity::Real=1.0, samples::Integer=8)
    # Bound the radius to a finite sane range so round(Int, rad*…) below can't
    # overflow on a NaN/Inf/huge radius (1e6 px exceeds any real SSAO kernel).
    r0 = Float64(radius)
    rad = isnan(r0) ? 1e-3 : clamp(r0, 1e-3, 1e6)
    inten = clamp(
        _postfx_finite_float(intensity, "ssao_pass intensity"), 0.0, 1.0)
    samples isa Bool &&
        throw(ArgumentError("ssao_pass samples must be an integer"))
    ns = samples <= 1 ? 1 :
         (samples >= _POSTFX_MAX_SSAO_SAMPLES ?
          _POSTFX_MAX_SSAO_SAMPLES : Int(samples))
    bias = 1e-4
    # Precompute fixed hemisphere sample offsets on the image-plane circle (in
    # pixels), distributed by angle with mild radial jitter for coverage. Fixed
    # (deterministic) so the pass is reproducible.
    offs = Vector{NTuple{2,Float64}}(undef, ns)
    @inbounds for s in 1:ns
        θ = 2π * (s - 1) / ns
        rr = rad * (0.4 + 0.6 * (s / ns))      # spread samples over the radius
        offs[s] = (rr*cos(θ), rr*sin(θ))
    end
    return function (img::AbstractArray)
        H, W = _rgb_image_size(img, "ssao_pass")
        _check_depth_size(depth, H, W, "ssao_pass")
        out = Float64.(img)
        (H >= 3 && W >= 3) || return out
        @inline df(i, j) = (d = depth[clamp(i,1,H), clamp(j,1,W)]; isfinite(d) ? Float64(d) : NaN)
        @inbounds for j in 2:W-1, i in 2:H-1
            dC = depth[i,j]
            isfinite(dC) || continue
            dc = Float64(dC)
            # Reconstruct a view-space normal from the depth height field. The
            # surface (x=col, y=row, z=depth) has tangents (1,0,dz/dx),(0,1,dz/dy);
            # their cross product gives (-dz/dx, -dz/dy, 1) (smaller depth = nearer).
            dx = df(i, j+1); isnan(dx) && (dx = dc)
            dy = df(i+1, j); isnan(dy) && (dy = dc)
            nx, ny, nz = _postfx_depth_normal(dc, dx, dy)
            occ = 0.0
            cnt = 0
            for s in 1:ns
                (ox, oy) = offs[s]
                si = i + round(Int, oy); sj = j + round(Int, ox)
                dN = df(si, sj)
                isnan(dN) && continue          # background neighbour: no occlusion
                cnt += 1
                Δ = dc - dN                    # >0 when neighbour is nearer (occluder)
                isfinite(Δ) || continue         # infinite gap has zero range weight
                if Δ > bias
                    # Project the (image-plane offset, depth delta) onto the normal:
                    # only count occluders sitting above the surface plane. Uses the
                    # rounded offsets actually sampled so flat tilted surfaces
                    # (dN = dc + dzx*oxr + dzy*oyr) contribute exactly zero.
                    oxr = sj - j; oyr = si - i
                    proj = nz*Δ - (nx*oxr + ny*oyr)
                    if proj > bias
                        # Range check: distant depth gaps shouldn't over-darken.
                        rcheck = rad / (rad + Δ)
                        occ += rcheck
                    end
                end
            end
            cnt == 0 && continue
            ao = 1.0 - inten * (occ / cnt)
            ao = clamp(ao, 0.0, 1.0)
            out[i,j,1] = img[i,j,1]*ao; out[i,j,2] = img[i,j,2]*ao; out[i,j,3] = img[i,j,3]*ao
        end
        return out
    end
end

"""
    bokeh_pass(depth; focus_depth, aperture=0.02)
    bokeh_pass(; focus_depth, aperture=0.02, depth)

Depth-of-field (bokeh) blur driven by the depth buffer. Each pixel's circle of
confusion radius is `|depth - focus_depth| * aperture` (in pixels, rounded and
capped), so geometry near `focus_depth` stays sharp while out-of-focus regions
are box-blurred over their circle of confusion. Background pixels (`Inf` depth)
are treated as maximally defocused at the cap. Returns a new H×W×3 image. The
returned closure matches the [`EffectComposer`] pass convention; the depth buffer
is captured here because the composer only forwards the colour image.

`focus_depth` is required (the in-focus depth plane, in the same units as the
depth buffer). This is a scatter-as-gather approximation: each output pixel
averages a disc sized by its own circle of confusion. It does not model true lens
occlusion or partial-occlusion bleeding, which a CPU gather DoF cannot represent
exactly.
"""
function bokeh_pass(; focus_depth::Real, aperture::Real=0.02, depth::AbstractMatrix)
    fd = _postfx_finite_float(focus_depth, "bokeh_pass focus_depth")
    ap = max(_postfx_finite_float(aperture, "bokeh_pass aperture"), 0.0)
    maxr = 16                                  # cap CoC radius to bound work
    return function (img::AbstractArray)
        H, W = _rgb_image_size(img, "bokeh_pass")
        _check_depth_size(depth, H, W, "bokeh_pass")
        out = Array{Float64}(undef, H, W, 3)
        @inbounds for j in 1:W, i in 1:H
            dC = depth[i,j]
            coc = isfinite(dC) ? abs(Float64(dC) - fd) * ap : Float64(maxr)
            # Clamp the float CoC into [0, maxr] BEFORE the Int conversion: a large
            # finite coc (extreme depth or aperture) would overflow round(Int, …).
            r = round(Int, clamp(coc, 0.0, Float64(maxr)))
            if r <= 0
                out[i,j,1] = img[i,j,1]; out[i,j,2] = img[i,j,2]; out[i,j,3] = img[i,j,3]
                continue
            end
            r2 = r * r
            sr = 0.0; sg = 0.0; sb = 0.0; wsum = 0.0
            finite_r = true
            finite_g = true
            finite_b = true
            for dy in -r:r, dx in -r:r
                (dx*dx + dy*dy) <= r2 || continue   # disc-shaped circle of confusion
                ii = clamp(i + dy, 1, H); jj = clamp(j + dx, 1, W)
                red = Float64(img[ii,jj,1])
                green = Float64(img[ii,jj,2])
                blue = Float64(img[ii,jj,3])
                sr += red; sg += green; sb += blue; wsum += 1.0
                finite_r &= isfinite(red)
                finite_g &= isfinite(green)
                finite_b &= isfinite(blue)
            end
            iw = 1.0 / wsum
            red = sr * iw
            green = sg * iw
            blue = sb * iw
            !isfinite(red) && finite_r &&
                (red = _bokeh_stable_average(
                    img, i, j, r, r2, H, W, 1, iw))
            !isfinite(green) && finite_g &&
                (green = _bokeh_stable_average(
                    img, i, j, r, r2, H, W, 2, iw))
            !isfinite(blue) && finite_b &&
                (blue = _bokeh_stable_average(
                    img, i, j, r, r2, H, W, 3, iw))
            out[i,j,1] = red
            out[i,j,2] = green
            out[i,j,3] = blue
        end
        return out
    end
end

@inline function _bokeh_stable_average(
    img::AbstractArray, i::Int, j::Int, r::Int, r2::Int,
    H::Int, W::Int, channel::Int, inverse_weight::Float64,
)
    represented_sum = _float_zero_representation(Float64)
    @inbounds for dy in -r:r, dx in -r:r
        (dx*dx + dy*dy) <= r2 || continue
        ii = clamp(i + dy, 1, H)
        jj = clamp(j + dx, 1, W)
        represented_sum = _float_representation_add(
            represented_sum,
            _float_value_representation(
                Float64(img[ii, jj, channel])),
        )
    end
    represented_average = _float_representation_multiply(
        represented_sum,
        _float_value_representation(inverse_weight),
    )
    return _float_representation_value(represented_average)
end

# Positional-depth convenience form, matching `outline_pass`/`ssao_pass`.
bokeh_pass(depth::AbstractMatrix; focus_depth::Real, aperture::Real=0.02) =
    bokeh_pass(; focus_depth=focus_depth, aperture=aperture, depth=depth)

# ========================== Tiled / parallel rasterization ==========================

# Row range `_rasterize_tri!` clamps a screen triangle to before it applies a
# band's `ylo:yhi`; `(1, 0)` for a triangle it rejects (degenerate area or a
# non-finite vertex), which then draws nothing in any band.
@inline function _tiled_tri_rows(H::Int, s1x, s1y, s2x, s2y, s3x, s3y)
    area = edge_function(s1x, s1y, s2x, s2y, s3x, s3y)
    abs(area) < 1e-10 && return (1, 0)
    (isfinite(s1x) && isfinite(s1y) && isfinite(s2x) && isfinite(s2y) &&
     isfinite(s3x) && isfinite(s3y)) || return (1, 0)
    fH = Float64(H)
    ymin = max(floor(Int, clamp(min(s1y, s2y, s3y), 1.0, fH)), 1)
    ymax = min(ceil(Int, clamp(max(s1y, s2y, s3y), 1.0, fH)), H)
    return (ymin, ymax)
end

# Transform, cull, clip, project and shade one opaque flat geometry once for a
# `render_tiled!` frame, appending its screen triangles to `worker`'s records.
# It evaluates exactly what `_rasterize_geo_flat_pooled!` evaluates (and, with
# fog, material clipping planes or alpha-tested texture alpha, what its
# `_rasterize_geo_flat!` fallback evaluates), so replaying the records band by
# band writes the same pixels as running that rasterizer in every band.
function _record_tiled_flat!(scratch::RenderCache, worker::Int, rt::RenderTarget,
                             geo::BufferGeometry, world_mat::Mat4, face_flip::Bool,
                             mat::M, planes::Vector{Plane{Float64}}, lights,
                             proj::Mat4, view::Mat4, near, cam_pos::Vec3,
                             ortho_dir) where {M<:AbstractMaterial}
    tri = scratch.tri
    clipped = scratch.clipped
    sx = scratch.sx; sy = scratch.sy; sz = scratch.sz
    colorbuf = scratch.colors
    tris = scratch.tiled_tris
    attr_tris = scratch.tiled_attr_tris
    fogless = _material_has_no_fog(mat)
    fogless && (rt = _fogless_target(rt))
    ops = _material_ops(mat)
    _default_fragment_ops(ops) || (rt = _with_fragment_ops(rt, ops))
    W, H = rt.width, rt.height
    state = rt.view_state
    inv_log_far = state === nothing ? 0.0 : state.inv_log_far
    log_depth = !iszero(inv_log_far)
    generic = _has_render_fog(state) || !isempty(planes) ||
              _render_pooled_uses_fragment_alpha(geo, mat)
    depth_test = material_depth_test(mat)
    depth_write = material_depth_write(mat)
    side = material_side(mat)
    has_normals = length(geo.normals) >= geo.n_vertices * 3
    normal_mat = mat4_transpose(mat4_inverse(world_mat))
    modelview = view * world_mat
    lazy_shader_faces = mat isa ShaderMaterial
    face_colors = if lazy_shader_faces
        nothing
    elseif generic && mat isa MeshDepthMaterial
        _shade_depth_faces!(colorbuf, geo, modelview, mat, ortho_dir !== nothing)
    else
        _shade_mesh_faces_flip!(colorbuf, geo, world_mat, mat, lights, cam_pos,
                                face_flip; camera_view=view, ortho_dir=ortho_dir)
    end
    has_uvs = length(geo.uvs) >= geo.n_vertices * 2
    albedo_map = has_uvs ? _material_field(mat, :map) : nothing
    alpha_map = has_uvs ? _material_field(mat, :alpha_map) : nothing
    alpha_albedo_map = albedo_map isa Texture ? albedo_map::Texture : nothing
    alpha_alpha_map = alpha_map isa Texture ? alpha_map::Texture : nothing
    alpha_test = material_alpha_test(mat)
    alpha_base = Float64(material_opacity(mat))
    use_fragment_alpha = generic && alpha_test > 0.0 &&
                         (_has_texture_alpha(albedo_map) || _has_alpha_map(alpha_map))
    mode = use_fragment_alpha ? _TILED_ALPHA_DRAW :
           generic ? _TILED_WORLD_DRAW : _TILED_PLAIN_DRAW
    first = mode === _TILED_PLAIN_DRAW ? length(tris) + 1 : length(attr_tris) + 1
    clip_intersection = _material_clip_intersection(mat) && length(planes) > 1
    empty_draw = _TiledFlatDraw(worker, first, first - 1, mode, depth_test,
                                depth_write, alpha_test, alpha_base, planes,
                                alpha_albedo_map, alpha_alpha_map, fogless, ops,
                                clip_intersection)
    use_fragment_alpha || alpha_base >= alpha_test || return empty_draw
    uv2_attr = use_fragment_alpha ? _uv2_attribute(geo) : nothing
    attr_tri = scratch.smooth_tri
    attr_clipped = scratch.smooth_clipped
    empty!(attr_clipped)
    siw = scratch.smooth_iw
    view_inv = mode === _TILED_WORLD_DRAW ? mat4_inverse(view) : view
    @inbounds for fi in _draw_face_range(geo)
        i1, i2, i3 = get_face(geo, fi)
        v1 = get_vertex(geo, i1); v2 = get_vertex(geo, i2); v3 = get_vertex(geo, i3)
        if side !== :double
            w1 = mat4_transform_point(world_mat, v1)
            w2 = mat4_transform_point(world_mat, v2)
            w3 = mat4_transform_point(world_mat, v3)
            wc = _mean3_vec3(w1, w2, w3)
            front_facing = _face_front_facing(
                w1, w2, w3, wc, cam_pos, ortho_dir) != face_flip
            (side === :front ? !front_facing : front_facing) && continue
        end
        tri[1] = mat4_transform_vec4(modelview, Vec4(v1.x, v1.y, v1.z, 1.0))
        tri[2] = mat4_transform_vec4(modelview, Vec4(v2.x, v2.y, v2.z, 1.0))
        tri[3] = mat4_transform_vec4(modelview, Vec4(v3.x, v3.y, v3.z, 1.0))
        if use_fragment_alpha
            for (slot, vi, vtx) in ((1, i1, v1), (2, i2, v2), (3, i3, v3))
                uv = Vec2(geo.uvs[(vi-1)*2+1], geo.uvs[(vi-1)*2+2])
                uv2v = if uv2_attr === nothing
                    uv
                else
                    uv2_tuple = _vertex_uv_attr(uv2_attr::BufferAttribute, vi)
                    Vec2(uv2_tuple[1], uv2_tuple[2])
                end
                attr_tri[slot] = ShadeVtx(tri[slot], mat4_transform_point(world_mat, vtx),
                                          _ZERO_V3, uv, uv2v, Color3(1.0, 1.0, 1.0))
            end
            m = _clip_near_attr!(attr_clipped, attr_tri, 3, near)
            m < 3 && continue
            for k in 1:m
                cv = mat4_transform_vec4(proj, attr_clipped[k].vp)
                invw = 1.0 / cv.w
                ndcx = cv.x * invw; ndcy = cv.y * invw; ndcz = cv.z * invw
                sx[k] = (ndcx + 1) * 0.5 * W
                sy[k] = (1 - ndcy) * 0.5 * H
                sz[k] = log_depth ? _encode_log_depth(cv.w, inv_log_far) : ndcz
                siw[k] = invw
            end
        else
            m = _clip_near!(clipped, tri, 3, near)
            m < 3 && continue
            for k in 1:m
                cv = mat4_transform_vec4(proj, clipped[k])
                invw = 1.0 / cv.w
                ndcx = cv.x * invw; ndcy = cv.y * invw; ndcz = cv.z * invw
                sx[k] = (ndcx + 1) * 0.5 * W
                sy[k] = (1 - ndcy) * 0.5 * H
                sz[k] = log_depth ? _encode_log_depth(cv.w, inv_log_far) : ndcz
            end
        end
        fc = lazy_shader_faces ?
             _shade_flat_shader_face(geo, fi, world_mat, mat, lights, cam_pos,
                                     normal_mat, has_normals;
                                     ortho_dir=ortho_dir, mirrored=face_flip) :
             face_colors[fi]
        for k in 2:(m - 1)
            ymin, ymax = _tiled_tri_rows(H, sx[1], sy[1], sx[k], sy[k], sx[k+1], sy[k+1])
            ymin > ymax && continue
            record = _TiledTri(sx[1], sy[1], sz[1], sx[k], sy[k], sz[k],
                               sx[k+1], sy[k+1], sz[k+1], fc, ymin, ymax)
            if use_fragment_alpha
                a1 = attr_clipped[1]; ak = attr_clipped[k]; ak1 = attr_clipped[k+1]
                push!(attr_tris, _TiledAttrTri(record, a1.wp, ak.wp, ak1.wp,
                                               siw[1], siw[k], siw[k+1],
                                               a1.uv, ak.uv, ak1.uv,
                                               a1.uv2, ak.uv2, ak1.uv2))
            elseif mode === _TILED_WORLD_DRAW
                cp1 = clipped[1]; cpk = clipped[k]; cpk1 = clipped[k+1]
                wp1 = mat4_transform_point(view_inv, Vec3(cp1.x, cp1.y, cp1.z))
                wp2 = mat4_transform_point(view_inv, Vec3(cpk.x, cpk.y, cpk.z))
                wp3 = mat4_transform_point(view_inv, Vec3(cpk1.x, cpk1.y, cpk1.z))
                iw1 = 1.0 / mat4_transform_vec4(proj, cp1).w
                iw2 = 1.0 / mat4_transform_vec4(proj, cpk).w
                iw3 = 1.0 / mat4_transform_vec4(proj, cpk1).w
                push!(attr_tris, _TiledAttrTri(record, wp1, wp2, wp3, iw1, iw2, iw3,
                                               _ZERO_V2, _ZERO_V2, _ZERO_V2,
                                               _ZERO_V2, _ZERO_V2, _ZERO_V2))
            else
                push!(tris, record)
            end
        end
    end
    last = mode === _TILED_PLAIN_DRAW ? length(tris) : length(attr_tris)
    return _TiledFlatDraw(worker, first, last, mode, depth_test, depth_write,
                          alpha_test, alpha_base, planes, alpha_albedo_map,
                          alpha_alpha_map, fogless, ops, clip_intersection)
end

# A material's clipping planes as the concrete vector a draw record stores.
@inline function _tiled_planes(mat::AbstractMaterial)
    planes = material_clipping_planes(mat)
    planes isa Vector{Plane{Float64}} && return planes
    return _material_clipping_planes(planes)
end

# Rasterize the part of one recorded draw that falls in rows `ylo:yhi`.
function _replay_tiled_draw!(rt::RenderTarget, draw::_TiledFlatDraw,
                             thread_caches::Vector{RenderCache}, ylo::Int, yhi::Int)
    draw.first > draw.last && return nothing
    draw.fogless && (rt = _fogless_target(rt))
    _default_fragment_ops(draw.ops) || (rt = _with_fragment_ops(rt, draw.ops))
    owner = thread_caches[draw.worker]
    xhi = rt.width
    depth_test = draw.depth_test
    depth_write = draw.depth_write
    if draw.mode === _TILED_PLAIN_DRAW
        tris = owner.tiled_tris
        @inbounds for index in draw.first:draw.last
            t = tris[index]
            (t.ymax < ylo || t.ymin > yhi) && continue
            _rasterize_tri!(rt, t.s1x, t.s1y, t.z1, t.s2x, t.s2y, t.z2,
                            t.s3x, t.s3y, t.z3, t.color, ylo, yhi;
                            xlo=1, xhi=xhi,
                            depth_test=depth_test, depth_write=depth_write)
        end
        return nothing
    end
    attr_tris = owner.tiled_attr_tris
    draw.clip_intersection &&
        return _replay_tiled_attr_draw!(rt, draw, attr_tris,
                                        _CombinedClippingPlanes(_NO_PLANES, draw.planes, true),
                                        ylo, yhi, xhi, depth_test, depth_write)
    return _replay_tiled_attr_draw!(rt, draw, attr_tris, draw.planes, ylo, yhi, xhi,
                                    depth_test, depth_write)
end

# The world-position and alpha-tested records of one draw, clipped by `planes`
# (the material planes as a union, or a `_CombinedClippingPlanes` intersection).
function _replay_tiled_attr_draw!(rt::RenderTarget, draw::_TiledFlatDraw, attr_tris,
                                  planes, ylo::Int, yhi::Int, xhi::Int,
                                  depth_test::Bool, depth_write::Bool)
    if draw.mode === _TILED_WORLD_DRAW
        @inbounds for index in draw.first:draw.last
            a = attr_tris[index]
            t = a.tri
            (t.ymax < ylo || t.ymin > yhi) && continue
            _rasterize_tri!(rt, t.s1x, t.s1y, t.z1, t.s2x, t.s2y, t.z2,
                            t.s3x, t.s3y, t.z3, t.color, ylo, yhi;
                            xlo=1, xhi=xhi, clipping_planes=planes,
                            wp1=a.wp1, wp2=a.wp2, wp3=a.wp3,
                            iw1=a.iw1, iw2=a.iw2, iw3=a.iw3,
                            depth_test=depth_test, depth_write=depth_write)
        end
        return nothing
    end
    alpha_test = draw.alpha_test
    alpha_base = draw.alpha_base
    albedo_map = draw.albedo_map
    alpha_map = draw.alpha_map
    @inbounds for index in draw.first:draw.last
        a = attr_tris[index]
        t = a.tri
        (t.ymax < ylo || t.ymin > yhi) && continue
        _rasterize_tri_alpha!(rt, t.s1x, t.s1y, t.z1, t.s2x, t.s2y, t.z2,
                              t.s3x, t.s3y, t.z3, t.color, ylo, yhi, 1, xhi,
                              planes, a.wp1, a.wp2, a.wp3, a.iw1, a.iw2, a.iw3,
                              depth_test, depth_write, alpha_test, alpha_base,
                              albedo_map, alpha_map, a.uv1, a.uv2, a.uv3,
                              a.uv2_1, a.uv2_2, a.uv2_3)
    end
    return nothing
end

function _record_tiled_mesh_material!(scratch::RenderCache, worker::Int,
                                      rt::RenderTarget, mesh::Mesh, mat::M,
                                      world::Mat4{Float64}, lights, proj::Mat4,
                                      view::Mat4, near, cam_pos::Vec3,
                                      ortho_dir) where {M<:AbstractMaterial}
    return _record_tiled_flat!(scratch, worker, rt, _mesh_geometry(mesh), world,
                               _world_mirrors_faces(world), mat, _tiled_planes(mat),
                               lights, proj, view, near, cam_pos, ortho_dir)
end

function _record_tiled_mesh!(scratch::RenderCache, worker::Int, rt::RenderTarget,
                             mesh::Mesh, world::Mat4{Float64}, lights, proj::Mat4,
                             view::Mat4, near, cam_pos::Vec3, ortho_dir)
    mat = mesh.material
    args = (world, lights, proj, view, near, cam_pos, ortho_dir)
    if mat isa MeshBasicMaterial
        return _record_tiled_mesh_material!(scratch, worker, rt, mesh, mat, args...)
    elseif mat isa MeshLambertMaterial
        return _record_tiled_mesh_material!(scratch, worker, rt, mesh, mat, args...)
    elseif mat isa MeshPhongMaterial
        return _record_tiled_mesh_material!(scratch, worker, rt, mesh, mat, args...)
    elseif mat isa MeshStandardMaterial
        return _record_tiled_mesh_material!(scratch, worker, rt, mesh, mat, args...)
    elseif mat isa MeshNormalMaterial
        return _record_tiled_mesh_material!(scratch, worker, rt, mesh, mat, args...)
    elseif mat isa MeshPhysicalMaterial
        return _record_tiled_mesh_material!(scratch, worker, rt, mesh, mat, args...)
    elseif mat isa MeshToonMaterial
        return _record_tiled_mesh_material!(scratch, worker, rt, mesh, mat, args...)
    elseif mat isa MeshMatcapMaterial
        return _record_tiled_mesh_material!(scratch, worker, rt, mesh, mat, args...)
    elseif mat isa MeshDepthMaterial
        return _record_tiled_mesh_material!(scratch, worker, rt, mesh, mat, args...)
    elseif mat isa ShaderMaterial
        return _record_tiled_mesh_material!(scratch, worker, rt, mesh, mat, args...)
    end
    return _record_tiled_mesh_material!(scratch, worker, rt, mesh,
                                        mat::AbstractMaterial, args...)
end

# Record instances `first_instance:last_instance` of one InstancedMesh into the
# draws `first_draw:...`. A function barrier on the instance material type.
function _record_tiled_instances_material!(draws::Vector{_TiledFlatDraw},
                                           first_draw::Int, scratch::RenderCache,
                                           worker::Int, rt::RenderTarget,
                                           im::InstancedMesh, ::M,
                                           materials_state::_InstancedMaterialState,
                                           first_instance::Int, last_instance::Int,
                                           base::Mat4{Float64}, lights, proj::Mat4,
                                           view::Mat4, near, cam_pos::Vec3,
                                           ortho_dir) where {M<:AbstractMaterial}
    materials = materials_state.materials::Vector{M}
    geo = _instanced_geometry(im)
    matrices = im.instance_matrices
    mirrored = _world_mirrors_faces(base)
    @inbounds for instance_index in first_instance:last_instance
        draws[first_draw + instance_index - first_instance] =
            _record_tiled_flat!(scratch, worker, rt, geo, base * matrices[instance_index],
                                mirrored, materials[instance_index],
                                _tiled_planes(materials[instance_index]),
                                lights, proj, view, near, cam_pos, ortho_dir)
    end
    return nothing
end

function _record_tiled_instances!(draws::Vector{_TiledFlatDraw}, first_draw::Int,
                                  scratch::RenderCache, worker::Int,
                                  rt::RenderTarget, im::InstancedMesh,
                                  materials_state::_InstancedMaterialState,
                                  first_instance::Int, last_instance::Int,
                                  base::Mat4{Float64}, lights, proj::Mat4,
                                  view::Mat4, near, cam_pos::Vec3, ortho_dir)
    mat = im.material
    args = (materials_state, first_instance, last_instance, base, lights, proj,
            view, near, cam_pos, ortho_dir)
    if mat isa MeshBasicMaterial
        _record_tiled_instances_material!(draws, first_draw, scratch, worker, rt, im, mat, args...)
    elseif mat isa MeshLambertMaterial
        _record_tiled_instances_material!(draws, first_draw, scratch, worker, rt, im, mat, args...)
    elseif mat isa MeshPhongMaterial
        _record_tiled_instances_material!(draws, first_draw, scratch, worker, rt, im, mat, args...)
    elseif mat isa MeshStandardMaterial
        _record_tiled_instances_material!(draws, first_draw, scratch, worker, rt, im, mat, args...)
    elseif mat isa MeshNormalMaterial
        _record_tiled_instances_material!(draws, first_draw, scratch, worker, rt, im, mat, args...)
    elseif mat isa MeshPhysicalMaterial
        _record_tiled_instances_material!(draws, first_draw, scratch, worker, rt, im, mat, args...)
    elseif mat isa MeshToonMaterial
        _record_tiled_instances_material!(draws, first_draw, scratch, worker, rt, im, mat, args...)
    elseif mat isa MeshMatcapMaterial
        _record_tiled_instances_material!(draws, first_draw, scratch, worker, rt, im, mat, args...)
    elseif mat isa MeshDepthMaterial
        _record_tiled_instances_material!(draws, first_draw, scratch, worker, rt, im, mat, args...)
    elseif mat isa ShaderMaterial
        _record_tiled_instances_material!(draws, first_draw, scratch, worker, rt, im, mat, args...)
    else
        _record_tiled_instances_material!(draws, first_draw, scratch, worker, rt, im,
                                          _instanced_material(im), args...)
    end
    return nothing
end

# Record the draws of jobs `first_job:last_job` with worker `worker`'s scratch
# into the window's draw table (job `j` at `draws[j - draw_offset]`).
function _record_tiled_jobs!(shared::RenderCache, thread_caches::Vector{RenderCache},
                             worker::Int, first_job::Int, last_job::Int,
                             draw_offset::Int,
                             rt::RenderTarget, meshes::Vector{Mesh},
                             mesh_worlds::Vector{Mat4{Float64}},
                             instanced::Vector{InstancedMesh},
                             instanced_worlds::Vector{Mat4{Float64}}, lights,
                             proj::Mat4, view::Mat4, near, cam_pos::Vec3, ortho_dir)
    scratch = thread_caches[worker]
    jobs = shared.tiled_jobs
    draws = shared.tiled_draws
    states = shared.instanced_materials
    job = first_job
    @inbounds while job <= last_job
        object_index, instance_index = jobs[job]
        if instance_index == 0
            draws[job - draw_offset] = _record_tiled_mesh!(scratch, worker, rt,
                                                           meshes[object_index],
                                             mesh_worlds[object_index], lights, proj,
                                             view, near, cam_pos, ortho_dir)
            job += 1
            continue
        end
        # Consecutive instances of one InstancedMesh share one dispatch.
        last = job
        while last < last_job && jobs[last + 1][1] == object_index &&
              jobs[last + 1][2] == jobs[last][2] + 1
            last += 1
        end
        _record_tiled_instances!(draws, job - draw_offset, scratch, worker, rt,
                                 instanced[object_index],
                                 states[object_index], instance_index,
                                 instance_index + (last - job),
                                 instanced_worlds[object_index], lights, proj, view,
                                 near, cam_pos, ortho_dir)
        job = last + 1
    end
    return nothing
end

# A multi-band `render_tiled!` frame is a list of draw steps in the order every
# band draws them: one job per opaque flat mesh or triangle instance, plus the
# per-pixel meshes, wireframes and blended wireframes at their place in that
# order. Jobs are numbered in step order.
const _TILED_JOB_STEP = 0x00
const _TILED_INSTANCED_WIREFRAME_STEP = 0x01
const _TILED_SMOOTH_STEP = 0x02
const _TILED_MESH_WIREFRAME_STEP = 0x03
const _TILED_WIREFRAME_ITEMS_STEP = 0x04

# Faces of the jobs recorded per window. The frame is shaded and projected one
# window at a time, so record storage is bounded by the window (or by one mesh
# larger than it) instead of growing with the scene, while each window costs
# two parallel launches. Meshes are the unit of parallel shading, so a window
# holds several typical meshes (about 7 MB of records at 112 B per triangle).
const _TILED_WINDOW_FACES = 65536

function _prepare_tiled_steps!(shared::RenderCache, meshes::Vector{Mesh},
                               instanced::Vector{InstancedMesh},
                               order_keys::Vector{Float64}, order_count::Int)
    steps = shared.tiled_steps
    jobs = shared.tiled_jobs
    weights = shared.tiled_job_weights
    empty!(steps)
    empty!(jobs)
    empty!(weights)
    # `meshes` is the sorted opaque flat list. Ascending (group order, render
    # order) as `render!` draws its opaque pass, each bucket front to back.
    @inbounds for order_bucket in 1:order_count
        for i in eachindex(meshes)
            mesh = meshes[i]
            _in_render_order_bucket(mesh, order_keys, order_bucket, order_count) || continue
            push!(jobs, (i, 0))
            push!(weights, max(length(_draw_face_range(_mesh_geometry(mesh))), 1))
            push!(steps, (_TILED_JOB_STEP, length(jobs)))
        end
        for (slot, im) in pairs(instanced)
            _instanced_triangle_drawable(im) || continue
            _in_render_order_bucket(im, order_keys, order_bucket, order_count) || continue
            mat = _instanced_material(im)
            is_transparent_material(mat) && continue
            if material_wireframe(mat)
                push!(steps, (_TILED_INSTANCED_WIREFRAME_STEP, slot))
                continue
            end
            faces = max(length(_draw_face_range(_instanced_geometry(im))), 1)
            for instance_index in eachindex(im.instance_matrices)
                push!(jobs, (slot, instance_index))
                push!(weights, faces)
                push!(steps, (_TILED_JOB_STEP, length(jobs)))
            end
        end
        push!(steps, (_TILED_SMOOTH_STEP, order_bucket))
        push!(steps, (_TILED_MESH_WIREFRAME_STEP, order_bucket))
    end
    push!(steps, (_TILED_WIREFRAME_ITEMS_STEP, 0))
    return steps
end

# Shade and project jobs `first_job:last_job` once (in parallel over contiguous
# job ranges of about equal face count) into the window's draw table. Which
# worker records a draw changes only where its records live, never their
# values, so the image does not depend on the thread count.
function _record_tiled_window!(shared::RenderCache, thread_caches::Vector{RenderCache},
                               thread_count::Int, first_job::Int, last_job::Int,
                               rt::RenderTarget, meshes::Vector{Mesh},
                               mesh_worlds::Vector{Mat4{Float64}},
                               instanced::Vector{InstancedMesh},
                               instanced_worlds::Vector{Mat4{Float64}}, lights,
                               proj::Mat4, view::Mat4, near, cam_pos::Vec3, ortho_dir)
    weights = shared.tiled_job_weights
    job_count = last_job - first_job + 1
    draw_offset = first_job - 1
    resize!(shared.tiled_draws, job_count)
    starts = shared.tiled_worker_starts
    workers = min(thread_count, job_count)
    resize!(starts, workers + 1)
    total = 0
    @inbounds for job in first_job:last_job
        total += weights[job]
    end
    starts[1] = first_job
    job = first_job
    accumulated = 0
    @inbounds for worker in 1:(workers - 1)
        target = div(total * worker, workers)
        while job <= last_job && accumulated + weights[job] <= target
            accumulated += weights[job]
            job += 1
        end
        starts[worker + 1] = job
    end
    starts[workers + 1] = last_job + 1
    for worker in 1:workers
        empty!(thread_caches[worker].tiled_tris)
        empty!(thread_caches[worker].tiled_attr_tris)
    end
    if workers == 1
        _record_tiled_jobs!(shared, thread_caches, 1, first_job, last_job, draw_offset,
                            rt, meshes, mesh_worlds, instanced, instanced_worlds, lights,
                            proj, view, near, cam_pos, ortho_dir)
    else
        # Each iteration owns its cache even if a CPU shader yields.
        Threads.@threads for worker in 1:workers
            _record_tiled_jobs!(shared, thread_caches, worker, starts[worker],
                                starts[worker + 1] - 1, draw_offset, rt, meshes,
                                mesh_worlds, instanced, instanced_worlds, lights, proj,
                                view, near, cam_pos, ortho_dir)
        end
    end
    return nothing
end

# Opaque mesh wireframes of one render-order bucket, after its per-pixel pass
# as `render!` draws them.
function _render_tiled_mesh_wireframes!(rt::RenderTarget, meshes::Vector{Mesh},
                                        mesh_worlds::Vector{Mat4{Float64}}, proj::Mat4,
                                        view::Mat4, near, ylo::Int, yhi::Int,
                                        thread_cache::RenderCache,
                                        order_keys::Vector{Float64}, order_bucket::Int,
                                        order_count::Int, lights, camera_position::Vec3)
    for i in eachindex(meshes)
        mesh = meshes[i]
        _in_render_order_bucket(mesh, order_keys, order_bucket, order_count) || continue
        mat = _mesh_material(mesh)
        (material_wireframe(mat) && !_primitive_transparent(mat)) || continue
        _render_wireframe_mesh_from_mesh!(rt, mesh, mesh_worlds[i],
                                          proj, view, near, 1, rt.width,
                                          ylo, yhi, thread_cache, lights, camera_position)
    end
    return nothing
end

# Blended wireframes, back to front.
function _render_tiled_wireframe_items!(rt::RenderTarget, meshes::Vector{Mesh},
                                        mesh_worlds::Vector{Mat4{Float64}},
                                        instanced::Vector{InstancedMesh},
                                        instanced_worlds::Vector{Mat4{Float64}},
                                        instanced_material_states, proj::Mat4,
                                        view::Mat4, near, ylo::Int, yhi::Int,
                                        thread_cache::RenderCache,
                                        wireframe_items::Vector{_TransparentRenderItem},
                                        lights, camera_position::Vec3)
    for item in wireframe_items
        if item.kind == _TRANSPARENT_WIREFRAME_ITEM
            _render_wireframe_mesh_from_mesh!(rt, meshes[item.object_index],
                                              mesh_worlds[item.object_index],
                                              proj, view, near, 1, rt.width,
                                              ylo, yhi, thread_cache, lights,
                                              camera_position)
        else
            _render_tiled_instanced_wireframes!(
                rt, instanced[item.object_index], item.object_index,
                instanced_worlds[item.object_index], instanced_material_states,
                proj, view, near, ylo, yhi, thread_cache, item.instance_index, lights,
                camera_position)
        end
    end
    return nothing
end

# Draw steps `first_step:last_step` into rows `ylo:yhi`, replaying the window's
# recorded jobs.
function _render_tiled_band_steps!(rt::RenderTarget, meshes::Vector{Mesh},
                                   mesh_worlds::Vector{Mat4{Float64}},
                                   instanced::Vector{InstancedMesh},
                                   instanced_worlds::Vector{Mat4{Float64}},
                                   instanced_material_states, lights,
                                   camera_position::Vec3, proj::Mat4, view::Mat4,
                                   near, ortho_dir, thread_caches::Vector{RenderCache},
                                   cache_idx::Int, ylo::Int, yhi::Int,
                                   wireframe_items::Vector{_TransparentRenderItem},
                                   order_keys::Vector{Float64}, order_count::Int,
                                   first_step::Int, last_step::Int, draw_offset::Int)
    ylo > yhi && return nothing
    thread_cache = thread_caches[cache_idx]
    empty!(thread_cache.clipped)
    shared = thread_caches[1]
    steps = shared.tiled_steps
    draws = shared.tiled_draws
    @inbounds for step in first_step:last_step
        kind, arg = steps[step]
        if kind == _TILED_JOB_STEP
            _replay_tiled_draw!(rt, draws[arg - draw_offset], thread_caches, ylo, yhi)
        elseif kind == _TILED_INSTANCED_WIREFRAME_STEP
            _render_tiled_instanced_wireframes!(
                rt, instanced[arg], arg, instanced_worlds[arg], instanced_material_states,
                proj, view, near, ylo, yhi, thread_cache, 0, lights, camera_position)
        elseif kind == _TILED_SMOOTH_STEP
            _render_pooled_smooth_meshes!(rt, shared.smooth_meshes, shared.smooth_worlds,
                                          lights, proj, view, near, camera_position,
                                          ortho_dir, thread_cache, ylo, yhi, order_keys,
                                          arg, order_count)
        elseif kind == _TILED_MESH_WIREFRAME_STEP
            _render_tiled_mesh_wireframes!(rt, meshes, mesh_worlds, proj, view, near,
                                           ylo, yhi, thread_cache, order_keys, arg,
                                           order_count, lights, camera_position)
        else
            _render_tiled_wireframe_items!(rt, meshes, mesh_worlds, instanced,
                                           instanced_worlds, instanced_material_states,
                                           proj, view, near, ylo, yhi, thread_cache,
                                           wireframe_items, lights, camera_position)
        end
    end
    return nothing
end

# Run steps `first_step:last_step` in every band: contiguous bands per worker,
# each worker owning one cache even if a shader yields and its task migrates.
function _run_tiled_window_bands!(rt::RenderTarget, H::Int, active_tiles::Int,
                                  thread_count::Int, meshes::Vector{Mesh},
                                  mesh_worlds::Vector{Mat4{Float64}},
                                  instanced::Vector{InstancedMesh},
                                  instanced_worlds::Vector{Mat4{Float64}},
                                  instanced_material_states, lights,
                                  camera_position::Vec3, proj::Mat4, view::Mat4,
                                  near, ortho_dir, thread_caches::Vector{RenderCache},
                                  wireframe_items::Vector{_TransparentRenderItem},
                                  order_keys::Vector{Float64}, order_count::Int,
                                  first_step::Int, last_step::Int, draw_offset::Int)
    band = cld(H, active_tiles)
    if thread_count == 1
        for t in 1:active_tiles
            _render_tiled_band_steps!(rt, meshes, mesh_worlds, instanced, instanced_worlds,
                                      instanced_material_states, lights, camera_position,
                                      proj, view, near, ortho_dir, thread_caches, 1,
                                      (t - 1) * band + 1, min(t * band, H),
                                      wireframe_items, order_keys, order_count,
                                      first_step, last_step, draw_offset)
        end
        return nothing
    end
    # Quotient/remainder partitioning avoids multiplying the tile count by the
    # worker count.
    bands_per_work, extra_bands = divrem(active_tiles, thread_count)
    Threads.@threads for cache_idx in 1:thread_count
        first_band = (cache_idx-1)*bands_per_work + min(cache_idx-1, extra_bands) + 1
        last_band = first_band + bands_per_work - 1 + (cache_idx <= extra_bands)
        for t in first_band:last_band
            _render_tiled_band_steps!(rt, meshes, mesh_worlds, instanced, instanced_worlds,
                                      instanced_material_states, lights, camera_position,
                                      proj, view, near, ortho_dir, thread_caches,
                                      cache_idx, (t - 1) * band + 1, min(t * band, H),
                                      wireframe_items, order_keys, order_count,
                                      first_step, last_step, draw_offset)
        end
    end
    return nothing
end

# Draw every band directly: each band transforms and shades the geometry that
# reaches its rows.
function _run_tiled_direct_bands!(rt::RenderTarget, H::Int, active_tiles::Int,
                                  thread_count::Int, meshes::Vector{Mesh},
                                  mesh_worlds::Vector{Mat4{Float64}},
                                  instanced::Vector{InstancedMesh},
                                  instanced_worlds::Vector{Mat4{Float64}},
                                  instanced_material_states, lights,
                                  camera_position::Vec3, proj::Mat4, view::Mat4,
                                  near, ortho_dir, thread_caches::Vector{RenderCache},
                                  wireframe_items::Vector{_TransparentRenderItem},
                                  order_keys::Vector{Float64}, order_count::Int)
    band = cld(H, active_tiles)
    if thread_count == 1
        for t in 1:active_tiles
            cache_idx = thread_count == active_tiles ? t : 1
            _render_tiled_band!(rt, meshes, mesh_worlds, instanced, instanced_worlds,
                                instanced_material_states, lights, camera_position, proj,
                                view, near, ortho_dir, thread_caches, cache_idx,
                                (t - 1) * band + 1, min(t * band, H), wireframe_items,
                                order_keys, order_count)
        end
        return nothing
    end
    # Each iteration owns a cache even if a shader yields and its task migrates.
    # Contiguous bands keep each owner's writes together. Quotient/remainder
    # partitioning avoids multiplying the tile count by the worker count.
    bands_per_work, extra_bands = divrem(active_tiles, thread_count)
    Threads.@threads for cache_idx in 1:thread_count
        first_band = (cache_idx-1)*bands_per_work + min(cache_idx-1, extra_bands) + 1
        last_band = first_band + bands_per_work - 1 + (cache_idx <= extra_bands)
        for t in first_band:last_band
            _render_tiled_band!(rt, meshes, mesh_worlds, instanced, instanced_worlds,
                                instanced_material_states, lights, camera_position, proj,
                                view, near, ortho_dir, thread_caches, cache_idx,
                                (t - 1) * band + 1, min(t * band, H), wireframe_items,
                                order_keys, order_count)
        end
    end
    return nothing
end

# A multi-band frame: shade and project each window of jobs once, then let
# every band rasterize it. Bands draw the steps in the same order whatever the
# window boundaries, so the image matches drawing every band in one pass.
function _render_tiled_windows!(rt::RenderTarget, H::Int, active_tiles::Int,
                                thread_count::Int, window_faces::Int,
                                meshes::Vector{Mesh}, mesh_worlds::Vector{Mat4{Float64}},
                                opaque_flat::Vector{Mesh},
                                opaque_flat_worlds::Vector{Mat4{Float64}},
                                instanced::Vector{InstancedMesh},
                                instanced_worlds::Vector{Mat4{Float64}},
                                instanced_material_states, lights,
                                camera_position::Vec3, proj::Mat4, view::Mat4,
                                near, ortho_dir, thread_caches::Vector{RenderCache},
                                wireframe_items::Vector{_TransparentRenderItem},
                                order_keys::Vector{Float64}, order_count::Int)
    shared = thread_caches[1]
    steps = _prepare_tiled_steps!(shared, opaque_flat, instanced, order_keys, order_count)
    weights = shared.tiled_job_weights
    first_step = 1
    while first_step <= length(steps)
        last_step = first_step - 1
        first_job = 0
        last_job = -1
        faces = 0
        @inbounds while last_step < length(steps)
            kind, arg = steps[last_step + 1]
            if kind == _TILED_JOB_STEP
                weight = weights[arg]
                faces > 0 && faces + weight > window_faces && break
                faces += weight
                first_job == 0 && (first_job = arg)
                last_job = arg
            end
            last_step += 1
        end
        first_job > 0 &&
            _record_tiled_window!(shared, thread_caches, thread_count, first_job, last_job,
                                  rt, opaque_flat, opaque_flat_worlds, instanced,
                                  instanced_worlds, lights, proj, view, near,
                                  camera_position, ortho_dir)
        _run_tiled_window_bands!(rt, H, active_tiles, thread_count, meshes, mesh_worlds,
                                 instanced, instanced_worlds, instanced_material_states,
                                 lights, camera_position, proj, view, near, ortho_dir,
                                 thread_caches, wireframe_items, order_keys, order_count,
                                 first_step, last_step, max(first_job - 1, 0))
        first_step = last_step + 1
    end
    return nothing
end

function _render_tiled_band!(rt::RenderTarget, meshes::Vector{Mesh},
                             mesh_worlds::Vector{Mat4{Float64}},
                             instanced::Vector{InstancedMesh},
                             instanced_worlds::Vector{Mat4{Float64}},
                             instanced_material_states,
                             lights,
                             camera_position::Vec3, proj::Mat4, view::Mat4,
                             near, ortho_dir, thread_caches::Vector{RenderCache},
                             cache_idx::Int, ylo::Int, yhi::Int,
                             wireframe_items::Vector{_TransparentRenderItem},
                             order_keys::Vector{Float64}=_DEFAULT_RENDER_ORDER_KEYS,
                             order_count::Int=1)
    ylo > yhi && return nothing
    thread_cache = thread_caches[cache_idx]
    tri = thread_cache.tri
    clipped = thread_cache.clipped
    empty!(clipped)
    sx = thread_cache.sx
    sy = thread_cache.sy
    sz = thread_cache.sz
    colorbuf = thread_cache.colors
    shared = thread_caches[1]
    opaque_flat = shared.opaque_flat
    opaque_flat_worlds = shared.opaque_flat_worlds
    # Ascending (group order, render order) as `render!` draws its opaque pass,
    # each bucket front to back.
    for order_bucket in 1:order_count
        for i in eachindex(opaque_flat)
            mesh = opaque_flat[i]
            _in_render_order_bucket(mesh, order_keys, order_bucket, order_count) || continue
            _rasterize_flat_mesh_pooled_from_mesh!(rt, mesh, opaque_flat_worlds[i],
                                                   lights, proj, view, near, camera_position,
                                                   tri, clipped, sx, sy, sz, colorbuf,
                                                   1, rt.width, ylo, yhi, ortho_dir,
                                                   thread_cache.smooth_tri,
                                                   thread_cache.smooth_clipped,
                                                   thread_cache.smooth_iw)
        end
        for (instanced_slot, im) in pairs(instanced)
            _instanced_triangle_drawable(im) || continue
            _in_render_order_bucket(im, order_keys, order_bucket, order_count) || continue
            mat = _instanced_material(im)
            is_transparent_material(mat) && continue
            base = instanced_worlds[instanced_slot]
            if material_wireframe(mat)
                _render_tiled_instanced_wireframes!(
                    rt, im, instanced_slot, base, instanced_material_states,
                    proj, view, near, ylo, yhi, thread_cache, 0, lights, camera_position)
                continue
            end
            _rasterize_tiled_instanced_geo_flat_pooled_from_instanced!(
                rt, im, instanced_slot, base, instanced_material_states, lights, proj,
                view, near, camera_position, tri, clipped, sx, sy, sz, colorbuf,
                ortho_dir, ylo, yhi, thread_cache.smooth_tri,
                thread_cache.smooth_clipped, thread_cache.smooth_iw)
        end
        _render_pooled_smooth_meshes!(rt, shared.smooth_meshes, shared.smooth_worlds,
                                      lights, proj, view, near,
                                      camera_position, ortho_dir, thread_cache, ylo, yhi,
                                      order_keys, order_bucket, order_count)
        # Same order as `render!`: opaque mesh wireframes after the smooth pass,
        # then blended wireframes back to front.
        _render_tiled_mesh_wireframes!(rt, meshes, mesh_worlds, proj, view, near, ylo,
                                       yhi, thread_cache, order_keys, order_bucket,
                                       order_count, lights, camera_position)
    end
    _render_tiled_wireframe_items!(rt, meshes, mesh_worlds, instanced, instanced_worlds,
                                   instanced_material_states, proj, view, near, ylo, yhi,
                                   thread_cache, wireframe_items, lights, camera_position)
    return nothing
end

# Function barrier for instanced wireframes: resolve the concrete material type
# once, then draw every instance (`instance == 0`) or one instance.
function _render_tiled_instanced_wireframes_material!(
        rt::RenderTarget, im::InstancedMesh, ::M, instanced_slot::Int, base::Mat4,
        instanced_material_states, proj::Mat4, view::Mat4, near, ylo::Int,
        yhi::Int, cache::RenderCache, instance::Int, lights,
        camera_position::Vec3) where {M<:AbstractMaterial}
    materials = instanced_material_states[instanced_slot].materials::Vector{M}
    geo = _instanced_geometry(im)
    matrices = im.instance_matrices
    range = instance == 0 ? eachindex(matrices) : (instance:instance)
    @inbounds for instance_index in range
        _render_wireframe_mesh_cached!(rt, geo, materials[instance_index],
                                       base * matrices[instance_index], proj, view,
                                       near, 1, rt.width, ylo, yhi, cache, lights,
                                       camera_position)
    end
    return nothing
end

function _render_tiled_instanced_wireframes!(
        rt::RenderTarget, im::InstancedMesh, instanced_slot::Int, base::Mat4,
        instanced_material_states, proj::Mat4, view::Mat4, near, ylo::Int,
        yhi::Int, cache::RenderCache, instance::Int, lights, camera_position::Vec3)
    mat = im.material
    if mat isa MeshBasicMaterial
        _render_tiled_instanced_wireframes_material!(
            rt, im, mat, instanced_slot, base, instanced_material_states, proj,
            view, near, ylo, yhi, cache, instance, lights, camera_position)
    elseif mat isa MeshLambertMaterial
        _render_tiled_instanced_wireframes_material!(
            rt, im, mat, instanced_slot, base, instanced_material_states, proj,
            view, near, ylo, yhi, cache, instance, lights, camera_position)
    elseif mat isa MeshPhongMaterial
        _render_tiled_instanced_wireframes_material!(
            rt, im, mat, instanced_slot, base, instanced_material_states, proj,
            view, near, ylo, yhi, cache, instance, lights, camera_position)
    elseif mat isa MeshStandardMaterial
        _render_tiled_instanced_wireframes_material!(
            rt, im, mat, instanced_slot, base, instanced_material_states, proj,
            view, near, ylo, yhi, cache, instance, lights, camera_position)
    elseif mat isa MeshPhysicalMaterial
        _render_tiled_instanced_wireframes_material!(
            rt, im, mat, instanced_slot, base, instanced_material_states, proj,
            view, near, ylo, yhi, cache, instance, lights, camera_position)
    else
        _render_tiled_instanced_wireframes_material!(
            rt, im, _instanced_material(im), instanced_slot, base,
            instanced_material_states, proj, view, near, ylo, yhi, cache, instance, lights,
            camera_position)
    end
    return nothing
end

# Blended wireframes, pushed in `render!`'s order (instances, then meshes) and
# sorted back to front by the same routine. Items outside the view frustum are
# dropped as `render!` drops them by default (`frustum_cull=true`), and the
# sort key (bounding-sphere centre depth, then object id) is the one `render!`
# uses, so equal-depth wireframes draw in the same order.
function _tiled_transparent_wireframe_items!(items::Vector{_TransparentRenderItem},
                                             meshes::Vector{Mesh},
                                             mesh_worlds::Vector{Mat4{Float64}},
                                             instanced::Vector{InstancedMesh},
                                             instanced_worlds::Vector{Mat4{Float64}},
                                             view::Mat4, frustum::Frustum,
                                             bounds_cache::Tuple{Vector{BufferGeometry},
                                                                 Vector{BoundingSphere{Float64}}},
                                             group_orders::Bool=true)
    empty!(items)
    @inbounds for (instanced_slot, im) in pairs(instanced)
        _instanced_triangle_drawable(im) || continue
        mat = _instanced_material(im)
        (material_wireframe(mat) && _primitive_transparent(mat)) || continue
        base = instanced_worlds[instanced_slot]
        geo = _instanced_geometry(im)
        center = _render_sort_center(geo, bounds_cache)
        for instance_index in eachindex(im.instance_matrices)
            world = base * im.instance_matrices[instance_index]
            _mesh_in_frustum(frustum, geo, world, bounds_cache) || continue
            push!(items, _TransparentRenderItem(
                _render_sort_depth(world, view, center),
                _TRANSPARENT_INSTANCED_WIREFRAME_ITEM, instanced_slot,
                instance_index, im.id, _render_order_key(im, true, group_orders)...))
        end
    end
    @inbounds for index in eachindex(meshes)
        mesh = meshes[index]
        mat = _mesh_material(mesh)
        (material_wireframe(mat) && _primitive_transparent(mat)) || continue
        _mesh_in_frustum(frustum, _mesh_geometry(mesh), mesh_worlds[index],
                         bounds_cache) || continue
        push!(items, _TransparentRenderItem(
            _render_sort_depth(
                mesh_worlds[index], view,
                _render_sort_center(_mesh_geometry(mesh), bounds_cache)),
            _TRANSPARENT_WIREFRAME_ITEM, index, 0, mesh.id,
            _render_order_key(mesh, true, group_orders)...))
    end
    isempty(items) || _sort_transparent_items!(items)
    return items
end

"""
    render_tiled!(rt, scene, camera; tiles=Threads.nthreads(), shading=:flat, cache=nothing)

Rasterize the scene in horizontal row bands. Bands write disjoint rows, so
they can run on separate threads (used when Julia is started with > 1 thread).
Produces the same image as [`render!`] for opaque scenes: meshes default to
flat shading, and a mesh whose `flat_shading` is `false` is shaded per pixel.
Like [`render_pooled!`](@ref), it skips blended meshes (`transparent`, or a
`blending` other than `:normal`).

Passing a `cache` vector reuses scratch buffers across repeated calls, and with
more than one band it shades and projects flat geometry once per frame for all
bands (without one, each band processes the geometry that reaches it). The vector
must have at least `min(tiles, target.height, Threads.nthreads())` entries.
The active entries must be distinct: each parallel work item owns one cache
throughout its bands, including when a CPU shader yields. Do not share these
caches with another concurrent render call.
"""
function render_tiled!(rt::RenderTarget, scene::Scene, camera::AbstractCamera;
                       tiles::Int=max(Threads.nthreads(), 1), shading::Symbol=:flat,
                       cache::Union{Nothing, Vector{RenderCache}}=nothing,
                       logarithmic_depth::Bool=false)
    shading === :flat || throw(ArgumentError("render_tiled! supports only :flat shading"))
    tiles > 0 || throw(ArgumentError("render_tiled! tiles must be positive"))
    H = rt.height
    active_tiles = min(tiles, H)
    thread_count = min(active_tiles, max(Threads.nthreads(), 1))
    thread_caches = if cache === nothing
        [RenderCache() for _ in 1:thread_count]
    else
        length(cache) >= thread_count ||
            throw(ArgumentError("render_tiled! cache must have at least $(thread_count) entries"))
        for index in 2:thread_count, previous in 1:(index-1)
            cache[index] === cache[previous] &&
                throw(ArgumentError("render_tiled! active cache entries must be distinct"))
        end
        cache
    end
    clear!(rt, _scene_clear_color(scene))
    proj = projection_matrix(camera)
    camera_position, camera_target, camera_up = _camera_world_pose(camera)
    _fill_scene_background!(rt, scene, proj, view_matrix(camera), camera_position,
                            camera isa OrthographicCamera, nothing, 1, rt.width, 1, rt.height)
    view = view_matrix(camera)
    original_target = rt
    rt = _with_render_state(rt, _scene_render_fog(scene), view,
                            _camera_log_depth_factor(camera, logarithmic_depth))
    near = _camera_near(camera)
    # Same orthographic back-face-culling direction as `render!`.
    ortho_dir = camera isa OrthographicCamera ?
        _camera_backward_from_view(view) : nothing

    # Reuse scene collection buffers on the shared cache entry so repeated calls do
    # not reallocate mesh/light/instance vectors.
    shared_cache = thread_caches[1]
    meshes = shared_cache.meshes
    mesh_worlds = shared_cache.mesh_worlds
    instanced = shared_cache.instanced
    instanced_worlds = shared_cache.instanced_worlds
    for index in 1:thread_count
        scratch = thread_caches[index]
        _reset_render_cache_scene_refs!(scratch)
        if index > 1
            # Worker caches own numeric scratch only; the first cache owns the
            # scene extraction and material states shared by all workers.
            empty!(scratch.morph_meshes)
            empty!(scratch.skinned_meshes)
            empty!(scratch.instanced_materials)
        end
    end
    _update_scene_lods!(scene, camera)
    group_orders = _collect_render_drawables_worlds_into!(meshes, mesh_worlds, instanced,
                                                          instanced_worlds, scene)
    layer_mask = _object_layer_mask(camera)
    _filter_object_layers!(meshes, mesh_worlds, layer_mask)
    _filter_object_layers!(instanced, instanced_worlds, layer_mask)
    _prepare_scene_environment!(instanced, scene)
    _prepare_instanced_material_states!(shared_cache.instanced_materials, instanced)
    _prepare_morph_render_meshes!(meshes, shared_cache.morph_meshes, shared_cache.morph_positions)
    _append_skinned_render_meshes_worlds!(meshes, mesh_worlds, scene,
                                          shared_cache.skinned, shared_cache.skinned_meshes,
                                          shared_cache.skinned_matrices,
                                          shared_cache.morph_positions; layer_mask=layer_mask)
    _prepare_displaced_render_meshes!(meshes, scene)
    _prepare_scene_environment!(meshes, scene)
    lights = shared_cache.lights
    _collect_lights_into!(lights, scene, layer_mask)
    instanced_material_states = shared_cache.instanced_materials
    for (instanced_slot, im) in pairs(instanced)
        _validate_instanced_mesh(im, "render_tiled!")
        _check_instanced_bump(_instanced_material(im), "render_tiled!")
        _check_instanced_per_face(_instanced_material(im), "render_tiled!")
        (_visible_in_tree(im) && _instanced_triangle_drawable(im)) || continue
        mat = _instanced_material(im)
        (is_transparent_material(mat) && !material_wireframe(mat)) && continue
        _instanced_materials!(instanced_material_states, instanced_slot, im,
                              mat, im.instance_colors)
    end
    opaque_flat, opaque_flat_worlds, _, _ =
        _sorted_opaque_meshes!(shared_cache, meshes, mesh_worlds, view)
    wireframe_items = _tiled_transparent_wireframe_items!(
        shared_cache.transparent_items, meshes, mesh_worlds, instanced,
        instanced_worlds, view, frustum_from_matrix(proj * view),
        (shared_cache.bound_geometries, shared_cache.bounds), group_orders)
    order_count, order_keys = _render_order_buckets(shared_cache.mesh_depths, meshes,
                                                    instanced, (), group_orders)
    try
        _arm_light_world_cache!(lights)
        if active_tiles == 1 || cache === nothing
            # Each band rasterizes directly, as `render_pooled!` does. Caches
            # created for this call alone would pay the record storage on every
            # call, so only caller-supplied caches take the recorded path.
            _run_tiled_direct_bands!(rt, H, active_tiles, thread_count, meshes,
                                     mesh_worlds, instanced, instanced_worlds,
                                     instanced_material_states, lights, camera_position,
                                     proj, view, near, ortho_dir, thread_caches,
                                     wireframe_items, order_keys, order_count)
        else
            # With more bands, flat geometry is shaded and projected once per
            # frame and each band rasterizes the shared records.
            _render_tiled_windows!(rt, H, active_tiles, thread_count, _TILED_WINDOW_FACES,
                                   meshes, mesh_worlds, opaque_flat, opaque_flat_worlds,
                                   instanced, instanced_worlds, instanced_material_states,
                                   lights, camera_position, proj, view, near, ortho_dir,
                                   thread_caches, wireframe_items, order_keys, order_count)
        end
    finally
        _disarm_light_world_cache!(lights)
    end
    return original_target
end
