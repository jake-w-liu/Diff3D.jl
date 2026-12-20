# --------------------------------------------------------------------------
# Differentiable soft rasterizer (Liu et al., ICCV 2019 inspired).
#
# Key idea: replace hard z-buffer with soft aggregation.
#   - Soft coverage: sigmoid of signed distance to triangle edge
#   - Soft depth: softmax over face depths
#   - Result: fully differentiable image w.r.t. vertex positions,
#     material parameters, light parameters, and camera parameters.
#
# All operations are pure Julia scalar math — ForwardDiff compatible.
# --------------------------------------------------------------------------

"""
    SoftRasterizerConfig(; sigma=1.0, gamma=1.0, bg_color=Color3(0.0, 0.0, 0.0), eps=1e-8)

Configuration for [`soft_render`](@ref). `sigma` is the edge softness in
pixels (coverage `sigmoid_approx(d / sigma)` of the signed distance `d`),
`gamma` the depth-softmax temperature in NDC depth units, and `bg_color` the
colour of the virtual background surface at the far plane. `eps` (positive)
scales the floor added to the background weight (`eps` times the
coverage-weighted mean depth weight of the faces at the pixel, see
[`soft_render`](@ref)), and is also the relative near/far clipping margin and
the doubled screen area (in pixel²) below which a triangle's coverage fades
smoothly to zero as it degenerates.
"""
struct SoftRasterizerConfig{T<:Real}
    sigma::T       # Edge softness in pixel units (larger = softer)
    gamma::T       # Depth aggregation temperature in NDC units
    bg_color::Color3{T}
    eps::T
end

function _soft_positive_finite(value, label::String)
    value isa Real && !(value isa Bool) ||
        throw(ArgumentError("$label must be finite and positive"))
    scalar = _primal_value(value)
    (isfinite(scalar) && scalar > zero(scalar)) ||
        throw(ArgumentError("$label must be finite and positive"))
    return value
end

function _soft_finite_color(color, label::String)
    color isa Color3 ||
        throw(ArgumentError("$label must be a Color3 with finite components"))
    (isfinite(color.r) && isfinite(color.g) && isfinite(color.b)) ||
        throw(ArgumentError("$label must be finite"))
    return color
end

# When `1/gamma` is not representable, absolute depth logits overflow before
# max subtraction. A minimum-depth reference keeps every exponent non-positive.
# Farther deltas that still overflow are beyond the representable softmax tail.
@inline _soft_relative_depth_weight(nearest_depth, depth, gamma) =
    _soft_relative_depth_exp(depth - nearest_depth, gamma)

@inline function _soft_relative_depth_exp(delta, gamma)
    scaled = delta / gamma
    return isfinite(_primal_value(scaled)) ? exp(-scaled) : zero(scaled)
end

@inline _soft_relative_depth_required(gamma, eps, scalar) = !isfinite(one(gamma) / gamma)

@inline function _soft_relative_depth_required(gamma, eps, scalar::P) where {P<:Base.IEEEFloat}
    # Clipping restricts faces to [eps - 1, eps + 1] in NDC. The largest
    # relevant gap between those faces and the background at 1 is max(2, eps).
    # Switch before a depth exponential loses precision in the subnormal range.
    return gamma <= max(P(2), eps) / -log(floatmin(P))
end

# Some ForwardDiff versions multiply partials by the reciprocal of the
# divisor. For subnormal gamma or sigma that can overflow even when the
# quotient is finite. Recurse so nested partials retain their dependence.
@inline _soft_depth_divide(a, b) = a / b

@inline function _soft_depth_divide(a::ForwardDiff.Dual{Tag,V,N},
                                   b::ForwardDiff.Dual{Tag,V,N}) where {Tag,V,N}
    av, bv = ForwardDiff.value(a), ForwardDiff.value(b)
    value = _soft_depth_divide(av, bv)
    ap, bp = ForwardDiff.partials(a), ForwardDiff.partials(b)
    partials = ntuple(i -> _soft_depth_divide(ap[i] - value * bp[i], bv), Val(N))
    return ForwardDiff.Dual{Tag}(value, partials)
end

@inline _soft_depth_finite(x) = isfinite(_primal_value(x))
@inline _soft_depth_finite(x::ForwardDiff.Dual) =
    _soft_depth_finite(ForwardDiff.value(x)) && all(_soft_depth_finite, ForwardDiff.partials(x))

@inline _soft_depth_weight_is_tiny(x) = iszero(x)
@inline _soft_depth_weight_is_tiny(x::Base.IEEEFloat) = iszero(x) || issubnormal(x)

@noinline function _soft_depth_derivative_overflow()
    throw(OverflowError("soft_render relative depth weight derivative exceeds its scalar range"))
end

@inline function _soft_relative_depth_exp(delta::ForwardDiff.Dual, gamma)
    return _soft_relative_depth_exp_dual(promote(delta, gamma)...)
end

# exp(-delta/gamma) can round to zero before division by gamma (or by a tiny
# coverage denominator) brings an adjoint into range. Combine the factors
# in log space before rounding the signed result to the scalar type.
function _soft_decay_term(delta::T, gamma::T, factors::Tuple, power::Int,
                          divisor::Real=one(T)) where {T<:AbstractFloat}
    W = T <: Base.IEEEFloat ? Float64 : T
    scaled = W(delta) / W(gamma)
    isfinite(scaled) || return zero(T)
    log_value = fma(-W(power), log(W(gamma)), -scaled) - log(W(divisor))
    negative = false
    for factor in factors
        iszero(factor) && return zero(T)
        log_value += log(abs(W(factor)))
        negative = xor(negative, signbit(factor))
    end
    magnitude = T(exp(log_value))
    return negative ? -magnitude : magnitude
end

# Differentiate a product times exp(-delta/gamma) / gamma^power. Keeping
# the raw delta and gamma as separate arguments avoids forming an
# infinite delta/gamma partial when its attenuated contribution is finite.
function _soft_decay_term(delta::ForwardDiff.Dual{Tag,V,N},
        gamma::ForwardDiff.Dual{Tag,V,N}, factors::NTuple{K,ForwardDiff.Dual{Tag,V,N}},
        power::Int, divisor::Real=one(_primal_value(gamma))) where {Tag,V,N,K}
    dv, gv = ForwardDiff.value(delta), ForwardDiff.value(gamma)
    values = map(ForwardDiff.value, factors)
    dp, gp = ForwardDiff.partials(delta), ForwardDiff.partials(gamma)
    factor_partials = map(ForwardDiff.partials, factors)
    value = _soft_decay_term(dv, gv, values, power, divisor)
    parts = ntuple(Val(N)) do i
        depth_part = _soft_decay_term(dv, gv, (values..., dp[i]), power + 1, divisor)
        temp_phase = _soft_decay_term(dv, gv, (values..., dv, gp[i]), power + 2, divisor)
        part = temp_phase - depth_part
        if !iszero(power)
            temp_scale = _soft_decay_term(dv, gv, (values..., gp[i]), power + 1, divisor)
            part -= power * temp_scale
        end
        for k in 1:K
            fs = Base.setindex(values, factor_partials[k][i], k)
            part += _soft_decay_term(dv, gv, fs, power, divisor)
        end
        part
    end
    return ForwardDiff.Dual{Tag}(value, parts)
end

@inline function _soft_relative_depth_exp_dual(
        delta::ForwardDiff.Dual{Tag,V,N}, gamma::ForwardDiff.Dual{Tag,V,N}) where {Tag,V,N}
    dv, gv = ForwardDiff.value(delta), ForwardDiff.value(gamma)
    scaled = _soft_depth_divide(dv, gv)
    isfinite(_primal_value(scaled)) || return zero(delta)
    weight = _soft_relative_depth_exp(dv, gv)
    dp, gp = ForwardDiff.partials(delta), ForwardDiff.partials(gamma)
    if _soft_depth_weight_is_tiny(_primal_value(weight))
        parts = ntuple(Val(N)) do i
            part = _soft_decay_term(dv, gv, (dv, gp[i]), 2) -
                   _soft_decay_term(dv, gv, (dp[i],), 1)
            _soft_depth_finite(part) || _soft_depth_derivative_overflow()
            part
        end
        return ForwardDiff.Dual{Tag}(weight, parts)
    end
    parts = ntuple(Val(N)) do i
        numerator = scaled * gp[i] - dp[i]
        quotient = _soft_depth_divide(numerator, gv)
        # Scale the denominator when the full quotient would overflow before
        # multiplication by the depth weight attenuates it.
        part = _soft_depth_finite(quotient) ? quotient * weight :
               _soft_depth_divide(numerator, _soft_depth_divide(gv, weight))
        _soft_depth_finite(part) || _soft_depth_derivative_overflow()
        return part
    end
    return ForwardDiff.Dual{Tag}(weight, parts)
end

@inline _soft_zero_tangent(x) = iszero(x)
@inline _soft_zero_tangent(x::ForwardDiff.Dual) =
    _soft_zero_tangent(ForwardDiff.value(x)) && all(_soft_zero_tangent, ForwardDiff.partials(x))

@inline function _soft_average_with_leading_tail(color, tail_color, tail_weight, next_weight)
    return Color3(
        color.r + _soft_depth_divide(tail_color.r - color.r * tail_weight, next_weight),
        color.g + _soft_depth_divide(tail_color.g - color.g * tail_weight, next_weight),
        color.b + _soft_depth_divide(tail_color.b - color.b * tail_weight, next_weight),
    )
end

@inline _soft_screen_depth(a, b, c) = _mean3_scaled(a, b, c)

# The depth is a linear mean. Transpose that mean through nested Dual values
# and partials instead of differentiating the primal's rescaling operations.
@inline function _soft_screen_depth(a::ForwardDiff.Dual{Tag,V,N},
                                    b::ForwardDiff.Dual{Tag,V,N},
                                    c::ForwardDiff.Dual{Tag,V,N}) where {Tag,V,N}
    value = _soft_screen_depth(ForwardDiff.value(a), ForwardDiff.value(b), ForwardDiff.value(c))
    ap, bp, cp = ForwardDiff.partials(a), ForwardDiff.partials(b), ForwardDiff.partials(c)
    parts = ntuple(i -> _soft_screen_depth(ap[i], bp[i], cp[i]), Val(N))
    return ForwardDiff.Dual{Tag}(value, parts)
end

@inline _soft_pixel_center(::Type{T}, index::Int) where {T} = T(index) - T(0.5)

function SoftRasterizerConfig(; sigma=1.0, gamma=1.0,
                               bg_color=Color3(0.0, 0.0, 0.0),
                               eps=1e-8)
    _soft_positive_finite(sigma, "SoftRasterizerConfig sigma")
    _soft_positive_finite(gamma, "SoftRasterizerConfig gamma")
    _soft_positive_finite(eps, "SoftRasterizerConfig eps")
    _soft_finite_color(bg_color, "SoftRasterizerConfig bg_color")
    T = promote_type(typeof(sigma), typeof(gamma), typeof(bg_color.r), typeof(eps))
    sigma_t = _soft_positive_finite(T(sigma), "SoftRasterizerConfig sigma")
    gamma_t = _soft_positive_finite(T(gamma), "SoftRasterizerConfig gamma")
    eps_t = _soft_positive_finite(T(eps), "SoftRasterizerConfig eps")
    bg_t = _soft_finite_color(
        Color3(T(bg_color.r), T(bg_color.g), T(bg_color.b)),
        "SoftRasterizerConfig bg_color")
    SoftRasterizerConfig{T}(sigma_t, gamma_t, bg_t, eps_t)
end

struct _SoftScreenTriangle{T}
    s1::Vec3{T}
    s2::Vec3{T}
    s3::Vec3{T}
    color::Color3{T}
    depth::T       # mean NDC depth of the three vertices
    logit::T       # depth softmax logit -depth/γ (depth in the relative form)
    min_x::Int
    max_x::Int
    min_y::Int
    max_y::Int
    area::T
    valid::Bool
end

"""Reusable scratch/output buffers for repeated `soft_render` calls with element type `T`.

When passed as `workspace`, the returned image array is owned by the workspace
and is overwritten by the next render that reuses the same dimensions.
"""
mutable struct SoftRenderWorkspace{T<:Real}
    screen_tris::Vector{_SoftScreenTriangle{T}}
    tile_counts::Vector{Int}
    tile_offsets::Vector{Int}
    tile_faces::Vector{Int}
    tile_cursor::Vector{Int}
    image::Array{T,3}
end

SoftRenderWorkspace{T}() where {T<:Real} =
    SoftRenderWorkspace{T}(_SoftScreenTriangle{T}[], Int[], Int[], Int[], Int[],
                           Array{T,3}(undef, 0, 0, 0))
SoftRenderWorkspace{T}(screen_tris::Vector{_SoftScreenTriangle{T}},
                       tile_counts::Vector{Int}, tile_offsets::Vector{Int},
                       tile_faces::Vector{Int}, tile_cursor::Vector{Int}) where {T<:Real} =
    SoftRenderWorkspace{T}(screen_tris, tile_counts, tile_offsets, tile_faces,
                           tile_cursor, Array{T,3}(undef, 0, 0, 0))
SoftRenderWorkspace() = SoftRenderWorkspace{Float64}()

"""Reusable scene-extraction and soft-rasterizer buffers for `soft_render_scene`.

The returned image follows the same reuse rules as `SoftRenderWorkspace`.
"""
mutable struct SoftRenderSceneWorkspace
    vertices::Vector{Vec3{Float64}}
    faces::Vector{NTuple{3,Int}}
    colors::Vector{Color3{Float64}}
    face_colors::Vector{Color3{Float64}}
    soft::SoftRenderWorkspace{Float64}
    meshes::Vector{Mesh}
    lights::Vector{SceneLight}
    morph_meshes::Vector{Mesh}
    morph_positions::Vector{Vec3{Float64}}
    skinned::Vector{SkinnedMesh}
    skinned_meshes::Vector{Mesh}
    skinning_matrices::Vector{Mat4{Float64}}
    instanced::Vector{InstancedMesh}
    instanced_materials::Vector{_InstancedMaterialState}
    mesh_worlds::Vector{Mat4{Float64}}
    instanced_worlds::Vector{Mat4{Float64}}
end

SoftRenderSceneWorkspace(vertices, faces, colors, face_colors, soft, meshes, lights,
                         morph_meshes, morph_positions, skinned, skinned_meshes,
                         skinning_matrices, instanced, instanced_materials) =
    SoftRenderSceneWorkspace(vertices, faces, colors, face_colors, soft, meshes, lights,
                             morph_meshes, morph_positions, skinned, skinned_meshes,
                             skinning_matrices, instanced, instanced_materials,
                             Mat4{Float64}[], Mat4{Float64}[])

