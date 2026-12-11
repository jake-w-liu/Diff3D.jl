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

# True for geometry three.js would hold without an index: an empty index, or
# the identity index `1:n_vertices` over whole triangles that
# `to_non_indexed` and the unindexed generators produce.
function _modifier_unindexed(geo::BufferGeometry)
    isempty(geo.indices) && return true
    3geo.n_faces == geo.n_vertices || return false
    length(geo.indices) >= geo.n_vertices || return false
    @inbounds for k in 1:geo.n_vertices
        geo.indices[k] == k || return false
    end
    return true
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

@noinline function _tessellate_scaled_edges(buf, a, b, c, max_edge)
    point(i) = @inbounds Vec3(buf[i + 1], buf[i + 2], buf[i + 3])
    p, q, r = point(a), point(b), point(c)
    pq, qr, pr = q - p, r - q, r - p
    scale = max(max_edge, _vec3_max_abs(pq), _vec3_max_abs(qr), _vec3_max_abs(pr))
    iszero(scale) && return (0.0, 0.0, 0.0, 0.0)
    if !isfinite(scale)
        scale = max(max_edge, _vec3_max_abs(p), _vec3_max_abs(q), _vec3_max_abs(r))
    end
    # Use the same scale for the edge ordering and the length threshold.
    return _squared_length(_difference_divided_by(p, q, pq, scale)),
           _squared_length(_difference_divided_by(q, r, qr, scale)),
           _squared_length(_difference_divided_by(p, r, pr, scale)),
           (max_edge / scale)^2
end

@inline function _tessellate_longest(dab, dbc, dac)
    dab >= dbc && dab >= dac && return dab, 0x01
    return dbc >= dac ? (dbc, 0x02) : (dac, 0x03)
end

@inline function _tessellate_split_edge(buf, a, b, c, max_edge, max_sq, normal_threshold)
    dab = _tessellate_distance_squared(buf, a, b)
    dbc = _tessellate_distance_squared(buf, b, c)
    dac = _tessellate_distance_squared(buf, a, c)
    longest, edge = _tessellate_longest(dab, dbc, dac)
    if normal_threshold && longest < Inf
        return longest > max_sq ? edge : 0x00
    end
    dab, dbc, dac, threshold = _tessellate_scaled_edges(buf, a, b, c, max_edge)
    longest, edge = _tessellate_longest(dab, dbc, dac)
    return longest > threshold ? edge : 0x00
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
        a, b = src[p + k], src[q + k]
        delta = b - a
        dst[w + k] = isfinite(delta) ? fma(0.5, delta, a) : _stable_midpoint(a, b)
    end
    return w + stride
end

# TessellateModifier.js:224-301 (the iteration loop), on interleaved records.
function _tessellate_iterate(src::Vector{Float64}, stride::Int, max_edge::Float64,
                             max_iterations::Int)
    isinf(max_edge) && return src
    max_sq = max_edge * max_edge
    normal_threshold = floatmin(Float64) <= max_sq < Inf
    dst = Float64[]
    split_edges = UInt8[]
    tri = 3stride
    for _ in 1:max_iterations
        n_tri = length(src) ÷ tri
        resize!(split_edges, n_tri)
        splits = 0
        @inbounds for t in 0:(n_tri - 1)
            a = t * tri
            b = a + stride
            c = b + stride
            edge = _tessellate_split_edge(src, a, b, c, max_edge, max_sq, normal_threshold)
            split_edges[t + 1] = edge
            splits += edge != 0x00
        end
        splits == 0 && break
        resize!(dst, _geometry_checked_mul(n_tri + splits, tri, "tessellate_geometry output"))
        w = 0
        @inbounds for t in 0:(n_tri - 1)
            a = t * tri
            b = a + stride
            c = b + stride
            edge = split_edges[t + 1]
            if edge != 0x00
                if edge == 0x01
                    # addTriangle(0, 3, 2); addTriangle(3, 1, 2) with m = lerp(a, b).
                    w = _tessellate_copy!(dst, w, src, a, stride)
                    m = w
                    w = _tessellate_mid!(dst, w, src, a, b, stride)
                    w = _tessellate_copy!(dst, w, src, c, stride)
                    w = _tessellate_copy!(dst, w, dst, m, stride)
                    w = _tessellate_copy!(dst, w, src, b, stride)
                    w = _tessellate_copy!(dst, w, src, c, stride)
                elseif edge == 0x02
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
    buf = _tessellate_iterate(buf, stride, edge, iterations)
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

# ============================ EdgeSplitModifier ============================

# BufferGeometry.computeVertexNormals for an indexed triangle list (0-based
# `index`, BufferGeometry.js:1037-1089): each corner accumulates the
# unnormalized (pC - pB) × (pA - pB) of its face, then every normal is scaled
# by 1 / (length || 1), so an unreferenced vertex keeps a zero normal. The sums
# are kept in Float64; three.js stores each partial sum in a Float32Array.
function _threejs_vertex_normals(positions::Vector{Float64}, index::Vector{Int}, n_vertices::Int)
    normals = zeros(Float64, 3n_vertices)
    @inbounds for t in 1:3:length(index)
        a = 3index[t]
        b = 3index[t + 1]
        c = 3index[t + 2]
        cbx = positions[c + 1] - positions[b + 1]
        cby = positions[c + 2] - positions[b + 2]
        cbz = positions[c + 3] - positions[b + 3]
        abx = positions[a + 1] - positions[b + 1]
        aby = positions[a + 2] - positions[b + 2]
        abz = positions[a + 3] - positions[b + 3]
        nx = cby * abz - cbz * aby
        ny = cbz * abx - cbx * abz
        nz = cbx * aby - cby * abx
        for v in (a, b, c)
            normals[v + 1] += nx
            normals[v + 2] += ny
            normals[v + 3] += nz
        end
    end
    @inbounds for v in 0:(n_vertices - 1)
        normals[3v + 1], normals[3v + 2], normals[3v + 3] =
            _threejs_normalize3(normals[3v + 1], normals[3v + 2], normals[3v + 3])
    end
    return normals
end

# Vector3.normalize: multiply by 1 / (length || 1).
@inline function _threejs_normalize3(x::Float64, y::Float64, z::Float64)
    len = sqrt(x * x + y * y + z * z)
    inverse = 1 / (iszero(len) ? 1.0 : len)
    return x * inverse, y * inverse, z * inverse
end

# EdgeSplitModifier.js `edgeSplit` for the corners `list` of one vertex,
# written iteratively (the recursion is a tail call). Appends
# `(original, first, last)` records to `records`, where the corners of each
# split group are `groups[first:last]`. Corner numbers are 0-based as in
# three.js, because `original || currentGroup[0]` treats corner 0 as absent.
function _edge_split_vertex!(records::Vector{NTuple{3,Int}}, groups::Vector{Int},
                             list::Vector{Int}, split::Vector{Int}, unit::Vector{Float64},
                             cutoff::Float64)
    original = -1  # null
    while !isempty(list)
        # groupResults[k] for every corner k; keep the first with the largest
        # currentGroup (EdgeSplitModifier.js:141-151).
        best = list[1]
        best_count = 0
        @inbounds for first in list
            ax, ay, az = unit[3first + 1], unit[3first + 2], unit[3first + 3]
            count = 1
            for j in list
                j == first && continue
                dot = unit[3j + 1] * ax + unit[3j + 2] * ay + unit[3j + 3] * az
                dot < cutoff || (count += 1)
            end
            if count > best_count
                best = first
                best_count = count
                count == length(list) && break
            end
        end
        @inbounds ax, ay, az = unit[3best + 1], unit[3best + 2], unit[3best + 3]
        group_start = length(groups) + 1
        push!(groups, best)
        empty!(split)
        @inbounds for j in list
            j == best && continue
            dot = unit[3j + 1] * ax + unit[3j + 2] * ay + unit[3j + 3] * az
            dot < cutoff ? push!(split, j) : push!(groups, j)
        end
        if original >= 0
            push!(records, (original, group_start, length(groups)))
        else
            resize!(groups, group_start - 1)
        end
        isempty(split) && break
        # `original || result.currentGroup[0]`: 0 is falsy in JavaScript.
        original = original > 0 ? original : best
        list, split = split, list
    end
    return nothing
end

# A copy of `data` (`size` components per vertex) extended to `total`
# vertices, zero beyond the first `n_vertices`, with split vertex `L + i`
# copied from the vertex of the record's original corner
# (EdgeSplitModifier.js:226-260).
function _edge_split_extend(data::AbstractVector, size::Int, n_vertices::Int, total::Int,
                            index::Vector{Int}, records::Vector{NTuple{3,Int}})
    L = length(index)
    out = zeros(eltype(data), size * total)
    copyto!(out, 1, data, 1, size * n_vertices)
    @inbounds for (i, (original, _, _)) in enumerate(records)
        source = index[original + 1]
        for k in 1:size
            out[size * (L + i - 1) + k] = data[size * source + k]
        end
    end
    return out
end

"""
    edge_split_geometry(geometry; cutoff_angle, try_keep_normals=true) -> BufferGeometry

Split vertices at sharp edges so that smooth normals no longer average across
them (three.js `new EdgeSplitModifier().modify(geometry, cutOffAngle,
tryKeepNormals)`). At every vertex the corners whose face normals are within
`cutoff_angle` radians (cosine at least `cos(cutoff_angle) - 0.001`) of the
corner that gathers the most such neighbours keep the vertex; the remaining
corners are split off recursively, each group getting a new vertex. Groups,
their order and the new vertex numbers follow three.js exactly.

The result is indexed with the input's `3n_faces` index entries. An unindexed
input (an empty index, or the identity index `1:n_vertices` of
[`to_non_indexed`](@ref) output, which is how Diff3D stores three.js's
unindexed triangles) is first merged with [`merge_vertices`](@ref) without its
normals, as three.js does. As in three.js the new vertices are numbered from
`3n_faces + 1`, so vertices between the merged `n_vertices` and `3n_faces` are
unreferenced and zero; `n_vertices` is `3n_faces` plus the number of splits.
Positions, `uvs` and every named attribute except morph targets are carried
over; draw groups and the draw range are not.

If the input has normals, the result's normals are recomputed as three.js
`computeVertexNormals` does (area-weighted, zero for unreferenced vertices).
With `try_keep_normals=true` and an indexed input, original vertex `i` then
gets its input normal back unless `i - 1` equals the 0-based corner number
recorded as the origin of a split: that is three.js's test (it indexes its
per-vertex flag array by a corner number), kept so the same normals survive.
Face normals are rounded to Float32 before they are compared, as three.js
stores them in a Float32Array, so every split decision is three.js's; the
recomputed normals are summed in Float64, where three.js rounds each partial
sum to Float32.

Throws an `ArgumentError` for a non-finite `cutoff_angle`, non-finite
positions, an indexed geometry with a vertex that no face uses (three.js
throws a `TypeError`; [`SphereGeometry`](@ref) has such pole vertices, so pass
it through `to_non_indexed` first), and an unindexed vertex count that is not a multiple of
three.
"""
function edge_split_geometry(geo::BufferGeometry; cutoff_angle::Real,
                             try_keep_normals::Bool=true)
    context = "edge_split_geometry"
    angle = _geometry_finite_float(cutoff_angle, "$context cutoff_angle")
    _validate_geometry_vertices(geo, context)
    _modifier_vertex_attribute(geo, geo.positions, 3, context, "positions")
    # Diff3D stores three.js's unindexed triangles (`index === null`) with the
    # identity index that `to_non_indexed` produces, or with an empty index.
    indexed = !_modifier_unindexed(geo)
    had_normals = !isempty(geo.normals)
    had_normals && length(geo.normals) < 3geo.n_vertices &&
        throw(ArgumentError("$context: normals must cover n_vertices"))
    !isempty(geo.uvs) && length(geo.uvs) < 2geo.n_vertices &&
        throw(ArgumentError("$context: uvs must cover n_vertices"))
    keep = Dict{Symbol,BufferAttribute}()
    for (name, attr) in geo.attributes
        startswith(String(name), "morph") && continue
        length(attr.data) >= attr.item_size * geo.n_vertices ||
            throw(ArgumentError("$context: attribute :$name must cover n_vertices"))
        keep[name] = attr
    end
    old_normals = had_normals && try_keep_normals && indexed ? geo.normals : nothing
    if indexed
        corners = _modifier_corners(geo, context)
        work = BufferGeometry(geo.positions, Float64[], geo.uvs, corners, geo.n_vertices,
                              geo.n_faces, keep)
    else
        rem(geo.n_vertices, 3) == 0 ||
            throw(ArgumentError("$context: unindexed geometry must hold whole triangles " *
                                "(n_vertices = $(geo.n_vertices) is not a multiple of 3)"))
        # EdgeSplitModifier.js:190-207: the normal is deleted before merging.
        work = merge_vertices(BufferGeometry(geo.positions, Float64[], geo.uvs, Int[],
                                             geo.n_vertices, 0, keep))
    end
    n_vertices = work.n_vertices
    index = work.indices .- 1
    L = length(index)
    positions = work.positions
    # computeNormals (EdgeSplitModifier.js:36-75): one Float32 face normal per
    # corner, normalized again in edgeSplitToGroups.
    unit = Vector{Float64}(undef, 3L)
    @inbounds for t in 0:3:(L - 1)
        a = 3index[t + 1]
        b = 3index[t + 2]
        c = 3index[t + 3]
        cx = positions[c + 1] - positions[b + 1]
        cy = positions[c + 2] - positions[b + 2]
        cz = positions[c + 3] - positions[b + 3]
        ax = positions[a + 1] - positions[b + 1]
        ay = positions[a + 2] - positions[b + 2]
        az = positions[a + 3] - positions[b + 3]
        nx, ny, nz = _threejs_normalize3(cy * az - cz * ay, cz * ax - cx * az, cx * ay - cy * ax)
        ux, uy, uz = _threejs_normalize3(Float64(Float32(nx)), Float64(Float32(ny)),
                                         Float64(Float32(nz)))
        for k in 0:2
            unit[3(t + k) + 1] = ux
            unit[3(t + k) + 2] = uy
            unit[3(t + k) + 3] = uz
        end
    end
    # mapPositionsToIndexes: the corners of every vertex in increasing order.
    offsets = zeros(Int, n_vertices + 1)
    @inbounds for v in index
        offsets[v + 2] += 1
    end
    @inbounds for v in 1:n_vertices
        offsets[v + 1] == 0 &&
            throw(ArgumentError("$context: vertex $v is not used by any face (three.js " *
                                "EdgeSplitModifier throws on unreferenced vertices)"))
        offsets[v + 1] += offsets[v]
    end
    vertex_corners = Vector{Int}(undef, L)
    cursor = offsets[1:n_vertices]
    @inbounds for (corner, v) in enumerate(index)
        vertex_corners[cursor[v + 1] += 1] = corner - 1
    end
    cutoff = cos(angle) - 0.001
    records = NTuple{3,Int}[]
    groups = Int[]
    list = Int[]
    split = Int[]
    @inbounds for v in 1:n_vertices
        resize!(list, offsets[v + 1] - offsets[v])
        copyto!(list, 1, vertex_corners, offsets[v] + 1, length(list))
        _edge_split_vertex!(records, groups, list, split, unit, cutoff)
    end
    total = L + length(records)
    new_index = copy(index)
    @inbounds for (i, (_, first, last)) in enumerate(records)
        for g in first:last
            new_index[groups[g] + 1] = L + i - 1
        end
    end
    out_positions = _edge_split_extend(positions, 3, n_vertices, total, index, records)
    out_uvs = isempty(work.uvs) ? Float64[] :
              _edge_split_extend(work.uvs, 2, n_vertices, total, index, records)
    attributes = Dict{Symbol,BufferAttribute}()
    for (name, attr) in work.attributes
        attributes[name] = BufferAttribute(
            _edge_split_extend(attr.data, attr.item_size, n_vertices, total, index, records),
            attr.item_size)
    end
    out_normals = Float64[]
    if had_normals
        out_normals = _threejs_vertex_normals(out_positions, new_index, total)
        if old_normals !== nothing
            # EdgeSplitModifier.js:278-294.
            changed = falses(n_vertices)
            for (original, _, _) in records
                original < n_vertices && (changed[original + 1] = true)
            end
            @inbounds for i in 1:n_vertices
                changed[i] && continue
                for k in 1:3
                    out_normals[3(i - 1) + k] = old_normals[3(i - 1) + k]
                end
            end
        end
    end
    return BufferGeometry(out_positions, out_normals, out_uvs, new_index .+ 1, total,
                          L ÷ 3, attributes)
end

# ============================ SimplifyModifier ============================
#
# three.js r186 SimplifyModifier delegates to meshoptimizer 1.1
# (examples/jsm/libs/meshopt_simplifier.module.js, a WebAssembly build of
# src/simplifier.cpp). The functions below port the code path that
# `meshopt_simplify` / `meshopt_simplifyWithAttributes` take with
# options = 0, no vertex lock and target_error = 1, operation for operation in
# Float32 (the WebAssembly build has no fused multiply-add and evaluates float
# expressions in float), so the selected collapses and the output index are
# meshoptimizer's. Function names follow simplifier.cpp; vertex numbers are
# 0-based and -1 stands for ~0u.
#
# meshoptimizer is Copyright (C) 2016-2026 Arseny Kapoulkine and is distributed
# under the MIT License; this port keeps that notice.

const _MESHOPT_MANIFOLD = 0x00
const _MESHOPT_BORDER = 0x01
const _MESHOPT_SEAM = 0x02
const _MESHOPT_COMPLEX = 0x03
const _MESHOPT_LOCKED = 0x04

# kCanCollapse and kHasOpposite (simplifier.cpp:312-331), indexed [k0 + 1, k1 + 1].
const _MESHOPT_CAN_COLLAPSE = Bool[1 1 1 1 1; 0 1 0 0 1; 0 0 1 0 1; 0 0 0 1 1; 0 0 0 0 0]
const _MESHOPT_HAS_OPPOSITE = Bool[1 1 1 1 1; 1 0 1 0 0; 1 1 1 0 1; 1 0 0 0 0; 1 0 1 0 0]

struct _MeshoptQuadric
    a00::Float32
    a11::Float32
    a22::Float32
    a10::Float32
    a20::Float32
    a21::Float32
    b0::Float32
    b1::Float32
    b2::Float32
    c::Float32
    w::Float32
end
_MeshoptQuadric() = _MeshoptQuadric(0f0, 0f0, 0f0, 0f0, 0f0, 0f0, 0f0, 0f0, 0f0, 0f0, 0f0)

struct _MeshoptGrad
    gx::Float32
    gy::Float32
    gz::Float32
    gw::Float32
end
_MeshoptGrad() = _MeshoptGrad(0f0, 0f0, 0f0, 0f0)

struct _MeshoptVec
    x::Float32
    y::Float32
    z::Float32
end

@inline Base.:+(Q::_MeshoptQuadric, R::_MeshoptQuadric) =
    _MeshoptQuadric(Q.a00 + R.a00, Q.a11 + R.a11, Q.a22 + R.a22, Q.a10 + R.a10, Q.a20 + R.a20,
                    Q.a21 + R.a21, Q.b0 + R.b0, Q.b1 + R.b1, Q.b2 + R.b2, Q.c + R.c, Q.w + R.w)
@inline Base.:+(G::_MeshoptGrad, R::_MeshoptGrad) =
    _MeshoptGrad(G.gx + R.gx, G.gy + R.gy, G.gz + R.gz, G.gw + R.gw)

mutable struct _MeshoptAdjacency
    offsets::Vector{Int}  # offsets[v + 1] is the first edge of vertex v (0-based edge numbers)
    next::Vector{Int}
    prev::Vector{Int}
end

# updateEdgeAdjacency (simplifier.cpp:52-109).
function _meshopt_update_adjacency!(adj::_MeshoptAdjacency, indices::Vector{Int}, index_count::Int,
                                    vertex_count::Int, remap::Vector{Int}, use_remap::Bool)
    offsets = adj.offsets
    next = adj.next
    prev = adj.prev
    @inbounds begin
        for v in 1:vertex_count
            offsets[v + 1] = 0
        end
        for i in 1:index_count
            v = use_remap ? remap[indices[i] + 1] : indices[i]
            offsets[v + 2] += 1
        end
        offset = 0
        for i in 0:(vertex_count - 1)
            count = offsets[i + 2]
            offsets[i + 2] = offset
            offset += count
        end
        for f in 0:(index_count ÷ 3 - 1)
            a = indices[3f + 1]
            b = indices[3f + 2]
            c = indices[3f + 3]
            if use_remap
                a = remap[a + 1]
                b = remap[b + 1]
                c = remap[c + 1]
            end
            k = offsets[a + 2] + 1
            next[k] = b
            prev[k] = c
            offsets[a + 2] = k
            k = offsets[b + 2] + 1
            next[k] = c
            prev[k] = a
            offsets[b + 2] = k
            k = offsets[c + 2] + 1
            next[k] = a
            prev[k] = b
            offsets[c + 2] = k
        end
        offsets[1] = 0
    end
    return adj
