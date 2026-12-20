# --------------------------------------------------------------------------
# CPU software rasterizer with z-buffer.
# Produces an H×W×3 Float64 image array (RGB, values in [0,1]).
# --------------------------------------------------------------------------

# The per-material fragment operations of MaterialState that the CPU kernels
# apply (WebGLState.setMaterial): the depth comparison (index into
# `_DEPTH_FUNCS` minus one; 3 is LessEqualDepth), the colour mask, three.js
# dithering and the polygon offset. `offset_units` is already `r·units` with
# `r = 2^-24` in window depth. `sample_scale` is the supersampling factor of
# the target (`render_msaa!`, `render_aa`): a GPU runs the fragment shader once
# per output pixel, so dithering hashes the output pixel's gl_FragCoord and the
# polygon offset's slope is per output pixel. `alpha_to_coverage` is the
# material's MaterialState.alpha_to_coverage; it masks samples only on a
# supersampled target (`_coverage_active`).
struct _StencilOps
    func::UInt8
    ref::UInt8
    func_mask::UInt8
    write_mask::UInt8
    fail::UInt8
    z_fail::UInt8
    z_pass::UInt8
end

struct _FragmentOps
    depth_func::UInt8
    color_write::Bool
    dithering::Bool
    polygon_offset::Bool
    offset_factor::Float64
    offset_units::Float64
    sample_scale::Int
    alpha_to_coverage::Bool
    stencil::Union{Nothing,_StencilOps}
end
_FragmentOps(depth_func, color_write, dithering, polygon_offset, offset_factor,
             offset_units, sample_scale, alpha_to_coverage) =
    _FragmentOps(depth_func, color_write, dithering, polygon_offset, offset_factor,
                 offset_units, sample_scale, alpha_to_coverage, nothing)
_FragmentOps(depth_func, color_write, dithering, polygon_offset, offset_factor,
             offset_units) =
    _FragmentOps(depth_func, color_write, dithering, polygon_offset, offset_factor,
                 offset_units, 1, false)
_FragmentOps(depth_func, color_write, dithering, polygon_offset, offset_factor,
             offset_units, sample_scale) =
    _FragmentOps(depth_func, color_write, dithering, polygon_offset, offset_factor,
                 offset_units, sample_scale, false)

const _DEPTH_FUNC_LEQUAL = 0x03
const _DEFAULT_FRAGMENT_OPS = _FragmentOps(_DEPTH_FUNC_LEQUAL, true, false, false, 0.0, 0.0)
# Smallest resolvable window-depth difference: three.js requests a 24-bit depth
# buffer (WebGLRenderer `depth: true`), whose r is 2^-24 (GL ES 3.0 §3.6.5).
const _POLYGON_OFFSET_R = 2.0^-24

function _material_fragment_ops(state::MaterialState, dithers::Bool=true)
    func = UInt8(findfirst(==(state.depth_func), _DEPTH_FUNCS)::Int - 1)
    stencil = state.stencil_write ? _StencilOps(
        UInt8(findfirst(==(state.stencil_func), _DEPTH_FUNCS)::Int - 1),
        state.stencil_ref, state.stencil_func_mask, state.stencil_write_mask,
        UInt8(findfirst(==(state.stencil_fail), _STENCIL_OPS)::Int - 1),
        UInt8(findfirst(==(state.stencil_z_fail), _STENCIL_OPS)::Int - 1),
        UInt8(findfirst(==(state.stencil_z_pass), _STENCIL_OPS)::Int - 1)) : nothing
    return _FragmentOps(func, state.color_write, state.dithering && dithers,
                        state.polygon_offset,
                        state.polygon_offset ? state.polygon_offset_factor : 0.0,
                        state.polygon_offset ? state.polygon_offset_units * _POLYGON_OFFSET_R : 0.0,
                        1, state.alpha_to_coverage, stencil)
end

@inline _default_fragment_ops(ops::_FragmentOps) =
    ops.depth_func === _DEPTH_FUNC_LEQUAL && ops.color_write && !ops.dithering &&
    !ops.polygon_offset && !ops.alpha_to_coverage && ops.stencil === nothing

# Alpha to coverage (MaterialState.alpha_to_coverage) masks samples only when
# the frame is multisampled: GL applies SAMPLE_ALPHA_TO_COVERAGE only with
# sample buffers, and a supersampled target (`render_msaa!`) is the CPU's
# multisampled frame.
@inline _coverage_active(ops::_FragmentOps) =
    ops.alpha_to_coverage && ops.sample_scale > 1

# Whether a fragment of alpha `alpha` covers sample (px, py) of a target
# supersampled `s = ops.sample_scale` times: the sample is the k-th
# (k = j·s + i, with i, j its column and row inside its output pixel) of the
# pixel's n = s² samples, and the sample of rank r covers when
# alpha·(n + 1) ≥ r + 1, so floor(alpha·(n + 1)) samples (at most n) are
# covered. The coverage a given alpha yields is implementation-defined in GL;
# these are the thresholds of SwiftShader, Chromium's software GL, measured on
# three.js r186 under 4x MSAA (test/audit3c_render_parity3.jl). The ranks
# rank(k) = k·g mod n, with g the integer coprime to n nearest above 0.618·n,
# spread consecutive ranks across the grid (for n = 4 the half-covered mask is
# a diagonal).
@inline function _coverage_keep(ops::_FragmentOps, alpha, px::Int, py::Int)
    s = ops.sample_scale
    n = s * s
    k = ((py - 1) % s) * s + (px - 1) % s
    return alpha * (n + 1) >= _coverage_rank(k, n) + 1
end

# Alpha to coverage reaches the triangle kernels as a type-level flag `a2c`.
# Frames without an alpha_to_coverage material run the `Val(false)` code, in
# which `_coverage_on` is the constant `false`, so they compile the call graph
# (and pay the first-call compile time) they had before the field existed;
# `_rasterize_geo_flat!` and `_render_smooth_mesh_loop!` re-enter themselves
# with `Val(true)`, through an inference barrier, only for a material that
# masks samples on this target.
@inline _coverage_on(::Val{false}, ops::_FragmentOps) = false
@inline _coverage_on(::Val{true}, ops::_FragmentOps) = _coverage_active(ops)

@inline function _coverage_rank(k::Int, n::Int)
    g = max(1, round(Int, 0.618 * n))
    while gcd(g, n) != 1
        g += 1
    end
    return (k * g) % n
end

# The material-level checks of alpha_to_coverage (MaterialState). three.js
# replaces the alpha test and the clipping-plane test by a smoothstep over the
# fragment's screen derivative under ALPHA_TO_COVERAGE
# (alphatest_fragment.glsl.js:4-7, clipping_planes_fragment.glsl.js:6-45); the
# CPU kernels form no fwidth of the alpha or the plane distance.
@noinline function _check_alpha_to_coverage(@nospecialize(mat::AbstractMaterial))
    material_alpha_test(mat) > 0.0 && throw(ArgumentError(
        "alpha_to_coverage with alpha_test > 0 takes three.js's smoothstep over fwidth(alpha) (alphatest_fragment.glsl.js), which the renderers do not form; set alpha_test = 0 or alpha_to_coverage = false"))
    isempty(material_clipping_planes(mat)) || throw(ArgumentError(
        "alpha_to_coverage with clipping planes takes three.js's smoothstep over the plane distance's fwidth (clipping_planes_fragment.glsl.js), which the renderers do not form; remove the clipping planes or set alpha_to_coverage = false"))
    return nothing
end

@noinline _throw_alpha_to_coverage_renderer_planes() = throw(ArgumentError(
    "an alpha_to_coverage material cannot be drawn with renderer clipping planes: three.js clips it by a smoothstep over the plane distance's fwidth (clipping_planes_fragment.glsl.js), which the renderers do not form"))

@noinline _throw_alpha_to_coverage_primitive(kind::AbstractString) = throw(ArgumentError(
    "render_msaa! applies alpha_to_coverage to meshes only; a $kind's rasterizer has no sample mask"))

# Every alpha_to_coverage material drawn from `object`'s tree passes
# `_check_alpha_to_coverage`, and with `renderer_planes` (clipping planes of
# the renderer, which clip every material) none may exist. `render!` walks the
# tree only when it has renderer planes; the browser export walks every case.
function _check_alpha_to_coverage_tree(object, renderer_planes::Bool)
    hasproperty(object, :material) &&
        _check_alpha_to_coverage_slot(getproperty(object, :material), renderer_planes)
    for child in get_children(object)
        _check_alpha_to_coverage_tree(child, renderer_planes)
    end
    return nothing
end

# Validate before `render_tiled!` hands the drawables to workers.
@noinline function _check_tiled_fragment_state(meshes, instanced, has_stencil::Bool)
    for mesh in meshes
        _check_alpha_to_coverage_slot(mesh.material, false)
        has_stencil || !_material_stencil_write(mesh.material) || _throw_missing_stencil_buffer()
    end
    for im in instanced
        mat = _instanced_material(im)
        _check_alpha_to_coverage_slot(mat, false)
        has_stencil || !_material_stencil_write(mat) || _throw_missing_stencil_buffer()
    end
    return nothing
end

function _check_alpha_to_coverage_slot(mats::AbstractVector, renderer_planes::Bool)
    for m in mats
        _check_alpha_to_coverage_slot(m, renderer_planes)
    end
    return nothing
end
function _check_alpha_to_coverage_slot(mat, renderer_planes::Bool)
    mat isa AbstractMaterial && _material_alpha_to_coverage(mat) || return nothing
    renderer_planes && _throw_alpha_to_coverage_renderer_planes()
    return _check_alpha_to_coverage(mat)
end

@noinline _material_alpha_to_coverage(mat::AbstractMaterial) =
    material_state(mat).alpha_to_coverage
_material_alpha_to_coverage(_) = false
@noinline _material_stencil_write(mat::AbstractMaterial) = material_state(mat).stencil_write
_material_stencil_write(_) = false

# Shared only by the internal target wrapper for one render. These values are
# fixed after construction; a reference keeps ordinary targets compact.
# `pixel_scale` is the target pixels per output pixel (render_msaa!'s supersampling
# factor; its cached target sets it per call): screen derivatives formed per target pixel
# are scaled by it to the output pixel a GPU differentiates over. A material's
# non-default fragment operations ride in `ops`; the per-frame state stores `nothing`
# there.
mutable struct _RenderViewState{O<:Union{Nothing,_FragmentOps}}
    model::Union{Nothing,Fog,FogExp2}
    view::Mat4{Float64}
    inv_log_far::Float64
    pixel_scale::Float64
    ops::O
end
_RenderViewState(model, view, inv_log_far, pixel_scale::Real=1.0) =
    _RenderViewState{Nothing}(model, view, inv_log_far, Float64(pixel_scale), nothing)
_RenderViewState(model, view, inv_log_far, ops::_FragmentOps) =
    _RenderViewState{_FragmentOps}(model, view, inv_log_far, 1.0, ops)

@inline _render_pixel_scale(::Nothing) = 1.0
@inline _render_pixel_scale(state::_RenderViewState) = state.pixel_scale

# The two concrete states a target can carry (a small union the compiler splits).
const _ViewStates = Union{_RenderViewState{Nothing},_RenderViewState{_FragmentOps}}

@inline _fragment_ops(::Nothing) = _DEFAULT_FRAGMENT_OPS
@inline _fragment_ops(::_RenderViewState{Nothing}) = _DEFAULT_FRAGMENT_OPS
@inline _fragment_ops(state::_RenderViewState{_FragmentOps}) = state.ops

struct RenderTarget{T<:Real}
    width::Int
    height::Int
    color::Array{T, 3}    # H × W × 3 (RGB)
    depth::Matrix{T}      # H × W
    view_state::Union{Nothing,_ViewStates}
    stencil::Union{Nothing,Matrix{UInt8}}

    function RenderTarget{T}(width::Int, height::Int, color::Array{T,3},
                             depth::Matrix{T},
                             view_state::Union{Nothing,_ViewStates}=nothing,
                             stencil::Union{Nothing,Matrix{UInt8}}=nothing) where {T<:Real}
        (width > 0 && height > 0) ||
            throw(ArgumentError("RenderTarget dimensions must be positive"))
        size(color) == (height, width, 3) ||
            throw(ArgumentError(
                "RenderTarget color dimensions must be height×width×3"))
        size(depth) == (height, width) ||
            throw(ArgumentError(
                "RenderTarget depth dimensions must be height×width"))
        stencil === nothing || size(stencil) == (height, width) ||
            throw(ArgumentError("RenderTarget stencil dimensions must be height×width"))
        _render_target_type(T)
        return new{T}(width, height, color, depth, view_state, stencil)
    end
end

@inline _scene_render_fog(scene::Scene) = scene.fog
function _scene_render_fog(object::AbstractObject3D)
    parent=get_parent(object)
    return parent===nothing ? nothing : _scene_render_fog(parent)
end

@inline function _with_render_state(target::RenderTarget{T}, model, view::Mat4,
                                    inv_log_far::Float64=0.0) where {T}
    model === nothing && iszero(inv_log_far) && return target
    model === nothing || _validate_fog(model)
    # A supersampled target (`_supersampled_target`, `_render_msaa_target`) keeps its
    # fragment scale and pixel scale.
    prior = target.view_state
    scale = _render_pixel_scale(prior)
    state = prior isa _RenderViewState{_FragmentOps} ?
        _RenderViewState{_FragmentOps}(model, convert(Mat4{Float64}, view), inv_log_far,
                                       scale, prior.ops) :
        _RenderViewState(model, convert(Mat4{Float64}, view), inv_log_far, scale)
    return RenderTarget{T}(target.width, target.height, target.color, target.depth,
                           state, target.stencil)
end

# `target`, a frame `scale`× the output resolution in each direction, marked so
# that dithering and the polygon offset slope follow the output pixels
# (`_FragmentOps.sample_scale`).
function _supersampled_target(target::RenderTarget{T}, scale::Int) where {T}
    ops = _FragmentOps(_DEPTH_FUNC_LEQUAL, true, false, false, 0.0, 0.0, scale)
    # The geometryRoughness pixel scale stays what the caller set (`_render_msaa_target`).
    state = _RenderViewState{_FragmentOps}(nothing, Mat4{Float64}(), 0.0,
                                           _render_pixel_scale(target.view_state), ops)
    return RenderTarget{T}(target.width, target.height, target.color, target.depth,
                           state, target.stencil)
end

@inline _has_render_fog(::Nothing) = false
@inline _has_render_fog(state::_RenderViewState) = state.model !== nothing

# three.js MeshDepthMaterial and MeshNormalMaterial have no `fog` property, so
# WebGLPrograms sets useFog false and their shaders (depth.glsl.js,
# meshnormal.glsl.js) include no fog chunk: scene fog never reaches them. Their
# meshes draw into the target without the fog model, keeping its depth encoding.
# A material with `fog = false` is drawn the same way (WebGLPrograms.js:
# `fog: !!fog && material.fog`).
@inline _material_has_no_fog(mat) =
    mat isa Union{MeshDepthMaterial,MeshNormalMaterial} || !_material_fog_flag(mat)

@noinline _material_fog_flag(mat::AbstractMaterial) = material_state(mat).fog
@inline _material_fog_flag(_) = true

# The target a material draws into: without the scene fog when the material has
# none, and carrying the material's fragment operations when they differ from
# the defaults. Materials with the default state reuse `rt` unchanged.
@inline function _material_fog_target(rt::RenderTarget, mat)
    target = _material_has_no_fog(mat) ? _fogless_target(rt) : rt
    _material_has_fragment_ops(mat) || return target
    return _with_fragment_ops(target, _material_ops(mat))
end

@noinline _material_has_fragment_ops(mat::AbstractMaterial) =
    !_default_fragment_ops(_material_ops(mat))
@inline _material_has_fragment_ops(_) = false
@inline function _material_ops(mat::AbstractMaterial)
    state = material_state(mat)
    state.alpha_to_coverage && Base.inferencebarrier(_check_alpha_to_coverage)(mat)
    return _material_fragment_ops(state, _material_shader_dithers(mat))
end

function _with_fragment_ops(rt::RenderTarget{T}, ops::_FragmentOps) where {T}
    ops.stencil === nothing || rt.stencil !== nothing || _throw_missing_stencil_buffer()
    state = rt.view_state
    # The target's supersampling factor applies to the material's operations.
    scale = _fragment_ops(state).sample_scale
    scale == ops.sample_scale ||
        (ops = _FragmentOps(ops.depth_func, ops.color_write, ops.dithering,
                            ops.polygon_offset, ops.offset_factor, ops.offset_units,
                            scale, ops.alpha_to_coverage, ops.stencil))
    new_state = state === nothing ?
        _fragment_view_state(nothing, Mat4{Float64}(), 0.0, 1.0, ops) :
        _fragment_view_state(state.model, state.view, state.inv_log_far, state.pixel_scale, ops)
    return RenderTarget{T}(rt.width, rt.height, rt.color, rt.depth, new_state, rt.stencil)
end

# Adjacent draws (and every band replaying them) often use the same non-default
# fragment state. Remember one wrapper in the worker's task-local call table.
# Never change a wrapper in place: an enclosing draw can still be using it.
function _fragment_view_state(model, view, inv_log_far, pixel_scale, ops)
    slot = _material_call_slot(Tuple{_RenderViewState{_FragmentOps}})
    if isdefined(slot, :args)
        prior = slot.args[1]
        prior.ops === ops && prior.model === model && prior.view === view &&
            prior.inv_log_far === inv_log_far && prior.pixel_scale === pixel_scale &&
            return prior
    end
    state = _RenderViewState{_FragmentOps}(model, view, inv_log_far, pixel_scale, ops)
    slot.args = (state,)
    return state
end

@noinline _throw_missing_stencil_buffer() = throw(ArgumentError(
    "a material with stencil_write=true needs a RenderTarget created with stencil=true"))

# GL polygon offset (GL ES 3.0 §3.6.5) for one filled triangle: every fragment
# depth moves by `factor·DZ + r·units` in window depth, with DZ the largest
# window-space depth slope per pixel, and the result is clamped to the depth
# range (window [0, 1], NDC [-1, 1]) after the far-plane clip, which tests the
# depth without the offset. The CPU depth is NDC z (window depth `(z + 1)/2`),
# so the returned offset, constant per triangle, is twice the window offset.
# On a supersampled target the slope per output pixel is `sample_scale` times
# the slope per sample. With the logarithmic depth encoding (perspective
# cameras) three.js writes gl_FragDepth in logdepthbuf_fragment.glsl.js, which
# replaces the offset rasterized depth, so the offset has no effect there.
@inline function _polygon_offset(state, s1x, s1y, z1, s2x, s2y, z2, s3x, s3y, z3)
    ops = _fragment_ops(state)
    ops.polygon_offset || return 0.0
    state !== nothing && !iszero(state.inv_log_far) && return 0.0
    area = (s2x - s1x) * (s3y - s1y) - (s3x - s1x) * (s2y - s1y)
    (isfinite(area) && !iszero(area)) || return 0.0
    dzdx = ((z2 - z1) * (s3y - s1y) - (z3 - z1) * (s2y - s1y)) / area
    dzdy = ((z3 - z1) * (s2x - s1x) - (z2 - z1) * (s3x - s1x)) / area
    # dz/dx and dz/dy are NDC slopes (twice the window slopes), so the slope
    # term needs no rescaling and the units term doubles.
    offset = ops.offset_factor * ops.sample_scale * max(abs(dzdx), abs(dzdy)) +
             2.0 * ops.offset_units
    isfinite(offset) || return 0.0
    return Float64(offset)
end

@inline _offset_depth(z, offset::Float64) =
    iszero(offset) ? z : clamp(z + offset, -one(z), one(z))

# three.js dithering (dithering_pars_fragment.glsl.js) on an output colour: the
# hash `rand(gl_FragCoord.xy)` (common.glsl.js) in single precision, as the GPU
# evaluates it, picks a shift between ±(0.5, -0.5, 0.5)/255. three.js adds it
# to the sRGB-encoded fragment colour (it runs after colorspace_fragment), so a
# linear CPU colour is encoded, shifted and decoded again.
@inline function _dither_rand(x::Float32, y::Float32)
    dt = x * 12.9898f0 + y * 78.233f0
    pi32 = Float32(π)
    sn = dt - pi32 * floor(dt / pi32)
    v = sin(sn) * 43758.5453f0
    return v - floor(v)
end

@inline function _dither_color(c::Color3, px::Int, py::Int, height::Int)
    g = Float64(_dither_rand(Float32(px - 0.5), Float32(height - py + 0.5)))
    shift = (1.0 - 2.0 * g) * (0.5 / 255.0)
    return Color3(srgb_to_linear(linear_to_srgb(c.r) + shift),
                  srgb_to_linear(linear_to_srgb(c.g) - shift),
                  srgb_to_linear(linear_to_srgb(c.b) + shift))
end

# On a supersampled target every sample of an output pixel takes that pixel's
# gl_FragCoord (the GPU shades once per pixel under multisampling).
@inline function _fragment_color(ops::_FragmentOps, c::Color3, px::Int, py::Int,
                                 height::Int)
    ops.dithering || return c
    s = ops.sample_scale
    s == 1 && return _dither_color(c, px, py, height)
    return _dither_color(c, (px - 1) ÷ s + 1, (py - 1) ÷ s + 1, height ÷ s)
end

# `rt` without its fog model, keeping its depth encoding.
@inline function _fogless_target(rt::RenderTarget{T}) where {T}
    state = rt.view_state
    _has_render_fog(state) || return rt
    # A lit material with `fog = false` draws fogless too and reads the pixel scale
    # (geometryRoughness), so the state stays unless it carries nothing but the fog.
    unfogged = iszero(state.inv_log_far) && state.ops === nothing &&
               state.pixel_scale == 1.0 ? nothing :
        _RenderViewState(nothing, state.view, state.inv_log_far, state.pixel_scale,
                         state.ops)
    return RenderTarget{T}(rt.width, rt.height, rt.color, rt.depth, unfogged, rt.stencil)
end

@inline _render_encoded_depth(::Nothing, ndc_z, w) = ndc_z
@inline _render_encoded_depth(state::_RenderViewState, ndc_z, w) =
    iszero(state.inv_log_far) ? ndc_z : _encode_log_depth(w, state.inv_log_far)

@inline _camera_log_depth_factor(camera::AbstractCamera, enabled::Bool) =
    enabled && camera isa PerspectiveCamera ? _inverse_log_depth_far(_camera_far(camera)) : 0.0

@inline function _render_fog_factor(model::Fog,depth)
    amount=clamp((depth-model.near)/(model.far-model.near),0.0,1.0)
    return amount*amount*(3.0-2.0amount)
end
@inline function _render_fog_factor(model::FogExp2,depth)
    iszero(model.density) && return 0.0
    optical_depth=max(depth,0.0)*model.density
    return -expm1(-(optical_depth*optical_depth))
end
@inline _render_fog_color(::Nothing,color::Color3,depth::Real) = color
@inline function _render_fog_color(state::_RenderViewState,color::Color3,depth::Real)
    state.model === nothing && return color
    factor=_render_fog_factor(state.model,depth)
    return _stable_color_lerp(color,state.model.color,factor)
end
@inline _render_fog_color(::Nothing,color::Color3,position::Vec3) = color
@inline function _render_fog_color(state::_RenderViewState,color::Color3,position::Vec3)
    state.model === nothing && return color
    return _render_fog_color(state,color,-mat4_transform_point(state.view,position).z)
end

RenderTarget(width::Int, height::Int, color::Array{T,3},
             depth::Matrix{T}) where {T<:Real} =
    RenderTarget{T}(width, height, color, depth)

@inline function _render_checked_mul(a::Int, b::Int, label::AbstractString)
    (a >= 0 && b >= 0) || throw(ArgumentError("$label must be non-negative"))
    try
        return Base.checked_mul(a, b)
    catch err
        err isa OverflowError || rethrow()
        throw(ArgumentError("$label is too large"))
    end
end

function _render_target_type(::Type{T}) where {T}
    (T <: Real && isconcretetype(T)) ||
        throw(ArgumentError("RenderTarget element type must be a concrete Real type"))
    infinity = try
        T(Inf)
    catch
        throw(ArgumentError(
            "RenderTarget element type must represent positive infinity"))
    end
    valid_infinity = try
        infinity isa T && isinf(infinity) && infinity > zero(infinity)
    catch
        false
    end
    valid_infinity ||
        throw(ArgumentError(
            "RenderTarget element type must represent positive infinity"))
    return infinity
end

function RenderTarget(width::Int, height::Int; T=Float64, stencil::Bool=false)
    (width > 0 && height > 0) || throw(ArgumentError("RenderTarget dimensions must be positive"))
    T isa Type ||
        throw(ArgumentError("RenderTarget element type must be a concrete Real type"))
    infinity = _render_target_type(T)
    pixels = _render_checked_mul(width, height, "RenderTarget pixel count")
    _render_checked_mul(pixels, 3, "RenderTarget color element count")
    color = zeros(T, height, width, 3)
    depth = fill(infinity, height, width)
    stencil_buffer = stencil ? zeros(UInt8, height, width) : nothing
    RenderTarget{T}(width, height, color, depth, nothing, stencil_buffer)
end

function clear!(rt::RenderTarget, bg::Color3)
    isfinite(bg.r) && isfinite(bg.g) && isfinite(bg.b) ||
        throw(ArgumentError("render background must have finite components"))
    rt.color[:, :, 1] .= bg.r
    rt.color[:, :, 2] .= bg.g
    rt.color[:, :, 3] .= bg.b
    rt.depth .= eltype(rt.depth)(Inf)
    rt.stencil === nothing || fill!(rt.stencil, 0x00)
    return rt.depth
end

# Scissor-limited clear: only the pixel rectangle [xlo:xhi, ylo:yhi] (inclusive,
# 1-based, already clamped to the buffer) is cleared. Pixels outside the scissor
# rectangle are left untouched, matching three.js `setScissor` + `setScissorTest`
# behaviour where clears are restricted to the scissor box. The full-frame
# `clear!` above is unchanged and is used when scissor testing is off.
function clear_rect!(rt::RenderTarget, bg::Color3, xlo::Int, xhi::Int, ylo::Int, yhi::Int)
    (xhi < xlo || yhi < ylo) && return rt
    isfinite(bg.r) && isfinite(bg.g) && isfinite(bg.b) ||
        throw(ArgumentError("render background must have finite components"))
    @inbounds for px in xlo:xhi, py in ylo:yhi
        rt.color[py, px, 1] = bg.r
        rt.color[py, px, 2] = bg.g
        rt.color[py, px, 3] = bg.b
        rt.depth[py, px] = eltype(rt.depth)(Inf)
    end
    if rt.stencil !== nothing
        fill!(view(rt.stencil, ylo:yhi, xlo:xhi), 0x00)
    end
    return rt
end

@inline function _saturating_add_int(a::Int, b::Int)
    if b > 0 && a > typemax(Int) - b
        return typemax(Int)
    elseif b < 0 && a < typemin(Int) - b
        return typemin(Int)
    end
    return a + b
end

function _scissor_bounds(rt::RenderTarget, scissor::NTuple{4,Int})
    sxr, syr, swr, shr = scissor
    xlo = max(1, _saturating_add_int(sxr, 1))
    xhi = min(rt.width, _saturating_add_int(sxr, swr))
    ylo = max(1, _saturating_add_int(syr, 1))
    yhi = min(rt.height, _saturating_add_int(syr, shr))
    return xlo, xhi, ylo, yhi
end

function _intersect_scissor(a::NTuple{4,Int}, b::NTuple{4,Int})
    ax, ay, aw, ah = a
    bx, by, bw, bh = b
    x0 = max(ax, bx); y0 = max(ay, by)
    x1 = min(_saturating_add_int(ax, aw), _saturating_add_int(bx, bw))
    y1 = min(_saturating_add_int(ay, ah), _saturating_add_int(by, bh))
    (x1 <= x0 || y1 <= y0) && return nothing
    return (x0, y0, x1 - x0, y1 - y0)
end

@inline _camera_near(c::AbstractCamera) = c.near
@inline _camera_far(c::AbstractCamera) = c.far
@inline _mesh_geometry(mesh::Mesh)::BufferGeometry = mesh.geometry
@inline _mesh_material(mesh::Mesh)::AbstractMaterial = mesh.material

# Logarithmic depth encoding (three.js `logarithmicDepthBuffer`, interpolated-
# varying fallback). Given the clip-space `w` of a vertex (for a perspective
# camera, `w` is the positive view-space distance to the camera plane), encode
#
#     z_log = log2(max(1e-6, w + 1)) / log2(far + 1)
#
# `inv_log_far = 1 / log2(far + 1)` is precomputed once per frame. The encoding is
# monotonically increasing in distance and lands in roughly [0, 1] for w in
# [0, far], so the existing "smaller depth wins" z-test (`z < depth`) keeps the
# nearer fragment exactly as with NDC z. Spreading precision logarithmically keeps
# usable resolution across very large far/near ratios where linear NDC z collapses
# almost entirely onto the far plane. Three.js without `EXT_frag_depth`
# interpolates this value as a vertex varying; this rasterizer matches that by
# encoding per clipped vertex and letting the barycentric depth interpolation
# carry the encoded value, so no per-fragment log is required.
@inline _encode_log_depth(w, inv_log_far) = log2(max(1.0e-6, w + 1.0)) * inv_log_far

# An infinite far plane has no finite normalization distance. Use the largest
# representable view distance so finite clip-space w values retain a monotone
# encoded depth in [0, 1] instead of all collapsing to zero.
@inline function _inverse_log_depth_far(far::Float64)
    normalization_far = isinf(far) ? floatmax(Float64) : far
    return 1.0 / log2(normalization_far + 1.0)
end

# Intersect view-space edge a→b with the near plane (view-space z = -near).
@inline function _clip_intersect_near(a::Vec4, b::Vec4, near)
    t = (-near - a.z) / (b.z - a.z)
    Vec4(a.x + t*(b.x - a.x), a.y + t*(b.y - a.y),
         a.z + t*(b.z - a.z), a.w + t*(b.w - a.w))
end

# Sutherland–Hodgman clip of a convex view-space polygon against the near plane,
# keeping the half-space z ≤ -near (in front of the camera's near plane). Writes
# the clipped vertices into `out` (reused buffer) and returns its length.
# Crossing points are always interpolated from the kept vertex toward the
# clipped one, so the two triangles sharing an edge produce the bitwise same
# vertex there and their clipped edges meet without a crack or overlap.
function _clip_near!(out::Vector{Vec4{T}}, verts::Vector{Vec4{T}}, n::Int, near) where T
    empty!(out)
    @inbounds for i in 1:n
        cur = verts[i]
        prv = verts[i == 1 ? n : i - 1]
        cur_in = cur.z <= -near
        prv_in = prv.z <= -near
        if cur_in
            prv_in || push!(out, _clip_intersect_near(cur, prv, near))
            push!(out, cur)
        elseif prv_in
            push!(out, _clip_intersect_near(prv, cur, near))
        end
    end
    return length(out)
end

# Shared empty/zero constants so the no-clip path threads typed defaults without
# allocating per call.
const _NO_PLANES = Plane{Float64}[]
const _ZERO_V3 = Vec3(0.0, 0.0, 0.0)
const _ZERO_V2 = Vec2(0.0, 0.0)
const _EMPTY_INT_STAMP = zeros(Int, 0, 0)

@inline _inside_far_clip(z) = isfinite(z) && z <= one(z)

# The depth test compares at the target's depth precision, as a GPU compares a
# fragment depth quantized to its depth-buffer format; without the conversion a
# Float32 target would decide coplanar surfaces by how rounding moved the stored
# depth. The comparison is three.js's default LessEqualDepth (Material.js:211,
# applied by WebGLState.js:769), so of two surfaces at exactly equal depth the
# one drawn later is kept. Meshes, wireframes, lines, points and sprites all
# use this one test.
@inline _depth_passes(depth::AbstractMatrix{T}, z, py::Int, px::Int) where {T} =
    convert(T, z) <= @inbounds(depth[py, px])