SoftRenderSceneWorkspace(vertices, faces, colors, face_colors, soft, meshes, lights) =
    SoftRenderSceneWorkspace(vertices, faces, colors, face_colors, soft, meshes, lights,
                             Mesh[], Vec3{Float64}[], SkinnedMesh[], Mesh[],
                             Mat4{Float64}[], InstancedMesh[], _InstancedMaterialState[])

SoftRenderSceneWorkspace(vertices, faces, colors, face_colors, soft) =
    SoftRenderSceneWorkspace(vertices, faces, colors, face_colors, soft,
                             Mesh[], SceneLight[])

SoftRenderSceneWorkspace() =
    SoftRenderSceneWorkspace(Vec3{Float64}[], NTuple{3,Int}[],
                             Color3{Float64}[], Color3{Float64}[],
                             SoftRenderWorkspace{Float64}())

function _soft_checked_workspace(workspace, ::Type{T}) where {T}
    workspace === nothing && return nothing
    workspace isa SoftRenderWorkspace{T} ||
        throw(ArgumentError("soft_render workspace element type must be $T; got $(typeof(workspace))"))
    return workspace
end

function _soft_screen_triangle_buffer!(workspace::SoftRenderWorkspace{T},
                                       n::Int) where {T}
    length(workspace.screen_tris) < n && resize!(workspace.screen_tris, n)
    return workspace.screen_tris
end

function _soft_int_buffer!(buf::Vector{Int}, n::Int)
    length(buf) < n && resize!(buf, n)
    return buf
end

function _soft_image_buffer!(workspace::SoftRenderWorkspace{T},
                             H::Int, W::Int) where {T}
    size(workspace.image) == (H, W, 3) ||
        (workspace.image = Array{T,3}(undef, H, W, 3))
    return workspace.image
end

function _soft_resize_buffer!(buf::Vector{T}, n::Int) where {T}
    length(buf) == n || resize!(buf, n)
    return buf
end

"""
Differentiable soft rendering.
Takes explicit arrays rather than scene-graph objects for AD compatibility.

Arguments:
- vertices: Vector{Vec3{T}} — world-space vertex positions
- faces: Vector{NTuple{3,Int}} — triangle face indices (1-based)
- face_colors: Vector{Color3{T}} — one color per face
- view_proj: Mat4{T} — combined view-projection matrix
- width, height: image dimensions
- config: SoftRasterizerConfig

Returns: Array{T, 3} of size (height, width, 3) — RGB image.

Image model: each pixel is a softmax over the faces whose padded bounding box
holds it and a background surface at the far plane `z = 1`. With coverage
`c_i = sigmoid(d_i / sigma)` and mean NDC depth `z_i`, and `z_ref` the depth of
the nearest face with non-zero coverage, face `i` has weight
`c_i * exp(-(z_i - z_ref) / gamma)` and the background
`exp(-(1 - z_ref) / gamma) + eps * S / C`, where `S` is the sum of the face
weights and `C` the sum of the coverages (with one covering face the floor is
`eps`). A pixel no face covers is the background colour. As `sigma` and `gamma`
shrink, a pixel takes the face with the largest `c_i * exp(-z_i / gamma)`: a
nearer face whose coverage at the pixel is `c` wins over a face `dz` farther
that covers it once `c * exp(dz / gamma) > 1`. The image therefore converges to
the hard rasterizer only when `sigma` is small enough that off-face coverage is
negligible against `exp(-dz / gamma)`.

Degenerate triangles: a triangle whose doubled screen area `|A|` is below
`config.eps` (pixel²) has its coverage multiplied by `s(|A| / eps)` with
`s(t) = t^2 (3 - 2t)`, so a collapsing triangle fades out continuously and a
zero-area triangle covers nothing; triangles with `|A| >= eps` are unaffected.

Threading: when Julia runs with several threads, images of at least 4096 pixels
with an isbits scalar type (`Float32`, `Float64`, ForwardDiff duals) are
rendered in parallel column blocks; the reverse-mode (`ADVar`) pixel stage does
the same before recording. Each pixel performs the same operations as in a
serial render, so images and derivatives are bit-identical for any thread count.
The parallel path allocates its task objects (a few kilobytes per call, also
with a workspace); a single-threaded session keeps the allocation-free reuse.
A workspace must not be shared by concurrent calls.

At extreme depth temperatures, forward differentiation evaluates a pixel
with extended-range intermediates if necessary. It raises `OverflowError`
if a resulting pixel derivative exceeds the promoted scalar's range.
"""
function soft_render(vertices::AbstractVector{Vec3{Tv}},
                     faces::Vector{NTuple{3,Int}},
                     face_colors::AbstractVector{Color3{Tc}},
                     view_proj::Mat4,
                     width::Int, height::Int,
                     config::SoftRasterizerConfig = SoftRasterizerConfig()
                     ; workspace=nothing
                     ) where {Tv, Tc}

    # Promote to a common element type so the renderer is differentiable with
    # respect to any subset of {vertices, colors, camera}: e.g. Dual vertices
    # with fixed Float64 colors. The common path (all the same type) hits the
    # `=== T` short-circuits and performs no extra work or allocation.
    T = promote_type(Tv, Tc, eltype(view_proj.e), typeof(config.sigma),
                     typeof(config.gamma), typeof(config.bg_color.r), typeof(config.eps))
    # Inline scalar values can be promoted on access without allocating input
    # copies. Heap-backed scalars retain eager conversion so shared vertices do
    # not repeatedly create BigFloat values or reverse-mode tape nodes.
    verts = if Tv === T
        vertices
    elseif isbitstype(T)
        _promote_vec3_source(vertices, T)
    else
        Vec3{T}[Vec3(T(v.x), T(v.y), T(v.z)) for v in vertices]
    end
    cols = if Tc === T
        face_colors
    elseif isbitstype(T)
        _promote_color_source(face_colors, T)
    else
        Color3{T}[Color3(T(c.r), T(c.g), T(c.b)) for c in face_colors]
    end
    vp = _promote_mat4(view_proj, T)

    # Dividing by a promoted constant Dual forms 0 * Inf partials once its
    # square underflows; keep the configured scalars as the divisors.
    σ = config.sigma
    γ = config.gamma
    bg = Color3(T(config.bg_color.r), T(config.bg_color.g), T(config.bg_color.b))
    eps = T(config.eps)
    workspace = _soft_checked_workspace(workspace, T)

    n_faces = length(faces)
    W, H = width, height
    (W > 0 && H > 0) || throw(ArgumentError("soft_render dimensions must be positive"))
    pixels = _render_checked_mul(W, H, "soft_render pixel count")
    _render_checked_mul(pixels, 3, "soft_render image element count")
    length(face_colors) == n_faces ||
        throw(ArgumentError("soft_render face_colors length must match faces length"))
    _soft_positive_finite(σ, "SoftRasterizerConfig sigma")
    _soft_positive_finite(γ, "SoftRasterizerConfig gamma")
    _soft_positive_finite(eps, "SoftRasterizerConfig eps")
    _soft_finite_color(bg, "SoftRasterizerConfig bg_color")
    γ_value = _primal_value(γ)
    use_relative_depth = _soft_relative_depth_required(γ_value, _primal_value(eps), _primal_value(bg.r))
    n_faces == 0 && return _soft_background_image(T, H, W, bg, workspace)
    n_vertices = length(verts)
    for face in faces
        i1, i2, i3 = face
        (1 <= i1 <= n_vertices && 1 <= i2 <= n_vertices && 1 <= i3 <= n_vertices) ||
            throw(ArgumentError("soft_render face indices must reference vertices"))
    end

    # Precompute screen-space triangles. Allocate for the common unclipped case
    # and grow only when near/far clipping splits a triangle.
    screen_tris = workspace === nothing ?
        Vector{_SoftScreenTriangle{T}}(undef, n_faces) :
        _soft_screen_triangle_buffer!(workspace, n_faces)
    n_screen_tris = 0
    max_screen_tris = _render_checked_mul(
        3, n_faces, "soft_render clipped triangle count")

    TW = T(W)
    TH = T(H)
    # Heap-backed AD scalars record every operation, so their vertices are
    # transformed and projected once instead of once per incident face.
    cache = isbitstype(T) ? nothing : _SoftVertexCache{T}(n_vertices)
    for fi in 1:n_faces
        i1, i2, i3 = faces[fi]
        a = _soft_vertex_clip(cache, verts, vp, i1)
        b = _soft_vertex_clip(cache, verts, vp, i2)
        c = _soft_vertex_clip(cache, verts, vp, i3)
        n_clipped, c1, c2, c3, c4 = _soft_clip_near_triangle(a, b, c, eps)
        n_clipped < 3 && continue
        n_clipped, c1, c2, c3, c4, c5 = _soft_clip_far_polygon(
            n_clipped, c1, c2, c3, c4, eps)
        n_clipped < 3 && continue
        s1 = _soft_vertex_screen(cache, c1, a, i1, b, i2, c, i3, TW, TH)
        s2 = _soft_vertex_screen(cache, c2, a, i1, b, i2, c, i3, TW, TH)
        s3 = _soft_vertex_screen(cache, c3, a, i1, b, i2, c, i3, TW, TH)
        n_screen_tris = _soft_store_screen_triangle!(
            screen_tris, n_screen_tris, max_screen_tris,
            s1, s2, s3, cols[fi], σ, γ, eps, use_relative_depth, W, H)
        if n_clipped >= 4
            s4 = _soft_vertex_screen(cache, c4, a, i1, b, i2, c, i3, TW, TH)
            n_screen_tris = _soft_store_screen_triangle!(
                screen_tris, n_screen_tris, max_screen_tris,
                s1, s3, s4, cols[fi], σ, γ, eps, use_relative_depth, W, H)
        end
        if n_clipped == 5
            s5 = _soft_project_clip_to_screen(c5, TW, TH)
            n_screen_tris = _soft_store_screen_triangle!(
                screen_tris, n_screen_tris, max_screen_tris,
                s1, s4, s5, cols[fi], σ, γ, eps, use_relative_depth, W, H)
        end
    end
    # Heap-backed scalar slots can retain an earlier differentiation graph.
    if workspace !== nothing && !isbitstype(T)
        resize!(screen_tris, n_screen_tris)
    end
    n_screen_tris == 0 && return _soft_background_image(T, H, W, bg, workspace)
    return _soft_render_screen(T, screen_tris, n_screen_tris, W, H,
                               σ, γ, bg, eps, use_relative_depth, workspace)
end

# --------------------------------------------------------------------------
# Spatial acceleration: uniform tile grid.
#
# A face contributes to pixel (px, py) iff
#   tri.min_x <= px <= tri.max_x && tri.min_y <= py <= tri.max_y.
# Each valid face is binned into every tile its bbox overlaps, so the per-pixel
# loop only visits the faces registered to that pixel's tile. A pixel in tile
# (tx, ty) lies inside the tile's pixel span, so any face whose bbox covers
# that pixel also overlaps the tile and is registered to it. The tile list is
# thus a superset of the covering faces in ascending face order; the unchanged
# per-pixel bbox test rejects the extras, so the retained faces and their order
# equal those of an all-faces scan and the floating-point result is unchanged.
# Bounds come from the integer bbox stored with each triangle, so binning adds
# no differentiable path.
# --------------------------------------------------------------------------
const _SOFT_TILE = 16
const _SOFT_DIRECT_SCAN_MAX = 8

@inline _soft_tile_of(p::Int) = (p - 1) ÷ _SOFT_TILE + 1

# Two-pass CSR build: allocation is O(faces + tile-overlap entries) and every
# per-tile list is contiguous and index-ordered. Returns `(offsets, faces,
# tiles_x)`; tile (tx, ty) owns `faces[offsets[t]:offsets[t+1]-1]` with
# t = (ty - 1) * tiles_x + tx.
function _soft_build_tiles(screen_tris::AbstractVector, n_screen_tris::Int,
                           W::Int, H::Int, workspace)
    n_tx = cld(W, _SOFT_TILE)
    n_ty = cld(H, _SOFT_TILE)
    n_tiles = _render_checked_mul(n_tx, n_ty, "soft_render tile count")
    tile_counts = workspace === nothing ? zeros(Int, n_tiles) :
        _soft_int_buffer!(workspace.tile_counts, n_tiles)
    fill!(tile_counts, 0)
    for fi in 1:n_screen_tris
        tri = screen_tris[fi]
        tri.valid || continue
        tx0 = _soft_tile_of(tri.min_x); tx1 = _soft_tile_of(tri.max_x)
        ty0 = _soft_tile_of(tri.min_y); ty1 = _soft_tile_of(tri.max_y)
        for ty in ty0:ty1, tx in tx0:tx1
            tile_counts[(ty - 1) * n_tx + tx] += 1
        end
    end
    tile_offsets = workspace === nothing ? Vector{Int}(undef, n_tiles + 1) :
        _soft_int_buffer!(workspace.tile_offsets, n_tiles + 1)
    tile_offsets[1] = 1
    for t in 1:n_tiles
        tile_offsets[t + 1] = tile_offsets[t] + tile_counts[t]
    end
    n_tile_faces = tile_offsets[n_tiles + 1] - 1
    tile_faces = workspace === nothing ? Vector{Int}(undef, n_tile_faces) :
        _soft_int_buffer!(workspace.tile_faces, n_tile_faces)
    tile_cursor = workspace === nothing ? copy(tile_offsets) :
        _soft_int_buffer!(workspace.tile_cursor, n_tiles + 1)
    copyto!(tile_cursor, 1, tile_offsets, 1, n_tiles + 1)
    for fi in 1:n_screen_tris
        tri = screen_tris[fi]
        tri.valid || continue
        tx0 = _soft_tile_of(tri.min_x); tx1 = _soft_tile_of(tri.max_x)
        ty0 = _soft_tile_of(tri.min_y); ty1 = _soft_tile_of(tri.max_y)
        for ty in ty0:ty1, tx in tx0:tx1
            t = (ty - 1) * n_tx + tx
            tile_faces[tile_cursor[t]] = fi
            tile_cursor[t] += 1
        end
    end
    return tile_offsets, tile_faces, n_tx
end

# Candidate faces of pixel (px, py): the tile list, or every face for tiny
# face sets that skip the spatial index.
@inline function _soft_pixel_face_range(tiles, n_screen_tris::Int, px::Int, py::Int)
    tiles === nothing && return 1, n_screen_tris
    tile_offsets, _, n_tx = tiles
    t = (_soft_tile_of(py) - 1) * n_tx + _soft_tile_of(px)
    return tile_offsets[t], tile_offsets[t + 1] - 1
end

@inline _soft_pixel_face(tiles, k::Int) = tiles === nothing ? k : tiles[2][k]

@inline _soft_covers(tri, px::Int, py::Int) =
    tri.valid && tri.min_x <= px <= tri.max_x && tri.min_y <= py <= tri.max_y

