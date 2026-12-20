# --------------------------------------------------------------------------
# High-dimensional differentiable rendering: gradients of the soft rasterizer
# with respect to vertex positions and per-face colors ("differentiable
# textures"), plus optimization helpers. The render functions preserve scalar
# types for ForwardDiff and the package's ADVar reverse engine. The optimization
# convenience functions use inverse_render_adam's default gradient method.
# --------------------------------------------------------------------------

# Promote a Mat4 to element type T so AD duals flow through projection.
@inline _promote_mat4(vp::Mat4{T}, ::Type{T}) where {T} = vp
@inline _promote_mat4(vp::Mat4{S}, ::Type{T}) where {S,T} =
    convert(Mat4{T}, vp)

struct _FlatVec3Params{T,P<:AbstractVector{T}} <: AbstractVector{Vec3{T}}
    p::P
    n::Int
end

Base.IndexStyle(::Type{<:_FlatVec3Params}) = IndexLinear()
Base.size(v::_FlatVec3Params) = (v.n,)
@inline function Base.getindex(v::_FlatVec3Params{T}, i::Int) where {T}
    @boundscheck 1 <= i <= v.n || throw(BoundsError(v, i))
    @inbounds return Vec3{T}(v.p[3i - 2], v.p[3i - 1], v.p[3i])
end

struct _FlatColorParams{T,P<:AbstractVector{T}} <: AbstractVector{Color3{T}}
    p::P
    n::Int
end

Base.IndexStyle(::Type{<:_FlatColorParams}) = IndexLinear()
Base.size(v::_FlatColorParams) = (v.n,)
@inline function Base.getindex(v::_FlatColorParams{T}, i::Int) where {T}
    @boundscheck 1 <= i <= v.n || throw(BoundsError(v, i))
    @inbounds return Color3{T}(v.p[3i - 2], v.p[3i - 1], v.p[3i])
end

struct _PromotedVec3Vector{T,V<:AbstractVector} <: AbstractVector{Vec3{T}}
    data::V
end

Base.IndexStyle(::Type{<:_PromotedVec3Vector}) = IndexLinear()
Base.size(v::_PromotedVec3Vector) = size(v.data)
@inline function Base.getindex(v::_PromotedVec3Vector{T}, i::Int) where {T}
    x = v.data[i]
    return Vec3{T}(T(x.x), T(x.y), T(x.z))
end

struct _PromotedColorVector{T,V<:AbstractVector} <: AbstractVector{Color3{T}}
    data::V
end

Base.IndexStyle(::Type{<:_PromotedColorVector}) = IndexLinear()
Base.size(v::_PromotedColorVector) = size(v.data)
@inline function Base.getindex(v::_PromotedColorVector{T}, i::Int) where {T}
    x = v.data[i]
    return Color3{T}(T(x.r), T(x.g), T(x.b))
end

@inline _promote_vec3_source(vertices::AbstractVector{Vec3{T}}, ::Type{T}) where {T} =
    vertices
@inline _promote_vec3_source(vertices::AbstractVector, ::Type{T}) where {T} =
    _PromotedVec3Vector{T,typeof(vertices)}(vertices)

@inline _promote_color_source(colors::AbstractVector{Color3{T}}, ::Type{T}) where {T} =
    colors
@inline _promote_color_source(colors::AbstractVector, ::Type{T}) where {T} =
    _PromotedColorVector{T,typeof(colors)}(colors)

function _render_workspace_for_type(workspace, cache::Base.RefValue{Any},
                                    ::Type{T}) where {T}
    workspace === nothing && return nothing
    if workspace === :auto
        cached = cache[]
        cached isa SoftRenderWorkspace{T} && return cached
        cached = SoftRenderWorkspace{T}()
        cache[] = cached
        return cached
    end
    return workspace
end

function _max_face_vertex_index(faces)
    max_index = 0
    for face in faces
        i1, i2, i3 = face
        (i1 >= 1 && i2 >= 1 && i3 >= 1) ||
            throw(ArgumentError("faces must use positive 1-based vertex indices"))
        max_index = max(max_index, i1, i2, i3)
    end
    return max_index
end

"""
    vertex_render_fn(faces, face_colors, vp, W, H; sigma, gamma, bg, workspace)

Return a closure `p -> image` where `p` is a flat vector of vertex positions
`[x1,y1,z1, x2,...]`. Differentiable w.r.t. `p` (vertex-position gradients).
The one-based input must contain three coordinates per vertex through the
largest face index. Keep the topology fixed. Pass `workspace=:auto` to reuse
an image matching the promoted rendering type, or supply a matching
`SoftRenderWorkspace{T}()`. The next call may overwrite the returned image.
"""
function vertex_render_fn(faces, face_colors, vp::Mat4, W::Int, H::Int;
                          sigma=1.0, gamma=1.0, bg=Color3(0.0,0.0,0.0),
                          workspace=nothing)
    expected_vertices = _max_face_vertex_index(faces)
    length(face_colors) == length(faces) ||
        throw(ArgumentError("vertex_render_fn face_colors length must match faces length"))
    expected_params = _render_checked_mul(3, expected_vertices, "vertex_render_fn parameter count")
    workspace_cache = Ref{Any}(nothing)
    return function (p)
        length(p) == expected_params ||
            throw(ArgumentError("vertex_render_fn parameter length must be 3 * maximum face index ($expected_params); got $(length(p))"))
        Base.require_one_based_indexing(p)
        T = eltype(p)
        verts = _FlatVec3Params{T,typeof(p)}(p, expected_vertices)
        cfg = SoftRasterizerConfig(sigma=sigma, gamma=gamma, bg_color=bg)
        R = promote_type(T, typeof(cfg.sigma))
        cols = _promote_color_source(face_colors, R)
        soft_render(verts, faces, cols, _promote_mat4(vp, R), W, H, cfg;
                    workspace=_render_workspace_for_type(workspace, workspace_cache, R))
    end
end

"""
    color_render_fn(vertices, faces, vp, W, H; sigma, gamma, bg, workspace)

Return a closure `p -> image` where `p` is a flat vector of per-face RGB colors
`[r1,g1,b1, r2,...]`. Differentiable w.r.t. `p` (a differentiable texture/colour
field over the surface).
The one-based input must contain three values for each original face. Keep
the topology fixed. Pass `workspace=:auto` to reuse an image matching the
promoted rendering type, or supply a matching `SoftRenderWorkspace{T}()`.
The next call may overwrite the returned image.
"""
function color_render_fn(vertices, faces, vp::Mat4, W::Int, H::Int;
                         sigma=1.0, gamma=1.0, bg=Color3(0.0,0.0,0.0),
                         workspace=nothing)
    _max_face_vertex_index(faces) <= length(vertices) ||
        throw(ArgumentError("color_render_fn faces must reference vertices"))
    n_faces = length(faces)
    expected_params = _render_checked_mul(3, n_faces, "color_render_fn parameter count")
    workspace_cache = Ref{Any}(nothing)
    return function (p)
        length(p) == expected_params ||
            throw(ArgumentError("color_render_fn parameter length must be 3 * number of faces ($expected_params); got $(length(p))"))
        Base.require_one_based_indexing(p)
        # The flat view must match the checked parameter count even if the
        # caller has resized the original face vector since construction.
        T = eltype(p)
        cols = _FlatColorParams{T,typeof(p)}(p, n_faces)
        cfg = SoftRasterizerConfig(sigma=sigma, gamma=gamma, bg_color=bg)
        R = promote_type(T, typeof(cfg.sigma))
        verts = _promote_vec3_source(vertices, R)
        soft_render(verts, faces, cols, _promote_mat4(vp, R), W, H, cfg;
                    workspace=_render_workspace_for_type(workspace, workspace_cache, R))
    end
end