# A material's `depth_func` (WebGLState.setFunc): `func` indexes `_DEPTH_FUNCS`
# from 0 (never, always, less, lequal, equal, gequal, greater, notequal).
@inline function _depth_passes(depth::AbstractMatrix{T}, z, py::Int, px::Int,
                               func::UInt8) where {T}
    func === _DEPTH_FUNC_LEQUAL && return _depth_passes(depth, z, py, px)
    return _fragment_compare(convert(T, z), @inbounds(depth[py, px]), func)
end

@inline function _fragment_compare(incoming, stored, func::UInt8)
    func === 0x00 && return false
    func === 0x01 && return true
    func === 0x02 && return incoming < stored
    func === 0x03 && return incoming <= stored
    func === 0x04 && return incoming == stored
    func === 0x05 && return incoming >= stored
    func === 0x06 && return incoming > stored
    return incoming != stored
end

@inline function _stencil_update(op::UInt8, stored::UInt8, ref::UInt8)
    op === 0x01 && return 0x00
    op === 0x02 && return ref
    op === 0x03 && return stored === 0xff ? stored : stored + 0x01
    op === 0x04 && return stored === 0x00 ? stored : stored - 0x01
    op === 0x05 && return ~stored
    op === 0x06 && return stored + 0x01
    return stored - 0x01
end

# Called only after fragment clipping, alpha discard and the sample mask.
@inline function _fragment_passes!(rt, ops::_FragmentOps, depth_passed::Bool,
                                   py::Int, px::Int)
    stencil = ops.stencil
    stencil === nothing && return depth_passed
    buffer = rt.stencil::Matrix{UInt8}
    stored = @inbounds buffer[py, px]
    stencil_passed = _fragment_compare(stencil.ref & stencil.func_mask,
                                       stored & stencil.func_mask, stencil.func)
    op = stencil_passed ? (depth_passed ? stencil.z_pass : stencil.z_fail) : stencil.fail
    mask = stencil.write_mask
    if op !== 0x00 && mask !== 0x00
        updated = _stencil_update(op, stored, stencil.ref)
        @inbounds buffer[py, px] = (updated & mask) | (stored & ~mask)
    end
    return stencil_passed && depth_passed
end
@inline _inside_near_clip(z) = isfinite(z) && z >= -one(z)

struct _CombinedClippingPlanes{G,M}
    global_planes::G
    material_planes::M
    # MaterialState.clip_intersection: the material planes clip a fragment
    # only when it is outside all of them (clipping_planes_fragment.glsl.js).
    intersection::Bool
end
_CombinedClippingPlanes(global_planes, material_planes) =
    _CombinedClippingPlanes(global_planes, material_planes, false)

Base.isempty(planes::_CombinedClippingPlanes) =
    isempty(planes.global_planes) && isempty(planes.material_planes)

# A fragment lies on the "kept" side of every clipping plane when its signed
# distance is non-negative for all of them (three.js `clippingPlanes`: a plane
# clips away the half-space on the negative side of its normal). With no planes
# this is a no-op. `wp` is the fragment's interpolated world position.
@inline function _clip_keep(planes, wp::Vec3)
    @inbounds for pl in planes
        plane_distance_to_point(pl, wp) < 0 && return false
    end
    return true
end

@inline function _clip_keep(planes::_CombinedClippingPlanes, wp::Vec3)
    _clip_keep(planes.global_planes, wp) || return false
    planes.intersection || return _clip_keep(planes.material_planes, wp)
    @inbounds for pl in planes.material_planes
        plane_distance_to_point(pl, wp) < 0 || return true
    end
    return false
end

# Rasterize one screen-space triangle (flat color) with z-buffer. `ylo`/`yhi`
# and `xlo`/`xhi` clamp the scanline/column range so a tiled renderer can restrict
# output to a band and so scissor testing can restrict output to a pixel box.
# When `clipping_planes` is non-empty, each fragment's world position is
# barycentrically interpolated from the triangle's world vertices `wp1/wp2/wp3`
# and the fragment is discarded if it falls on the negative side of any plane.
@inline function _rasterize_tri!(rt::RenderTarget, s1x, s1y, z1, s2x, s2y, z2,
                                 s3x, s3y, z3, fc::Color3, ylo::Int=1, yhi::Int=typemax(Int);
                                 xlo::Int=1, xhi::Int=typemax(Int),
                                 clipping_planes=_NO_PLANES,
                                 wp1::Vec3=_ZERO_V3, wp2::Vec3=_ZERO_V3, wp3::Vec3=_ZERO_V3,
                                 iw1::Float64=1.0, iw2::Float64=1.0, iw3::Float64=1.0,
                                 depth_test::Bool=true, depth_write::Bool=true,
                                 alpha_test::Float64=0.0, alpha_base::Float64=1.0,
                                 albedo_map=nothing, alpha_map=nothing,
                                 uv1::Vec2=_ZERO_V2, uv2::Vec2=_ZERO_V2, uv3::Vec2=_ZERO_V2,
                                 uv2_1::Vec2=_ZERO_V2, uv2_2::Vec2=_ZERO_V2, uv2_3::Vec2=_ZERO_V2,
                                 a2c::Val=Val(false))
    W, H = rt.width, rt.height
    area = edge_function(s1x, s1y, s2x, s2y, s3x, s3y)
    abs(area) < 1e-10 && return nothing
    ops = _fragment_ops(rt.view_state)
    zoff = _polygon_offset(rt.view_state, s1x, s1y, z1, s2x, s2y, z2,
                           s3x, s3y, z3)
    # Skip triangles with non-finite screen coords, and clamp extreme-but-finite
    # extents into the buffer (in float) before the Int conversion, so an
    # off-screen/degenerate vertex contributes nothing instead of an InexactError.
    (isfinite(s1x) && isfinite(s1y) && isfinite(s2x) && isfinite(s2y) &&
     isfinite(s3x) && isfinite(s3y)) || return nothing
    fW, fH = Float64(W), Float64(H)
    inv_area = 1.0 / area
    edge0 = _canonical_edge(s2x, s2y, s3x, s3y)
    edge1 = _canonical_edge(s3x, s3y, s1x, s1y)
    edge2 = _canonical_edge(s1x, s1y, s2x, s2y)
    min_x = max(floor(Int, clamp(min(s1x, s2x, s3x), 1.0, fW)), 1, xlo)
    max_x = min(ceil(Int, clamp(max(s1x, s2x, s3x), 1.0, fW)), W, xhi)
    min_y = max(floor(Int, clamp(min(s1y, s2y, s3y), 1.0, fH)), 1, ylo)
    max_y = min(ceil(Int, clamp(max(s1y, s2y, s3y), 1.0, fH)), H, yhi)
    has_clip = !isempty(clipping_planes)
    has_fog = _has_render_fog(rt.view_state)
    has_alpha = _needs_fragment_alpha(alpha_test, alpha_base, albedo_map, alpha_map)
    coverage = _coverage_on(a2c, ops)
    @inbounds for px in min_x:max_x
        for py in min_y:max_y
            cx = px - 0.5
            cy = py - 0.5
            w0 = _canonical_edge_value(edge0, cx, cy) * inv_area
            w1 = _canonical_edge_value(edge1, cx, cy) * inv_area
            w2 = _canonical_edge_value(edge2, cx, cy) * inv_area
            if w0 >= 0 && w1 >= 0 && w2 >= 0
                fragment_color = fc
                z = w0 * z1 + w1 * z2 + w2 * z3
                _inside_far_clip(z) || continue
                z = _offset_depth(z, zoff)
                depth_passed = !depth_test || _depth_passes(rt.depth, z, py, px, ops.depth_func)
                if depth_passed || ops.stencil !== nothing
                    if has_clip || has_alpha || has_fog
                        # Perspective-correct world position (weight by 1/w).
                        iw = w0*iw1 + w1*iw2 + w2*iw3
                        a0 = w0*iw1/iw; a1 = w1*iw2/iw; a2 = w2*iw3/iw
                        if has_clip || has_fog
                            wp = Vec3(a0*wp1.x + a1*wp2.x + a2*wp3.x,
                                      a0*wp1.y + a1*wp2.y + a2*wp3.y,
                                      a0*wp1.z + a1*wp2.z + a2*wp3.z)
                            has_clip && !_clip_keep(clipping_planes, wp) && continue
                            has_fog && (fragment_color = _render_fog_color(rt.view_state,fc,wp))
                        end
                        if has_alpha
                            u = a0*uv1.x + a1*uv2.x + a2*uv3.x
                            v = a0*uv1.y + a1*uv2.y + a2*uv3.y
                            u2 = a0*uv2_1.x + a1*uv2_2.x + a2*uv2_3.x
                            v2 = a0*uv2_1.y + a1*uv2_2.y + a2*uv2_3.y
                            frag_alpha = _fragment_alpha(alpha_base, albedo_map, alpha_map,
                                                         u, v, u2, v2)
                            frag_alpha >= alpha_test || continue
                            coverage && !_coverage_keep(ops, frag_alpha, px, py) && continue
                        end
                    end
                    _fragment_passes!(rt, ops, depth_passed, py, px) || continue
                    depth_write && (rt.depth[py, px] = z)
                    if ops.color_write
                        fragment_color = _fragment_color(ops, fragment_color, px, py, H)
                        rt.color[py, px, 1] = fragment_color.r
                        rt.color[py, px, 2] = fragment_color.g
                        rt.color[py, px, 3] = fragment_color.b
                    end
                end
            end
        end
    end
    return nothing
end

@inline function _rasterize_tri_alpha!(rt::RenderTarget,
        s1x, s1y, z1, s2x, s2y, z2, s3x, s3y, z3, fc::Color3,
        ylo::Int, yhi::Int, xlo::Int, xhi::Int, clipping_planes,
        wp1::Vec3, wp2::Vec3, wp3::Vec3,
        iw1::Float64, iw2::Float64, iw3::Float64,
        depth_test::Bool, depth_write::Bool,
        alpha_test::Float64, alpha_base::Float64, albedo_map, alpha_map,
        uv1::Vec2, uv2::Vec2, uv3::Vec2,
        uv2_1::Vec2, uv2_2::Vec2, uv2_3::Vec2, a2c::Val=Val(false))
    W, H = rt.width, rt.height
    area = edge_function(s1x, s1y, s2x, s2y, s3x, s3y)
    abs(area) < 1e-10 && return nothing
    ops = _fragment_ops(rt.view_state)
    zoff = _polygon_offset(rt.view_state, s1x, s1y, z1, s2x, s2y, z2,
                           s3x, s3y, z3)
    (isfinite(s1x) && isfinite(s1y) && isfinite(s2x) && isfinite(s2y) &&
     isfinite(s3x) && isfinite(s3y)) || return nothing
    fW, fH = Float64(W), Float64(H)
    inv_area = 1.0 / area
    edge0 = _canonical_edge(s2x, s2y, s3x, s3y)
    edge1 = _canonical_edge(s3x, s3y, s1x, s1y)
    edge2 = _canonical_edge(s1x, s1y, s2x, s2y)
    min_x = max(floor(Int, clamp(min(s1x, s2x, s3x), 1.0, fW)), 1, xlo)
    max_x = min(ceil(Int, clamp(max(s1x, s2x, s3x), 1.0, fW)), W, xhi)
    min_y = max(floor(Int, clamp(min(s1y, s2y, s3y), 1.0, fH)), 1, ylo)
    max_y = min(ceil(Int, clamp(max(s1y, s2y, s3y), 1.0, fH)), H, yhi)
    has_clip = !isempty(clipping_planes)
    has_fog = _has_render_fog(rt.view_state)
    coverage = _coverage_on(a2c, ops)
    @inbounds for px in min_x:max_x
        for py in min_y:max_y
            cx = px - 0.5
            cy = py - 0.5
            w0 = _canonical_edge_value(edge0, cx, cy) * inv_area
            w1 = _canonical_edge_value(edge1, cx, cy) * inv_area
            w2 = _canonical_edge_value(edge2, cx, cy) * inv_area
            if w0 >= 0 && w1 >= 0 && w2 >= 0
                fragment_color = fc
                z = w0 * z1 + w1 * z2 + w2 * z3
                _inside_far_clip(z) || continue
                z = _offset_depth(z, zoff)
                depth_passed = !depth_test || _depth_passes(rt.depth, z, py, px, ops.depth_func)
                if depth_passed || ops.stencil !== nothing
                    iw = w0*iw1 + w1*iw2 + w2*iw3
                    a0 = w0*iw1/iw; a1 = w1*iw2/iw; a2 = w2*iw3/iw
                    if has_clip || has_fog
                        wp = Vec3(a0*wp1.x + a1*wp2.x + a2*wp3.x,
                                  a0*wp1.y + a1*wp2.y + a2*wp3.y,
                                  a0*wp1.z + a1*wp2.z + a2*wp3.z)
                        has_clip && !_clip_keep(clipping_planes, wp) && continue
                            has_fog && (fragment_color = _render_fog_color(rt.view_state,fc,wp))
                    end
                    u = a0*uv1.x + a1*uv2.x + a2*uv3.x
                    v = a0*uv1.y + a1*uv2.y + a2*uv3.y
                    u2 = a0*uv2_1.x + a1*uv2_2.x + a2*uv2_3.x
                    v2 = a0*uv2_1.y + a1*uv2_2.y + a2*uv2_3.y
                    frag_alpha = _fragment_alpha(alpha_base, albedo_map, alpha_map,
                                                 u, v, u2, v2)
                    frag_alpha >= alpha_test || continue
                    coverage && !_coverage_keep(ops, frag_alpha, px, py) && continue
                    _fragment_passes!(rt, ops, depth_passed, py, px) || continue
                    depth_write && (rt.depth[py, px] = z)
                    if ops.color_write
                        fragment_color = _fragment_color(ops, fragment_color, px, py, H)
                        rt.color[py, px, 1] = fragment_color.r
                        rt.color[py, px, 2] = fragment_color.g
                        rt.color[py, px, 3] = fragment_color.b
                    end
                end
            end
        end
    end
    return nothing
end

# ==========================================================================
# Smooth (per-pixel) shading path.
# Per-vertex world position and normal are interpolated perspective-correctly
# and the shading model is evaluated at every covered pixel, matching three.js
# smooth shading. Faces whose vertices share a normal (sphere, cylinder, …)
# render smoothly; faces with per-face normals (box) stay flat-faceted.
# ==========================================================================

struct ShadeVtx
    vp::Vec4{Float64}   # view-space position (for near-plane clipping)
    wp::Vec3{Float64}   # world-space position
    wn::Vec3{Float64}   # world-space normal (unnormalised; normalised per pixel)
    uv::Vec2{Float64}   # texture coordinate (for per-pixel material maps)
    uv2::Vec2{Float64}  # secondary texture coordinate (AO/light maps)
    vc::Color3{Float64} # vertex color factor (for material vertex_colors)
end

@inline function _lerp_shadevtx(a::ShadeVtx, b::ShadeVtx, t)
    ShadeVtx(Vec4(a.vp.x + t*(b.vp.x - a.vp.x), a.vp.y + t*(b.vp.y - a.vp.y),
                  a.vp.z + t*(b.vp.z - a.vp.z), a.vp.w + t*(b.vp.w - a.vp.w)),
             Vec3(a.wp.x + t*(b.wp.x - a.wp.x), a.wp.y + t*(b.wp.y - a.wp.y), a.wp.z + t*(b.wp.z - a.wp.z)),
             Vec3(a.wn.x + t*(b.wn.x - a.wn.x), a.wn.y + t*(b.wn.y - a.wn.y), a.wn.z + t*(b.wn.z - a.wn.z)),
             Vec2(a.uv.x + t*(b.uv.x - a.uv.x), a.uv.y + t*(b.uv.y - a.uv.y)),
             Vec2(a.uv2.x + t*(b.uv2.x - a.uv2.x), a.uv2.y + t*(b.uv2.y - a.uv2.y)),
             Color3(a.vc.r + t*(b.vc.r - a.vc.r),
                    a.vc.g + t*(b.vc.g - a.vc.g),
                    a.vc.b + t*(b.vc.b - a.vc.b)))
end

@inline function _vertex_color(attr::BufferAttribute, vi)
    s = attr.item_size
    b = (vi - 1) * s
    d = attr.data
    Color3(d[b + 1], d[b + 2], d[b + 3])
end

@inline function _shade_vertex(geo, vi::Int, world_mat::Mat4, normal_mat::Mat4,
                               modelview::Mat4, has_normals::Bool, fallback_n::Vec3,
                               has_uvs::Bool, uv2_attr, use_vertex_colors::Bool,
                               color_attr)
    v = get_vertex(geo, vi)
    nrm = has_normals ? get_normal(geo, vi) : fallback_n
    wp = mat4_transform_point(world_mat, v)
    wn = mat4_transform_direction(normal_mat, nrm)
    vp = mat4_transform_vec4(modelview, Vec4(v.x, v.y, v.z, 1.0))
    uv = has_uvs ? Vec2(geo.uvs[(vi - 1) * 2 + 1], geo.uvs[(vi - 1) * 2 + 2]) : Vec2(0.0, 0.0)
    uv2 = uv2_attr === nothing ? uv : Vec2(_vertex_uv_attr(uv2_attr, vi)...)
    vc = use_vertex_colors ? _vertex_color(color_attr, vi) : Color3(1.0, 1.0, 1.0)
    ShadeVtx(vp, wp, wn, uv, uv2, vc)
end

# World tangents and bitangents (three.js vTangent, vBitangent) of a face's vertices, from
# the shaded vertices `tri` (their world normals).
@inline function _face_vertex_tangents(tangents::BufferAttribute, i1::Int, i2::Int, i3::Int,
                                       tri::Vector{ShadeVtx}, world_mat::Mat4)
    @inbounds begin
        T1, B1 = _vertex_tangent_frame(tangents, i1, world_mat, tri[1].wn)
        T2, B2 = _vertex_tangent_frame(tangents, i2, world_mat, tri[2].wn)
        T3, B3 = _vertex_tangent_frame(tangents, i3, world_mat, tri[3].wn)
    end
    return (T1, T2, T3, B1, B2, B3)
end

# Tangents use the very same edge and parameter as the clipped position.
# Recovering barycentrics from world-space dot products loses the short axis
# of long, narrow triangles, even when they cover a large area on screen.
@inline function _clipped_vertex_tangents(face::NTuple{6,Vec3{Float64}}, origins, k)
    @inline function at(slot)
        a, b, t = origins[slot]
        a == b && return face[a], face[a + 3]
        return (face[a] + (face[b] - face[a]) * t,
                face[a + 3] + (face[b + 3] - face[a + 3]) * t)
    end
    T1, B1 = at(1)
    T2, B2 = at(k)
    T3, B3 = at(k + 1)
    return (T1, T2, T3, B1, B2, B3)
end

_clip_near_attr!(out, verts, n, near) =
    first(_clip_near_attr!(out, verts, n, near, Val(false)))

function _clip_near_attr!(out::Vector{ShadeVtx}, verts::Vector{ShadeVtx}, n::Int, near,
                          ::Val{TrackTangents}) where {TrackTangents}
    empty!(out)
    # One plane clips a triangle to at most four vertices. Only draws with
    # tangent attributes need the source indices and interpolation weights.
    origins = TrackTangents ? ntuple(i -> (i, i, 0.0), 4) : nothing
    @inbounds for i in 1:n
        j = i == 1 ? n : i - 1
        cur = verts[i]
        prv = verts[j]
        cur_in = cur.vp.z <= -near
        prv_in = prv.vp.z <= -near
        if cur_in != prv_in
            # Interpolate from the kept vertex (see `_clip_near!`).
            a, b = cur_in ? (i, j) : (j, i)
            kept, removed = verts[a], verts[b]
            t = (-near - kept.vp.z) / (removed.vp.z - kept.vp.z)
            push!(out, _lerp_shadevtx(kept, removed, t))
            if TrackTangents
                origins = Base.setindex(origins, (a, b, t), length(out))
            end
        end
        if cur_in
            push!(out, cur)
            if TrackTangents && length(out) != i
                origins = Base.setindex(origins, (i, i, 0.0), length(out))
            end
        end
    end
    return length(out), origins
end

# Two triangles sharing an edge traverse it in opposite directions. Evaluating
# `edge_function` from each end rounds differently, so a sample within rounding
# of the edge can test outside both triangles (a crack) or inside both (a double
# blend). Each edge is therefore evaluated from its lexicographically smaller
# endpoint and negated when the triangle runs the other way, which makes the
# two evaluations of a shared edge exactly opposite. Exact zeros then go to the
# fill rule (WebGL: a sample on a shared edge belongs to exactly one triangle).
@inline function _canonical_edge(ax, ay, bx, by)
    (ax < bx || (ax == bx && ay <= by)) && return (ax, ay, bx, by, 1.0)
    return (bx, by, ax, ay, -1.0)
end

@inline _canonical_edge_value(edge, px, py) =
    edge[5] * edge_function(edge[1], edge[2], edge[3], edge[4], px, py)

# Transparent triangles use a half-open top-left fill rule. Screen y increases
# downward, so a canonically oriented edge owns its boundary when it points down,
# or points left when horizontal. Reorienting by the triangle-area sign makes the
# result independent of winding. Adjacent triangles (including a fan introduced
# by near clipping) therefore divide a shared boundary between them, while
# overlapping triangle interiors remain independent source-over layers.
@inline function _raster_edge_owns_boundary(ax, ay, bx, by,
                                             positive_area::Bool)
    dx = bx - ax
    dy = by - ay
    if !positive_area
        dx = -dx
        dy = -dy
    end
    return dy > 0 || (iszero(dy) && dx < 0)
end

@inline function _half_open_triangle_contains(
        b0, b1, b2,
        s1x, s1y, s2x, s2y, s3x, s3y,
        positive_area::Bool)
    edge0 = b0 > 0 || (iszero(b0) &&
        _raster_edge_owns_boundary(s2x, s2y, s3x, s3y, positive_area))
    edge0 || return false
    edge1 = b1 > 0 || (iszero(b1) &&
        _raster_edge_owns_boundary(s3x, s3y, s1x, s1y, positive_area))
    edge1 || return false
    return b2 > 0 || (iszero(b2) &&
        _raster_edge_owns_boundary(s1x, s1y, s2x, s2y, positive_area))
end

# Per-pixel (smooth) triangle. World position and normal are interpolated
# perspective-correctly, then the shading model is evaluated per pixel. When the
# material carries UV-indexed material maps, the texture coordinate is also
# interpolated perspective-correctly and the maps are applied per pixel using the
# same helpers (`sample_texture_linear`, `_apply_normal_map_cotangent`) as the flat
# path — so a textured surface looks identical under flat and smooth shading. `clipping_planes`
# discards fragments on the negative side of any plane (interpolated world pos).
@inline function _rasterize_tri_smooth!(rt::RenderTarget,
        s1x, s1y, z1, iw1, view_depth1, wp1::Vec3, wn1::Vec3, uv1::Vec2, uv2_1::Vec2, vc1::Color3,
        s2x, s2y, z2, iw2, view_depth2, wp2::Vec3, wn2::Vec3, uv2::Vec2, uv2_2::Vec2, vc2::Color3,
        s3x, s3y, z3, iw3, view_depth3, wp3::Vec3, wn3::Vec3, uv3::Vec2, uv2_3::Vec2, vc3::Color3,
        material::M, lights, cam_pos::Vec3, camera_view::Mat4, shadow_fn,
        albedo_map, alpha_map, normal_map, roughness_map, metalness_map,
        specular_map, glossiness_map, physical_pbr_map, ao_map, emissive_map, light_map,
        normal_scale, clipping_planes;
        xlo::Int=1, xhi::Int=typemax(Int), ylo::Int=1, yhi::Int=typemax(Int),
        depth_test::Bool=true, depth_write::Bool=true,
        stamp=nothing, stamp_id::Int=0, use_vertex_colors::Bool=true,
        blend::Bool=false, normal_sign::Float64=1.0,
        inv_world::Mat4=Mat4(), orthographic::Bool=false,
        vertex_tangents=nothing, a2c::Val=Val(false)) where {M<:AbstractMaterial}
    if use_vertex_colors
        return _rasterize_tri_smooth_impl!(Val(true), rt,
            s1x, s1y, z1, iw1, view_depth1, wp1, wn1, uv1, uv2_1, vc1,
            s2x, s2y, z2, iw2, view_depth2, wp2, wn2, uv2, uv2_2, vc2,
            s3x, s3y, z3, iw3, view_depth3, wp3, wn3, uv3, uv2_3, vc3,
            material, lights, cam_pos, camera_view, shadow_fn, albedo_map, alpha_map,
            normal_map, roughness_map, metalness_map, specular_map,
            glossiness_map, physical_pbr_map, ao_map, emissive_map,
            light_map, normal_scale, clipping_planes;
            xlo=xlo, xhi=xhi, ylo=ylo, yhi=yhi,
            depth_test=depth_test, depth_write=depth_write,
            stamp=stamp, stamp_id=stamp_id, blend=blend,
            normal_sign=normal_sign, inv_world=inv_world,
            orthographic=orthographic, vertex_tangents=vertex_tangents, a2c=a2c)
    end
    return _rasterize_tri_smooth_impl!(Val(false), rt,
        s1x, s1y, z1, iw1, view_depth1, wp1, wn1, uv1, uv2_1, vc1,
        s2x, s2y, z2, iw2, view_depth2, wp2, wn2, uv2, uv2_2, vc2,
        s3x, s3y, z3, iw3, view_depth3, wp3, wn3, uv3, uv2_3, vc3,
        material, lights, cam_pos, camera_view, shadow_fn, albedo_map, alpha_map,
        normal_map, roughness_map, metalness_map, specular_map,
        glossiness_map, physical_pbr_map, ao_map, emissive_map,
        light_map, normal_scale, clipping_planes;
        xlo=xlo, xhi=xhi, ylo=ylo, yhi=yhi,
        depth_test=depth_test, depth_write=depth_write,
        stamp=stamp, stamp_id=stamp_id, blend=blend,
        normal_sign=normal_sign, inv_world=inv_world,
        orthographic=orthographic, vertex_tangents=vertex_tangents, a2c=a2c)
end