@inline function _soft_weighted_lerp(interpolate, a, b, wa, wb, total)
    # Start at the heavier colour and compute the smaller share directly.
    # The larger share can round to one and erase a representable contribution.
    from, to, smaller_weight = if _primal_value(wb) > _primal_value(wa)
        (b, a, wa)
    else
        (a, b, wb)
    end
    return interpolate(from, to, smaller_weight / total)
end

@inline _soft_equal_color_channels(a, b) =
    (_primal_value(a.r) == _primal_value(b.r),
     _primal_value(a.g) == _primal_value(b.g),
     _primal_value(a.b) == _primal_value(b.b))

@inline _soft_varying_color_channels(screen_tris, count, bg) = (false, false, false)

function _soft_varying_color_channels(screen_tris, count, bg::Color3{<:ForwardDiff.Dual})
    background = _soft_primal_color(bg)
    red = green = blue = false
    @inbounds for i in 1:count
        tri = screen_tris[i]
        tri.valid || continue
        red = red || _primal_value(tri.color.r) != background.r
        green = green || _primal_value(tri.color.g) != background.g
        blue = blue || _primal_value(tri.color.b) != background.b
        red && green && blue && break
    end
    return red, green, blue
end

@inline function _soft_scaled_contrast(a, b, share)
    # Opposite HDR endpoints can overflow on subtraction before weighting.
    if signbit(_primal_value(a)) != signbit(_primal_value(b))
        return a * share - b * share
    end
    return (a - b) * share
end

@inline function _soft_centered_contribution(a, b, share, channels)
    return Color3(channels[1] ? _soft_scaled_contrast(a.r, b.r, share) : zero(a.r),
                  channels[2] ? _soft_scaled_contrast(a.g, b.g, share) : zero(a.g),
                  channels[3] ? _soft_scaled_contrast(a.b, b.b, share) : zero(a.b))
end

@inline _soft_restore_color_primal(original, corrected) = original

@inline function _soft_restore_color_primal(original, corrected::ForwardDiff.Dual{Tag}) where {Tag}
    value = _soft_restore_color_primal(_primal_value(original), ForwardDiff.value(corrected))
    return ForwardDiff.Dual{Tag}(value, ForwardDiff.partials(corrected))
end

@inline _soft_primal_color(c) =
    Color3(_primal_value(c.r), _primal_value(c.g), _primal_value(c.b))

@inline _soft_restore_rgb_primal(original, corrected) =
    Color3(_soft_restore_color_primal(original.r, corrected.r),
           _soft_restore_color_primal(original.g, corrected.g),
           _soft_restore_color_primal(original.b, corrected.b))

struct _SoftCenteredFaces{T}
    background::Color3{T}
    total::T
    channels::NTuple{3,Bool}
end

# SoftRas aggregation for one pixel. The foreground face weights and a
# background weight (a virtual surface at the far plane z=+1, hence exponent
# -1/γ) form a softmax over {faces, background}, stabilized by the maximum
# logit `m`. An uncovered pixel reduces exactly to the background.
#
# Background floor. With c_i the (faded) coverage and d_i = exp(logit_i - m)
# the depth weight of each contributing face, S = Σ c_i d_i and C = Σ c_i, the
# background weight is w_bg = d_bg + eps * S / C. When d_bg underflows, the
# background fraction is eps / (C + eps): it depends on the total coverage
# only, not on which face sets m, so a face whose coverage is tiny cannot push
# a face that fully covers the pixel below the floor, while a pixel that no
# face really covers (C << eps) still resolves to the background. In absolute
# terms the floor is eps Σ c_i exp(logit_i) / C, smooth in every c_i and
# logit_i, also where a new face's coverage leaves zero and it takes over the
# reference. With one face of non-zero coverage, which is then the reference
# (d = 1), S / C is identically 1 and the floor is eps, as it always was.
#
# Limits. As σ, γ -> 0 the softmax picks, among the faces with non-zero
# coverage, the one maximising c_i exp(logit_i): a nearer face whose
# coverage at the pixel is c wins over a covering face dz farther once
# c exp(dz/γ) > 1. Convergence to the hard rasterizer therefore needs σ small
# enough that off-face coverage is negligible against exp(-dz/γ).
#
# At small depth temperatures, pass 1 tracks the minimum depth instead and
# pass 2 exponentiates the relative depth deltas. Both forms include the
# z=+1 background. The relative form keeps the decay and derivative scaling
# together when intermediate weights or absolute logits exceed the scalar range.
#
# The reference m belongs to the faces that contribute. A candidate whose
# coverage at the pixel is exactly zero (its bounding box, padded by the
# coverage margin, holds the pixel but the sigmoid underflowed) adds nothing to
# the sums, yet as the reference it would scale the eps floor by exp(m - m'):
# a farther covering face's relative weight exp(-dz/γ) then falls below eps
# and the covered pixel turns into the background as γ -> 0. Pass 1 needs no
# distances, so it takes m over all candidates; pass 2 also finds the
# reference over the faces with non-zero coverage (first maximum in face
# order, as in pass 1). When that is a different face (the pass-1 owner has
# zero coverage), pass 3 accumulates again against it and leaves out the
# zero-coverage faces, which is the result of never listing them. Pixels whose
# pass-1 owner has non-zero coverage take only passes 1 and 2, unchanged.
@inline function _soft_pixel_color(screen_tris, tiles, n_screen_tris::Int,
                                   px::Int, py::Int, cx, cy, σ, γ, bg, eps,
                                   use_relative_depth::Bool, background_logit,
                                   zero_weight, zero_color, varying_channels=(true, true, true))
    face_lo, face_hi = _soft_pixel_face_range(tiles, n_screen_tris, px, py)
    m = background_logit
    owner = 0
    any_face = false
    for k in face_lo:face_hi
        fi = _soft_pixel_face(tiles, k)
        tri = screen_tris[fi]
        _soft_covers(tri, px, py) || continue
        if use_relative_depth
            _primal_value(tri.depth) < _primal_value(m) && (m = tri.depth; owner = fi)
        else
            tri.logit > m && (m = tri.logit; owner = fi)
        end
        any_face = true
    end

    any_face || return bg
    total_weight, coverage_sum, average_color, covering, reference, reference_owner =
        _soft_accumulate_faces(screen_tris, tiles, face_lo, face_hi, px, py,
            cx, cy, σ, γ, eps, use_relative_depth, m, background_logit,
            false, zero_weight, zero_color)
    skip_uncovered = covering > 0 && reference_owner != owner
    if skip_uncovered
        m = reference
        total_weight, coverage_sum, average_color, _, _, _ =
            _soft_accumulate_faces(screen_tris, tiles, face_lo, face_hi,
                px, py, cx, cy, σ, γ, eps, use_relative_depth, m,
                background_logit, true, zero_weight, zero_color)
    end
    # The reference face has depth weight 1, so S > 0 whenever C > 0.
    iszero(_primal_value(total_weight)) && return bg
    if _soft_needs_effective_weights(_primal_value(total_weight))
        return _soft_effective_pixel_color(screen_tris, tiles, face_lo, face_hi,
            px, py, cx, cy, σ, γ, bg, eps, use_relative_depth, m, background_logit,
            zero_weight, zero_color)
    end

    # With one covering face, the reference, S / C is identically 1 (value and
    # derivatives), so the floor is eps itself.
    physical_bg = use_relative_depth ?
        _soft_relative_depth_weight(m, one(m), γ) :
        exp(background_logit - m)
    floor_only = covering > 1 && _soft_zero_tangent(physical_bg)
    surface, background, floor = if floor_only
        # With no physical background contribution, the common S/C cancels
        # from both weights. Cancel it before differentiation as well.
        (coverage_sum, eps, eps)
    else
        floor_weight = covering > 1 ? eps * (total_weight / coverage_sum) : eps
        (total_weight, physical_bg + floor_weight, floor_weight)
    end
    denom = surface + background
    pixel = _soft_weighted_lerp(_stable_color_lerp, average_color, bg, surface, background, denom)
    background_absorbed = physical_bg isa ForwardDiff.Dual && covering > 1 && !floor_only &&
                          _primal_value(background) == _primal_value(floor)
    channels = if physical_bg isa ForwardDiff.Dual && covering > 1
        (varying_channels[1] && _primal_value(average_color.r) == _primal_value(bg.r),
         varying_channels[2] && _primal_value(average_color.g) == _primal_value(bg.g),
         varying_channels[3] && _primal_value(average_color.b) == _primal_value(bg.b))
    else
        (false, false, false)
    end
    if background_absorbed || any(channels)
        surface_is_heavier = _primal_value(surface) >= _primal_value(background)
        if background_absorbed
            share = _soft_absorbed_background_share(physical_bg, denom, coverage_sum, eps, surface_is_heavier)
            corrected = surface_is_heavier ? _stable_color_lerp(average_color, bg, share) :
                _stable_color_lerp(bg, average_color, share)
            pixel = _soft_restore_rgb_primal(pixel, corrected)
        else
            share = _soft_depth_divide(surface_is_heavier ? background : surface, denom)
        end
        if any(channels) && !_soft_zero_tangent(share - _primal_value(share))
            centered = _SoftCenteredFaces(_soft_primal_color(bg), _primal_value(total_weight), channels)
            return _soft_replay_centered_pixel(pixel, average_color, bg,
                share, surface_is_heavier, centered,
                screen_tris, tiles, face_lo, face_hi, px, py, cx, cy, σ, γ,
                eps, use_relative_depth, m, background_logit, skip_uncovered,
                zero_weight, zero_color)
        end
    end
    return pixel
end

@noinline function _soft_absorbed_background_share(physical, denom, coverage, eps, surface_is_heavier)
    # Mix the faces with the floor on the common coverage scale, then
    # account for the separate physical background fraction B / denom.
    # Keeping those shares separate retains the small depth tangents of B.
    floor_denom = coverage + eps
    floor_surface = _soft_depth_divide(coverage, floor_denom)
    physical_share = _soft_depth_divide(physical, denom)
    if surface_is_heavier
        floor_background = _soft_depth_divide(eps, floor_denom)
        return floor_background + physical_share * floor_surface
    end
    return (one(physical_share) - physical_share) * floor_surface
end

@inline function _soft_replay_centered_channel(pixel, average, bg, offset, base, signed_share)
    contrast = _soft_restore_color_primal(offset, average - bg)
    return _soft_restore_color_primal(pixel, base + signed_share * contrast)
end

@noinline function _soft_replay_centered_pixel(pixel, average, bg, share, surface_is_heavier,
        centered,
        screen_tris, tiles, face_lo, face_hi, px, py, cx, cy, σ, γ, eps,
        use_relative_depth, m, background_logit, skip_uncovered, zero_weight, zero_color)
    offset, separated = _soft_accumulate_faces(screen_tris, tiles, face_lo, face_hi,
        px, py, cx, cy, σ, γ, eps, use_relative_depth, m, background_logit,
        skip_uncovered, zero_weight, zero_color, centered)
    separated || return pixel
    channels = centered.channels
    base = surface_is_heavier ? average : bg
    signed_share = surface_is_heavier ? -share : share
    # Retain the original contrast tangents and restore its lost value.
    # Using the smaller share keeps the derivative of either colour endpoint.
    return Color3(
        channels[1] ? _soft_replay_centered_channel(pixel.r, average.r, bg.r, offset.r, base.r, signed_share) : pixel.r,
        channels[2] ? _soft_replay_centered_channel(pixel.g, average.g, bg.g, offset.g, base.g, signed_share) : pixel.g,
        channels[3] ? _soft_replay_centered_channel(pixel.b, average.b, bg.b, offset.b, base.b, signed_share) : pixel.b,
    )
end

@inline function _soft_face_distance(tri::_SoftScreenTriangle, cx, cy)
    return _signed_distance_to_triangle_area(cx, cy,
        tri.s1.x, tri.s1.y, tri.s2.x, tri.s2.y, tri.s3.x, tri.s3.y, tri.area)
end

@inline function _soft_sigmoid_coverage(x, area, eps)
    coverage = sigmoid_approx(x)
    return _soft_is_faded(area, eps) ? coverage * _soft_degenerate_fade(area, eps) : coverage
end

@inline _soft_face_coverage(tri::_SoftScreenTriangle, cx, cy, σ, eps) =
    _soft_sigmoid_coverage(_soft_depth_divide(_soft_face_distance(tri, cx, cy), σ), tri.area, eps)

# A depth-only reference can leave every product cᵢ*dᵢ too small to
# represent accurately. Recompute such pixels with an effective-weight
# reference; normal sums stay on the direct accumulation path.
@inline _soft_needs_effective_weights(value) = false
@inline _soft_needs_effective_weights(value::Base.IEEEFloat) = issubnormal(value)

@inline _soft_effective_log(value) = log(value)

@inline function _soft_effective_log(value::ForwardDiff.Dual{Tag,V,N}) where {Tag,V,N}
    scalar = ForwardDiff.value(value)
    parts = ForwardDiff.partials(value)
    slopes = ntuple(i -> _soft_depth_divide(parts[i], scalar), Val(N))
    return ForwardDiff.Dual{Tag}(_soft_effective_log(scalar), slopes)
end

@inline function _soft_log_coverage(x, area, eps)
    log_sigmoid = _primal_value(x) < 0 ? x - log1p(exp(x)) : -log1p(exp(-x))
    _soft_is_faded(area, eps) || return log_sigmoid
    t = _soft_depth_divide(abs(area), eps)
    return log_sigmoid + 2 * _soft_effective_log(t) + log(3 - 2t)
end

@inline function _soft_effective_log_coverage(tri::_SoftScreenTriangle, cx, cy, σ, eps)
    x = _soft_depth_divide(_soft_face_distance(tri, cx, cy), σ)
    coverage = _soft_sigmoid_coverage(x, tri.area, eps)
    # Keep the direct renderer's activity convention. A coverage rounded
    # to zero cannot become the depth reference in the effective path.
    iszero(_primal_value(coverage)) && return nothing
    return _soft_log_coverage(x, tri.area, eps)
end

@inline _soft_effective_delta(tri, reference, use_relative::Bool) =
    use_relative ? tri.depth - reference : reference - tri.logit

@inline _soft_effective_background_delta(reference, background_logit, use_relative::Bool) =
    use_relative ? one(reference) - reference : reference - background_logit

# Split the offset into three exponential factors so none can overflow or
# underflow on its own. Applying the remaining offset to a value of the
# original type keeps its partials available to the shared decay rule.
function _soft_shifted_decay_term(delta, gamma, log_offset, factors::Tuple, power::Int)
    third = _primal_value(log_offset) / 3
    factor = oftype(delta, exp(third))
    remainder = exp(log_offset - 2third)
    return _soft_decay_term(delta, gamma, (factors..., factor, factor, remainder), power)
end

@inline function _soft_effective_weight(delta, gamma, log_offset)
    return _soft_effective_weight_promoted(promote(delta, gamma, log_offset)...)
end

@inline function _soft_effective_weight_promoted(delta, gamma, log_offset)
    return exp(log_offset - delta / gamma)
end