end

@inline function _meshopt_has_edge(adj::_MeshoptAdjacency, a::Int, b::Int)
    @inbounds for k in (adj.offsets[a + 1] + 1):adj.offsets[a + 2]
        adj.next[k] == b && return true
    end
    return false
end

# buildPositionRemap (simplifier.cpp:201-240): each vertex maps to the first
# vertex with an equal Float32 position (-0 equals 0), and `wedge` links the
# vertices of one position in a cycle.
function _meshopt_position_remap(positions::Vector{Float32}, vertex_count::Int)
    remap = Vector{Int}(undef, vertex_count)
    table = Dict{NTuple{3,Float32},Int}()
    sizehint!(table, vertex_count)
    @inbounds for i in 0:(vertex_count - 1)
        # x + 0 maps -0 to +0 so that equal floats share one key.
        key = (positions[3i + 1] + 0f0, positions[3i + 2] + 0f0, positions[3i + 3] + 0f0)
        remap[i + 1] = get!(table, key, i)
    end
    wedge = collect(0:(vertex_count - 1))
    @inbounds for i in 0:(vertex_count - 1)
        r = remap[i + 1]
        if r != i
            wedge[i + 1] = wedge[r + 1]
            wedge[r + 1] = i
        end
    end
    return remap, wedge
end

# classifyVertices (simplifier.cpp:364-542) with options = 0 and no vertex lock.
function _meshopt_classify(adj::_MeshoptAdjacency, remap::Vector{Int}, wedge::Vector{Int},
                           vertex_count::Int)
    loop = fill(-1, vertex_count)
    loopback = fill(-1, vertex_count)
    openinc = loopback
    openout = loop
    @inbounds for vertex in 0:(vertex_count - 1)
        for k in (adj.offsets[vertex + 1] + 1):adj.offsets[vertex + 2]
            target = adj.next[k]
            if target == vertex
                openinc[vertex + 1] = vertex
                openout[vertex + 1] = vertex
            elseif !_meshopt_has_edge(adj, target, vertex)
                openinc[target + 1] = openinc[target + 1] == -1 ? vertex : target
                openout[vertex + 1] = openout[vertex + 1] == -1 ? target : vertex
            end
        end
    end
    kind = Vector{UInt8}(undef, vertex_count)
    @inbounds for i in 0:(vertex_count - 1)
        if remap[i + 1] == i
            if wedge[i + 1] == i
                openi = openinc[i + 1]
                openo = openout[i + 1]
                kind[i + 1] = if openi == -1 && openo == -1
                    _MESHOPT_MANIFOLD
                elseif openi != -1 && openo != -1 && remap[openi + 1] == remap[openo + 1] && openi != i
                    _MESHOPT_SEAM
                elseif openi != i && openo != i
                    _MESHOPT_BORDER
                else
                    _MESHOPT_LOCKED
                end
            elseif wedge[wedge[i + 1] + 1] == i
                w = wedge[i + 1]
                openiv = openinc[i + 1]
                openov = openout[i + 1]
                openiw = openinc[w + 1]
                openow = openout[w + 1]
                kind[i + 1] = if openiv != -1 && openiv != i && openov != -1 && openov != i &&
                                 openiw != -1 && openiw != w && openow != -1 && openow != w
                    (remap[openiv + 1] == remap[openow + 1] && remap[openov + 1] == remap[openiw + 1] &&
                     remap[openiv + 1] != remap[openov + 1]) ? _MESHOPT_SEAM : _MESHOPT_LOCKED
                else
                    _MESHOPT_LOCKED
                end
            else
                kind[i + 1] = _MESHOPT_LOCKED
            end
        else
            kind[i + 1] = kind[remap[i + 1] + 1]
        end
    end
    return kind, loop, loopback
end

# rescalePositions (simplifier.cpp:549-603).
function _meshopt_rescale_positions(positions::Vector{Float32}, vertex_count::Int)
    minv = [floatmax(Float32), floatmax(Float32), floatmax(Float32)]
    maxv = [-floatmax(Float32), -floatmax(Float32), -floatmax(Float32)]
    @inbounds for i in 0:(vertex_count - 1), j in 1:3
        vj = positions[3i + j]
        minv[j] = minv[j] > vj ? vj : minv[j]
        maxv[j] = maxv[j] < vj ? vj : maxv[j]
    end
    extent = 0f0
    @inbounds for j in 1:3
        extent = (maxv[j] - minv[j]) < extent ? extent : (maxv[j] - minv[j])
    end
    scale = extent == 0 ? 0f0 : 1f0 / extent
    result = Vector{_MeshoptVec}(undef, vertex_count)
    @inbounds for i in 0:(vertex_count - 1)
        result[i + 1] = _MeshoptVec((positions[3i + 1] - minv[1]) * scale,
                                    (positions[3i + 2] - minv[2]) * scale,
                                    (positions[3i + 3] - minv[3]) * scale)
    end
    return result
end

# normalize (simplifier.cpp:702-714): returns the vector and its length.
@inline function _meshopt_normalize(x::Float32, y::Float32, z::Float32)
    len = sqrt(x * x + y * y + z * z)
    if len > 0
        x /= len
        y /= len
        z /= len
    end
    return x, y, z, len
end

@inline function _meshopt_quadric_eval(Q::_MeshoptQuadric, v::_MeshoptVec)
    rx = Q.b0
    ry = Q.b1
    rz = Q.b2
    rx += Q.a10 * v.y
    ry += Q.a21 * v.z
    rz += Q.a20 * v.x
    rx *= 2f0
    ry *= 2f0
    rz *= 2f0
    rx += Q.a00 * v.x
    ry += Q.a11 * v.y
    rz += Q.a22 * v.z
    r = Q.c
    r += rx * v.x
    r += ry * v.y
    r += rz * v.z
    return r
end

@inline function _meshopt_quadric_error(Q::_MeshoptQuadric, v::_MeshoptVec)
    r = _meshopt_quadric_eval(Q, v)
    s = Q.w == 0f0 ? 0f0 : 1f0 / Q.w
    return abs(r) * s
end

# quadricError with attributes (simplifier.cpp:784-799); the gradients of
# vertex `gi` and the attributes of vertex `ai` are read in place.
@inline function _meshopt_quadric_error(Q::_MeshoptQuadric, grads::Vector{_MeshoptGrad}, gi::Int,
                                        attribute_count::Int, v::_MeshoptVec,
                                        attributes::Vector{Float32}, ai::Int)
    r = _meshopt_quadric_eval(Q, v)
    @inbounds for k in 1:attribute_count
        a = attributes[ai * attribute_count + k]
        G = grads[gi * attribute_count + k]
        g = v.x * G.gx + v.y * G.gy + v.z * G.gz + G.gw
        r += a * (a * Q.w - 2f0 * g)
    end
    return abs(r)
end

@inline function _meshopt_quadric_from_plane(a::Float32, b::Float32, c::Float32, d::Float32, w::Float32)
    aw = a * w
    bw = b * w
    cw = c * w
    dw = d * w
    return _MeshoptQuadric(a * aw, b * bw, c * cw, a * bw, a * cw, b * cw, a * dw, b * dw, c * dw,
                           d * dw, w)
end

@inline function _meshopt_quadric_from_point(x::Float32, y::Float32, z::Float32, w::Float32)
    return _MeshoptQuadric(w, w, w, 0f0, 0f0, 0f0, -x * w, -y * w, -z * w,
                           (x * x + y * y + z * z) * w, w)
end

@inline function _meshopt_quadric_from_triangle(p0::_MeshoptVec, p1::_MeshoptVec, p2::_MeshoptVec,
                                                weight::Float32)
    p10x, p10y, p10z = p1.x - p0.x, p1.y - p0.y, p1.z - p0.z
    p20x, p20y, p20z = p2.x - p0.x, p2.y - p0.y, p2.z - p0.z
    nx, ny, nz, area = _meshopt_normalize(p10y * p20z - p10z * p20y, p10z * p20x - p10x * p20z,
                                          p10x * p20y - p10y * p20x)
    distance = nx * p0.x + ny * p0.y + nz * p0.z
    return _meshopt_quadric_from_plane(nx, ny, nz, -distance, sqrt(area) * weight)
end

@inline function _meshopt_quadric_from_triangle_edge(p0::_MeshoptVec, p1::_MeshoptVec,
                                                     p2::_MeshoptVec, weight::Float32)
    p10x, p10y, p10z = p1.x - p0.x, p1.y - p0.y, p1.z - p0.z
    lengthsq = p10x * p10x + p10y * p10y + p10z * p10z
    len = sqrt(lengthsq)
    p20x, p20y, p20z = p2.x - p0.x, p2.y - p0.y, p2.z - p0.z
    p20p = p20x * p10x + p20y * p10y + p20z * p10z
    px, py, pz, _ = _meshopt_normalize(p20x * lengthsq - p10x * p20p, p20y * lengthsq - p10y * p20p,
                                       p20z * lengthsq - p10z * p20p)
    distance = px * p0.x + py * p0.y + pz * p0.z
    return _meshopt_quadric_from_plane(px, py, pz, -distance, len * weight)
end

# quadricFromAttributes (simplifier.cpp:870-950); writes the gradients to `G`.
function _meshopt_quadric_from_attributes!(G::Vector{_MeshoptGrad}, p0::_MeshoptVec, p1::_MeshoptVec,
                                           p2::_MeshoptVec, attributes::Vector{Float32},
                                           i0::Int, i1::Int, i2::Int, attribute_count::Int)
    p10x, p10y, p10z = p1.x - p0.x, p1.y - p0.y, p1.z - p0.z
    p20x, p20y, p20z = p2.x - p0.x, p2.y - p0.y, p2.z - p0.z
    nx = p10y * p20z - p10z * p20y
    ny = p10z * p20x - p10x * p20z
    nz = p10x * p20y - p10y * p20x
    area = sqrt(nx * nx + ny * ny + nz * nz) * 0.5f0
    w = area
    d00 = p10x * p10x + p10y * p10y + p10z * p10z
    d01 = p10x * p20x + p10y * p20y + p10z * p20z
    d11 = p20x * p20x + p20y * p20y + p20z * p20z
    denom = d00 * d11 - d01 * d01
    denomr = denom == 0 ? 0f0 : 1f0 / denom
    gx1 = (d11 * p10x - d01 * p20x) * denomr
    gx2 = (d00 * p20x - d01 * p10x) * denomr
    gy1 = (d11 * p10y - d01 * p20y) * denomr
    gy2 = (d00 * p20y - d01 * p10y) * denomr
    gz1 = (d11 * p10z - d01 * p20z) * denomr
    gz2 = (d00 * p20z - d01 * p10z) * denomr
    a00 = a11 = a22 = a10 = a20 = a21 = b0 = b1 = b2 = c = 0f0
    @inbounds for k in 1:attribute_count
        a0 = attributes[i0 * attribute_count + k]
        a1 = attributes[i1 * attribute_count + k]
        a2 = attributes[i2 * attribute_count + k]
        gx = gx1 * (a1 - a0) + gx2 * (a2 - a0)
        gy = gy1 * (a1 - a0) + gy2 * (a2 - a0)
        gz = gz1 * (a1 - a0) + gz2 * (a2 - a0)
        gw = a0 - p0.x * gx - p0.y * gy - p0.z * gz
        a00 += w * (gx * gx)
        a11 += w * (gy * gy)
        a22 += w * (gz * gz)
        a10 += w * (gy * gx)
        a20 += w * (gz * gx)
        a21 += w * (gz * gy)
        b0 += w * (gx * gw)
        b1 += w * (gy * gw)
        b2 += w * (gz * gw)
        c += w * (gw * gw)
        G[k] = _MeshoptGrad(w * gx, w * gy, w * gz, w * gw)
    end
    return _MeshoptQuadric(a00, a11, a22, a10, a20, a21, b0, b1, b2, c, w)
end

# hasTriangleFlip (simplifier.cpp:1182-1198): does triangle abc flip when c becomes d?
@inline function _meshopt_has_triangle_flip(a::_MeshoptVec, b::_MeshoptVec, c::_MeshoptVec,
                                            d::_MeshoptVec)
    ebx, eby, ebz = b.x - a.x, b.y - a.y, b.z - a.z
    ecx, ecy, ecz = c.x - a.x, c.y - a.y, c.z - a.z
    edx, edy, edz = d.x - a.x, d.y - a.y, d.z - a.z
    nbcx = eby * ecz - ebz * ecy
    nbcy = ebz * ecx - ebx * ecz
    nbcz = ebx * ecy - eby * ecx
    nbdx = eby * edz - ebz * edy
    nbdy = ebz * edx - ebx * edz
    nbdz = ebx * edy - eby * edx
    ndp = nbcx * nbdx + nbcy * nbdy + nbcz * nbdz
    abc = nbcx * nbcx + nbcy * nbcy + nbcz * nbcz
    abd = nbdx * nbdx + nbdy * nbdy + nbdz * nbdz
    return ndp <= 0.25f0 * sqrt(abc * abd)
end

function _meshopt_has_triangle_flips(adj::_MeshoptAdjacency, positions::Vector{_MeshoptVec},
                                     collapse_remap::Vector{Int}, i0::Int, i1::Int)
    @inbounds begin
        v0 = positions[i0 + 1]
        v1 = positions[i1 + 1]
        for k in (adj.offsets[i0 + 1] + 1):adj.offsets[i0 + 2]
            a = collapse_remap[adj.next[k] + 1]
            b = collapse_remap[adj.prev[k] + 1]
            (a == i1 || b == i1 || a == b) && continue
            _meshopt_has_triangle_flip(positions[a + 1], positions[b + 1], v0, v1) && return true
        end
    end
    return false
end

@inline function _meshopt_complex_target(v::Int, target::Int, remap::Vector{Int}, loop::Vector{Int},
                                         loopback::Vector{Int})
    @inbounds begin
        r = remap[target + 1]
        lv = loop[v + 1]
        lv != -1 && remap[lv + 1] == r && return lv
        lb = loopback[v + 1]
        lb != -1 && remap[lb + 1] == r && return lb
    end
    return target
end