@inline function _rasterize_tri_smooth_impl!(::Val{UseVertexColors}, rt::RenderTarget,
        s1x, s1y, z1, iw1, view_depth1, wp1::Vec3, wn1::Vec3, uv1::Vec2, uv2_1::Vec2, vc1::Color3,
        s2x, s2y, z2, iw2, view_depth2, wp2::Vec3, wn2::Vec3, uv2::Vec2, uv2_2::Vec2, vc2::Color3,
        s3x, s3y, z3, iw3, view_depth3, wp3::Vec3, wn3::Vec3, uv3::Vec2, uv2_3::Vec2, vc3::Color3,
        material::M, lights, cam_pos::Vec3, camera_view::Mat4, shadow_fn,
        albedo_map, alpha_map, normal_map, roughness_map, metalness_map,
        specular_map, glossiness_map, physical_pbr_map, ao_map, emissive_map, light_map,
        normal_scale, clipping_planes;
        xlo::Int=1, xhi::Int=typemax(Int), ylo::Int=1, yhi::Int=typemax(Int),
        depth_test::Bool=true, depth_write::Bool=true,
        stamp=nothing, stamp_id::Int=0,
        blend::Bool=false,
        normal_sign::Float64=1.0,
        inv_world::Mat4=Mat4(),
        orthographic::Bool=false,
        vertex_tangents=nothing, a2c::Val=Val(false)) where {M<:AbstractMaterial, UseVertexColors}
    W, H = rt.width, rt.height
    area = edge_function(s1x, s1y, s2x, s2y, s3x, s3y)
    abs(area) < 1e-10 && return nothing
    ops = _fragment_ops(rt.view_state)
    zoff = _polygon_offset(rt.view_state, s1x, s1y, z1, s2x, s2y, z2,
                           s3x, s3y, z3)
    (isfinite(s1x) && isfinite(s1y) && isfinite(s2x) && isfinite(s2y) &&
     isfinite(s3x) && isfinite(s3y)) || return nothing
    fW, fH = Float64(W), Float64(H)
    inv_area = 1.0 / area
    edge0 = _canonical_edge(s2x, s2y, s3x, s3y)
    edge1 = _canonical_edge(s3x, s3y, s1x, s1y)
    edge2 = _canonical_edge(s1x, s1y, s2x, s2y)
    positive_area = area > 0
    min_x = max(floor(Int, clamp(min(s1x, s2x, s3x), 1.0, fW)), 1, xlo)
    max_x = min(ceil(Int, clamp(max(s1x, s2x, s3x), 1.0, fW)), W, xhi)
    min_y = max(floor(Int, clamp(min(s1y, s2y, s3y), 1.0, fH)), 1, ylo)
    max_y = min(ceil(Int, clamp(max(s1y, s2y, s3y), 1.0, fH)), H, yhi)
    has_albedo = albedo_map !== nothing
    has_alpha_map = alpha_map !== nothing
    has_normalmap = normal_map !== nothing
    has_roughness = roughness_map !== nothing
    has_metalness = metalness_map !== nothing
    has_specular = specular_map !== nothing
    has_glossiness = glossiness_map !== nothing
    # Only MeshPhong shades its highlight with these maps; MeshBasic and
    # MeshLambert read a specular map for the environment term alone.
    phong_maps = material isa MeshPhongMaterial && (has_specular || has_glossiness)
    has_physical_pbr = physical_pbr_map !== nothing
    has_ao = ao_map !== nothing
    has_emissive = emissive_map !== nothing
    has_lightmap = light_map !== nothing
    env_map = _envmap_field(material)
    has_env = env_map !== nothing
    # MeshBasicMaterial's env ray is a per-vertex varying (vReflect), so it is
    # formed at the three vertices and interpolated per pixel.
    basic_env = material isa MeshBasicMaterial && has_env
    env_zero = (wp1 - cam_pos) * zero(wn1.x)
    env_r1 = basic_env ? _classic_env_vertex_ray(wp1, wn1, cam_pos, material) : env_zero
    env_r2 = basic_env ? _classic_env_vertex_ray(wp2, wn2, cam_pos, material) : env_zero
    env_r3 = basic_env ? _classic_env_vertex_ray(wp3, wn3, cam_pos, material) : env_zero
    clearcoat_map = _clearcoat_normal_map(material)
    has_clearcoat_map = clearcoat_map !== nothing
    bump_map = _material_bump_map(material)
    has_bump = bump_map isa Texture && !has_normalmap
    has_alpha_hash = _material_alpha_hash(material)
    has_uv_maps = has_albedo || has_alpha_map || has_normalmap || has_roughness ||
                  has_metalness || has_specular || has_glossiness ||
                  has_physical_pbr || has_ao || has_emissive || has_lightmap ||
                  has_env || has_clearcoat_map || has_bump || has_alpha_hash
    # alphahash_fragment.glsl.js hashes the object-space position (vPosition).
    op1 = has_alpha_hash ? mat4_transform_point(inv_world, wp1) : wp1
    op2 = has_alpha_hash ? mat4_transform_point(inv_world, wp2) : wp2
    op3 = has_alpha_hash ? mat4_transform_point(inv_world, wp3) : wp3
    # Barycentric change for one pixel step right (x) and down (screen y);
    # the bump map's dFdx/dFdy are formed from these (see _perturb_normal_bump).
    db0_dx = (_canonical_edge_value(edge0, 1.0, 0.0) -
              _canonical_edge_value(edge0, 0.0, 0.0)) * inv_area
    db1_dx = (_canonical_edge_value(edge1, 1.0, 0.0) -
              _canonical_edge_value(edge1, 0.0, 0.0)) * inv_area
    db2_dx = (_canonical_edge_value(edge2, 1.0, 0.0) -
              _canonical_edge_value(edge2, 0.0, 0.0)) * inv_area
    db0_dy = (_canonical_edge_value(edge0, 0.0, 1.0) -
              _canonical_edge_value(edge0, 0.0, 0.0)) * inv_area
    db1_dy = (_canonical_edge_value(edge1, 0.0, 1.0) -
              _canonical_edge_value(edge1, 0.0, 0.0)) * inv_area
    db2_dy = (_canonical_edge_value(edge2, 0.0, 1.0) -
              _canonical_edge_value(edge2, 0.0, 0.0)) * inv_area
    bump_uvs = has_bump && _texture_uv_set(bump_map) == 1 ?
        (uv2_1, uv2_2, uv2_3) : (uv1, uv2, uv3)
    has_clip = !isempty(clipping_planes)
    alpha_test = material_alpha_test(material)
    alpha_base = Float64(material_opacity(material))
    blending = _blend_state(material)
    coverage = _coverage_on(a2c, ops)
    # Both faces take three.js r186's tangent frame (normal_fragment_begin.glsl.js:22-70):
    # the interpolated tangent attribute, or getTangentFrame's cotangent frame of the UVs
    # with this triangle's window winding (`area` is the window-space, y-up signed area)
    # about the shading normal `wn`. On a back face T and B are then negated: a
    # DOUBLE_SIDED material turns them (:42-47, :63-68), and a BackSide one negates
    # normalScale and clearcoatNormalScale instead (WebGLMaterials.js:186-198, :462-474),
    # which scale the same two columns. The sign is folded into the winding and the
    # tangent attribute.
    winding = positive_area ? normal_sign : -normal_sign
    zero_seed = (wp1 - wp1, wp1 - wp1, 0.0, 0.0, 0.0, 0.0)
    normal_cotangent = zero_seed
    if vertex_tangents === nothing && has_normalmap
        normal_uvs = _texture_uv_set(normal_map) == 1 ?
            ((uv2_1.x, uv2_1.y), (uv2_2.x, uv2_2.y), (uv2_3.x, uv2_3.y)) :
            ((uv1.x, uv1.y), (uv2.x, uv2.y), (uv3.x, uv3.y))
        tuv = _transformed_uvs(normal_map, normal_uvs)
        normal_cotangent = _cotangent_frame_seed(wp1, wp2, wp3, tuv[1], tuv[2], tuv[3])
    end
    clearcoat_cotangent = zero_seed
    if vertex_tangents === nothing && has_clearcoat_map
        clearcoat_uvs = _texture_uv_set(clearcoat_map) == 1 ?
            ((uv2_1.x, uv2_1.y), (uv2_2.x, uv2_2.y), (uv2_3.x, uv2_3.y)) :
            ((uv1.x, uv1.y), (uv2.x, uv2.y), (uv3.x, uv3.y))
        tuv = _transformed_uvs(clearcoat_map, clearcoat_uvs)
        clearcoat_cotangent = _cotangent_frame_seed(wp1, wp2, wp3, tuv[1], tuv[2], tuv[3])
    end
    # geometryRoughness (see _geometry_roughness) for MeshStandard/MeshPhysical surfaces
    # whose vertex normals differ.
    geometry_rough = material isa Union{MeshStandardMaterial,MeshPhysicalMaterial} &&
                     !(wn1 == wn2 && wn2 == wn3)
    # The mapped shading forms these pixels take do not validate the material per pixel.
    geometry_rough && _validate_material_parameters(material)
    pixel_scale = _render_pixel_scale(rt.view_state)
    geometry_seed = _geometry_roughness_seed(geometry_rough, wn1, wn2, wn3, iw1, iw2, iw3,
                                             db0_dx, db1_dx, db2_dx, db0_dy, db1_dy, db2_dy,
                                             camera_view)
    @inbounds for px in min_x:max_x
        for py in min_y:max_y
            cx = px - 0.5
            cy = py - 0.5
            b0 = _canonical_edge_value(edge0, cx, cy) * inv_area
            b1 = _canonical_edge_value(edge1, cx, cy) * inv_area
            b2 = _canonical_edge_value(edge2, cx, cy) * inv_area
            if blend
                _half_open_triangle_contains(
                    b0, b1, b2, s1x, s1y, s2x, s2y, s3x, s3y,
                    positive_area) || continue
            else
                (b0 >= 0 && b1 >= 0 && b2 >= 0) || continue
            end
            z = b0 * z1 + b1 * z2 + b2 * z3
            _inside_far_clip(z) || continue
            z = _offset_depth(z, zoff)
            depth_passed = !depth_test || _depth_passes(rt.depth, z, py, px, ops.depth_func)
            (depth_passed || ops.stencil !== nothing) || continue
            frag_alpha = alpha_base
            # Perspective-correct interpolation: weight by 1/w.
            iw = b0 * iw1 + b1 * iw2 + b2 * iw3
            a0 = b0 * iw1 / iw; a1 = b1 * iw2 / iw; a2 = b2 * iw3 / iw
            fragment_view_depth = a0 * view_depth1 +
                                  a1 * view_depth2 +
                                  a2 * view_depth3
            wp = Vec3(a0*wp1.x + a1*wp2.x + a2*wp3.x,
                        a0*wp1.y + a1*wp2.y + a2*wp3.y,
                        a0*wp1.z + a1*wp2.z + a2*wp3.z)
            has_clip && (_clip_keep(clipping_planes, wp) || continue)
            (!has_uv_maps && alpha_base < alpha_test) && continue
            n_interp = Vec3(a0*wn1.x + a1*wn2.x + a2*wn3.x,
                            a0*wn1.y + a1*wn2.y + a2*wn3.y,
                            a0*wn1.z + a1*wn2.z + a2*wn3.z)
            n_unit = normalize(n_interp)
            wn = n_unit * normal_sign
            geo_g = geometry_rough ?
                Float64(_geometry_roughness(geometry_seed, n_interp, n_unit, a0, a1, a2,
                                            iw)) * pixel_scale : 0.0
            vc = Color3(a0*vc1.r + a1*vc2.r + a2*vc3.r,
                        a0*vc1.g + a1*vc2.g + a2*vc3.g,
                        a0*vc1.b + a1*vc2.b + a2*vc3.b)
            ao_factor = 1.0
            # Perspective-correct UV, computed only when a map is active so the
            # no-map path keeps its original per-pixel cost.
            if has_uv_maps
                u = a0*uv1.x + a1*uv2.x + a2*uv3.x
                v = a0*uv1.y + a1*uv2.y + a2*uv3.y
                u2 = a0*uv2_1.x + a1*uv2_2.x + a2*uv2_3.x
                v2 = a0*uv2_1.y + a1*uv2_2.y + a2*uv2_3.y
                if blend || alpha_test > 0.0 || has_alpha_hash || coverage
                    frag_alpha = _fragment_alpha(alpha_base, albedo_map, alpha_map,
                                                 u, v, u2, v2)
                    frag_alpha >= alpha_test || continue
                end
                if has_alpha_hash
                    # dFdx/dFdy of vPosition from the one-pixel barycentric
                    # steps, as for the bump map below.
                    hx0 = db0_dx * iw1 / iw; hx1 = db1_dx * iw2 / iw; hx2 = db2_dx * iw3 / iw
                    hy0 = -db0_dy * iw1 / iw; hy1 = -db1_dy * iw2 / iw; hy2 = -db2_dy * iw3 / iw
                    op = op1 * a0 + op2 * a1 + op3 * a2
                    dop_dx = (op1 - op) * hx0 + (op2 - op) * hx1 + (op3 - op) * hx2
                    dop_dy = (op1 - op) * hy0 + (op2 - op) * hy1 + (op3 - op) * hy2
                    frag_alpha >= _alpha_hash_threshold(op, dop_dx, dop_dy) || continue
                end
                base_albedo_map = has_albedo &&
                                  _albedo_map_before_lighting(material)
                surface_color = vc
                if base_albedo_map
                    au, av = _map_uv(albedo_map, u, v, u2, v2)
                    surface_color = _modulate(
                        surface_color,
                        sample_texture_linear(albedo_map, au, av))
                end
                use_surface_color = UseVertexColors || base_albedo_map
                # three.js clearcoatNormal is the normal before normalMap
                # perturbation, or the clearcoatNormalMap-perturbed one
                # (clearcoat_normal_fragment_begin/maps.glsl.js).
                clearcoat_n = wn
                attr_t = attr_b = wn
                if vertex_tangents !== nothing
                    vt = vertex_tangents::NTuple{6,Vec3{Float64}}
                    attr_t = _frame_unit(vt[1] * a0 + vt[2] * a1 + vt[3] * a2) * normal_sign
                    attr_b = _frame_unit(vt[4] * a0 + vt[5] * a1 + vt[6] * a2) * normal_sign
                end
                if has_clearcoat_map
                    cu, cv = _map_uv(clearcoat_map, u, v, u2, v2)
                    clearcoat_n = vertex_tangents === nothing ?
                        _apply_normal_map_cotangent(wn, clearcoat_map, cu, cv,
                                                    clearcoat_cotangent, winding,
                                                    material.clearcoat_normal_scale) :
                        _normal_from_frame(wn, attr_t, attr_b, clearcoat_map, cu, cv,
                                           material.clearcoat_normal_scale)
                end
                # normalMap perturbs the shading normal before lighting (same
                # frame as the flat path); the tangent frame uses the UV set
                # selected by the texture metadata.
                if has_normalmap
                    nu, nv = _map_uv(normal_map, u, v, u2, v2)
                    wn = vertex_tangents === nothing ?
                        _apply_normal_map_cotangent(wn, normal_map, nu, nv,
                                                    normal_cotangent, winding,
                                                    normal_scale) :
                        _normal_from_frame(wn, attr_t, attr_b, normal_map, nu, nv,
                                           normal_scale)
                end
                if has_bump
                    # Screen derivatives of the perspective-correct bump UV and
                    # world position: dA = sum(db_k * iw_k * (A_k - A)) / iw for
                    # one pixel step; GL's dFdy runs up the window, against the
                    # rasterizer's downward screen y.
                    bu, bv = _map_uv(bump_map, u, v, u2, v2)
                    gx0 = db0_dx * iw1 / iw; gx1 = db1_dx * iw2 / iw; gx2 = db2_dx * iw3 / iw
                    gy0 = -db0_dy * iw1 / iw; gy1 = -db1_dy * iw2 / iw; gy2 = -db2_dy * iw3 / iw
                    b1uv, b2uv, b3uv = bump_uvs
                    du_dx = gx0 * (b1uv.x - bu) + gx1 * (b2uv.x - bu) + gx2 * (b3uv.x - bu)
                    dv_dx = gx0 * (b1uv.y - bv) + gx1 * (b2uv.y - bv) + gx2 * (b3uv.y - bv)
                    du_dy = gy0 * (b1uv.x - bu) + gy1 * (b2uv.x - bu) + gy2 * (b3uv.x - bu)
                    dv_dy = gy0 * (b1uv.y - bv) + gy1 * (b2uv.y - bv) + gy2 * (b3uv.y - bv)
                    dp_dx = (wp1 - wp) * gx0 + (wp2 - wp) * gx1 + (wp3 - wp) * gx2
                    dp_dy = (wp1 - wp) * gy0 + (wp2 - wp) * gy1 + (wp3 - wp) * gy2
                    wn = _perturb_normal_bump(wn, bump_map::Texture,
                                              material.bump_scale, bu, bv,
                                              du_dx, dv_dx, du_dy, dv_dy,
                                              dp_dx, dp_dy, normal_sign)
                end
                physical_clearcoat = _material_scalar(material, :clearcoat, 0.0)
                # A lit material's light map joins the indirect irradiance of the
                # shading below (see _with_light_map); the aoMap direct split keeps
                # `lights`, so the light map is occluded with the other indirect light.
                shade_lights = _with_light_map(lights, light_map, material, u, v, u2, v2)
                if material isa MeshDepthMaterial
                    col = _depth_material_fragment_color(
                        material, fragment_view_depth, orthographic)
                elseif phong_maps
                    specular, shininess = _phong_mapped_terms(
                        material, specular_map, glossiness_map, u, v, u2, v2)
                    vd = _direction_between(wp, cam_pos)
                    col = use_surface_color ?
                          _shade_phong_mapped_vertex_color(
                              wn, vd, wp, material, shade_lights, shadow_fn, specular,
                              Float64(shininess), surface_color) :
                          _shade_phong_mapped(wn, vd, wp, material, shade_lights,
                                              shadow_fn, specular,
                                              Float64(shininess))
                elseif material isa MeshStandardMaterial &&
                       (has_roughness || has_metalness || geo_g > 0) && !has_physical_pbr
                    metalness, roughness = _standard_mapped_terms(
                        material, roughness_map, metalness_map, u, v, u2, v2)
                    roughness = _geometry_rough(roughness, geo_g)
                    vd = _direction_between(wp, cam_pos)
                    col = use_surface_color ?
                          _shade_standard_mapped_vertex_color(wn, vd, wp, material,
                                                              shade_lights, shadow_fn,
                                                              Float64(metalness),
                                                              Float64(roughness),
                                                              surface_color) :
                          _shade_standard_mapped(wn, vd, wp, material, shade_lights, shadow_fn,
                                                 Float64(metalness), Float64(roughness))
                elseif material isa MeshPhysicalMaterial &&
                       (has_roughness || has_metalness || has_physical_pbr || geo_g > 0)
                    terms = _with_geometry_roughness(
                        _pixel_physical_terms(material,
                                              has_roughness || has_metalness || has_physical_pbr,
                                              roughness_map, metalness_map, u, v, u2, v2),
                        geo_g)
                    physical_clearcoat = terms.clearcoat
                    vd = _direction_between(wp, cam_pos)
                    col = use_surface_color ?
                          _shade_physical_mapped_vertex_color(
                              wn, vd, wp, material, shade_lights, shadow_fn, terms,
                              surface_color, clearcoat_n) :
                          _shade_physical_mapped(wn, vd, wp, material, shade_lights,
                                                 shadow_fn, terms, clearcoat_n)
                elseif has_roughness || has_metalness || has_physical_pbr
                    eff_mat = _apply_pbr_maps(material, roughness_map, metalness_map,
                                              u, v, u2, v2)
                    vd = _direction_between(wp, cam_pos)
                    col = geo_g > 0 ?
                          _shade_geometry_rough(eff_mat, wn, vd, wp, shade_lights, shadow_fn,
                                                geo_g, use_surface_color, surface_color) :
                          use_surface_color ?
                          _shade_face_vertex_color_with_camera_view(
                              wn, vd, wp, eff_mat, shade_lights, surface_color,
                              camera_view, shadow_fn) :
                          _shade_face_with_camera_view(
                              wn, vd, wp, eff_mat, shade_lights,
                              camera_view, shadow_fn)
                else
                    eff_mat = material
                    vd = _direction_between(wp, cam_pos)
                    col = geo_g > 0 ?
                          _shade_geometry_rough(eff_mat, wn, vd, wp, shade_lights, shadow_fn,
                                                geo_g, use_surface_color, surface_color,
                                                clearcoat_n) :
                          use_surface_color ?
                          _shade_face_vertex_color_with_camera_view(
                              wn, vd, wp, eff_mat, shade_lights, surface_color,
                              camera_view, shadow_fn, clearcoat_n) :
                          _shade_face_with_camera_view(
                              wn, vd, wp, eff_mat, shade_lights,
                              camera_view, shadow_fn, clearcoat_n)
                end
                # three.js keeps emission OUT of the diffuse map chain: remove the
                # base `emissive · intensity` added by `shade_face` before the
                # multiplicative maps below, and add the modulated form
                # `emissive · emissiveMap texel · intensity` back afterwards.
                # Both carry the clearcoat layering of meshphysical.glsl.js.
                em = _material_field(material, :emissive)
                emi = em === nothing ? 0.0 : _material_scalar(material, :emissive_intensity)
                layer = _emission_layer(material, physical_clearcoat, clearcoat_n,
                                        _direction_between(wp, cam_pos))
                if em !== nothing
                    col = Color3(col.r - em.r * emi * layer, col.g - em.g * emi * layer,
                                 col.b - em.b * emi * layer)
                end
                # MeshDepthMaterial and MeshDistanceMaterial read only the
                # map's alpha (depth/distance.glsl.js write no colour from it).
                if has_albedo && !base_albedo_map &&
                   !(material isa Union{MeshDepthMaterial,MeshDistanceMaterial})
                    tu, tv = _map_uv(albedo_map, u, v, u2, v2)
                    col = col * sample_texture_linear(albedo_map, tu, tv)
                end
                if has_ao
                    tu, tv = _map_uv(ao_map, u, v, u2, v2; default_uv2=true)
                    aoi = _material_scalar(material, :ao_map_intensity)
                    ao = _ambient_occlusion_factor(ao_map, tu, tv, aoi)
                    ao_factor = ao
                    direct_col = Color3(0.0, 0.0, 0.0)
                    if material isa LitMaterial
                        direct_lights = _DirectLightView(lights)
                        direct_view = _direction_between(wp, cam_pos)
                        direct_col = if phong_maps
                            specular, shininess = _phong_mapped_terms(
                                material, specular_map, glossiness_map,
                                u, v, u2, v2)
                            use_surface_color ?
                                _shade_phong_mapped_vertex_color(
                                    wn, direct_view, wp, material,
                                    direct_lights, shadow_fn, specular,
                                    Float64(shininess), surface_color) :
                                _shade_phong_mapped(
                                    wn, direct_view, wp, material,
                                    direct_lights, shadow_fn, specular,
                                    Float64(shininess))
                        elseif material isa MeshStandardMaterial &&
                               (has_roughness || has_metalness || geo_g > 0) &&
                               !has_physical_pbr
                            metalness, roughness = _standard_mapped_terms(
                                material, roughness_map, metalness_map,
                                u, v, u2, v2)
                            roughness = _geometry_rough(roughness, geo_g)
                            use_surface_color ?
                                _shade_standard_mapped_vertex_color(
                                    wn, direct_view, wp, material,
                                    direct_lights, shadow_fn, metalness,
                                    roughness, surface_color) :
                                _shade_standard_mapped(
                                    wn, direct_view, wp, material,
                                    direct_lights, shadow_fn, metalness,
                                    roughness)
                        elseif material isa MeshPhysicalMaterial &&
                               (has_roughness || has_metalness ||
                                has_physical_pbr || geo_g > 0)
                            terms = _with_geometry_roughness(
                                _pixel_physical_terms(
                                    material,
                                    has_roughness || has_metalness || has_physical_pbr,
                                    roughness_map, metalness_map, u, v, u2, v2),
                                geo_g)
                            use_surface_color ?
                                _shade_physical_mapped_vertex_color(
                                    wn, direct_view, wp, material,
                                    direct_lights, shadow_fn, terms,
                                    surface_color, clearcoat_n) :
                                _shade_physical_mapped(
                                    wn, direct_view, wp, material,
                                    direct_lights, shadow_fn, terms,
                                    clearcoat_n)
                        elseif has_roughness || has_metalness ||
                               has_physical_pbr
                            direct_material = _apply_pbr_maps(
                                material, roughness_map, metalness_map,
                                u, v, u2, v2)
                            geo_g > 0 ?
                                _shade_geometry_rough(
                                    direct_material, wn, direct_view, wp,
                                    direct_lights, shadow_fn, geo_g,
                                    use_surface_color, surface_color) :
                            use_surface_color ?
                                _shade_face_vertex_color(
                                    wn, direct_view, wp, direct_material,
                                    direct_lights, surface_color;
                                    shadow_fn=shadow_fn) :
                                shade_face(
                                    wn, direct_view, wp, direct_material,
                                    direct_lights; shadow_fn=shadow_fn)
                        elseif material isa MeshPhysicalMaterial
                            use_surface_color ?
                                _shade_lit_vertex_color(
                                    material, wn, direct_view, wp,
                                    direct_lights, shadow_fn, surface_color,
                                    clearcoat_n) :
                                _shade_lit(
                                    material, wn, direct_view, wp,
                                    direct_lights, shadow_fn, clearcoat_n)
                        elseif use_surface_color
                            _shade_face_vertex_color(
                                wn, direct_view, wp, material,
                                direct_lights, surface_color;
                                shadow_fn=shadow_fn)
                        else
                            shade_face(
                                wn, direct_view, wp, material,
                                direct_lights; shadow_fn=shadow_fn)
                        end
                        if em !== nothing
                            direct_col = Color3(
                                direct_col.r - em.r * emi * layer,
                                direct_col.g - em.g * emi * layer,
                                direct_col.b - em.b * emi * layer)
                        end
                        if has_albedo && !base_albedo_map
                            au, av = _map_uv(
                                albedo_map, u, v, u2, v2)
                            direct_col = direct_col *
                                sample_texture_linear(albedo_map, au, av)
                        end
                    end
                    col = _apply_indirect_ao(col, direct_col, ao)
                end
                if has_lightmap && material isa MeshBasicMaterial
                    # meshbasic.glsl.js: the light map replaces the unit indirect
                    # diffuse light, lightMap · lightMapIntensity · RECIPROCAL_PI,
                    # before the diffuse colour modulates it.
                    tu, tv = _map_uv(light_map, u, v, u2, v2; default_uv2=true)
                    lm = sample_texture(light_map, tu, tv)
                    lmi = _material_scalar(material, :light_map_intensity) / π
                    col = Color3(col.r * lm.r * lmi, col.g * lm.g * lmi, col.b * lm.b * lmi)
                end
                if em !== nothing
                    t = Color3(1.0, 1.0, 1.0)
                    if has_emissive
                        tu, tv = _map_uv(emissive_map, u, v, u2, v2)
                        t = sample_texture_linear(emissive_map, tu, tv)
                    end
                    col = col + Color3(em.r * t.r * emi * layer, em.g * t.g * emi * layer,
                                       em.b * t.b * emi * layer)
                end
                if has_env
                    mapped_kind = 0
                    env_material = material
                    standard_metalness = 0.0
                    standard_roughness = 0.0
                    physical_terms = _PHYSICAL_MAPPED_TERMS_ZERO
                    # The environment term takes the material's roughness without
                    # geometryRoughness: the CPU image-based term (`_envmap_reflection`)
                    # is not three.js's PMREM/DFG one and dims with roughness where
                    # three.js's does not (a mirror metal under a uniform environment is
                    # roughness-independent there), so geometryRoughness moved it away
                    # from three.js r186 (audit3c_scene_environment.jl's oracles).
                    if material isa MeshStandardMaterial &&
                       (has_roughness || has_metalness)
                        standard_metalness, standard_roughness =
                            _standard_mapped_terms(
                                material, roughness_map, metalness_map,
                                u, v, u2, v2)
                        mapped_kind = 2
                    elseif material isa MeshPhysicalMaterial &&
                           (has_roughness || has_metalness ||
                            has_physical_pbr)
                        physical_terms = _physical_mapped_terms(
                            material, roughness_map, metalness_map,
                            u, v, u2, v2)
                        mapped_kind = 3
                    elseif has_roughness || has_metalness ||
                           has_physical_pbr
                        env_material = _apply_pbr_maps(
                            material, roughness_map, metalness_map,
                            u, v, u2, v2)
                    end
                    col = basic_env ?
                        _classic_env_combine_ray(
                            col, env_map::CubeTexture,
                            env_r1 * a0 + env_r2 * a1 + env_r3 * a2, material,
                            _env_specular_strength(material, specular_map,
                                                   u, v, u2, v2)) :
                        _apply_environment_map(
                            col, ao_factor, env_map, wn,
                            _direction_between(wp, cam_pos),
                            material, env_material, mapped_kind,
                            use_surface_color, surface_color,
                            standard_metalness, standard_roughness,
                            physical_terms,
                            _env_specular_strength(material, specular_map,
                                                   u, v, u2, v2))
                end
            elseif geo_g > 0
                col = _shade_geometry_rough(material, wn,
                                            _direction_between(wp, cam_pos), wp,
                                            lights, shadow_fn, geo_g, UseVertexColors,
                                            vc)
            else
                vd = _direction_between(wp, cam_pos)
                shade_mat = UseVertexColors ?
                    _with_vertex_color(material, vc) : material
                col = _shade_face_with_camera_view(
                    wn, vd, wp, shade_mat, lights,
                    camera_view, shadow_fn)
            end
            col = _render_fog_color(rt.view_state,clamp_color(col),wp)
            col = _fragment_color(ops, col, px, py, H)
            coverage && !_coverage_keep(ops, _material_fragment_alpha(
                material, frag_alpha, lights, shadow_fn, wp, wn), px, py) && continue
            _fragment_passes!(rt, ops, depth_passed, py, px) || continue
            if blend
                # Transparent smooth pass: the material's blend equation after
                # half-open fill ownership has assigned this sample to exactly
                # one shared edge.
                ops.color_write && _blend_pixel!(rt, py, px, col,
                    _material_fragment_alpha(material, frag_alpha, lights, shadow_fn, wp, wn),
                    blending)
                depth_write && (rt.depth[py, px] = z)
            else
                depth_write && (rt.depth[py, px] = z)
                if ops.color_write
                    rt.color[py, px, 1] = col.r
                    rt.color[py, px, 2] = col.g
                    rt.color[py, px, 3] = col.b
                end
            end
        end
    end
    return nothing
end

@inline function _rasterize_tri_smooth_nomaps!(rt::RenderTarget,
        s1x, s1y, z1, iw1, view_depth1, wp1::Vec3, wn1::Vec3, vc1::Color3,
        s2x, s2y, z2, iw2, view_depth2, wp2::Vec3, wn2::Vec3, vc2::Color3,
        s3x, s3y, z3, iw3, view_depth3, wp3::Vec3, wn3::Vec3, vc3::Color3,
        material::M, lights, cam_pos::Vec3, camera_view::Mat4, shadow_fn,
        clipping_planes;
        xlo::Int=1, xhi::Int=typemax(Int), ylo::Int=1, yhi::Int=typemax(Int),
        depth_test::Bool=true, depth_write::Bool=true,
        stamp=nothing, stamp_id::Int=0, use_vertex_colors::Bool=true,
        blend::Bool=false, normal_sign::Float64=1.0,
        orthographic::Bool=false, a2c::Val=Val(false)) where {M<:AbstractMaterial}
    if use_vertex_colors
        return _rasterize_tri_smooth_nomaps_impl!(Val(true), rt,
            s1x, s1y, z1, iw1, view_depth1, wp1, wn1, vc1,
            s2x, s2y, z2, iw2, view_depth2, wp2, wn2, vc2,
            s3x, s3y, z3, iw3, view_depth3, wp3, wn3, vc3,
            material, lights, cam_pos, camera_view, shadow_fn, clipping_planes;
            xlo=xlo, xhi=xhi, ylo=ylo, yhi=yhi,
            depth_test=depth_test, depth_write=depth_write,
            stamp=stamp, stamp_id=stamp_id, blend=blend,
            normal_sign=normal_sign, orthographic=orthographic, a2c=a2c)
    end
    return _rasterize_tri_smooth_nomaps_impl!(Val(false), rt,
        s1x, s1y, z1, iw1, view_depth1, wp1, wn1, vc1,
        s2x, s2y, z2, iw2, view_depth2, wp2, wn2, vc2,
        s3x, s3y, z3, iw3, view_depth3, wp3, wn3, vc3,
        material, lights, cam_pos, camera_view, shadow_fn, clipping_planes;
        xlo=xlo, xhi=xhi, ylo=ylo, yhi=yhi,
        depth_test=depth_test, depth_write=depth_write,
        stamp=stamp, stamp_id=stamp_id, blend=blend,
        normal_sign=normal_sign, orthographic=orthographic, a2c=a2c)
end

@inline function _rasterize_tri_smooth_nomaps_impl!(::Val{UseVertexColors}, rt::RenderTarget,
        s1x, s1y, z1, iw1, view_depth1, wp1::Vec3, wn1::Vec3, vc1::Color3,
        s2x, s2y, z2, iw2, view_depth2, wp2::Vec3, wn2::Vec3, vc2::Color3,
        s3x, s3y, z3, iw3, view_depth3, wp3::Vec3, wn3::Vec3, vc3::Color3,
        material::M, lights, cam_pos::Vec3, camera_view::Mat4, shadow_fn,
        clipping_planes;
        xlo::Int=1, xhi::Int=typemax(Int), ylo::Int=1, yhi::Int=typemax(Int),
        depth_test::Bool=true, depth_write::Bool=true,
        stamp=nothing, stamp_id::Int=0,
        blend::Bool=false,
        normal_sign::Float64=1.0,
        orthographic::Bool=false, a2c::Val=Val(false)) where {M<:AbstractMaterial, UseVertexColors}
    W, H = rt.width, rt.height
    area = edge_function(s1x, s1y, s2x, s2y, s3x, s3y)
    abs(area) < 1e-10 && return nothing
    ops = _fragment_ops(rt.view_state)
    zoff = _polygon_offset(rt.view_state, s1x, s1y, z1, s2x, s2y, z2,
                           s3x, s3y, z3)
    (isfinite(s1x) && isfinite(s1y) && isfinite(s2x) && isfinite(s2y) &&
     isfinite(s3x) && isfinite(s3y)) || return nothing
    fW, fH = Float64(W), Float64(H)
    inv_area = 1.0 / area
    edge0 = _canonical_edge(s2x, s2y, s3x, s3y)
    edge1 = _canonical_edge(s3x, s3y, s1x, s1y)
    edge2 = _canonical_edge(s1x, s1y, s2x, s2y)
    positive_area = area > 0
    min_x = max(floor(Int, clamp(min(s1x, s2x, s3x), 1.0, fW)), 1, xlo)
    max_x = min(ceil(Int, clamp(max(s1x, s2x, s3x), 1.0, fW)), W, xhi)
    min_y = max(floor(Int, clamp(min(s1y, s2y, s3y), 1.0, fH)), 1, ylo)
    max_y = min(ceil(Int, clamp(max(s1y, s2y, s3y), 1.0, fH)), H, yhi)
    has_clip = !isempty(clipping_planes)
    alpha_test = material_alpha_test(material)
    alpha_base = Float64(material_opacity(material))
    blending = _blend_state(material)
    coverage = _coverage_on(a2c, ops)
    # geometryRoughness (see _geometry_roughness) for MeshStandard/MeshPhysical surfaces
    # whose vertex normals differ, from the one-pixel barycentric steps.
    geometry_rough = material isa Union{MeshStandardMaterial,MeshPhysicalMaterial} &&
                     !(wn1 == wn2 && wn2 == wn3)
    pixel_scale = _render_pixel_scale(rt.view_state)
    db0_dx = (_canonical_edge_value(edge0, 1.0, 0.0) -
              _canonical_edge_value(edge0, 0.0, 0.0)) * inv_area
    db1_dx = (_canonical_edge_value(edge1, 1.0, 0.0) -
              _canonical_edge_value(edge1, 0.0, 0.0)) * inv_area
    db2_dx = (_canonical_edge_value(edge2, 1.0, 0.0) -
              _canonical_edge_value(edge2, 0.0, 0.0)) * inv_area
    db0_dy = (_canonical_edge_value(edge0, 0.0, 1.0) -
              _canonical_edge_value(edge0, 0.0, 0.0)) * inv_area
    db1_dy = (_canonical_edge_value(edge1, 0.0, 1.0) -
              _canonical_edge_value(edge1, 0.0, 0.0)) * inv_area
    db2_dy = (_canonical_edge_value(edge2, 0.0, 1.0) -
              _canonical_edge_value(edge2, 0.0, 0.0)) * inv_area
    geometry_seed = _geometry_roughness_seed(geometry_rough, wn1, wn2, wn3, iw1, iw2, iw3,
                                             db0_dx, db1_dx, db2_dx, db0_dy, db1_dy, db2_dy,
                                             camera_view)
    @inbounds for px in min_x:max_x
        for py in min_y:max_y
            cx = px - 0.5
            cy = py - 0.5
            b0 = _canonical_edge_value(edge0, cx, cy) * inv_area
            b1 = _canonical_edge_value(edge1, cx, cy) * inv_area
            b2 = _canonical_edge_value(edge2, cx, cy) * inv_area
            if blend
                _half_open_triangle_contains(
                    b0, b1, b2, s1x, s1y, s2x, s2y, s3x, s3y,
                    positive_area) || continue
            else
                (b0 >= 0 && b1 >= 0 && b2 >= 0) || continue
            end
            z = b0 * z1 + b1 * z2 + b2 * z3
            _inside_far_clip(z) || continue
            z = _offset_depth(z, zoff)
            depth_passed = !depth_test || _depth_passes(rt.depth, z, py, px, ops.depth_func)
            (depth_passed || ops.stencil !== nothing) || continue
            alpha_base < alpha_test && continue
            iw = b0 * iw1 + b1 * iw2 + b2 * iw3
            a0 = b0 * iw1 / iw; a1 = b1 * iw2 / iw; a2 = b2 * iw3 / iw
            fragment_view_depth = a0 * view_depth1 +
                                  a1 * view_depth2 +
                                  a2 * view_depth3
            wp = Vec3(a0*wp1.x + a1*wp2.x + a2*wp3.x,
                      a0*wp1.y + a1*wp2.y + a2*wp3.y,
                      a0*wp1.z + a1*wp2.z + a2*wp3.z)
            has_clip && (_clip_keep(clipping_planes, wp) || continue)
            n_interp = Vec3(a0*wn1.x + a1*wn2.x + a2*wn3.x,
                            a0*wn1.y + a1*wn2.y + a2*wn3.y,
                            a0*wn1.z + a1*wn2.z + a2*wn3.z)
            n_unit = normalize(n_interp)
            wn = n_unit * normal_sign
            vd = _direction_between(wp, cam_pos)
            geo_g = geometry_rough ?
                Float64(_geometry_roughness(geometry_seed, n_interp, n_unit, a0, a1, a2,
                                            iw)) * pixel_scale : 0.0
            if material isa MeshDepthMaterial
                col = _depth_material_fragment_color(
                    material, fragment_view_depth, orthographic)
            elseif geo_g > 0
                vc = UseVertexColors ?
                    Color3(a0*vc1.r + a1*vc2.r + a2*vc3.r,
                           a0*vc1.g + a1*vc2.g + a2*vc3.g,
                           a0*vc1.b + a1*vc2.b + a2*vc3.b) : vc1
                col = _shade_geometry_rough(material, wn, vd, wp, lights, shadow_fn,
                                            geo_g, UseVertexColors, vc)
            elseif UseVertexColors
                vc = Color3(a0*vc1.r + a1*vc2.r + a2*vc3.r,
                            a0*vc1.g + a1*vc2.g + a2*vc3.g,
                            a0*vc1.b + a1*vc2.b + a2*vc3.b)
                col = _shade_face_vertex_color_with_camera_view(
                    wn, vd, wp, material, lights, vc,
                    camera_view, shadow_fn)
            else
                col = _shade_face_with_camera_view(
                    wn, vd, wp, material, lights,
                    camera_view, shadow_fn)
            end
            col = _render_fog_color(rt.view_state,clamp_color(col),wp)
            col = _fragment_color(ops, col, px, py, H)
            coverage && !_coverage_keep(ops, _material_fragment_alpha(
                material, alpha_base, lights, shadow_fn, wp, wn), px, py) && continue
            _fragment_passes!(rt, ops, depth_passed, py, px) || continue
            if blend
                ops.color_write && _blend_pixel!(rt, py, px, col,
                    _material_fragment_alpha(material, alpha_base, lights, shadow_fn, wp, wn),
                    blending)
                depth_write && (rt.depth[py, px] = z)
            else
                depth_write && (rt.depth[py, px] = z)
                if ops.color_write
                    rt.color[py, px, 1] = col.r
                    rt.color[py, px, 2] = col.g
                    rt.color[py, px, 3] = col.b
                end
            end
        end
    end
    return nothing
