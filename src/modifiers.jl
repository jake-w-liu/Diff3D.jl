# --------------------------------------------------------------------------
# CPU ports of three.js r186 addons: geometry modifiers
# (examples/jsm/modifiers), the MarchingCubes polygoniser, LoftGeometry,
# SelectionBox and the CCD IK solver.
# --------------------------------------------------------------------------

# ============================ shared helpers ============================

# The triangle corners of `geo` as vertex numbers, three per triangle, in the
# order three.js `toNonIndexed` visits them. Unindexed geometry (empty
# `indices`) is a triangle soup of consecutive vertex triples.
function _modifier_corners(geo::BufferGeometry, context::String)
    _validate_geometry_vertices(geo, context)
    if isempty(geo.indices)
        rem(geo.n_vertices, 3) == 0 ||
            throw(ArgumentError("$context: unindexed geometry must hold whole triangles " *
                                "(n_vertices = $(geo.n_vertices) is not a multiple of 3)"))
        return collect(1:geo.n_vertices)
    end
    _validate_triangle_geometry_indices(geo, context)
    geo.n_faces > 0 ||
        throw(ArgumentError("$context requires triangle geometry (n_faces is 0 " *
                            "but the geometry has an index)"))
    return geo.indices[1:3geo.n_faces]
end

# A per-vertex attribute (`nothing` when absent) checked to have `item_size`
# components and to cover every vertex with finite values.
function _modifier_vertex_attribute(geo::BufferGeometry, data::Vector{Float64}, item_size::Int,
                                    context::String, label::String)
    isempty(data) && return nothing
    length(data) >= item_size * geo.n_vertices ||
        throw(ArgumentError("$context: $label must cover n_vertices"))
    @inbounds for k in 1:(item_size * geo.n_vertices)
        isfinite(data[k]) ||
            throw(ArgumentError("$context: $label must be finite (entry $k is $(data[k]))"))
    end
    return data
end

function _modifier_named_attribute(geo::BufferGeometry, name::Symbol, item_size::Int,
                                   context::String)
    has_attribute(geo, name) || return nothing
    attr = get_attribute(geo, name)
    attr.item_size == item_size ||
        throw(ArgumentError("$context: attribute :$name must have item_size $item_size " *
                            "(got $(attr.item_size))"))
    data = attr.data
    length(data) >= item_size * geo.n_vertices ||
        throw(ArgumentError("$context: attribute :$name must cover n_vertices"))
    out = Vector{Float64}(undef, item_size * geo.n_vertices)
    @inbounds for k in eachindex(out)
        v = data[k]
        v isa Real ||
            throw(ArgumentError("$context: attribute :$name must hold real numbers"))
        x = Float64(v)
        isfinite(x) ||
            throw(ArgumentError("$context: attribute :$name must be finite (entry $k is $x)"))
        out[k] = x
    end
    return out
end

# ============================ TessellateModifier ============================

# Interleaved per-corner record used by the tessellator: position, then the
# optional normal, color, uv and uv1 (`:uv2`) components, `stride` values in all.
function _tessellate_gather(corners::Vector{Int}, sources::Vector{Tuple{Vector{Float64},Int}},
                            stride::Int)
    out = Vector{Float64}(undef, stride * length(corners))
    w = 0
    @inbounds for vi in corners
        for (data, size) in sources
            base = size * (vi - 1)
            for k in 1:size
                out[w + k] = data[base + k]
            end
            w += size
        end
    end
    return out
end

@inline function _tessellate_distance_squared(buf::Vector{Float64}, p::Int, q::Int)
    @inbounds begin
        dx = buf[p + 1] - buf[q + 1]
        dy = buf[p + 2] - buf[q + 2]
        dz = buf[p + 3] - buf[q + 3]
    end
    return dx * dx + dy * dy + dz * dz
end

@inline function _tessellate_copy!(dst::Vector{Float64}, w::Int, src::Vector{Float64},
                                   p::Int, stride::Int)
    @inbounds for k in 1:stride
        dst[w + k] = src[p + k]
    end
    return w + stride
end