"""
    optimize_vertices(initial, faces, face_colors, vp, target; ...)

Adam optimization of a flat vertex-position vector to match `target`. Returns
`(optimized_params, loss_history)`.
Uses an internal workspace by default because intermediate renders are consumed
immediately by the loss function.
"""
function optimize_vertices(initial::Vector{Float64}, faces, face_colors, vp::Mat4,
                           target::Array{Float64,3}; W::Int, H::Int,
                           sigma=1.0, gamma=1.0, lr=0.05, n_iters=50,
                           verbose=false, workspace=:auto)
    rf = vertex_render_fn(faces, face_colors, vp, W, H; sigma=sigma, gamma=gamma,
                          workspace=workspace)
    inverse_render_adam(initial, target, rf, loss_mse; lr=lr, n_iters=n_iters, verbose=verbose)
end

"""
    optimize_face_colors(initial, vertices, faces, vp, target; ...)

Adam optimization of a flat per-face colour vector to match `target` — a
differentiable-texture demo. Returns `(optimized_params, loss_history)`.
Uses an internal workspace by default because intermediate renders are consumed
immediately by the loss function.
"""
function optimize_face_colors(initial::Vector{Float64}, vertices, faces, vp::Mat4,
                              target::Array{Float64,3}; W::Int, H::Int,
                              sigma=1.0, gamma=1.0, lr=0.05, n_iters=50,
                              verbose=false, workspace=:auto)
    rf = color_render_fn(vertices, faces, vp, W, H; sigma=sigma, gamma=gamma,
                         workspace=workspace)
    inverse_render_adam(initial, target, rf, loss_mse; lr=lr, n_iters=n_iters, verbose=verbose)
end

# ==========================================================================
# Fused reverse-mode rule for the soft rasterizer's pixel stage.
#
# Recording every per-pixel, per-face scalar operation on the ADVar tape costs
# on the order of a hundred tape nodes per face-pixel pair. Instead, the
# screen-space triangles (projection, clipping, depth logits) stay on the tape,
# the pixel stage is evaluated once in Float64, and each image channel becomes
# a leaf node. A fused pullback then propagates the image adjoint to the
# triangle coordinates, colours, depth logits, sigma, gamma, eps and background.
#
# The pullback differentiates the formulas the generic ADVar path records
# (`_soft_pixel_color` with the generic `point_line_distance` and
# `point_segment_distance` methods), including its branch choices: the first
# argument wins ties of `min`, clamped segment parameters are constant, the
# `max(len, 1e-20)` floor is constant below the floor, and relative depth
# weights that are exactly one (ties) or underflowed are constant. Image values
# are those of the Float64 renderer.
# ==========================================================================

@inline _soft_ad_add!(range, target::ADVar, value) =
    (iszero(value) || _ad_add_adjoint!(range, target, value); nothing)
@inline _soft_ad_add!(range, ::Real, value) = nothing

@inline _soft_primal_triangle(t::_SoftScreenTriangle{ADVar}) =
    _SoftScreenTriangle{Float64}(
        Vec3(t.s1.x.val, t.s1.y.val, t.s1.z.val),
        Vec3(t.s2.x.val, t.s2.y.val, t.s2.z.val),
        Vec3(t.s3.x.val, t.s3.y.val, t.s3.z.val),
        Color3(t.color.r.val, t.color.g.val, t.color.b.val),
        t.depth.val, t.logit.val,
        t.min_x, t.max_x, t.min_y, t.max_y, t.area.val, t.valid)

# Generic `point_line_distance` value and its gradient w.r.t. (ax, ay, bx, by).
@inline function _soft_line_distance_gradient(px::Float64, py::Float64,
                                              ax::Float64, ay::Float64,
                                              bx::Float64, by::Float64,
                                              interior_negative::Bool)
    dx = bx - ax
    dy = by - ay
    len = hypot(dx, dy)
    qx = px - ax
    qy = py - ay
    numerator = qx * dy - qy * dx
    floor_len = max(len, 1e-20)
    d = abs(numerator) / floor_len
    # A point exactly on the line counts as inside the triangle, so it takes
    # the derivative of the interior side (`_soft_inside_line_distance`).
    negative = numerator < 0 || (numerator == 0 && interior_negative)
    numerator_bar = (negative ? -1.0 : 1.0) / floor_len
    len_bar = len >= 1e-20 ? -d / floor_len : 0.0
    hx, hy = _scaled_hypot_partials(dx, dy)
    dx_bar = -numerator_bar * qy + len_bar * hx
    dy_bar = numerator_bar * qx + len_bar * hy
    qx_bar = numerator_bar * dy
    qy_bar = -numerator_bar * dx
    return d, -qx_bar - dx_bar, -qy_bar - dy_bar, dx_bar, dy_bar
end

# Generic `point_segment_distance` value and its gradient w.r.t. (ax, ay, bx, by).
@inline function _soft_segment_distance_gradient(px::Float64, py::Float64,
                                                 ax::Float64, ay::Float64,
                                                 bx::Float64, by::Float64)
    dx = bx - ax
    dy = by - ay
    len_sq = dx^2 + dy^2
    if len_sq < 1e-20
        rx = px - ax
        ry = py - ay
        dist = sqrt(rx^2 + ry^2 + 1e-12)
        return dist, -rx / dist, -ry / dist, 0.0, 0.0
    end
    qx = px - ax
    qy = py - ay
    t_raw = (qx * dx + qy * dy) / len_sq
    clamped = t_raw > 1.0 || t_raw < 0.0
    t = clamp(t_raw, 0.0, 1.0)
    rx = px - (ax + t * dx)
    ry = py - (ay + t * dy)
    dist = sqrt(rx^2 + ry^2 + 1e-12)
    proj_x_bar = -rx / dist
    proj_y_bar = -ry / dist
    ax_bar = proj_x_bar
    ay_bar = proj_y_bar
    dx_bar = proj_x_bar * t
    dy_bar = proj_y_bar * t
    if !clamped
        t_bar = proj_x_bar * dx + proj_y_bar * dy
        numerator_bar = t_bar / len_sq
        len_sq_bar = -t_bar * t_raw / len_sq
        ax_bar -= numerator_bar * dx
        ay_bar -= numerator_bar * dy
        dx_bar += numerator_bar * qx + len_sq_bar * 2dx
        dy_bar += numerator_bar * qy + len_sq_bar * 2dy
    end
    return dist, ax_bar - dx_bar, ay_bar - dy_bar, dx_bar, dy_bar
end

# Index chosen by the generic three-argument `min` (ties keep the earlier
# argument; NaN propagates from the earlier argument).
@inline function _soft_min3_index(d1::Float64, d2::Float64, d3::Float64)
    first = d1 <= d2 || isnan(d1)
    m12 = first ? d1 : d2
    (m12 <= d3 || isnan(m12)) && return first ? 1 : 2
    return 3
end