end

function _render_smooth_geometry!(rt::RenderTarget, geo::BufferGeometry,
                                  mat::M, world_mat::Mat4, lights,
                                  proj::Mat4, view::Mat4, near,
                                  cam_pos::Vec3, mesh_shadow_fn,
                                  tri::Vector{ShadeVtx},
                                  clipped::Vector{ShadeVtx},
                                  sx::Vector{Float64}, sy::Vector{Float64},
                                  sz::Vector{Float64}, iw::Vector{Float64},
                                  clipping_planes,
                                  xlo::Int, xhi::Int, ylo::Int, yhi::Int,
                                  log_depth::Bool, inv_log_far::Float64,
                                  ortho_dir, stamp,
                                  stamp_id::Int;
                                  mirrored::Union{Nothing,Bool}=nothing) where {M<:AbstractMaterial}
    _validate_material_parameters(mat)
    _validate_depth_material(mat)
    # Per-pixel material maps, applied only when the
    # geometry carries UVs and the material exposes the map. Matches the flat
    # path's material-map handling so textured surfaces agree.
    has_primary_uvs = _has_primary_uvs(geo)
    uv2_attr = _uv2_attribute(geo)
    has_uvs = has_primary_uvs || uv2_attr !== nothing
    albedo_map = has_uvs ? _material_field(mat, :map) : nothing
    normal_map = has_uvs ? _material_field(mat, :normal_map) : nothing
    roughness_map = has_uvs ? _material_field(mat, :roughness_map) : nothing
    metalness_map = has_uvs ? _material_field(mat, :metalness_map) : nothing
    specular_map = has_uvs ? _material_field(mat, :specular_map) : nothing
    glossiness_map = has_uvs ? _material_field(mat, :glossiness_map) : nothing
    physical_pbr_map = has_uvs ? _physical_pbr_map(mat) : nothing
    alpha_map = has_uvs ? _material_field(mat, :alpha_map) : nothing
    ao_map = has_uvs ? _material_field(mat, :ao_map) : nothing
    emissive_map = has_uvs ? _material_field(mat, :emissive_map) : nothing
    light_map = has_uvs ? _material_field(mat, :light_map) : nothing
    clearcoat_normal_map = has_uvs ? _clearcoat_normal_map(mat) : nothing
    has_bump = has_uvs && _material_bump_active(mat)
    # alpha_hash needs no UVs but the per-pixel derivative path.
    has_bump = has_bump || _material_alpha_hash(mat)
    has_uv_maps = albedo_map !== nothing || alpha_map !== nothing ||
                  normal_map !== nothing || roughness_map !== nothing ||
                  metalness_map !== nothing || specular_map !== nothing ||
                  glossiness_map !== nothing || physical_pbr_map !== nothing ||
                  ao_map !== nothing || emissive_map !== nothing ||
                  light_map !== nothing || clearcoat_normal_map !== nothing ||
                  has_bump
    has_mapped_inputs = has_uv_maps || _envmap_field(mat) !== nothing
    color_attr = (_wants_vertex_colors(mat) && has_attribute(geo, :color)) ?
                 get_attribute(geo, :color) : nothing
    use_vertex_colors = color_attr !== nothing && color_attr.item_size >= 3 &&
                        length(color_attr.data) >= geo.n_vertices * color_attr.item_size
    args = (rt, geo, mat, world_mat, lights, proj, view, near, cam_pos, mesh_shadow_fn, tri,
            clipped, sx, sy, sz, iw, clipping_planes, xlo, xhi, ylo, yhi, log_depth,
            inv_log_far, ortho_dir, stamp, stamp_id, mirrored, has_primary_uvs, has_mapped_inputs,
            use_vertex_colors)
    if !has_mapped_inputs && !use_vertex_colors
        _render_smooth_geometry_maps!(nothing, nothing, nothing, nothing, nothing, nothing,
                                      nothing, nothing, nothing, nothing, nothing, nothing,
                                      nothing, nothing, args)
        return nothing
    end
    # The maps come from untyped material fields: pass them as references so the
    # loop compiles only for the map combination drawn. `args` holds this call's
    # own (concretely typed) arguments, so building it boxes nothing.
    _dispatch_refs(_render_smooth_geometry_maps!, args, albedo_map, alpha_map, normal_map,
                   roughness_map, metalness_map, specular_map, glossiness_map,
                   physical_pbr_map, ao_map, emissive_map, light_map, uv2_attr,
                   use_vertex_colors ? color_attr : nothing, _normal_map_tangents(geo, normal_map))
    return nothing
end

# The per-pixel loop of `_render_smooth_geometry!` for one combination of map
# references (`nothing` for an absent map).
function _render_smooth_geometry_maps!(albedo_map, alpha_map, normal_map, roughness_map,
                                       metalness_map, specular_map, glossiness_map,
                                       physical_pbr_map, ao_map, emissive_map, light_map,
                                       uv2_attr, color_attr, tangents, args)
    (rt, geo, mat, world_mat, lights, proj, view, near, cam_pos, mesh_shadow_fn, tri,
     clipped, sx, sy, sz, iw, clipping_planes, xlo, xhi, ylo, yhi, log_depth, inv_log_far,
     ortho_dir, stamp, stamp_id, mirrored, has_uvs, has_mapped_inputs,
     use_vertex_colors) = args
    rt = _material_fog_target(rt, mat)
    face_flip = mirrored === nothing ? _world_mirrors_faces(world_mat) : mirrored::Bool
    W, H = rt.width, rt.height
    modelview = view * world_mat
    normal_mat = mat4_transpose(mat4_inverse(world_mat))
    # shadow.glsl.js includes no clipping chunk, so no plane clips a ShadowMaterial.
    mesh_clipping_planes = mat isa ShadowMaterial ? _NO_PLANES :
        _combined_clipping_planes(clipping_planes, material_clipping_planes(mat),
                                  _material_clip_intersection(mat))
    # Back-face culling, matching the flat path (`_rasterize_geo_flat!`): the
    # per-pixel path must agree with the per-face path on which faces survive.
    has_normals = length(geo.normals) >= geo.n_vertices * 3
    _render_smooth_mesh_loop!(rt, geo, mat, lights, proj, near, cam_pos, view,
                              mesh_shadow_fn, tri, clipped, sx, sy, sz, iw, xlo, xhi, ylo,
                              yhi, log_depth, inv_log_far, ortho_dir, stamp, stamp_id, W, H,
                              world_mat, modelview, normal_mat, mesh_clipping_planes,
                              material_depth_test(mat), material_depth_write(mat),
                              material_side(mat), face_flip, has_normals, has_uvs,
                              albedo_map, alpha_map, normal_map, roughness_map,
                              metalness_map, specular_map, glossiness_map,
                              physical_pbr_map, ao_map, emissive_map, light_map,
                              _material_normal_scale(mat), has_mapped_inputs, uv2_attr,
                              color_attr, tangents, use_vertex_colors)
    return nothing
end

function _render_smooth_mesh!(rt::RenderTarget, mesh::Mesh,
                              geo::BufferGeometry, mat::M,
                              world_mat::Mat4, lights,
                              proj::Mat4, view::Mat4, near,
                              cam_pos::Vec3, shadow_fn,
                              tri::Vector{ShadeVtx},
                              clipped::Vector{ShadeVtx},
                              sx::Vector{Float64}, sy::Vector{Float64},
                              sz::Vector{Float64}, iw::Vector{Float64},
                              clipping_planes,
                              xlo::Int, xhi::Int, ylo::Int, yhi::Int,
                              log_depth::Bool, inv_log_far::Float64,
                              ortho_dir, stamp,
                              stamp_id::Int) where {M<:AbstractMaterial}
    mesh_shadow_fn = object_receives_shadow(mesh) ? shadow_fn : nothing
    return _render_smooth_geometry!(
        rt, geo, mat, world_mat, lights, proj, view, near, cam_pos,
        mesh_shadow_fn, tri, clipped, sx, sy, sz, iw,
        clipping_planes, xlo, xhi, ylo, yhi, log_depth,
        inv_log_far, ortho_dir, stamp, stamp_id)
end

function _render_smooth_mesh_loop!(rt::RenderTarget, geo::BufferGeometry,
                                   mat::M, lights, proj::Mat4, near,
                                   cam_pos::Vec3, camera_view::Mat4,
                                   mesh_shadow_fn,
                                   tri::Vector{ShadeVtx},
                                   clipped::Vector{ShadeVtx},
                                   sx::Vector{Float64}, sy::Vector{Float64},
                                   sz::Vector{Float64}, iw::Vector{Float64},
                                   xlo::Int, xhi::Int, ylo::Int, yhi::Int,
                                   log_depth::Bool, inv_log_far::Float64,
                                   ortho_dir, stamp, stamp_id::Int, W::Int, H::Int,
                                   world_mat::Mat4, modelview::Mat4,
                                   normal_mat::Mat4, mesh_clipping_planes,
                                   depth_test::Bool, depth_write::Bool,
                                   side::Symbol, mirrored::Bool, has_normals::Bool,
                                   has_uvs::Bool, albedo_map, alpha_map,
                                   normal_map, roughness_map, metalness_map,
                                   specular_map, glossiness_map, physical_pbr_map,
                                   ao_map, emissive_map, light_map,
                                   normal_scale::Vec2{Float64}, has_uv_maps::Bool,
                                   uv2_attr, color_attr, tangents,
                                   use_vertex_colors::Bool,
                                   a2c::Val=Val(false)) where {M<:AbstractMaterial}
    # Alpha to coverage on a supersampled target: the Val(true) variant (see
    # `_coverage_on`), entered through an inference barrier.
    if a2c isa Val{false} && _coverage_active(_fragment_ops(rt.view_state))
        Base.inferencebarrier(_render_smooth_mesh_loop!)(
            rt, geo, mat, lights, proj, near, cam_pos, camera_view, mesh_shadow_fn,
            tri, clipped, sx, sy, sz, iw, xlo, xhi, ylo, yhi, log_depth, inv_log_far,
            ortho_dir, stamp, stamp_id, W, H, world_mat, modelview, normal_mat,
            mesh_clipping_planes, depth_test, depth_write, side, mirrored, has_normals,
            has_uvs, albedo_map, alpha_map, normal_map, roughness_map, metalness_map,
            specular_map, glossiness_map, physical_pbr_map, ao_map, emissive_map,
            light_map, normal_scale, has_uv_maps, uv2_attr, color_attr, tangents,
            use_vertex_colors, Val(true))
        return nothing
    end
    blend = material_transparent(mat) || _material_forces_blending(mat)
    # Object-from-world transform for alpha_hash's object-space position.
    inv_world = _material_alpha_hash(mat) ? mat4_inverse(world_mat) : Mat4()
    # three.js draws a transparent double-sided material in two passes, back
    # faces then front faces (WebGLRenderer.js:2165-2175), so the far side is
    # blended first whatever the face order.
    passes = material_transparent(mat) && side === :double ? (1:2) : (0:0)
    # Drawing only some rows (a band of the banded pass, or a scissor box), skip
    # triangles wholly outside them before their per-vertex shading.
    row_cull = (ylo > 1 || yhi < H) && _affine_mat4(modelview)
    cull_rows = _RowCull(modelview, proj)
    for pass in passes, fi in _draw_face_range(geo)
        pass_side = pass == 1 ? :back : pass == 2 ? :front : side
        i1, i2, i3 = get_face(geo, fi)
        row_cull && _tri_outside_rows(geo, i1, i2, i3, cull_rows, near, H, ylo, yhi) &&
            continue
        front_facing = true
        if pass_side !== :double
            w1 = mat4_transform_point(world_mat, get_vertex(geo, i1))
            w2 = mat4_transform_point(world_mat, get_vertex(geo, i2))
            w3 = mat4_transform_point(world_mat, get_vertex(geo, i3))
            wc = _mean3_vec3(w1, w2, w3)
            front_facing = _face_front_facing(
                w1, w2, w3, wc, cam_pos, ortho_dir) != mirrored
            (pass_side === :front ? !front_facing : front_facing) && continue
        end
        # Geometry without authored normals: fall back to the local-space
        # winding normal once per face (matching `_flat_face_normal`'s
        # fallback in the flat path) instead of indexing the empty buffer.
        fallback_n = _ZERO_V3
        if !has_normals
            fallback_n = _winding_normal(get_vertex(geo, i1), get_vertex(geo, i2),
                                         get_vertex(geo, i3))
        end
        @inbounds begin
            tri[1] = _shade_vertex(geo, i1, world_mat, normal_mat, modelview,
                                   has_normals, fallback_n, has_uvs, uv2_attr,
                                   use_vertex_colors, color_attr)
            tri[2] = _shade_vertex(geo, i2, world_mat, normal_mat, modelview,
                                   has_normals, fallback_n, has_uvs, uv2_attr,
                                   use_vertex_colors, color_attr)
            tri[3] = _shade_vertex(geo, i3, world_mat, normal_mat, modelview,
                                   has_normals, fallback_n, has_uvs, uv2_attr,
                                   use_vertex_colors, color_attr)
        end
        if pass_side === :double
            wc = _mean3_vec3(tri[1].wp, tri[2].wp, tri[3].wp)
            front_facing = _face_front_facing(
                tri[1].wp, tri[2].wp, tri[3].wp,
                wc, cam_pos, ortho_dir) != mirrored
        end
        normal_sign = front_facing ? 1.0 : -1.0
        m, origins = _clip_near_attr!(clipped, tri, 3, near, Val(tangents !== nothing))
        m < 3 && continue
        @inbounds for k in 1:m
            cv = mat4_transform_vec4(proj, clipped[k].vp)
            invw = 1.0 / cv.w
            sx[k] = (cv.x * invw + 1) * 0.5 * W
            sy[k] = (1 - cv.y * invw) * 0.5 * H
            # Depth stored in the z-buffer: NDC z by default, or the
            # logarithmic encoding of the clip-space w (= view distance) when
            # `log_depth` is set. Both are monotone in distance so the z-test
            # is unchanged; the encoded value is interpolated as a varying.
            sz[k] = log_depth ? _encode_log_depth(cv.w, inv_log_far) : cv.z * invw
            iw[k] = invw
        end
        # The r186 normal-map frame with a tangent attribute: the world tangent and
        # bitangent of each (possibly near-clipped) vertex.
        face_tangents = tangents !== nothing ?
            _face_vertex_tangents(tangents, i1, i2, i3, tri, world_mat) : nothing
        @inbounds for k in 2:(m - 1)
            if has_uv_maps
                vertex_tangents = face_tangents === nothing ? nothing :
                    _clipped_vertex_tangents(face_tangents, origins, k)
                _rasterize_tri_smooth!(rt,
                    sx[1], sy[1], sz[1], iw[1], -clipped[1].vp.z, clipped[1].wp, clipped[1].wn, clipped[1].uv, clipped[1].uv2, clipped[1].vc,
                    sx[k], sy[k], sz[k], iw[k], -clipped[k].vp.z, clipped[k].wp, clipped[k].wn, clipped[k].uv, clipped[k].uv2, clipped[k].vc,
                    sx[k+1], sy[k+1], sz[k+1], iw[k+1], -clipped[k+1].vp.z, clipped[k+1].wp, clipped[k+1].wn, clipped[k+1].uv, clipped[k+1].uv2, clipped[k+1].vc,
                    mat, lights, cam_pos, camera_view, mesh_shadow_fn,
                    albedo_map, alpha_map,
                    normal_map, roughness_map, metalness_map, specular_map,
                    glossiness_map, physical_pbr_map,
                    ao_map, emissive_map, light_map, normal_scale, mesh_clipping_planes;
                    xlo=xlo, xhi=xhi, ylo=ylo, yhi=yhi,
                    depth_test=depth_test, depth_write=depth_write,
                    stamp=nothing, stamp_id=0,
                    use_vertex_colors=use_vertex_colors, blend=blend,
                    normal_sign=normal_sign, inv_world=inv_world,
                    orthographic=ortho_dir !== nothing,
                    vertex_tangents=vertex_tangents, a2c=a2c)
            else
                _rasterize_tri_smooth_nomaps!(rt,
                    sx[1], sy[1], sz[1], iw[1], -clipped[1].vp.z, clipped[1].wp, clipped[1].wn, clipped[1].vc,
                    sx[k], sy[k], sz[k], iw[k], -clipped[k].vp.z, clipped[k].wp, clipped[k].wn, clipped[k].vc,
                    sx[k+1], sy[k+1], sz[k+1], iw[k+1], -clipped[k+1].vp.z, clipped[k+1].wp, clipped[k+1].wn, clipped[k+1].vc,
                    mat, lights, cam_pos, camera_view, mesh_shadow_fn,
                    mesh_clipping_planes;
                    xlo=xlo, xhi=xhi, ylo=ylo, yhi=yhi,
                    depth_test=depth_test, depth_write=depth_write,
                    stamp=nothing, stamp_id=0,
                    use_vertex_colors=use_vertex_colors, blend=blend,
                    normal_sign=normal_sign,
                    orthographic=ortho_dir !== nothing, a2c=a2c)
            end
        end
    end
    return nothing
end

# View-space depth, clip-space y and clip-space w for the row-band test.
struct _RowCull
    z::NTuple{4,Float64}
    y::NTuple{4,Float64}
    w::NTuple{4,Float64}
    error_scale::Float64
end

@inline _mat4_row4(m::Mat4, r::Int) =
    (Float64(mat4_get(m, r, 1)), Float64(mat4_get(m, r, 2)),
     Float64(mat4_get(m, r, 3)), Float64(mat4_get(m, r, 4)))

function _RowCull(modelview::Mat4, proj::Mat4)
    mvp = proj * modelview
    # The actual vertex path applies modelview then projection. Precombining
    # them can move vertices many pixels when large coordinates cancel. Bound
    # the absolute rounding error in either order by the product of the two
    # matrix norms and the vertex norm, allowing for both four-term dot products.
    scale = max(1.0, sum(abs, modelview.e)) *
            max(1.0, sum(abs, _mat4_row4(proj, 2)), sum(abs, _mat4_row4(proj, 4)))
    return _RowCull(_mat4_row4(modelview, 3), _mat4_row4(mvp, 2), _mat4_row4(mvp, 4),
                    64eps(Float64) * scale)
end

@inline _affine_mat4(m::Mat4) =
    iszero(mat4_get(m, 4, 1)) && iszero(mat4_get(m, 4, 2)) &&
    iszero(mat4_get(m, 4, 3)) && isone(mat4_get(m, 4, 4))

@inline _row_dot(r::NTuple{4,Float64}, p::Vec3) =
    muladd(r[1], p.x, muladd(r[2], p.y, muladd(r[3], p.z, r[4])))

# Test the expanded band edges directly in clip space. Cull only when all
# three vertices clear the same edge by more than its rounding uncertainty.
# Triangles crossing the near plane still need clipping.
@inline function _tri_outside_rows(geo::BufferGeometry, i1::Int, i2::Int, i3::Int,
                                   rows::_RowCull, near, H::Int, ylo::Int, yhi::Int)
    top = 1 - 2.0 * (ylo - 2) / H
    bottom = 1 - 2.0 * (yhi + 2) / H
    edge_error = rows.error_scale * (1 + max(abs(top), abs(bottom)))
    above = true
    below = true
    for i in (i1, i2, i3)
        p = get_vertex(geo, i)
        margin = edge_error * (abs(p.x) + abs(p.y) + abs(p.z) + 1.0)
        z = _row_dot(rows.z, p)
        isfinite(z) && z < -near - margin || return false
        w = _row_dot(rows.w, p)
        isfinite(w) && w > margin || return false
        y = _row_dot(rows.y, p)
        isfinite(y) || return false
        above &= y > top * w + margin
        below &= y < bottom * w - margin
    end
    return above | below
end

# Called through `_dispatch_material`, so it compiles only for the materials drawn.
function _render_smooth_mesh_kernel!(mat, args)
    (rt, mesh, geo, world_mat, lights, proj, view, near, cam_pos, shadow_fn, tri, clipped,
     sx, sy, sz, iw, clipping_planes, xlo, xhi, ylo, yhi, log_depth, inv_log_far, ortho_dir,
     stamp, stamp_id) = args
    _render_smooth_mesh!(rt, mesh, geo, mat, world_mat, lights, proj, view, near, cam_pos,
                         shadow_fn, tri, clipped, sx, sy, sz, iw, clipping_planes, xlo,
                         xhi, ylo, yhi, log_depth, inv_log_far, ortho_dir, stamp, stamp_id)
    return nothing
end

@inline function _render_smooth_mesh_from_mesh!(rt::RenderTarget, mesh::Mesh,
                                                world_mat::Mat4,
                                                lights, proj::Mat4, view::Mat4, near,
                                                cam_pos::Vec3, shadow_fn,
                                                tri::Vector{ShadeVtx},
                                                clipped::Vector{ShadeVtx},
                                                sx::Vector{Float64},
                                                sy::Vector{Float64},
                                                sz::Vector{Float64},
                                                iw::Vector{Float64},
                                                clipping_planes,
                                                xlo::Int, xhi::Int,
                                                ylo::Int, yhi::Int,
                                                log_depth::Bool,
                                                inv_log_far::Float64,
                                                ortho_dir, stamp, stamp_id::Int)
    geo = _mesh_geometry(mesh)
    _dispatch_material(_render_smooth_mesh_kernel!, _mesh_material(mesh),
                       (rt, mesh, geo, world_mat, lights, proj, view, near, cam_pos,
                        shadow_fn, tri, clipped, sx, sy, sz, iw, clipping_planes, xlo,
                        xhi, ylo, yhi, log_depth, inv_log_far, ortho_dir, stamp,
                        stamp_id))
    return nothing
end

function _render_smooth!(rt::RenderTarget, meshes, lights, proj, view, near, cam_pos, shadow_fn=nothing;
                         clipping_planes=_NO_PLANES,
                         xlo::Int=1, xhi::Int=typemax(Int), ylo::Int=1, yhi::Int=typemax(Int),
                         log_depth::Bool=false, inv_log_far::Float64=1.0, ortho_dir=nothing,
                         stamp=nothing, stamp_id::Int=0,
                         smooth_tri=nothing, smooth_clipped=nothing,
                         smooth_sx=nothing, smooth_sy=nothing,
                         smooth_sz=nothing, smooth_iw=nothing,
                         worlds=nothing)
    tri = smooth_tri === nothing ? Vector{ShadeVtx}(undef, 3) :
          smooth_tri::Vector{ShadeVtx}
    clipped = if smooth_clipped === nothing
        buf = ShadeVtx[]
        sizehint!(buf, 6)
        buf
    else
        buf = smooth_clipped::Vector{ShadeVtx}
        empty!(buf)
        buf
    end
    sx = smooth_sx === nothing ? Vector{Float64}(undef, 8) :
         smooth_sx::Vector{Float64}
    sy = smooth_sy === nothing ? Vector{Float64}(undef, 8) :
         smooth_sy::Vector{Float64}
    sz = smooth_sz === nothing ? Vector{Float64}(undef, 8) :
         smooth_sz::Vector{Float64}
    iw = smooth_iw === nothing ? Vector{Float64}(undef, 8) :
         smooth_iw::Vector{Float64}
    for i in eachindex(meshes)
        mesh = meshes[i]
        !is_visible(mesh) && continue
        world_mat = worlds === nothing ? compute_world_matrix(mesh) : worlds[i]
        _render_smooth_mesh_from_mesh!(rt, mesh, world_mat, lights, proj, view, near,
                                       cam_pos, shadow_fn, tri, clipped,
                                       sx, sy, sz, iw, clipping_planes,
                                       xlo, xhi, ylo, yhi, log_depth,
                                       inv_log_far, ortho_dir, stamp, stamp_id)
    end
    return rt
end

# ----------------------- Banded per-pixel pass -----------------------
# With more than one Julia thread, `render!` draws its opaque per-pixel meshes
# in row bands that worker tasks take from a shared counter, so a band of empty
# rows does not hold a thread while another band has all the work. Every band
# draws every mesh in the same order, clipped to its own rows, so each pixel
# sees exactly the depth tests and writes of a serial pass: the image is
# bit-identical to `Threads.nthreads() == 1`.

# Scratch owned by one worker for the whole pass.
struct _SmoothBandScratch
    tri::Vector{ShadeVtx}
    clipped::Vector{ShadeVtx}
    sx::Vector{Float64}
    sy::Vector{Float64}
    sz::Vector{Float64}
    iw::Vector{Float64}
    calls::_MaterialCallTable
end

function _SmoothBandScratch()
    clipped = ShadeVtx[]
    sizehint!(clipped, 6)
    return _SmoothBandScratch(Vector{ShadeVtx}(undef, 3), clipped,
                              Vector{Float64}(undef, 8), Vector{Float64}(undef, 8),
                              Vector{Float64}(undef, 8), Vector{Float64}(undef, 8),
                              _MaterialCallTable())
end

# Band height: about four bands per thread, so the shared counter can balance
# rows of uneven cost, but at least 16 rows, since every band repeats the
# per-triangle setup of every mesh.
const _SMOOTH_BAND_MIN_ROWS = 16

@inline function _smooth_band_layout(ylo::Int, yhi::Int)
    rows = yhi - ylo + 1
    threads = Threads.nthreads()
    (threads <= 1 || rows < 2 * _SMOOTH_BAND_MIN_ROWS) && return 0, 0, 1
    band_rows = max(_SMOOTH_BAND_MIN_ROWS, cld(rows, 4 * threads))
    bands = cld(rows, band_rows)
    return band_rows, bands, min(threads, bands)
end

# A `ShaderMaterial` program is caller code, which `render!` does not assume to
# be thread-safe: a pass that draws one stays serial.
_runs_caller_program(@nospecialize(mat)) = false
_runs_caller_program(mat::ShaderMaterial) = mat.program !== nothing

# Sampling a texture brings a stale UV matrix up to date and stores it. Do that
# for every texture a mesh's material holds before the bands start, so worker
# tasks only read the matrices. A texture whose transform is invalid is left
# alone: sampling it throws, in a worker as in a serial pass.
@generated function _refresh_material_texture_matrices!(mat::M) where {M<:AbstractMaterial}
    calls = Expr[]
    for i in 1:fieldcount(M)
        T = fieldtype(M, i)
        typeintersect(T, Union{Texture,CubeTexture}) === Union{} && continue
        push!(calls, :(_refresh_texture_matrix!(getfield(mat, $i))))
    end
    return Expr(:block, calls..., :(return nothing))
end

_refresh_texture_matrix!(@nospecialize(x)) = nothing
function _refresh_texture_matrix!(tex::Texture)
    tex.matrix_auto_update || return nothing
    try
        _texture_update_matrix_if_stale!(tex)
    catch err
        err isa ArgumentError || rethrow()
    end
    return nothing
end
function _refresh_texture_matrix!(cube::CubeTexture)
    for face in cube.faces
        _refresh_texture_matrix!(face)
    end
    return nothing
end