# The edge-collapse loop of meshopt_simplifyEdge (simplifier.cpp:2344-2626)
# for options = 0, no vertex lock and no position update. `indices` are
# 0-based; `attributes` holds `attribute_count` weighted values per vertex.
# Returns the simplified 0-based index list.
function _meshopt_simplify(indices_in::Vector{Int}, positions_in::Vector{Float32},
                           vertex_count::Int, attributes_in::Vector{Float32},
                           weights::Vector{Float32}, target_index_count::Int,
                           target_error::Float32)
    index_count = length(indices_in)
    result = copy(indices_in)
    target_index_count >= index_count && return result
    adj = _MeshoptAdjacency(zeros(Int, vertex_count + 1), Vector{Int}(undef, index_count),
                            Vector{Int}(undef, index_count))
    no_remap = Int[]
    _meshopt_update_adjacency!(adj, result, index_count, vertex_count, no_remap, false)
    remap, wedge = _meshopt_position_remap(positions_in, vertex_count)
    kind, loop, loopback = _meshopt_classify(adj, remap, wedge, vertex_count)
    positions = _meshopt_rescale_positions(positions_in, vertex_count)

    # rescaleAttributes with every weight positive (attribute_remap is the identity).
    attribute_count = length(weights)
    attributes = Vector{Float32}(undef, vertex_count * attribute_count)
    @inbounds for i in 0:(vertex_count - 1), k in 1:attribute_count
        attributes[i * attribute_count + k] = attributes_in[i * attribute_count + k] * weights[k]
    end

    quadrics = fill(_MeshoptQuadric(), vertex_count)
    attribute_quadrics = fill(_MeshoptQuadric(), attribute_count > 0 ? vertex_count : 0)
    attribute_gradients = fill(_MeshoptGrad(), vertex_count * attribute_count)

    # fillFaceQuadrics (simplifier.cpp:1057-1082).
    @inbounds for i in 1:3:index_count
        i0, i1, i2 = result[i], result[i + 1], result[i + 2]
        Q = _meshopt_quadric_from_triangle(positions[i0 + 1], positions[i1 + 1], positions[i2 + 1], 1f0)
        quadrics[remap[i0 + 1] + 1] += Q
        quadrics[remap[i1 + 1] + 1] += Q
        quadrics[remap[i2 + 1] + 1] += Q
    end
    # fillVertexQuadrics (simplifier.cpp:1084-1106): regularization weight 1e-7f.
    @inbounds for i in 0:(vertex_count - 1)
        remap[i + 1] == i || continue
        p = positions[i + 1]
        w = quadrics[i + 1].w * 1f-7
        quadrics[i + 1] += _meshopt_quadric_from_point(p.x, p.y, p.z, w)
    end
    # fillEdgeQuadrics (simplifier.cpp:1108-1157).
    @inbounds for i in 0:3:(index_count - 1)
        for e in 0:2
            i0 = result[i + e + 1]
            i1 = result[i + (e + 1) % 3 + 1]
            k0 = kind[i0 + 1]
            k1 = kind[i1 + 1]
            k0_edge = k0 == _MESHOPT_BORDER || k0 == _MESHOPT_SEAM
            k1_edge = k1 == _MESHOPT_BORDER || k1 == _MESHOPT_SEAM
            (k0_edge || k1_edge) || continue
            k0_edge && loop[i0 + 1] != i1 && continue
            k1_edge && loopback[i1 + 1] != i0 && continue
            i2 = result[i + (e + 2) % 3 + 1]
            weight = (k0 == _MESHOPT_BORDER || k1 == _MESHOPT_BORDER) ? 10f0 : 0.5f0
            Q = _meshopt_quadric_from_triangle_edge(positions[i0 + 1], positions[i1 + 1],
                                                    positions[i2 + 1], weight)
            QT = _meshopt_quadric_from_triangle(positions[i0 + 1], positions[i1 + 1],
                                                positions[i2 + 1], weight)
            Q += _MeshoptQuadric(QT.a00, QT.a11, QT.a22, QT.a10, QT.a20, QT.a21, QT.b0, QT.b1,
                                 QT.b2, QT.c, 0f0)
            quadrics[remap[i0 + 1] + 1] += Q
            quadrics[remap[i1 + 1] + 1] += Q
        end
    end
    # fillAttributeQuadrics (simplifier.cpp:1159-1179).
    if attribute_count > 0
        G = Vector{_MeshoptGrad}(undef, attribute_count)
        @inbounds for i in 1:3:index_count
            i0, i1, i2 = result[i], result[i + 1], result[i + 2]
            QA = _meshopt_quadric_from_attributes!(G, positions[i0 + 1], positions[i1 + 1],
                                                   positions[i2 + 1], attributes, i0, i1, i2,
                                                   attribute_count)
            for v in (i0, i1, i2)
                attribute_quadrics[v + 1] += QA
                for k in 1:attribute_count
                    attribute_gradients[v * attribute_count + k] += G[k]
                end
            end
        end
    end

    # boundEdgeCollapses (simplifier.cpp:1292-1308).
    dual_count = 0
    @inbounds for i in 0:(vertex_count - 1)
        k = kind[i + 1]
        (k == _MESHOPT_MANIFOLD || k == _MESHOPT_SEAM) &&
            (dual_count += adj.offsets[i + 2] - adj.offsets[i + 1])
    end
    capacity = (index_count - dual_count ÷ 2) + 3
    cv0 = Vector{Int}(undef, capacity)
    cv1 = Vector{Int}(undef, capacity)
    cbidi = Vector{Bool}(undef, capacity)
    cerror = Vector{Float32}(undef, capacity)
    order = Vector{Int}(undef, capacity)
    histogram = Vector{Int}(undef, 2560)
    collapse_remap = Vector{Int}(undef, vertex_count)
    collapse_locked = Vector{Bool}(undef, vertex_count)

    result_count = index_count
    result_error = 0f0
    vertex_error = 0f0
    error_limit = (target_error * target_error) / (1f0 * 1f0)

    while result_count > target_index_count
        _meshopt_update_adjacency!(adj, result, result_count, vertex_count, remap, true)

        # pickEdgeCollapses (simplifier.cpp:1310-1372).
        collapse_count = 0
        @inbounds for i in 0:3:(result_count - 1)
            collapse_count + 3 > capacity && break
            for e in 0:2
                i0 = result[i + e + 1]
                i1 = result[i + (e + 1) % 3 + 1]
                remap[i0 + 1] == remap[i1 + 1] && continue
                k0 = kind[i0 + 1]
                k1 = kind[i1 + 1]
                can01 = _MESHOPT_CAN_COLLAPSE[k0 + 1, k1 + 1]
                can10 = _MESHOPT_CAN_COLLAPSE[k1 + 1, k0 + 1]
                (can01 | can10) || continue
                _MESHOPT_HAS_OPPOSITE[k0 + 1, k1 + 1] && remap[i1 + 1] > remap[i0 + 1] && continue
                (k0 == _MESHOPT_BORDER || k0 == _MESHOPT_SEAM) && k1 != _MESHOPT_MANIFOLD &&
                    loop[i0 + 1] != i1 && continue
                (k1 == _MESHOPT_BORDER || k1 == _MESHOPT_SEAM) && k0 != _MESHOPT_MANIFOLD &&
                    loopback[i1 + 1] != i0 && continue
                collapse_count += 1
                if can01 & can10
                    cv0[collapse_count] = i0
                    cv1[collapse_count] = i1
                    cbidi[collapse_count] = true
                else
                    cv0[collapse_count] = can01 ? i0 : i1
                    cv1[collapse_count] = can01 ? i1 : i0
                    cbidi[collapse_count] = false
                end
            end
        end
        collapse_count == 0 && break

        # rankEdgeCollapses (simplifier.cpp:1374-1450).
        @inbounds for c in 1:collapse_count
            i0 = cv0[c]
            i1 = cv1[c]
            bidi = cbidi[c]
            ei = _meshopt_quadric_error(quadrics[remap[i0 + 1] + 1], positions[i1 + 1])
            ej = bidi ? _meshopt_quadric_error(quadrics[remap[i1 + 1] + 1], positions[i0 + 1]) :
                 floatmax(Float32)
            if attribute_count > 0
                ei += _meshopt_quadric_error(attribute_quadrics[i0 + 1], attribute_gradients, i0,
                                             attribute_count, positions[i1 + 1], attributes, i1)
                ej += bidi ? _meshopt_quadric_error(attribute_quadrics[i1 + 1], attribute_gradients,
                                                    i1, attribute_count, positions[i0 + 1],
                                                    attributes, i0) : 0f0
                if kind[i0 + 1] == _MESHOPT_SEAM
                    s0 = wedge[i0 + 1]
                    s1 = loop[i0 + 1] == i1 ? loopback[s0 + 1] : loop[s0 + 1]
                    s1 = s1 != -1 ? s1 : wedge[i1 + 1]
                    ei += _meshopt_quadric_error(attribute_quadrics[s0 + 1], attribute_gradients, s0,
                                                 attribute_count, positions[s1 + 1], attributes, s1)
                    ej += bidi ? _meshopt_quadric_error(attribute_quadrics[s1 + 1],
                                                        attribute_gradients, s1, attribute_count,
                                                        positions[s0 + 1], attributes, s0) : 0f0
                else
                    if kind[i0 + 1] == _MESHOPT_COMPLEX
                        v = wedge[i0 + 1]
                        while v != i0
                            t = _meshopt_complex_target(v, i1, remap, loop, loopback)
                            ei += _meshopt_quadric_error(attribute_quadrics[v + 1], attribute_gradients,
                                                         v, attribute_count, positions[t + 1],
                                                         attributes, t)
                            v = wedge[v + 1]
                        end
                    end
                    if kind[i1 + 1] == _MESHOPT_COMPLEX && bidi
                        v = wedge[i1 + 1]
                        while v != i1
                            t = _meshopt_complex_target(v, i0, remap, loop, loopback)
                            ej += _meshopt_quadric_error(attribute_quadrics[v + 1], attribute_gradients,
                                                         v, attribute_count, positions[t + 1],
                                                         attributes, t)
                            v = wedge[v + 1]
                        end
                    end
                end
            end
            rev = bidi & (ej < ei)
            cv0[c] = rev ? i1 : i0
            cv1[c] = rev ? i0 : i1
            cerror[c] = ej < ei ? ej : ei
        end

        # sortEdgeCollapses (simplifier.cpp:1452-1496): counting sort on the top
        # 12 bits of the error below the sign bit, clamped to 2560 bins.
        fill!(histogram, 0)
        @inbounds for c in 1:collapse_count
            key = min(Int((reinterpret(UInt32, cerror[c]) << 1) >> 20), 2559)
            histogram[key + 1] += 1
        end
        histogram_sum = 0
        @inbounds for b in 1:2560
            count = histogram[b]
            histogram[b] = histogram_sum
            histogram_sum += count
        end
        @inbounds for c in 1:collapse_count
            key = min(Int((reinterpret(UInt32, cerror[c]) << 1) >> 20), 2559)
            histogram[key + 1] += 1
            order[histogram[key + 1]] = c
        end

        triangle_collapse_goal = (result_count - target_index_count) ÷ 3
        @inbounds for i in 0:(vertex_count - 1)
            collapse_remap[i + 1] = i
        end
        fill!(collapse_locked, false)

        # performEdgeCollapses (simplifier.cpp:1498-1636).
        edge_collapses = 0
        triangle_collapses = 0
        edge_collapse_goal = triangle_collapse_goal ÷ 2
        @inbounds for n in 1:collapse_count
            c = order[n]
            err = cerror[c]
            err > error_limit && break
            triangle_collapses >= triangle_collapse_goal && break
            error_goal = edge_collapse_goal < collapse_count ?
                         1.5f0 * cerror[order[edge_collapse_goal + 1]] : floatmax(Float32)
            err > error_goal && err > result_error &&
                triangle_collapses > triangle_collapse_goal ÷ 6 && break
            i0 = cv0[c]
            i1 = cv1[c]
            r0 = remap[i0 + 1]
            r1 = remap[i1 + 1]
            k = kind[i0 + 1]
            (collapse_locked[r0 + 1] | collapse_locked[r1 + 1]) && continue
            if _meshopt_has_triangle_flips(adj, positions, collapse_remap, r0, r1)
                edge_collapse_goal += 1
                continue
            end
            if k == _MESHOPT_COMPLEX
                v = i0
                while true
                    collapse_remap[v + 1] = _meshopt_complex_target(v, i1, remap, loop, loopback)
                    v = wedge[v + 1]
                    v == i0 && break
                end
            elseif k == _MESHOPT_SEAM
                s0 = wedge[i0 + 1]
                s1 = loop[i0 + 1] == i1 ? loopback[s0 + 1] : loop[s0 + 1]
                s1 = s1 != -1 ? s1 : wedge[i1 + 1]
                collapse_remap[i0 + 1] = i1
                collapse_remap[s0 + 1] = s1
            else
                collapse_remap[i0 + 1] = i1
            end
            collapse_locked[r0 + 1] = true
            collapse_locked[r1 + 1] = true
            triangle_collapses += k == _MESHOPT_BORDER ? 1 : 2
            edge_collapses += 1
            result_error = result_error < err ? err : result_error
        end
        edge_collapses == 0 && break

        # updateQuadrics (simplifier.cpp:1638-1673).
        @inbounds for i0 in 0:(vertex_count - 1)
            i1 = collapse_remap[i0 + 1]
            i1 == i0 && continue
            r0 = remap[i0 + 1]
            r1 = remap[i1 + 1]
            i0 == r0 && (quadrics[r1 + 1] += quadrics[r0 + 1])
            if attribute_count > 0
                attribute_quadrics[i1 + 1] += attribute_quadrics[i0 + 1]
                for k in 1:attribute_count
                    attribute_gradients[i1 * attribute_count + k] += attribute_gradients[i0 * attribute_count + k]
                end
                if i0 == r0
                    derr = _meshopt_quadric_error(quadrics[r0 + 1], positions[r1 + 1])
                    vertex_error = vertex_error < derr ? derr : vertex_error
                end
            end
        end
        vertex_error = attribute_count == 0 ? result_error : vertex_error

        # remapEdgeLoops (simplifier.cpp:1845-1864) for loop and loopback.
        for edge_loop in (loop, loopback)
            @inbounds for i in 0:(vertex_count - 1)
                l = edge_loop[i + 1]
                l == -1 && continue
                r = collapse_remap[l + 1]
                edge_loop[i + 1] = i == r ?
                    (edge_loop[l + 1] != -1 ? collapse_remap[edge_loop[l + 1] + 1] : -1) : r
            end
        end

        # remapIndexBuffer (simplifier.cpp:1811-1843).
        write = 0
        @inbounds for i in 1:3:result_count
            v0 = collapse_remap[result[i] + 1]
            v1 = collapse_remap[result[i + 1] + 1]
            v2 = collapse_remap[result[i + 2] + 1]
            q0 = remap[v0 + 1]
            q1 = remap[v1 + 1]
            q2 = remap[v2 + 1]
            if q0 != q1 && q0 != q2 && q1 != q2
                result[write + 1] = v0
                result[write + 2] = v1
                result[write + 3] = v2
                write += 3
            end
        end
        result_count = write
    end
    return resize!(result, result_count)
end

"""
    simplify_geometry(geometry, count) -> BufferGeometry

Reduce the triangle count of `geometry` by edge collapses (three.js r186
`new SimplifyModifier().modify(geometry, count)`), aiming to remove about
`count` vertices. As in three.js the target index count is
`max(3, floor(3n_faces * clamp(1 - count / n_vertices, 0, 1) / 3) * 3)`, a
`count` of at least `n_vertices` simplifies as far as the topology allows, and
a non-positive `count` removes nothing but still compacts the vertices.

three.js r186 implements the modifier with meshoptimizer 1.1's
`meshopt_simplify` (`meshopt_simplifyWithAttributes` when the geometry has
normals or UVs, with attribute weights 0.25 for each normal component and 0.5
for each UV component) at `target_error = 1`; this is a Float32 port of that
code path, so the same edges collapse in the same order and the resulting index
is the one three.js returns. Collapses keep original vertices (no vertex is
moved). The result is indexed, and its vertices are the referenced input
vertices in order of first use by the simplified index (meshoptimizer
`compactMesh`), with positions, `normals`, `uvs` and every named attribute
except morph targets carried over; draw groups and the draw range are dropped.
An unindexed input (an empty index, or the identity index that
[`to_non_indexed`](@ref) produces) is first welded with
[`merge_vertices`](@ref), as three.js does.

Throws an `ArgumentError` for a NaN `count`, non-finite positions, normals or
UVs, and a geometry without triangles (three.js fails an assertion).
"""
function simplify_geometry(geo::BufferGeometry, count::Real)
    context = "simplify_geometry"
    count isa Bool && throw(ArgumentError("$context count must be a number"))
    isnan(count) && throw(ArgumentError("$context count must not be NaN"))
    _validate_geometry_vertices(geo, context)
    _modifier_vertex_attribute(geo, geo.positions, 3, context, "positions")
    _modifier_vertex_attribute(geo, geo.normals, 3, context, "normals")
    _modifier_vertex_attribute(geo, geo.uvs, 2, context, "uvs")
    keep = Dict{Symbol,BufferAttribute}()
    for (name, attr) in geo.attributes
        startswith(String(name), "morph") && continue
        length(attr.data) >= attr.item_size * geo.n_vertices ||
            throw(ArgumentError("$context: attribute :$name must cover n_vertices"))
        keep[name] = attr
    end
    if _modifier_unindexed(geo)
        rem(geo.n_vertices, 3) == 0 ||
            throw(ArgumentError("$context: unindexed geometry must hold whole triangles " *
                                "(n_vertices = $(geo.n_vertices) is not a multiple of 3)"))
        work = merge_vertices(BufferGeometry(geo.positions, geo.normals, geo.uvs, Int[],
                                             geo.n_vertices, 0, keep))
        index = work.indices .- 1
    else
        index = _modifier_corners(geo, context) .- 1
        work = BufferGeometry(geo.positions, geo.normals, geo.uvs, index .+ 1, geo.n_vertices,
                              geo.n_faces, keep)
    end
    n = work.n_vertices
    L = length(index)
    L >= 3 || throw(ArgumentError("$context requires at least one triangle (three.js " *
                                  "SimplifyModifier fails an assertion on empty geometry)"))
    ratio = min(1.0, max(0.0, 1.0 - Float64(count) / n))
    target = max(3, floor(Int, L * ratio / 3) * 3)
    positions = Float32.(view(work.positions, 1:3n))
    all(isfinite, positions) ||
        throw(ArgumentError("$context: positions must be finite in Float32, which three.js " *
                            "stores them in"))
    has_normals = !isempty(work.normals)
    has_uvs = !isempty(work.uvs)
    stride = 3 * has_normals + 2 * has_uvs
    attributes = Vector{Float32}(undef, stride * n)
    @inbounds for i in 0:(n - 1)
        o = stride * i
        if has_normals
            for k in 1:3
                attributes[o + k] = Float32(work.normals[3i + k])
            end
            o += 3
        end
        if has_uvs
            for k in 1:2
                attributes[o + k] = Float32(work.uvs[2i + k])
            end
        end
    end
    weights = Float32[]
    has_normals && append!(weights, (0.25f0, 0.25f0, 0.25f0))
    has_uvs && append!(weights, (0.5f0, 0.5f0))
    simplified = _meshopt_simplify(index, positions, n, attributes, weights, target, 1f0)
    # compactMesh: meshopt_optimizeVertexFetchRemap numbers vertices by first use.
    remap = fill(-1, n)
    sources = Int[]
    @inbounds for (k, v) in enumerate(simplified)
        if remap[v + 1] == -1
            push!(sources, v)
            remap[v + 1] = length(sources) - 1
        end
        simplified[k] = remap[v + 1] + 1
    end
    m = length(sources)
    gather(data::AbstractVector, size::Int) = begin
        out = similar(data, size * m)
        @inbounds for (dst, src) in enumerate(sources), k in 1:size
            out[size * (dst - 1) + k] = data[size * src + k]
        end
        out
    end
    out_attributes = Dict{Symbol,BufferAttribute}()
    for (name, attr) in work.attributes
        out_attributes[name] = BufferAttribute(gather(attr.data, attr.item_size), attr.item_size)
    end
    return BufferGeometry(gather(work.positions, 3), has_normals ? gather(work.normals, 3) : Float64[],
                          has_uvs ? gather(work.uvs, 2) : Float64[], simplified, m,
                          length(simplified) ÷ 3, out_attributes)
end

# ============================ MarchingCubes ============================

# MarchingCubes.js:969-1259 (Paul Bourke's tables), reproduced exactly.
const _MC_EDGE_TABLE = Int32[
    0x000, 0x109, 0x203, 0x30a, 0x406, 0x50f, 0x605, 0x70c,
    0x80c, 0x905, 0xa0f, 0xb06, 0xc0a, 0xd03, 0xe09, 0xf00,
    0x190, 0x099, 0x393, 0x29a, 0x596, 0x49f, 0x795, 0x69c,
    0x99c, 0x895, 0xb9f, 0xa96, 0xd9a, 0xc93, 0xf99, 0xe90,
    0x230, 0x339, 0x033, 0x13a, 0x636, 0x73f, 0x435, 0x53c,
    0xa3c, 0xb35, 0x83f, 0x936, 0xe3a, 0xf33, 0xc39, 0xd30,
    0x3a0, 0x2a9, 0x1a3, 0x0aa, 0x7a6, 0x6af, 0x5a5, 0x4ac,
    0xbac, 0xaa5, 0x9af, 0x8a6, 0xfaa, 0xea3, 0xda9, 0xca0,
    0x460, 0x569, 0x663, 0x76a, 0x066, 0x16f, 0x265, 0x36c,
    0xc6c, 0xd65, 0xe6f, 0xf66, 0x86a, 0x963, 0xa69, 0xb60,
    0x5f0, 0x4f9, 0x7f3, 0x6fa, 0x1f6, 0x0ff, 0x3f5, 0x2fc,
    0xdfc, 0xcf5, 0xfff, 0xef6, 0x9fa, 0x8f3, 0xbf9, 0xaf0,
    0x650, 0x759, 0x453, 0x55a, 0x256, 0x35f, 0x055, 0x15c,
    0xe5c, 0xf55, 0xc5f, 0xd56, 0xa5a, 0xb53, 0x859, 0x950,
    0x7c0, 0x6c9, 0x5c3, 0x4ca, 0x3c6, 0x2cf, 0x1c5, 0x0cc,
    0xfcc, 0xec5, 0xdcf, 0xcc6, 0xbca, 0xac3, 0x9c9, 0x8c0,
    0x8c0, 0x9c9, 0xac3, 0xbca, 0xcc6, 0xdcf, 0xec5, 0xfcc,
    0x0cc, 0x1c5, 0x2cf, 0x3c6, 0x4ca, 0x5c3, 0x6c9, 0x7c0,
    0x950, 0x859, 0xb53, 0xa5a, 0xd56, 0xc5f, 0xf55, 0xe5c,
    0x15c, 0x055, 0x35f, 0x256, 0x55a, 0x453, 0x759, 0x650,
    0xaf0, 0xbf9, 0x8f3, 0x9fa, 0xef6, 0xfff, 0xcf5, 0xdfc,
    0x2fc, 0x3f5, 0x0ff, 0x1f6, 0x6fa, 0x7f3, 0x4f9, 0x5f0,
    0xb60, 0xa69, 0x963, 0x86a, 0xf66, 0xe6f, 0xd65, 0xc6c,
    0x36c, 0x265, 0x16f, 0x066, 0x76a, 0x663, 0x569, 0x460,
    0xca0, 0xda9, 0xea3, 0xfaa, 0x8a6, 0x9af, 0xaa5, 0xbac,
    0x4ac, 0x5a5, 0x6af, 0x7a6, 0x0aa, 0x1a3, 0x2a9, 0x3a0,
    0xd30, 0xc39, 0xf33, 0xe3a, 0x936, 0x83f, 0xb35, 0xa3c,
    0x53c, 0x435, 0x73f, 0x636, 0x13a, 0x033, 0x339, 0x230,
    0xe90, 0xf99, 0xc93, 0xd9a, 0xa96, 0xb9f, 0x895, 0x99c,
    0x69c, 0x795, 0x49f, 0x596, 0x29a, 0x393, 0x099, 0x190,
    0xf00, 0xe09, 0xd03, 0xc0a, 0xb06, 0xa0f, 0x905, 0x80c,
    0x70c, 0x605, 0x50f, 0x406, 0x30a, 0x203, 0x109, 0x000
]

