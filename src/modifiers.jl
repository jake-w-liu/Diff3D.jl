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