# Draw `meshes` (with their world matrices `worlds`) per pixel into rows
# `ylo:yhi`, in bands across threads when `threaded` and the target and thread
# count allow,
# otherwise serially (with the cache's scratch when there is a cache).
function _render_smooth_opaque!(rt::RenderTarget, meshes, worlds, lights, proj, view,
                                near, cam_pos, shadow_fn, clipping_planes,
                                xlo::Int, xhi::Int, ylo::Int, yhi::Int,
                                log_depth::Bool, inv_log_far::Float64, ortho_dir,
                                cache, threaded::Bool)
    band_rows, bands, workers = threaded ? _smooth_band_layout(ylo, min(yhi, rt.height)) :
        (0, 0, 1)
    if workers > 1
        for mesh in meshes
            _runs_caller_program(_mesh_material(mesh)) && (workers = 1; break)
        end
    end
    if workers <= 1
        if cache === nothing
            _render_smooth!(rt, meshes, lights, proj, view, near, cam_pos, shadow_fn;
                            clipping_planes=clipping_planes,
                            xlo=xlo, xhi=xhi, ylo=ylo, yhi=yhi, log_depth=log_depth,
                            inv_log_far=inv_log_far, ortho_dir=ortho_dir, worlds=worlds)
        else
            _render_smooth!(rt, meshes, lights, proj, view, near, cam_pos, shadow_fn;
                            clipping_planes=clipping_planes,
                            xlo=xlo, xhi=xhi, ylo=ylo, yhi=yhi, log_depth=log_depth,
                            inv_log_far=inv_log_far, ortho_dir=ortho_dir,
                            smooth_tri=cache.smooth_tri,
                            smooth_clipped=cache.smooth_clipped, smooth_sx=cache.sx,
                            smooth_sy=cache.sy, smooth_sz=cache.sz,
                            smooth_iw=cache.smooth_iw, worlds=worlds)
        end
        return nothing
    end
    for mesh in meshes
        _refresh_material_texture_matrices!(_mesh_material(mesh))
    end
    if cache === nothing
        scratch = [_SmoothBandScratch() for _ in 1:workers]
        counter = Threads.Atomic{Int}(workers)
        failures = Vector{Any}(nothing, workers)
    else
        scratch = cache.smooth_bands
        while length(scratch) < workers
            push!(scratch, _SmoothBandScratch())
        end
        counter = cache.smooth_band_counter
        counter[] = workers
        failures = cache.smooth_band_failures
        resize!(failures, workers)
        fill!(failures, nothing)
    end
    _run_smooth_bands!(rt, meshes, worlds, lights, proj, view, near, cam_pos,
                       shadow_fn, clipping_planes, xlo, xhi, ylo, yhi, log_depth,
                       inv_log_far, ortho_dir, scratch, counter, failures,
                       band_rows, bands, workers)
    # A failure ends the pass as in a serial draw: a failed worker's exception
    # is rethrown as itself, not wrapped in a task-failure exception, and the
    # cache keeps no exception (nor the objects it references).
    for worker in 1:workers
        failure = failures[worker]
        failure === nothing && continue
        fill!(failures, nothing)
        throw(failure)
    end
    return nothing
end

function _run_smooth_bands!(rt::RenderTarget, meshes, worlds, lights, proj, view, near,
                            cam_pos, shadow_fn, clipping_planes, xlo::Int, xhi::Int,
                            ylo::Int, yhi::Int, log_depth::Bool, inv_log_far::Float64,
                            ortho_dir, scratch::Vector{_SmoothBandScratch},
                            counter::Threads.Atomic{Int}, failures::Vector{Any},
                            band_rows::Int, bands::Int, workers::Int)
    function draw_bands(worker)
        s = scratch[worker]
        previous_calls = _install_material_calls!(s.calls)
        try
            # Reserve one band per worker. An idle worker drops its material
            # slots at frame end and would have to allocate them again.
            band = worker
            while band <= bands
                band_lo = ylo + (band - 1) * band_rows
                band_hi = min(band_lo + band_rows - 1, yhi)
                _render_smooth!(rt, meshes, lights, proj, view, near, cam_pos, shadow_fn;
                                clipping_planes=clipping_planes,
                                xlo=xlo, xhi=xhi, ylo=band_lo, yhi=band_hi,
                                log_depth=log_depth, inv_log_far=inv_log_far,
                                ortho_dir=ortho_dir, smooth_tri=s.tri,
                                smooth_clipped=s.clipped, smooth_sx=s.sx,
                                smooth_sy=s.sy, smooth_sz=s.sz, smooth_iw=s.iw,
                                worlds=worlds)
                workers == bands && break
                band = Threads.atomic_add!(counter, 1) + 1
            end
        catch err
            failures[worker] = err
            Threads.atomic_xchg!(counter, bands)   # the other workers stop too
        finally
            _restore_material_calls!(previous_calls)
        end
        return nothing
    end
    # Share the frame arguments once. Each task captures only a reference
    # and a scratch index. The caller handles one share of the work.
    job = Ref(draw_bands)
    @sync begin
        for worker in 2:workers
            Threads.@spawn job[](worker)
        end
        draw_bands(1)
    end
    return nothing
end

# Smooth-shaded opaque InstancedMesh draws. A function barrier: the instanced
# material is stored untyped, so specializing here dispatches once per object
# rather than once per instance (each dynamic call boxed its arguments).
function _render_instanced_mesh_smooth!(rt::RenderTarget, geo, mat::M,
                                        instance_colors::Vector{Color3{Float64}},
                                        instance_matrices::Vector{Mat4{Float64}},
                                        base::Mat4, instanced_slot::Int, lights,
                                        proj::Mat4, view::Mat4, near, cam_pos::Vec3,
                                        shadow_fn, tri::Vector{ShadeVtx},
                                        clipped::Vector{ShadeVtx}, sx, sy, sz,
                                        iw::Vector{Float64}, clipping_planes,
                                        xlo::Int, xhi::Int, ylo::Int, yhi::Int,
                                        log_depth::Bool, inv_log_far, ortho_dir,
                                        cache, frustum, bounds_cache) where {M<:AbstractMaterial}
    mirrored = _world_mirrors_faces(base)
    @inbounds for instance_index in eachindex(instance_matrices)
        world = base * instance_matrices[instance_index]
        if frustum !== nothing
            _mesh_in_frustum(frustum, geo, world, bounds_cache) || continue
        end
        instance_material = cache === nothing ?
            _with_vertex_color(mat, instance_colors[instance_index]) :
            _cached_instanced_material_at(cache.instanced_materials, instanced_slot,
                                          instance_index, mat)
        _render_smooth_geometry!(rt, geo, instance_material, world, lights,
                                 proj, view, near, cam_pos, shadow_fn,
                                 tri, clipped, sx, sy, sz, iw,
                                 clipping_planes, xlo, xhi, ylo, yhi,
                                 log_depth, inv_log_far, ortho_dir, nothing, 0;
                                 mirrored=mirrored)
    end
    return nothing
end

function _render_instanced_mesh_flat!(rt::RenderTarget, geo, mat, instance_materials,
                                      instance_colors::Vector{Color3{Float64}},
                                      instance_matrices::Vector{Mat4{Float64}},
                                      base::Mat4, lights, proj::Mat4, view::Mat4,
                                      near, cam_pos::Vec3, tri, clipped, sx, sy, sz,
                                      shadow_fn, clipping_planes::AbstractVector{<:Plane},
                                      colorbuf, xlo::Int, xhi::Int, ylo::Int, yhi::Int,
                                      log_depth::Bool, inv_log_far, ortho_dir,
                                      stamp_cache, frustum, bounds_cache)
    wireframe = material_wireframe(mat)
    mesh_clipping_planes = _combined_clipping_planes(clipping_planes,
                                                     material_clipping_planes(mat),
                                                     _material_clip_intersection(mat))
    use_pooled_flat_path = colorbuf isa Vector{Color3{Float64}} &&
                           !wireframe && shadow_fn === nothing &&
                           isempty(mesh_clipping_planes) && !log_depth &&
                           !material_transparent(mat) &&
                           !_render_pooled_uses_fragment_alpha(geo, mat)
    flat_attr_tri = stamp_cache === nothing ? nothing : stamp_cache.smooth_tri
    flat_attr_clipped = stamp_cache === nothing ? nothing : stamp_cache.smooth_clipped
    flat_iw = stamp_cache === nothing ? nothing : stamp_cache.smooth_iw
    mirrored = _world_mirrors_faces(base)
    @inbounds for instance_index in eachindex(instance_matrices)
        world = base * instance_matrices[instance_index]
        if frustum !== nothing
            _mesh_in_frustum(
                frustum, geo, world, bounds_cache) || continue
        end
        instance_material = instance_materials === nothing ?
                            _with_vertex_color(mat, instance_colors[instance_index]) :
                            instance_materials[instance_index]
        if wireframe
            _render_wireframe_mesh_cached!(rt, geo, instance_material, world, proj, view, near,
                                           xlo, xhi, ylo, yhi, stamp_cache, lights, cam_pos,
                                           shadow_fn)
        elseif use_pooled_flat_path
            _rasterize_geo_flat_pooled!(rt, geo, world, instance_material,
                                        lights, proj, view, near, cam_pos,
                                        tri, clipped, sx, sy, sz, colorbuf;
                                        xlo=xlo, xhi=xhi, ylo=ylo, yhi=yhi,
                                        ortho_dir=ortho_dir,
                                        flat_attr_tri=flat_attr_tri,
                                        flat_attr_clipped=flat_attr_clipped,
                                        flat_iw=flat_iw, mirrored=mirrored)
        else
            _rasterize_geo_flat!(rt, geo, world, mirrored, instance_material,
                                 lights, proj, view, near, cam_pos, tri, clipped, sx, sy, sz;
                                 shadow_fn=shadow_fn, clipping_planes=mesh_clipping_planes,
                                 colorbuf=colorbuf,
                                 xlo=xlo, xhi=xhi, ylo=ylo, yhi=yhi,
                                 log_depth=log_depth, inv_log_far=inv_log_far,
                                 ortho_dir=ortho_dir,
                                 flat_attr_tri=flat_attr_tri,
                                 flat_attr_clipped=flat_attr_clipped,
                                 flat_iw=flat_iw)
        end
    end
    return nothing
end

"""
    render!(rt, scene, camera; shading=:flat)

Render a scene with a camera into a RenderTarget using CPU rasterization.

Triangles are transformed to view space, clipped against the camera near plane,
then projected and rasterized with a z-buffer; fragments beyond a finite far
plane are discarded. Geometry straddling either depth boundary keeps its visible
portion. Scratch buffers are reused across faces to keep per-frame allocation
bounded.

`shading=:flat` (default) evaluates one colour per face (fast). `shading=:smooth`
interpolates per-vertex world position and normal perspective-correctly and
shades each pixel, matching three.js smooth shading.

The target holds linear radiance; [`output_pass`](@ref) applies tone mapping and
the sRGB encoding. Scene fog is mixed into that linear radiance per fragment,
so `render!` followed by `output_pass` equals three.js rendering into a linear
render target followed by `OutputPass`. Drawing straight to an sRGB canvas,
three.js r186 mixes fog after the output conversion instead (see [`Fog`](@ref)).
`MeshDepthMaterial`, `MeshDistanceMaterial` and `MeshNormalMaterial` values are
written as three.js writes them to the canvas, without tone mapping or colour-space
conversion (depth.glsl.js, distance.glsl.js and meshnormal.glsl.js include neither),
so compare them with a
three.js canvas without `output_pass`'s sRGB step (`OutputPass`, like
`output_pass`, encodes them).

`frustum_cull=true` (default) skips any mesh whose world-space bounding sphere
lies entirely outside the camera view-projection frustum (three.js
`frustumCulled`). It never changes the image for in-view meshes; set it `false`
to draw every mesh unconditionally. A node with `frustum_culled = false`
(three.js `Object3D.frustumCulled`) is never culled; `frustum_cull=false` turns
culling off for every node whatever its `frustum_culled`.

`clipping_planes` (default empty) is a set of world-space [`Plane`](@ref)s. Each
fragment on the negative side of any plane is discarded (three.js
`renderer.clippingPlanes`), applied per pixel in both the flat and smooth paths.
Renderer planes affect the camera view only. A clipped object still casts
shadows. To clip the caster itself, use material planes with `clip_shadows=true`.

`scissor_test=false` and `scissor=nothing` mirror the WebGLRenderer scissor state
(`setScissorTest`, `setScissor`). When `scissor_test` is set and a rectangle
`scissor = (x, y, w, h)` is supplied, both the background clear and every
rasterized fragment are clamped to that pixel box, leaving the rest of the target
untouched. The rectangle uses the same top-left origin as the render target's
pixel array: `x` is the 0-based left column, `y` is the 0-based top row, and
`w`/`h` are the box width/height in pixels. The top-left origin differs from
WebGL's bottom-left origin. Julia stores the H×W×3 array in column-major order.
The box is clamped to the buffer, so partially off-screen rectangles are safe.

`sort_objects=true` mirrors `WebGLRenderer.sortObjects`: opaque meshes are drawn
front-to-back by view-space depth to reduce overdraw. Draw order can affect
equal-depth fragments, stencil operations and materials with depth writes
disabled. Transparent meshes keep their back-to-front order for alpha blending.

With `sort_objects=true`, each object's `render_order` (three.js
`Object3D.renderOrder`, default 0) and the `render_order` of its nearest
[`Group`](@ref) ancestor (three.js `groupOrder`) take precedence over depth:
the opaque pass draws its objects in ascending (group order, render order),
and so does the transparent pass, back to front within equal keys, as
three.js `painterSortStable` and `reversePainterSortStable` do. Every opaque
object is still drawn before any transparent one. With `sort_objects=false`,
as in three.js, `render_order` has no effect. A NaN `render_order` is an error.

`logarithmic_depth=false` mirrors `WebGLRenderer.logarithmicDepthBuffer`. When
enabled, the z-buffer stores `log2(max(1e-6, w + 1)) / log2(far + 1)` (with `w`
the clip-space w, i.e. the positive view distance) instead of NDC z. An infinite
far plane uses `floatmax(Float64)` as the finite normalization limit. The encoding
is monotone in distance, so the "nearer fragment wins" depth test is unchanged,
while precision is spread logarithmically to stay usable across very large
far/near ratios where linear NDC z collapses onto the far plane. The encoding is
interpolated as a vertex varying across each triangle, matching three.js without
`EXT_frag_depth`. All opaque and transparent meshes, wireframes, sprites, lines and points use
this depth convention, including instances. Orthographic cameras retain NDC z.
When drawing separate primitive passes into the same target, pass the same
`logarithmic_depth` setting to each pass.

Pass `cache=RenderCache()` when rendering repeated frames with the same target
shape to reuse traversal lists, pass buckets, triangle scratch buffers, and the
transparent-pass stamp buffer. Leaving `cache=nothing` preserves the historical
allocation behavior.

`threaded=true` (default) draws the opaque per-pixel meshes in row bands across
`Threads.nthreads()` threads when Julia runs with more than one, the active region
has at least 32 rows, and no mesh in the pass uses a `ShaderMaterial` program (caller
code, not assumed thread-safe). The image is identical to the serial one. Set
`threaded=false` when the caller already renders frames in parallel.
"""
function render!(rt::RenderTarget, scene::Scene, camera::AbstractCamera; kwargs...)
    return _render_camera!(rt, scene, camera, nothing; kwargs...)
end

@inline _viewport_projection(proj::Mat4, width::Int, height::Int, ::Nothing) = proj

function _viewport_projection(proj::Mat4, width::Int, height::Int,
                               viewport::NTuple{4,Int})
    x, y, w, h = viewport
    scale_x, scale_y = w / width, h / height
    offset_x = 2.0 * (x / width) + scale_x - 1.0
    offset_y = 1.0 - 2.0 * (y / height) - scale_y
    # Embed the viewport in target clip space. Its top-left pixel origin is
    # independent of the scissor; clip w and depth remain unchanged.
    mapping = Mat4{Float64}((scale_x, 0.0, 0.0, 0.0,
                             0.0, scale_y, 0.0, 0.0,
                             0.0, 0.0, 1.0, 0.0,
                             offset_x, offset_y, 0.0, 1.0))
    return mapping * proj
end

# The parented lights a frame collects keep their world matrix for that frame
# (`_arm_light_world_cache!`); disarm them however the frame ends.
function _render_camera!(rt::RenderTarget, scene::Scene, camera::AbstractCamera,
                         viewport::Union{Nothing,NTuple{4,Int}}; cache=nothing, kwargs...)
    # A cache's light list still holds the previous frame's lights; empty it so
    # a failure before this frame collects and arms its lights disarms nothing.
    lights = cache === nothing ? SceneLight[] : empty!(cache.lights)
    calls = cache === nothing ? _MaterialCallTable() : cache.material_calls
    previous_calls = _begin_material_calls!(calls)
    # Band workers' tables start and end every frame too, so one that is idle
    # this frame drops its slots (and the objects they reference).
    if cache !== nothing
        for band in cache.smooth_bands
            _begin_material_frame!(band.calls)
        end
    end
    try
        return _render_camera_frame!(rt, scene, camera, viewport, lights;
                                     cache=cache, kwargs...)
    finally
        _disarm_light_world_cache!(lights)
        _end_material_calls!(calls, previous_calls)
        if cache !== nothing
            for band in cache.smooth_bands
                _end_material_frame!(band.calls)
            end
        end
    end
end

# Placeholders for the smooth-instance scratch of uncached :flat frames; only
# :smooth frames read that scratch, so these stay empty.
const _UNUSED_SHADE_VTX = ShadeVtx[]
const _UNUSED_SHADE_IW = Float64[]

# ShadowMaterial and MeshDistanceMaterial instances take the per-pixel path in
# :flat frames too, whose uncached scratch is the shared unused sentinel: give
# such a draw buffers of its own.
@inline function _instance_smooth_scratch(tri, clipped, iw)
    tri === _UNUSED_SHADE_VTX || return tri, clipped, iw
    buffer = ShadeVtx[]
    sizehint!(buffer, 6)
    return Vector{ShadeVtx}(undef, 3), buffer, Vector{Float64}(undef, 8)
end

@noinline function _validate_render_triangles!(meshes, instanced, context::String="render!")
    # Within this validation pass, successive drawables that share the same
    # geometry also share its index check. Keep no validation between frames
    # because the geometry's public buffers can be edited in place.
    last_geometry = nothing
    for mesh in meshes
        geometry = _mesh_geometry(mesh)
        if geometry !== last_geometry
            _validate_triangle_geometry_indices(geometry, context)
            last_geometry = geometry
        end
    end
    for mesh in instanced
        _validate_instanced_mesh(mesh, context)
        _check_instanced_bump(_instanced_material(mesh), context)
        _instanced_triangle_drawable(mesh) || continue
        geometry = _instanced_geometry(mesh)
        if geometry !== last_geometry
            _validate_triangle_geometry_indices(geometry, context)
            last_geometry = geometry
        end
    end
    return nothing
end

function _render_camera_frame!(rt::RenderTarget, scene::Scene, camera::AbstractCamera,
                         viewport::Union{Nothing,NTuple{4,Int}},
                         light_buffer::Vector{SceneLight};
                 shading::Symbol=:flat, shadows::Bool=false, shadow_resolution::Int=512,
                 frustum_cull::Bool=true, clipping_planes::AbstractVector{<:Plane}=_NO_PLANES,
                 scissor::Union{Nothing,NTuple{4,Int}}=nothing, scissor_test::Bool=false,
                 sort_objects::Bool=true, logarithmic_depth::Bool=false,
                 cache=nothing, threaded::Bool=true)
    proj = _viewport_projection(projection_matrix(camera), rt.width, rt.height, viewport)
    camera_position, camera_target, camera_up = _camera_world_pose(camera)
    view = view_matrix(camera)
    original_target = rt
    inv_log_far = _camera_log_depth_factor(camera, logarithmic_depth)
    log_depth = !iszero(inv_log_far)
    rt = _with_render_state(rt, _scene_render_fog(scene), view, inv_log_far)
    near = _camera_near(camera)
    far = _camera_far(camera)
    W, H = rt.width, rt.height

    (shading === :flat || shading === :smooth) ||
        throw(ArgumentError("shading must be :flat or :smooth, got :$shading"))
    isempty(clipping_planes) ||
        Base.inferencebarrier(_check_alpha_to_coverage_tree)(scene, true)

    # Scissor rectangle → inclusive 1-based pixel bounds, clamped to the buffer.
    # Active only when scissor testing is on and a rectangle is supplied; otherwise
    # the full target is used (xlo=ylo=1, xhi=W, yhi=H).
    use_scissor = scissor_test && scissor !== nothing
    xlo = 1; xhi = W; ylo = 1; yhi = H
    if use_scissor
        xlo, xhi, ylo, yhi = _scissor_bounds(rt, scissor)
    end

    # Clear: full frame normally, or only the scissor box under scissor testing.
    if use_scissor
        clear_rect!(rt, _scene_clear_color(scene), xlo, xhi, ylo, yhi)
    else
        clear!(rt, _scene_clear_color(scene))
    end
    _fill_scene_background!(rt, scene, proj, view, camera_position,
                            camera isa OrthographicCamera, viewport, xlo, xhi, ylo, yhi)

    # Orthographic cameras project along a constant direction, so back-face
    # culling must test against that direction (the camera's backward axis)
    # rather than the eye-point vector `cam_pos - wc`, which is exact only for
    # perspective projection. `nothing` selects the perspective test.
    ortho_dir = camera isa OrthographicCamera ?
        _camera_backward_from_view(view) : nothing

    layer_mask = _object_layer_mask(camera)
    cache === nothing || _reset_render_cache_scene_refs!(cache; keep_band_slots=true)
    _update_scene_lods!(scene, camera)

    if cache === nothing
        meshes = Mesh[]
        mesh_worlds = Mat4{Float64}[]
        instanced = InstancedMesh[]
        instanced_worlds = Mat4{Float64}[]
        primitive_flags = _RenderPrimitiveFlags()
        primitives = AbstractObject3D[]
        primitive_worlds = Mat4{Float64}[]
        group_orders = _collect_render_drawables_worlds_into!(meshes, mesh_worlds, instanced,
                                                              instanced_worlds, scene,
                                                              primitive_flags, primitives,
                                                              primitive_worlds)
        lights = _collect_lights_into!(light_buffer, scene, layer_mask)
    else
        primitive_flags = cache.primitive_flags
        group_orders = _collect_render_drawables_worlds_into!(cache.meshes, cache.mesh_worlds,
                                                              cache.instanced,
                                                              cache.instanced_worlds,
                                                              scene, primitive_flags,
                                                              cache.primitives,
                                                              cache.primitive_worlds)
        meshes = cache.meshes
        mesh_worlds = cache.mesh_worlds
        instanced = cache.instanced
        instanced_worlds = cache.instanced_worlds
        primitives = cache.primitives
        primitive_worlds = cache.primitive_worlds
        lights = _collect_lights_into!(light_buffer, scene, layer_mask)
    end
    _arm_light_world_cache!(lights)
    _filter_object_layers!(meshes, mesh_worlds, layer_mask)
    _filter_object_layers!(instanced, instanced_worlds, layer_mask)
    _filter_object_layers!(primitives, primitive_worlds, layer_mask)
    _prepare_displaced_instances!(instanced)
    _prepare_scene_environment!(instanced, scene)
    cache === nothing || _prepare_instanced_material_states!(cache.instanced_materials, instanced)
    if cache === nothing
        _prepare_morph_render_meshes!(meshes)
        _append_skinned_render_meshes_worlds!(meshes, mesh_worlds, scene; layer_mask=layer_mask)
    else
        _prepare_morph_render_meshes!(meshes, cache.morph_meshes, cache.morph_positions)
        _append_skinned_render_meshes_worlds!(meshes, mesh_worlds, scene,
                                              cache.skinned, cache.skinned_meshes,
                                              cache.skinned_matrices,
                                              cache.morph_positions; layer_mask=layer_mask)
    end
    _prepare_displaced_render_meshes!(meshes, scene)
    _prepare_scene_environment!(meshes, scene)
    # Validate every triangle drawable before frustum, shadow, shader, or
    # rasterization code can index its buffers. The checks are allocation-free.
    _validate_render_triangles!(meshes, instanced)
    shadow_fn = if shadows
        # The world matrices of this frame's single traversal (three.js
        # updateMatrixWorld once per frame), not a walk to the root per caster.
        if cache === nothing
            _build_shadow_query_from_drawables!(IdDict{AbstractLight,ShadowMap}(), nothing,
                lights, meshes, mesh_worlds, instanced, instanced_worlds;
                resolution=shadow_resolution,
                primitives=primitives, primitive_worlds=primitive_worlds)
        else
            _build_shadow_query_from_drawables!(cache.shadow_maps, cache.shadow_depths,
                lights, meshes, mesh_worlds, instanced, instanced_worlds;
                resolution=shadow_resolution,
                primitives=primitives, primitive_worlds=primitive_worlds,
                morph_scratch=cache.morph_positions)
        end
    else
        nothing
    end
    shadow_fn === nothing || _check_primitive_receive_shadow(primitives, "render!")

    # View-projection frustum for culling whole meshes that fall offscreen.
    frustum = frustum_cull ? frustum_from_matrix(proj * view) : nothing
    # Local bounding spheres serve both culling and draw-order depths.
    bounds_cache = cache === nothing ? _MeshBoundsCache() : cache.bounds

    # Reused scratch buffers (bounded allocation per frame).
    if cache === nothing
        tri = Vector{Vec4{Float64}}(undef, 3)
        clipped = Vector{Vec4{Float64}}(undef, 0)
        sizehint!(clipped, 6)
        sx = Vector{Float64}(undef, 8)
        sy = Vector{Float64}(undef, 8)
        sz = Vector{Float64}(undef, 8)
    else
        tri = cache.tri
        clipped = cache.clipped
        empty!(clipped)
        sx = cache.sx
        sy = cache.sy
        sz = cache.sz
    end
    colorbuf = cache === nothing ? Color3{Float64}[] : cache.colors

    # Opaque pass first (writes the depth buffer). Per-mesh shading mode honours
    # the mesh's `flat_shading` override, else the renderer default. Opaque meshes
    # are collected (not drawn inline) so they can optionally be drawn front-to-
    # back; the z-buffer keeps opaque output order-independent, so this affects
    # only overdraw work, never the final pixels.
    if cache === nothing
        transparent = Mesh[]
        transparent_worlds = Mat4{Float64}[]
        opaque_flat = Mesh[]
        opaque_flat_worlds = Mat4{Float64}[]
        smooth_meshes = Mesh[]
        smooth_worlds = Mat4{Float64}[]
    else
        transparent = cache.transparent
        transparent_worlds = cache.transparent_worlds
        opaque_flat = cache.opaque_flat
        opaque_flat_worlds = cache.opaque_flat_worlds
        smooth_meshes = cache.smooth_meshes
        smooth_worlds = cache.smooth_worlds
        empty!(transparent)
        empty!(transparent_worlds)
        empty!(opaque_flat)
        empty!(opaque_flat_worlds)
        empty!(smooth_meshes)
        empty!(smooth_worlds)
    end
    wireframe_meshes = cache === nothing ? Mesh[] : cache.wireframe_meshes
    wireframe_worlds = cache === nothing ? Mat4{Float64}[] : cache.wireframe_worlds
    empty!(wireframe_meshes)
    empty!(wireframe_worlds)
    for i in eachindex(meshes)
        mesh = meshes[i]
        world = mesh_worlds[i]
        geo = _mesh_geometry(mesh)
        mat = _mesh_material(mesh)
        if frustum !== nothing && _object_frustum_culled(mesh)
            _mesh_in_frustum(frustum, geo, world, bounds_cache) || continue
        end
        if material_wireframe(mat)
            push!(wireframe_meshes, mesh)
            push!(wireframe_worlds, world)
        elseif is_transparent_material(mat)
            push!(transparent, mesh)
            push!(transparent_worlds, world)
        elseif _mesh_is_flat(mesh, shading)
            push!(opaque_flat, mesh)
            push!(opaque_flat_worlds, world)
        else
            push!(smooth_meshes, mesh)
            push!(smooth_worlds, world)
        end
    end

    # Front-to-back draw order for opaque meshes (nearest first = largest, least-
    # negative view-space z). Pure draw-order optimisation; pixels are unchanged.
    if sort_objects
        depth_scratch = cache === nothing ? nothing : cache.mesh_depths
        _sort_meshes_by_depth!(opaque_flat, opaque_flat_worlds, view, true,
                               depth_scratch, bounds_cache)
        _sort_meshes_by_depth!(smooth_meshes, smooth_worlds, view, true,
                               depth_scratch, bounds_cache)
    end

    # three.js sorts its opaque and transparent lists by group order, then
    # renderOrder, ahead of material and depth (WebGLRenderLists.js:1-51), and
    # only when sortObjects is set (WebGLRenderer.js:1714-1716). Each distinct
    # key runs the opaque pass below in ascending order; a scene whose drawables
    # share one key (the default 0) draws exactly as before. The depth scratch
    # is free again once the sorts above are done.
    order_count, order_keys = sort_objects ?
        _render_order_buckets(cache === nothing ? nothing : cache.mesh_depths,
                              meshes, instanced, primitives, group_orders) :
        (1, _DEFAULT_RENDER_ORDER_KEYS)

    # Concretely typed even for :flat frames, which never read them: union-typed
    # scratch here would push the opaque instanced and transparent pass calls
    # below past union splitting, and their dynamic calls box the matrix and
    # scalar arguments every frame.
    smooth_scratch = cache === nothing && shading === :smooth
    smooth_instance_tri = cache !== nothing ? cache.smooth_tri :
        smooth_scratch ? Vector{ShadeVtx}(undef, 3) : _UNUSED_SHADE_VTX
    smooth_instance_clipped = if cache !== nothing
        cache.smooth_clipped
    elseif smooth_scratch
        buffer = ShadeVtx[]
        sizehint!(buffer, 6)
        buffer
    else
        _UNUSED_SHADE_VTX
    end
    smooth_instance_iw = cache !== nothing ? cache.smooth_iw :
        smooth_scratch ? Vector{Float64}(undef, 8) : _UNUSED_SHADE_IW

    primitive_stamp = if primitive_flags.sprites || primitive_flags.lines
        cache === nothing ? zeros(Int, H, W) :
        _render_cache_primitive_stamp!(cache, H, W)
    else
        _EMPTY_INT_STAMP
    end
    # Opaque and transparent primitives share one sequence of stamp IDs for
    # this frame, so drawing another object does not clear the whole viewport.
    sprite_state = if cache === nothing
        _SpriteRenderState(primitive_stamp, 0)
    else
        state = cache.sprite_state
        state.stamp = primitive_stamp
        state.stamp_id = 0
        state
    end
    vp = proj * view
    for order_bucket in 1:order_count
        for i in eachindex(opaque_flat)
            mesh = opaque_flat[i]
            _in_render_order_bucket(mesh, order_keys, order_bucket, order_count) ||
                continue
            _rasterize_flat_mesh_from_mesh!(rt, mesh, opaque_flat_worlds[i], lights,
                                            proj, view, near, camera_position, tri, clipped,
                                            sx, sy, sz, colorbuf, 1.0, nothing, 0,
                                            shadow_fn, xlo, xhi, ylo, yhi,
                                            clipping_planes, log_depth, inv_log_far,
                                            ortho_dir,
                                            cache === nothing ? nothing : cache.smooth_tri,
                                            cache === nothing ? nothing : cache.smooth_clipped,
                                            cache === nothing ? nothing : cache.smooth_iw)
        end

        # InstancedMesh: same geometry/material drawn at each instance transform.
        isempty(instanced) ||
            _render_opaque_instanced_all!(
                rt, instanced, instanced_worlds, shading, lights, proj, view, near,
                camera_position, shadow_fn, tri, clipped, sx, sy, sz, smooth_instance_tri,
                smooth_instance_clipped, smooth_instance_iw, clipping_planes, colorbuf,
                xlo, xhi, ylo, yhi, log_depth, inv_log_far, ortho_dir, cache, frustum,
                bounds_cache, order_keys, order_bucket, order_count)

        # Smooth (per-pixel) opaque meshes share the same depth buffer.
        if order_count == 1
            isempty(smooth_meshes) ||
                _render_smooth_opaque!(rt, smooth_meshes, smooth_worlds, lights, proj, view,
                                       near, camera_position, shadow_fn, clipping_planes,
                                       xlo, xhi, ylo, yhi, log_depth, inv_log_far,
                                       ortho_dir, cache, threaded)
        else
            for i in eachindex(smooth_meshes)
                mesh = smooth_meshes[i]
                _in_render_order_bucket(mesh, order_keys, order_bucket, order_count) ||
                    continue
                _render_smooth_opaque!(rt, (mesh,), (smooth_worlds[i],), lights, proj, view,
                                       near, camera_position, shadow_fn, clipping_planes,
                                       xlo, xhi, ylo, yhi, log_depth, inv_log_far,
                                       ortho_dir, cache, threaded)
            end
        end

        # Opaque wireframes and primitive objects participate in the depth pass
        # before any transparent object is blended.
        for i in eachindex(wireframe_meshes)
            mesh = wireframe_meshes[i]
            _in_render_order_bucket(mesh, order_keys, order_bucket, order_count) ||
                continue
            _primitive_transparent(_mesh_material(mesh)) && continue
            _render_wireframe_mesh_from_mesh!(
                rt, mesh, wireframe_worlds[i], proj, view, near,
                xlo, xhi, ylo, yhi, cache, lights, camera_position, shadow_fn)
        end

        for primitive_index in eachindex(primitives)
            object = primitives[primitive_index]
            _render_primitive_blends(object) && continue
            _in_render_order_bucket(object, order_keys, order_bucket, order_count) ||
                continue
            _dispatch_refs(_draw_primitive_object!,
                           (rt, primitive_worlds[primitive_index], camera, proj, view, vp,
                            near, W, H, clipping_planes, xlo, xhi, ylo, yhi, cache,
                            sprite_state, primitive_stamp),
                           object)
        end
    end

    # Transparent pass: merge ordinary meshes and individual instance
    # transforms into one back-to-front draw list. Depth writes follow each
    # material's `depth_write` field. The order is required for blending and is
    # kept regardless of `sort_objects`. The pass runs behind one function
    # barrier per frame (its only union argument is `shadow_fn`, so the call is
    # union-split and static), and the per-item calls inside are static.
    _transparent_pass_has_candidates(transparent, instanced, wireframe_meshes,
                                     primitives) &&
        _render_transparent_pass!(
            rt, transparent, transparent_worlds, instanced, instanced_worlds,
            wireframe_meshes, wireframe_worlds, primitives, primitive_worlds, shading,
            lights, proj, view, near, camera, camera_position, shadow_fn, tri,
            clipped, sx, sy, sz, colorbuf, smooth_instance_tri, smooth_instance_clipped,
            smooth_instance_iw, clipping_planes, xlo, xhi, ylo, yhi, W, H, log_depth,
            inv_log_far, ortho_dir, cache, frustum_cull, bounds_cache, sort_objects,
            primitive_stamp, sprite_state, group_orders)

    return original_target