# Value of the generic `_signed_distance_to_triangle_area` and its gradient
# w.r.t. (ax, ay, bx, by, cx, cy).
@inline function _soft_signed_distance_gradient(px::Float64, py::Float64,
                                                ax::Float64, ay::Float64,
                                                bx::Float64, by::Float64,
                                                cx::Float64, cy::Float64,
                                                area::Float64)
    abs(area) < 1e-20 && return -1e10, 0.0, 0.0, 0.0, 0.0, 0.0, 0.0
    w0 = edge_function(bx, by, cx, cy, px, py) / area
    w1 = edge_function(cx, cy, ax, ay, px, py) / area
    w2 = edge_function(ax, ay, bx, by, px, py) / area
    inside = w0 >= 0 && w1 >= 0 && w2 >= 0
    if inside
        interior_negative = area < 0
        d1, a1x, a1y, b1x, b1y = _soft_line_distance_gradient(px, py, ax, ay, bx, by, interior_negative)
        d2, a2x, a2y, b2x, b2y = _soft_line_distance_gradient(px, py, bx, by, cx, cy, interior_negative)
        d3, a3x, a3y, b3x, b3y = _soft_line_distance_gradient(px, py, cx, cy, ax, ay, interior_negative)
    else
        d1, a1x, a1y, b1x, b1y = _soft_segment_distance_gradient(px, py, ax, ay, bx, by)
        d2, a2x, a2y, b2x, b2y = _soft_segment_distance_gradient(px, py, bx, by, cx, cy)
        d3, a3x, a3y, b3x, b3y = _soft_segment_distance_gradient(px, py, cx, cy, ax, ay)
    end
    sign = inside ? 1.0 : -1.0
    value = sign * min(d1, d2, d3)
    selected = _soft_min3_index(d1, d2, d3)
    if selected == 1      # edge a -> b
        return value, sign * a1x, sign * a1y, sign * b1x, sign * b1y, 0.0, 0.0
    elseif selected == 2  # edge b -> c
        return value, 0.0, 0.0, sign * a2x, sign * a2y, sign * b2x, sign * b2y
    end
    return value, sign * b3x, sign * b3y, 0.0, 0.0, sign * a3x, sign * a3y  # c -> a
end

# Adjoint of the degeneracy fade s(t) = t^2 (3 - 2t), t = |A| / ε, where
# A = edge_function(s1, s2, s3) = (x3 - x1)(y2 - y1) - (y3 - y1)(x2 - x1).
@inline function _soft_ad_fade_pullback!(acc, scalars, fi::Int,
                                         tri::_SoftScreenTriangle{Float64},
                                         ε::Float64, fade_bar)
    area = tri.area
    t = abs(area) / ε
    t_bar = fade_bar * (6.0 * t * (1.0 - t))
    iszero(t_bar) && return nothing
    area_bar = (area < 0 ? -t_bar : t_bar) / ε
    scalars.eps -= t_bar * (t / ε)
    return _soft_ad_area_pullback!(acc, fi, tri, area_bar)
end

@inline function _soft_ad_area_pullback!(acc, fi::Int, tri, area_bar)
    x1 = tri.s1.x; y1 = tri.s1.y
    x2 = tri.s2.x; y2 = tri.s2.y
    x3 = tri.s3.x; y3 = tri.s3.y
    @inbounds begin
        acc[1, fi] += area_bar * (y3 - y2)
        acc[2, fi] += area_bar * (x2 - x3)
        acc[3, fi] -= area_bar * (y3 - y1)
        acc[4, fi] += area_bar * (x3 - x1)
        acc[5, fi] += area_bar * (y2 - y1)
        acc[6, fi] -= area_bar * (x2 - x1)
    end
    return nothing
end

# Relative depth weight (see `_soft_relative_depth_weight`), its scaled delta,
# and whether it depends on its inputs; constant results carry no derivative.
@inline function _soft_relative_weight_state(nearest::Float64, depth::Float64,
                                             gamma::Float64)
    delta = depth - nearest
    scaled = delta / gamma
    isfinite(scaled) || return 0.0, scaled, false
    weight = exp(-scaled)
    iszero(weight) && return 0.0, scaled, false
    return weight, scaled, true
end

@inline _soft_ad_project_color(c, gr, gg, gb) = gr * c.r + gg * c.g + gb * c.b

@inline function _soft_ad_color_difference(a, b, gr::Float64, gg::Float64, gb::Float64)
    dr, dg, db = a.r - b.r, a.g - b.g, a.b - b.b
    pr, pg, pb = gr * dr, gg * dg, gb * db
    difference = pr + pg + pb
    if !isfinite(difference) || _ad_preserve_range(pr, gr, dr) ||
       _ad_preserve_range(pg, gg, dg) || _ad_preserve_range(pb, gb, db)
        return nothing
    end
    return difference
end

@inline _soft_ad_color_difference(a, b, gr::_ADWide, gg::_ADWide, gb::_ADWide) =
    gr * (_ADWide(a.r) - b.r) + gg * (_ADWide(a.g) - b.g) + gb * (_ADWide(a.b) - b.b)

@inline _soft_ad_decay_term(delta, gamma, factors, power, divisor) =
    _soft_decay_term(delta, gamma, factors, power, divisor)

function _soft_ad_decay_term(delta::Float64, gamma::Float64,
                             factors::Tuple{_ADWide,Vararg{Float64}},
                             power::Int, divisor::Float64)
    scaled = delta / gamma
    (!isfinite(scaled) || any(iszero, factors)) && return zero(_ADWide)
    result = first(factors)
    for factor in Base.tail(factors)
        result *= factor
    end
    for _ in 1:power
        result /= gamma
    end
    return _ad_wide_scale_decay(result / divisor, -scaled)
end

@inline function _soft_screen_depth(a::ADVar, b::ADVar, c::ADVar)
    # Keep the scaled mean's primal rounding and record the linear derivative
    # directly. Rescaling by a subnormal depth otherwise records 1 / scale
    # before that factor can cancel in the pullback.
    value = _mean3_scaled(a.val, b.val, c.val)
    pair = _ad_record(value, (a, b), (1.0 / 3.0, 1.0 / 3.0))
    return _ad_record(value, (pair, c), (1.0, 1.0 / 3.0))
end

@inline function _soft_sigmoid_derivative(x::Float64)
    tail = exp(-abs(x))
    one_plus = 1.0 + tail
    return tail / (one_plus * one_plus)
end

# c̄_f δ for a derivative δ <= c_f of a face's coverage, at a pixel with several
# covering faces (`_soft_ad_pixel_pullback!`). With color_diff = ḡ·(colour_f -
# colour) and floor_bar = w̄_bg eps S / C, this is the colour term plus the
# floor's terms through S and C, (w̄_bg eps / C) d_f δ - (w̄_bg eps S / C²) δ.
# When the floor's surface term cancels in `color_diff`, only its C term remains.
# Each quotient is at most 1: d_f δ <= w_f <= S <= denom and δ <= c_f <= C.
@inline function _soft_ad_coverage_term(color_diff, floor_bar, depth_weight, δ,
        denom, total, coverage_sum, floor_cancelled)
    change = depth_weight * δ
    floor_surface = floor_cancelled ? 0.0 : change / total
    return color_diff * (change / denom) + floor_bar * (floor_surface - δ / coverage_sum)
end

mutable struct _SoftADScalarAdjoints{T}
    sigma::T
    gamma::T
    gamma_tail::T
    eps::T
    background_logit::T
    bg_r::T
    bg_g::T
    bg_b::T
end

@inline _soft_ad_scalars_finite(s::_SoftADScalarAdjoints) =
    all(isfinite, (s.sigma, s.gamma, s.gamma_tail, s.eps, s.background_logit,
                   s.bg_r, s.bg_g, s.bg_b))

struct _SoftADPixelPullback{S,G,L}
    primal::Vector{_SoftScreenTriangle{Float64}}
    triangles::Vector{_SoftScreenTriangle{ADVar}}
    tiles::L                       # `nothing` or `_soft_build_tiles` output
    width::Int
    height::Int
    sigma::S
    gamma::G
    eps::ADVar
    bg::Color3{ADVar}
    background_logit::ADVar
    use_relative_depth::Bool
    first_output::Int
end

function _soft_max_candidates(tiles, n_screen_tris::Int)
    tiles === nothing && return n_screen_tris
    offsets = tiles[1]
    longest = 0
    @inbounds for t in 1:(length(offsets) - 1)
        longest = max(longest, offsets[t + 1] - offsets[t])
    end
    return longest
end