# Vector3/Vector2.lerpVectors(v1, v2, 0.5) and Color.lerpColors: v1 + (v2 - v1) * 0.5.
@inline function _tessellate_mid!(dst::Vector{Float64}, w::Int, src::Vector{Float64},
                                  p::Int, q::Int, stride::Int)
    @inbounds for k in 1:stride
        a = src[p + k]
        dst[w + k] = a + (src[q + k] - a) * 0.5
    end
    return w + stride
end

# TessellateModifier.js:224-301 (the iteration loop), on interleaved records.
function _tessellate_iterate(src::Vector{Float64}, stride::Int, max_sq::Float64,
                             max_iterations::Int)
    dst = Float64[]
    tri = 3stride
    iteration = 0
    tessellating = true
    while tessellating && iteration < max_iterations
        iteration += 1
        tessellating = false
        n_tri = length(src) ÷ tri
        splits = 0
        @inbounds for t in 0:(n_tri - 1)
            a = t * tri
            b = a + stride
            c = b + stride
            (_tessellate_distance_squared(src, a, b) > max_sq ||
             _tessellate_distance_squared(src, b, c) > max_sq ||
             _tessellate_distance_squared(src, a, c) > max_sq) && (splits += 1)
        end
        resize!(dst, _geometry_checked_mul(n_tri + splits, tri, "tessellate_geometry output"))
        w = 0
        @inbounds for t in 0:(n_tri - 1)
            a = t * tri
            b = a + stride
            c = b + stride
            dab = _tessellate_distance_squared(src, a, b)
            dbc = _tessellate_distance_squared(src, b, c)
            dac = _tessellate_distance_squared(src, a, c)
            if dab > max_sq || dbc > max_sq || dac > max_sq
                tessellating = true
                if dab >= dbc && dab >= dac
                    # addTriangle(0, 3, 2); addTriangle(3, 1, 2) with m = lerp(a, b).
                    w = _tessellate_copy!(dst, w, src, a, stride)
                    m = w
                    w = _tessellate_mid!(dst, w, src, a, b, stride)
                    w = _tessellate_copy!(dst, w, src, c, stride)
                    w = _tessellate_copy!(dst, w, dst, m, stride)
                    w = _tessellate_copy!(dst, w, src, b, stride)
                    w = _tessellate_copy!(dst, w, src, c, stride)
                elseif dbc >= dab && dbc >= dac
                    # addTriangle(0, 1, 3); addTriangle(3, 2, 0) with m = lerp(b, c).
                    w = _tessellate_copy!(dst, w, src, a, stride)
                    w = _tessellate_copy!(dst, w, src, b, stride)
                    m = w
                    w = _tessellate_mid!(dst, w, src, b, c, stride)
                    w = _tessellate_copy!(dst, w, dst, m, stride)
                    w = _tessellate_copy!(dst, w, src, c, stride)
                    w = _tessellate_copy!(dst, w, src, a, stride)
                else
                    # addTriangle(0, 1, 3); addTriangle(3, 1, 2) with m = lerp(a, c).
                    w = _tessellate_copy!(dst, w, src, a, stride)
                    w = _tessellate_copy!(dst, w, src, b, stride)
                    m = w
                    w = _tessellate_mid!(dst, w, src, a, c, stride)
                    w = _tessellate_copy!(dst, w, dst, m, stride)
                    w = _tessellate_copy!(dst, w, src, b, stride)
                    w = _tessellate_copy!(dst, w, src, c, stride)
                end
            else
                w = _tessellate_copy!(dst, w, src, a, stride)
                w = _tessellate_copy!(dst, w, src, b, stride)
                w = _tessellate_copy!(dst, w, src, c, stride)
            end
        end
        src, dst = dst, src
    end
    return src
end

function _tessellate_split(buf::Vector{Float64}, stride::Int, offset::Int, size::Int)
    n = length(buf) ÷ stride
    out = Vector{Float64}(undef, size * n)
    @inbounds for v in 0:(n - 1), k in 1:size
        out[size * v + k] = buf[stride * v + offset + k]
    end
    return out
end