end

# Instanced meshes whose instances are drawn by the transparent pass.
@inline function _instanced_in_transparent_pass(im)
    _instanced_triangle_drawable(im) || return false
    mat = _instanced_material(im)
    return material_wireframe(mat) ? _primitive_transparent(mat) :
           is_transparent_material(mat)
end

# Whether the transparent pass can draw anything this frame; frames without
# candidates skip it.
function _transparent_pass_has_candidates(transparent, instanced::Vector,
                                          wireframe_meshes, primitives)
    (isempty(transparent) && isempty(wireframe_meshes) && isempty(primitives)) ||
        return true
    for im in instanced
        _instanced_in_transparent_pass(im) && return true
    end
    return false
end

function _render_transparent_pass!(rt, transparent, transparent_worlds, instanced,
                                   instanced_worlds, wireframe_meshes, wireframe_worlds,
                                   primitives, primitive_worlds, shading, lights, proj,
                                   view, near, camera, camera_position, shadow_fn,
                                   tri, clipped, sx, sy, sz, colorbuf,
                                   smooth_instance_tri, smooth_instance_clipped,
                                   smooth_instance_iw, clipping_planes, xlo, xhi, ylo,
                                   yhi, W, H, log_depth, inv_log_far, ortho_dir, cache,
                                   frustum_cull::Bool, bounds_cache, sort_objects,
                                   primitive_stamp, sprite_state, group_orders::Bool)
    # The view-projection and frustum are rebuilt here from the same matrices
    # as the caller's (`vp = proj * view`, `frustum_from_matrix(proj * view)`).
    vp = proj * view
    frustum = frustum_cull ? frustum_from_matrix(vp) : nothing
    # `empty!` keeps the cached capacity; a `sizehint!` to the mesh count would
    # shrink it every frame before instances and primitives regrow it.
    transparent_items = if cache === nothing
        sizehint!(_TransparentRenderItem[], length(transparent))
    else
        empty!(cache.transparent_items)
    end
    @inbounds for index in eachindex(transparent)
        mesh = transparent[index]
        push!(transparent_items, _TransparentRenderItem(
            _render_sort_depth(
                transparent_worlds[index], view,
                _render_sort_center(_mesh_geometry(mesh), bounds_cache)),
            _TRANSPARENT_MESH_ITEM, index, 0, mesh.id,
            _render_order_key(mesh, sort_objects, group_orders)...))
    end
    @inbounds for (instanced_slot, im) in pairs(instanced)
        _instanced_in_transparent_pass(im) || continue
        mat = _instanced_material(im)
        cache === nothing || _instanced_materials!(
            cache.instanced_materials, instanced_slot, im, mat,
            im.instance_colors)
        base = instanced_worlds[instanced_slot]
        center = _render_sort_center(_instanced_geometry(im), bounds_cache)
        culled = frustum !== nothing && _object_frustum_culled(im)
        for instance_index in eachindex(im.instance_matrices)
            world = base * im.instance_matrices[instance_index]
            if culled
                _mesh_in_frustum(
                    frustum, _instanced_geometry(im), world,
                    bounds_cache) || continue
            end
            kind = material_wireframe(mat) ?
                   _TRANSPARENT_INSTANCED_WIREFRAME_ITEM :
                   _TRANSPARENT_INSTANCE_ITEM
            push!(transparent_items, _TransparentRenderItem(
                _render_sort_depth(world, view, center),
                kind, instanced_slot,
                instance_index, im.id, _render_order_key(im, sort_objects, group_orders)...))
        end
    end
    @inbounds for index in eachindex(wireframe_meshes)
        _primitive_transparent(
            _mesh_material(wireframe_meshes[index])) || continue
        mesh = wireframe_meshes[index]
        push!(transparent_items, _TransparentRenderItem(
            _render_sort_depth(
                wireframe_worlds[index], view,
                _render_sort_center(_mesh_geometry(mesh), bounds_cache)),
            _TRANSPARENT_WIREFRAME_ITEM, index, 0, mesh.id,
            _render_order_key(mesh, sort_objects, group_orders)...))
    end
    @inbounds for primitive_index in eachindex(primitives)
        object = primitives[primitive_index]
        base = primitive_worlds[primitive_index]
        # Static calls per primitive type: a dynamic call would box the world
        # matrix, the bounds cache and the order key for every primitive.
        if object isa Sprite
            _push_transparent_primitive!(transparent_items, object, primitive_index,
                                         base, view, bounds_cache, sort_objects,
                                         group_orders)
        elseif object isa LineObject
            _push_transparent_primitive!(transparent_items, object, primitive_index,
                                         base, view, bounds_cache, sort_objects,
                                         group_orders)
        elseif object isa LineSegments
            _push_transparent_primitive!(transparent_items, object, primitive_index,
                                         base, view, bounds_cache, sort_objects,
                                         group_orders)
        elseif object isa LineLoop
            _push_transparent_primitive!(transparent_items, object, primitive_index,
                                         base, view, bounds_cache, sort_objects,
                                         group_orders)
        elseif object isa PointsObject
            _push_transparent_primitive!(transparent_items, object, primitive_index,
                                         base, view, bounds_cache, sort_objects,
                                         group_orders)
        elseif object isa InstancedMesh
            _push_transparent_primitive!(transparent_items, object, primitive_index,
                                         base, view, bounds_cache, sort_objects,
                                         group_orders)
        else
            _push_transparent_primitive!(transparent_items, object, primitive_index,
                                         base, view, bounds_cache, sort_objects,
                                         group_orders)
        end
    end
    if !isempty(transparent_items)
        _sort_transparent_items!(transparent_items)
        # Half-open triangle fill owns shared boundaries, so mesh draw items do
        # not need a whole-item stamp that would suppress deeper surfaces.
        stamp = nothing
        sid = 0
        for item in transparent_items
            sid += 1
            if item.kind == _TRANSPARENT_MESH_ITEM
                mesh = transparent[item.object_index]
                world = transparent_worlds[item.object_index]
                if _mesh_is_flat(mesh, shading)
                    _rasterize_flat_mesh_material_opacity_from_mesh!(
                        rt, mesh, world, lights, proj, view, near,
                        camera_position, tri, clipped, sx, sy, sz, colorbuf,
                        stamp, sid, shadow_fn, xlo, xhi, ylo, yhi,
                        clipping_planes, log_depth, inv_log_far, ortho_dir,
                        cache === nothing ? nothing : cache.smooth_tri,
                        cache === nothing ? nothing : cache.smooth_clipped,
                        cache === nothing ? nothing : cache.smooth_iw)
                else
                    # Smooth-shaded transparent mesh: per-pixel interpolated
                    # normals with source-over blending.
                    _render_smooth!(
                        rt, (mesh,), lights, proj, view, near,
                        camera_position, shadow_fn;
                        clipping_planes=clipping_planes,
                        xlo=xlo, xhi=xhi, ylo=ylo, yhi=yhi,
                        log_depth=log_depth, inv_log_far=inv_log_far,
                        ortho_dir=ortho_dir, stamp=stamp, stamp_id=sid,
                        smooth_tri=cache === nothing ? nothing : cache.smooth_tri,
                        smooth_clipped=cache === nothing ? nothing :
                                        cache.smooth_clipped,
                        smooth_sx=cache === nothing ? nothing : sx,
                        smooth_sy=cache === nothing ? nothing : sy,
                        smooth_sz=cache === nothing ? nothing : sz,
                        smooth_iw=cache === nothing ? nothing : cache.smooth_iw,
                        worlds=(world,))
                end
            elseif item.kind == _TRANSPARENT_INSTANCE_ITEM ||
                   item.kind == _TRANSPARENT_INSTANCED_WIREFRAME_ITEM
                instanced_slot = item.object_index
                im = instanced[instanced_slot]
                _draw_transparent_instance_split!(
                    _instanced_material(im), item.kind == _TRANSPARENT_INSTANCE_ITEM,
                    rt, im, instanced_slot, item.instance_index,
                    instanced_worlds[instanced_slot], shading, lights, proj, view,
                    near, camera_position, shadow_fn, tri, clipped, sx, sy, sz,
                    colorbuf, smooth_instance_tri, smooth_instance_clipped,
                    smooth_instance_iw, clipping_planes, xlo, xhi, ylo, yhi,
                    log_depth, inv_log_far, ortho_dir, stamp, sid, cache)
            elseif item.kind == _TRANSPARENT_WIREFRAME_ITEM
                mesh = wireframe_meshes[item.object_index]
                _render_wireframe_mesh_from_mesh!(
                    rt, mesh, wireframe_worlds[item.object_index],
                    proj, view, near, xlo, xhi, ylo, yhi, cache, lights,
                    camera_position, shadow_fn)
            elseif item.kind == _TRANSPARENT_SPRITE_ITEM ||
                   item.kind == _TRANSPARENT_LINE_ITEM ||
                   item.kind == _TRANSPARENT_POINT_ITEM
                primitive_index = item.object_index
                _dispatch_refs(_draw_primitive_object!,
                               (rt, primitive_worlds[primitive_index], camera, proj, view,
                                vp, near, W, H, clipping_planes, xlo, xhi, ylo, yhi, cache,
                                sprite_state, primitive_stamp),
                               primitives[primitive_index])
            elseif item.kind == _TRANSPARENT_INSTANCED_LINE_ITEM
                primitive_index = item.object_index
                object = primitives[primitive_index]::InstancedMesh
                instance_index = item.instance_index
                geo = _instanced_geometry(object)
                _validate_indexed_geometry(geo, "render_lines!")
                sprite_state.stamp_id = _draw_line_geometry_from_material!(
                    rt, geo, _instanced_material(object),
                    primitive_worlds[primitive_index] *
                    object.instance_matrices[instance_index],
                    object.draw_mode, proj, view, near,
                    xlo, xhi, ylo, yhi, primitive_stamp, sprite_state.stamp_id, nothing,
                    object.instance_colors[instance_index])
            else
                primitive_index = item.object_index
                object = primitives[primitive_index]::InstancedMesh
                instance_index = item.instance_index
                geo = _instanced_geometry(object)
                _validate_indexed_geometry(geo, "render_points!")
                _draw_points_geometry_from_material!(
                    rt, geo, _instanced_material(object),
                    primitive_worlds[primitive_index] *
                    object.instance_matrices[instance_index],
                    camera, proj, view, near, W, H,
                    xlo, xhi, ylo, yhi, nothing,
                    object.instance_colors[instance_index])
            end
        end
    end
    return nothing
end

# Queue a blending primitive (or each instance of an instanced line or point
# mesh) for the transparent pass.
function _push_transparent_primitive!(transparent_items::Vector,
                                      object::AbstractObject3D, primitive_index::Int,
                                      base::Mat4{Float64}, view::Mat4, bounds_cache,
                                      sort_objects::Bool, group_orders::Bool)
    _render_primitive_blends(object) || return nothing
    center = _render_primitive_sort_center(object, bounds_cache)
    group_order, render_order = _render_order_key(object, sort_objects, group_orders)
    if object isa InstancedMesh
        kind = _instanced_line_drawable(object) ?
               _TRANSPARENT_INSTANCED_LINE_ITEM :
               _TRANSPARENT_INSTANCED_POINT_ITEM
        @inbounds for instance_index in eachindex(object.instance_matrices)
            world = base * object.instance_matrices[instance_index]
            push!(transparent_items, _TransparentRenderItem(
                _render_sort_depth(world, view, center), kind,
                primitive_index, instance_index, object.id,
                group_order, render_order))
        end
    else
        push!(transparent_items, _TransparentRenderItem(
            _render_sort_depth(base, view, center),
            _render_primitive_item_kind(object), primitive_index, 0,
            object.id, group_order, render_order))
    end
    return nothing
end

# The InstancedMesh material is untyped. Splitting the built-in material types
# into static calls keeps each transparent instance's world matrix, material
# and keyword arguments from being boxed by a dynamic call (about 1.1 KB per
# instance per frame); `@nospecialize` keeps the call into the splitter static.
# `_draw_transparent_instance!` with the material first, called through
# `_dispatch_material` so it compiles only for the materials drawn.
function _draw_transparent_instance_material_kernel!(mat, args)
    (shaded, rt, im, instanced_slot, instance_index, base, shading, lights, proj, view,
     near, camera_position, shadow_fn, tri, clipped, sx, sy, sz, colorbuf,
     smooth_instance_tri, smooth_instance_clipped, smooth_instance_iw, clipping_planes, xlo,
     xhi, ylo, yhi, log_depth, inv_log_far, ortho_dir, stamp, sid, cache) = args
    _draw_transparent_instance!(mat, shaded, rt, im, instanced_slot, instance_index, base,
                                shading, lights, proj, view, near, camera_position,
                                shadow_fn, tri, clipped, sx, sy, sz, colorbuf,
                                smooth_instance_tri, smooth_instance_clipped,
                                smooth_instance_iw, clipping_planes, xlo, xhi, ylo, yhi,
                                log_depth, inv_log_far, ortho_dir, stamp, sid, cache)
    return nothing
end

function _draw_transparent_instance_split!(@nospecialize(mat), shaded::Bool, rt, im,
                                           instanced_slot, instance_index, base,
                                           shading, lights, proj, view, near,
                                           camera_position, shadow_fn, tri, clipped, sx,
                                           sy, sz, colorbuf, smooth_instance_tri,
                                           smooth_instance_clipped, smooth_instance_iw,
                                           clipping_planes, xlo, xhi, ylo, yhi,
                                           log_depth, inv_log_far, ortho_dir, stamp,
                                           sid, cache)
    _dispatch_material(_draw_transparent_instance_material_kernel!, mat,
                       (shaded, rt, im, instanced_slot, instance_index, base, shading,
                        lights, proj, view, near, camera_position, shadow_fn, tri, clipped,
                        sx, sy, sz, colorbuf, smooth_instance_tri, smooth_instance_clipped,
                        smooth_instance_iw, clipping_planes, xlo, xhi, ylo, yhi, log_depth,
                        inv_log_far, ortho_dir, stamp, sid, cache))
    return nothing
end

# One transparent instance: a shaded triangle draw, or (`shaded == false`) its
# blended wireframe.
function _draw_transparent_instance!(base_material::AbstractMaterial, shaded::Bool,
                                     rt, im, instanced_slot, instance_index, base,
                                     shading, lights, proj, view, near, camera_position,
                                     shadow_fn, tri, clipped, sx, sy, sz, colorbuf,
                                     smooth_instance_tri, smooth_instance_clipped,
                                     smooth_instance_iw, clipping_planes, xlo, xhi, ylo,
                                     yhi, log_depth, inv_log_far, ortho_dir, stamp, sid,
                                     cache)
    geo = _instanced_geometry(im)
    instance_material = cache === nothing ?
        _with_vertex_color(base_material, im.instance_colors[instance_index]) :
        _cached_instanced_material_at(cache.instanced_materials, instanced_slot,
                                      instance_index, base_material)
    world = base * im.instance_matrices[instance_index]
    if !shaded
        if object_receives_shadow(im)
            _render_wireframe_mesh_cached!(rt, geo, instance_material, world, proj, view,
                                           near, xlo, xhi, ylo, yhi, cache, lights,
                                           camera_position, shadow_fn)
        else
            _render_wireframe_mesh_cached!(rt, geo, instance_material, world, proj, view,
                                           near, xlo, xhi, ylo, yhi, cache, lights,
                                           camera_position, nothing)
        end
        return nothing
    end
    # Pass a concrete shadow callback or `nothing` to each keyword call.
    if object_receives_shadow(im)
        _draw_transparent_instance_shaded!(
            rt, geo, instance_material, world, base, shading, lights, proj, view,
            near, camera_position, shadow_fn, tri, clipped, sx, sy, sz, colorbuf,
            smooth_instance_tri, smooth_instance_clipped, smooth_instance_iw,
            clipping_planes, xlo, xhi, ylo, yhi, log_depth, inv_log_far, ortho_dir,
            stamp, sid, cache)
    else
        _draw_transparent_instance_shaded!(
            rt, geo, instance_material, world, base, shading, lights, proj, view,
            near, camera_position, nothing, tri, clipped, sx, sy, sz, colorbuf,
            smooth_instance_tri, smooth_instance_clipped, smooth_instance_iw,
            clipping_planes, xlo, xhi, ylo, yhi, log_depth, inv_log_far, ortho_dir,
            stamp, sid, cache)
    end
    return nothing
end

function _draw_transparent_instance_shaded!(rt, geo, instance_material, world, base,
                                            shading, lights, proj, view, near,
                                            camera_position, mesh_shadow_fn, tri,
                                            clipped, sx, sy, sz, colorbuf,
                                            smooth_instance_tri, smooth_instance_clipped,
                                            smooth_instance_iw, clipping_planes, xlo,
                                            xhi, ylo, yhi, log_depth, inv_log_far,
                                            ortho_dir, stamp, sid, cache)
    if shading === :smooth || _material_shaded_per_fragment(instance_material)
        smooth_instance_tri, smooth_instance_clipped, smooth_instance_iw =
            _instance_smooth_scratch(smooth_instance_tri, smooth_instance_clipped,
                                     smooth_instance_iw)
        _render_smooth_geometry!(
            rt, geo, instance_material, world, lights,
            proj, view, near, camera_position, mesh_shadow_fn,
            smooth_instance_tri::Vector{ShadeVtx},
            smooth_instance_clipped::Vector{ShadeVtx},
            sx, sy, sz,
            smooth_instance_iw::Vector{Float64},
            clipping_planes, xlo, xhi, ylo, yhi,
            log_depth, inv_log_far, ortho_dir, stamp, sid;
            mirrored=_world_mirrors_faces(base))
        return nothing
    end
    mesh_clipping_planes = _combined_clipping_planes(
        clipping_planes, material_clipping_planes(instance_material),
        _material_clip_intersection(instance_material))
    # The combined plane list is a union too; resolve it before the keyword call.
    if mesh_clipping_planes isa Vector{Plane{Float64}}
        _draw_transparent_instance_flat!(
            rt, geo, instance_material, world, base, lights, proj, view, near,
            camera_position, mesh_shadow_fn, tri, clipped, sx, sy, sz, colorbuf,
            mesh_clipping_planes, xlo, xhi, ylo, yhi, log_depth, inv_log_far,
            ortho_dir, stamp, sid, cache)
    else
        _draw_transparent_instance_flat!(
            rt, geo, instance_material, world, base, lights, proj, view, near,
            camera_position, mesh_shadow_fn, tri, clipped, sx, sy, sz, colorbuf,
            mesh_clipping_planes, xlo, xhi, ylo, yhi, log_depth, inv_log_far,
            ortho_dir, stamp, sid, cache)
    end
    return nothing
end

function _draw_transparent_instance_flat!(rt, geo, instance_material, world, base,
                                          lights, proj, view, near, camera_position,
                                          mesh_shadow_fn, tri, clipped, sx, sy, sz,
                                          colorbuf, mesh_clipping_planes, xlo, xhi,
                                          ylo, yhi, log_depth, inv_log_far, ortho_dir,
                                          stamp, sid, cache)
    _rasterize_geo_flat!(
        rt, geo, world, _world_mirrors_faces(base),
        instance_material, lights, proj, view,
        near, camera_position, tri, clipped, sx, sy, sz;
        alpha=Float64(material_opacity(instance_material)),
        stamp=stamp, stamp_id=sid,
        shadow_fn=mesh_shadow_fn,
        clipping_planes=mesh_clipping_planes,
        colorbuf=colorbuf,
        xlo=xlo, xhi=xhi, ylo=ylo, yhi=yhi,
        log_depth=log_depth, inv_log_far=inv_log_far,
        ortho_dir=ortho_dir,
        flat_attr_tri=cache === nothing ? nothing : cache.smooth_tri,
        flat_attr_clipped=cache === nothing ? nothing : cache.smooth_clipped,
        flat_iw=cache === nothing ? nothing : cache.smooth_iw)
    return nothing
end

"""
    render!(rt, scene, camera::ArrayCamera; kwargs...)

Render each sub-camera into its `ArrayCamera.viewports` rectangle, compositing
the results into one `RenderTarget`. Viewports use Diff3D's CPU scissor
convention: `(x, y, width, height)` with a top-left origin and 0-based `x`/`y`.
Empty or fully off-target viewports are skipped.
"""
function render!(rt::RenderTarget, scene::Scene, camera::ArrayCamera;
                 scissor::Union{Nothing,NTuple{4,Int}}=nothing,
                 scissor_test::Bool=false, cache=nothing, kwargs...)
    length(camera.cameras) == length(camera.viewports) ||
        throw(ArgumentError("ArrayCamera cameras and viewports lengths must match"))
    outer_scissor = scissor_test && scissor !== nothing
    if outer_scissor
        clear_rect!(rt, _scene_clear_color(scene), _scissor_bounds(rt, scissor)...)
    else
        clear!(rt, _scene_clear_color(scene))
    end
    drew_view = false
    for (subcamera, viewport) in zip(camera.cameras, camera.viewports)
        sx, sy, sw, sh = viewport
        sw > 0 && sh > 0 || continue
        view_scissor = outer_scissor ? _intersect_scissor(viewport, scissor) : viewport
        view_scissor === nothing && continue
        sx, sy, sw, sh = view_scissor
        (sx < rt.width && sy < rt.height &&
         _saturating_add_int(sx, sw) > 0 &&
         _saturating_add_int(sy, sh) > 0) || continue
        _render_camera!(rt, scene, subcamera, viewport;
                        kwargs..., cache, scissor=view_scissor, scissor_test=true)
        drew_view = true
    end
    # With no active viewport, no subcamera has started a new cache frame.
    if !drew_view && cache !== nothing
        _reset_render_cache_without_meshes!(cache)
        _end_material_frame!(_begin_material_frame!(cache.material_calls))
    end
    return rt
end

# World-space bounding sphere of a geometry placed by `world_mat`, then tested
# against the frustum. The sphere centre is the geometry centre transformed to
# world; the radius scales by the largest axis scale extracted from `world_mat`
# using a conservative operator-norm bound that also covers hierarchical shear.
@inline function _mesh_local_bounding_sphere(geo::BufferGeometry, ::Nothing)
    return _compute_position_bounding_sphere(geo)
end

# Keep the common shared-geometry case in one slot. Other geometries use
# identity equality and hashing in a typed Dict with inline sphere values.
mutable struct _MeshBoundsCache
    first_geometry::Union{Nothing,BufferGeometry}
    first_sphere::BoundingSphere{Float64}
    others::Union{Nothing,Dict{BufferGeometry,BoundingSphere{Float64}}}
end

_MeshBoundsCache() = _MeshBoundsCache(nothing, BoundingSphere(Vec3(), 0.0), nothing)
Base.isempty(cache::_MeshBoundsCache) = cache.first_geometry === nothing

function Base.empty!(cache::_MeshBoundsCache)
    cache.first_geometry = nothing
    others = cache.others
    others === nothing || isempty(others) || empty!(others)
    return cache
end

@inline function _mesh_local_bounding_sphere(geo::BufferGeometry,
                                             bounds_cache::_MeshBoundsCache)
    first = bounds_cache.first_geometry
    first === geo && return bounds_cache.first_sphere
    if first === nothing
        sphere = _compute_position_bounding_sphere(geo)
        bounds_cache.first_geometry = geo
        bounds_cache.first_sphere = sphere
        return sphere
    end
    others = bounds_cache.others
    if others === nothing
        others = Dict{BufferGeometry,BoundingSphere{Float64}}()
        bounds_cache.others = others
    end
    return get!(others, geo) do
        _compute_position_bounding_sphere(geo)
    end
end

@inline function _mesh_in_frustum(frustum::Frustum, geo::BufferGeometry,
                                  world_mat::Mat4, bounds_cache=nothing)
    bs = _mesh_local_bounding_sphere(geo, bounds_cache)
    bs.radius == 0 && geo.n_vertices == 0 && return false
    center = mat4_transform_point(world_mat, bs.center)
    # Bound the upper-left 3×3 operator norm, including shear.
    r = bs.radius * _mat4_linear_max_scale(world_mat)
    return frustum_intersects_sphere(frustum, BoundingSphere(center, r))
end

# Hierarchical visibility (three.js `projectObject`): an object renders only
# when it and every ancestor are visible. `collect_meshes` already prunes
# invisible subtrees; this guard covers the cached and instanced collection
# paths, which traverse the graph without that pruning.
@inline function _visible_in_tree(obj)
    o = obj
    while o !== nothing
        is_visible(o) || return false
        o = get_parent(o)
    end
    return true
end

# Effective shading for a mesh: its override if set, else the renderer default.
# A bump map and alpha_hash are evaluated per pixel with screen derivatives, so
# such a mesh takes the per-pixel path; an explicit `flat_shading = true`
# cannot honour them and is rejected.
function _mesh_is_flat(mesh::Mesh, default_shading::Symbol)
    # ShadowMaterial evaluates its shadow mask, and MeshDistanceMaterial its
    # distance, per fragment; neither has flat shading (three.js has no
    # flatShading property on either).
    _material_shaded_per_fragment(_mesh_material(mesh)) && return false
    if _material_needs_pixel_derivatives(_mesh_material(mesh))
        mesh.flat_shading === true && _throw_flat_bump()
        return false
    end
    return mesh.flat_shading === nothing ? (default_shading === :flat) : mesh.flat_shading
end

@noinline _throw_flat_bump() = throw(ArgumentError(
    "bump_map and alpha_hash are evaluated per pixel; a mesh with flat_shading = true cannot use them"))

# InstancedMesh draws are shaded per face, which cannot evaluate a bump map.
@inline function _check_instanced_bump(material, context::String)
    _material_bump_active(material) && throw(ArgumentError(
        "$context shades InstancedMesh per face and cannot apply bump_map"))
    _material_alpha_hash(material) && throw(ArgumentError(
        "$context shades InstancedMesh per face and cannot apply alpha_hash"))
    return nothing
end

# render_pooled! and render_tiled! shade InstancedMesh per face, and the
# distance of a MeshDistanceMaterial varies across a face. (A ShadowMaterial
# instance draws its constant colour there: both renderers skip it when it is
# transparent and have no shadow maps.)
@inline function _check_instanced_per_face(material, context::String)
    material isa MeshDistanceMaterial && throw(ArgumentError(
        "$context shades InstancedMesh per face and cannot draw MeshDistanceMaterial; use render!"))
    return nothing
end

# displacementmap_vertex.glsl.js: `transformed += normalize(objectNormal) *
# (texture2D(displacementMap, vDisplacementMapUv).x * displacementScale +
# displacementBias)`, after morphing and skinning and before projection. A
# vertex-shader texture2D reads the base level with the magnification filter;
# the height is data, read raw like bump and normal maps. A vertex without a
# normal (zero vector) stays in place where GLSL normalize would give NaN.
# Normals and tangents are left unchanged, as in three.js.
function _displaced_geometry(geo::BufferGeometry, material)
    # Displacement precedes the frame's index validation. A mutable geometry
    # may have had its position buffer shortened since the previous frame.
    _validate_geometry_vertices(geo, "displacement_map")
    n = geo.n_vertices
    positions = copy(geo.positions)
    if length(geo.normals) >= 3n
        _foreach_displacement(geo, material) do i, height
            @inbounds begin
                normal = normalize(Vec3(geo.normals[3i-2], geo.normals[3i-1], geo.normals[3i]))
                positions[3i-2] += normal.x * height
                positions[3i-1] += normal.y * height
                positions[3i] += normal.z * height
            end
        end
    end
    return BufferGeometry(positions, geo.normals, geo.uvs, geo.indices, n, geo.n_faces,
                          geo.attributes, geo.groups, geo.draw_range)
end

# Specialize the sampling loop once for the selected UV buffer. CPU draws
# consume each sample directly. Animated exports retain the heights instead.
function _foreach_displacement(f, geo::BufferGeometry, material)
    map = getfield(material, :displacement_map)::Texture
    scale = getfield(material, :displacement_scale)::Float64
    bias = getfield(material, :displacement_bias)::Float64
    uv2 = _texture_uv_set(map) == 1 ? _uv2_attribute(geo) : nothing
    return _foreach_displacement(f, geo, map, scale, bias, uv2)
end

function _foreach_displacement(f, geo, map, scale, bias, uv2)
    @inbounds for i in 1:geo.n_vertices
        u, v = uv2 === nothing ? _vertex_uv(geo, i) : _vertex_uv_attr(uv2, i)
        f(i, _sample_texture_auto(map, u, v, 0.0, false).r * scale + bias)
    end
    return nothing
end

function _displacement_heights(geo::BufferGeometry, material)
    heights = Vector{Float64}(undef, geo.n_vertices)
    _foreach_displacement(geo, material) do i, height
        @inbounds heights[i] = height
    end
    return heights
end

# Replace each displacement-mapped mesh (after morph and skin posing) by a
# proxy with displaced positions. Every CPU path that rasterizes or shadows the
# mesh list therefore sees the displaced surface, as three.js's colour and
# shadow-depth shaders both run displacementmap_vertex; raycasts keep the scene
# geometry, as Mesh.raycast does.
function _prepare_displaced_render_meshes!(meshes::Vector{Mesh})
    for i in eachindex(meshes)
        mesh = meshes[i]
        material = mesh.material
        (material isa AbstractMaterial && _material_displacement_active(material)) || continue
        _validate_material_parameters(material)
        meshes[i] = Mesh(mesh.position, mesh.rotation, mesh.scale, mesh.parent,
                         AbstractObject3D[], mesh.visible, mesh.name, mesh.id,
                         _displaced_geometry(_mesh_geometry(mesh), material), material,
                         mesh.flat_shading, mesh.cast_shadow, mesh.receive_shadow,
                         Float64[], String[], mesh.render_order,
                         mesh._render_group_order, Layers(),
                         getfield(mesh, :_object3d))
    end
    return meshes