function (pullback::_SoftADPixelPullback)(tape::Vector{ADVar}, range::_ADRangeState)
    if range.adjoints === nothing || isempty(range.adjoints)
        return _soft_ad_pullback!(Float64, pullback, tape, range)
    end
    return _soft_ad_pullback!(_ADWide, pullback, tape, range)
end

@inline _soft_ad_seed(::Type{Float64}, range, node::ADVar) = node.adj
@inline _soft_ad_seed(::Type{_ADWide}, range, node::ADVar) = _ad_as_wide(_ad_adjoint(range, node))

function _soft_ad_pullback!(::Type{T}, pullback::_SoftADPixelPullback,
                            tape::Vector{ADVar}, range::_ADRangeState) where {T}
    primal = pullback.primal
    n = length(primal)
    tiles = pullback.tiles
    use_relative = pullback.use_relative_depth
    σ = Float64(_primal_value(pullback.sigma))
    γ = Float64(_primal_value(pullback.gamma))
    ε = pullback.eps.val
    bg = Color3(pullback.bg.r.val, pullback.bg.g.val, pullback.bg.b.val)
    background_logit = pullback.background_logit.val
    # Per triangle: six projected coordinates, RGB, and the logit or
    # relative depth numerator. The extra relative-only row holds direct
    # derivatives from weights whose primal value rounded to zero.
    acc = zeros(T, use_relative ? 11 : 10, n)
    z = zero(T)
    scalars = _SoftADScalarAdjoints(z, z, z, z, z, z, z, z)
    capacity = _soft_max_candidates(tiles, n)
    faces = Vector{Int}(undef, capacity)
    xs = Vector{Float64}(undef, capacity)
    coverages = Vector{Float64}(undef, capacity)
    faded = Vector{Bool}(undef, capacity)
    depth_weights = Vector{Float64}(undef, capacity)
    weights = Vector{Float64}(undef, capacity)
    distance_grads = Matrix{Float64}(undef, 6, capacity)
    gamma_is_ad = pullback.gamma isa ADVar
    position = pullback.first_output
    @inbounds for py in 1:pullback.height, px in 1:pullback.width
        g_r = _soft_ad_seed(T, range, tape[position])
        g_g = _soft_ad_seed(T, range, tape[position + 1])
        g_b = _soft_ad_seed(T, range, tape[position + 2])
        position += 3
        (iszero(g_r) && iszero(g_g) && iszero(g_b)) && continue
        needs_range = _soft_ad_pixel_pullback!(acc, scalars, faces, xs, coverages, faded,
            depth_weights, weights, distance_grads, primal, tiles, n,
            px, py, g_r, g_g, g_b, σ, γ, ε, bg, background_logit,
            use_relative, gamma_is_ad)
        needs_range === true && return _soft_ad_pullback!(_ADWide, pullback, tape, range)
    end
    # A finite seed and finite HDR colors can overflow when projected onto
    # each other. No tape adjoints have been changed yet: reevaluate the same
    # pullback in the wider exponent before committing its input adjoints.
    if T === Float64 && (!all(isfinite, acc) || !_soft_ad_scalars_finite(scalars))
        return _soft_ad_pullback!(_ADWide, pullback, tape, range)
    end
    triangles = pullback.triangles
    @inbounds for fi in 1:n
        t = triangles[fi]
        _soft_ad_add!(range, t.s1.x, acc[1, fi]); _soft_ad_add!(range, t.s1.y, acc[2, fi])
        _soft_ad_add!(range, t.s2.x, acc[3, fi]); _soft_ad_add!(range, t.s2.y, acc[4, fi])
        _soft_ad_add!(range, t.s3.x, acc[5, fi]); _soft_ad_add!(range, t.s3.y, acc[6, fi])
        _soft_ad_add!(range, t.color.r, acc[7, fi])
        _soft_ad_add!(range, t.color.g, acc[8, fi])
        _soft_ad_add!(range, t.color.b, acc[9, fi])
        if use_relative
            depth_bar = _ad_plus(_ad_divided(acc[10, fi], γ), acc[11, fi])
            _soft_ad_add!(range, t.depth, depth_bar)
        else
            _soft_ad_add!(range, t.logit, acc[10, fi])
        end
    end
    gamma_bar = use_relative ? _ad_plus(_ad_divided(scalars.gamma, γ), scalars.gamma_tail) : scalars.gamma
    _soft_ad_add!(range, pullback.sigma, scalars.sigma)
    _soft_ad_add!(range, pullback.gamma, gamma_bar)
    _soft_ad_add!(range, pullback.eps, scalars.eps)
    _soft_ad_add!(range, pullback.background_logit, scalars.background_logit)
    _soft_ad_add!(range, pullback.bg.r, scalars.bg_r)
    _soft_ad_add!(range, pullback.bg.g, scalars.bg_g)
    _soft_ad_add!(range, pullback.bg.b, scalars.bg_b)
    return nothing
end