const _MC_TRI_TABLE = Int32[
    -1, -1, -1, -1, -1, -1, -1, -1, -1, -1, -1, -1, -1, -1, -1, -1,
    0, 8, 3, -1, -1, -1, -1, -1, -1, -1, -1, -1, -1, -1, -1, -1,
    0, 1, 9, -1, -1, -1, -1, -1, -1, -1, -1, -1, -1, -1, -1, -1,
    1, 8, 3, 9, 8, 1, -1, -1, -1, -1, -1, -1, -1, -1, -1, -1,
    1, 2, 10, -1, -1, -1, -1, -1, -1, -1, -1, -1, -1, -1, -1, -1,
    0, 8, 3, 1, 2, 10, -1, -1, -1, -1, -1, -1, -1, -1, -1, -1,
    9, 2, 10, 0, 2, 9, -1, -1, -1, -1, -1, -1, -1, -1, -1, -1,
    2, 8, 3, 2, 10, 8, 10, 9, 8, -1, -1, -1, -1, -1, -1, -1,
    3, 11, 2, -1, -1, -1, -1, -1, -1, -1, -1, -1, -1, -1, -1, -1,
    0, 11, 2, 8, 11, 0, -1, -1, -1, -1, -1, -1, -1, -1, -1, -1,
    1, 9, 0, 2, 3, 11, -1, -1, -1, -1, -1, -1, -1, -1, -1, -1,
    1, 11, 2, 1, 9, 11, 9, 8, 11, -1, -1, -1, -1, -1, -1, -1,
    3, 10, 1, 11, 10, 3, -1, -1, -1, -1, -1, -1, -1, -1, -1, -1,
    0, 10, 1, 0, 8, 10, 8, 11, 10, -1, -1, -1, -1, -1, -1, -1,
    3, 9, 0, 3, 11, 9, 11, 10, 9, -1, -1, -1, -1, -1, -1, -1,
    9, 8, 10, 10, 8, 11, -1, -1, -1, -1, -1, -1, -1, -1, -1, -1,
    4, 7, 8, -1, -1, -1, -1, -1, -1, -1, -1, -1, -1, -1, -1, -1,
    4, 3, 0, 7, 3, 4, -1, -1, -1, -1, -1, -1, -1, -1, -1, -1,
    0, 1, 9, 8, 4, 7, -1, -1, -1, -1, -1, -1, -1, -1, -1, -1,
    4, 1, 9, 4, 7, 1, 7, 3, 1, -1, -1, -1, -1, -1, -1, -1,
    1, 2, 10, 8, 4, 7, -1, -1, -1, -1, -1, -1, -1, -1, -1, -1,
    3, 4, 7, 3, 0, 4, 1, 2, 10, -1, -1, -1, -1, -1, -1, -1,
    9, 2, 10, 9, 0, 2, 8, 4, 7, -1, -1, -1, -1, -1, -1, -1,
    2, 10, 9, 2, 9, 7, 2, 7, 3, 7, 9, 4, -1, -1, -1, -1,
    8, 4, 7, 3, 11, 2, -1, -1, -1, -1, -1, -1, -1, -1, -1, -1,
    11, 4, 7, 11, 2, 4, 2, 0, 4, -1, -1, -1, -1, -1, -1, -1,
    9, 0, 1, 8, 4, 7, 2, 3, 11, -1, -1, -1, -1, -1, -1, -1,
    4, 7, 11, 9, 4, 11, 9, 11, 2, 9, 2, 1, -1, -1, -1, -1,
    3, 10, 1, 3, 11, 10, 7, 8, 4, -1, -1, -1, -1, -1, -1, -1,
    1, 11, 10, 1, 4, 11, 1, 0, 4, 7, 11, 4, -1, -1, -1, -1,
    4, 7, 8, 9, 0, 11, 9, 11, 10, 11, 0, 3, -1, -1, -1, -1,
    4, 7, 11, 4, 11, 9, 9, 11, 10, -1, -1, -1, -1, -1, -1, -1,
    9, 5, 4, -1, -1, -1, -1, -1, -1, -1, -1, -1, -1, -1, -1, -1,
    9, 5, 4, 0, 8, 3, -1, -1, -1, -1, -1, -1, -1, -1, -1, -1,
    0, 5, 4, 1, 5, 0, -1, -1, -1, -1, -1, -1, -1, -1, -1, -1,
    8, 5, 4, 8, 3, 5, 3, 1, 5, -1, -1, -1, -1, -1, -1, -1,
    1, 2, 10, 9, 5, 4, -1, -1, -1, -1, -1, -1, -1, -1, -1, -1,
    3, 0, 8, 1, 2, 10, 4, 9, 5, -1, -1, -1, -1, -1, -1, -1,
    5, 2, 10, 5, 4, 2, 4, 0, 2, -1, -1, -1, -1, -1, -1, -1,
    2, 10, 5, 3, 2, 5, 3, 5, 4, 3, 4, 8, -1, -1, -1, -1,
    9, 5, 4, 2, 3, 11, -1, -1, -1, -1, -1, -1, -1, -1, -1, -1,
    0, 11, 2, 0, 8, 11, 4, 9, 5, -1, -1, -1, -1, -1, -1, -1,
    0, 5, 4, 0, 1, 5, 2, 3, 11, -1, -1, -1, -1, -1, -1, -1,
    2, 1, 5, 2, 5, 8, 2, 8, 11, 4, 8, 5, -1, -1, -1, -1,
    10, 3, 11, 10, 1, 3, 9, 5, 4, -1, -1, -1, -1, -1, -1, -1,
    4, 9, 5, 0, 8, 1, 8, 10, 1, 8, 11, 10, -1, -1, -1, -1,
    5, 4, 0, 5, 0, 11, 5, 11, 10, 11, 0, 3, -1, -1, -1, -1,
    5, 4, 8, 5, 8, 10, 10, 8, 11, -1, -1, -1, -1, -1, -1, -1,
    9, 7, 8, 5, 7, 9, -1, -1, -1, -1, -1, -1, -1, -1, -1, -1,
    9, 3, 0, 9, 5, 3, 5, 7, 3, -1, -1, -1, -1, -1, -1, -1,
    0, 7, 8, 0, 1, 7, 1, 5, 7, -1, -1, -1, -1, -1, -1, -1,
    1, 5, 3, 3, 5, 7, -1, -1, -1, -1, -1, -1, -1, -1, -1, -1,
    9, 7, 8, 9, 5, 7, 10, 1, 2, -1, -1, -1, -1, -1, -1, -1,
    10, 1, 2, 9, 5, 0, 5, 3, 0, 5, 7, 3, -1, -1, -1, -1,
    8, 0, 2, 8, 2, 5, 8, 5, 7, 10, 5, 2, -1, -1, -1, -1,
    2, 10, 5, 2, 5, 3, 3, 5, 7, -1, -1, -1, -1, -1, -1, -1,
    7, 9, 5, 7, 8, 9, 3, 11, 2, -1, -1, -1, -1, -1, -1, -1,
    9, 5, 7, 9, 7, 2, 9, 2, 0, 2, 7, 11, -1, -1, -1, -1,
    2, 3, 11, 0, 1, 8, 1, 7, 8, 1, 5, 7, -1, -1, -1, -1,
    11, 2, 1, 11, 1, 7, 7, 1, 5, -1, -1, -1, -1, -1, -1, -1,
    9, 5, 8, 8, 5, 7, 10, 1, 3, 10, 3, 11, -1, -1, -1, -1,
    5, 7, 0, 5, 0, 9, 7, 11, 0, 1, 0, 10, 11, 10, 0, -1,
    11, 10, 0, 11, 0, 3, 10, 5, 0, 8, 0, 7, 5, 7, 0, -1,
    11, 10, 5, 7, 11, 5, -1, -1, -1, -1, -1, -1, -1, -1, -1, -1,
    10, 6, 5, -1, -1, -1, -1, -1, -1, -1, -1, -1, -1, -1, -1, -1,
    0, 8, 3, 5, 10, 6, -1, -1, -1, -1, -1, -1, -1, -1, -1, -1,
    9, 0, 1, 5, 10, 6, -1, -1, -1, -1, -1, -1, -1, -1, -1, -1,
    1, 8, 3, 1, 9, 8, 5, 10, 6, -1, -1, -1, -1, -1, -1, -1,
    1, 6, 5, 2, 6, 1, -1, -1, -1, -1, -1, -1, -1, -1, -1, -1,
    1, 6, 5, 1, 2, 6, 3, 0, 8, -1, -1, -1, -1, -1, -1, -1,
    9, 6, 5, 9, 0, 6, 0, 2, 6, -1, -1, -1, -1, -1, -1, -1,
    5, 9, 8, 5, 8, 2, 5, 2, 6, 3, 2, 8, -1, -1, -1, -1,
    2, 3, 11, 10, 6, 5, -1, -1, -1, -1, -1, -1, -1, -1, -1, -1,
    11, 0, 8, 11, 2, 0, 10, 6, 5, -1, -1, -1, -1, -1, -1, -1,
    0, 1, 9, 2, 3, 11, 5, 10, 6, -1, -1, -1, -1, -1, -1, -1,
    5, 10, 6, 1, 9, 2, 9, 11, 2, 9, 8, 11, -1, -1, -1, -1,
    6, 3, 11, 6, 5, 3, 5, 1, 3, -1, -1, -1, -1, -1, -1, -1,
    0, 8, 11, 0, 11, 5, 0, 5, 1, 5, 11, 6, -1, -1, -1, -1,
    3, 11, 6, 0, 3, 6, 0, 6, 5, 0, 5, 9, -1, -1, -1, -1,
    6, 5, 9, 6, 9, 11, 11, 9, 8, -1, -1, -1, -1, -1, -1, -1,
    5, 10, 6, 4, 7, 8, -1, -1, -1, -1, -1, -1, -1, -1, -1, -1,
    4, 3, 0, 4, 7, 3, 6, 5, 10, -1, -1, -1, -1, -1, -1, -1,
    1, 9, 0, 5, 10, 6, 8, 4, 7, -1, -1, -1, -1, -1, -1, -1,
    10, 6, 5, 1, 9, 7, 1, 7, 3, 7, 9, 4, -1, -1, -1, -1,
    6, 1, 2, 6, 5, 1, 4, 7, 8, -1, -1, -1, -1, -1, -1, -1,
    1, 2, 5, 5, 2, 6, 3, 0, 4, 3, 4, 7, -1, -1, -1, -1,
    8, 4, 7, 9, 0, 5, 0, 6, 5, 0, 2, 6, -1, -1, -1, -1,
    7, 3, 9, 7, 9, 4, 3, 2, 9, 5, 9, 6, 2, 6, 9, -1,
    3, 11, 2, 7, 8, 4, 10, 6, 5, -1, -1, -1, -1, -1, -1, -1,
    5, 10, 6, 4, 7, 2, 4, 2, 0, 2, 7, 11, -1, -1, -1, -1,
    0, 1, 9, 4, 7, 8, 2, 3, 11, 5, 10, 6, -1, -1, -1, -1,
    9, 2, 1, 9, 11, 2, 9, 4, 11, 7, 11, 4, 5, 10, 6, -1,
    8, 4, 7, 3, 11, 5, 3, 5, 1, 5, 11, 6, -1, -1, -1, -1,
    5, 1, 11, 5, 11, 6, 1, 0, 11, 7, 11, 4, 0, 4, 11, -1,
    0, 5, 9, 0, 6, 5, 0, 3, 6, 11, 6, 3, 8, 4, 7, -1,
    6, 5, 9, 6, 9, 11, 4, 7, 9, 7, 11, 9, -1, -1, -1, -1,
    10, 4, 9, 6, 4, 10, -1, -1, -1, -1, -1, -1, -1, -1, -1, -1,
    4, 10, 6, 4, 9, 10, 0, 8, 3, -1, -1, -1, -1, -1, -1, -1,
    10, 0, 1, 10, 6, 0, 6, 4, 0, -1, -1, -1, -1, -1, -1, -1,
    8, 3, 1, 8, 1, 6, 8, 6, 4, 6, 1, 10, -1, -1, -1, -1,
    1, 4, 9, 1, 2, 4, 2, 6, 4, -1, -1, -1, -1, -1, -1, -1,
    3, 0, 8, 1, 2, 9, 2, 4, 9, 2, 6, 4, -1, -1, -1, -1,
    0, 2, 4, 4, 2, 6, -1, -1, -1, -1, -1, -1, -1, -1, -1, -1,
    8, 3, 2, 8, 2, 4, 4, 2, 6, -1, -1, -1, -1, -1, -1, -1,
    10, 4, 9, 10, 6, 4, 11, 2, 3, -1, -1, -1, -1, -1, -1, -1,
    0, 8, 2, 2, 8, 11, 4, 9, 10, 4, 10, 6, -1, -1, -1, -1,
    3, 11, 2, 0, 1, 6, 0, 6, 4, 6, 1, 10, -1, -1, -1, -1,
    6, 4, 1, 6, 1, 10, 4, 8, 1, 2, 1, 11, 8, 11, 1, -1,
    9, 6, 4, 9, 3, 6, 9, 1, 3, 11, 6, 3, -1, -1, -1, -1,
    8, 11, 1, 8, 1, 0, 11, 6, 1, 9, 1, 4, 6, 4, 1, -1,
    3, 11, 6, 3, 6, 0, 0, 6, 4, -1, -1, -1, -1, -1, -1, -1,
    6, 4, 8, 11, 6, 8, -1, -1, -1, -1, -1, -1, -1, -1, -1, -1,
    7, 10, 6, 7, 8, 10, 8, 9, 10, -1, -1, -1, -1, -1, -1, -1,
    0, 7, 3, 0, 10, 7, 0, 9, 10, 6, 7, 10, -1, -1, -1, -1,
    10, 6, 7, 1, 10, 7, 1, 7, 8, 1, 8, 0, -1, -1, -1, -1,
    10, 6, 7, 10, 7, 1, 1, 7, 3, -1, -1, -1, -1, -1, -1, -1,
    1, 2, 6, 1, 6, 8, 1, 8, 9, 8, 6, 7, -1, -1, -1, -1,
    2, 6, 9, 2, 9, 1, 6, 7, 9, 0, 9, 3, 7, 3, 9, -1,
    7, 8, 0, 7, 0, 6, 6, 0, 2, -1, -1, -1, -1, -1, -1, -1,
    7, 3, 2, 6, 7, 2, -1, -1, -1, -1, -1, -1, -1, -1, -1, -1,
    2, 3, 11, 10, 6, 8, 10, 8, 9, 8, 6, 7, -1, -1, -1, -1,
    2, 0, 7, 2, 7, 11, 0, 9, 7, 6, 7, 10, 9, 10, 7, -1,
    1, 8, 0, 1, 7, 8, 1, 10, 7, 6, 7, 10, 2, 3, 11, -1,
    11, 2, 1, 11, 1, 7, 10, 6, 1, 6, 7, 1, -1, -1, -1, -1,
    8, 9, 6, 8, 6, 7, 9, 1, 6, 11, 6, 3, 1, 3, 6, -1,
    0, 9, 1, 11, 6, 7, -1, -1, -1, -1, -1, -1, -1, -1, -1, -1,
    7, 8, 0, 7, 0, 6, 3, 11, 0, 11, 6, 0, -1, -1, -1, -1,
    7, 11, 6, -1, -1, -1, -1, -1, -1, -1, -1, -1, -1, -1, -1, -1,
    7, 6, 11, -1, -1, -1, -1, -1, -1, -1, -1, -1, -1, -1, -1, -1,
    3, 0, 8, 11, 7, 6, -1, -1, -1, -1, -1, -1, -1, -1, -1, -1,
    0, 1, 9, 11, 7, 6, -1, -1, -1, -1, -1, -1, -1, -1, -1, -1,
    8, 1, 9, 8, 3, 1, 11, 7, 6, -1, -1, -1, -1, -1, -1, -1,
    10, 1, 2, 6, 11, 7, -1, -1, -1, -1, -1, -1, -1, -1, -1, -1,
    1, 2, 10, 3, 0, 8, 6, 11, 7, -1, -1, -1, -1, -1, -1, -1,
    2, 9, 0, 2, 10, 9, 6, 11, 7, -1, -1, -1, -1, -1, -1, -1,
    6, 11, 7, 2, 10, 3, 10, 8, 3, 10, 9, 8, -1, -1, -1, -1,
    7, 2, 3, 6, 2, 7, -1, -1, -1, -1, -1, -1, -1, -1, -1, -1,
    7, 0, 8, 7, 6, 0, 6, 2, 0, -1, -1, -1, -1, -1, -1, -1,
    2, 7, 6, 2, 3, 7, 0, 1, 9, -1, -1, -1, -1, -1, -1, -1,
    1, 6, 2, 1, 8, 6, 1, 9, 8, 8, 7, 6, -1, -1, -1, -1,
    10, 7, 6, 10, 1, 7, 1, 3, 7, -1, -1, -1, -1, -1, -1, -1,
    10, 7, 6, 1, 7, 10, 1, 8, 7, 1, 0, 8, -1, -1, -1, -1,
    0, 3, 7, 0, 7, 10, 0, 10, 9, 6, 10, 7, -1, -1, -1, -1,
    7, 6, 10, 7, 10, 8, 8, 10, 9, -1, -1, -1, -1, -1, -1, -1,
    6, 8, 4, 11, 8, 6, -1, -1, -1, -1, -1, -1, -1, -1, -1, -1,
    3, 6, 11, 3, 0, 6, 0, 4, 6, -1, -1, -1, -1, -1, -1, -1,
    8, 6, 11, 8, 4, 6, 9, 0, 1, -1, -1, -1, -1, -1, -1, -1,
    9, 4, 6, 9, 6, 3, 9, 3, 1, 11, 3, 6, -1, -1, -1, -1,
    6, 8, 4, 6, 11, 8, 2, 10, 1, -1, -1, -1, -1, -1, -1, -1,
    1, 2, 10, 3, 0, 11, 0, 6, 11, 0, 4, 6, -1, -1, -1, -1,
    4, 11, 8, 4, 6, 11, 0, 2, 9, 2, 10, 9, -1, -1, -1, -1,
    10, 9, 3, 10, 3, 2, 9, 4, 3, 11, 3, 6, 4, 6, 3, -1,
    8, 2, 3, 8, 4, 2, 4, 6, 2, -1, -1, -1, -1, -1, -1, -1,
    0, 4, 2, 4, 6, 2, -1, -1, -1, -1, -1, -1, -1, -1, -1, -1,
    1, 9, 0, 2, 3, 4, 2, 4, 6, 4, 3, 8, -1, -1, -1, -1,
    1, 9, 4, 1, 4, 2, 2, 4, 6, -1, -1, -1, -1, -1, -1, -1,
    8, 1, 3, 8, 6, 1, 8, 4, 6, 6, 10, 1, -1, -1, -1, -1,
    10, 1, 0, 10, 0, 6, 6, 0, 4, -1, -1, -1, -1, -1, -1, -1,
    4, 6, 3, 4, 3, 8, 6, 10, 3, 0, 3, 9, 10, 9, 3, -1,
    10, 9, 4, 6, 10, 4, -1, -1, -1, -1, -1, -1, -1, -1, -1, -1,
    4, 9, 5, 7, 6, 11, -1, -1, -1, -1, -1, -1, -1, -1, -1, -1,
    0, 8, 3, 4, 9, 5, 11, 7, 6, -1, -1, -1, -1, -1, -1, -1,
    5, 0, 1, 5, 4, 0, 7, 6, 11, -1, -1, -1, -1, -1, -1, -1,
    11, 7, 6, 8, 3, 4, 3, 5, 4, 3, 1, 5, -1, -1, -1, -1,
    9, 5, 4, 10, 1, 2, 7, 6, 11, -1, -1, -1, -1, -1, -1, -1,
    6, 11, 7, 1, 2, 10, 0, 8, 3, 4, 9, 5, -1, -1, -1, -1,
    7, 6, 11, 5, 4, 10, 4, 2, 10, 4, 0, 2, -1, -1, -1, -1,
    3, 4, 8, 3, 5, 4, 3, 2, 5, 10, 5, 2, 11, 7, 6, -1,
    7, 2, 3, 7, 6, 2, 5, 4, 9, -1, -1, -1, -1, -1, -1, -1,
    9, 5, 4, 0, 8, 6, 0, 6, 2, 6, 8, 7, -1, -1, -1, -1,
    3, 6, 2, 3, 7, 6, 1, 5, 0, 5, 4, 0, -1, -1, -1, -1,
    6, 2, 8, 6, 8, 7, 2, 1, 8, 4, 8, 5, 1, 5, 8, -1,
    9, 5, 4, 10, 1, 6, 1, 7, 6, 1, 3, 7, -1, -1, -1, -1,
    1, 6, 10, 1, 7, 6, 1, 0, 7, 8, 7, 0, 9, 5, 4, -1,
    4, 0, 10, 4, 10, 5, 0, 3, 10, 6, 10, 7, 3, 7, 10, -1,
    7, 6, 10, 7, 10, 8, 5, 4, 10, 4, 8, 10, -1, -1, -1, -1,
    6, 9, 5, 6, 11, 9, 11, 8, 9, -1, -1, -1, -1, -1, -1, -1,
    3, 6, 11, 0, 6, 3, 0, 5, 6, 0, 9, 5, -1, -1, -1, -1,
    0, 11, 8, 0, 5, 11, 0, 1, 5, 5, 6, 11, -1, -1, -1, -1,
    6, 11, 3, 6, 3, 5, 5, 3, 1, -1, -1, -1, -1, -1, -1, -1,
    1, 2, 10, 9, 5, 11, 9, 11, 8, 11, 5, 6, -1, -1, -1, -1,
    0, 11, 3, 0, 6, 11, 0, 9, 6, 5, 6, 9, 1, 2, 10, -1,
    11, 8, 5, 11, 5, 6, 8, 0, 5, 10, 5, 2, 0, 2, 5, -1,
    6, 11, 3, 6, 3, 5, 2, 10, 3, 10, 5, 3, -1, -1, -1, -1,
    5, 8, 9, 5, 2, 8, 5, 6, 2, 3, 8, 2, -1, -1, -1, -1,
    9, 5, 6, 9, 6, 0, 0, 6, 2, -1, -1, -1, -1, -1, -1, -1,
    1, 5, 8, 1, 8, 0, 5, 6, 8, 3, 8, 2, 6, 2, 8, -1,
    1, 5, 6, 2, 1, 6, -1, -1, -1, -1, -1, -1, -1, -1, -1, -1,
    1, 3, 6, 1, 6, 10, 3, 8, 6, 5, 6, 9, 8, 9, 6, -1,
    10, 1, 0, 10, 0, 6, 9, 5, 0, 5, 6, 0, -1, -1, -1, -1,
    0, 3, 8, 5, 6, 10, -1, -1, -1, -1, -1, -1, -1, -1, -1, -1,
    10, 5, 6, -1, -1, -1, -1, -1, -1, -1, -1, -1, -1, -1, -1, -1,
    11, 5, 10, 7, 5, 11, -1, -1, -1, -1, -1, -1, -1, -1, -1, -1,
    11, 5, 10, 11, 7, 5, 8, 3, 0, -1, -1, -1, -1, -1, -1, -1,
    5, 11, 7, 5, 10, 11, 1, 9, 0, -1, -1, -1, -1, -1, -1, -1,
    10, 7, 5, 10, 11, 7, 9, 8, 1, 8, 3, 1, -1, -1, -1, -1,
    11, 1, 2, 11, 7, 1, 7, 5, 1, -1, -1, -1, -1, -1, -1, -1,
    0, 8, 3, 1, 2, 7, 1, 7, 5, 7, 2, 11, -1, -1, -1, -1,
    9, 7, 5, 9, 2, 7, 9, 0, 2, 2, 11, 7, -1, -1, -1, -1,
    7, 5, 2, 7, 2, 11, 5, 9, 2, 3, 2, 8, 9, 8, 2, -1,
    2, 5, 10, 2, 3, 5, 3, 7, 5, -1, -1, -1, -1, -1, -1, -1,
    8, 2, 0, 8, 5, 2, 8, 7, 5, 10, 2, 5, -1, -1, -1, -1,
    9, 0, 1, 5, 10, 3, 5, 3, 7, 3, 10, 2, -1, -1, -1, -1,
    9, 8, 2, 9, 2, 1, 8, 7, 2, 10, 2, 5, 7, 5, 2, -1,
    1, 3, 5, 3, 7, 5, -1, -1, -1, -1, -1, -1, -1, -1, -1, -1,
    0, 8, 7, 0, 7, 1, 1, 7, 5, -1, -1, -1, -1, -1, -1, -1,
    9, 0, 3, 9, 3, 5, 5, 3, 7, -1, -1, -1, -1, -1, -1, -1,
    9, 8, 7, 5, 9, 7, -1, -1, -1, -1, -1, -1, -1, -1, -1, -1,
    5, 8, 4, 5, 10, 8, 10, 11, 8, -1, -1, -1, -1, -1, -1, -1,
    5, 0, 4, 5, 11, 0, 5, 10, 11, 11, 3, 0, -1, -1, -1, -1,
    0, 1, 9, 8, 4, 10, 8, 10, 11, 10, 4, 5, -1, -1, -1, -1,
    10, 11, 4, 10, 4, 5, 11, 3, 4, 9, 4, 1, 3, 1, 4, -1,
    2, 5, 1, 2, 8, 5, 2, 11, 8, 4, 5, 8, -1, -1, -1, -1,
    0, 4, 11, 0, 11, 3, 4, 5, 11, 2, 11, 1, 5, 1, 11, -1,
    0, 2, 5, 0, 5, 9, 2, 11, 5, 4, 5, 8, 11, 8, 5, -1,
    9, 4, 5, 2, 11, 3, -1, -1, -1, -1, -1, -1, -1, -1, -1, -1,
    2, 5, 10, 3, 5, 2, 3, 4, 5, 3, 8, 4, -1, -1, -1, -1,
    5, 10, 2, 5, 2, 4, 4, 2, 0, -1, -1, -1, -1, -1, -1, -1,
    3, 10, 2, 3, 5, 10, 3, 8, 5, 4, 5, 8, 0, 1, 9, -1,
    5, 10, 2, 5, 2, 4, 1, 9, 2, 9, 4, 2, -1, -1, -1, -1,
    8, 4, 5, 8, 5, 3, 3, 5, 1, -1, -1, -1, -1, -1, -1, -1,
    0, 4, 5, 1, 0, 5, -1, -1, -1, -1, -1, -1, -1, -1, -1, -1,
    8, 4, 5, 8, 5, 3, 9, 0, 5, 0, 3, 5, -1, -1, -1, -1,
    9, 4, 5, -1, -1, -1, -1, -1, -1, -1, -1, -1, -1, -1, -1, -1,
    4, 11, 7, 4, 9, 11, 9, 10, 11, -1, -1, -1, -1, -1, -1, -1,
    0, 8, 3, 4, 9, 7, 9, 11, 7, 9, 10, 11, -1, -1, -1, -1,
    1, 10, 11, 1, 11, 4, 1, 4, 0, 7, 4, 11, -1, -1, -1, -1,
    3, 1, 4, 3, 4, 8, 1, 10, 4, 7, 4, 11, 10, 11, 4, -1,
    4, 11, 7, 9, 11, 4, 9, 2, 11, 9, 1, 2, -1, -1, -1, -1,
    9, 7, 4, 9, 11, 7, 9, 1, 11, 2, 11, 1, 0, 8, 3, -1,
    11, 7, 4, 11, 4, 2, 2, 4, 0, -1, -1, -1, -1, -1, -1, -1,
    11, 7, 4, 11, 4, 2, 8, 3, 4, 3, 2, 4, -1, -1, -1, -1,
    2, 9, 10, 2, 7, 9, 2, 3, 7, 7, 4, 9, -1, -1, -1, -1,
    9, 10, 7, 9, 7, 4, 10, 2, 7, 8, 7, 0, 2, 0, 7, -1,
    3, 7, 10, 3, 10, 2, 7, 4, 10, 1, 10, 0, 4, 0, 10, -1,
    1, 10, 2, 8, 7, 4, -1, -1, -1, -1, -1, -1, -1, -1, -1, -1,
    4, 9, 1, 4, 1, 7, 7, 1, 3, -1, -1, -1, -1, -1, -1, -1,
    4, 9, 1, 4, 1, 7, 0, 8, 1, 8, 7, 1, -1, -1, -1, -1,
    4, 0, 3, 7, 4, 3, -1, -1, -1, -1, -1, -1, -1, -1, -1, -1,
    4, 8, 7, -1, -1, -1, -1, -1, -1, -1, -1, -1, -1, -1, -1, -1,
    9, 10, 8, 10, 11, 8, -1, -1, -1, -1, -1, -1, -1, -1, -1, -1,
    3, 0, 9, 3, 9, 11, 11, 9, 10, -1, -1, -1, -1, -1, -1, -1,
    0, 1, 10, 0, 10, 8, 8, 10, 11, -1, -1, -1, -1, -1, -1, -1,
    3, 1, 10, 11, 3, 10, -1, -1, -1, -1, -1, -1, -1, -1, -1, -1,
    1, 2, 11, 1, 11, 9, 9, 11, 8, -1, -1, -1, -1, -1, -1, -1,
    3, 0, 9, 3, 9, 11, 1, 2, 9, 2, 11, 9, -1, -1, -1, -1,
    0, 2, 11, 8, 0, 11, -1, -1, -1, -1, -1, -1, -1, -1, -1, -1,
    3, 2, 11, -1, -1, -1, -1, -1, -1, -1, -1, -1, -1, -1, -1, -1,
    2, 3, 8, 2, 8, 10, 10, 8, 9, -1, -1, -1, -1, -1, -1, -1,
    9, 10, 2, 0, 9, 2, -1, -1, -1, -1, -1, -1, -1, -1, -1, -1,
    2, 3, 8, 2, 8, 10, 0, 1, 8, 1, 10, 8, -1, -1, -1, -1,
    1, 10, 2, -1, -1, -1, -1, -1, -1, -1, -1, -1, -1, -1, -1, -1,
    1, 3, 8, 9, 1, 8, -1, -1, -1, -1, -1, -1, -1, -1, -1, -1,
    0, 9, 1, -1, -1, -1, -1, -1, -1, -1, -1, -1, -1, -1, -1, -1,
    0, 3, 8, -1, -1, -1, -1, -1, -1, -1, -1, -1, -1, -1, -1, -1,
    -1, -1, -1, -1, -1, -1, -1, -1, -1, -1, -1, -1, -1, -1, -1, -1
]