end

# The instances of a mesh share its geometry, and displacementmap_vertex runs
# before the instance matrix (project_vertex.glsl.js), so one displaced copy
# serves them all: shadows and colour both draw the proxy.
function _prepare_displaced_instances!(instanced::AbstractVector)
    for i in eachindex(instanced)
        im = instanced[i]
        material = im.material
        (material isa AbstractMaterial && _material_displacement_active(material)) || continue
        _instanced_triangle_drawable(im) || throw(ArgumentError(
            "displacement_map needs an InstancedMesh with draw_mode = :triangles"))
        _validate_material_parameters(material)
        instanced[i] = InstancedMesh(im.position, im.rotation, im.scale, im.parent,
                                     im.children, im.visible, im.name, im.id,
                                     _displaced_geometry(_instanced_geometry(im), material),
                                     material, im.cast_shadow, im.receive_shadow,
                                     im.instance_matrices, im.instance_colors, im.draw_mode,
                                     im.render_order, im.layers, getfield(im, :_object3d, :monotonic))
    end
    return instanced
end

# alphahash_fragment.glsl.js hashes vPosition, the undeformed `position`
# attribute (begin_vertex.glsl.js), while the CPU renderers shade posed proxy
# geometry; alpha-hashed meshes that are skinned, morphed or displaced are
# therefore rejected rather than hashed at the wrong positions.
function _check_alpha_hash_undeformed(obj::AbstractObject3D)
    is_visible(obj) || return nothing
    if hasproperty(obj, :material)
        material = getproperty(obj, :material)
        material isa Union{ShadowMaterial,MeshDistanceMaterial} &&
            !_fragment_material_drawable(obj) &&
            _throw_fragment_material_object(material, obj)
        if material isa AbstractMaterial && _material_alpha_hash(material) &&
           (obj isa SkinnedMesh || _material_displacement_active(material) ||
            (hasproperty(obj, :morph_target_influences) &&
             _has_active_morph_influences(getproperty(obj, :morph_target_influences))))
            throw(ArgumentError("alpha_hash is supported only on unskinned, unmorphed, undisplaced meshes"))
        end
    end
    for child in get_children(obj)
        _check_alpha_hash_undeformed(child)
    end
    return nothing
end

# three.js applies a receiver's shadows only in the lit shaders
# (lights_fragment_begin.glsl.js:97-197 reads `receiveShadow` in the Lambert,
# Phong, Standard, Physical and Toon programs, and shadow.glsl.js's
# getShadowMask() draws a ShadowMaterial's shadows on any object; the line,
# points and sprite shaders have no shadow terms). The CPU renderers and the
# viewer draw lines, points and sprites unlit, so a receiving one with such a
# material cannot be shaded as three.js shades it; with an unlit material its
# flag has no effect, as in three.js.
const _ShadowReceivingMaterial = Union{MeshLambertMaterial,MeshPhongMaterial,
                                       MeshStandardMaterial,MeshPhysicalMaterial,
                                       MeshToonMaterial,ShadowMaterial}

@inline _receives_lit_shadow(material) =
    material isa _ShadowReceivingMaterial ||
    (material isa AbstractVector && any(m -> m isa _ShadowReceivingMaterial, material))

@noinline _throw_primitive_receive_shadow(object, context) = throw(ArgumentError(
    "$context: a $(nameof(typeof(object))) with receive_shadow = true and a " *
    "$(nameof(typeof(object.material))) is drawn unlit, so its shadows cannot be " *
    "applied as three.js applies them in the lit shaders; use receive_shadow = false " *
    "or an unlit material (LineBasicMaterial, PointsMaterial, SpriteMaterial)"))

# These primitives keep `receive_shadow` in their Object3D state; reading it
# there is a `Bool` (`getproperty` infers the union of all state properties).
@inline function _check_receive_shadow_material(object, context)
    _object_state_receive_shadow(object) && _object_material_visible(object) &&
        _receives_lit_shadow(object.material) &&
        _throw_primitive_receive_shadow(object, context)
    return nothing
end

# Static calls per primitive type (the list is abstractly typed).
function _check_primitive_receive_shadow(object::AbstractObject3D, context)
    if object isa LineObject
        _check_receive_shadow_material(object, context)
    elseif object isa LineSegments
        _check_receive_shadow_material(object, context)
    elseif object isa LineLoop
        _check_receive_shadow_material(object, context)
    elseif object isa PointsObject
        _check_receive_shadow_material(object, context)
    elseif object isa Sprite
        _check_receive_shadow_material(object, context)
    end
    return nothing
end

function _check_primitive_receive_shadow(primitives::AbstractVector, context)
    for object in primitives
        _check_primitive_receive_shadow(object, context)
    end
    return nothing
end

function _prepare_displaced_render_meshes!(meshes::Vector{Mesh}, scene::AbstractObject3D)
    _check_alpha_hash_undeformed(scene)
    return _prepare_displaced_render_meshes!(meshes)
end

# ------------------------- Scene environment -------------------------
# WebGLRenderer.js:2205-2210 and :2736-2740 (setProgram :2377-2380): a
# MeshStandardMaterial (and so MeshPhysicalMaterial) without an envMap is
# shaded with scene.environment, its envMapIntensity uniform set to
# scene.environmentIntensity and its envMapRotation to
# scene.environmentRotation. The renderers draw such a material as a copy whose
# `envmap` and `env_map_intensity` hold those values, through render proxies
# like the displaced meshes above.

# The environment a scene hands to materials: `nothing`, its CubeTexture, or a
# `_RotatedEnvironmentMap` when the rotation is not zero.
function _scene_render_environment(scene::Scene)
    environment = _scene_environment(scene)
    environment === nothing && return nothing
    rotation = _scene_environment_rotation(scene)
    _scene_default_rotation(rotation) && return environment::CubeTexture
    return _RotatedEnvironmentMap(environment::CubeTexture, rotation)
end

# A copy of `material` with `envmap` and `env_map_intensity` replaced. The
# scene rotation replaces the material's own envMapRotation (WebGLRenderer.js:
# 2210), so a material type with an `env_map_rotation` field gets zero there
# (the shared default reference, so building the copy boxes no Euler) and the
# rotation travels in `environment`.
@generated function _material_with_environment(material::M, environment,
                                               intensity::Float64) where {M<:AbstractMaterial}
    args = map(fieldnames(M)) do name
        name === :envmap ? :environment :
        name === :env_map_intensity ? :intensity :
        name === :env_map_rotation ? :(_default_env_map_rotation()) :
        :(getfield(material, $(QuoteNode(name))))
    end
    return :(M($(args...)))
end

# The Lambert/Phong form of the scene environment (`_SceneIrradiance`), built
# on first use in a frame: its PMREM is cached per cube, but the cache lookup
# hashes the cube's texels.
mutable struct _LazySceneIrradiance
    scene::Scene
    value::Union{Nothing,_SceneIrradiance}
end

function Base.getindex(lazy::_LazySceneIrradiance)
    value = lazy.value
    value === nothing || return value
    scene = lazy.scene
    value = _SceneIrradiance(_scene_environment(scene)::CubeTexture,
                             _scene_environment_rotation(scene),
                             _scene_environment_intensity(scene))
    lazy.value = value
    return value
end

# WebGLRenderer.js:2205-2210: Standard/Physical materials without an envMap
# take the environment as their envmap; Lambert/Phong without one take it
# through PMREM as indirect diffuse light (`_SceneIrradiance`). Other
# materials do not use it.
_scene_environment_material(material, environment, intensity::Float64, irradiance) =
    material
function _scene_environment_material(material::Union{MeshStandardMaterial,MeshPhysicalMaterial},
                                     environment, intensity::Float64, irradiance)
    material.envmap === nothing || return material
    return _material_with_environment(material, environment, intensity)
end
function _scene_environment_material(material::Union{MeshLambertMaterial,MeshPhongMaterial},
                                     environment, intensity::Float64,
                                     irradiance::_LazySceneIrradiance)
    material.envmap === nothing || return material
    return _material_with_environment(material, irradiance[], intensity)
end

# A render proxy of `object` drawn with `material`: the same node state
# (identity, transform, flags, layers, Object3D state) without children.
@generated function _with_object_material(object::T, material) where {T<:AbstractObject3D}
    args = map(fieldnames(T)) do name
        name === :material ? :material :
        name === :children ? :(AbstractObject3D[]) :
        :(getfield(object, $(QuoteNode(name))))
    end
    return :(T($(args...)))
end

# ------------------------- Scene background textures -------------------------
# WebGLBackground.js (r186). A CubeTexture background is a unit box centred on
# the camera (BoxGeometry(1, 1, 1), BackSide, depthTest and depthWrite off,
# gl_Position.z = w, so nothing clips it): each pixel shows the cube along the
# box point it sees, rotated by backgroundRotation (`textureCube(envMap,
# backgroundRotation * vWorldDirection)`, the transpose of
# makeRotationFromEuler), filtered seamlessly across faces as WebGL 2 does.
# With backgroundBlurriness > 0 the cube's PMREM (PMREMGenerator, `_cube_uv_map`)
# is sampled with textureCubeUV at roughness = blurriness (backgroundCube.glsl.js;
# the mip clamps, so values above 1 blur as 1 does). A Texture
# background is a full-viewport quad sampling the texture at the viewport
# coordinates through the texture's UV transform (background.glsl.js). Both
# multiply by backgroundIntensity; neither is fogged, depth-tested or writes
# depth. The colour buffer is cleared first with the renderer's clear colour,
# black, which only an orthographic camera can see around the small box.

# The colour the frame is cleared with: the background colour, or the
# renderer's clear colour (black, WebGLBackground.js `setClear( clearColor )`)
# under a texture background.
@inline _scene_clear_color(scene::Scene) =
    _scene_background_texture(scene) === nothing ? getfield(scene, :background) :
    Color3(0.0, 0.0, 0.0)

# Fill the scissor box [xlo:xhi, ylo:yhi] with the scene's texture background
# for a view drawn with `proj` (which includes any viewport mapping) and
# `view` into the pixel rectangle `viewport` (`nothing`: the whole target).
function _fill_scene_background!(rt::RenderTarget, scene::Scene, proj::Mat4, view::Mat4,
                                 camera_position::Vec3, orthographic::Bool, viewport,
                                 xlo::Int, xhi::Int, ylo::Int, yhi::Int)
    background = _scene_background_texture(scene)
    background === nothing && return rt
    (xhi < xlo || yhi < ylo) && return rt
    return _fill_background_texture!(rt, background, scene, proj, view, camera_position,
                                      orthographic, viewport, xlo, xhi, ylo, yhi)
end

@inline function _write_background_pixel!(rt::RenderTarget, px::Int, py::Int, c::Color3)
    @inbounds begin
        rt.color[py, px, 1] = c.r
        rt.color[py, px, 2] = c.g
        rt.color[py, px, 3] = c.b
    end
    return nothing
end

function _fill_background_texture!(rt::RenderTarget, tex::Texture, scene::Scene,
                                   proj::Mat4, view::Mat4, camera_position::Vec3,
                                   orthographic::Bool, viewport,
                                   xlo::Int, xhi::Int, ylo::Int, yhi::Int)
    intensity = _scene_background_intensity(scene)
    vx, vy, vw, vh = viewport === nothing ? (0, 0, rt.width, rt.height) : viewport
    # background.glsl.js: the PlaneGeometry(2, 2) quad at gl_Position = (xy, 1, 1)
    # covers the viewport with uv (0, 0) at its bottom-left corner.
    for py in ylo:yhi, px in xlo:xhi
        u = (px - 0.5 - vx) / vw
        v = 1.0 - (py - 0.5 - vy) / vh
        (0.0 <= u <= 1.0 && 0.0 <= v <= 1.0) || continue
        _write_background_pixel!(rt, px, py, sample_texture_linear(tex, u, v) * intensity)
    end
    return rt
end

function _fill_background_texture!(rt::RenderTarget, cube::CubeTexture, scene::Scene,
                                   proj::Mat4, view::Mat4, camera_position::Vec3,
                                   orthographic::Bool, viewport,
                                   xlo::Int, xhi::Int, ylo::Int, yhi::Int)
    intensity = _scene_background_intensity(scene)
    blurriness = _scene_background_blurriness(scene)
    rotation = _scene_background_rotation(scene)
    # WebGLBackground.js getBackground: `usePMREM = backgroundBlurriness > 0`.
    blurred = blurriness > 0
    cube_uv = blurred ? _cube_uv_map(cube) : nothing
    rotated = _scene_default_rotation(rotation) ? nothing :
              _RotatedEnvironmentMap(cube, rotation)
    inverse = mat4_inverse(proj * view)
    forward = -_camera_backward_from_view(view)
    W, H = rt.width, rt.height
    for py in ylo:yhi, px in xlo:xhi
        nx = 2.0 * (px - 0.5) / W - 1.0
        ny = 1.0 - 2.0 * (py - 0.5) / H
        q = mat4_transform_vec4(inverse, Vec4(nx, ny, -1.0, 1.0))
        near_point = Vec3(q.x / q.w, q.y / q.w, q.z / q.w)
        dir = orthographic ?
            _background_box_exit(near_point - camera_position, forward) :
            near_point - camera_position
        dir === nothing && continue
        rotated === nothing || (dir = _environment_lookup(rotated, dir))
        c = blurred ? _texture_cube_uv(cube_uv::_CubeUVMap, dir, blurriness) :
                      _sample_cube_seamless(cube, dir)
        _write_background_pixel!(rt, px, py, c * intensity)
    end
    return rt
end

# An orthographic view ray (origin `o` relative to the box centre, direction
# `d`) and the camera-centred unit box: the point where the ray's line leaves
# the box, which is the back face the BackSide box draws there, or `nothing`
# where the line misses the box.
function _background_box_exit(o::Vec3, d::Vec3)
    t_enter = -Inf
    t_exit = Inf
    for (oc, dc) in ((o.x, d.x), (o.y, d.y), (o.z, d.z))
        if dc == 0
            abs(oc) <= 0.5 || return nothing
        else
            t1 = (-0.5 - oc) / dc
            t2 = (0.5 - oc) / dc
            t_enter = max(t_enter, min(t1, t2))
            t_exit = min(t_exit, max(t1, t2))
        end
    end
    t_enter <= t_exit || return nothing
    return o + d * t_exit
end

# Replace the drawables whose material takes the scene environment by render
# proxies. A scene without an environment returns at once, allocation free.
# `objects` is a renderer's `Vector{Mesh}` or `Vector{InstancedMesh}`.
function _prepare_scene_environment!(objects::AbstractVector, scene::Scene)
    _scene_environment(scene) === nothing && return objects
    environment = _scene_render_environment(scene)
    intensity = _scene_environment_intensity(scene)
    irradiance = _LazySceneIrradiance(scene, nothing)
    for i in eachindex(objects)
        object = objects[i]
        material = object.material
        material isa AbstractMaterial || continue
        replaced = _scene_environment_material(material, environment, intensity, irradiance)
        replaced === material || (objects[i] = _with_object_material(object, replaced))
    end
    return objects
end

# The InstancedMesh material is untyped. A dynamic call with this many
# arguments boxes the matrices and scalars (784 B per InstancedMesh per frame),
# so the opaque instanced pass runs behind one function barrier per frame (a
# static, union-split call: `shadow_fn` and `frustum` are its only union
# arguments), and inside it the common material types are split into static
# calls, as `_rasterize_flat_mesh_from_mesh!` does for meshes. `@nospecialize`
# keeps the call into the splitter static.
function _render_opaque_instanced_all!(rt, instanced, instanced_worlds, shading, lights,
                                       proj, view, near, camera_position, shadow_fn, tri,
                                       clipped, sx, sy, sz, smooth_instance_tri,
                                       smooth_instance_clipped, smooth_instance_iw,
                                       clipping_planes, colorbuf, xlo, xhi, ylo, yhi,
                                       log_depth, inv_log_far, ortho_dir, cache, frustum,
                                       bounds_cache, order_keys, order_bucket::Int,
                                       order_count::Int)
    for (instanced_slot, im) in pairs(instanced)
        _instanced_triangle_drawable(im) || continue
        _in_render_order_bucket(im, order_keys, order_bucket, order_count) || continue
        # Keep the frustum argument concrete for each draw.
        if _object_frustum_culled(im)
            _render_opaque_instanced_split!(
                _instanced_material(im), rt, im, instanced_worlds[instanced_slot],
                instanced_slot, shading, lights, proj, view, near, camera_position,
                shadow_fn, tri, clipped, sx, sy, sz, smooth_instance_tri,
                smooth_instance_clipped, smooth_instance_iw, clipping_planes, colorbuf,
                xlo, xhi, ylo, yhi, log_depth, inv_log_far, ortho_dir, cache,
                frustum, bounds_cache)
        else
            _render_opaque_instanced_split!(
                _instanced_material(im), rt, im, instanced_worlds[instanced_slot],
                instanced_slot, shading, lights, proj, view, near, camera_position,
                shadow_fn, tri, clipped, sx, sy, sz, smooth_instance_tri,
                smooth_instance_clipped, smooth_instance_iw, clipping_planes, colorbuf,
                xlo, xhi, ylo, yhi, log_depth, inv_log_far, ortho_dir, cache,
                nothing, bounds_cache)
        end
    end
    return nothing
end

# `_render_opaque_instanced!` with the material first, called through
# `_dispatch_material` so it compiles only for the materials drawn.
function _render_opaque_instanced_material_kernel!(mat, args)
    (rt, im, base, instanced_slot, shading, lights, proj, view, near, camera_position,
     shadow_fn, tri, clipped, sx, sy, sz, smooth_instance_tri, smooth_instance_clipped,
     smooth_instance_iw, clipping_planes, colorbuf, xlo, xhi, ylo, yhi, log_depth,
     inv_log_far, ortho_dir, cache, frustum, bounds_cache) = args
    _render_opaque_instanced!(mat, rt, im, base, instanced_slot, shading, lights, proj,
                              view, near, camera_position, shadow_fn, tri, clipped, sx, sy,
                              sz, smooth_instance_tri, smooth_instance_clipped,
                              smooth_instance_iw, clipping_planes, colorbuf, xlo, xhi, ylo,
                              yhi, log_depth, inv_log_far, ortho_dir, cache, frustum,
                              bounds_cache)
    return nothing
end

function _render_opaque_instanced_split!(@nospecialize(mat), rt, im, base, instanced_slot, shading, lights,
                                        proj, view, near, camera_position, shadow_fn, tri,
                                        clipped, sx, sy, sz, smooth_instance_tri,
                                        smooth_instance_clipped, smooth_instance_iw,
                                        clipping_planes, colorbuf, xlo, xhi, ylo, yhi,
                                        log_depth, inv_log_far, ortho_dir, cache, frustum,
                                        bounds_cache)
    _dispatch_material(_render_opaque_instanced_material_kernel!, mat,
                       (rt, im, base, instanced_slot, shading, lights, proj, view, near,
                        camera_position, shadow_fn, tri, clipped, sx, sy, sz,
                        smooth_instance_tri, smooth_instance_clipped, smooth_instance_iw,
                        clipping_planes, colorbuf, xlo, xhi, ylo, yhi, log_depth,
                        inv_log_far, ortho_dir, cache, frustum, bounds_cache))
    return nothing
end

function _render_opaque_instanced!(mat, rt::RenderTarget, im, base::Mat4,
                                   instanced_slot::Int, shading::Symbol, lights,
                                   proj::Mat4, view::Mat4, near, camera_position::Vec3,
                                   shadow_fn, tri, clipped, sx, sy, sz,
                                   smooth_instance_tri, smooth_instance_clipped,
                                   smooth_instance_iw, clipping_planes, colorbuf,
                                   xlo::Int, xhi::Int, ylo::Int, yhi::Int,
                                   log_depth::Bool, inv_log_far::Float64, ortho_dir,
                                   cache, frustum, bounds_cache)
    geo = _instanced_geometry(im)
    (material_wireframe(mat) ? _primitive_transparent(mat) :
     is_transparent_material(mat)) && return nothing
    mesh_shadow_fn = object_receives_shadow(im) ? shadow_fn : nothing
    instance_materials = cache === nothing ? nothing :
                         _instanced_materials!(cache.instanced_materials,
                                               instanced_slot, im, mat,
                                               im.instance_colors)
    if (shading === :smooth || _material_shaded_per_fragment(mat)) &&
       !material_wireframe(mat)
        smooth_instance_tri, smooth_instance_clipped, smooth_instance_iw =
            _instance_smooth_scratch(smooth_instance_tri, smooth_instance_clipped,
                                     smooth_instance_iw)
        _render_instanced_mesh_smooth!(
            rt, geo, mat, im.instance_colors, im.instance_matrices, base,
            instanced_slot, lights, proj, view, near, camera_position,
            mesh_shadow_fn, smooth_instance_tri::Vector{ShadeVtx},
            smooth_instance_clipped::Vector{ShadeVtx}, sx, sy, sz,
            smooth_instance_iw::Vector{Float64}, clipping_planes,
            xlo, xhi, ylo, yhi, log_depth, inv_log_far, ortho_dir,
            cache, frustum, bounds_cache)
        return nothing
    end
    _render_instanced_mesh_flat!(rt, geo, mat, instance_materials, im.instance_colors,
                                 im.instance_matrices, base, lights, proj, view, near,
                                 camera_position, tri, clipped, sx, sy, sz,
                                 mesh_shadow_fn, clipping_planes, colorbuf,
                                 xlo, xhi, ylo, yhi, log_depth, inv_log_far,
                                 ortho_dir, cache, frustum, bounds_cache)
    return nothing
end

# Material face side (defaults to front-facing/back-culled, matching three.js).
material_side(m::AbstractMaterial) =
    hasfield(typeof(m), :side) ? _validated_material_side(getfield(m, :side)) : :front

# three.js draws a mesh whose world matrix has a negative affine determinant
# with clockwise front faces (WebGLRenderer.js:1200 `frontFaceCW`, applied by
# WebGLState.js:761). Mirroring reverses the transformed winding, so XOR-ing
# this flag into the winding test keeps the faces whose transformed normals face
# the camera front-facing. three.js tests the object's matrixWorld only, so an
# InstancedMesh passes its base world matrix, not each instance's. Singular and
# non-finite matrices keep the unflipped winding.
@inline _world_mirrors_faces(world::Mat4) = _mat4_linear_orientation_sign(world) < 0

# Draw-order depth: the view-space z (more negative = farther) of a drawable's
# world bounding-sphere centre, the point three.js projectObject projects for
# its sort z (WebGLRenderer.js:1919-1935); sprites use their origin
# (:1894-1899). three.js compares clip-space z, whose projection row depends
# only on view z and decreases with it, so view z gives the same order.
@inline function _render_sort_depth(world::Mat4, view::Mat4, center::Vec3)
    o = mat4_transform_point(world, center)
    v = mat4_transform_vec4(view, Vec4(o.x, o.y, o.z, 1.0))
    return v.z
end

@inline _render_sort_center(geo::BufferGeometry, bounds_cache) =
    _mesh_local_bounding_sphere(geo, bounds_cache).center
@inline _render_sort_center(::Any, bounds_cache) = _ZERO_V3

# The geometry field of a primitive is untyped; resolving it here keeps the
# centre and the bounds cache from being boxed by a dynamic call per primitive.
function _render_primitive_sort_center(object::AbstractObject3D, bounds_cache)
    object isa Sprite && return _ZERO_V3
    object isa InstancedMesh &&
        return _render_sort_center(_instanced_geometry(object), bounds_cache)
    geo = object.geometry
    geo isa BufferGeometry || return _ZERO_V3
    return _render_sort_center(geo, bounds_cache)
end

_mesh_view_depth(mesh::Mesh, view::Mat4, bounds_cache=nothing) =
    _render_sort_depth(compute_world_matrix(mesh), view,
                       _render_sort_center(_mesh_geometry(mesh), bounds_cache))

const _TRANSPARENT_MESH_ITEM = UInt8(0)
const _TRANSPARENT_INSTANCE_ITEM = UInt8(1)
const _TRANSPARENT_WIREFRAME_ITEM = UInt8(2)
const _TRANSPARENT_SPRITE_ITEM = UInt8(3)
const _TRANSPARENT_LINE_ITEM = UInt8(4)
const _TRANSPARENT_POINT_ITEM = UInt8(5)
const _TRANSPARENT_INSTANCED_LINE_ITEM = UInt8(6)
const _TRANSPARENT_INSTANCED_POINT_ITEM = UInt8(7)
const _TRANSPARENT_INSTANCED_WIREFRAME_ITEM = UInt8(8)

struct _TransparentRenderItem
    depth::Float64
    kind::UInt8
    object_index::Int
    instance_index::Int
    id::Int
    group_order::Float64
    render_order::Float64
end

_TransparentRenderItem(depth, kind, object_index, instance_index, id) =
    _TransparentRenderItem(depth, kind, object_index, instance_index, id, 0.0, 0.0)

# three.js reversePainterSortStable (WebGLRenderLists.js:31-51): ascending group
# order and renderOrder, then farther items first, equal depths in ascending
# object id. Instances of one InstancedMesh share its id and keep their index
# order, as in its single draw call. The key is a total order, so the result
# does not depend on the sorting algorithm.
@inline function _transparent_item_before(a::_TransparentRenderItem,
                                          b::_TransparentRenderItem)
    a.group_order != b.group_order && return a.group_order < b.group_order
    a.render_order != b.render_order && return a.render_order < b.render_order
    a.depth != b.depth && return a.depth < b.depth
    a.id != b.id && return a.id < b.id
    return a.instance_index < b.instance_index
end

function _sort_transparent_items!(items::Vector{_TransparentRenderItem})
    gap = length(items) >>> 1
    @inbounds while gap > 0
        for index in (gap + 1):length(items)
            item = items[index]
            position = index
            while position > gap &&
                  _transparent_item_before(item, items[position - gap])
                items[position] = items[position - gap]
                position -= gap
            end
            items[position] = item
        end
        gap >>>= 1
    end
    return items
end

# three.js painterSortStable (WebGLRenderLists.js:1-29) draws opaque items
# nearest first and breaks depth ties by ascending object id. Opaque depth ties
# decide which coplanar surface keeps a pixel, so the order must be total.
@inline function _mesh_draw_before(depth_a::Float64, id_a::Int,
                                   depth_b::Float64, id_b::Int,
                                   nearest_first::Bool)
    if depth_a != depth_b
        return nearest_first ? depth_a > depth_b : depth_a < depth_b
    end
    return id_a < id_b
end

function _sort_meshes_by_cached_depth!(meshes::Vector{Mesh}, depths::Vector{Float64},
                                       view::Mat4, nearest_first::Bool,
                                       bounds_cache=nothing)
    n = length(meshes)
    n <= 1 && return meshes
    resize!(depths, n)
    @inbounds for i in 1:n
        depths[i] = _mesh_view_depth(meshes[i], view, bounds_cache)
    end
    gap = n >>> 1
    @inbounds while gap > 0
        for i in (gap + 1):n
            mesh = meshes[i]
            depth = depths[i]
            j = i
            while j > gap
                prev_depth = depths[j - gap]
                _mesh_draw_before(depth, mesh.id, prev_depth,
                                  meshes[j - gap].id, nearest_first) || break
                meshes[j] = meshes[j - gap]
                depths[j] = prev_depth
                j -= gap
            end
            meshes[j] = mesh
            depths[j] = depth
        end
        gap >>>= 1
    end
    return meshes
end

function _sort_meshes_by_cached_depth!(meshes::Vector{Mesh},
                                       worlds::Vector{Mat4{Float64}},
                                       depths::Vector{Float64},
                                       view::Mat4, nearest_first::Bool,
                                       bounds_cache=nothing)
    n = length(meshes)
    n <= 1 && return meshes
    resize!(depths, n)
    @inbounds for i in 1:n
        depths[i] = _render_sort_depth(
            worlds[i], view,
            _render_sort_center(_mesh_geometry(meshes[i]), bounds_cache))
    end
    gap = n >>> 1
    @inbounds while gap > 0
        for i in (gap + 1):n
            mesh = meshes[i]
            world = worlds[i]
            depth = depths[i]
            j = i
            while j > gap
                prev_depth = depths[j - gap]
                _mesh_draw_before(depth, mesh.id, prev_depth,
                                  meshes[j - gap].id, nearest_first) || break
                meshes[j] = meshes[j - gap]
                worlds[j] = worlds[j - gap]
                depths[j] = prev_depth
                j -= gap
            end
            meshes[j] = mesh
            worlds[j] = world
            depths[j] = depth
        end
        gap >>>= 1
    end
    return meshes
end

function _sort_meshes_by_depth!(meshes::Vector{Mesh}, view::Mat4,
                                nearest_first::Bool,
                                depths::Union{Nothing,Vector{Float64}}=nothing)
    length(meshes) <= 1 && return meshes
    return _sort_meshes_by_cached_depth!(
        meshes, depths === nothing ? Float64[] : depths, view, nearest_first)
end

function _sort_meshes_by_depth!(meshes::Vector{Mesh},
                                worlds::Vector{Mat4{Float64}},
                                view::Mat4, nearest_first::Bool,
                                depths::Union{Nothing,Vector{Float64}}=nothing,
                                bounds_cache=nothing)
    length(meshes) <= 1 && return meshes
    return _sort_meshes_by_cached_depth!(
        meshes, worlds, depths === nothing ? Float64[] : depths, view,
        nearest_first, bounds_cache)
end

# Material transparency helpers (some materials lack these fields).
material_opacity(m::AbstractMaterial) = hasfield(typeof(m), :opacity) ?
    _validated_material_opacity(getfield(m, :opacity)) : 1.0
material_transparent(m::AbstractMaterial) = hasfield(typeof(m), :transparent) ? getfield(m, :transparent) : false
function is_transparent_material(m::AbstractMaterial)
    _validate_material_parameters(m)
    material_opacity(m)
    return material_transparent(m) || _material_forces_blending(m)
end
# three.js blends `transparent` materials and every material whose blending
# mode is not NormalBlending (WebGLState.setMaterial:765-767). Line materials
# have no `transparent` flag, so their opacity selects normal blending.
function _primitive_transparent(m::AbstractMaterial)
    _validate_material_parameters(m)
    opacity = material_opacity(m)
    _material_forces_blending(m) && return true
    return hasfield(typeof(m), :transparent) ? getfield(m, :transparent) : opacity < 1.0
end

# Fixed-point framebuffer value: GL clamps source, destination, constants and
# the blend result of a UNORM colour buffer to [0, 1].
@inline _blend_unorm(x) = clamp(x, zero(x), one(x))

# Blend factor of one colour channel (WebGLState factorToGL). The destination
# alpha is one: render targets carry no alpha channel, like three.js's default
# `alpha: false` canvas.
@inline function _blend_factor(factor::Symbol, s, d, a, constant, constant_alpha)
    T = typeof(s)
    factor === :zero && return zero(T)
    factor === :one && return one(T)
    factor === :src_color && return s
    factor === :one_minus_src_color && return one(T) - s
    factor === :src_alpha && return a
    factor === :one_minus_src_alpha && return one(T) - a
    factor === :dst_alpha && return one(T)
    factor === :one_minus_dst_alpha && return zero(T)
    factor === :dst_color && return d
    factor === :one_minus_dst_color && return one(T) - d
    # min(As, 1 - Ad) with Ad = 1.
    factor === :src_alpha_saturate && return zero(T)
    factor === :constant_color && return constant
    factor === :one_minus_constant_color && return one(T) - constant
    factor === :constant_alpha && return constant_alpha
    return one(T) - constant_alpha # :one_minus_constant_alpha