function _soft_ad_pixel_pullback!(acc, scalars, faces, xs, coverages, faded,
        depth_weights, weights, distance_grads, primal, tiles, n::Int,
        px::Int, py::Int, g_r, g_g, g_b,
        σ::Float64, γ::Float64, ε::Float64,
        bg::Color3{Float64}, background_logit::Float64,
        use_relative::Bool, gamma_is_ad::Bool)
    cx = _soft_pixel_center(Float64, px)
    cy = _soft_pixel_center(Float64, py)
    face_lo, face_hi = _soft_pixel_face_range(tiles, n, px, py)
    # Pass 1: stabilizing maximum logit (or minimum depth) and its owner over
    # all candidates; pass 2 may move both to the covering faces.
    m = background_logit
    owner = 0
    @inbounds for k in face_lo:face_hi
        fi = _soft_pixel_face(tiles, k)
        tri = primal[fi]
        _soft_covers(tri, px, py) || continue
        if use_relative
            tri.depth < m && (m = tri.depth; owner = fi)
        else
            tri.logit > m && (m = tri.logit; owner = fi)
        end
    end
    count = 0
    total = 0.0
    coverage_sum = 0.0
    covering = 0
    average = Color3(0.0, 0.0, 0.0)
    # Reference over the faces with non-zero coverage (see `_soft_pixel_color`).
    covered = false
    reference = background_logit
    reference_owner = 0
    # Pass 2: the forward weights, recorded per covering face.
    @inbounds for k in face_lo:face_hi
        fi = _soft_pixel_face(tiles, k)
        tri = primal[fi]
        _soft_covers(tri, px, py) || continue
        d, gax, gay, gbx, gby, gcx, gcy = _soft_signed_distance_gradient(
            cx, cy, tri.s1.x, tri.s1.y, tri.s2.x, tri.s2.y,
            tri.s3.x, tri.s3.y, tri.area)
        x = d / σ
        coverage = sigmoid_approx(x)
        is_faded = _soft_is_faded(tri.area, ε)
        is_faded && (coverage *= _soft_degenerate_fade(tri.area, ε))
        if !iszero(coverage)
            covered = true
            covering += 1
            if use_relative
                tri.depth < reference && (reference = tri.depth; reference_owner = fi)
            else
                tri.logit > reference && (reference = tri.logit; reference_owner = fi)
            end
        end
        depth_weight = use_relative ?
            _soft_relative_weight_state(m, tri.depth, γ)[1] :
            exp(tri.logit - m)
        w = coverage * depth_weight
        next_total = total + w
        average = iszero(total) ? tri.color :
            _soft_weighted_lerp(_stable_color_lerp, average, tri.color, total, w, next_total)
        total = next_total
        coverage_sum += coverage
        count += 1
        faces[count] = fi
        xs[count] = x
        coverages[count] = coverage
        faded[count] = is_faded
        depth_weights[count] = depth_weight
        weights[count] = w
        distance_grads[1, count] = gax; distance_grads[2, count] = gay
        distance_grads[3, count] = gbx; distance_grads[4, count] = gby
        distance_grads[5, count] = gcx; distance_grads[6, count] = gcy
    end
    if covered && reference_owner != owner
        # Pass 3 of `_soft_pixel_color`: the pass-1 owner has zero coverage, so
        # accumulate again against the reference of the covering faces and
        # drop the zero-coverage records, in the same face order.
        m = reference
        owner = reference_owner
        kept = 0
        total = 0.0
        coverage_sum = 0.0
        average = Color3(0.0, 0.0, 0.0)
        @inbounds for j in 1:count
            coverage = coverages[j]
            iszero(coverage) && continue
            fi = faces[j]
            tri = primal[fi]
            depth_weight = use_relative ?
                _soft_relative_weight_state(m, tri.depth, γ)[1] :
                exp(tri.logit - m)
            w = coverage * depth_weight
            next_total = total + w
            average = iszero(total) ? tri.color :
                _soft_weighted_lerp(_stable_color_lerp, average, tri.color, total, w, next_total)
            total = next_total
            coverage_sum += coverage
            kept += 1
            faces[kept] = fi
            xs[kept] = xs[j]
            coverages[kept] = coverage
            faded[kept] = faded[j]
            depth_weights[kept] = depth_weight
            weights[kept] = w
            for r in 1:6
                distance_grads[r, kept] = distance_grads[r, j]
            end
        end
        count = kept
    end
    if iszero(total)
        # The pixel is exactly the background colour.
        scalars.bg_r += g_r; scalars.bg_g += g_g; scalars.bg_b += g_b
        return nothing
    end
    if _soft_needs_effective_weights(total)
        return _soft_ad_effective_pixel_pullback!(acc, scalars, faces, xs,
            coverages, faded, depth_weights, weights, distance_grads, primal,
            count, covering, m, owner, g_r, g_g, g_b, σ, γ, ε, bg,
            background_logit, use_relative, gamma_is_ad)
    end
    bg_weight, bg_scaled, bg_varies = use_relative ?
        _soft_relative_weight_state(m, 1.0, γ) :
        (exp(background_logit - m), 0.0, true)
    # Floor eps * S / C (see `_soft_pixel_color`). With one face of non-zero
    # coverage, the reference, S / C is identically 1 and the floor is eps.
    multi = covering > 1
    floor_weight = multi ? ε * (total / coverage_sum) : ε
    w_bg = bg_weight + floor_weight
    background_absorbed = multi && !iszero(bg_weight) && w_bg == floor_weight
    denom = total + w_bg
    color, surface_share, bg_share = if multi && iszero(bg_weight)
        scale = coverage_sum + ε
        (_soft_weighted_lerp(_stable_color_lerp, average, bg, coverage_sum, ε, scale),
         coverage_sum / scale, ε / scale)
    else
        interpolated = count == 1 ? average :
            _soft_weighted_lerp(_stable_color_lerp, average, bg, total, w_bg, denom)
        (interpolated, total / denom, w_bg / denom)
    end
    # Pixel P = (Σ w_f col_f + w_bg bg) / denom:  dP/dcol_f = w_f/denom,
    # dP/dw_f = (col_f - P)/denom, dP/dbg = w_bg/denom, dP/dw_bg = (bg - P)/denom.
    scalars.bg_r += g_r * bg_share
    scalars.bg_g += g_g * bg_share
    scalars.bg_b += g_b * bg_share
    bg_average_diff = _soft_ad_color_difference(bg, average, g_r, g_g, g_b)
    bg_average_diff === nothing && return true
    centered_diff = zero(g_r)
    if multi
        matching = _soft_equal_color_channels(average, bg)
        channels = (matching[1] && !iszero(g_r), matching[2] && !iszero(g_g),
                    matching[3] && !iszero(g_b))
        if any(channels) && _soft_ad_has_separated_weight(weights, count, total)
            correction = _soft_ad_centered_difference(primal, faces, weights, count,
                total, bg, channels, g_r, g_g, g_b)
            correction === nothing && return true
            centered_diff = correction
            bg_average_diff += centered_diff
        end
    end
    # Factor bg - P as (bg - A) * S / denom before P can round to bg.
    bg_diff = bg_average_diff * surface_share
    centered_pixel_diff = centered_diff * surface_share
    physical_color_delta = background_absorbed ? -bg_average_diff * (bg_weight / denom) : zero(g_r)
    # With several covering faces the denominator can be as small as S, which
    # is tiny when the reference face barely covers the pixel; then an adjoint
    # with respect to a weight or coverage alone may overflow although its
    # product with the weight or the coverage derivative is bounded. This
    # path therefore forms only bounded quotients: weight / denom, weight / S,
    # coverage derivative / C, and the floor's share of the denominator
    # floor_share = eps (S / C) / denom = eps / (C + C d_bg / S + eps).
    # With w̄_bg = bg_diff / denom, the floor adds w̄_bg eps / C to every w̄_f
    # (through S), -w̄_bg eps S / C² to every c̄_f (through C) and w̄_bg S / C to
    # eps̄; floor_bar = bg_diff floor_share = w̄_bg eps S / C.
    if multi
        floor_denominator = coverage_sum + coverage_sum * (bg_weight / total) + ε
        floor_bar = bg_diff * (ε / floor_denominator)
        scalars.eps += bg_diff / floor_denominator
        bg_weight_bar = bg_diff * (bg_weight / denom)   # w̄_bg d_bg
    else
        floor_bar = 0.0
        w_bg_bar = bg_diff / denom
        scalars.eps += w_bg_bar
        bg_weight_bar = w_bg_bar * bg_weight
    end
    # For several covering faces, write the pixel as
    # (S*A + (B + eps*S/C)*bg) / denom. Differentiate its loss with respect
    # to the face weights about the face-only average A. The floor term then
    # cancels algebraically, and faces of equal projected colour have exactly
    # zero depth derivative when B is zero. Reusing rounded RGB differences
    # and floor shares instead can leave roundoff that division by γ amplifies.
    projected_average = 0.0
    projected_background_delta = 0.0
    if use_relative && multi
        running_weight = 0.0
        @inbounds for j in 1:count
            next_weight = running_weight + weights[j]
            face_color = _soft_ad_project_color(primal[faces[j]].color, g_r, g_g, g_b)
            projected_average = iszero(running_weight) ? face_color :
                _soft_weighted_lerp(_stable_lerp, projected_average, face_color,
                                    running_weight, weights[j], next_weight)
            running_weight = next_weight
        end
        projected_background_delta =
            ((projected_average - _soft_ad_project_color(bg, g_r, g_g, g_b)) - centered_diff) *
            (bg_weight / denom)
    end
    m_bar = 0.0
    m_tail_bar = 0.0
    if use_relative
        if owner != 0 && bg_varies && !iszero(bg_weight_bar)
            scaled_bar = -bg_weight_bar
            m_bar -= scaled_bar
            gamma_is_ad && (scalars.gamma -= scaled_bar * bg_scaled)
        end
    else
        # With m held free, every weight and the floor eps * S / C scale with
        # exp(-m), so the stabilizer's total adjoint is zero (with one covering
        # face S / C is taken as the constant 1 and the owner, that face,
        # receives the eps term instead). Accumulate the individual terms
        # instead, as the recorded graph does: their rounding then cancels
        # against the per-logit adjoints, which matters when 1/γ² amplifies
        # the logit adjoints into the γ derivative.
        background_bar = bg_weight_bar
        scalars.background_logit += background_bar
        m_bar -= background_bar
    end
    @inbounds for j in 1:count
        fi = faces[j]
        tri = primal[fi]
        share = weights[j] / denom
        acc[7, fi] += g_r * share
        acc[8, fi] += g_g * share
        acc[9, fi] += g_b * share
        color_diff = count == 1 ? -bg_average_diff * bg_share :
            _soft_ad_color_difference(tri.color, color, g_r, g_g, g_b)
        color_diff === nothing && return true
        color_diff += centered_pixel_diff
        x = xs[j]
        depth_weight = depth_weights[j]
        if multi
            if iszero(color_diff) && iszero(floor_bar) && !use_relative && !background_absorbed
                continue
            end
            coverage_color = color_diff
            if background_absorbed
                # The floor shares S with the surface, so the weight derivative
                # can separate it from the smaller physical background term.
                face_to_average = _soft_ad_color_difference(tri.color, average, g_r, g_g, g_b)
                face_to_average === nothing && return true
                coverage_color = face_to_average + centered_diff + physical_color_delta
            end
            # w̄_f c_f d_f, the adjoint of the depth weight times d_f.
            weight_bar = if use_relative
                face_color = _soft_ad_project_color(tri.color, g_r, g_g, g_b)
                share * ((face_color - projected_average) + centered_diff + projected_background_delta)
            elseif background_absorbed
                coverage_color * share
            else
                color_diff * share + floor_bar * (weights[j] / total)
            end
            if faded[j]
                # coverage = sigmoid(x) * s(t), t = |A| / ε (`_soft_degenerate_fade`).
                fade = _soft_degenerate_fade(tri.area, ε)
                fade_bar = _soft_ad_coverage_term(coverage_color, floor_bar, depth_weight,
                    sigmoid_approx(x), denom, total, coverage_sum, background_absorbed)
                x_bar = _soft_ad_coverage_term(coverage_color, floor_bar, depth_weight,
                    fade * _soft_sigmoid_derivative(x), denom, total, coverage_sum, background_absorbed)
            else
                fade_bar = 0.0
                x_bar = _soft_ad_coverage_term(coverage_color, floor_bar, depth_weight,
                    _soft_sigmoid_derivative(x), denom, total, coverage_sum, background_absorbed)
            end
        else
            w_bar = color_diff / denom
            iszero(w_bar) && continue
            coverage_bar = w_bar * depth_weight
            weight_bar = (w_bar * coverages[j]) * depth_weight
            if iszero(coverage_bar)
                fade_bar = 0.0
                x_bar = 0.0
            elseif faded[j]
                fade_bar = coverage_bar * sigmoid_approx(x)
                coverage_bar *= _soft_degenerate_fade(tri.area, ε)
                x_bar = coverage_bar * _soft_sigmoid_derivative(x)
            else
                fade_bar = 0.0
                x_bar = coverage_bar * _soft_sigmoid_derivative(x)
            end
        end
        if use_relative
            if fi != owner
                if (iszero(depth_weight) || issubnormal(depth_weight)) && !iszero(coverages[j])
                    projected_diff = if multi
                        face_color = _soft_ad_project_color(tri.color, g_r, g_g, g_b)
                        (face_color - projected_average) + centered_diff + projected_background_delta
                    else
                        color_diff
                    end
                    # A derivative can survive even when its face weight
                    # rounded to zero. The quotient includes both gamma and
                    # the pixel denominator before the decay term rounds.
                    delta = tri.depth - m
                    factors = (projected_diff, coverages[j])
                    tail = _soft_ad_decay_term(delta, γ, factors, 1, denom)
                    acc[11, fi] -= tail
                    m_tail_bar += tail
                    gamma_is_ad &&
                        (scalars.gamma_tail += _soft_ad_decay_term(delta, γ, (factors..., delta), 2, denom))
                elseif !iszero(weight_bar)
                    scaled_bar = -weight_bar
                    acc[10, fi] += scaled_bar
                    m_bar -= scaled_bar
                    gamma_is_ad && (scalars.gamma -= scaled_bar * ((tri.depth - m) / γ))
                end
            end
        else
            logit_bar = weight_bar
            acc[10, fi] += logit_bar
            m_bar -= logit_bar
        end
        faded[j] && !iszero(fade_bar) &&
            _soft_ad_fade_pullback!(acc, scalars, fi, tri, ε, fade_bar)
        iszero(x_bar) && continue
        d_bar = x_bar / σ
        scalars.sigma -= x_bar * (x / σ)
        acc[1, fi] += d_bar * distance_grads[1, j]
        acc[2, fi] += d_bar * distance_grads[2, j]
        acc[3, fi] += d_bar * distance_grads[3, j]
        acc[4, fi] += d_bar * distance_grads[4, j]
        acc[5, fi] += d_bar * distance_grads[5, j]
        acc[6, fi] += d_bar * distance_grads[6, j]
    end
    if !iszero(m_bar)
        if owner == 0
            use_relative || (scalars.background_logit += m_bar)
        else
            @inbounds acc[10, owner] += m_bar
        end
    end
    if use_relative && owner != 0 && !iszero(m_tail_bar)
        @inbounds acc[11, owner] += m_tail_bar
    end
    return nothing