"""
    tessellate_geometry(geometry; max_edge_length=0.1, max_iterations=6) -> BufferGeometry

Split every triangle with an edge longer than `max_edge_length` at the
midpoint of its longest edge, for up to `max_iterations` passes or until no
edge is too long (three.js `TessellateModifier(maxEdgeLength,
maxIterations).modify(geometry)`). Ties between equally long edges, the vertex
order of the two halves and the midpoint interpolation follow three.js
exactly, so the output vertex order is three.js's.

The result is unindexed (each triangle has its own three vertices, `indices =
1:n_vertices`) and carries exactly the attributes three.js keeps: positions,
`normals`, the three-component `:color` attribute, `uvs` and the second UV set
`:uv2` (three.js `uv1`), each interpolated linearly at the midpoints (normals
are not renormalized). Other named attributes, morph targets and draw groups
are dropped, as in three.js. The input is read through its index (the first
`3n_faces` entries); geometry with an empty index is read as consecutive
vertex triples.

Throws an `ArgumentError` for a negative or NaN `max_edge_length`, a negative
`max_iterations`, non-finite vertex data (an infinite coordinate would make
three.js produce NaN midpoints), a `:color` attribute that does not have three
components or a `:uv2` attribute that does not have two, and an unindexed
vertex count that is not a multiple of three. `max_edge_length = Inf` returns
an unindexed copy.
"""
function tessellate_geometry(geo::BufferGeometry; max_edge_length::Real=0.1,
                             max_iterations::Integer=6)
    context = "tessellate_geometry"
    max_edge_length isa Bool && throw(ArgumentError("$context max_edge_length must be a number"))
    edge = Float64(max_edge_length)
    (isnan(edge) || edge < 0) &&
        throw(ArgumentError("$context max_edge_length must be non-negative (got $max_edge_length)"))
    max_iterations isa Bool && throw(ArgumentError("$context max_iterations must be an integer"))
    max_iterations >= 0 ||
        throw(ArgumentError("$context max_iterations must be non-negative (got $max_iterations)"))
    iterations = Int(min(max_iterations, typemax(Int)))
    corners = _modifier_corners(geo, context)
    _modifier_vertex_attribute(geo, geo.positions, 3, context, "positions")
    normals = _modifier_vertex_attribute(geo, geo.normals, 3, context, "normals")
    uvs = _modifier_vertex_attribute(geo, geo.uvs, 2, context, "uvs")
    colors = _modifier_named_attribute(geo, :color, 3, context)
    uv1s = _modifier_named_attribute(geo, :uv2, 2, context)
    sources = Tuple{Vector{Float64},Int}[]
    push!(sources, (geo.positions, 3))
    normals === nothing || push!(sources, (normals, 3))
    colors === nothing || push!(sources, (colors, 3))
    uvs === nothing || push!(sources, (uvs, 2))
    uv1s === nothing || push!(sources, (uv1s, 2))
    stride = 3 + 3 * (normals !== nothing) + 3 * (colors !== nothing) +
             2 * (uvs !== nothing) + 2 * (uv1s !== nothing)
    buf = isempty(corners) ? Float64[] : _tessellate_gather(corners, sources, stride)
    # three.js compares squared distances with maxEdgeLength * maxEdgeLength.
    buf = _tessellate_iterate(buf, stride, edge * edge, iterations)
    n = length(buf) ÷ stride
    offset = 3
    out_normals = Float64[]
    if normals !== nothing
        out_normals = _tessellate_split(buf, stride, offset, 3)
        offset += 3
    end
    attributes = Dict{Symbol,BufferAttribute}()
    if colors !== nothing
        attributes[:color] = BufferAttribute(_tessellate_split(buf, stride, offset, 3), 3)
        offset += 3
    end
    out_uvs = Float64[]
    if uvs !== nothing
        out_uvs = _tessellate_split(buf, stride, offset, 2)
        offset += 2
    end
    if uv1s !== nothing
        attributes[:uv2] = BufferAttribute(_tessellate_split(buf, stride, offset, 2), 2)
    end
    return BufferGeometry(_tessellate_split(buf, stride, 0, 3), out_normals, out_uvs,
                          collect(1:n), n, n ÷ 3, attributes)
end