function _soft_effective_weight_promoted(delta::ForwardDiff.Dual{Tag,V,N},
        gamma::ForwardDiff.Dual{Tag,V,N}, offset::ForwardDiff.Dual{Tag,V,N}) where {Tag,V,N}
    dv, gv, ov = ForwardDiff.value(delta), ForwardDiff.value(gamma), ForwardDiff.value(offset)
    gap = _soft_depth_divide(dv, gv)
    isfinite(_primal_value(gap)) || return zero(delta)
    weight = _soft_effective_weight_promoted(dv, gv, ov)
    dp, gp, op = ForwardDiff.partials(delta), ForwardDiff.partials(gamma), ForwardDiff.partials(offset)
    parts = ntuple(Val(N)) do i
        part = _soft_shifted_decay_term(dv, gv, ov, (dv, gp[i]), 2) -
               _soft_shifted_decay_term(dv, gv, ov, (dp[i],), 1) +
               _soft_shifted_decay_term(dv, gv, ov, (op[i],), 0)
        _soft_depth_finite(part) || _soft_depth_derivative_overflow()
        part
    end
    return ForwardDiff.Dual{Tag}(weight, parts)
end

# Lifting the whole mixture by a common log scale preserves both background
# terms. In particular the one-face eps is in the original depth-relative
# units, and for several faces the ratio S/C uses their unshifted sums.
@inline function _soft_effective_mix(log_s, log_c, background_delta, gamma, eps,
                                     covering::Int)
    log_b = -_primal_value(background_delta) / _primal_value(gamma)
    log_eps = _soft_effective_log(eps)
    log_floor = covering > 1 ? log_eps + (log_s - log_c) : log_eps
    reference = max(_primal_value(log_s), log_b, _primal_value(log_floor))
    surfaces = exp(log_s - reference)
    physical = _soft_effective_weight(background_delta, gamma, -reference)
    floor = exp(log_floor - reference)
    background = physical + floor
    denominator = surfaces + background
    return (surface=surfaces / denominator, background=background / denominator,
            physical=physical / denominator, floor=floor / denominator,
            log_denominator=reference + log(denominator))
end

@noinline function _soft_effective_pixel_color(screen_tris, tiles, face_lo, face_hi,
        px, py, cx, cy, σ, γ, bg, eps, use_relative, m, background_logit,
        zero_weight, zero_color)
    gamma = use_relative ? γ : one(_primal_value(γ))
    gamma_value = _primal_value(gamma)
    face_ref = coverage_ref = oftype(gamma_value, -Inf)
    covering = 0
    for k in face_lo:face_hi
        tri = screen_tris[_soft_pixel_face(tiles, k)]
        _soft_covers(tri, px, py) || continue
        coverage_log = _soft_effective_log_coverage(tri, cx, cy, σ, eps)
        coverage_log === nothing && continue
        log_c = _primal_value(coverage_log)
        delta = _primal_value(_soft_effective_delta(tri, m, use_relative))
        face_ref = max(face_ref, log_c - delta / gamma_value)
        coverage_ref = max(coverage_ref, log_c)
        covering += 1
    end
    isfinite(face_ref) || return bg

    total = coverage_sum = zero_weight
    average = leading_color = zero_color
    for k in face_lo:face_hi
        tri = screen_tris[_soft_pixel_face(tiles, k)]
        _soft_covers(tri, px, py) || continue
        coverage_log = _soft_effective_log_coverage(tri, cx, cy, σ, eps)
        coverage_log === nothing && continue
        delta = _soft_effective_delta(tri, m, use_relative)
        weight = _soft_effective_weight(delta, gamma, coverage_log - face_ref)
        next_total = total + weight
        if iszero(_primal_value(total))
            if iszero(_primal_value(next_total))
                leading_color += tri.color * weight
            else
                average = _soft_average_with_leading_tail(tri.color, leading_color, total, next_total)
            end
        else
            # Interpolate from the heavier side so the lighter contribution
            # survives when the complementary ratio rounds to exactly one.
            average = _primal_value(total) >= _primal_value(weight) ?
                _stable_color_lerp(average, tri.color, weight / next_total) :
                _stable_color_lerp(tri.color, average, total / next_total)
        end
        total = next_total
        coverage_sum += exp(coverage_log - coverage_ref)
    end
    mix = _soft_effective_mix(face_ref + log(total), coverage_ref + log(coverage_sum),
        _soft_effective_background_delta(m, background_logit, use_relative),
        gamma, eps, covering)
    return _primal_value(mix.surface) >= _primal_value(mix.background) ?
        _stable_color_lerp(average, bg, mix.background) :
        _stable_color_lerp(bg, average, mix.surface)
end

# Pass 2 (and pass 3) of `_soft_pixel_color`: the coverage- and depth-weighted
# colour sum against the reference `m` with its total weight S and total
# coverage C. Also returns the number of candidates with non-zero coverage
# and the reference (value and face index, 0 for the background) over them.
# Coverage tests use primal values, so AD scalars take the branches of the
# Float64 renderer; a zero primal coverage also has zero partials (the sigmoid
# derivative underflows with it).
@inline function _soft_accumulate_faces(screen_tris, tiles, face_lo::Int,
                                        face_hi::Int, px::Int, py::Int, cx, cy,
                                        σ, γ, eps, use_relative_depth::Bool, m,
                                        background_logit, skip_uncovered::Bool,
                                        zero_weight, zero_color, centered=nothing)
    total_weight = zero_weight
    minimum_weight = _primal_value(zero_weight)
    coverage_sum = zero_weight
    average_color = centered === nothing ? zero_color : _soft_primal_color(zero_color)
    tail_color = zero_color
    leading_tail = false
    covering = 0
    reference = background_logit
    reference_owner = 0
    for k in face_lo:face_hi
        fi = _soft_pixel_face(tiles, k)
        tri = screen_tris[fi]
        _soft_covers(tri, px, py) || continue
        coverage = _soft_face_coverage(tri, cx, cy, σ, eps)
        if iszero(_primal_value(coverage))
            # Against a reference below its logit the depth weight of a
            # skipped face may overflow. A zero-coverage term with zero
            # tangents has no effect even when its depth derivative would
            # exceed the scalar range by itself.
            (skip_uncovered || (use_relative_depth && _soft_zero_tangent(coverage))) && continue
        else
            covering += 1
            if use_relative_depth
                _primal_value(tri.depth) < _primal_value(reference) &&
                    (reference = tri.depth; reference_owner = fi)
            else
                tri.logit > reference && (reference = tri.logit; reference_owner = fi)
            end
        end
        depth_weight = use_relative_depth ?
            _soft_relative_depth_weight(m, tri.depth, γ) :
            exp(tri.logit - m)
        w = coverage * depth_weight
        next_weight = total_weight + w
        if centered !== nothing
            weight = _primal_value(w)
            fraction = weight / centered.total
            average_color += _soft_centered_contribution(_soft_primal_color(tri.color), centered.background,
                                                         fraction, centered.channels)
            if weight > zero(weight) && (iszero(minimum_weight) || weight < minimum_weight)
                minimum_weight = weight
            end
        elseif iszero(_primal_value(total_weight))
            average_color = tri.color
            if use_relative_depth && w isa ForwardDiff.Dual
                # Weights can have zero value and nonzero depth partials.
                # Hold their weighted colours until a face supplies the first
                # positive denominator for the running average.
                if iszero(_primal_value(next_weight))
                    if !_soft_zero_tangent(w)
                        leading_tail = true
                        tail_color += tri.color * w
                    end
                elseif leading_tail
                    average_color = _soft_average_with_leading_tail(
                        tri.color, tail_color, total_weight, next_weight)
                end
            end
        else
            average_color = _soft_weighted_lerp(_stable_color_lerp, average_color,
                                               tri.color, total_weight, w, next_weight)
        end
        total_weight = next_weight
        coverage_sum += coverage
    end
    if centered !== nothing
        separated = !iszero(minimum_weight) && centered.total + minimum_weight == centered.total
        return average_color, separated
    end
    return total_weight, coverage_sum, average_color, covering, reference, reference_owner
end

# Image model at degeneracy. A triangle whose doubled screen area |A| is below
# the configured `eps` (pixel^2) has its coverage multiplied by the smoothstep
# s(t) = t^2 (3 - 2t), t = |A| / eps, which is 1 with zero slope at |A| = eps
# and 0 with zero slope at A = 0. A collapsing triangle therefore fades out
# continuously (C1) instead of switching from a half-covered sliver to
# nothing; triangles with |A| >= eps are unchanged. The test uses primal values
# so AD scalars take the same branch.
@inline _soft_is_faded(area, eps) =
    abs(_primal_value(area)) < _primal_value(eps)

@inline function _soft_degenerate_fade(area, eps)
    t = abs(area) / eps
    return t * t * (3 - 2t)
end

# Per-vertex clip and screen positions, filled on first use.
struct _SoftVertexCache{T}
    clip::Vector{Vec4{T}}
    screen::Vector{Vec3{T}}
    has_clip::Vector{Bool}
    has_screen::Vector{Bool}
end

_SoftVertexCache{T}(n::Int) where {T} =
    _SoftVertexCache{T}(Vector{Vec4{T}}(undef, n), Vector{Vec3{T}}(undef, n),
                        fill(false, n), fill(false, n))

@inline function _soft_vertex_clip(::Nothing, verts, vp, index::Int)
    v = verts[index]
    return mat4_transform_vec4(vp, Vec4(v.x, v.y, v.z, one(v.x)))
end

@inline function _soft_vertex_clip(cache::_SoftVertexCache, verts, vp, index::Int)
    if !cache.has_clip[index]
        cache.clip[index] = _soft_vertex_clip(nothing, verts, vp, index)
        cache.has_clip[index] = true
    end
    return cache.clip[index]
end

@inline _soft_vertex_screen(::Nothing, clip, a, ia, b, ib, c, ic, W, H) =
    _soft_project_clip_to_screen(clip, W, H)

# A clipped polygon vertex that is one of the face's own vertices (`===`
# identity, so interpolated vertices never match) reuses its cached projection.
@inline function _soft_vertex_screen(cache::_SoftVertexCache, clip,
                                     a, ia::Int, b, ib::Int, c, ic::Int, W, H)
    index = clip === a ? ia : clip === b ? ib : clip === c ? ic : 0
    index == 0 && return _soft_project_clip_to_screen(clip, W, H)
    if !cache.has_screen[index]
        cache.screen[index] = _soft_project_clip_to_screen(clip, W, H)
        cache.has_screen[index] = true
    end
    return cache.screen[index]
end

@inline _soft_logit_bounded(value) = isfinite(value)
@inline _soft_logit_bounded(value::Base.IEEEFloat) = abs(value) <= floatmax(typeof(value)) / 2
@inline _soft_logit_bounded(value::ForwardDiff.Dual) =
    _soft_logit_bounded(ForwardDiff.value(value)) && all(_soft_logit_bounded, ForwardDiff.partials(value))

@inline _soft_logit_differences_bounded(background, screen_tris, count) = true

function _soft_logit_differences_bounded(background::ForwardDiff.Dual, screen_tris, count)
    _soft_logit_bounded(background) || return false
    @inbounds for i in 1:count
        tri = screen_tris[i]
        tri.valid && !_soft_logit_bounded(tri.logit) && return false
    end
    return true
end

function _soft_render_screen(::Type{T}, screen_tris, n_screen_tris::Int,
                             W::Int, H::Int, σ, γ, bg::Color3{T}, eps::T,
                             use_relative_depth::Bool, workspace) where {T}
    # Tiny face sets need no spatial index: scanning directly avoids the CSR
    # tile buffers that dominate small inverse-rendering problems.
    tiles = n_screen_tris <= _SOFT_DIRECT_SCAN_MAX ? nothing :
        _soft_build_tiles(screen_tris, n_screen_tris, W, H, workspace)
    # Pixel-independent scalars are formed once, so heap-backed AD types do not
    # record or allocate them per pixel.
    background_logit = use_relative_depth ? one(T) : -one(T) / γ
    if !use_relative_depth && !_soft_logit_differences_bounded(background_logit, screen_tris, n_screen_tris)
        # The absolute logit or its difference can overflow before the weight
        # attenuates a tangent. Reuse the projected depths in the relative form.
        use_relative_depth = true
        background_logit = one(T)
    end
    zero_weight = zero(T)
    zero_color = Color3(zero_weight, zero_weight, zero_weight)
    image = workspace === nothing ? Array{T}(undef, H, W, 3) :
        _soft_image_buffer!(workspace, H, W)
    # Branch on the tile index so the callee specializes on a concrete type
    # (a `Union{Nothing,Tuple}` argument would be boxed per call).
    if tiles === nothing
        _soft_render_pixels!(image, screen_tris, nothing, n_screen_tris, W, H,
                             σ, γ, bg, eps, use_relative_depth,
                             background_logit, zero_weight, zero_color)
    else
        _soft_render_pixels!(image, screen_tris, tiles, n_screen_tris, W, H,
                             σ, γ, bg, eps, use_relative_depth,
                             background_logit, zero_weight, zero_color)
    end
    return image
end

function _soft_render_pixels!(image::AbstractArray{T,3}, screen_tris, tiles,
                              n_screen_tris::Int, W::Int, H::Int, σ, γ, bg,
                              eps, use_relative_depth::Bool, background_logit,
                              zero_weight, zero_color) where {T}
    chunks = _soft_column_chunks(T, W, H)
    varying_channels = _soft_varying_color_channels(screen_tris, n_screen_tris, bg)
    if chunks <= 1
        _soft_render_columns!(image, 1:W, screen_tris, tiles, n_screen_tris, H,
                              σ, γ, bg, eps, use_relative_depth,
                              background_logit, zero_weight, zero_color, varying_channels)
    else
        _soft_render_columns_parallel!(image, chunks, screen_tris, tiles,
                                       n_screen_tris, W, H, σ, γ, bg, eps,
                                       use_relative_depth, background_logit,
                                       zero_weight, zero_color, varying_channels)
    end
    return image
end

# Threading contract. Every pixel is a pure function of the screen triangles,
# evaluated by one call of `_soft_pixel_color`, so the pixel loop can be split
# into column blocks rendered by parallel tasks. Each pixel performs exactly the
# operations of the serial loop, so the image is bit-identical for every thread
# count and block split. Blocks are used only when Julia runs with more than
# one thread, the scalar type is an isbits type (Float32/Float64, ForwardDiff
# duals; never heap-backed BigFloat or a reverse tape), and the image has at
# least `_SOFT_PARALLEL_MIN_PIXELS` pixels.
const _SOFT_PARALLEL_MIN_PIXELS = 4096

function _soft_column_chunks(::Type{T}, W::Int, H::Int) where {T}
    threads = Threads.nthreads()
    (threads > 1 && isbitstype(T) && W * H >= _SOFT_PARALLEL_MIN_PIXELS) || return 1
    # Several blocks per thread balance uneven geometry; blocks stay at least
    # 8 columns wide so each task writes contiguous image memory.
    return max(1, min(4 * threads, W ÷ 8))