end

@inline function _soft_ad_has_separated_weight(weights, count, total)
    @inbounds for j in 1:count
        weight = weights[j]
        weight > 0 && total + weight == total && return true
    end
    return false
end

@noinline function _soft_ad_centered_difference(primal, faces, weights, count,
        total, bg, channels, g_r, g_g, g_b)
    zero_color = Color3(0.0, 0.0, 0.0)
    offset = zero_color
    @inbounds for j in 1:count
        offset += _soft_centered_contribution(bg, primal[faces[j]].color,
                                              weights[j] / total, channels)
    end
    return _soft_ad_color_difference(offset, zero_color, g_r, g_g, g_b)
end

# The effective-weight branch stores normalized face weights and log
# coverages in the same scratch that held the raw weights and depth factors.
# In log variables each pullback is a bounded mixture share, so no
# reciprocal of the subnormal face or coverage sum is needed.
function _soft_ad_effective_pixel_pullback!(acc, scalars, faces, xs,
        coverages, faded, coverage_logs, weights, distance_grads, primal,
        count::Int, covering::Int, reference::Float64, owner::Int,
        g_r, g_g, g_b, σ::Float64, γ::Float64, ε::Float64,
        bg::Color3{Float64}, background_logit::Float64, use_relative::Bool,
        gamma_is_ad::Bool)
    gamma = use_relative ? γ : 1.0
    face_ref = coverage_ref = -Inf
    anchor = 0
    @inbounds for j in 1:count
        iszero(coverages[j]) && continue
        tri = primal[faces[j]]
        log_c = _soft_log_coverage(xs[j], tri.area, ε)
        delta = _soft_effective_delta(tri, reference, use_relative)
        coverage_logs[j] = log_c
        log_weight = log_c - delta / gamma
        if log_weight > face_ref
            face_ref = log_weight
            anchor = j
        end
        coverage_ref = max(coverage_ref, log_c)
    end

    total = coverage_sum = 0.0
    projected_anchor = @inbounds _soft_ad_project_color(primal[faces[anchor]].color, g_r, g_g, g_b)
    projected_delta = zero(g_r)
    @inbounds for j in 1:count
        iszero(coverages[j]) && continue
        tri = primal[faces[j]]
        log_c = coverage_logs[j]
        delta = _soft_effective_delta(tri, reference, use_relative)
        weight = _soft_effective_weight(delta, gamma, log_c - face_ref)
        weights[j] = weight
        coverage_sum += exp(log_c - coverage_ref)
        iszero(weight) && continue
        if j != anchor
            projection = _soft_ad_project_color(tri.color, g_r, g_g, g_b)
            projected_delta += (projection - projected_anchor) * weight
        end
        total += weight
    end
    projected_delta /= total
    bg_delta = _soft_effective_background_delta(reference, background_logit, use_relative)
    mix = _soft_effective_mix(face_ref + log(total), coverage_ref + log(coverage_sum),
                              bg_delta, gamma, ε, covering)
    scalars.bg_r += g_r * mix.background
    scalars.bg_g += g_g * mix.background
    scalars.bg_b += g_b * mix.background

    # A is the normalized face average. With F = eps*S/C and physical
    # background B, changing a face weight moves A and changes the mix
    # only against B. With one face, F is independent and joins B here.
    bg_difference = (_soft_ad_project_color(bg, g_r, g_g, g_b) - projected_anchor) -
                    projected_delta
    log_eps_bar = bg_difference * (mix.surface * mix.floor)
    scalars.eps += log_eps_bar / ε
    multi = covering > 1
    weight_bg_delta = bg_difference * (multi ? mix.physical : mix.background)
    bg_phase_bar = bg_difference * (mix.surface * mix.physical)
    reference_bar = zero(g_r)
    reference_tail = zero(g_r)
    if use_relative
        if owner != 0 && !iszero(bg_phase_bar)
            reference_bar += bg_phase_bar
            gamma_is_ad && (scalars.gamma += bg_phase_bar * (bg_delta / γ))
        end
    else
        scalars.background_logit += bg_phase_bar
        reference_bar -= bg_phase_bar
    end

    @inbounds for j in 1:count
        iszero(coverages[j]) && continue
        fi = faces[j]
        tri = primal[fi]
        weight = weights[j]
        share = mix.surface * (weight / total)
        acc[7, fi] += g_r * share
        acc[8, fi] += g_g * share
        acc[9, fi] += g_b * share
        projection = _soft_ad_project_color(tri.color, g_r, g_g, g_b)
        weight_color = ((projection - projected_anchor) - projected_delta) - weight_bg_delta
        phase_bar = weight_color * share
        if fi != owner
            if use_relative
                delta = _soft_effective_delta(tri, reference, true)
                if !iszero(phase_bar)
                    acc[10, fi] -= phase_bar
                    reference_bar += phase_bar
                    gamma_is_ad && (scalars.gamma += phase_bar * (delta / γ))
                elseif iszero(weight) && !iszero(weight_color)
                    offset = coverage_logs[j] - mix.log_denominator
                    tail = weight_color * _soft_shifted_decay_term(delta, γ, offset, (), 1)
                    acc[11, fi] -= tail
                    reference_tail += tail
                    gamma_is_ad && (scalars.gamma_tail += weight_color *
                        _soft_shifted_decay_term(delta, γ, offset, (delta,), 2))
                end
            else
                acc[10, fi] += phase_bar
                reference_bar -= phase_bar
            end
        end
        coverage_bar = phase_bar
        if multi
            coverage_bar -= log_eps_bar * (exp(coverage_logs[j] - coverage_ref) / coverage_sum)
        end
        iszero(coverage_bar) && continue
        if faded[j]
            t = abs(tri.area) / ε
            # t*s'(t)/s(t) for s(t)=t^2(3-2t) stays finite near zero.
            area_elasticity = 6 * (1 - t) / (3 - 2t)
            fade_bar = coverage_bar * area_elasticity
            _soft_ad_area_pullback!(acc, fi, tri, fade_bar / tri.area)
            scalars.eps -= fade_bar / ε
        end
        x = xs[j]
        x_bar = coverage_bar * sigmoid_approx(-x)
        iszero(x_bar) && continue
        d_bar = x_bar / σ
        scalars.sigma -= x_bar * (x / σ)
        for i in 1:6
            acc[i, fi] += d_bar * distance_grads[i, j]
        end
    end
    if owner != 0
        @inbounds acc[10, owner] += reference_bar
        use_relative && (@inbounds acc[11, owner] += reference_tail)
    elseif !use_relative
        scalars.background_logit += reference_bar
    end
    return nothing