"""
    MarchingCubes(resolution; enable_uvs=false, enable_colors=false)

The scalar field and polygoniser of three.js `MarchingCubes` (examples/jsm/
objects/MarchingCubes.js) as a CPU object: build the field with
[`marching_cubes_add_ball!`](@ref), [`marching_cubes_add_plane_x!`](@ref),
[`marching_cubes_add_plane_y!`](@ref), [`marching_cubes_add_plane_z!`](@ref),
[`marching_cubes_set_cell!`](@ref), [`marching_cubes_blur!`](@ref) and
[`marching_cubes_reset!`](@ref) (three.js `addBall`, `addPlaneX`/`Y`/`Z`,
`setCell`, `blur` and `reset`; [`marching_cubes_get_cell`](@ref) reads a
cell), then call [`marching_cubes_geometry`](@ref) for the triangles three.js
`update()` writes into its buffers. Put the geometry in a
`Mesh` to draw it; three.js draws it in the `[-1, 1]` cube of the object's
local space, as here.

Fields (three.js names in parentheses): `resolution` and `size` (the grid has
`size^3` cells), `isolation` (default 80), `field` (a `size x size x size`
`Array{Float32,3}`; `field[x, y, z]` is three.js `field[x-1 + size*(y-1) +
size^2*(z-1)]`), `normal_cache` and `palette` (`3size^3` Float32 values),
`delta = 2/size`, `halfsize = size/2`, `enable_uvs` and `enable_colors`. The
storage is Float32 as in three.js, so every stored value is rounded the way
three.js's typed arrays round it.
"""
mutable struct MarchingCubes
    resolution::Int
    size::Int
    isolation::Float64
    delta::Float64
    halfsize::Float64
    field::Array{Float32,3}
    normal_cache::Vector{Float32}
    palette::Vector{Float32}
    enable_uvs::Bool
    enable_colors::Bool
end

function MarchingCubes(resolution::Integer; enable_uvs::Bool=false, enable_colors::Bool=false)
    resolution isa Bool && throw(ArgumentError("MarchingCubes resolution must be an integer"))
    resolution >= 1 ||
        throw(ArgumentError("MarchingCubes resolution must be positive (got $resolution)"))
    size = Int(resolution)
    cells = _geometry_checked_mul(_geometry_checked_mul(size, size, "MarchingCubes resolution"),
                                  size, "MarchingCubes resolution")
    _geometry_checked_mul(cells, 3, "MarchingCubes resolution")
    return MarchingCubes(size, size, 80.0, 2.0 / size, size / 2.0,
                         zeros(Float32, size, size, size), zeros(Float32, 3cells),
                         zeros(Float32, 3cells), enable_uvs, enable_colors)
end

function _mc_finite(value::Real, label::String)
    value isa Bool && throw(ArgumentError("MarchingCubes $label must be a number"))
    x = Float64(value)
    isfinite(x) || throw(ArgumentError("MarchingCubes $label must be finite (got $value)"))
    return x
end

# three.js `new Color(...)` for the `colors` argument of addBall
# (MarchingCubes.js:488-511).
_mc_ball_color(color::Color3, x, y, z) = (Float64(color.r), Float64(color.g), Float64(color.b))
_mc_ball_color(color::Integer, x, y, z) = _mc_ball_color(color_from_hex(color), x, y, z)
function _mc_ball_color(color::Union{Tuple,AbstractVector}, x, y, z)
    length(color) == 3 ||
        throw(ArgumentError("marching_cubes_add_ball! color must have three components " *
                            "(got $(length(color)))"))
    c = map(v -> min(abs(_mc_finite(v, "ball color")), 1.0), Tuple(color))
    return (c[1], c[2], c[3])
end
_mc_ball_color(::Nothing, x, y, z) = (x, y, z)

# JavaScript `Math.floor(v)` clamped to [lo, hi] as addBall does; ±Inf clamp.
@inline _mc_floor_clamp(v::Float64, lo::Int, hi::Int) =
    v < lo ? lo : (v > hi ? hi : Int(floor(v)))

"""
    marching_cubes_add_ball!(mc::MarchingCubes, x, y, z, strength, subtract;
                             color=nothing) -> mc

Add a metaball centred at `(x, y, z)` (in `[0, 1]` grid units) to the field
(three.js `addBall(ballx, bally, ballz, strength, subtract, colors)`): every
cell within `size * sqrt(|strength| / subtract)` of the centre, away from the
outer layer, gains `sign(strength) * (|strength| / (1e-6 + d^2) - subtract)`
where that is positive, and its palette entry gains the ball colour weighted by
a smoothstep fall-off. `color` is `nothing` (the colour `(x, y, z)`, as three.js
uses), a `Color3`, a hex integer (sRGB, converted as `Color.setHex` does) or
three numbers (each clamped to `min(|c|, 1)`).

Throws an `ArgumentError` for non-finite arguments or a negative `subtract`
(three.js gets a NaN radius and silently adds nothing).
"""
function marching_cubes_add_ball!(mc::MarchingCubes, ballx::Real, bally::Real, ballz::Real,
                                  strength::Real, subtract::Real;
                                  color::Union{Nothing,Color3,Integer,Tuple,AbstractVector}=nothing)
    bx = _mc_finite(ballx, "ball x")
    by = _mc_finite(bally, "ball y")
    bz = _mc_finite(ballz, "ball z")
    s = _mc_finite(strength, "ball strength")
    sub = _mc_finite(subtract, "ball subtract")
    sub >= 0 || throw(ArgumentError("marching_cubes_add_ball! subtract must be non-negative " *
                                    "(got $subtract)"))
    sgn = sign(s)
    s = abs(s)
    cr, cg, cb = _mc_ball_color(color, bx, by, bz)
    size = mc.size
    radius = size * sqrt(s / sub)
    isnan(radius) && return mc  # 0 / 0: three.js's loops do not run.
    zs = bz * size
    ys = by * size
    xs = bx * size
    min_z = _mc_floor_clamp(zs - radius, 1, typemax(Int) ÷ 2)
    max_z = _mc_floor_clamp(zs + radius, typemin(Int) ÷ 2, size - 1)
    min_y = _mc_floor_clamp(ys - radius, 1, typemax(Int) ÷ 2)
    max_y = _mc_floor_clamp(ys + radius, typemin(Int) ÷ 2, size - 1)
    min_x = _mc_floor_clamp(xs - radius, 1, typemax(Int) ÷ 2)
    max_x = _mc_floor_clamp(xs + radius, typemin(Int) ÷ 2, size - 1)
    field = mc.field
    palette = mc.palette
    @inbounds for z in min_z:(max_z - 1)
        fz = z / size - bz
        fz2 = fz * fz
        for y in min_y:(max_y - 1)
            fy = y / size - by
            fy2 = fy * fy
            for x in min_x:(max_x - 1)
                fx = x / size - bx
                val = s / (0.000001 + fx * fx + fy2 + fz2) - sub
                if val > 0.0
                    field[x + 1, y + 1, z + 1] = Float32(Float64(field[x + 1, y + 1, z + 1]) + val * sgn)
                    ratio = sqrt((x - xs) * (x - xs) + (y - ys) * (y - ys) + (z - zs) * (z - zs)) / radius
                    contrib = 1 - ratio * ratio * ratio * (ratio * (ratio * 6 - 15) + 10)
                    p = 3 * (x + size * y + size * size * z)
                    palette[p + 1] = Float32(Float64(palette[p + 1]) + cr * contrib)
                    palette[p + 2] = Float32(Float64(palette[p + 2]) + cg * contrib)
                    palette[p + 3] = Float32(Float64(palette[p + 3]) + cb * contrib)
                end
            end
        end
    end
    return mc
end

# addPlaneX/Y/Z (MarchingCubes.js:600-794): `axis` is the coordinate the
# plane's distance runs along.
function _mc_add_plane!(mc::MarchingCubes, strength::Real, subtract::Real, axis::Int, name::String)
    s = _mc_finite(strength, "$name strength")
    sub = _mc_finite(subtract, "$name subtract")
    sub >= 0 || throw(ArgumentError("$name subtract must be non-negative (got $subtract)"))
    size = mc.size
    s < 0 && throw(ArgumentError("$name strength must be non-negative (three.js gets a " *
                                 "NaN distance and adds nothing)"))
    dist = size * sqrt(s / sub)
    isnan(dist) && return mc  # 0 / 0: three.js's loop does not run.
    dist > size && (dist = Float64(size))
    field = mc.field
    d = 0
    @inbounds while d < dist
        ddiv = d / size
        dd = ddiv * ddiv
        val = s / (0.0001 + dd) - sub
        if val > 0.0
            for b in 1:size, a in 1:size
                if axis == 1
                    field[d + 1, a, b] = Float32(Float64(field[d + 1, a, b]) + val)
                elseif axis == 2
                    field[a, d + 1, b] = Float32(Float64(field[a, d + 1, b]) + val)
                else
                    field[a, b, d + 1] = Float32(Float64(field[a, b, d + 1]) + val)
                end
            end
        end
        d += 1
    end
    return mc
end

"""
    marching_cubes_add_plane_x!(mc::MarchingCubes, strength, subtract) -> mc

Add the field of a plane at `x = 0` (three.js `addPlaneX`): each cell layer
`x` (0-based) within `size * sqrt(strength / subtract)` gains
`strength / (1e-4 + (x / size)^2) - subtract` where that is positive. Throws an
`ArgumentError` for non-finite arguments or a negative ratio.
"""
marching_cubes_add_plane_x!(mc::MarchingCubes, strength::Real, subtract::Real) =
    _mc_add_plane!(mc, strength, subtract, 1, "marching_cubes_add_plane_x!")

"""
    marching_cubes_add_plane_y!(mc::MarchingCubes, strength, subtract) -> mc

As [`marching_cubes_add_plane_x!`](@ref) for the plane `y = 0` (three.js `addPlaneY`).
"""
marching_cubes_add_plane_y!(mc::MarchingCubes, strength::Real, subtract::Real) =
    _mc_add_plane!(mc, strength, subtract, 2, "marching_cubes_add_plane_y!")

"""
    marching_cubes_add_plane_z!(mc::MarchingCubes, strength, subtract) -> mc

As [`marching_cubes_add_plane_x!`](@ref) for the plane `z = 0` (three.js `addPlaneZ`).
"""
marching_cubes_add_plane_z!(mc::MarchingCubes, strength::Real, subtract::Real) =
    _mc_add_plane!(mc, strength, subtract, 3, "marching_cubes_add_plane_z!")

function _mc_cell_index(mc::MarchingCubes, x::Integer, y::Integer, z::Integer, name::String)
    (1 <= x <= mc.size && 1 <= y <= mc.size && 1 <= z <= mc.size) ||
        throw(ArgumentError("$name cell ($x, $y, $z) is outside 1:$(mc.size) " *
                            "(three.js writes another cell or nothing)"))
    return Int(x), Int(y), Int(z)
end

"""
    marching_cubes_set_cell!(mc::MarchingCubes, x, y, z, value) -> mc

Set the field value of cell `(x, y, z)` (1-based; three.js `setCell(x - 1,
y - 1, z - 1, value)`), rounded to Float32. Throws an `ArgumentError` for a
cell outside `1:size` or a non-finite value.
"""
function marching_cubes_set_cell!(mc::MarchingCubes, x::Integer, y::Integer, z::Integer,
                                  value::Real)
    i, j, k = _mc_cell_index(mc, x, y, z, "marching_cubes_set_cell!")
    mc.field[i, j, k] = Float32(_mc_finite(value, "cell value"))
    return mc
end

"""
    marching_cubes_get_cell(mc::MarchingCubes, x, y, z) -> Float32

The field value of cell `(x, y, z)` (1-based; three.js `getCell(x - 1, y - 1,
z - 1)`).
"""
function marching_cubes_get_cell(mc::MarchingCubes, x::Integer, y::Integer, z::Integer)
    i, j, k = _mc_cell_index(mc, x, y, z, "marching_cubes_get_cell")
    return mc.field[i, j, k]
end

"""
    marching_cubes_blur!(mc::MarchingCubes, intensity=1) -> mc

Blur the field (three.js `blur(intensity)`): each cell moves towards its up to
eight diagonal neighbours, `val += intensity * (neighbour - val) / count` with
`count` counting the cell and the neighbours visited so far, reading the field
as it was before the call.
"""
function marching_cubes_blur!(mc::MarchingCubes, intensity::Real=1)
    k = _mc_finite(intensity, "blur intensity")
    field = mc.field
    copy_field = copy(field)
    size = mc.size
    @inbounds for x in 0:(size - 1), y in 0:(size - 1), z in 0:(size - 1)
        val = Float64(copy_field[x + 1, y + 1, z + 1])
        count = 1
        for x2 in (-1, 1)
            x3 = x2 + x
            (x3 < 0 || x3 >= size) && continue
            for y2 in (-1, 1)
                y3 = y2 + y
                (y3 < 0 || y3 >= size) && continue
                for z2 in (-1, 1)
                    z3 = z2 + z
                    (z3 < 0 || z3 >= size) && continue
                    val2 = Float64(copy_field[x3 + 1, y3 + 1, z3 + 1])
                    count += 1
                    val += k * (val2 - val) / count
                end
            end
        end
        field[x + 1, y + 1, z + 1] = Float32(val)
    end
    return mc
end

"""
    marching_cubes_reset!(mc::MarchingCubes) -> mc

Clear the field and the palette and invalidate the normal cache (three.js
`reset()`, which zeroes the first component of every cached normal; a cached
normal is recomputed when that component is zero).
"""
function marching_cubes_reset!(mc::MarchingCubes)
    fill!(mc.field, 0f0)
    fill!(mc.palette, 0f0)
    @inbounds for i in 1:3:length(mc.normal_cache)
        mc.normal_cache[i] = 0f0
    end
    return mc
end

