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