end

@inline _soft_depends(x::Real) = x isa ADVar && x.dep
@inline _soft_depends(c::Color3{ADVar}) = c.r.dep || c.g.dep || c.b.dep
@inline _soft_depends(p::Vec3{ADVar}) = p.x.dep || p.y.dep || p.z.dep
@inline _soft_depends(t::_SoftScreenTriangle{ADVar}) =
    _soft_depends(t.s1) || _soft_depends(t.s2) || _soft_depends(t.s3) ||
    _soft_depends(t.color) || t.depth.dep || t.area.dep || t.logit.dep

function _soft_render_screen(::Type{ADVar}, screen_tris, n_screen_tris::Int,
                             W::Int, H::Int, σ, γ, bg::Color3{ADVar}, eps::ADVar,
                             use_relative_depth::Bool, workspace)
    active = _soft_depends(σ) || _soft_depends(γ) || eps.dep || _soft_depends(bg)
    primal = Vector{_SoftScreenTriangle{Float64}}(undef, n_screen_tris)
    @inbounds for fi in 1:n_screen_tris
        primal[fi] = _soft_primal_triangle(screen_tris[fi])
        active = active || _soft_depends(screen_tris[fi])
    end
    recording = active && _ad_recording()
    leaf = active ? _ad_dependent_leaf : _ad_constant
    tiles = n_screen_tris <= _SOFT_DIRECT_SCAN_MAX ? nothing :
        _soft_build_tiles(primal, n_screen_tris, W, H, nothing)
    # Recorded before the image leaves so the sweep reaches it after the pullback.
    background_logit = use_relative_depth ? one(ADVar) : -one(ADVar) / γ
    σ_value = Float64(_primal_value(σ))
    γ_value = Float64(_primal_value(γ))
    eps_value = eps.val
    bg_value = Color3(bg.r.val, bg.g.val, bg.b.val)
    background_value = background_logit.val
    image = workspace === nothing ? Array{ADVar}(undef, H, W, 3) :
        _soft_image_buffer!(workspace, H, W)
    first_output = recording ? length(_ad_tape_stack()[end]) + 1 : 0
    zero_color = Color3(0.0, 0.0, 0.0)
    chunks = _soft_column_chunks(Float64, W, H)
    if chunks > 1
        # The Float64 pixel stage is evaluated by parallel tasks (see the
        # threading contract in soft_rasterizer.jl); the tape stays task-local,
        # so the image leaves are recorded afterwards in the serial order the
        # pullback reads.
        values = Array{Float64}(undef, H, W, 3)
        _soft_render_columns_parallel!(values, chunks, primal, tiles,
            n_screen_tris, W, H, σ_value, γ_value, bg_value, eps_value,
            use_relative_depth, background_value, 0.0, zero_color)
        @inbounds for py in 1:H, px in 1:W
            image[py, px, 1] = leaf(values[py, px, 1])
            image[py, px, 2] = leaf(values[py, px, 2])
            image[py, px, 3] = leaf(values[py, px, 3])
        end
    else
        for py in 1:H
            for px in 1:W
                color = _soft_pixel_color(primal, tiles, n_screen_tris, px, py,
                    _soft_pixel_center(Float64, px), _soft_pixel_center(Float64, py),
                    σ_value, γ_value, bg_value, eps_value, use_relative_depth,
                    background_value, 0.0, zero_color)
                image[py, px, 1] = leaf(color.r)
                image[py, px, 2] = leaf(color.g)
                image[py, px, 3] = leaf(color.b)
            end
        end
    end
    if recording
        _ad_record_pullback!(_SoftADPixelPullback(
            primal, screen_tris[1:n_screen_tris], tiles, W, H, σ, γ, eps, bg,
            background_logit, use_relative_depth, first_output))
    end
    return image
end

# ==========================================================================
# Fused reverse-mode rules for the pixelwise image losses.
#
# Recorded operation by operation, the compensated sums in `loss_mse` and
# `loss_l1` add about seven tape nodes per image element. These rules evaluate
# the Float64 loss on primal values and record a single output whose pullback
# applies d/dx_i = 2 (x_i - y_i) / n (MSE) or sign(x_i - y_i) / n (L1), with
# the sign of a zero difference taken as +1 like the recorded `abs`. The
# exact compensated summation has unit derivative with respect to each term.
# ==========================================================================