# compNorm (MarchingCubes.js:218-232); `q` is the 0-based cell number.
@inline function _mc_comp_norm!(mc::MarchingCubes, q::Int)
    nc = mc.normal_cache
    f = mc.field
    yd = mc.size
    zd = mc.size * mc.size
    # `=== 0.0` in JavaScript also holds for -0.
    @inbounds if nc[3q + 1] == 0f0
        nc[3q + 1] = Float32(Float64(f[q]) - Float64(f[q + 2]))
        nc[3q + 2] = Float32(Float64(f[q + 1 - yd]) - Float64(f[q + 1 + yd]))
        nc[3q + 3] = Float32(Float64(f[q + 1 - zd]) - Float64(f[q + 1 + zd]))
    end
    return nothing
end

# VIntX/VIntY/VIntZ (MarchingCubes.js:134-216): the crossing on the edge from
# cell `q` to the next cell along `axis`, written to edge slot `offset`.
@inline function _mc_vint!(vlist::Vector{Float32}, nlist::Vector{Float32}, clist::Vector{Float32},
                           mc::MarchingCubes, axis::Int, q::Int, q2::Int, offset::Int, isol::Float64,
                           x::Float64, y::Float64, z::Float64, valp1::Float32, valp2::Float32)
    mu = (isol - valp1) / (Float64(valp2) - valp1)
    d = mc.delta
    @inbounds begin
        vlist[offset + 1] = Float32(axis == 1 ? x + mu * d : x)
        vlist[offset + 2] = Float32(axis == 2 ? y + mu * d : y)
        vlist[offset + 3] = Float32(axis == 3 ? z + mu * d : z)
        nc = mc.normal_cache
        pal = mc.palette
        for k in 1:3
            a = Float64(nc[3q + k])
            nlist[offset + k] = Float32(a + (Float64(nc[3q2 + k]) - a) * mu)
            c = Float64(pal[3q + k])
            clist[offset + k] = Float32(c + (Float64(pal[3q2 + k]) - c) * mu)
        end
    end
    return nothing
end

struct _MCOutput
    positions::Vector{Float64}
    normals::Vector{Float64}
    uvs::Vector{Float64}
    colors::Vector{Float64}
end

# polygonize (MarchingCubes.js:237-430) and posnormtriv (432-526).
function _mc_polygonize!(out::_MCOutput, vlist::Vector{Float32}, nlist::Vector{Float32},
                         clist::Vector{Float32}, mc::MarchingCubes, fx::Float64, fy::Float64,
                         fz::Float64, q::Int, isol::Float64, flat::Bool)
    yd = mc.size
    zd = mc.size * mc.size
    q1 = q + 1
    qy = q + yd
    qz = q + zd
    q1y = q1 + yd
    q1z = q1 + zd
    qyz = q + yd + zd
    q1yz = q1 + yd + zd
    f = mc.field
    @inbounds begin
        field0 = f[q + 1]
        field1 = f[q1 + 1]
        field2 = f[qy + 1]
        field3 = f[q1y + 1]
        field4 = f[qz + 1]
        field5 = f[q1z + 1]
        field6 = f[qyz + 1]
        field7 = f[q1yz + 1]
    end
    cubeindex = 0
    field0 < isol && (cubeindex |= 1)
    field1 < isol && (cubeindex |= 2)
    field2 < isol && (cubeindex |= 8)
    field3 < isol && (cubeindex |= 4)
    field4 < isol && (cubeindex |= 16)
    field5 < isol && (cubeindex |= 32)
    field6 < isol && (cubeindex |= 128)
    field7 < isol && (cubeindex |= 64)
    bits = @inbounds _MC_EDGE_TABLE[cubeindex + 1]
    bits == 0 && return 0
    d = mc.delta
    fx2 = fx + d
    fy2 = fy + d
    fz2 = fz + d
    if bits & 1 != 0
        _mc_comp_norm!(mc, q); _mc_comp_norm!(mc, q1)
        _mc_vint!(vlist, nlist, clist, mc, 1, q, q1, 0, isol, fx, fy, fz, field0, field1)
    end
    if bits & 2 != 0
        _mc_comp_norm!(mc, q1); _mc_comp_norm!(mc, q1y)
        _mc_vint!(vlist, nlist, clist, mc, 2, q1, q1y, 3, isol, fx2, fy, fz, field1, field3)
    end
    if bits & 4 != 0
        _mc_comp_norm!(mc, qy); _mc_comp_norm!(mc, q1y)
        _mc_vint!(vlist, nlist, clist, mc, 1, qy, q1y, 6, isol, fx, fy2, fz, field2, field3)
    end
    if bits & 8 != 0
        _mc_comp_norm!(mc, q); _mc_comp_norm!(mc, qy)
        _mc_vint!(vlist, nlist, clist, mc, 2, q, qy, 9, isol, fx, fy, fz, field0, field2)
    end
    if bits & 16 != 0
        _mc_comp_norm!(mc, qz); _mc_comp_norm!(mc, q1z)
        _mc_vint!(vlist, nlist, clist, mc, 1, qz, q1z, 12, isol, fx, fy, fz2, field4, field5)
    end
    if bits & 32 != 0
        _mc_comp_norm!(mc, q1z); _mc_comp_norm!(mc, q1yz)
        _mc_vint!(vlist, nlist, clist, mc, 2, q1z, q1yz, 15, isol, fx2, fy, fz2, field5, field7)
    end
    if bits & 64 != 0
        _mc_comp_norm!(mc, qyz); _mc_comp_norm!(mc, q1yz)
        _mc_vint!(vlist, nlist, clist, mc, 1, qyz, q1yz, 18, isol, fx, fy2, fz2, field6, field7)
    end
    if bits & 128 != 0
        _mc_comp_norm!(mc, qz); _mc_comp_norm!(mc, qyz)
        _mc_vint!(vlist, nlist, clist, mc, 2, qz, qyz, 21, isol, fx, fy, fz2, field4, field6)
    end
    if bits & 256 != 0
        _mc_comp_norm!(mc, q); _mc_comp_norm!(mc, qz)
        _mc_vint!(vlist, nlist, clist, mc, 3, q, qz, 24, isol, fx, fy, fz, field0, field4)
    end
    if bits & 512 != 0
        _mc_comp_norm!(mc, q1); _mc_comp_norm!(mc, q1z)
        _mc_vint!(vlist, nlist, clist, mc, 3, q1, q1z, 27, isol, fx2, fy, fz, field1, field5)
    end
    if bits & 1024 != 0
        _mc_comp_norm!(mc, q1y); _mc_comp_norm!(mc, q1yz)
        _mc_vint!(vlist, nlist, clist, mc, 3, q1y, q1yz, 30, isol, fx2, fy2, fz, field3, field7)
    end
    if bits & 2048 != 0
        _mc_comp_norm!(mc, qy); _mc_comp_norm!(mc, qyz)
        _mc_vint!(vlist, nlist, clist, mc, 3, qy, qyz, 33, isol, fx, fy2, fz, field2, field6)
    end
    base = cubeindex << 4
    numtris = 0
    i = 0
    @inbounds while _MC_TRI_TABLE[base + i + 1] != -1
        o = (3 * Int(_MC_TRI_TABLE[base + i + 1]), 3 * Int(_MC_TRI_TABLE[base + i + 2]),
             3 * Int(_MC_TRI_TABLE[base + i + 3]))
        for oc in o, k in 1:3
            push!(out.positions, vlist[oc + k])
        end
        if flat
            nx = (Float64(nlist[o[1] + 1]) + nlist[o[2] + 1] + nlist[o[3] + 1]) / 3
            ny = (Float64(nlist[o[1] + 2]) + nlist[o[2] + 2] + nlist[o[3] + 2]) / 3
            nz = (Float64(nlist[o[1] + 3]) + nlist[o[2] + 3] + nlist[o[3] + 3]) / 3
            n32 = (Float32(nx), Float32(ny), Float32(nz))
            for _ in 1:3, k in 1:3
                push!(out.normals, n32[k])
            end
        else
            for oc in o, k in 1:3
                push!(out.normals, nlist[oc + k])
            end
        end
        if mc.enable_uvs
            for oc in o
                push!(out.uvs, vlist[oc + 1])
                push!(out.uvs, vlist[oc + 3])
            end
        end
        if mc.enable_colors
            for oc in o, k in 1:3
                push!(out.colors, clist[oc + k])
            end
        end
        i += 3
        numtris += 1
    end
    return numtris
end

"""
    marching_cubes_geometry(mc::MarchingCubes; flat_shading=false) -> BufferGeometry

Polygonise the field of `mc` at `mc.isolation` (three.js `MarchingCubes.update()`)
and return the triangles three.js writes into its position, normal, `uv` and
`color` buffers, in the same order and with the same Float32 values: positions
in `[-1, 1]`, normals from the cached central differences of the field
(unnormalized, as in three.js), UVs `(x, z)` of each vertex when
`mc.enable_uvs`, and the interpolated palette as a `:color` attribute when
`mc.enable_colors`. `flat_shading=true` gives every corner its triangle's
average normal, as three.js does for a material with `flatShading`. The result
is unindexed (`indices = 1:n_vertices`).

Cells in the outer layer are not polygonised, as in three.js. Normals are
computed lazily into `mc.normal_cache` and stay cached until
[`marching_cubes_reset!`](@ref), so editing the field without a reset keeps three.js's stale
normals. three.js stops writing at its `maxPolyCount` buffer size (and warns);
this function returns every triangle.
"""
function marching_cubes_geometry(mc::MarchingCubes; flat_shading::Bool=false)
    isol = mc.isolation
    isnan(isol) && throw(ArgumentError("marching_cubes_geometry isolation must not be NaN"))
    out = _MCOutput(Float64[], Float64[], Float64[], Float64[])
    vlist = zeros(Float32, 36)
    nlist = zeros(Float32, 36)
    clist = zeros(Float32, 36)
    size = mc.size
    smin2 = size - 2
    halfsize = mc.halfsize
    for z in 1:(smin2 - 1)
        z_offset = size * size * z
        fz = (z - halfsize) / halfsize
        for y in 1:(smin2 - 1)
            y_offset = z_offset + size * y
            fy = (y - halfsize) / halfsize
            for x in 1:(smin2 - 1)
                fx = (x - halfsize) / halfsize
                _mc_polygonize!(out, vlist, nlist, clist, mc, fx, fy, fz, y_offset + x, isol,
                                flat_shading)
            end
        end
    end
    n = length(out.positions) ÷ 3
    attributes = Dict{Symbol,BufferAttribute}()
    mc.enable_colors && (attributes[:color] = BufferAttribute(out.colors, 3))
    return BufferGeometry(out.positions, out.normals, mc.enable_uvs ? out.uvs : Float64[],
                          collect(1:n), n, n ÷ 3, attributes)
end

"""
    marching_cubes(field::AbstractArray{<:Real,3}, isolevel; origin=Vec3(0.0, 0.0, 0.0),
                   spacing=Vec3(1.0, 1.0, 1.0)) -> (; vertices, faces, normals)

Extract the `isolevel` surface of a sampled scalar field with the marching
cubes tables of three.js `MarchingCubes` (corner `c` of a cell counts as
outside when `field < isolevel`). Sample `field[i, j, k]` sits at `origin +
spacing .* (i - 1, j - 1, k - 1)`; every cell of the grid is polygonised.

Returns `vertices::Vector{Vec3{T}}` (one per crossed grid edge, shared by the
cells around it, at the linear crossing `p1 + (isolevel - f1) / (f2 - f1) *
(p2 - p1)`), `faces::Vector{NTuple{3,Int}}` (1-based, in three.js's triangle
order and winding, counter-clockwise seen from the low-field side), and unit
`normals::Vector{Vec3{T}}` along the negative field gradient in world space
(central differences, one-sided at the boundary, divided by `spacing`)
interpolated the same way, zero where the gradient vanishes. A `spacing` with
an odd number of negative components mirrors the grid, so each face's last two
corners are swapped to keep the winding consistent with the normals. `T` follows the field and
`isolevel`, so the vertex positions are ForwardDiff-differentiable in the field
values wherever the surface topology (which corners lie below the level)
stays fixed; `(vertices, faces)` feed [`soft_render`](@ref) directly.

Throws an `ArgumentError` for a field with fewer than two samples along an
axis, non-finite samples, isolevel, origin or spacing, or a zero spacing.
"""
function marching_cubes(field::AbstractArray{<:Real,3}, isolevel::Real;
                        origin::Vec3=Vec3(0.0, 0.0, 0.0), spacing::Vec3=Vec3(1.0, 1.0, 1.0))
    Base.require_one_based_indexing(field)
    nx, ny, nz = size(field)
    (nx >= 2 && ny >= 2 && nz >= 2) ||
        throw(ArgumentError("marching_cubes needs at least two samples along each axis " *
                            "(got $(size(field)))"))
    for v in field
        isfinite(v) || throw(ArgumentError("marching_cubes field values must be finite"))
    end
    isfinite(isolevel) || throw(ArgumentError("marching_cubes isolevel must be finite"))
    (isfinite(origin.x) && isfinite(origin.y) && isfinite(origin.z)) ||
        throw(ArgumentError("marching_cubes origin must be finite"))
    (isfinite(spacing.x) && isfinite(spacing.y) && isfinite(spacing.z) &&
     !iszero(spacing.x) && !iszero(spacing.y) && !iszero(spacing.z)) ||
        throw(ArgumentError("marching_cubes spacing must be finite and non-zero"))
    T = float(promote_type(eltype(field), typeof(isolevel), typeof(origin.x), typeof(spacing.x)))
    _marching_cubes_kernel(field, convert(T, isolevel), Vec3{T}(T(origin.x), T(origin.y), T(origin.z)),
                           Vec3{T}(T(spacing.x), T(spacing.y), T(spacing.z)))
end

# Cell corner c (0-based, Bourke numbering as in MarchingCubes.js polygonize)
# as an offset (dx, dy, dz), and the corner pair of each of the 12 edges.
const _MC_CORNERS = ((0, 0, 0), (1, 0, 0), (1, 1, 0), (0, 1, 0),
                     (0, 0, 1), (1, 0, 1), (1, 1, 1), (0, 1, 1))
const _MC_EDGES = ((0, 1), (1, 2), (3, 2), (0, 3), (4, 5), (5, 6), (7, 6), (4, 7),
                   (0, 4), (1, 5), (2, 6), (3, 7))

_mc_wide_type(::Type) = BigFloat
_mc_wide_type(::Type{ForwardDiff.Dual{Tag,T,N}}) where {Tag,T,N} =
    ForwardDiff.Dual{Tag,_mc_wide_type(T),N}

@inline _mc_rounded_integer(a, converted) = false
@inline _mc_rounded_integer(a::Integer, converted) = a != _primal_value(converted)

@noinline function _mc_wide_difference(a, b, ::Type{T}) where {T}
    W = _mc_wide_type(T)
    return T(W(b) - W(a))
end

@inline function _mc_difference(a, b, ::Type{T}) where {T}
    af, bf = T(a), T(b)
    if _mc_rounded_integer(a, af) || _mc_rounded_integer(b, bf)
        return _mc_wide_difference(a, b, T)
    end
    return bf - af
end

@inline function _mc_gradient(field::AbstractArray{<:Real,3}, i::Int, j::Int, k::Int,
                              ::Type{T}) where {T}
    nx, ny, nz = size(field)
    @inbounds begin
        gx = i == 1 ? _mc_difference(field[1, j, k], field[2, j, k], T) :
             i == nx ? _mc_difference(field[nx - 1, j, k], field[nx, j, k], T) :
             _mc_difference(field[i - 1, j, k], field[i + 1, j, k], T) / 2
        gy = j == 1 ? _mc_difference(field[i, 1, k], field[i, 2, k], T) :
             j == ny ? _mc_difference(field[i, ny - 1, k], field[i, ny, k], T) :
             _mc_difference(field[i, j - 1, k], field[i, j + 1, k], T) / 2
        gz = k == 1 ? _mc_difference(field[i, j, 1], field[i, j, 2], T) :
             k == nz ? _mc_difference(field[i, j, nz - 1], field[i, j, nz], T) :
             _mc_difference(field[i, j, k - 1], field[i, j, k + 1], T) / 2
    end
    return gx, gy, gz
end

@noinline function _mc_wide_crossing(a, b, iso::T) where {T}
    W = _mc_wide_type(T)
    af, bf = W(a), W(b)
    return T((W(iso) - af) / (bf - af))
end

@inline function _mc_crossing(a, b, iso::T) where {T}
    af, bf = T(a), T(b)
    difference = bf - af
    magnitude = _primal_value(difference)
    if isfinite(magnitude) && !iszero(magnitude) &&
        !(_mc_rounded_integer(a, af) || _mc_rounded_integer(b, bf))
        return (iso - af) / difference
    end
    return _mc_wide_crossing(a, b, iso)
end

@inline function _mc_world_coordinate(origin::T, spacing::T, offset::T) where {T}
    result = origin + spacing * offset
    isfinite(_primal_value(result)) && return result
    # The product can overflow before addition to an opposite-signed origin.
    T <: AbstractFloat && return fma(spacing, offset, origin)
    W = _mc_wide_type(T)
    return T(W(origin) + W(spacing) * W(offset))
end

@inline function _mc_edge_gradient(field, a, b, mu, spacing::Vec3{T}) where {T}
    g1 = _mc_gradient(field, a..., T)
    g2 = _mc_gradient(field, b..., T)
    return Vec3(-(g1[1] + (g2[1] - g1[1]) * mu) / spacing.x,
                -(g1[2] + (g2[2] - g1[2]) * mu) / spacing.y,
                -(g1[3] + (g2[3] - g1[3]) * mu) / spacing.z)
end

@noinline function _mc_wide_normal(field, a, b, iso::T, spacing) where {T}
    # Widen the stencil before any subtraction or division by spacing.
    W = _mc_wide_type(T)
    wide_spacing = Vec3(W(spacing.x), W(spacing.y), W(spacing.z))
    mu = _mc_crossing(field[a...], field[b...], W(iso))
    gradient = _mc_edge_gradient(field, a, b, mu, wide_spacing)
    length_squared = _squared_length(gradient)
    iszero(_primal_value(length_squared)) && return Vec3{T}(zero(T), zero(T), zero(T))
    return convert(Vec3{T}, gradient / sqrt(length_squared))
end

@inline function _mc_edge_normal(field, a, b, iso::T, mu, spacing) where {T}
    gradient = _mc_edge_gradient(field, a, b, mu, spacing)
    length_squared = _squared_length(gradient)
    magnitude = _primal_value(length_squared)
    if isfinite(magnitude) && !iszero(magnitude) &&
        !(magnitude isa Base.IEEEFloat && issubnormal(magnitude))
        return gradient / sqrt(length_squared)
    elseif T <: AbstractFloat
        scale = _vec3_max_abs(gradient)
        isfinite(scale) && !iszero(scale) && return normalize(gradient)
    end
    return _mc_wide_normal(field, a, b, iso, spacing)
end

function _marching_cubes_kernel(field::AbstractArray{<:Real,3}, iso::T, origin::Vec3{T},
                                spacing::Vec3{T}) where {T}
    nx, ny, nz = size(field)
    vertices = Vec3{T}[]
    normals = Vec3{T}[]
    faces = NTuple{3,Int}[]
    # One vertex per crossed grid edge. `edge_vertex[axis, i, j, layer]` is the
    # vertex of the edge along `axis` whose lower end is sample (i, j, k + layer
    # - 1) for the cell layer k being polygonised (0: none yet); only the two
    # sample layers a cell touches are kept, so the memory is O(nx * ny).
    edge_vertex = zeros(Int, 3, nx, ny, 2)
    layer_length = 3 * nx * ny
    # A mirrored grid (odd number of negative spacings) reverses the winding.
    flip = (spacing.x < 0) ⊻ (spacing.y < 0) ⊻ (spacing.z < 0)
    slots = zeros(Int, 12)
    for k in 1:(nz - 1)
        if k > 1
            # Sample layer k was the upper layer of cell layer k - 1.
            copyto!(edge_vertex, 1, edge_vertex, layer_length + 1, layer_length)
            fill!(view(edge_vertex, (layer_length + 1):(2layer_length)), 0)
        end
        for j in 1:(ny - 1), i in 1:(nx - 1)
            cubeindex = 0
            for (c, bit) in zip(0:7, (1, 2, 4, 8, 16, 32, 64, 128))
                d = _MC_CORNERS[c + 1]
                field[i + d[1], j + d[2], k + d[3]] < iso && (cubeindex |= bit)
            end
            bits = @inbounds _MC_EDGE_TABLE[cubeindex + 1]
            bits == 0 && continue
            for e in 0:11
                bits & (1 << e) == 0 && continue
                c1, c2 = _MC_EDGES[e + 1]
                d1 = _MC_CORNERS[c1 + 1]
                d2 = _MC_CORNERS[c2 + 1]
                a = (i + d1[1], j + d1[2], k + d1[3])
                b = (i + d2[1], j + d2[2], k + d2[3])
                axis = d1[1] != d2[1] ? 1 : (d1[2] != d2[2] ? 2 : 3)
                layer = a[3] - k + 1
                slot = @inbounds edge_vertex[axis, a[1], a[2], layer]
                if slot == 0
                    mu = _mc_crossing(field[a...], field[b...], iso)
                    p = Vec3{T}(_mc_world_coordinate(origin.x, spacing.x, a[1] - 1 + (axis == 1 ? mu : zero(T))),
                                _mc_world_coordinate(origin.y, spacing.y, a[2] - 1 + (axis == 2 ? mu : zero(T))),
                                _mc_world_coordinate(origin.z, spacing.z, a[3] - 1 + (axis == 3 ? mu : zero(T))))
                    n = _mc_edge_normal(field, a, b, iso, mu, spacing)
                    push!(vertices, p)
                    push!(normals, n)
                    slot = length(vertices)
                    @inbounds edge_vertex[axis, a[1], a[2], layer] = slot
                end
                slots[e + 1] = slot
            end
            base = cubeindex << 4
            t = 0
            @inbounds while _MC_TRI_TABLE[base + t + 1] != -1
                s1 = slots[_MC_TRI_TABLE[base + t + 1] + 1]
                s2 = slots[_MC_TRI_TABLE[base + t + 2] + 1]
                s3 = slots[_MC_TRI_TABLE[base + t + 3] + 1]
                push!(faces, flip ? (s1, s3, s2) : (s1, s2, s3))
                t += 3
            end
        end
    end
    return (; vertices, faces, normals)