end

function _soft_render_columns!(image::AbstractArray{T,3}, columns, screen_tris,
                               tiles, n_screen_tris::Int, H::Int, σ, γ,
                               bg, eps, use_relative_depth::Bool,
                               background_logit, zero_weight,
                               zero_color, varying_channels) where {T}
    # One choice per block lets the compiler omit relative-weight arithmetic
    # and its tangent accumulators from the ordinary inner pixel loop.
    depth_mode = use_relative_depth ? Val(true) : Val(false)
    return _soft_render_columns!(image, columns, screen_tris, tiles, n_screen_tris,
                                 H, σ, γ, bg, eps, depth_mode, background_logit,
                                 zero_weight, zero_color, varying_channels)
end

function _soft_render_columns!(image::AbstractArray{T,3}, columns, screen_tris,
                               tiles, n_screen_tris::Int, H::Int, σ, γ,
                               bg, eps, ::Val{Relative}, background_logit,
                               zero_weight, zero_color, varying_channels) where {T,Relative}
    for px in columns
        cx = _soft_pixel_center(T, px)
        for py in 1:H
            color = _soft_pixel_color_for_depth(screen_tris, tiles, n_screen_tris, px, py,
                cx, _soft_pixel_center(T, py),
                σ, γ, bg, eps, Val(Relative), background_logit,
                zero_weight, zero_color, varying_channels)
            image[py, px, 1] = color.r
            image[py, px, 2] = color.g
            image[py, px, 3] = color.b
        end
    end
    return image
end

@inline function _soft_pixel_color_for_depth(screen_tris, tiles, n_screen_tris,
        px, py, cx, cy, σ, γ, bg, eps, ::Val{Relative}, background_logit,
        zero_weight, zero_color, varying_channels) where {Relative}
    return _soft_pixel_color(screen_tris, tiles, n_screen_tris, px, py, cx, cy,
        σ, γ, bg, eps, Relative, background_logit, zero_weight, zero_color, varying_channels)
end

@inline _soft_wide_depth_type(::Type) = BigFloat
@inline _soft_wide_depth_type(::Type{ForwardDiff.Dual{Tag,V,N}}) where {Tag,V,N} =
    ForwardDiff.Dual{Tag,_soft_wide_depth_type(V),N}

@inline _soft_color_as(::Type{T}, color) where {T} =
    Color3{T}(T(color.r), T(color.g), T(color.b))

struct _SoftCoveredFace{T}
    depth::T
    color::Color3{T}
    coverage::T
    distance::T
    area::T
end

@inline _soft_covers(::_SoftCoveredFace, ::Int, ::Int) = true
@inline _soft_face_coverage(face::_SoftCoveredFace, cx, cy, σ, eps) = face.coverage

@inline function _soft_effective_log_coverage(face::_SoftCoveredFace, cx, cy, σ, eps)
    iszero(_primal_value(face.coverage)) && return nothing
    return _soft_log_coverage(_soft_depth_divide(face.distance, σ), face.area, eps)
end

@inline _soft_color_derivatives_finite(color) =
    _soft_depth_finite(color.r) && _soft_depth_finite(color.g) && _soft_depth_finite(color.b)

function _soft_pixel_color_for_depth(screen_tris, tiles, n_screen_tris, px, py,
        cx::T, cy, σ, γ, bg, eps, ::Val{true}, background_logit,
        zero_weight, zero_color, varying_channels) where {T<:ForwardDiff.Dual}
    try
        color = _soft_pixel_color(screen_tris, tiles, n_screen_tris, px, py, cx, cy,
            σ, γ, bg, eps, true, background_logit, zero_weight, zero_color, varying_channels)
        _soft_color_derivatives_finite(color) && return color
    catch err
        err isa OverflowError || rethrow()
    end
    return _soft_wide_pixel_color(screen_tris, tiles, n_screen_tris, px, py,
        cx, cy, σ, γ, bg, eps, T)
end

@noinline function _soft_wide_pixel_color(screen_tris, tiles, n_screen_tris, px, py,
        cx, cy, σ, γ, bg, eps, ::Type{T}) where {T}
    W = _soft_wide_depth_type(T)
    faces = _SoftCoveredFace{W}[]
    reference = one(W)
    face_lo, face_hi = _soft_pixel_face_range(tiles, n_screen_tris, px, py)
    for k in face_lo:face_hi
        tri = screen_tris[_soft_pixel_face(tiles, k)]
        _soft_covers(tri, px, py) || continue
        distance = _soft_face_distance(tri, cx, cy)
        coverage = _soft_sigmoid_coverage(_soft_depth_divide(distance, σ), tri.area, eps)
        _soft_zero_tangent(coverage) && continue
        depth = W(tri.depth)
        if !iszero(_primal_value(coverage)) && _primal_value(depth) < _primal_value(reference)
            reference = depth
        end
        push!(faces, _SoftCoveredFace(depth, _soft_color_as(W, tri.color), W(coverage),
                                     W(distance), W(tri.area)))
    end
    # Select the original pixel's normalization using its rounded face weights.
    # In the effective path the original coverage selects active faces, while
    # the log coverage is evaluated before rounding the sigmoid.
    P = typeof(_primal_value(cx))
    nearest = P(_primal_value(reference))
    gamma = P(_primal_value(γ))
    total = zero(P)
    for face in faces
        coverage = P(_primal_value(face.coverage))
        iszero(coverage) && continue
        depth = P(_primal_value(face.depth))
        total += coverage * _soft_relative_depth_weight(nearest, depth, gamma)
    end
    zero_weight = zero(W)
    zero_color = Color3(zero_weight, zero_weight, zero_weight)
    wide_bg = _soft_color_as(W, bg)
    color = if _soft_needs_effective_weights(total)
        _soft_effective_pixel_color(faces, nothing, 1, length(faces), px, py, W(cx), W(cy),
            W(σ), W(γ), wide_bg, W(eps), true, reference, one(W), zero_weight, zero_color)
    else
        _soft_pixel_color(faces, nothing, length(faces), px, py, W(cx), W(cy),
            W(σ), W(γ), wide_bg, W(eps), true, one(W), zero_weight, zero_color)
    end
    result = _soft_color_as(T, color)
    _soft_color_derivatives_finite(result) ||
        throw(OverflowError("soft_render pixel derivative exceeds its scalar range"))
    return result
end

function _soft_render_columns_parallel!(image, chunks::Int, screen_tris, tiles,
                                        n_screen_tris::Int, W::Int, H::Int,
                                        σ, γ, bg, eps, use_relative_depth::Bool,
                                        background_logit, zero_weight,
                                        zero_color, varying_channels=(false, false, false))
    @sync for chunk in 1:chunks
        first_column = div((chunk - 1) * W, chunks) + 1
        last_column = div(chunk * W, chunks)
        Threads.@spawn _soft_render_columns!(
            image, first_column:last_column, screen_tris, tiles,
            n_screen_tris, H, σ, γ, bg, eps, use_relative_depth,
            background_logit, zero_weight, zero_color, varying_channels)
    end
    return image
end

function _soft_background_image(::Type{T}, H::Int, W::Int, bg::Color3{T},
                                workspace=nothing) where {T}
    if workspace !== nothing && !isbitstype(T)
        empty!(workspace.screen_tris)
    end
    image = workspace === nothing ? Array{T}(undef, H, W, 3) :
        _soft_image_buffer!(workspace, H, W)
    @inbounds for j in 1:W, i in 1:H
        image[i, j, 1] = bg.r
        image[i, j, 2] = bg.g
        image[i, j, 3] = bg.b
    end
    return image
end

# `face_flip === nothing` derives the front-face flip from `world_mat` (a mesh);
# an InstancedMesh passes the flip of its object matrix, because three.js
# flips front faces for a mirrored matrixWorld only (WebGLRenderer.js
# `frontFaceCW`), never for an instance matrix.
@inline function _soft_shade_mesh_faces!(colors::Vector{Color3{Float64}},
                                         geo::BufferGeometry, world_mat::Mat4,
                                         material::AbstractMaterial,
                                         lights::Vector{<:AbstractLight},
                                         cam_pos::Vec3, camera_view::Mat4,
                                         ortho_dir, face_flip::Union{Nothing,Bool})
    face_flip === nothing && return shade_mesh_faces!(
        colors, geo, world_mat, material, lights, cam_pos;
        camera_view=camera_view, ortho_dir=ortho_dir)
    return _shade_mesh_faces_flip!(
        colors, geo, world_mat, material, lights, cam_pos, face_flip;
        camera_view=camera_view, ortho_dir=ortho_dir)
end

@inline function _soft_shade_mesh_faces_from_material!(colors::Vector{Color3{Float64}},
                                          geo::BufferGeometry, world_mat::Mat4,
                                          @nospecialize(mat),
                                          lights::Vector{<:AbstractLight},
                                          cam_pos::Vec3,
                                          camera_view::Mat4,
                                          ortho_dir,
                                          face_flip::Union{Nothing,Bool})
    if mat isa MeshBasicMaterial
        return _soft_shade_mesh_faces!(colors, geo, world_mat, mat, lights, cam_pos, camera_view, ortho_dir, face_flip)
    elseif mat isa MeshLambertMaterial
        return _soft_shade_mesh_faces!(colors, geo, world_mat, mat, lights, cam_pos, camera_view, ortho_dir, face_flip)
    elseif mat isa MeshPhongMaterial
        return _soft_shade_mesh_faces!(colors, geo, world_mat, mat, lights, cam_pos, camera_view, ortho_dir, face_flip)
    elseif mat isa MeshStandardMaterial
        return _soft_shade_mesh_faces!(colors, geo, world_mat, mat, lights, cam_pos, camera_view, ortho_dir, face_flip)
    elseif mat isa MeshPhysicalMaterial
        return _soft_shade_mesh_faces!(colors, geo, world_mat, mat, lights, cam_pos, camera_view, ortho_dir, face_flip)
    elseif mat isa MeshToonMaterial
        return _soft_shade_mesh_faces!(colors, geo, world_mat, mat, lights, cam_pos, camera_view, ortho_dir, face_flip)
    elseif mat isa MeshNormalMaterial
        return _soft_shade_mesh_faces!(colors, geo, world_mat, mat, lights, cam_pos, camera_view, ortho_dir, face_flip)
    elseif mat isa MeshMatcapMaterial
        return _soft_shade_mesh_faces!(colors, geo, world_mat, mat, lights, cam_pos, camera_view, ortho_dir, face_flip)
    elseif mat isa MeshDepthMaterial
        return _soft_shade_mesh_faces!(colors, geo, world_mat, mat, lights, cam_pos, camera_view, ortho_dir, face_flip)
    elseif mat isa AbstractMaterial
        return _soft_shade_mesh_faces!(colors, geo, world_mat, mat, lights, cam_pos, camera_view, ortho_dir, face_flip)
    else
        throw(ArgumentError("soft_render_scene mesh material must be an AbstractMaterial"))
    end
end

# The soft image model composites by coverage and depth; it has no framebuffer
# blend equation, so a material whose blending is not NormalBlending is rejected
# instead of being drawn as if it were opaque.
# The soft image blends every face by its soft depth weight; it has no depth
# buffer for a depth function or polygon offset, no colour buffer for a colour
# mask, and takes one colour per face, which has no per-pixel dither shift.
# `visible`, `fog` (the soft image has no fog) and `clip_intersection` apply.
function _soft_check_material_state(material::AbstractMaterial)
    state = material_state(material)
    state.depth_func === :lequal ||
        throw(ArgumentError("soft_render_scene has no depth buffer and cannot apply depth_func :$(state.depth_func); use render!"))
    state.polygon_offset &&
        throw(ArgumentError("soft_render_scene has no depth buffer and cannot apply polygon_offset; use render!"))
    state.color_write ||
        throw(ArgumentError("soft_render_scene cannot apply color_write=false; use render!"))
    _material_dithers(material) &&
        throw(ArgumentError("soft_render_scene cannot apply dithering; use render!"))
    state.stencil_write &&
        throw(ArgumentError("soft_render_scene cannot apply stencil_write; use render! with a stencil target"))
    # The soft image is not multisampled, so alpha_to_coverage draws as without
    # it (GL applies no sample mask without sample buffers), except where
    # three.js's ALPHA_TO_COVERAGE shader forms an fwidth.
    state.alpha_to_coverage && Base.inferencebarrier(_check_alpha_to_coverage)(material)
    return nothing
end

function _soft_check_blending(material::AbstractMaterial)
    # ShadowMaterial's alpha is the per-fragment shadow mask; the soft image
    # model has no shadow maps.
    material isa ShadowMaterial &&
        throw(ArgumentError("soft_render_scene has no shadow maps and cannot draw ShadowMaterial; use render!"))
    # The soft image model shades per face; the distance is per fragment.
    material isa MeshDistanceMaterial &&
        throw(ArgumentError("soft_render_scene shades per face and cannot draw MeshDistanceMaterial; use render!"))
    material_blending(material).mode === :normal ||
        throw(ArgumentError("soft_render_scene does not support blending :$(material_blending(material).mode); use render! for blended materials"))
    # The soft image model shades per face; a bump map needs per-pixel normals.
    _material_bump_active(material) &&
        throw(ArgumentError("soft_render_scene shades per face and cannot apply bump_map; use render!"))
    # Soft coverage has no per-fragment discard.
    _material_alpha_hash(material) &&
        throw(ArgumentError("soft_render_scene cannot apply alpha_hash; use render!"))
    # render! draws a wireframe material as lines, which the soft triangle
    # image model has no primitive for.
    material_wireframe(material) &&
        throw(ArgumentError("soft_render_scene draws filled triangles and cannot apply wireframe; use render!"))
    _soft_check_material_state(material)
    return nothing
end

# Soft faces are opaque. `geo` decides whether texture alpha can reach the
# fragments, as in render! (texture alpha needs UVs). Returns `false` for a mesh
# render! does not draw at all (opacity below alpha_test with no texture
# alpha), `true` for one it draws as opaque filled triangles, and throws for
# per-fragment alpha the soft image model cannot represent.
function _soft_material_draws_opaque(material::AbstractMaterial, geo::BufferGeometry)
    has_uvs = length(geo.uvs) >= geo.n_vertices * 2
    texture_alpha = has_uvs &&
        (_has_texture_alpha(_material_field(material, :map)) ||
         _has_alpha_map(_material_field(material, :alpha_map)))
    opacity = Float64(material_opacity(material))
    alpha_test = material_alpha_test(material)
    if alpha_test > 0.0 && texture_alpha
        throw(ArgumentError("soft_render_scene cannot apply alpha_test to texture alpha per fragment; use render!"))
    end
    # three.js discards every fragment whose alpha (here the opacity) is below
    # alphaTest (alphatest_fragment.glsl.js); render! then draws nothing, also
    # for a transparent material.
    opacity < alpha_test && return false
    if material_transparent(material) && (opacity < 1.0 || texture_alpha)
        throw(ArgumentError("soft_render_scene draws opaque faces and cannot blend a transparent material with opacity < 1 or texture alpha; use render!"))
    end
    return true