const _ADPlainScalar = Union{Base.IEEEFloat,Integer}

struct _ADImageLossPullback{I,T}
    image::I          # Vector{ADVar} of the image elements, or `nothing`
    target::T         # Vector{ADVar} of the target elements, or `nothing`
    differences::Vector{Float64}
    squared::Bool
    inv_count::Float64
    output::Int
end

function (pullback::_ADImageLossPullback)(tape::Vector{ADVar}, range::_ADRangeState)
    adjoint = @inbounds _ad_adjoint(range, tape[pullback.output])
    iszero(adjoint) && return nothing
    scale = _ad_times(adjoint, pullback.inv_count)
    differences = pullback.differences
    image = pullback.image
    target = pullback.target
    @inbounds for i in eachindex(differences)
        difference = differences[i]
        element_bar = pullback.squared ? _ad_times(2.0, _ad_times(scale, difference)) :
            (difference < 0 ? -scale : scale)
        image === nothing || _ad_add_adjoint!(range, image[i], element_bar)
        target === nothing || _ad_add_adjoint!(range, target[i], -element_bar)
    end
    return nothing
end

@inline _ad_loss_primal(values::Array{ADVar,3}) = map(x -> x.val, values)
@inline _ad_loss_primal(values::Array) = values
@inline _ad_loss_nodes(values::Array{ADVar,3}) = vec(copy(values))
@inline _ad_loss_nodes(::Array) = nothing
@inline _ad_loss_active(values::Array{ADVar,3}) = any(v -> v.dep, values)
@inline _ad_loss_active(::Array) = false

function _ad_image_loss(image::Array, target::Array, squared::Bool)
    image_values = _ad_loss_primal(image)
    target_values = image === target ? image_values : _ad_loss_primal(target)
    value = squared ? loss_mse(image_values, target_values) :
        loss_l1(image_values, target_values)
    # A constant ADVar image must keep iszero/isone branch semantics.
    _ad_loss_active(image) || _ad_loss_active(target) || return _ad_constant(value)
    output = _ad_dependent_leaf(Float64(value))
    if _ad_recording()
        # At least one input holds ADVar nodes. Its private primal copy is
        # no longer needed after the reduction and can retain the differences.
        differences = vec(image isa Array{ADVar,3} ? image_values : target_values)
        @inbounds for i in eachindex(differences, image_values, target_values)
            differences[i] = Float64(image_values[i]) - Float64(target_values[i])
        end
        image_nodes = _ad_loss_nodes(image)
        target_nodes = image === target ? image_nodes : _ad_loss_nodes(target)
        _ad_record_pullback!(_ADImageLossPullback(
            image_nodes, target_nodes, differences, squared,
            1.0 / Float64(length(image)), length(_ad_tape_stack()[end])))
    end
    return output
end

loss_mse(image::Array{ADVar,3}, target::Array{S,3}) where {S<:_ADPlainScalar} =
    _ad_image_loss(image, target, true)
loss_mse(image::Array{S,3}, target::Array{ADVar,3}) where {S<:_ADPlainScalar} =
    _ad_image_loss(image, target, true)
loss_mse(image::Array{ADVar,3}, target::Array{ADVar,3}) =
    _ad_image_loss(image, target, true)
loss_l1(image::Array{ADVar,3}, target::Array{S,3}) where {S<:_ADPlainScalar} =
    _ad_image_loss(image, target, false)
loss_l1(image::Array{S,3}, target::Array{ADVar,3}) where {S<:_ADPlainScalar} =
    _ad_image_loss(image, target, false)
loss_l1(image::Array{ADVar,3}, target::Array{ADVar,3}) =
    _ad_image_loss(image, target, false)

# An overlapping SSIM window reads each pixel twice. Recording all those
# operations on the reverse tape can consume more memory than the image by
# several orders of magnitude. Accumulate the two partial images once and
# snapshot the input nodes, since a later render can reuse either array.
struct _ADSSIMPullback{I,T}
    image::I
    target::T
    windows::Int
    output::Int
end

@inline _ad_ssim_input(::Nothing, values) = nothing
@inline _ad_ssim_input(partials, values) = (partials, _ad_loss_nodes(values))

function (pullback::_ADSSIMPullback)(tape::Vector{ADVar}, range::_ADRangeState)
    seed = _ad_adjoint(range, tape[pullback.output])
    iszero(seed) && return nothing
    scale = _ad_divided(seed, Float64(pullback.windows))
    for input in (pullback.image, pullback.target)
        input === nothing && continue
        partials, nodes = input
        @inbounds for k in eachindex(nodes)
            _ad_add_adjoint!(range, nodes[k], _ad_times(scale, partials[k]))
        end
    end
    return nothing
end

# Keep ample exponent headroom for products, ratios and their derivatives
# in Float64. Outside this range retain the general, range-aware tape path.
@inline _ad_ssim_ordinary(x) = iszero(x) || floatmin(Float32) <= abs(x) <= floatmax(Float32)

function _ad_ssim_loss(image::Array{T,3}, target::Array{S,3}, hw, C1, C2) where {T,S}
    _ad_ssim_ordinary(C1) && _ad_ssim_ordinary(C2) || return nothing
    x = _ad_loss_primal(image)
    y = image === target ? x : _ad_loss_primal(target)
    all(_ad_ssim_ordinary, x) && all(_ad_ssim_ordinary, y) || return nothing
    H, W, C = size(x)
    n = (2hw + 1)^2
    count = (H - 2hw) * (W - 2hw) * C
    active_x = _ad_loss_active(image)
    active_y = _ad_loss_active(target)
    recording = _ad_recording() && (active_x || active_y)
    gx = recording && active_x ? zeros(Float64, size(x)) : nothing
    gy = recording && active_y ? zeros(Float64, size(y)) : nothing
    total = 0.0
    for c in 1:C, j in (hw + 1):(W - hw)
        column = 0.0
        for i in (hw + 1):(H - hw)
            (; x0, y0, dp, dm, p, m, lp, lm, sp, sm) =
                _ssim_centered_moments(x, y, i, j, c, hw, C1, C2)
            column += _ssim_loss(lp, lm, sp, sm)
            recording || continue

            # Loss = 1 - L*S, with L = (lp-lm)/(lp+lm) and S analogously.
            # Differentiate in the x+y and x-y coordinates. The means have
            # derivative 1/n and the sample variances 2*(z-mean(z))/(n-1).
            l, s = lp + lm, sp + sm
            mean_factor = -4 * ((sp - sm) / s) / l / n
            var_factor = -4 * ((lp - lm) / l) / s / (n - 1)
            mean_p, mean_m = mean_factor * (lm / l) * p, -mean_factor * (lp / l) * m
            var_p, var_m = var_factor * (sm / s), -var_factor * (sp / s)
            @inbounds for col in (j - hw):(j + hw), row in (i - hw):(i + hw)
                dx = Float64(x[row, col, c]) - Float64(x0)
                dy = Float64(y[row, col, c]) - Float64(y0)
                plus = mean_p + var_p * ((dx + dy) - dp)
                minus = mean_m + var_m * ((dx - dy) - dm)
                gx === nothing || (gx[row, col, c] += plus + minus)
                gy === nothing || (gy[row, col, c] += plus - minus)
            end
        end
        total += column
    end
    active_x || active_y || return _ad_constant(total / count)
    output = _ad_dependent_leaf(total / count)
    if recording
        _ad_record_pullback!(_ADSSIMPullback(
            _ad_ssim_input(gx, image), _ad_ssim_input(gy, target),
            count, length(_ad_tape_stack()[end])))
    end
    return output
end