end

# ============================ LoftGeometry ============================

@inline _loft_distance(a::Vec3{Float64}, b::Vec3{Float64}) =
    sqrt((a.x - b.x) * (a.x - b.x) + (a.y - b.y) * (a.y - b.y) + (a.z - b.z) * (a.z - b.z))

# Vector3.cross / crossVectors(a, b).
@inline _loft_cross(a::Vec3{Float64}, b::Vec3{Float64}) =
    Vec3(a.y * b.z - a.z * b.y, a.z * b.x - a.x * b.z, a.x * b.y - a.y * b.x)
@inline _loft_dot(a::Vec3{Float64}, b::Vec3{Float64}) = a.x * b.x + a.y * b.y + a.z * b.z
@inline _loft_normalize(v::Vec3{Float64}) = Vec3(_threejs_normalize3(v.x, v.y, v.z)...)

# generateCap (LoftGeometry.js:262-358): appends the cap of section `s`.
function _loft_cap!(positions::Vector{Float64}, uvs::Vector{Float64}, indices::Vector{Int},
                    sections::Vector{Vector{Vec3{Float64}}}, s::Int)
    rows = length(sections)
    section = sections[s]
    columns = length(section)
    cx = cy = cz = 0.0
    nx = ny = nz = 0.0
    @inbounds for i in 1:columns
        p = section[i]
        q = section[i % columns + 1]
        cx += p.x
        cy += p.y
        cz += p.z
        nx += (p.y - q.y) * (p.z + q.z)
        ny += (p.z - q.z) * (p.x + q.x)
        nz += (p.x - q.x) * (p.y + q.y)
    end
    # divideScalar(columns) multiplies by 1 / columns.
    inv = 1 / columns
    centroid = Vec3(cx * inv, cy * inv, cz * inv)
    normal = _loft_normalize(Vec3(nx, ny, nz))
    neighbor = sections[s == 1 ? 2 : rows - 1]
    vx = vy = vz = 0.0
    @inbounds for p in neighbor
        vx += p.x
        vy += p.y
        vz += p.z
    end
    offset = Vec3(vx * inv - centroid.x, vy * inv - centroid.y, vz * inv - centroid.z)
    _loft_dot(normal, offset) > 0 && (normal = Vec3(-normal.x, -normal.y, -normal.z))
    tangent = abs(normal.x) > 0.9 ? Vec3(0.0, 1.0, 0.0) : Vec3(1.0, 0.0, 0.0)
    bitangent = _loft_normalize(_loft_cross(normal, tangent))
    tangent = _loft_cross(bitangent, normal)
    points = copy(section)
    contour = Vector{Vec2{Float64}}(undef, columns)
    @inbounds for i in 1:columns
        d = Vec3(points[i].x - centroid.x, points[i].y - centroid.y, points[i].z - centroid.z)
        contour[i] = Vec2(_loft_dot(d, tangent), _loft_dot(d, bitangent))
    end
    if _shape_utils_is_clockwise(contour)
        reverse!(contour)
        reverse!(points)
    end
    faces = _shape_utils_triangulate!(contour, Vector{Vec2{Float64}}[])
    length(contour) == columns ||
        throw(ArgumentError("LoftGeometry cap of section $s: the first and last points " *
                            "project to the same cap point (three.js reads past its contour)"))
    minx = miny = Inf
    maxx = maxy = -Inf
    @inbounds for c in contour
        minx = min(minx, c.x)
        miny = min(miny, c.y)
        maxx = max(maxx, c.x)
        maxy = max(maxy, c.y)
    end
    width = max(maxx - minx, eps(Float64))
    height = max(maxy - miny, eps(Float64))
    index_offset = length(positions) ÷ 3
    @inbounds for i in 1:columns
        p = points[i]
        push!(positions, p.x, p.y, p.z)
        push!(uvs, (contour[i].x - minx) / width, (contour[i].y - miny) / height)
    end
    for f in faces
        push!(indices, index_offset + f)
    end
    return nothing
end

"""
    LoftGeometry(sections; closed=true, cap_start=false, cap_end=false) -> BufferGeometry

Skin a surface through `sections`, a vector of cross sections that each hold
the same number of `Vec3` points (three.js `LoftGeometry(sections, { closed,
capStart, capEnd })`, examples/jsm/geometries/LoftGeometry.js). Row `i` of the
grid is section `i`; with `closed=true` each section is a ring whose first
point is repeated at its end so UVs wrap continuously, otherwise an open strip.
UVs follow arc length: `u` is the mean point-to-point distance travelled from
the first section, `v` the distance along the section, each divided by its
total (or the index fraction when the total is zero). Every grid cell gives
the triangles `(a, b, d)` and `(b, c, d)`.

`cap_start` and `cap_end` close the first and last sections with flat caps of
their own vertices, triangulated by three.js's Earcut in the plane of the
section's Newell normal (turned away from the neighbouring section), with UVs
spanning the cap's bounding box. Normals are three.js `computeVertexNormals`
of the result (area-weighted face normals, summed in Float64 where three.js
sums in Float32), and for closed sections the two seam vertices of each row
share their normalized sum.

Throws an `ArgumentError` for fewer than two sections or sections of
different lengths (three.js logs an error and returns an empty geometry),
empty sections, open (`closed=false`) sections of a single point (three.js
gives them NaN UVs and no faces), non-finite points, and a cap whose first and
last points project to the same point (three.js throws a `TypeError`).
"""
function LoftGeometry(sections_in::AbstractVector{<:AbstractVector{<:Vec3}};
                      closed::Bool=true, cap_start::Bool=false, cap_end::Bool=false)
    rows = length(sections_in)
    rows >= 2 || throw(ArgumentError("LoftGeometry requires at least two sections (got $rows)"))
    columns = length(first(sections_in))
    sections = Vector{Vector{Vec3{Float64}}}(undef, rows)
    for (i, section) in enumerate(sections_in)
        length(section) == columns ||
            throw(ArgumentError("LoftGeometry sections must have the same number of points " *
                                "(section 1 has $columns, section $i has $(length(section)))"))
        sections[i] = [Vec3(_geometry_finite_float(p.x, "LoftGeometry section point"),
                            _geometry_finite_float(p.y, "LoftGeometry section point"),
                            _geometry_finite_float(p.z, "LoftGeometry section point"))
                       for p in section]
    end
    columns >= 1 || throw(ArgumentError("LoftGeometry sections must not be empty"))
    # One point per open row: no faces, and three.js's v = j / (pointsPerRow - 1)
    # is 0 / 0, a NaN UV.
    (closed || columns >= 2) ||
        throw(ArgumentError("LoftGeometry open sections need at least two points"))
    per_row = closed ? columns + 1 : columns
    n_wall = _geometry_checked_mul(rows, per_row, "LoftGeometry vertex count")
    n_caps = (cap_start + cap_end) * columns
    _geometry_mesh_buffer_lengths(n_wall + n_caps,
                                  _geometry_checked_mul(2(rows - 1), per_row - 1, "LoftGeometry") +
                                  (cap_start + cap_end) * max(columns - 2, 0), "LoftGeometry")
    row_u = zeros(Float64, rows)
    for i in 2:rows
        distance = 0.0
        for j in 1:columns
            distance += _loft_distance(sections[i][j], sections[i - 1][j])
        end
        row_u[i] = row_u[i - 1] + distance / columns
    end
    total_u = row_u[rows]
    positions = Float64[]
    uvs = Float64[]
    sizehint!(positions, 3(n_wall + n_caps))
    sizehint!(uvs, 2(n_wall + n_caps))
    col_v = zeros(Float64, per_row)
    for i in 1:rows
        section = sections[i]
        for j in 2:per_row
            col_v[j] = col_v[j - 1] + _loft_distance(section[(j - 1) % columns + 1],
                                                     section[(j - 2) % columns + 1])
        end
        total_v = col_v[per_row]
        for j in 1:per_row
            p = section[(j - 1) % columns + 1]
            push!(positions, p.x, p.y, p.z)
            push!(uvs, total_u > 0 ? row_u[i] / total_u : (i - 1) / (rows - 1),
                  total_v > 0 ? col_v[j] / total_v : (j - 1) / (per_row - 1))
        end
    end
    indices = Int[]
    for i in 0:(rows - 2), j in 0:(per_row - 2)
        a = i * per_row + j
        b = i * per_row + j + 1
        c = (i + 1) * per_row + j + 1
        d = (i + 1) * per_row + j
        push!(indices, a, b, d, b, c, d)
    end
    cap_start && _loft_cap!(positions, uvs, indices, sections, 1)
    cap_end && _loft_cap!(positions, uvs, indices, sections, rows)
    nv = length(positions) ÷ 3
    normals = _threejs_vertex_normals(positions, indices, nv)
    if closed
        for i in 0:(rows - 1)
            a = 3(i * per_row)
            b = 3(i * per_row + per_row - 1)
            x, y, z = _threejs_normalize3(normals[a + 1] + normals[b + 1], normals[a + 2] + normals[b + 2],
                                          normals[a + 3] + normals[b + 3])
            normals[a + 1] = normals[b + 1] = x
            normals[a + 2] = normals[b + 2] = y
            normals[a + 3] = normals[b + 3] = z
        end
    end
    indices .+= 1
    return BufferGeometry(positions, normals, uvs, indices, nv, length(indices) ÷ 3)
end

# ============================ SelectionBox ============================

"""
    SelectionBox(camera, scene; deep=floatmax(Float64))

Rectangle selection of the scene's objects whose centres lie in the frustum
spanned by a screen rectangle (three.js `SelectionBox(camera, scene, deep)`,
examples/jsm/interactive/SelectionBox.js). `camera` is a
`PerspectiveCamera` or an `OrthographicCamera`; `deep` is the distance of the
far plane of a perspective selection from the camera (three.js's default
`Number.MAX_VALUE` overflows that plane's normal to NaN, which makes it
accept every point, exactly as in three.js). Run a selection with
[`selection_box_select`](@ref).

Fields, as in three.js: `start_point` and `end_point` (normalized device
coordinates of the last selection, `end_point` as three.js leaves it after
its in-place edits), `collection` (the selected objects), `instances`
(an `IdDict` from each visited `InstancedMesh` to the one-based indices of its
selected instances; three.js keys by uuid and uses zero-based ids, and keeps
entries from earlier selections), `frustum` (the last selection frustum,
plane normals pointing inwards) and `deep`.
"""
mutable struct SelectionBox
    camera::Union{PerspectiveCamera, OrthographicCamera}
    scene::AbstractObject3D
    start_point::Vec3{Float64}
    end_point::Vec3{Float64}
    collection::Vector{AbstractObject3D}
    instances::IdDict{InstancedMesh, Vector{Int}}
    frustum::Frustum{Float64}
    deep::Float64
end

function SelectionBox(camera::Union{PerspectiveCamera, OrthographicCamera}, scene::AbstractObject3D;
                      deep::Real=floatmax(Float64))
    d = Float64(deep)
    (isnan(d) || d <= 0) && throw(ArgumentError("SelectionBox deep must be positive (got $deep)"))
    zero_plane = Plane(Vec3(0.0, 0.0, 0.0), 0.0)
    return SelectionBox(camera, scene, Vec3(0.0, 0.0, 0.0), Vec3(0.0, 0.0, 0.0),
                        AbstractObject3D[], IdDict{InstancedMesh, Vector{Int}}(),
                        Frustum(ntuple(_ -> zero_plane, 6)), d)
end

# Vector3.applyMatrix4 (Vector3.js:376-389): the w divide by a reciprocal.
@inline function _sb_apply_matrix4(m::Mat4, p::Vec3{Float64})
    e = m.e
    w = 1 / (e[4] * p.x + e[8] * p.y + e[12] * p.z + e[16])
    return Vec3((e[1] * p.x + e[5] * p.y + e[9] * p.z + e[13]) * w,
                (e[2] * p.x + e[6] * p.y + e[10] * p.z + e[14]) * w,
                (e[3] * p.x + e[7] * p.y + e[11] * p.z + e[15]) * w)
end

# Vector3.normalize: divideScalar(length() || 1), a multiply by the reciprocal.
@inline function _sb_normalize(v::Vec3{Float64})
    l = sqrt(v.x * v.x + v.y * v.y + v.z * v.z)
    s = 1 / (l == 0 || isnan(l) ? 1.0 : l)
    return Vec3(v.x * s, v.y * s, v.z * s)
end
@inline _sb_sub(a::Vec3{Float64}, b::Vec3{Float64}) = Vec3(a.x - b.x, a.y - b.y, a.z - b.z)

# Plane.setFromCoplanarPoints (Plane.js:84-93).
function _sb_coplanar_plane(a::Vec3{Float64}, b::Vec3{Float64}, c::Vec3{Float64})
    u = _sb_sub(c, b)
    v = _sb_sub(a, b)
    n = _sb_normalize(Vec3(u.y * v.z - u.z * v.y, u.z * v.x - u.x * v.z, u.x * v.y - u.y * v.x))
    return Plane(n, -(a.x * n.x + a.y * n.y + a.z * n.z))
end

# planes[5].normal.multiplyScalar(-1) flips the normal but keeps the constant.
_sb_flip_normal(p::Plane{Float64}) = Plane(Vec3(-p.normal.x, -p.normal.y, -p.normal.z), p.constant)

# Frustum.containsPoint with Plane.distanceToPoint = normal · point + constant.
function _sb_contains(f::Frustum{Float64}, p::Vec3{Float64})
    for pl in f.planes
        n = pl.normal
        n.x * p.x + n.y * p.y + n.z * p.z + pl.constant < 0 && return false
    end
    return true
end

# _updateFrustum (SelectionBox.js:118-226).
function _sb_update_frustum!(box::SelectionBox)
    s = box.start_point
    e = box.end_point
    s.x == e.x && (e = Vec3(e.x + eps(Float64), e.y, e.z))
    s.y == e.y && (e = Vec3(e.x, e.y + eps(Float64), e.z))
    camera = box.camera
    # Vector3.unproject: projectionMatrixInverse, then matrixWorld. The world
    # matrix is the transposed rotation of the view matrix with the camera's
    # world position as its translation (Diff3D views exclude camera scale).
    v = view_matrix(camera).e
    position = _camera_world_pose(camera)[1]
    world = Mat4{Float64}((v[1], v[5], v[9], 0.0, v[2], v[6], v[10], 0.0,
                           v[3], v[7], v[11], 0.0, position.x, position.y, position.z, 1.0))
    pinv = mat4_inverse(projection_matrix(camera))
    unproject(p) = _sb_apply_matrix4(world, _sb_apply_matrix4(pinv, p))
    if camera isa PerspectiveCamera
        tmp = Vec3(min(s.x, e.x), max(s.y, e.y), s.z)
        e = Vec3(max(s.x, e.x), min(s.y, e.y), e.z)
        near = Vec3(world.e[13], world.e[14], world.e[15])
        top_left = unproject(tmp)
        top_right = unproject(Vec3(e.x, tmp.y, 0.0))
        down_right = unproject(e)
        down_left = unproject(Vec3(tmp.x, e.y, 0.0))
        deep = box.deep
        far(p) = (d = _sb_normalize(_sb_sub(p, near));
                  Vec3(d.x * deep + near.x, d.y * deep + near.y, d.z * deep + near.z))
        t1 = far(top_left)
        t2 = far(top_right)
        t3 = far(down_right)
        planes = (_sb_coplanar_plane(near, top_left, top_right),
                  _sb_coplanar_plane(near, top_right, down_right),
                  _sb_coplanar_plane(down_right, down_left, near),
                  _sb_coplanar_plane(down_left, top_left, near),
                  _sb_coplanar_plane(top_right, down_right, down_left),
                  _sb_flip_normal(_sb_coplanar_plane(t3, t2, t1)))
    else
        left = min(s.x, e.x)
        top = max(s.y, e.y)
        right = max(s.x, e.x)
        down = min(s.y, e.y)
        top_left = unproject(Vec3(left, top, -1.0))
        top_right = unproject(Vec3(right, top, -1.0))
        down_right = unproject(Vec3(right, down, -1.0))
        down_left = unproject(Vec3(left, down, -1.0))
        far_top_left = unproject(Vec3(left, top, 1.0))
        far_top_right = unproject(Vec3(right, top, 1.0))
        far_down_right = unproject(Vec3(right, down, 1.0))
        far_down_left = unproject(Vec3(left, down, 1.0))
        planes = (_sb_coplanar_plane(top_left, far_top_left, far_top_right),
                  _sb_coplanar_plane(top_right, far_top_right, far_down_right),
                  _sb_coplanar_plane(far_down_right, far_down_left, down_left),
                  _sb_coplanar_plane(far_down_left, far_top_left, top_left),
                  _sb_coplanar_plane(top_right, down_right, down_left),
                  _sb_flip_normal(_sb_coplanar_plane(far_down_right, far_top_right, far_top_left)))
    end
    box.end_point = e
    box.frustum = Frustum(planes)
    return box
end

const _SB_SELECTABLE = Union{Mesh, SkinnedMesh, LineObject, LineSegments, LineLoop, PointsObject}

# _searchChildInFrustum (SelectionBox.js:228-298), depth first in child order.
function _sb_search!(box::SelectionBox, object::AbstractObject3D)
    if object isa InstancedMesh
        world = compute_world_matrix(object)
        ids = Int[]
        for (k, m) in enumerate(object.instance_matrices)
            # decompose() returns the translation column as the position.
            center = _sb_apply_matrix4(world, Vec3(Float64(m.e[13]), Float64(m.e[14]), Float64(m.e[15])))
            _sb_contains(box.frustum, center) && push!(ids, k)
        end
        box.instances[object] = ids
    elseif object isa _SB_SELECTABLE
        geometry = object.geometry
        geometry isa BufferGeometry ||
            throw(ArgumentError("selection_box_select: $(nameof(typeof(object))) " *
                                "$(repr(object.name)) has no BufferGeometry"))
        sphere = compute_bounding_sphere(geometry)
        center = _sb_apply_matrix4(compute_world_matrix(object), convert(Vec3{Float64}, sphere.center))
        _sb_contains(box.frustum, center) && push!(box.collection, object)
    end
    for child in get_children(object)
        _sb_search!(box, child)
    end
    return box
end

"""
    selection_box_select(box, start_point=box.start_point, end_point=box.end_point)
        -> (; objects, instances)

Select the objects of `box.scene` whose world-space centre lies inside the
frustum through the screen rectangle with corners `start_point` and
`end_point` (three.js `SelectionBox.select`). The points are `Vec3`
normalized device coordinates: `x` and `y` in `[-1, 1]` and, for a
perspective camera, `z` as in three.js (the corner depths it unprojects,
typically 0.5); an orthographic selection spans the whole depth range.

An object is tested as three.js does: a `Mesh`, `SkinnedMesh`, `LineObject`,
`LineSegments`, `LineLoop` or `PointsObject` by the centre of its geometry's
bounding sphere (computed afresh: three.js reuses a cached
`geometry.boundingSphere`) transformed by its world matrix, and each instance
of an `InstancedMesh` by the translation of its instance matrix. Objects are
visited depth first in child order, visible or not, and world matrices are
computed from the current transforms (three.js uses the `matrixWorld` of its
last update). The camera is unprojected through Diff3D's view and projection
matrices, so its own scale is ignored (three.js folds it into `matrixWorld`).
A rectangle of zero width or height is widened by `eps(Float64)` on the end
point, as three.js does.

Returns `objects` (`box.collection`, in visiting order) and `instances`
(`box.instances`: one-based instance indices of every visited
`InstancedMesh`). Throws an `ArgumentError` for non-finite points.
"""
function selection_box_select(box::SelectionBox, start_point::Vec3=box.start_point,
                              end_point::Vec3=box.end_point)
    for p in (start_point, end_point), c in (p.x, p.y, p.z)
        isfinite(c) || throw(ArgumentError("selection_box_select points must be finite"))
    end
    box.start_point = convert(Vec3{Float64}, start_point)
    box.end_point = convert(Vec3{Float64}, end_point)
    box.collection = AbstractObject3D[]
    _sb_update_frustum!(box)
    _sb_search!(box, box.scene)
    return (; objects=box.collection, instances=box.instances)