end

@inline _soft_near_value(v::Vec4, eps) =
    v.z + v.w - eps * abs(v.w)
@inline _soft_far_value(v::Vec4, eps) =
    v.w - v.z + eps * abs(v.w)

# Inside tests evaluate the same expressions on primal values: the decisions
# are identical, and heap-backed AD scalars record no nodes for vertices that
# need no interpolation.
@inline _soft_primal_vec4(v::Vec4) = Vec4(_primal_value(v.x), _primal_value(v.y),
                                          _primal_value(v.z), _primal_value(v.w))
@inline _soft_near_inside(v::Vec4, eps) =
    _soft_near_value(_soft_primal_vec4(v), _primal_value(eps)) >= 0
@inline _soft_far_inside(v::Vec4, eps) =
    _soft_far_value(_soft_primal_vec4(v), _primal_value(eps)) >= 0

@inline function _soft_lerp_clip(a::Vec4, b::Vec4, t)
    Vec4(a.x + t * (b.x - a.x),
         a.y + t * (b.y - a.y),
         a.z + t * (b.z - a.z),
         a.w + t * (b.w - a.w))
end

@inline function _soft_clip_push(n::Int, v::Vec4{T},
                                c1::Vec4{T}, c2::Vec4{T},
                                c3::Vec4{T}, c4::Vec4{T}) where {T}
    n += 1
    if n == 1
        c1 = v
    elseif n == 2
        c2 = v
    elseif n == 3
        c3 = v
    else
        c4 = v
    end
    return n, c1, c2, c3, c4
end

function _soft_clip_near_triangle(a::Vec4{T}, b::Vec4{T}, c::Vec4{T}, eps) where {T}
    out_n = 0
    c1 = a
    c2 = a
    c3 = a
    c4 = a
    prev = c
    prev_in = _soft_near_inside(prev, eps)
    @inbounds for curr in (a, b, c)
        curr_in = _soft_near_inside(curr, eps)
        if curr_in != prev_in
            prev_d = _soft_near_value(prev, eps)
            curr_d = _soft_near_value(curr, eps)
            t = prev_d / (prev_d - curr_d)
            out_n, c1, c2, c3, c4 =
                _soft_clip_push(out_n, _soft_lerp_clip(prev, curr, t), c1, c2, c3, c4)
        end
        if curr_in
            out_n, c1, c2, c3, c4 = _soft_clip_push(out_n, curr, c1, c2, c3, c4)
        end
        prev = curr
        prev_in = curr_in
    end
    return out_n, c1, c2, c3, c4
end

@inline function _soft_clip_vertex(index::Int, c1, c2, c3, c4)
    index == 1 && return c1
    index == 2 && return c2
    index == 3 && return c3
    return c4
end

@inline function _soft_clip_push5(n::Int, v::Vec4{T},
                                  c1::Vec4{T}, c2::Vec4{T},
                                  c3::Vec4{T}, c4::Vec4{T},
                                  c5::Vec4{T}) where {T}
    n += 1
    if n == 1
        c1 = v
    elseif n == 2
        c2 = v
    elseif n == 3
        c3 = v
    elseif n == 4
        c4 = v
    else
        c5 = v
    end
    return n, c1, c2, c3, c4, c5
end

function _soft_clip_far_polygon(n::Int, a::Vec4{T}, b::Vec4{T},
                                c::Vec4{T}, d::Vec4{T}, eps) where {T}
    out_n = 0
    c1 = a
    c2 = a
    c3 = a
    c4 = a
    c5 = a
    prev = _soft_clip_vertex(n, a, b, c, d)
    prev_in = _soft_far_inside(prev, eps)
    @inbounds for index in 1:n
        current = _soft_clip_vertex(index, a, b, c, d)
        current_in = _soft_far_inside(current, eps)
        if current_in != prev_in
            prev_distance = _soft_far_value(prev, eps)
            current_distance = _soft_far_value(current, eps)
            t = prev_distance / (prev_distance - current_distance)
            out_n, c1, c2, c3, c4, c5 = _soft_clip_push5(
                out_n, _soft_lerp_clip(prev, current, t),
                c1, c2, c3, c4, c5)
        end
        if current_in
            out_n, c1, c2, c3, c4, c5 = _soft_clip_push5(
                out_n, current, c1, c2, c3, c4, c5)
        end
        prev = current
        prev_in = current_in
    end
    return out_n, c1, c2, c3, c4, c5
end

@inline function _soft_project_clip_to_screen(clip::Vec4{T}, W::T, H::T) where {T}
    invw = one(T) / clip.w
    ndcx = clip.x * invw
    ndcy = clip.y * invw
    ndcz = clip.z * invw
    Vec3((ndcx + one(T)) * T(0.5) * W,
         (one(T) - ndcy) * T(0.5) * H,
         ndcz)
end

# Bounding-box margin around a triangle's screen extent. Pixels outside it get
# no contribution, so a pixel at distance d from the edge loses coverage
# sigmoid(-d/sigma). The bounds are floor(min - margin) and ceil(max + margin)
# and pixel centres sit at index - 0.5, so an excluded centre is at least
# margin + 0.5 from the vertex extent: with margin = 3 sigma the dropped
# coverage per face is below sigmoid(-3) = 0.047 (0.029 at sigma = 1), and
# with margin = 1 (sigma < 1/3) below sigmoid(-1.5/sigma) <= 0.011. The
# aggregate weights coverage by exp(logit - m) against a background weight
# exp(-1/gamma - m), so the colour
# error of one dropped tail is bounded only by
# sigmoid(-d/sigma) * exp((1 - depth)/gamma) relative to the background, not by
# sigma alone. A bound eps on it needs d >= sigma * (log(1/eps) + 2/gamma),
# about 27 sigma at gamma = 0.1 and eps = 1e-3. Measured on 60 random faces at
# 64x64 against an unculled render, sigma = 1 and margin K sigma + 0.5: the
# default left max |image error| 0.96 at 2.2 ms; K = 14 left 0.30 at 12 ms;
# K = 37 still left 0.16 at 84 ms. The bound therefore is not adopted here.
@inline _soft_coverage_margin(::Type{P}, sigma) where {P} =
    max(P(3.0) * sigma, one(P))

function _soft_screen_triangle(s1::Vec3{T}, s2::Vec3{T}, s3::Vec3{T},
                               color::Color3{T}, σ, γ, eps,
                               use_relative_depth::Bool, W::Int, H::Int) where {T}
    area = edge_function(s1.x, s1.y, s2.x, s2.y, s3.x, s3.y)
    # Pixel-independent depth terms are formed once per triangle.
    depth = _soft_screen_depth(s1.z, s2.z, s3.z)
    logit = use_relative_depth ? depth : -depth / γ

    # The sigmoid tail extends with sigma. Do not impose a fixed pixel cap here:
    # very soft silhouettes are expected to influence distant pixels.
    # The integer bounds are discrete, so they use primal values: AD scalars
    # select the same bounds and record nothing.
    x1 = _primal_value(s1.x); y1 = _primal_value(s1.y)
    x2 = _primal_value(s2.x); y2 = _primal_value(s2.y)
    x3 = _primal_value(s3.x); y3 = _primal_value(s3.y)
    P = typeof(x1)
    margin = _soft_coverage_margin(P, _primal_value(σ))
    finite = isfinite(x1) && isfinite(y1) &&
             isfinite(x2) && isfinite(y2) &&
             isfinite(x3) && isfinite(y3)
    fW = Float64(W)
    fH = Float64(H)
    if finite
        bmin_x = max(floor(Int, clamp(min(x1, x2, x3) - margin, 1.0, fW)), 1)
        bmax_x = min(ceil(Int,  clamp(max(x1, x2, x3) + margin, 1.0, fW)), W)
        bmin_y = max(floor(Int, clamp(min(y1, y2, y3) - margin, 1.0, fH)), 1)
        bmax_y = min(ceil(Int,  clamp(max(y1, y2, y3) + margin, 1.0, fH)), H)
    else
        bmin_x = 1
        bmax_x = 0
        bmin_y = 1
        bmax_y = 0
    end
    # Zero-area (and non-finite NaN-area) triangles cover nothing. Triangles
    # with doubled area below `eps` stay, with coverage faded to zero as the
    # area vanishes (`_soft_degenerate_fade`), so coverage is continuous.
    valid = finite && abs(_primal_value(area)) > zero(P) &&
            bmax_x >= bmin_x && bmax_y >= bmin_y
    return _SoftScreenTriangle(s1, s2, s3, color, depth, logit,
                               bmin_x, bmax_x, bmin_y, bmax_y,
                               area, valid)
end

@inline function _soft_store_screen_triangle!(
        screen_tris::Vector{_SoftScreenTriangle{T}}, n::Int, max_n::Int,
        s1::Vec3{T}, s2::Vec3{T}, s3::Vec3{T}, color::Color3{T},
        σ, γ, eps, use_relative_depth::Bool, W::Int, H::Int) where {T}
    if n == length(screen_tris)
        resize!(screen_tris, min(max_n, max(n + 1, 2n)))
    end
    n += 1
    @inbounds screen_tris[n] = _soft_screen_triangle(
        s1, s2, s3, color, σ, γ, eps, use_relative_depth, W, H)
    return n
end

"""
    sigmoid_approx(x)

The logistic function `1 / (1 + exp(-x))`, evaluated in the form that cannot
overflow for either sign of `x`. It is exact (not an approximation) and
preserves the scalar type, so ForwardDiff and `ADVar` inputs differentiate it.
"""
@inline sigmoid_approx(x) = _soft_sigmoid(x)

@inline function sigmoid_approx(x::ForwardDiff.Dual)
    value = _primal_value(x)
    # A distance divided by a tiny sigma can overflow even though the pixel
    # has saturated coverage. The logistic's partials round to zero there.
    isinf(value) && return value > zero(value) ? one(x) : zero(x)
    return _soft_sigmoid(x)
end

@inline function _soft_sigmoid(x::T) where T
    if x >= zero(T)
        return one(T) / (one(T) + exp(-x))
    else
        ex = exp(x)
        return ex / (one(T) + ex)
    end
end

# Exact sign of the edge function, for coordinates whose Float64 product overflows.
@noinline function _soft_edge_sign_bigfloat(ax::Float64, ay::Float64,
                                            bx::Float64, by::Float64,
                                            px::Float64, py::Float64)
    return setprecision(BigFloat, 256) do
        bax = BigFloat(bx) - BigFloat(ax)
        bay = BigFloat(by) - BigFloat(ay)
        pax = BigFloat(px) - BigFloat(ax)
        pay = BigFloat(py) - BigFloat(ay)
        value = pax * bay - pay * bax
        value > 0 ? 1 : value < 0 ? -1 : 0
    end
end

@inline function _soft_edge_sign_float(ax::Float64, ay::Float64,
                                       bx::Float64, by::Float64,
                                       px::Float64, py::Float64)
    value = edge_function(ax, ay, bx, by, px, py)
    if isfinite(value)
        return value > 0.0 ? 1 : value < 0.0 ? -1 : 0
    end
    return _soft_edge_sign_bigfloat(ax, ay, bx, by, px, py)
end

function _soft_extreme_signed_distance_float(
        px::Float64, py::Float64,
        ax::Float64, ay::Float64, bx::Float64, by::Float64,
        cx::Float64, cy::Float64)
    area_sign = _soft_edge_sign_float(ax, ay, bx, by, cx, cy)
    area_sign == 0 && return -1.0e10
    s0 = _soft_edge_sign_float(bx, by, cx, cy, px, py)
    s1 = _soft_edge_sign_float(cx, cy, ax, ay, px, py)
    s2 = _soft_edge_sign_float(ax, ay, bx, by, px, py)
    inside = area_sign > 0 ?
             (s0 >= 0 && s1 >= 0 && s2 >= 0) :
             (s0 <= 0 && s1 <= 0 && s2 <= 0)
    if inside
        return min(
            point_line_distance(px, py, ax, ay, bx, by),
            point_line_distance(px, py, bx, by, cx, cy),
            point_line_distance(px, py, cx, cy, ax, ay),
        )
    end
    return -min(
        point_segment_distance(px, py, ax, ay, bx, by),
        point_segment_distance(px, py, bx, by, cx, cy),
        point_segment_distance(px, py, cx, cy, ax, ay),
    )
end

function _signed_distance_to_triangle_area(px, py, ax, ay, bx, by, cx, cy, area)
    if area isa Float64 && !isfinite(area) &&
       px isa Float64 && py isa Float64 &&
       ax isa Float64 && ay isa Float64 &&
       bx isa Float64 && by isa Float64 &&
       cx isa Float64 && cy isa Float64
        return _soft_extreme_signed_distance_float(
            px, py, ax, ay, bx, by, cx, cy)
    end

    # Barycentric test
    if abs(area) < 1e-20
        return typeof(px)(-1e10)
    end

    w0 = edge_function(bx, by, cx, cy, px, py) / area
    w1 = edge_function(cx, cy, ax, ay, px, py) / area
    w2 = edge_function(ax, ay, bx, by, px, py) / area

    # A point on an edge uses the interior derivative for either winding.
    # Compare primal coordinates so a Dual's tangents cannot turn a boundary
    # point into an outside point and select the unsigned segment distance.
    if _primal_value(w0) >= 0 && _primal_value(w1) >= 0 && _primal_value(w2) >= 0
        # Inside — distance is min distance to any edge
        d1 = _soft_inside_line_distance(px, py, ax, ay, bx, by, area)
        d2 = _soft_inside_line_distance(px, py, bx, by, cx, cy, area)
        d3 = _soft_inside_line_distance(px, py, cx, cy, ax, ay, area)
        return min(d1, d2, d3)
    else
        # Outside — negative of min distance to edges/vertices
        d1 = point_segment_distance(px, py, ax, ay, bx, by)
        d2 = point_segment_distance(px, py, bx, by, cx, cy)
        d3 = point_segment_distance(px, py, cx, cy, ax, ay)
        return -min(d1, d2, d3)
    end
end

"""
    signed_distance_to_triangle(px, py, ax, ay, bx, by, cx, cy)

Signed screen-space distance from point `(px, py)` to the triangle with
vertices `(ax, ay)`, `(bx, by)`, `(cx, cy)` in either winding: inside (or on
the boundary) it is the distance to the nearest edge line
([`point_line_distance`](@ref)); outside it is minus the distance to the nearest
edge segment ([`point_segment_distance`](@ref)). A triangle whose doubled area
is below `1e-20` returns `-1e10`. This is the coverage argument of
[`soft_render`](@ref), which evaluates `sigmoid_approx(d / sigma)`.
"""
function signed_distance_to_triangle(px, py, ax, ay, bx, by, cx, cy)
    area = edge_function(ax, ay, bx, by, cx, cy)
    return _signed_distance_to_triangle_area(px, py, ax, ay, bx, by, cx, cy, area)