end

@inline function _blend_equation_apply(equation::Symbol, s, fs, d, fd)
    equation === :add && return s * fs + d * fd
    equation === :subtract && return s * fs - d * fd
    equation === :reverse_subtract && return d * fd - s * fs
    equation === :min && return min(s, d)
    return max(s, d) # :max
end

# Blend state of one draw: the material's `MaterialBlending` and whether its
# shader premultiplies the colour (premultiplied_alpha_fragment.glsl.js is part
# of the basic, line, points, Lambert, Phong, Standard/Physical, Toon and Matcap
# shaders, but not of sprite.glsl.js, meshnormal.glsl.js or depth.glsl.js).
struct _BlendState
    blending::MaterialBlending
    premultiply_color::Bool
end

const _DEFAULT_BLEND_STATE = _BlendState(_DEFAULT_MATERIAL_BLENDING, false)

@inline _shader_premultiplies(::AbstractMaterial) = true
@inline _shader_premultiplies(::SpriteMaterial) = false
@inline _shader_premultiplies(::MeshNormalMaterial) = false
@inline _shader_premultiplies(::MeshDepthMaterial) = false

@inline function _blend_state(material::AbstractMaterial)
    blending = material_blending(material)
    return _BlendState(blending,
                       blending.premultiplied_alpha && _shader_premultiplies(material))
end

@noinline function _blend_pixel_general!(rt::RenderTarget, py::Int, px::Int,
                                         r, g, b, alpha, state::_BlendState)
    blending = state.blending
    T = eltype(rt.color)
    a = _blend_unorm(T(alpha))
    sr = _blend_unorm(T(r)); sg = _blend_unorm(T(g)); sb = _blend_unorm(T(b))
    # premultiplied_alpha_fragment.glsl.js: gl_FragColor.rgb *= gl_FragColor.a.
    if state.premultiply_color
        sr *= a; sg *= a; sb *= a
    end
    mode = blending.mode
    @inbounds if mode === :none
        rt.color[py, px, 1] = sr; rt.color[py, px, 2] = sg; rt.color[py, px, 3] = sb
        return nothing
    end
    @inbounds begin
        dr = _blend_unorm(rt.color[py, px, 1])
        dg = _blend_unorm(rt.color[py, px, 2])
        db = _blend_unorm(rt.color[py, px, 3])
    end
    premultiplied = blending.premultiplied_alpha
    # Fixed modes: the factors WebGLState.setBlending installs (:644-694).
    src, dst, equation = if mode === :normal
        (premultiplied ? :one : :src_alpha), :one_minus_src_alpha, :add
    elseif mode === :additive
        (premultiplied ? :one : :src_alpha), :one, :add
    elseif mode === :subtractive
        :zero, :one_minus_src_color, :add
    elseif mode === :multiply
        :dst_color, :one_minus_src_alpha, :add
    else
        blending.src, blending.dst, blending.equation
    end
    c = blending.color
    cr = _blend_unorm(T(c.r)); cg = _blend_unorm(T(c.g)); cb = _blend_unorm(T(c.b))
    ca = _blend_unorm(T(blending.alpha))
    out_r = _blend_equation_apply(equation, sr, _blend_factor(src, sr, dr, a, cr, ca),
                                  dr, _blend_factor(dst, sr, dr, a, cr, ca))
    out_g = _blend_equation_apply(equation, sg, _blend_factor(src, sg, dg, a, cg, ca),
                                  dg, _blend_factor(dst, sg, dg, a, cg, ca))
    out_b = _blend_equation_apply(equation, sb, _blend_factor(src, sb, db, a, cb, ca),
                                  db, _blend_factor(dst, sb, db, a, cb, ca))
    @inbounds begin
        rt.color[py, px, 1] = _blend_unorm(out_r)
        rt.color[py, px, 2] = _blend_unorm(out_g)
        rt.color[py, px, 3] = _blend_unorm(out_b)
    end
    return nothing
end

@inline _default_blending(state::_BlendState) =
    state.blending.mode === :normal && !state.blending.premultiplied_alpha

# Composite one blended fragment. Default normal blending keeps the
# source-over expression the renderers have always used, bit for bit.
@inline function _blend_pixel!(rt::RenderTarget, py::Int, px::Int, col::Color3,
                               alpha, blending::_BlendState)
    if _default_blending(blending)
        ia = 1.0 - alpha
        @inbounds begin
            rt.color[py, px, 1] = col.r * alpha + rt.color[py, px, 1] * ia
            rt.color[py, px, 2] = col.g * alpha + rt.color[py, px, 2] * ia
            rt.color[py, px, 3] = col.b * alpha + rt.color[py, px, 3] * ia
        end
        return nothing
    end
    _blend_pixel_general!(rt, py, px, col.r, col.g, col.b, alpha, blending)
    return nothing
end
@inline _render_primitive_blends(object::AbstractObject3D) =
    _primitive_transparent(_render_primitive_material(object))
@inline _primitive_blend_alpha(material::AbstractMaterial) =
    _primitive_transparent(material) ? clamp(Float64(material_opacity(material)), 0.0, 1.0) : 1.0
material_depth_test(m::AbstractMaterial) = hasfield(typeof(m), :depth_test) ? getfield(m, :depth_test) : true
material_depth_write(m::AbstractMaterial) = hasfield(typeof(m), :depth_write) ? getfield(m, :depth_write) : true
material_alpha_test(m::AbstractMaterial) = hasfield(typeof(m), :alpha_test) ?
    _validated_material_alpha_test(getfield(m, :alpha_test)) : 0.0
material_wireframe(m::AbstractMaterial) = hasfield(typeof(m), :wireframe) ? getfield(m, :wireframe) : false
function material_clipping_planes(m::AbstractMaterial)
    hasfield(typeof(m), :clipping_planes) || return _NO_PLANES
    planes = getfield(m, :clipping_planes)
    _validate_material_clipping_planes(planes)
    return planes
end

# The material planes that clip its shadow caster (MaterialState.clip_shadows).
@inline _material_shadow_clipping_planes(m::AbstractMaterial) =
    material_state(m).clip_shadows ? material_clipping_planes(m) : _NO_PLANES

@inline function _shade_flat_shader_face(geo, fi::Int, world_mat::Mat4,
                                         mat::ShaderMaterial, lights,
                                         cam_pos::Vec3, normal_mat::Mat4,
                                         has_normals::Bool; shadow_fn=nothing,
                                         ortho_dir=nothing,
                                         mirrored::Union{Nothing,Bool}=nothing)
    i1, i2, i3 = get_face(geo, fi)
    v1 = mat4_transform_point(world_mat, get_vertex(geo, i1))
    v2 = mat4_transform_point(world_mat, get_vertex(geo, i2))
    v3 = mat4_transform_point(world_mat, get_vertex(geo, i3))
    center = _mean3_vec3(v1, v2, v3)
    side = material_side(mat)
    face_n = _flat_face_normal(
        geo, i1, i2, i3, v1, v2, v3, normal_mat, has_normals)
    if side !== :front
        front_facing = _face_front_facing(
            v1, v2, v3, center, cam_pos, ortho_dir) !=
            (mirrored === nothing ? _world_mirrors_faces(world_mat) : mirrored::Bool)
        face_n = _side_oriented_normal(face_n, side, front_facing)
    end
    return clamp_color(shade_face(
        face_n, _direction_between(center, cam_pos), center,
        mat, lights; shadow_fn=shadow_fn))
end

function _combined_clipping_planes(global_planes, material_planes,
                                   intersection::Bool=false)
    # One plane clips the same as a union or an intersection.
    intersection && length(material_planes) > 1 &&
        return _CombinedClippingPlanes(global_planes, material_planes, true)
    isempty(material_planes) && return global_planes
    isempty(global_planes) && return material_planes
    return _CombinedClippingPlanes(global_planes, material_planes)
end

@inline function _texture_alpha_channel(tex)
    tex isa Texture || return 0
    channels = size(tex.data, 3)
    return channels == 2 ? 2 : channels >= 4 ? 4 : 0
end
@inline _has_texture_alpha(tex) = _texture_alpha_channel(tex) != 0
@inline _has_alpha_map(tex) = tex isa Texture
# The blended alpha of a fragment whose material alpha is `alpha`; only
# ShadowMaterial derives it from the shadow mask at the fragment.
@inline _material_fragment_alpha(::AbstractMaterial, alpha, lights, shadow_fn, p, n) = alpha
@inline _material_fragment_alpha(::ShadowMaterial, alpha, lights, shadow_fn, p, n) =
    _shadow_material_alpha(Float64(alpha), lights, shadow_fn, p, n)
@inline _needs_fragment_alpha(alpha_test::Float64, alpha_base::Float64, albedo_map, alpha_map) =
    alpha_test > 0.0 || alpha_base < 1.0 || _has_texture_alpha(albedo_map) || _has_alpha_map(alpha_map)

@inline function _fragment_alpha(alpha_base::Float64, albedo_map, alpha_map, u, v, u2, v2)
    a = alpha_base
    alpha_channel = _texture_alpha_channel(albedo_map)
    if alpha_channel != 0
        tu, tv = _map_uv(albedo_map, u, v, u2, v2)
        a *= _sample_texture_unit_channel(albedo_map, tu, tv, 4)
    end
    if _has_alpha_map(alpha_map)
        tu, tv = _map_uv(alpha_map, u, v, u2, v2)
        a *= _sample_texture_unit_channel(alpha_map, tu, tv, 2)
    end
    return a
end

# Rasterize one geometry (flat shading) at a given world transform, reusing the
# caller's scratch buffers. Shared by the mesh loop and the InstancedMesh loop.
# The front-face flip follows `world_mat` unless the caller passes the flip of
# the object matrix (an InstancedMesh, whose instance matrices do not flip
# faces in three.js). Passing the flip positionally keeps the keyword sorter
# small enough to inline and specialize on the clipping plane type.
@inline _rasterize_geo_flat!(rt::RenderTarget, geo, world_mat::Mat4, mat,
                             lights, proj::Mat4, view::Mat4, near, cam_pos::Vec3,
                             tri, clipped, sx, sy, sz; kwargs...) =
    _rasterize_geo_flat!(rt, geo, world_mat, _world_mirrors_faces(world_mat), mat,
                         lights, proj, view, near, cam_pos, tri, clipped, sx, sy, sz;
                         kwargs...)

function _rasterize_geo_flat!(rt::RenderTarget, geo, world_mat::Mat4, face_flip::Bool, mat,
                              lights, proj::Mat4, view::Mat4, near, cam_pos::Vec3,
                              tri, clipped, sx, sy, sz;
                              alpha::Real=1.0, stamp=nothing, stamp_id::Int=0, shadow_fn=nothing,
                              xlo::Int=1, xhi::Int=typemax(Int),
                              ylo::Int=1, yhi::Int=typemax(Int), colorbuf=nothing,
                              clipping_planes=_NO_PLANES,
                              log_depth::Bool=false, inv_log_far::Float64=1.0,
                              ortho_dir=nothing,
                              flat_attr_tri=nothing,
                              flat_attr_clipped=nothing,
                              flat_iw=nothing)
    # Alpha to coverage on a supersampled target takes the Val(true) variant of
    # the body (see `_coverage_on`), entered through an inference barrier so a
    # frame without it never compiles that variant. Keep `a2c` positional too.
    # The body draws into the material's fog/fragment-op view of `rt`.
    rt = _material_fog_target(rt, mat)
    if _coverage_active(_fragment_ops(rt.view_state))
        Base.inferencebarrier(_rasterize_geo_flat_body!)(
            rt, geo, world_mat, face_flip, mat, lights, proj, view, near, cam_pos,
            tri, clipped, sx, sy, sz, alpha, stamp, stamp_id, shadow_fn, xlo, xhi,
            ylo, yhi, colorbuf, clipping_planes, log_depth, inv_log_far, ortho_dir,
            flat_attr_tri, flat_attr_clipped, flat_iw, Val(true))
    else
        _rasterize_geo_flat_body!(
            rt, geo, world_mat, face_flip, mat, lights, proj, view, near, cam_pos,
            tri, clipped, sx, sy, sz, alpha, stamp, stamp_id, shadow_fn, xlo, xhi,
            ylo, yhi, colorbuf, clipping_planes, log_depth, inv_log_far, ortho_dir,
            flat_attr_tri, flat_attr_clipped, flat_iw, Val(false))
    end
    return nothing
end

function _rasterize_geo_flat_body!(rt::RenderTarget, geo, world_mat::Mat4, face_flip::Bool,
                                   mat, lights, proj::Mat4, view::Mat4, near,
                                   cam_pos::Vec3, tri, clipped, sx, sy, sz, alpha::Real,
                                   stamp, stamp_id::Int, shadow_fn, xlo::Int, xhi::Int,
                                   ylo::Int, yhi::Int, colorbuf, clipping_planes,
                                   log_depth::Bool, inv_log_far::Float64, ortho_dir,
                                   flat_attr_tri, flat_attr_clipped, flat_iw, a2c::Val)
    W, H = rt.width, rt.height
    modelview = view * world_mat
    blend = material_transparent(mat) || alpha < 1.0 || _material_forces_blending(mat)
    blending = _blend_state(mat)
    depth_test = material_depth_test(mat)
    depth_write = material_depth_write(mat)
    side = material_side(mat)
    normal_mat = mat4_transpose(mat4_inverse(world_mat))
    has_normals = length(geo.normals) >= geo.n_vertices * 3
    lazy_shader_faces = mat isa ShaderMaterial
    face_colors = if lazy_shader_faces
        nothing
    elseif mat isa MeshDepthMaterial
        depth_colors = colorbuf === nothing ? Color3{Float64}[] : colorbuf
        _shade_depth_faces!(depth_colors, geo, modelview, mat, ortho_dir !== nothing)
    else
        _shade_mesh_faces_flip!(
            colorbuf === nothing ? Color3{Float64}[] : colorbuf,
            geo, world_mat, mat, lights, cam_pos, face_flip;
            shadow_fn=shadow_fn, camera_view=view, ortho_dir=ortho_dir)
    end
    has_uvs = _has_texture_uvs(geo)
    albedo_map = has_uvs ? _material_field(mat, :map) : nothing
    alpha_map = has_uvs ? _material_field(mat, :alpha_map) : nothing
    alpha_test = material_alpha_test(mat)
    # alphaTest compares opacity × texture alpha even when the mesh is opaque.
    alpha_base = blend ? Float64(alpha) : Float64(material_opacity(mat))
    # Alpha to coverage on a supersampled frame masks samples by the fragment
    # alpha, so an opaque material's opacity and map alpha reach the kernels.
    coverage = _coverage_on(a2c, _fragment_ops(rt.view_state))
    use_fragment_alpha = (blend || alpha_test > 0.0 || coverage) &&
                         (_has_texture_alpha(albedo_map) || _has_alpha_map(alpha_map))
    use_fragment_alpha || alpha_base >= alpha_test || return nothing
    uv2_attr = use_fragment_alpha ? _uv2_attribute(geo) : nothing
    attr_tri = use_fragment_alpha ?
        (flat_attr_tri === nothing ? Vector{ShadeVtx}(undef, 3) :
         flat_attr_tri::Vector{ShadeVtx}) : nothing
    attr_clipped = if use_fragment_alpha
        if flat_attr_clipped === nothing
            buf = ShadeVtx[]
            sizehint!(buf, 6)
            buf
        else
            buf = flat_attr_clipped::Vector{ShadeVtx}
            empty!(buf)
            buf
        end
    else
        nothing
    end
    siw = use_fragment_alpha ?
        (flat_iw === nothing ? Vector{Float64}(undef, 8) :
         flat_iw::Vector{Float64}) : nothing
    # Per-fragment clipping needs each clipped vertex's world position. The
    # near-clipped polygon is in view space with w=1 (affine), so mapping it back
    # by the inverse view matrix recovers the world position. Computed once per
    # mesh and only when clipping is active.
    has_clip = !isempty(clipping_planes)
    needs_world = has_clip || _has_render_fog(rt.view_state)
    view_inv = needs_world ? mat4_inverse(view) : view
    wp1 = _ZERO_V3; wp2 = _ZERO_V3; wp3 = _ZERO_V3
    iw1 = 1.0; iw2 = 1.0; iw3 = 1.0
    # three.js draws a transparent double-sided material in two passes, back
    # faces then front faces (WebGLRenderer.js:2165-2175), so the far side is
    # blended first whatever the face order.
    passes = material_transparent(mat) && side === :double ? (1:2) : (0:0)
    for pass in passes, fi in _draw_face_range(geo)
        pass_side = pass == 1 ? :back : pass == 2 ? :front : side
        i1, i2, i3 = get_face(geo, fi)
        v1 = get_vertex(geo, i1); v2 = get_vertex(geo, i2); v3 = get_vertex(geo, i3)
        # Back-face culling (skipped for double-sided materials).
        if pass_side !== :double
            w1 = mat4_transform_point(world_mat, v1)
            w2 = mat4_transform_point(world_mat, v2)
            w3 = mat4_transform_point(world_mat, v3)
            wc = _mean3_vec3(w1, w2, w3)
            front_facing = _face_front_facing(
                w1, w2, w3, wc, cam_pos, ortho_dir) != face_flip
            (pass_side === :front ? !front_facing : front_facing) && continue
        end
        tri[1] = mat4_transform_vec4(modelview, Vec4(v1.x, v1.y, v1.z, 1.0))
        tri[2] = mat4_transform_vec4(modelview, Vec4(v2.x, v2.y, v2.z, 1.0))
        tri[3] = mat4_transform_vec4(modelview, Vec4(v3.x, v3.y, v3.z, 1.0))

        if use_fragment_alpha
            tri_attr = attr_tri::Vector{ShadeVtx}
            clipped_attr = attr_clipped::Vector{ShadeVtx}
            invw_scratch = siw::Vector{Float64}
            alpha_albedo_map = albedo_map isa Texture ? albedo_map::Texture : nothing
            alpha_alpha_map = alpha_map isa Texture ? alpha_map::Texture : nothing
            @inbounds for (slot, vi, vtx) in ((1, i1, v1), (2, i2, v2), (3, i3, v3))
                uv = Vec2(_vertex_uv(geo, vi)...)
                uv2v = uv2_attr === nothing ? uv : _raster_uv2(uv2_attr, vi)
                tri_attr[slot] = ShadeVtx(tri[slot], mat4_transform_point(world_mat, vtx),
                                          _ZERO_V3, uv, uv2v, Color3(1.0, 1.0, 1.0))
            end

            m = _clip_near_attr!(clipped_attr, tri_attr, 3, near)
            m < 3 && continue

            @inbounds for k in 1:m
                cv = mat4_transform_vec4(proj, clipped_attr[k].vp)
                invw = 1.0 / cv.w
                ndcx = cv.x * invw; ndcy = cv.y * invw; ndcz = cv.z * invw
                sx[k] = (ndcx + 1) * 0.5 * W
                sy[k] = (1 - ndcy) * 0.5 * H
                sz[k] = log_depth ? _encode_log_depth(cv.w, inv_log_far) : ndcz
                invw_scratch[k] = invw
            end

            fc = lazy_shader_faces ?
                 _shade_flat_shader_face(geo, fi, world_mat, mat, lights, cam_pos,
                                         normal_mat, has_normals;
                                         shadow_fn=shadow_fn,
                                         ortho_dir=ortho_dir,
                                         mirrored=face_flip) :
                 face_colors[fi]
            @inbounds for k in 2:(m - 1)
                if blend
                    _rasterize_tri_blend!(rt, sx[1], sy[1], sz[1],
                                          sx[k], sy[k], sz[k],
                                          sx[k+1], sy[k+1], sz[k+1], fc, alpha, nothing, 0;
                                          xlo=xlo, xhi=xhi, ylo=ylo, yhi=yhi,
                                          clipping_planes=clipping_planes,
                                          wp1=clipped_attr[1].wp,
                                          wp2=clipped_attr[k].wp,
                                          wp3=clipped_attr[k+1].wp,
                                          iw1=invw_scratch[1], iw2=invw_scratch[k], iw3=invw_scratch[k+1],
                                          depth_test=depth_test, depth_write=depth_write,
                                          alpha_test=alpha_test, albedo_map=albedo_map, alpha_map=alpha_map,
                                          uv1=clipped_attr[1].uv,
                                          uv2=clipped_attr[k].uv,
                                          uv3=clipped_attr[k+1].uv,
                                          uv2_1=clipped_attr[1].uv2,
                                          uv2_2=clipped_attr[k].uv2,
                                          uv2_3=clipped_attr[k+1].uv2,
                                          blending=blending, a2c=a2c)
                else
                    _rasterize_tri_alpha!(rt, sx[1], sy[1], sz[1],
                                           sx[k], sy[k], sz[k],
                                           sx[k+1], sy[k+1], sz[k+1], fc,
                                           ylo, yhi, xlo, xhi, clipping_planes,
                                           clipped_attr[1].wp,
                                           clipped_attr[k].wp,
                                           clipped_attr[k+1].wp,
                                           invw_scratch[1],
                                           invw_scratch[k],
                                           invw_scratch[k+1],
                                           depth_test, depth_write,
                                           alpha_test, alpha_base,
                                           alpha_albedo_map, alpha_alpha_map,
                                           clipped_attr[1].uv,
                                           clipped_attr[k].uv,
                                           clipped_attr[k+1].uv,
                                           clipped_attr[1].uv2,
                                           clipped_attr[k].uv2,
                                           clipped_attr[k+1].uv2, a2c)
                end
            end
            continue
        end

        m = _clip_near!(clipped, tri, 3, near)
        m < 3 && continue

        @inbounds for k in 1:m
            cv = mat4_transform_vec4(proj, clipped[k])
            invw = 1.0 / cv.w
            ndcx = cv.x * invw; ndcy = cv.y * invw; ndcz = cv.z * invw
            sx[k] = (ndcx + 1) * 0.5 * W
            sy[k] = (1 - ndcy) * 0.5 * H
            # Default depth is NDC z; with `log_depth` the clip-space w (view
            # distance) is encoded logarithmically. Both are monotone in distance,
            # so the z-test direction is unchanged.
            sz[k] = log_depth ? _encode_log_depth(cv.w, inv_log_far) : ndcz
        end

        fc = lazy_shader_faces ?
             _shade_flat_shader_face(geo, fi, world_mat, mat, lights, cam_pos,
                                     normal_mat, has_normals;
                                     shadow_fn=shadow_fn,
                                     ortho_dir=ortho_dir,
                                     mirrored=face_flip) :
             face_colors[fi]
        @inbounds for k in 2:(m - 1)        # fan-triangulate the clipped polygon
            if needs_world
                # World position and 1/w of each clip vertex for the per-fragment
                # plane test (perspective-correct world interpolation). Needed by
                # both the opaque and alpha-blended rasterizers.
                cp1 = clipped[1]; cpk = clipped[k]; cpk1 = clipped[k+1]
                wp1 = mat4_transform_point(view_inv, Vec3(cp1.x, cp1.y, cp1.z))
                wp2 = mat4_transform_point(view_inv, Vec3(cpk.x, cpk.y, cpk.z))
                wp3 = mat4_transform_point(view_inv, Vec3(cpk1.x, cpk1.y, cpk1.z))
                iw1 = 1.0 / mat4_transform_vec4(proj, cp1).w
                iw2 = 1.0 / mat4_transform_vec4(proj, cpk).w
                iw3 = 1.0 / mat4_transform_vec4(proj, cpk1).w
            end
            if blend
                _rasterize_tri_blend!(rt, sx[1], sy[1], sz[1],
                                      sx[k], sy[k], sz[k],
                                      sx[k+1], sy[k+1], sz[k+1], fc, alpha, nothing, 0;
                                      xlo=xlo, xhi=xhi, ylo=ylo, yhi=yhi,
                                      clipping_planes=clipping_planes, wp1=wp1, wp2=wp2, wp3=wp3,
                                      iw1=iw1, iw2=iw2, iw3=iw3,
                                      depth_test=depth_test, depth_write=depth_write,
                                      alpha_test=alpha_test, blending=blending, a2c=a2c)
            elseif coverage
                # The opacity reaches the kernel, which masks the samples; the
                # calls below keep their constant alpha_base.
                _rasterize_tri!(rt, sx[1], sy[1], sz[1],
                                sx[k], sy[k], sz[k],
                                sx[k+1], sy[k+1], sz[k+1], fc, ylo, yhi;
                                xlo=xlo, xhi=xhi,
                                clipping_planes=clipping_planes, wp1=wp1, wp2=wp2, wp3=wp3,
                                iw1=iw1, iw2=iw2, iw3=iw3,
                                depth_test=depth_test, depth_write=depth_write,
                                alpha_base=alpha_base, a2c=a2c)
            elseif needs_world
                _rasterize_tri!(rt, sx[1], sy[1], sz[1],
                                sx[k], sy[k], sz[k],
                                sx[k+1], sy[k+1], sz[k+1], fc, ylo, yhi;
                                xlo=xlo, xhi=xhi,
                                clipping_planes=clipping_planes, wp1=wp1, wp2=wp2, wp3=wp3,
                                iw1=iw1, iw2=iw2, iw3=iw3,
                                depth_test=depth_test, depth_write=depth_write)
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

# Alpha-blend a triangle over the existing colour, optionally z-tested and
# optionally writing depth according to the material flags. `xlo`/`xhi`/`ylo`/
# `yhi` clamp the covered pixel box so scissor testing restricts the blend.
# When `clipping_planes` is non-empty, fragments on the negative side of any
# plane are discarded by the same `_clip_keep` test as `_rasterize_tri!`.
@inline function _rasterize_tri_blend!(rt::RenderTarget, s1x, s1y, z1, s2x, s2y, z2,
                                       s3x, s3y, z3, fc::Color3, alpha, stamp, stamp_id::Int;
                                       xlo::Int=1, xhi::Int=typemax(Int),
                                       ylo::Int=1, yhi::Int=typemax(Int),
                                       clipping_planes=_NO_PLANES,
                                       wp1::Vec3=_ZERO_V3, wp2::Vec3=_ZERO_V3, wp3::Vec3=_ZERO_V3,
                                       iw1::Float64=1.0, iw2::Float64=1.0, iw3::Float64=1.0,
                                       depth_test::Bool=true, depth_write::Bool=false,
                                       alpha_test::Float64=0.0,
                                       albedo_map=nothing, alpha_map=nothing,
                                       uv1::Vec2=_ZERO_V2, uv2::Vec2=_ZERO_V2, uv3::Vec2=_ZERO_V2,
                                       uv2_1::Vec2=_ZERO_V2, uv2_2::Vec2=_ZERO_V2, uv2_3::Vec2=_ZERO_V2,
                                       blending::_BlendState=_DEFAULT_BLEND_STATE,
                                       a2c::Val=Val(false))
    W, H = rt.width, rt.height
    area = edge_function(s1x, s1y, s2x, s2y, s3x, s3y)
    abs(area) < 1e-10 && return nothing
    ops = _fragment_ops(rt.view_state)
    zoff = _polygon_offset(rt.view_state, s1x, s1y, z1, s2x, s2y, z2,
                           s3x, s3y, z3)
    (isfinite(s1x) && isfinite(s1y) && isfinite(s2x) && isfinite(s2y) &&
     isfinite(s3x) && isfinite(s3y)) || return nothing
    fW, fH = Float64(W), Float64(H)
    inv_area = 1.0 / area
    edge0 = _canonical_edge(s2x, s2y, s3x, s3y)
    edge1 = _canonical_edge(s3x, s3y, s1x, s1y)
    edge2 = _canonical_edge(s1x, s1y, s2x, s2y)
    positive_area = area > 0
    min_x = max(floor(Int, clamp(min(s1x, s2x, s3x), 1.0, fW)), 1, xlo)
    max_x = min(ceil(Int, clamp(max(s1x, s2x, s3x), 1.0, fW)), W, xhi)
    min_y = max(floor(Int, clamp(min(s1y, s2y, s3y), 1.0, fH)), 1, ylo)
    max_y = min(ceil(Int, clamp(max(s1y, s2y, s3y), 1.0, fH)), H, yhi)
    has_clip = !isempty(clipping_planes)
    has_fog = _has_render_fog(rt.view_state)
    has_alpha = _needs_fragment_alpha(alpha_test, Float64(alpha), albedo_map, alpha_map)
    coverage = _coverage_on(a2c, ops)
    @inbounds for px in min_x:max_x
        for py in min_y:max_y
            cx = px - 0.5; cy = py - 0.5
            w0 = _canonical_edge_value(edge0, cx, cy) * inv_area
            w1 = _canonical_edge_value(edge1, cx, cy) * inv_area
            w2 = _canonical_edge_value(edge2, cx, cy) * inv_area
            if _half_open_triangle_contains(
                    w0, w1, w2, s1x, s1y, s2x, s2y, s3x, s3y,
                    positive_area)
                fragment_color = fc
                frag_alpha = alpha
                if has_clip || has_alpha || has_fog
                    # Perspective-correct world position (weight by 1/w).
                    iw = w0*iw1 + w1*iw2 + w2*iw3
                    a0 = w0*iw1/iw; a1 = w1*iw2/iw; a2 = w2*iw3/iw
                    if has_clip || has_fog
                        wp = Vec3(a0*wp1.x + a1*wp2.x + a2*wp3.x,
                                  a0*wp1.y + a1*wp2.y + a2*wp3.y,
                                  a0*wp1.z + a1*wp2.z + a2*wp3.z)
                        has_clip && !_clip_keep(clipping_planes, wp) && continue
                            has_fog && (fragment_color = _render_fog_color(rt.view_state,fc,wp))
                    end
                    if has_alpha
                        u = a0*uv1.x + a1*uv2.x + a2*uv3.x
                        v = a0*uv1.y + a1*uv2.y + a2*uv3.y
                        u2 = a0*uv2_1.x + a1*uv2_2.x + a2*uv2_3.x
                        v2 = a0*uv2_1.y + a1*uv2_2.y + a2*uv2_3.y
                        frag_alpha = _fragment_alpha(Float64(alpha), albedo_map, alpha_map, u, v, u2, v2)
                        frag_alpha >= alpha_test || continue
                    end
                end
                coverage && !_coverage_keep(ops, frag_alpha, px, py) && continue
                z = w0 * z1 + w1 * z2 + w2 * z3
                _inside_far_clip(z) || continue
                z = _offset_depth(z, zoff)
                depth_passed = !depth_test || _depth_passes(rt.depth, z, py, px, ops.depth_func)
                if _fragment_passes!(rt, ops, depth_passed, py, px)
                    ops.color_write && _blend_pixel!(rt, py, px,
                        _fragment_color(ops, fragment_color, px, py, H), frag_alpha, blending)
                    depth_write && (rt.depth[py, px] = z)
                end
            end
        end
    end
    return nothing
end

"""
Edge function for barycentric coordinate computation.
Positive if (px,py) is on the left of line from (ax,ay) to (bx,by).
"""
@inline function edge_function(ax, ay, bx, by, px, py)
    (px - ax) * (by - ay) - (py - ay) * (bx - ax)
end

"""
Convert RenderTarget color buffer to a flat RGB array suitable for image export.
Returns Matrix{UInt8} of size (H, W*3) or Array{UInt8, 3} of size (H, W, 3).
"""
function render_to_rgb8(rt::RenderTarget)
    H, W = rt.height, rt.width
    img = Array{UInt8}(undef, H, W, 3)
    # NaN must map to a defined byte (0), not InexactError: clamp(NaN,...) is NaN.
    c8(v) = round(UInt8, (isnan(v) ? 0.0 : clamp(Float64(v), 0.0, 1.0)) * 255)
    for j in 1:W
        for i in 1:H
            img[i, j, 1] = c8(rt.color[i, j, 1])
            img[i, j, 2] = c8(rt.color[i, j, 2])
            img[i, j, 3] = c8(rt.color[i, j, 3])
        end
    end
    return img
end