end

# ============================ CCDIKSolver ============================

struct _CCDIKLink
    index::Int
    enabled::Bool
    limitation::Union{Nothing, Vec3{Float64}}
    rotation_min::Union{Nothing, Vec3{Float64}}
    rotation_max::Union{Nothing, Vec3{Float64}}
end

struct _CCDIKChain
    target::Int
    effector::Int
    links::Vector{_CCDIKLink}
    iteration::Int
    min_angle::Union{Nothing, Float64}
    max_angle::Union{Nothing, Float64}
    blend_factor::Union{Nothing, Float64}
end

"""
    CCDIKSolver(mesh::SkinnedMesh, iks)

Cyclic-coordinate-descent inverse kinematics on the bones of `mesh.skeleton`
(three.js `CCDIKSolver(mesh, iks)`, examples/jsm/animation/CCDIKSolver.js).
Each element of `iks` is a `NamedTuple` mirroring three.js's chain object,
with snake_case keys and one-based bone indices into `mesh.skeleton.bones`:

- `target`, `effector`: bone indices; the solver turns the links so the
  effector bone moves towards the target bone.
- `links`: a vector of `NamedTuple`s, from the effector's parent upwards, each
  with `index` and optionally `enabled` (default `true`; a disabled link stops
  the chain there), `limitation` (a unit `Vec3` axis the link may only turn
  about), `rotation_min` and `rotation_max` (`Vec3` bounds on the link's Euler
  angles, applied after each step).
- `iteration` (default 1), `min_angle`, `max_angle` (bounds on each step's
  angle, radians) and `blend_factor` (overrides the blend passed to
  [`ccd_ik_update!`](@ref)).

As three.js does, a chain whose links do not each have the previous one as
parent is accepted with a warning. Call [`ccd_ik_update!`](@ref) to solve;
`solver.iks` holds the validated chains.

Diff3D bones store an Euler `rotation` where three.js keeps a quaternion and
derives the Euler from it. The solver reads each link's quaternion from its
Euler angles (`quat_from_euler`, three.js `setFromEuler`) and writes the
result back with `euler_from_quaternion` in the bone's order, so the solved
rotations agree with three.js's to rounding; `rotation_min`/`rotation_max`
clamp those Euler angles as three.js clamps its synced Euler. Within about
4.5e-4 rad of a middle angle of ±π/2, Diff3D's Euler extraction (see
[`euler_from_rotation_matrix`](@ref)) returns different, exact angles where
three.js approximates, so clamping there can differ.
"""
mutable struct CCDIKSolver
    mesh::SkinnedMesh
    iks::Vector{_CCDIKChain}
end

function _ccd_optional_vec(nt::NamedTuple, key::Symbol, context::String)
    haskey(nt, key) || return nothing
    v = nt[key]
    v === nothing && return nothing
    v isa Vec3 || throw(ArgumentError("$context must be a Vec3 or nothing"))
    return Vec3(_geometry_finite_float(v.x, context), _geometry_finite_float(v.y, context),
                _geometry_finite_float(v.z, context))
end

function _ccd_optional_float(nt::NamedTuple, key::Symbol, context::String)
    haskey(nt, key) || return nothing
    v = nt[key]
    v === nothing && return nothing
    return _geometry_finite_float(v, context)
end

function _ccd_bone_index(value, nbones::Int, context::String)
    value isa Integer || throw(ArgumentError("$context must be an integer bone index"))
    1 <= value <= nbones ||
        throw(ArgumentError("$context $value is not a bone index in 1:$nbones"))
    return Int(value)
end

function _ccd_parse_link(link, nbones::Int, c::Int, j::Int)
    context = "CCDIKSolver iks[$c].links[$j]"
    link isa NamedTuple || throw(ArgumentError("$context must be a NamedTuple"))
    for key in keys(link)
        key in (:index, :enabled, :limitation, :rotation_min, :rotation_max) ||
            throw(ArgumentError("$context has unknown key :$key"))
    end
    haskey(link, :index) || throw(ArgumentError("$context needs an index"))
    index = _ccd_bone_index(link.index, nbones, "$context.index")
    enabled = get(link, :enabled, true)
    enabled isa Bool || throw(ArgumentError("$context.enabled must be a Bool"))
    limitation = _ccd_optional_vec(link, :limitation, "$context.limitation")
    if limitation !== nothing
        # The limited quaternion is (axis * sin, cos): a non-unit axis makes a
        # non-unit quaternion, which three.js keeps and an Euler cannot hold.
        l = sqrt(limitation.x^2 + limitation.y^2 + limitation.z^2)
        abs(l - 1) <= 1e-9 || throw(ArgumentError("$context.limitation must be a unit vector"))
    end
    return _CCDIKLink(index, enabled, limitation,
                      _ccd_optional_vec(link, :rotation_min, "$context.rotation_min"),
                      _ccd_optional_vec(link, :rotation_max, "$context.rotation_max"))
end

function CCDIKSolver(mesh::SkinnedMesh, iks::AbstractVector=NamedTuple[])
    bones = mesh.skeleton.bones
    nbones = length(bones)
    chains = _CCDIKChain[]
    for (c, ik) in enumerate(iks)
        context = "CCDIKSolver iks[$c]"
        ik isa NamedTuple || throw(ArgumentError("$context must be a NamedTuple"))
        for key in keys(ik)
            key in (:target, :effector, :links, :iteration, :min_angle, :max_angle, :blend_factor) ||
                throw(ArgumentError("$context has unknown key :$key"))
        end
        (haskey(ik, :target) && haskey(ik, :effector) && haskey(ik, :links)) ||
            throw(ArgumentError("$context needs target, effector and links"))
        target = _ccd_bone_index(ik.target, nbones, "$context.target")
        effector = _ccd_bone_index(ik.effector, nbones, "$context.effector")
        links = [_ccd_parse_link(link, nbones, c, j) for (j, link) in enumerate(ik.links)]
        iteration = get(ik, :iteration, 1)
        (iteration isa Integer && iteration >= 0) ||
            throw(ArgumentError("$context.iteration must be a non-negative integer"))
        push!(chains, _CCDIKChain(target, effector, links, Int(iteration),
                                  _ccd_optional_float(ik, :min_angle, "$context.min_angle"),
                                  _ccd_optional_float(ik, :max_angle, "$context.max_angle"),
                                  _ccd_optional_float(ik, :blend_factor, "$context.blend_factor")))
        # _valid (CCDIKSolver.js:295-325) only warns.
        link0 = bones[effector]
        for link in links
            link1 = bones[link.index]
            link0.parent === link1 ||
                @warn "CCDIKSolver: bone $(link0.name) is not the child of bone $(link1.name)"
            link0 = link1
        end
    end
    return CCDIKSolver(mesh, chains)
end

@inline _ccd_translation(m::Mat4) = Vec3(m.e[13], m.e[14], m.e[15])

# Vector3.applyQuaternion (Vector3.js, r186).
@inline function _ccd_apply_quaternion(v::Vec3{Float64}, q::Quaternion{Float64})
    tx = 2 * (q.y * v.z - q.z * v.y)
    ty = 2 * (q.z * v.x - q.x * v.z)
    tz = 2 * (q.x * v.y - q.y * v.x)
    return Vec3(v.x + q.w * tx + q.y * tz - q.z * ty,
                v.y + q.w * ty + q.z * tx - q.x * tz,
                v.z + q.w * tz + q.x * ty - q.y * tx)
end

# Quaternion.multiplyQuaternions(a, b).
@inline _ccd_multiply(a::Quaternion{Float64}, b::Quaternion{Float64}) =
    Quaternion(a.x * b.w + a.w * b.x + a.y * b.z - a.z * b.y,
               a.y * b.w + a.w * b.y + a.z * b.x - a.x * b.z,
               a.z * b.w + a.w * b.z + a.x * b.y - a.y * b.x,
               a.w * b.w - a.x * b.x - a.y * b.y - a.z * b.z)

# Quaternion.slerp (Quaternion.js, r186) from a towards b.
function _ccd_slerp(a::Quaternion{Float64}, b::Quaternion{Float64}, t::Float64)
    x, y, z, w = b.x, b.y, b.z, b.w
    d = a.x * x + a.y * y + a.z * z + a.w * w
    if d < 0
        x, y, z, w, d = -x, -y, -z, -w, -d
    end
    s = 1 - t
    if d < 0.9995
        theta = acos(d)
        sn = sin(theta)
        s = sin(s * theta) / sn
        t = sin(t * theta) / sn
        return Quaternion(a.x * s + x * t, a.y * s + y * t, a.z * s + z * t, a.w * s + w * t)
    end
    # Small angles: lerp, then Quaternion.normalize (length 0 gives identity).
    q = Quaternion(a.x * s + x * t, a.y * s + y * t, a.z * s + z * t, a.w * s + w * t)
    l = sqrt(q.x * q.x + q.y * q.y + q.z * q.z + q.w * q.w)
    l == 0 && return Quaternion(0.0, 0.0, 0.0, 1.0)
    l = 1 / l
    return Quaternion(q.x * l, q.y * l, q.z * l, q.w * l)
end

@inline function _ccd_quaternion(bone::Bone)
    r = bone.rotation
    return quat_from_euler(r.x, r.y, r.z; order=r.order)
end

# updateOne (CCDIKSolver.js:110-262).
function _ccd_update_one!(solver::CCDIKSolver, ik::_CCDIKChain, override_blend::Float64)
    blend = ik.blend_factor === nothing ? override_blend : ik.blend_factor
    bones = solver.mesh.skeleton.bones
    effector = bones[ik.effector]
    target_pos = _ccd_translation(compute_world_matrix(bones[ik.target]))
    links = ik.links
    initial = blend < 1 ? [_ccd_quaternion(bones[link.index]) for link in links] :
              Quaternion{Float64}[]
    for _ in 1:ik.iteration
        rotated = false
        for spec in links
            spec.enabled || break
            link = bones[spec.index]
            link_pos, link_q, _ = mat4_decompose(compute_world_matrix(link))
            inv_link_q = Quaternion(-link_q.x, -link_q.y, -link_q.z, link_q.w)
            effector_pos = _ccd_translation(compute_world_matrix(effector))
            effector_vec = _sb_normalize(_ccd_apply_quaternion(_sb_sub(effector_pos, link_pos), inv_link_q))
            target_vec = _sb_normalize(_ccd_apply_quaternion(_sb_sub(target_pos, link_pos), inv_link_q))
            angle = target_vec.x * effector_vec.x + target_vec.y * effector_vec.y +
                    target_vec.z * effector_vec.z
            isfinite(angle) || throw(ArgumentError("ccd_ik_update!: non-finite bone positions"))
            angle = acos(clamp(angle, -1.0, 1.0))
            # Skip a step too small to matter, against vibration.
            angle < 1e-5 && continue
            ik.min_angle !== nothing && angle < ik.min_angle && (angle = ik.min_angle)
            ik.max_angle !== nothing && angle > ik.max_angle && (angle = ik.max_angle)
            a = effector_vec
            b = target_vec
            axis = Vec3(a.y * b.z - a.z * b.y, a.z * b.x - a.x * b.z, a.x * b.y - a.y * b.x)
            # No rotation axis: the effector or the target lies on the link's
            # position, or they are in exactly opposite directions. three.js
            # then multiplies the bone quaternion by (0, 0, 0, cos(angle / 2)),
            # which keeps its rotation but shrinks it to non-unit length and
            # so distorts the bone matrix; the step is skipped instead.
            axis.x == 0 && axis.y == 0 && axis.z == 0 && continue
            axis = _sb_normalize(axis)
            half = angle / 2
            s = sin(half)
            q = _ccd_multiply(_ccd_quaternion(link),
                              Quaternion(axis.x * s, axis.y * s, axis.z * s, cos(half)))
            limitation = spec.limitation
            if limitation !== nothing
                c = min(q.w, 1.0)
                # Keep the sign of the turn about the axis (CCDIKSolver.js:212-222).
                dot = q.x * limitation.x + q.y * limitation.y + q.z * limitation.z
                c2 = (dot < 0 ? -1 : 1) * sqrt(1 - c * c)
                q = Quaternion(limitation.x * c2, limitation.y * c2, limitation.z * c2, c)
            end
            order = link.rotation.order
            rotation = euler_from_quaternion(q, order)
            if spec.rotation_min !== nothing
                m = spec.rotation_min
                rotation = Euler(max(rotation.x, m.x), max(rotation.y, m.y), max(rotation.z, m.z), order)
            end
            if spec.rotation_max !== nothing
                m = spec.rotation_max
                rotation = Euler(min(rotation.x, m.x), min(rotation.y, m.y), min(rotation.z, m.z), order)
            end
            link.rotation = rotation
            rotated = true
        end
        rotated || break
    end
    if blend < 1
        for (j, spec) in enumerate(links)
            link = bones[spec.index]
            q = _ccd_slerp(initial[j], _ccd_quaternion(link), blend)
            link.rotation = euler_from_quaternion(q, link.rotation.order)
        end
    end
    return solver
end

"""
    ccd_ik_update!(solver::CCDIKSolver, global_blend_factor=1.0) -> solver

Solve every chain of `solver` once, in order (three.js `CCDIKSolver.update`).
For each of the chain's `iteration` passes, each enabled link in turn is
rotated, in its own world frame, by the angle between the directions to the
effector and to the target (skipped below 1e-5 rad, clamped to `min_angle`
and `max_angle`), then constrained to its `limitation` axis and its
`rotation_min`/`rotation_max` Euler bounds; a pass that rotates nothing ends
the chain. The target position is read once per chain. With a blend factor
below 1 (the chain's `blend_factor`, else `global_blend_factor`) each link's
final rotation is three.js's `slerp` from its rotation before the solve.
Bone `rotation`s are updated in place.

A step whose rotation axis is zero (the effector or the target on the link's
position, or the two directly opposite) leaves the link as it is. three.js
there multiplies the bone quaternion by `(0, 0, 0, cos(angle / 2))`: the same
rotation, shrunk to a non-unit quaternion that distorts the bone matrix (and
that a `limitation` then turns into an arbitrary turn about its axis).

Throws an `ArgumentError` for non-finite bone positions or blend factor.
"""
function ccd_ik_update!(solver::CCDIKSolver, global_blend_factor::Real=1.0)
    blend = _geometry_finite_float(global_blend_factor, "ccd_ik_update! global_blend_factor")
    for ik in solver.iks
        _ccd_update_one!(solver, ik, blend)
    end
    return solver
end

"""
    CCDIKHelper(solver::CCDIKSolver; sphere_size=0.25) -> Group
    CCDIKHelper(mesh::SkinnedMesh, iks; sphere_size=0.25) -> Group

three.js `CCDIKHelper` of the chains as a `Group`: for each chain, a sphere
(`SphereGeometry(sphere_size, 16, 8)`) at the target bone (colour 0xff8888),
one at the effector (0x88ff88), one at each link (0x8888ff), then a
`LineObject` (0xff0000) through the target, effector and link positions, in
three.js's child order. No material tests or writes depth, and the sphere
materials are transparent (Diff3D's `LineBasicMaterial` has no such flag). As in three.js the group carries the mesh's world transform
(decomposed into position, rotation and scale) and its children the bone
positions in the mesh's frame, so add it to the scene root.
[`helper_update!`](@ref)`(helper, solver)` moves the spheres and the lines to
the bones' current positions after [`ccd_ik_update!`](@ref) (three.js
`updateMatrixWorld`, which also copies the mesh's current world matrix into
the helper, CCDIKSolver.js:477).
"""
function CCDIKHelper(solver::CCDIKSolver; sphere_size::Real=0.25)
    radius = _geometry_finite_float(sphere_size, "CCDIKHelper sphere_size")
    radius > 0 || throw(ArgumentError("CCDIKHelper sphere_size must be positive"))
    bones = solver.mesh.skeleton.bones
    mesh_world = compute_world_matrix(solver.mesh)
    inverse = mat4_inverse(mesh_world)
    position, quaternion, scale = mat4_decompose(mesh_world)
    group = Group(; name="CCDIKHelper")
    group.position = position
    group.rotation = euler_from_quaternion(quaternion, :XYZ)
    group.scale = scale
    sphere = SphereGeometry(; radius=radius, width_segments=16, height_segments=8)
    sphere_material(hex) = MeshBasicMaterial(; color=_helper_hex_color(hex), depth_test=false,
                                             depth_write=false, transparent=true)
    target_material = sphere_material(0xff8888)
    effector_material = sphere_material(0x88ff88)
    link_material = sphere_material(0x8888ff)
    # Diff3D's LineBasicMaterial has no transparent flag (three.js sets it).
    line_material = LineBasicMaterial(; color=_helper_hex_color(0xff0000), depth_test=false,
                                      depth_write=false)
    local_position(bone) = _sb_apply_matrix4(inverse, _ccd_translation(compute_world_matrix(bone)))
    function sphere_mesh(bone, material, name)
        m = Mesh(sphere, material; name=name)
        m.position = local_position(bone)
        return m
    end
    for ik in solver.iks
        add!(group, sphere_mesh(bones[ik.target], target_material, "target"))
        add!(group, sphere_mesh(bones[ik.effector], effector_material, "effector"))
        for link in ik.links
            add!(group, sphere_mesh(bones[link.index], link_material, "link"))
        end
        points = Float64[]
        for index in (ik.target, ik.effector, (link.index for link in ik.links)...)
            p = local_position(bones[index])
            push!(points, p.x, p.y, p.z)
        end
        add!(group, LineObject(_line_geo(points), line_material; name="line"))
    end
    return group
end

CCDIKHelper(mesh::SkinnedMesh, iks::AbstractVector=NamedTuple[]; sphere_size::Real=0.25) =
    CCDIKHelper(CCDIKSolver(mesh, iks); sphere_size)

# helper_update! of a CCDIKHelper (CCDIKSolver.js CCDIKHelper.updateMatrixWorld):
# the children keep their order (per chain: target, effector, links, line), so
# a solver whose chains need other children is rejected before anything moves.
function _ccd_ik_helper_update!(helper::Group, solver::CCDIKSolver)
    children = get_children(helper)
    expected = sum(ik -> 3 + length(ik.links), solver.iks; init=0)
    length(children) == expected || throw(ArgumentError(
        "this CCDIKHelper holds $(length(children)) parts and the solver's chains need " *
        "$expected; build a new CCDIKHelper"))
    bones = solver.mesh.skeleton.bones
    mesh_world = compute_world_matrix(solver.mesh)
    inverse = mat4_inverse(mesh_world)
    local_position(bone) = _sb_apply_matrix4(inverse, _ccd_translation(compute_world_matrix(bone)))
    spheres = Vec3{Float64}[]
    lines = Vector{Float64}[]
    k = 0
    for ik in solver.iks
        indices = (ik.target, ik.effector, (link.index for link in ik.links)...)
        names = ("target", "effector", ntuple(_ -> "link", length(ik.links))...)
        points = Float64[]
        for (index, name) in zip(indices, names)
            k += 1
            part = children[k]
            (part isa Mesh && _helper_name(part) == name) || throw(ArgumentError(
                "part $k of this CCDIKHelper is not the $name sphere of its chain"))
            p = local_position(bones[index])
            push!(spheres, p)
            push!(points, p.x, p.y, p.z)
        end
        k += 1
        line = children[k]
        (line isa LineObject && _helper_name(line) == "line") || throw(ArgumentError(
            "part $k of this CCDIKHelper is not the line of its chain"))
        _helper_geometry(line, "CCDIKHelper")
        push!(lines, _check_line_positions(points))
    end
    position, quaternion, scale = mat4_decompose(mesh_world)
    helper.position = position
    helper.rotation = euler_from_quaternion(quaternion, :XYZ)
    helper.scale = scale
    k = 0
    s = 0
    for (j, ik) in pairs(solver.iks)
        for _ in 1:(2 + length(ik.links))
            k += 1
            s += 1
            children[k].position = spheres[s]
        end
        k += 1
        _helper_write_positions!(children[k].geometry, lines[j])
    end
    return helper
end