end

# `a * b`, with an exact zero when either factor is zero (avoids 0 * Inf).
@inline _soft_zero_product(a::Float64, b::Float64) =
    (iszero(a) || iszero(b)) ? 0.0 : a * b

@inline function _soft_max_abs_coordinate(px::Float64, py::Float64,
                                          ax::Float64, ay::Float64,
                                          bx::Float64, by::Float64)
    pscale = max(abs(px), abs(py))
    ascale = max(abs(ax), abs(ay))
    bscale = max(abs(bx), abs(by))
    return max(max(pscale, ascale), bscale)
end

@inline function _soft_line_unit_float(ax::Float64, ay::Float64,
                                       bx::Float64, by::Float64)
    dx, dy = bx - ax, by - ay
    len = hypot(dx, dy)
    if len > 0.0 && isfinite(len)
        return dx / len, dy / len, len
    end

    endpoint_scale = max(max(abs(ax), abs(ay)), max(abs(bx), abs(by)))
    endpoint_scale > 0.0 || return 0.0, 0.0, 0.0
    sdx = bx / endpoint_scale - ax / endpoint_scale
    sdy = by / endpoint_scale - ay / endpoint_scale
    scaled_len = hypot(sdx, sdy)
    scaled_len > 0.0 || return 0.0, 0.0, 0.0
    return sdx / scaled_len, sdy / scaled_len, Inf
end

"""
    point_line_distance(px, py, ax, ay, bx, by)

Unsigned distance from point `(px, py)` to the infinite line through
`(ax, ay)` and `(bx, by)`. The line length is floored at `1e-20`, so coincident
endpoints give distance zero instead of dividing by zero. `Float64` inputs
use a rescaled evaluation that stays finite for coordinates near `floatmax`.
"""
@inline function point_line_distance(px::Float64, py::Float64,
                                     ax::Float64, ay::Float64,
                                     bx::Float64, by::Float64)
    ux, uy, len = _soft_line_unit_float(ax, ay, bx, by)
    if len > 0.0
        # Measuring from the midpoint keeps both extreme endpoints close enough
        # to subtract. Exact zero products avoid the indeterminate Inf*0 form
        # for an axis-aligned line and a far-away point.
        mx = _geometry_midpoint(ax, bx)
        my = _geometry_midpoint(ay, by)
        ox, oy = px - mx, py - my
        signed_distance =
            _soft_zero_product(ox, uy) - _soft_zero_product(oy, ux)
        if isfinite(signed_distance)
            length_floor = isfinite(len) ? len / max(len, 1.0e-20) : 1.0
            return abs(signed_distance) * length_floor
        end
    end

    # Fully scale all coordinates only when the direct calculation cannot
    # represent an intermediate. Line distance is homogeneous under this scale.
    scale = _soft_max_abs_coordinate(px, py, ax, ay, bx, by)
    scale > 0.0 || return 0.0
    spx, spy = px / scale, py / scale
    sax, say = ax / scale, ay / scale
    sbx, sby = bx / scale, by / scale
    dx, dy = sbx - sax, sby - say
    scaled_len = hypot(dx, dy)
    numerator = abs((spx - sax) * dy - (spy - say) * dx)
    return numerator * scale / max(scaled_len, 1.0e-20 / scale)
end

# Numerical floors in Float32 for Float32 computations, so Float32 inputs stay
# Float32 (1e-20 and 1e-12 are normal Float32 values). Every other scalar keeps
# the Float64 literal and its promotion: Float16 would round both floors to
# zero (0/0 for coincident endpoints), BigFloat and Float64 promote to the same
# value, and AD scalars record no tape node for a constant.
@inline _soft_constant(::Type{Float32}, value::Float64) = Float32(value)
@inline _soft_constant(::Type, value::Float64) = value

@inline function point_line_distance(px, py, ax, ay, bx, by)
    dx = bx - ax
    dy = by - ay
    len = hypot(dx, dy)
    abs((px - ax) * dy - (py - ay) * dx) / max(len, _soft_constant(typeof(len), 1e-20))
end

# `point_line_distance` for a point inside (or on the boundary of) a triangle
# of signed doubled `area`, of which (a, b) is one edge. The value is the same.
# Exactly on the line the absolute value has a kink; a boundary point counts as
# inside, so its derivative is that of the interior side, whose edge function
# has the sign of `area`, for either winding and in both AD modes.
@inline _soft_inside_line_distance(px::Float64, py::Float64, ax::Float64,
                                   ay::Float64, bx::Float64, by::Float64,
                                   ::Float64) =
    point_line_distance(px, py, ax, ay, bx, by)

@inline function _soft_inside_line_distance(px, py, ax, ay, bx, by, area)
    dx = bx - ax
    dy = by - ay
    len = hypot(dx, dy)
    numerator = (px - ax) * dy - (py - ay) * dx
    value = _primal_value(numerator)
    if value > 0
        signed = numerator
    elseif value < 0
        signed = -numerator
    else
        # Adding zero keeps the value +0.0 after the negation.
        signed = (_primal_value(area) < 0 ? -numerator : numerator) + zero(value)
    end
    return signed / max(len, _soft_constant(typeof(len), 1e-20))
end

# Clamped projection parameter of (px, py) onto segment (ax, ay)-(bx, by) of
# length `len`, rescaling when an intermediate is not representable.
@inline function _soft_segment_parameter_float(px::Float64, py::Float64,
                                               ax::Float64, ay::Float64,
                                               bx::Float64, by::Float64,
                                               len::Float64)
    dx, dy = bx - ax, by - ay
    if isfinite(len) && isfinite(dx) && isfinite(dy)
        ox, oy = px - ax, py - ay
        qx, qy = ox / len, oy / len
        t = _soft_zero_product(qx, dx / len) +
            _soft_zero_product(qy, dy / len)
        isnan(t) || return clamp(t, 0.0, 1.0)
    end

    # The projection parameter is invariant under a common coordinate scale.
    scale = _soft_max_abs_coordinate(px, py, ax, ay, bx, by)
    scale > 0.0 || return 0.0
    spx, spy = px / scale, py / scale
    sax, say = ax / scale, ay / scale
    sbx, sby = bx / scale, by / scale
    sdx, sdy = sbx - sax, sby - say
    denominator = sdx * sdx + sdy * sdy
    if denominator > 0.0
        t = ((spx - sax) * sdx + (spy - say) * sdy) / denominator
        isnan(t) || return clamp(t, 0.0, 1.0)
    end

    # If scaling erased an exceptionally short segment, either endpoint is an
    # adequate projection reference; choose the nearer one deterministically.
    da = hypot(spx - sax, spy - say)
    db = hypot(spx - sbx, spy - sby)
    return da <= db ? 0.0 : 1.0
end

"""
    point_segment_distance(px, py, ax, ay, bx, by)

Distance from point `(px, py)` to the closed segment `(ax, ay)`-`(bx, by)`,
smoothed as `sqrt(d^2 + 1e-12)` so the derivative stays finite (zero) when the
point lies on the segment. The projection parameter is clamped to `[0, 1]`; a
segment shorter than `1e-10` is treated as its first endpoint.
"""
function point_segment_distance(px::Float64, py::Float64,
                                ax::Float64, ay::Float64,
                                bx::Float64, by::Float64)
    dx, dy = bx - ax, by - ay
    len = hypot(dx, dy)
    smoothing = 1.0e-6
    if len < 1.0e-10
        return hypot(px - ax, py - ay, smoothing)
    end
    t = _soft_segment_parameter_float(px, py, ax, ay, bx, by, len)
    proj_x = (1.0 - t) * ax + t * bx
    proj_y = (1.0 - t) * ay + t * by
    return hypot(px - proj_x, py - proj_y, smoothing)
end

function point_segment_distance(px, py, ax, ay, bx, by)
    dx = bx - ax
    dy = by - ay
    len_sq = dx^2 + dy^2
    # Smoothing epsilon under the square roots: sqrt has an infinite derivative
    # at 0, so a sample point landing exactly on the segment (distance 0) would
    # make ForwardDiff return Inf*0 = NaN and poison the whole gradient. The added
    # 1e-12 (≈1e-6 px) makes the distance smooth everywhere with a finite (zero)
    # derivative at 0; the bias is negligible relative to the sigmoid softness sigma.
    smoothing = _soft_constant(typeof(len_sq), 1e-12)
    if len_sq < 1e-20
        return sqrt((px - ax)^2 + (py - ay)^2 + smoothing)
    end
    t = clamp(((px - ax)*dx + (py - ay)*dy) / len_sq, zero(px), one(px))
    proj_x = ax + t * dx
    proj_y = ay + t * dy
    sqrt((px - proj_x)^2 + (py - proj_y)^2 + smoothing)
end

# ========================== High-level differentiable render ==========================

@inline function _soft_append_geometry!(vertices, faces, colors, face_colors,
                                 geo::BufferGeometry, world::Mat4, @nospecialize(material),
                                 lights, camera_position, view, ortho_dir,
                                 vertex_offset::Int, face_offset::Int,
                                 face_flip::Union{Nothing,Bool}=nothing)
    selected = _draw_face_range(geo)
    isempty(selected) && return vertex_offset, face_offset
    for vertex in 1:geo.n_vertices
        vertices[vertex_offset+vertex] = mat4_transform_point(world,get_vertex(geo,vertex))
    end
    _soft_shade_mesh_faces_from_material!(face_colors,geo,world,material,
                                         lights,camera_position,view,ortho_dir,face_flip)
    # Cull by material side exactly as render! does: the transformed winding
    # seen from the camera, flipped for a mirrored object matrix (three.js
    # frontFaceCW; an InstancedMesh passes the flip of its object matrix).
    side = material_side(material)
    mirrored = face_flip === nothing ? _world_mirrors_faces(world) : face_flip
    # `material` is not specialized on; a concretely typed plane list keeps the
    # per-face clipping call statically dispatched (no per-face boxing).
    material_planes = material_clipping_planes(material)
    planes = (material_planes isa Vector{Plane{Float64}} ? material_planes :
              _material_clipping_planes(material_planes))::Vector{Plane{Float64}}
    intersection = _material_clip_intersection(material) && length(planes) > 1
    extra_offset = vertex_offset + geo.n_vertices
    # Polygon buffers for clipped faces, shared by the faces of this mesh.
    poly = isempty(planes) ? _SOFT_NO_POLYGON : Vector{Vec3{Float64}}(undef, length(planes) + 3)
    next = isempty(planes) ? _SOFT_NO_POLYGON : Vector{Vec3{Float64}}(undef, length(planes) + 3)
    for face in selected
        i1,i2,i3 = get_face(geo,face)
        if side !== :double
            w1 = vertices[vertex_offset+i1]
            w2 = vertices[vertex_offset+i2]
            w3 = vertices[vertex_offset+i3]
            front_facing = _face_front_facing(
                w1, w2, w3, _mean3_vec3(w1, w2, w3), camera_position,
                ortho_dir) != mirrored
            (side === :front ? !front_facing : front_facing) && continue
        end
        if intersection
            extra_offset, face_offset = _soft_append_intersection_clipped_face!(
                vertices, faces, colors, planes, poly, next,
                vertices[vertex_offset+i1], vertices[vertex_offset+i2],
                vertices[vertex_offset+i3],
                (i1+vertex_offset,i2+vertex_offset,i3+vertex_offset),
                face_colors[face], extra_offset, face_offset)
            continue
        elseif !isempty(planes)
            extra_offset, face_offset = _soft_append_clipped_face!(
                vertices, faces, colors, planes, poly, next,
                vertices[vertex_offset+i1], vertices[vertex_offset+i2],
                vertices[vertex_offset+i3],
                (i1+vertex_offset,i2+vertex_offset,i3+vertex_offset),
                face_colors[face], extra_offset, face_offset)
            continue
        end
        face_offset += 1
        faces[face_offset] = (i1+vertex_offset,i2+vertex_offset,i3+vertex_offset)
        colors[face_offset] = face_colors[face]
    end
    return extra_offset, face_offset
end

# Material clipping planes keep the points with plane distance >= 0 on every
# plane (three.js clipping_planes_fragment.glsl.js, clipIntersection false, as
# render!'s _clip_keep). That kept set is convex, so instead of discarding
# fragments the face itself is clipped against each plane (Sutherland-Hodgman)
# and the kept polygon is appended as a fan of flat-coloured triangles over new
# vertices. A face entirely inside keeps its original vertex indices; one
# entirely outside appends nothing. With k planes a face yields at most k + 1
# triangles over k + 3 new vertices, the bound `_soft_clip_bounds` reserves
# per face. `poly` and `next` hold k + 3 vertices each.
const _SOFT_NO_POLYGON = Vec3{Float64}[]

# (extra vertices, faces) reserved for the `n_faces` drawn faces of a mesh
# whose material has `k` clipping planes. The caller passes the plane count
# rather than the material: the scene loop sees an abstract material, and a
# dynamically dispatched tuple result would be heap-allocated per mesh.
@inline function _soft_clip_bounds(k::Int, n_faces::Int, intersection::Bool=false)
    iszero(k) && return 0, n_faces
    # clip_intersection (k > 1): piece j of `_soft_append_intersection_clipped_face!`
    # is clipped by j planes, so it has at most j + 3 vertices and j + 1 triangles.
    intersection && k > 1 &&
        return _geometry_checked_mul(n_faces, 3k + (k * (k + 1)) ÷ 2,
                                     "soft_render_scene clipped vertex count"),
               _geometry_checked_mul(n_faces, (k * (k + 3)) ÷ 2,
                                     "soft_render_scene clipped face count")
    return _geometry_checked_mul(n_faces, k + 3, "soft_render_scene clipped vertex count"),
           _geometry_checked_mul(n_faces, k + 1, "soft_render_scene clipped face count")
end

function _soft_append_clipped_face!(vertices, faces, colors, planes, poly, next,
                                    w1::Vec3, w2::Vec3, w3::Vec3,
                                    indices::NTuple{3,Int}, color,
                                    extra_offset::Int, face_offset::Int)
    d1 = minimum(pl -> plane_distance_to_point(pl, w1), planes)
    d2 = minimum(pl -> plane_distance_to_point(pl, w2), planes)
    d3 = minimum(pl -> plane_distance_to_point(pl, w3), planes)
    if d1 >= 0 && d2 >= 0 && d3 >= 0
        face_offset += 1
        faces[face_offset] = indices
        colors[face_offset] = color
        return extra_offset, face_offset
    end
    # Each plane adds at most one vertex to the convex polygon.
    poly[1] = w1; poly[2] = w2; poly[3] = w3
    n = 3
    for pl in planes
        m = 0
        for k in 1:n
            a = poly[k]
            b = poly[k == n ? 1 : k + 1]
            da = plane_distance_to_point(pl, a)
            db = plane_distance_to_point(pl, b)
            if da >= 0
                m += 1; next[m] = a
            end
            if (da >= 0) != (db >= 0)
                t = da / (da - db)
                m += 1; next[m] = a + (b - a) * t
            end
        end
        poly, next = next, poly
        n = m
        n < 3 && return extra_offset, face_offset
    end
    base = extra_offset
    for k in 1:n
        vertices[base+k] = poly[k]
    end
    for k in 2:n-1
        face_offset += 1
        faces[face_offset] = (base+1, base+k, base+k+1)
        colors[face_offset] = color
    end
    return base + n, face_offset
end

# MaterialState.clip_intersection: a point is kept when it is inside ANY of the
# k planes (clipping_planes_fragment.glsl.js discards only outside all). That
# region is not convex, so the face is split into the disjoint convex pieces
# P_j = {inside plane j, outside planes 1..j-1}, j = 1..k, each clipped by
# Sutherland-Hodgman as in `_soft_append_clipped_face!` and appended as a fan.
function _soft_append_intersection_clipped_face!(vertices, faces, colors, planes, poly,
                                                 next, w1::Vec3, w2::Vec3, w3::Vec3,
                                                 indices::NTuple{3,Int}, color,
                                                 extra_offset::Int, face_offset::Int)
    for pl in planes
        if plane_distance_to_point(pl, w1) >= 0 && plane_distance_to_point(pl, w2) >= 0 &&
           plane_distance_to_point(pl, w3) >= 0
            face_offset += 1
            faces[face_offset] = indices
            colors[face_offset] = color
            return extra_offset, face_offset
        end
    end
    for j in eachindex(planes)
        poly[1] = w1; poly[2] = w2; poly[3] = w3
        n = 3
        for i in 1:j
            pl = planes[i]
            # Planes before j keep their outside (sign -1), plane j its inside.
            sgn = i == j ? 1.0 : -1.0
            m = 0
            for k in 1:n
                a = poly[k]
                b = poly[k == n ? 1 : k + 1]
                da = sgn * plane_distance_to_point(pl, a)
                db = sgn * plane_distance_to_point(pl, b)
                if da >= 0
                    m += 1; next[m] = a
                end
                if (da >= 0) != (db >= 0)
                    t = da / (da - db)
                    m += 1; next[m] = a + (b - a) * t
                end
            end
            poly, next = next, poly
            n = m
            n < 3 && break
        end
        n < 3 && continue
        base = extra_offset
        for k in 1:n
            vertices[base+k] = poly[k]
        end
        for k in 2:n-1
            face_offset += 1
            faces[face_offset] = (base+1, base+k, base+k+1)
            colors[face_offset] = color
        end
        extra_offset = base + n
    end
    return extra_offset, face_offset
end

function _soft_append_instances!(vertices, faces, colors, face_colors,
                                  object::InstancedMesh, base::Mat4{Float64},
                                  materials::Vector{M},
                                  lights, camera_position, view, ortho_dir,
                                  vertex_offset::Int, face_offset::Int) where {M<:AbstractMaterial}
    geo = _instanced_geometry(object)
    mirrored = _world_mirrors_faces(base)
    for index in eachindex(object.instance_matrices)
        world = base*object.instance_matrices[index]
        vertex_offset,face_offset = _soft_append_geometry!(vertices,faces,colors,face_colors,
            geo,world,materials[index],lights,camera_position,view,ortho_dir,vertex_offset,face_offset,
            mirrored)
    end
    return vertex_offset,face_offset
end

"""
    soft_render_scene(scene, camera, width, height;
                      sigma=1.0, gamma=1.0, workspace=nothing)

Render visible triangle meshes, posed skins, and triangle instances with soft
coverage. Honors camera layers, LOD selection, and geometry draw ranges.

Every extracted face is an opaque filled triangle, so extraction keeps exactly
the faces `render!` draws that way: faces culled by the material `side` (the
transformed winding as seen from the camera, flipped for a mirrored object
matrix) are dropped, and a mesh whose opacity is below its `alpha_test` (with
no texture alpha) is skipped, as `render!` draws nothing for it. Material
`clipping_planes` clip each face geometrically to the kept region (plane
distance >= 0 for every plane, where `render!` discards fragments; with the
material's `clip_intersection`, distance >= 0 for some plane, extracted as
convex pieces), so the extracted triangles cover exactly the pixels `render!`
keeps. A material with `visible=false` draws nothing. A material that
`render!` would draw some other way raises an `ArgumentError`: `wireframe`
(lines), `alpha_test` against texture alpha (per-fragment discard), a
`transparent` material with opacity below 1 or texture alpha (the soft image
is a coverage-and-depth softmax with no blend over the surfaces behind;
scaling a face's coverage by its opacity would not blend either, since in the
sharp limit the nearest covering face takes the pixel whatever its weight),
`alpha_hash`, a bump map, blending other than `:normal`, and the per-fragment
[`MaterialState`](@ref) operations the soft image has no buffer for (a
`depth_func` other than `:lequal`, `polygon_offset`, `color_write=false` and
`dithering`, or `stencil_write`). An `alpha_to_coverage` material draws as without it, since the
soft image is not multisampled, and raises as in `render!` with `alpha_test`
or clipping planes. A `transparent`
material with opacity 1 and no texture alpha blends to the same image as an
opaque one and is drawn.
Scene extraction uses `Float64` geometry and colors. For derivatives with
respect to geometry or cameras, use [`soft_render`](@ref) or
[`differentiable_render`](@ref) with explicit parametric inputs.

Pass a [`SoftRenderSceneWorkspace`](@ref) to reuse scene-extraction and render
buffers. Its returned image is overwritten by the next render that reuses the
same workspace and dimensions; copy the image to retain it.
"""
function soft_render_scene(scene::Scene, camera::AbstractCamera,
                           width::Int, height::Int;
                           sigma=1.0, gamma=1.0, workspace=nothing)
    # The soft rasterizer blends every pixel with one background colour.
    _scene_background_texture(scene) === nothing || throw(ArgumentError(
        "soft_render_scene composites over a single background colour and does not draw a " *
        "texture or CubeTexture scene background; set scene.background to a Color3"))
    config = SoftRasterizerConfig(sigma=sigma, gamma=gamma,
                                  bg_color=getfield(scene, :background))

    proj = projection_matrix(camera)
    camera_position, camera_target, camera_up = _camera_world_pose(camera)
    view = view_matrix(camera)
    vp = proj * view
    ortho_dir = camera isa OrthographicCamera ?
        _camera_backward_from_view(view) : nothing

    scene_workspace = workspace isa SoftRenderSceneWorkspace ? workspace : nothing
    _update_scene_lods!(scene, camera)
    # One traversal computes every world matrix (three.js updateMatrixWorld
    # once per frame) instead of a walk to the root per object.
    meshes = scene_workspace === nothing ? Mesh[] : scene_workspace.meshes
    mesh_worlds = scene_workspace === nothing ? Mat4{Float64}[] : scene_workspace.mesh_worlds
    instanced = scene_workspace === nothing ? InstancedMesh[] : scene_workspace.instanced
    instanced_worlds = scene_workspace === nothing ? Mat4{Float64}[] :
        scene_workspace.instanced_worlds
    _collect_render_drawables_worlds_into!(meshes, mesh_worlds, instanced,
                                           instanced_worlds, scene)
    layer_mask = _object_layer_mask(camera)
    _filter_object_layers!(meshes, mesh_worlds, layer_mask)
    if scene_workspace === nothing
        _prepare_morph_render_meshes!(meshes)
        _append_skinned_render_meshes_worlds!(meshes, mesh_worlds, scene;
                                              layer_mask=layer_mask)
    else
        _prepare_morph_render_meshes!(meshes, scene_workspace.morph_meshes,
                                      scene_workspace.morph_positions)
        _append_skinned_render_meshes_worlds!(meshes, mesh_worlds, scene,
            scene_workspace.skinned, scene_workspace.skinned_meshes,
            scene_workspace.skinning_matrices, scene_workspace.morph_positions;
            layer_mask=layer_mask)
    end
    _prepare_displaced_render_meshes!(meshes)
    _prepare_scene_environment!(meshes, scene)
    _filter_object_layers!(instanced, instanced_worlds, layer_mask)
    for object in instanced
        _validate_instanced_mesh(object,"soft_render_scene")
    end
    kept = 0
    for index in eachindex(instanced)
        _instanced_triangle_drawable(instanced[index]) || continue
        kept += 1
        instanced[kept] = instanced[index]
        instanced_worlds[kept] = instanced_worlds[index]
    end
    resize!(instanced, kept)
    resize!(instanced_worlds, kept)
    _prepare_displaced_instances!(instanced)
    _prepare_scene_environment!(instanced, scene)
    instance_materials = scene_workspace === nothing ? _InstancedMaterialState[] : scene_workspace.instanced_materials
    _prepare_instanced_material_states!(instance_materials, instanced)
    lights = scene_workspace === nothing ? _collect_lights_into!(SceneLight[], scene, layer_mask) :
        _collect_lights_into!(scene_workspace.lights, scene, layer_mask)

    total_vertices = 0
    total_faces = 0
    max_mesh_faces = 0
    for mesh in meshes
        geo = _mesh_geometry(mesh)
        _validate_triangle_geometry_indices(geo, "soft_render_scene")
        mesh.material isa AbstractMaterial ||
            throw(ArgumentError("soft_render_scene mesh material must be an AbstractMaterial"))
        _soft_check_blending(mesh.material)
        selected = _draw_face_range(geo)
        isempty(selected) && continue
        _soft_material_draws_opaque(mesh.material, geo) || continue
        extra_vertices, mesh_faces = _soft_clip_bounds(
            length(material_clipping_planes(mesh.material))::Int, length(selected),
            _material_clip_intersection(mesh.material))
        total_vertices = _geometry_checked_add(
            total_vertices, _geometry_checked_add(geo.n_vertices, extra_vertices,
                                                  "soft_render_scene vertex count"),
            "soft_render_scene vertex count")
        total_faces = _geometry_checked_add(
            total_faces, mesh_faces, "soft_render_scene face count")
        max_mesh_faces = max(max_mesh_faces, geo.n_faces)
    end
    for object in instanced
        geo = _instanced_geometry(object)
        _validate_triangle_geometry_indices(geo,"soft_render_scene")
        _soft_check_blending(_instanced_material(object))
        _check_instanced_bump(_instanced_material(object), "soft_render_scene")
        selected = _draw_face_range(geo)
        count = length(object.instance_matrices)
        (isempty(selected) || iszero(count)) && continue
        _soft_material_draws_opaque(_instanced_material(object), geo) || continue
        extra_vertices, instance_faces = _soft_clip_bounds(
            length(material_clipping_planes(_instanced_material(object)))::Int, length(selected),
            _material_clip_intersection(_instanced_material(object)))
        vertices = _geometry_checked_mul(
            _geometry_checked_add(geo.n_vertices, extra_vertices, "soft_render_scene instance vertex count"),
            count,"soft_render_scene instance vertex count")
        faces = _geometry_checked_mul(instance_faces,count,"soft_render_scene instance face count")
        total_vertices = _geometry_checked_add(total_vertices,vertices,"soft_render_scene vertex count")
        total_faces = _geometry_checked_add(total_faces,faces,"soft_render_scene face count")
        max_mesh_faces = max(max_mesh_faces,geo.n_faces)
    end

    soft_workspace = scene_workspace === nothing ? workspace : scene_workspace.soft
    all_verts = scene_workspace === nothing ? Vector{Vec3{Float64}}(undef, total_vertices) :
        _soft_resize_buffer!(scene_workspace.vertices, total_vertices)
    all_faces = scene_workspace === nothing ? Vector{NTuple{3,Int}}(undef, total_faces) :
        _soft_resize_buffer!(scene_workspace.faces, total_faces)
    all_colors = scene_workspace === nothing ? Vector{Color3{Float64}}(undef, total_faces) :
        _soft_resize_buffer!(scene_workspace.colors, total_faces)
    face_colors = scene_workspace === nothing ? Vector{Color3{Float64}}(undef, max_mesh_faces) :
        _soft_resize_buffer!(scene_workspace.face_colors, max_mesh_faces)
    vert_offset = 0
    face_offset = 0

    for (mesh, world_mat) in zip(meshes, mesh_worlds)
        geo = _mesh_geometry(mesh)
        _soft_material_draws_opaque(mesh.material, geo) || continue
        vert_offset,face_offset = _soft_append_geometry!(all_verts,all_faces,all_colors,face_colors,
            geo,world_mat,mesh.material,lights,camera_position,view,ortho_dir,vert_offset,face_offset)
    end
    for (slot,object) in pairs(instanced)
        geo = _instanced_geometry(object)
        isempty(_draw_face_range(geo)) && continue
        _soft_material_draws_opaque(_instanced_material(object), geo) || continue
        materials = _instanced_materials!(instance_materials,slot,object,
            _instanced_material(object),object.instance_colors)
        vert_offset,face_offset = _soft_append_instances!(all_verts,all_faces,all_colors,face_colors,
            object,instanced_worlds[slot],materials,lights,camera_position,view,ortho_dir,
            vert_offset,face_offset)
    end
    # Side culling and clipping can leave fewer vertices and faces than the
    # upper bounds allocated above.
    _soft_resize_buffer!(all_verts, vert_offset)
    _soft_resize_buffer!(all_faces, face_offset)
    _soft_resize_buffer!(all_colors, face_offset)

    soft_render(all_verts, all_faces, all_colors, vp, width, height, config;
                workspace=soft_workspace)
end

"""
    differentiable_render(params, setup_fn, width, height;
                          sigma=1.0, gamma=1.0, workspace=nothing)

Render an image from explicit parameters. `setup_fn(params)` returns
`(vertices, faces, face_colors, view_proj, bg_color)`. Preserve the parameter
scalar type in these values when differentiating with ForwardDiff or `ADVar`;
converting a differentiated value to `Float64` discards its derivative.

This function delegates to [`soft_render`](@ref). `workspace` follows the
[`SoftRenderWorkspace`](@ref) ownership and scalar-type rules. The function does
not mutate a scene or camera on the caller's behalf.
"""
function differentiable_render(params::AbstractVector{T},
                               setup_fn::Function,
                               width::Int, height::Int;
                               sigma=1.0, gamma=1.0,
                               workspace=nothing) where T
    # setup_fn returns (vertices, faces, face_colors, view_proj, bg_color)
    vertices, faces, face_colors, vp, bg = setup_fn(params)
    config = SoftRasterizerConfig(sigma=sigma, gamma=gamma, bg_color=bg)
    soft_render(vertices, faces, face_colors, vp, width, height, config;
                workspace=workspace)
end
