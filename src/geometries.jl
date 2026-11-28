# --------------------------------------------------------------------------
# BufferGeometry and parametric geometry generators.
# Vertex data stored as flat Float64 arrays; face indices as Int arrays.
# --------------------------------------------------------------------------

struct BufferAttribute{T}
    data::Vector{T}
    item_size::Int  # components per vertex (3 for position, 2 for uv, etc.)
    # three.js BufferAttribute.normalized: integer codes read back as floats
    # through MathUtils.denormalize. Only the element types three.js
    # normalizes are accepted (Float32 passes through; see _normalized_scale).
    normalized::Bool

    function BufferAttribute{T}(data, item_size, normalized::Bool) where {T}
        normalized && T !== Float32 && _normalized_scale(T)
        return new{T}(data, item_size, normalized)
    end
end

# Field layout before `normalized` was added (three.js default false).
BufferAttribute{T}(data, item_size) where {T} = BufferAttribute{T}(data, item_size, false)
BufferAttribute(data::Vector{T}, item_size, normalized::Bool=false) where {T} =
    BufferAttribute{T}(data, item_size, normalized)

# Generator keywords are user-controlled and several constructors multiply two
# subdivision axes. Keep the existing one-million-subdivision policy, then cap
# every generated flat buffer at six entries per subdivision (the index cost of
# two triangles). This prevents individually valid axes from becoming
# multi-terabyte cross-products while still allowing million-segment 1D meshes.
const _GEOMETRY_MAX_SUBDIVISIONS = 1_000_000
const _GEOMETRY_MAX_BUFFER_ELEMENTS = 6 * _GEOMETRY_MAX_SUBDIVISIONS

@inline function _geometry_checked_add(a::Int, b::Int, label::String)
    try
        return Base.checked_add(a, b)
    catch err
        err isa OverflowError || rethrow()
        throw(ArgumentError("$label is too large"))
    end
end

@inline function _geometry_checked_mul(a::Int, b::Int, label::String)
    try
        return Base.checked_mul(a, b)
    catch err
        err isa OverflowError || rethrow()
        throw(ArgumentError("$label is too large"))
    end
end

@inline function _geometry_checked_mul(a::Int, b::Int, label::String,
                                       context::String)
    try
        return Base.checked_mul(a, b)
    catch err
        err isa OverflowError || rethrow()
        throw(ArgumentError("$label $context is too large"))
    end
end

function _geometry_mesh_buffer_lengths(n_vertices::Int, n_faces::Int,
                                       label::String)
    n_vertices >= 0 || throw(ArgumentError("$label vertex count is too large"))
    n_faces >= 0 || throw(ArgumentError("$label face count is too large"))
    position_len = _geometry_checked_mul(3, n_vertices, label, "position buffer")
    uv_len = _geometry_checked_mul(2, n_vertices, label, "UV buffer")
    index_len = _geometry_checked_mul(3, n_faces, label, "index buffer")
    max(position_len, uv_len, index_len) <= _GEOMETRY_MAX_BUFFER_ELEMENTS ||
        throw(ArgumentError(
            "$label generated buffer exceeds the " *
            "$_GEOMETRY_MAX_BUFFER_ELEMENTS-element safety limit"))
    return position_len, uv_len, index_len
end

mutable struct BufferGeometry
    positions::Vector{Float64}   # flat: [x1,y1,z1, x2,y2,z2, ...]
    normals::Vector{Float64}     # flat: [nx1,ny1,nz1, ...]
    uvs::Vector{Float64}         # flat: [u1,v1, u2,v2, ...]
    indices::Vector{Int}         # triangle face indices (1-based)
    n_vertices::Int
    n_faces::Int
    attributes::Dict{Symbol, BufferAttribute}   # generic named attributes (e.g. :color, :tangent)
    # Draw groups (three.js BufferGeometry.groups): each tuple is
    # (start, count, material_index) where `start` is the 1-based index of the
    # FIRST face in the group, `count` is the number of consecutive faces, and
    # `material_index` is the 0-based material slot (matching three.js
    # `materialIndex`). Empty means a single material covers the whole geometry.
    # NOTE: three.js measures start/count in index-buffer entries; here they are
    # expressed in faces (triangles), which is this engine's natural draw unit.
    groups::Vector{NTuple{3,Int}}
    # Draw range (three.js BufferGeometry.drawRange) as (start, count), where
    # start is a 1-based draw-entry index and count is the number of entries.
    # Draw entries are the exported/rendered index list, or vertices for
    # unindexed line/point geometry.
    draw_range::Union{Nothing,NTuple{2,Int}}
    # three.js BufferGeometry.name (metadata).
    name::String
    # Constructor arguments of a generator (three.js `parameters`), as a
    # NamedTuple keyed by the generator's argument names; `nothing` for a
    # hand-built geometry. Read with `geometry_parameters`.
    parameters::Union{Nothing,NamedTuple}
    # three.js `uuid` and `userData`, created on first use by `geometry_uuid`
    # and `geometry_user_data` (atomic, so concurrent first reads agree).
    @atomic uuid::Union{Nothing,String}
    @atomic user_data::Union{Nothing,Dict{String,Any}}

    # Inner constructors keep every existing positional/0-arg/6-arg call working
    # by defaulting the later fields. New fields are LAST so prior
    # callers that pass 6 to 9 positional arguments are unaffected.
    BufferGeometry(positions, normals, uvs, indices, n_vertices, n_faces) =
        new(positions, normals, uvs, indices, n_vertices, n_faces,
            Dict{Symbol, BufferAttribute}(), NTuple{3,Int}[], nothing,
            "", nothing, nothing, nothing)

    BufferGeometry(positions, normals, uvs, indices, n_vertices, n_faces, attributes) =
        _decode_geometry_attributes!(new(positions, normals, uvs, indices, n_vertices, n_faces,
            attributes, NTuple{3,Int}[], nothing, "", nothing, nothing, nothing))

    BufferGeometry(positions, normals, uvs, indices, n_vertices, n_faces, attributes, groups) =
        _decode_geometry_attributes!(new(positions, normals, uvs, indices, n_vertices, n_faces,
            attributes, groups, nothing, "", nothing, nothing, nothing))

    BufferGeometry(positions, normals, uvs, indices, n_vertices, n_faces,
                   attributes, groups, draw_range) =
        _decode_geometry_attributes!(new(positions, normals, uvs, indices, n_vertices, n_faces,
            attributes, groups, draw_range, "", nothing, nothing, nothing))
end

# A normalized integer attribute as the Float64 values three.js `getX` returns
# (BufferAttribute.js getX with MathUtils.denormalize).
function _denormalized_attribute(a::BufferAttribute{T}) where {T}
    data = Vector{Float64}(undef, length(a.data))
    @inbounds for i in eachindex(data)
        data[i] = denormalize_component(a.data[i], T)
    end
    return BufferAttribute{Float64}(data, a.item_size, false)
end

# Geometry attributes are never normalized: the renderers, exporters, loaders
# and geometry operations read `data` directly. A normalized attribute handed
# to a constructor is therefore stored decoded, as `set_attribute!` stores it.
function _decode_geometry_attributes!(g)
    attributes = g.attributes
    any(a -> a.normalized, values(attributes)) || return g
    for name in collect(keys(attributes))
        a = attributes[name]
        a.normalized && (attributes[name] = _denormalized_attribute(a))
    end
    return g
end

# Item `i` (1-based element offset) of an attribute as three.js `getX` and
# `fromBufferAttribute` read it: a normalized integer code is decoded, any
# other element is returned unchanged.
@inline _attribute_read(a::BufferAttribute{T}, i::Integer) where {T<:Union{Int8,Int16,Int32,UInt8,UInt16,UInt32}} =
    a.normalized ? denormalize_component(a.data[i], T) : a.data[i]
@inline _attribute_read(a::BufferAttribute, i::Integer) = a.data[i]

function BufferGeometry()
    BufferGeometry(Float64[], Float64[], Float64[], Int[], 0, 0)
end

# Record a generator's constructor arguments (three.js `parameters`).
@inline function _with_parameters(geo::BufferGeometry, parameters::NamedTuple)
    geo.parameters = parameters
    return geo
end

function _validate_geometry_vertex_count(geo::BufferGeometry, context::String)
    geo.n_vertices >= 0 || throw(ArgumentError("$context n_vertices must be non-negative"))
    geo.n_vertices <= typemax(Int) ÷ 3 ||
        throw(ArgumentError("$context n_vertices is too large"))
    return nothing
end

function _validate_geometry_vertices(geo::BufferGeometry, context::String)
    _validate_geometry_vertex_count(geo, context)
    length(geo.positions) >= 3 * geo.n_vertices ||
        throw(ArgumentError("$context positions length must cover n_vertices"))
    return nothing
end

function _validate_geometry_face_count(geo::BufferGeometry, context::String)
    geo.n_faces >= 0 || throw(ArgumentError("$context n_faces must be non-negative"))
    geo.n_faces <= typemax(Int) ÷ 3 ||
        throw(ArgumentError("$context n_faces is too large"))
    return nothing
end

function _validate_geometry_index_values(geo::BufferGeometry, context::String,
                                         label::String)
    @inbounds for index in geo.indices
        1 <= index <= geo.n_vertices ||
            throw(ArgumentError("$context $label must reference vertices"))
    end
    return nothing
end

function _validate_indexed_geometry(geo::BufferGeometry, context::String)
    _validate_geometry_vertices(geo, context)
    _validate_geometry_index_values(geo, context, "indices")
    return nothing
end

function _validate_triangle_geometry_indices(geo::BufferGeometry, context::String)
    _validate_geometry_vertices(geo, context)
    _validate_geometry_face_count(geo, context)
    length(geo.indices) >= 3 * geo.n_faces ||
        throw(ArgumentError("$context indices length must cover n_faces"))
    _validate_geometry_index_values(geo, context, "face indices")
    return nothing
end

function _geometry_int(value::Integer, label::String)
    value isa Bool && throw(ArgumentError("$label must be an integer"))
    try
        return Int(value)
    catch
        throw(ArgumentError("$label is too large"))
    end
end
_geometry_int(value, label::String) = throw(ArgumentError("$label must be an integer"))

function _geometry_nonnegative_int(value::Integer, label::String)
    n = _geometry_int(value, label)
    n >= 0 || throw(ArgumentError("$label must be non-negative"))
    n <= _GEOMETRY_MAX_SUBDIVISIONS ||
        throw(ArgumentError("$label must not exceed $_GEOMETRY_MAX_SUBDIVISIONS"))
    return n
end
_geometry_nonnegative_int(value, label::String) = throw(ArgumentError("$label must be an integer"))

function _geometry_positive_int(value::Integer, label::String)
    n = _geometry_int(value, label)
    n >= 1 || throw(ArgumentError("$label must be positive"))
    n <= _GEOMETRY_MAX_SUBDIVISIONS ||
        throw(ArgumentError("$label must not exceed $_GEOMETRY_MAX_SUBDIVISIONS"))
    return n
end
_geometry_positive_int(value, label::String) = throw(ArgumentError("$label must be an integer"))

function _geometry_finite_scalar(value, label::String)
    value isa Bool && throw(ArgumentError("$label must be finite"))
    ok = try
        isfinite(value)
    catch
        false
    end
    ok || throw(ArgumentError("$label must be finite"))
    return value
end

function _geometry_finite_float(value, label::String)
    checked = _geometry_finite_scalar(value, label)
    out = try
        Float64(checked)
    catch
        throw(ArgumentError("$label must be representable as Float64"))
    end
    isfinite(out) ||
        throw(ArgumentError("$label must be representable as Float64"))
    return out
end

# Julia ≤ 1.10 boxes `out` where it crosses the try/catch above, so every call
# through the generic method allocates there. The concrete method keeps the
# common Float64 path allocation-free on every supported release.
@inline function _geometry_finite_float(value::Float64, label::String)
    isfinite(value) || throw(ArgumentError("$label must be finite"))
    return value
end

@inline function _geometry_check_abs_sum(a::Float64, b::Float64,
                                         label::String)
    abs(a) <= floatmax(Float64) - abs(b) ||
        throw(ArgumentError("$label generated positions exceed the Float64 range"))
    return nothing
end

@noinline _geometry_position_range_error(label::String) =
    throw(ArgumentError("$label generated positions exceed the Float64 range"))

@inline function _geometry_check_position(x::Float64, y::Float64, z::Float64,
                                          label::String)
    (isfinite(x) && isfinite(y) && isfinite(z)) ||
        _geometry_position_range_error(label)
    return nothing
end

@inline function _geometry_unit2(x::Float64, y::Float64)
    len = hypot(x, y)
    if len > 0.0
        if isfinite(len)
            return x / len, y / len
        end

        # `hypot(floatmax, floatmax)` can exceed Float64 even though its unit
        # direction is representable. Scale before normalizing in that case.
        scale = max(abs(x), abs(y))
        xs, ys = x / scale, y / scale
        scaled_len = hypot(xs, ys)
        return xs / scaled_len, ys / scaled_len
    end
    return 0.0, 0.0
end

@inline function _geometry_unit_delta2(ax::Float64, ay::Float64,
                                       bx::Float64, by::Float64)
    dx, dy = bx - ax, by - ay
    if isfinite(dx) && isfinite(dy)
        return _geometry_unit2(dx, dy)
    end

    # Subtracting opposite, individually finite Float64 endpoints can overflow.
    # Their scaled difference has the same direction and remains representable.
    scale = max(abs(ax), abs(ay), abs(bx), abs(by))
    scale > 0.0 || return 0.0, 0.0
    return _geometry_unit2(
        bx / scale - ax / scale,
        by / scale - ay / scale,
    )
end

@inline function _geometry_delta_norm3(ax::Float64, ay::Float64, az::Float64,
                                       bx::Float64, by::Float64, bz::Float64)
    return hypot(bx - ax, by - ay, bz - az)
end

@inline function _geometry_unit_delta3(ax::Float64, ay::Float64, az::Float64,
                                       bx::Float64, by::Float64, bz::Float64)
    dx, dy, dz = bx - ax, by - ay, bz - az
    if isfinite(dx) && isfinite(dy) && isfinite(dz)
        return normalize(Vec3(dx, dy, dz))
    end

    scale = max(
        max(max(abs(ax), abs(ay)), abs(az)),
        max(max(abs(bx), abs(by)), abs(bz)),
    )
    scale > 0.0 || return Vec3(0.0, 0.0, 0.0)
    return normalize(Vec3(
        bx / scale - ax / scale,
        by / scale - ay / scale,
        bz / scale - az / scale,
    ))
end

function _geometry_nonzero_finite_scalar(value, label::String)
    _geometry_finite_scalar(value, label)
    value != zero(value) || throw(ArgumentError("$label must be finite and non-zero"))
    return value
end

"""
    add_group!(geo, start, count, material_index)

Append a draw group to `geo` (three.js `BufferGeometry.addGroup`). `start` is the
1-based index of the first face, `count` the number of consecutive faces, and
`material_index` the 0-based material slot. Returns `geo`.
"""
function add_group!(g::BufferGeometry, start::Integer, count::Integer, material_index::Integer)
    start_i = _geometry_int(start, "group start")
    count_i = _geometry_int(count, "group count")
    material_i = _geometry_int(material_index, "group material_index")
    start_i >= 1 || throw(ArgumentError("group start must be at least 1"))
    count_i >= 0 || throw(ArgumentError("group count must be non-negative"))
    material_i >= 0 || throw(ArgumentError("group material_index must be non-negative"))
    push!(g.groups, (start_i, count_i, material_i))
    return g
end

"""Draw groups of `geo` as `(start, count, material_index)` tuples (three.js `BufferGeometry.groups`)."""
get_groups(g::BufferGeometry) = g.groups

"""Remove all draw groups (three.js `BufferGeometry.clearGroups`)."""
function clear_groups!(g::BufferGeometry)
    empty!(g.groups)
    return g
end

"""
    set_draw_range!(geo, start, count)

Set the geometry draw range (three.js `BufferGeometry.setDrawRange`). `start` is
the 1-based index of the first draw entry, and `count` is the number of entries.
Draw entries are triangle/line/point index-buffer entries, or vertices for
unindexed line/point geometry. Returns `geo`.
"""
function set_draw_range!(g::BufferGeometry, start::Integer, count::Integer)
    start_i = _geometry_int(start, "draw range start")
    count_i = _geometry_int(count, "draw range count")
    start_i >= 1 || throw(ArgumentError("draw range start must be at least 1"))
    count_i >= 0 || throw(ArgumentError("draw range count must be non-negative"))
    g.draw_range = (start_i, count_i)
    return g
end

"""Draw range of `geo` as `(start, count)`, or `nothing` when the whole geometry is drawn."""
get_draw_range(g::BufferGeometry) = g.draw_range

"""Clear the geometry draw range so the whole geometry is drawn."""
function clear_draw_range!(g::BufferGeometry)
    g.draw_range = nothing
    return g
end

@inline _draw_entry_count(g::BufferGeometry) = isempty(g.indices) ? g.n_vertices : length(g.indices)

function _draw_entry_range(g::BufferGeometry)
    total = _draw_entry_count(g)
    total <= 0 && return 1:0
    g.draw_range === nothing && return 1:total
    start, count = g.draw_range
    first_entry = clamp(start, 1, total + 1)
    clamped_count = min(count, max(total - first_entry + 1, 0))
    return first_entry:(first_entry + clamped_count - 1)
end

@inline _draw_vertex_index(g::BufferGeometry, entry::Int) =
    isempty(g.indices) ? entry : g.indices[entry]

function _draw_face_range(g::BufferGeometry)
    g.n_faces <= 0 && return 1:0
    entries = _draw_entry_range(g)
    isempty(entries) && return 1:0
    first_face = max(1, cld(first(entries) + 2, 3))
    last_face = min(g.n_faces, fld(last(entries), 3))
    return first_face:last_face
end

"""Attach a generic named vertex attribute (three.js `setAttribute`)."""
function set_attribute!(g::BufferGeometry, name::Symbol, data::Vector, item_size::Int)
    item_size > 0 || throw(ArgumentError("geometry attribute item_size must be positive"))
    rem(length(data), item_size) == 0 ||
        throw(ArgumentError("geometry attribute data length must be divisible by item_size"))
    g.attributes[name] = BufferAttribute(data, item_size)
    return g
end

get_attribute(g::BufferGeometry, name::Symbol) = g.attributes[name]
has_attribute(g::BufferGeometry, name::Symbol) = haskey(g.attributes, name)

function _geometry_attribute_for_components(geo::BufferGeometry, name::Symbol, min_item_size::Int)
    has_attribute(geo, name) || return nothing
    attr = get_attribute(geo, name)
    attr.item_size >= min_item_size || return nothing
    length(attr.data) ÷ attr.item_size >= geo.n_vertices || return nothing
    return attr
end

@inline function _line_distance_checked_index(geo::BufferGeometry, idx::Int)
    1 <= idx <= geo.n_vertices ||
        throw(ArgumentError("geometry indices must be within 1:n_vertices"))
    return idx
end

function _line_distance_output!(geo::BufferGeometry, fill_value::Float64=0.0)
    attr = get(geo.attributes, :lineDistance, nothing)
    if attr isa BufferAttribute{Float64} && attr.item_size == 1 &&
       length(attr.data) == geo.n_vertices
        fill!(attr.data, fill_value)
        return attr.data
    end
    distances = fill(fill_value, geo.n_vertices)
    geo.attributes[:lineDistance] = BufferAttribute(distances, 1)
    return distances
end

"""
    compute_line_distances!(geo; mode=:line_strip)

Compute and attach the `:lineDistance` attribute used by dashed line rendering.
Use `mode=:line_strip` for `LineObject`, `mode=:lines` for `LineSegments`, and
`mode=:line_loop` for `LineLoop`. Returns `geo`.
"""
function compute_line_distances!(geo::BufferGeometry; mode::Symbol=:line_strip)
    mode in (:line_strip, :line_loop, :lines) ||
        throw(ArgumentError("mode must be :line_strip, :line_loop, or :lines"))
    length(geo.positions) == 3 * geo.n_vertices ||
        throw(ArgumentError("geometry positions length must equal 3 * n_vertices"))

    if isempty(geo.indices)
        if mode === :lines
            iseven(geo.n_vertices) ||
                throw(ArgumentError("LineSegments distance computation requires an even vertex count"))
        end
        draw_distances = _line_distance_output!(geo)
        if mode === :lines
            i = 1
            while i <= geo.n_vertices
                draw_distances[i] = 0.0
                draw_distances[i + 1] = distance(get_vertex(geo, i),
                                                 get_vertex(geo, i + 1))
                i += 2
            end
        elseif geo.n_vertices > 0
            total = 0.0
            draw_distances[1] = 0.0
            for i in 2:geo.n_vertices
                total += distance(get_vertex(geo, i - 1), get_vertex(geo, i))
                draw_distances[i] = total
            end
        end
        return geo
    end

    order = geo.indices
    distances = _line_distance_output!(geo, NaN)
    if mode === :lines
        iseven(length(order)) ||
            throw(ArgumentError("LineSegments distance computation requires an even vertex count"))
        i = 1
        while i <= length(order)
            a = _line_distance_checked_index(geo, order[i])
            b = _line_distance_checked_index(geo, order[i + 1])
            _line_distance_write!(distances, a, 0.0)
            _line_distance_write!(distances, b, distance(get_vertex(geo, a),
                                                         get_vertex(geo, b)))
            i += 2
        end
    elseif !isempty(order)
        prev = _line_distance_checked_index(geo, order[1])
        _line_distance_write!(distances, prev, 0.0)
        total = 0.0
        for i in 2:length(order)
            curr = _line_distance_checked_index(geo, order[i])
            total += distance(get_vertex(geo, prev), get_vertex(geo, curr))
            _line_distance_write!(distances, curr, total)
            prev = curr
        end
    end
    @inbounds for i in eachindex(distances)
        isnan(distances[i]) && (distances[i] = 0.0)
    end
    return geo
end

function _line_distance_write!(distances::Vector{Float64},
                               vertex_index::Int, value::Float64)
    if isnan(distances[vertex_index])
        distances[vertex_index] = value
    else
        isapprox(distances[vertex_index], value; atol=1e-8, rtol=1e-8) ||
            throw(ArgumentError("indexed dashed lines require one lineDistance per vertex; duplicate vertex $(vertex_index) needs conflicting distances"))
    end
    return nothing
end

@noinline _throw_morph_influence(ti::Int) =
    throw(ArgumentError("morph target influence $ti must be finite"))

function _morph_finite_float(value::Real, ti::Int)
    value isa Bool && _throw_morph_influence(ti)
    out = try
        Float64(value)
    catch
        _throw_morph_influence(ti)
    end
    isfinite(out) || _throw_morph_influence(ti)
    return out
end
_morph_finite_float(value, ti::Int) = _throw_morph_influence(ti)

@inline _morph_influence(weight::Real, ti::Int) =
    _morph_finite_float(weight, ti)

@inline function _morph_active_weight(weight::Real, ti::Int)
    weight isa Bool && _throw_morph_influence(ti)
    iszero(weight) && return 0.0
    return _morph_influence(weight, ti)
end

const _MORPH_SYMBOL_LOCK = ReentrantLock()
const _MORPH_POSITION_SYMBOLS = Dict{Int,Symbol}()
const _MORPH_NORMAL_SYMBOLS = Dict{Int,Symbol}()
const _MORPH_TANGENT_SYMBOLS = Dict{Int,Symbol}()

function _morph_symbol!(cache::Dict{Int,Symbol}, prefix::Symbol,
                        zero_based_index::Int)
    zero_based_index >= 0 || throw(ArgumentError("morph target index must be non-negative"))
    lock(_MORPH_SYMBOL_LOCK)
    try
        cached = get(cache, zero_based_index, nothing)
        cached === nothing || return cached
        name = Symbol(prefix, zero_based_index)
        cache[zero_based_index] = name
        return name
    finally
        unlock(_MORPH_SYMBOL_LOCK)
    end
end

@inline _morph_position_symbol(ti::Int) =
    _morph_symbol!(_MORPH_POSITION_SYMBOLS, :morphPosition, ti - 1)
@inline _morph_normal_symbol(ti::Int) =
    _morph_symbol!(_MORPH_NORMAL_SYMBOLS, :morphNormal, ti - 1)
@inline _morph_tangent_symbol(ti::Int) =
    _morph_symbol!(_MORPH_TANGENT_SYMBOLS, :morphTangent, ti - 1)

_float64_copy(data::Vector{Float64}) = copy(data)
_float64_copy(data) = Float64.(data)

@noinline function _throw_morph_attribute_value(name::Symbol)
    throw(ArgumentError("$name attribute data must be finite"))
end

@inline function _morph_attribute_value(attr::BufferAttribute{Float64}, idx::Int, name::Symbol)
    out = attr.data[idx]
    isfinite(out) || _throw_morph_attribute_value(name)
    return out
end

@inline function _morph_attribute_value(attr::BufferAttribute, idx::Int, name::Symbol)
    value = attr.data[idx]
    value isa Bool && _throw_morph_attribute_value(name)
    out = try
        Float64(value)
    catch
        _throw_morph_attribute_value(name)
    end
    isfinite(out) || _throw_morph_attribute_value(name)
    return out
end

@noinline _throw_morph_position_item_size(name::Symbol) =
    throw(ArgumentError("$name attribute must have item size 3"))

@noinline _throw_morph_vec3_item_size(name::Symbol) =
    throw(ArgumentError("$name attribute must have at least 3 components"))

@noinline _throw_morph_attribute_count(name::Symbol) =
    throw(ArgumentError("$name count does not match geometry"))

@noinline _throw_morph_attribute_size(name::Symbol) =
    throw(ArgumentError("$name attribute buffer is too large"))

function _validate_morph_position_attribute(attr::BufferAttribute, name::Symbol,
                                            n_vertices::Int)
    attr.item_size == 3 || _throw_morph_position_item_size(name)
    0 <= n_vertices <= typemax(Int) ÷ 3 || _throw_morph_attribute_size(name)
    length(attr.data) == 3 * n_vertices || _throw_morph_attribute_count(name)
    @inbounds for vi in 1:n_vertices
        base = 3vi - 2
        _morph_attribute_value(attr, base, name)
        _morph_attribute_value(attr, base + 1, name)
        _morph_attribute_value(attr, base + 2, name)
    end
    return nothing
end

function _validate_morph_vec3_attribute(attr::BufferAttribute, name::Symbol,
                                        n_vertices::Int)
    attr.item_size >= 3 || _throw_morph_vec3_item_size(name)
    0 <= n_vertices <= typemax(Int) ÷ attr.item_size ||
        _throw_morph_attribute_size(name)
    length(attr.data) >= n_vertices * attr.item_size ||
        _throw_morph_attribute_count(name)
    @inbounds for vi in 1:n_vertices
        base = (vi - 1) * attr.item_size + 1
        _morph_attribute_value(attr, base, name)
        _morph_attribute_value(attr, base + 1, name)
        _morph_attribute_value(attr, base + 2, name)
    end
    return nothing
end

function _validate_morph_influences(influences::AbstractVector{<:Real})
    @inbounds for ti in eachindex(influences)
        _morph_active_weight(influences[ti], ti)
    end
    return nothing
end

function _validate_morph_position_targets(g::BufferGeometry,
                                          influences::AbstractVector{<:Real})
    for (ti, weight) in enumerate(influences)
        w = _morph_active_weight(weight, ti)
        w == 0.0 && continue
        name = _morph_position_symbol(ti)
        has_attribute(g, name) || continue
        _validate_morph_position_attribute(get_attribute(g, name), name, g.n_vertices)
    end
    return nothing
end

@inline _morph_vec3_symbol(::Val{:normal}, ti::Int) = _morph_normal_symbol(ti)
@inline _morph_vec3_symbol(::Val{:tangent}, ti::Int) = _morph_tangent_symbol(ti)

function _validate_morph_vec3_targets(g::BufferGeometry,
                                      influences::AbstractVector{<:Real}, kind::Val)
    for (ti, weight) in enumerate(influences)
        w = _morph_active_weight(weight, ti)
        w == 0.0 && continue
        name = _morph_vec3_symbol(kind, ti)
        has_attribute(g, name) || continue
        _validate_morph_vec3_attribute(get_attribute(g, name), name, g.n_vertices)
    end
    return nothing
end

function _apply_morph_position_attr!(out::Vector{Vec3{Float64}}, attr::BufferAttribute,
                                     w::Float64, name::Symbol, n_vertices::Int)
    attr.item_size == 3 || _throw_morph_position_item_size(name)
    0 <= n_vertices <= typemax(Int) ÷ 3 || _throw_morph_attribute_size(name)
    length(attr.data) == n_vertices * 3 || _throw_morph_attribute_count(name)
    @inbounds for vi in 1:n_vertices
        base = 3vi - 2
        delta = Vec3(_morph_attribute_value(attr, base, name),
                     _morph_attribute_value(attr, base + 1, name),
                     _morph_attribute_value(attr, base + 2, name))
        out[vi] = out[vi] + delta * w
    end
    return out
end

@inline function _apply_morph_position_attr_dispatch!(
        out::Vector{Vec3{Float64}}, attr::BufferAttribute,
        w::Float64, name::Symbol, n_vertices::Int)
    if attr isa BufferAttribute{Float64}
        return _apply_morph_position_attr!(out, attr, w, name, n_vertices)
    end
    return _apply_morph_position_attr!(out, attr, w, name, n_vertices)
end

function _apply_morph_targets_validated!(out::Vector{Vec3{Float64}},
                                         g::BufferGeometry,
                                         influences::AbstractVector{<:Real})
    resize!(out, g.n_vertices)
    positions = g.positions
    @inbounds for vi in 1:g.n_vertices
        base = 3vi - 2
        out[vi] = Vec3(positions[base], positions[base + 1], positions[base + 2])
    end
    for (ti, weight) in enumerate(influences)
        w = _morph_active_weight(weight, ti)
        w == 0.0 && continue
        name = _morph_position_symbol(ti)
        has_attribute(g, name) || continue
        attr = get_attribute(g, name)
        _apply_morph_position_attr_dispatch!(out, attr, w, name, g.n_vertices)
    end
    return out
end

function apply_morph_targets!(out::Vector{Vec3{Float64}}, g::BufferGeometry,
                              influences::AbstractVector{<:Real})
    _validate_geometry_vertices(g, "apply_morph_targets")
    _validate_morph_position_targets(g, influences)
    return _apply_morph_targets_validated!(out, g, influences)
end

function apply_morph_targets(g::BufferGeometry, influences::AbstractVector{<:Real})
    _validate_geometry_vertices(g, "apply_morph_targets")
    _validate_morph_position_targets(g, influences)
    return _apply_morph_targets_validated!(
        Vector{Vec3{Float64}}(undef, g.n_vertices), g, influences)
end

function _object_morph_positions(obj, geo::BufferGeometry)
    hasproperty(obj, :morph_target_influences) || return nothing
    influences = getproperty(obj, :morph_target_influences)
    _has_active_morph_influences(influences) || return nothing
    return apply_morph_targets(geo, influences)
end

function _object_morph_positions(obj, geo::BufferGeometry,
                                 scratch::Vector{Vec3{Float64}})
    hasproperty(obj, :morph_target_influences) || return nothing
    influences = getproperty(obj, :morph_target_influences)
    _has_active_morph_influences(influences) || return nothing
    return apply_morph_targets!(scratch, geo, influences)
end

_object_morph_positions(obj, geo::BufferGeometry, ::Nothing) =
    _object_morph_positions(obj, geo)

function _has_active_morph_influences(influences::AbstractVector{<:Real})
    @inbounds for i in eachindex(influences)
        iszero(influences[i]) || return true
    end
    return false
end

"""
    compute_morphed_attributes(object) -> NamedTuple

Port of three.js `BufferGeometryUtils.computeMorphedAttributes`: the positions
and normals of `object` (a `Mesh` or `SkinnedMesh`) after its morph targets
(`morph_target_influences` times the relative `morphPosition<i>` /
`morphNormal<i>` attributes) and, for a `SkinnedMesh`, after
`applyBoneTransform` in the mesh's local space. Returns
`(position_attribute, normal_attribute, morphed_position_attribute,
morphed_normal_attribute)`, each a 3-component [`BufferAttribute`](@ref): the
first two copy the geometry's attributes.

As in three.js, only vertices referenced by triangles inside the draw range
(and, when `object.material` is a vector, inside each draw group) are written;
every other vertex stays `(0, 0, 0)`. Triangles start every third draw entry
from the draw-range start, so an unaligned draw range reads the entries three
at a time from there. Skinning follows `SkinnedMesh.applyBoneTransform`
(bind matrix, weighted bone transforms, inverse bind matrix) and, like
three.js, sends normals through the same point transform, so posed normals
include bone translation. The geometry needs vertex normals.
"""
function compute_morphed_attributes(object)
    geo = object.geometry
    geo isa BufferGeometry ||
        throw(ArgumentError("compute_morphed_attributes needs a BufferGeometry"))
    _validate_geometry_vertices(geo, "compute_morphed_attributes")
    n = geo.n_vertices
    length(geo.normals) >= 3n ||
        throw(ArgumentError("compute_morphed_attributes needs vertex normals, as three.js does"))
    influences = hasproperty(object, :morph_target_influences) ?
                 object.morph_target_influences : Float64[]
    _validate_morph_influences(influences)
    _validate_morph_position_targets(geo, influences)
    _validate_morph_vec3_targets(geo, influences, Val(:normal))
    skin = object isa SkinnedMesh ? _morphed_skin_palette(object) : nothing
    total = isempty(geo.indices) ? n : length(geo.indices)
    for idx in geo.indices
        1 <= idx <= n || throw(ArgumentError("geometry indices must be within 1:n_vertices"))
    end
    # Draw range and groups as 0-based [start, end) draw entries, widened so
    # counts up to typemax(Int) cannot overflow and clamped to the entry count:
    # a triangle starting at or past `total` reads no entries.
    range_start, range_end = geo.draw_range === nothing ? (Int128(0), Int128(total)) :
        (Int128(geo.draw_range[1]) - 1, Int128(geo.draw_range[1]) - 1 + geo.draw_range[2])
    clamp_entry(x) = Int(clamp(x, 0, total))
    spans = if object.material isa AbstractVector
        [(clamp_entry(max(3 * (Int128(start) - 1), range_start)),
          clamp_entry(min(3 * (Int128(start) - 1 + count), range_end)))
         for (start, count, _) in geo.groups]
    else
        [(clamp_entry(range_start), clamp_entry(min(Int128(total), range_end)))]
    end
    morphed_positions = zeros(3n)
    morphed_normals = zeros(3n)
    done = falses(n)
    for (first_entry, end_entry) in spans, i in first_entry:3:(end_entry - 1), entry in i:(i + 2)
        entry < total || continue
        v = isempty(geo.indices) ? entry + 1 : geo.indices[entry + 1]
        done[v] && continue
        done[v] = true
        p = _morphed_vertex(geo.positions, geo, influences, _morph_position_symbol, v)
        q = _morphed_vertex(geo.normals, geo, influences, _morph_normal_symbol, v)
        if skin !== nothing
            p = _morphed_bone_transform(object, skin, v, p)
            q = _morphed_bone_transform(object, skin, v, q)
        end
        morphed_positions[3v - 2] = p.x; morphed_positions[3v - 1] = p.y; morphed_positions[3v] = p.z
        morphed_normals[3v - 2] = q.x; morphed_normals[3v - 1] = q.y; morphed_normals[3v] = q.z
    end
    return (position_attribute=BufferAttribute(geo.positions[1:3n], 3),
            normal_attribute=BufferAttribute(geo.normals[1:3n], 3),
            morphed_position_attribute=BufferAttribute(morphed_positions, 3),
            morphed_normal_attribute=BufferAttribute(morphed_normals, 3))
end

# _calculateMorphedAttributeData: the base value plus the summed weighted deltas.
function _morphed_vertex(data::Vector{Float64}, geo::BufferGeometry, influences, symbol, v::Int)
    base = Vec3(data[3v - 2], data[3v - 1], data[3v])
    morph = Vec3(0.0, 0.0, 0.0)
    for (ti, weight) in enumerate(influences)
        w = _morph_active_weight(weight, ti)
        w == 0.0 && continue
        name = symbol(ti)
        has_attribute(geo, name) || continue
        attr = get_attribute(geo, name)
        k = (v - 1) * attr.item_size
        morph += Vec3(_morph_attribute_value(attr, k + 1, name),
                      _morph_attribute_value(attr, k + 2, name),
                      _morph_attribute_value(attr, k + 3, name)) * w
    end
    return base + morph
end

# Per bone, boneMatrixWorld * boneInverse (SkinnedMesh.applyBoneTransform).
function _morphed_skin_palette(sm)
    _validate_skinned_mesh(sm, "compute_morphed_attributes")
    skel = sm.skeleton
    return [compute_world_matrix(skel.bones[i]) * skel.bind_inverses[i] for i in eachindex(skel.bones)]
end

function _morphed_bone_transform(sm, palette, v::Int, p::Vec3{Float64})
    base = mat4_transform_point(sm.bind_matrix, p)
    acc = Vec3(0.0, 0.0, 0.0)
    idx = sm.skin_indices[v]
    weights = sm.skin_weights[v]
    for k in 1:4
        weights[k] == 0 && continue
        acc += mat4_transform_point(palette[idx[k]], base) * weights[k]
    end
    return mat4_transform_point(_skinned_bind_matrix_inverse(sm), acc)
end

@inline _geometry_vertex(geo::BufferGeometry, morphed_positions::Nothing, i::Int) =
    get_vertex(geo, i)
@inline _geometry_vertex(geo::BufferGeometry, morphed_positions::AbstractVector, i::Int) =
    morphed_positions[i]

function _normalize_attribute3!(data::Vector{Float64}, n_vertices::Int, item_size::Int)
    @inbounds for vi in 1:n_vertices
        base = (vi - 1) * item_size + 1
        n = normalize(Vec3(data[base], data[base + 1], data[base + 2]))
        data[base] = n.x
        data[base + 1] = n.y
        data[base + 2] = n.z
    end
    return data
end

function _apply_morph_attribute3_attr!(out::Vector{Float64}, attr::BufferAttribute,
                                       w::Float64, name::Symbol, n_vertices::Int,
                                       dst_item_size::Int)
    attr.item_size >= 3 || _throw_morph_vec3_item_size(name)
    0 <= n_vertices <= typemax(Int) ÷ attr.item_size ||
        _throw_morph_attribute_size(name)
    length(attr.data) >= n_vertices * attr.item_size ||
        _throw_morph_attribute_count(name)
    @inbounds for vi in 1:n_vertices
        dst = (vi - 1) * dst_item_size + 1
        src = (vi - 1) * attr.item_size + 1
        out[dst] += _morph_attribute_value(attr, src, name) * w
        out[dst + 1] += _morph_attribute_value(attr, src + 1, name) * w
        out[dst + 2] += _morph_attribute_value(attr, src + 2, name) * w
    end
    return out
end

@inline function _apply_morph_attribute3_attr_dispatch!(
        out::Vector{Float64}, attr::BufferAttribute, w::Float64,
        name::Symbol, n_vertices::Int, dst_item_size::Int)
    if attr isa BufferAttribute{Float64}
        return _apply_morph_attribute3_attr!(
            out, attr, w, name, n_vertices, dst_item_size)
    end
    return _apply_morph_attribute3_attr!(
        out, attr, w, name, n_vertices, dst_item_size)
end

function _apply_morph_normals_validated!(out::Vector{Float64}, g::BufferGeometry,
                                         influences::AbstractVector{<:Real})
    resize!(out, length(g.normals))
    copyto!(out, 1, g.normals, 1, length(g.normals))
    for (ti, weight) in enumerate(influences)
        w = _morph_active_weight(weight, ti)
        w == 0.0 && continue
        name = _morph_normal_symbol(ti)
        has_attribute(g, name) || continue
        attr = get_attribute(g, name)
        _apply_morph_attribute3_attr_dispatch!(out, attr, w, name, g.n_vertices, 3)
    end
    return _normalize_attribute3!(out, g.n_vertices, 3)
end

"""
    apply_morph_normals(geo, influences)

Apply `morphNormal*` target deltas to `geo.normals` and normalize each resulting
normal. Returns a flat normal buffer.
"""
function apply_morph_normals(g::BufferGeometry, influences::AbstractVector{<:Real})
    _validate_geometry_vertex_count(g, "apply_morph_normals")
    length(g.normals) >= g.n_vertices * 3 || return copy(g.normals)
    _validate_morph_vec3_targets(g, influences, Val(:normal))
    return _apply_morph_normals_validated!(
        Vector{Float64}(undef, length(g.normals)), g, influences)
end

function apply_morph_normals!(out::Vector{Float64}, g::BufferGeometry,
                              influences::AbstractVector{<:Real})
    _validate_geometry_vertex_count(g, "apply_morph_normals")
    if length(g.normals) < g.n_vertices * 3
        resize!(out, length(g.normals))
        length(g.normals) > 0 && copyto!(out, 1, g.normals, 1, length(g.normals))
        return out
    end
    _validate_morph_vec3_targets(g, influences, Val(:normal))
    return _apply_morph_normals_validated!(out, g, influences)
end

"""
    apply_morph_tangents(geo, influences)

Apply `morphTangent*` target deltas to the `:tangent` attribute when present,
normalizing tangent XYZ while preserving the tangent handedness component.
Returns a flat tangent attribute buffer, or an empty vector if no tangent
attribute exists.
"""
function apply_morph_tangents(g::BufferGeometry, influences::AbstractVector{<:Real})
    _validate_geometry_vertex_count(g, "apply_morph_tangents")
    has_attribute(g, :tangent) || return Float64[]
    base_attr = get_attribute(g, :tangent)
    base_attr.item_size >= 3 &&
        g.n_vertices <= typemax(Int) ÷ base_attr.item_size &&
        length(base_attr.data) >= g.n_vertices * base_attr.item_size ||
        return _float64_copy(base_attr.data)
    _validate_morph_vec3_targets(g, influences, Val(:tangent))
    return _apply_morph_tangents_validated!(
        Vector{Float64}(undef, length(base_attr.data)), g, influences, base_attr)
end

function _apply_morph_tangents_validated!(out::Vector{Float64}, g::BufferGeometry,
                                          influences::AbstractVector{<:Real},
                                          base_attr::BufferAttribute)
    resize!(out, length(base_attr.data))
    copyto!(out, 1, base_attr.data, 1, length(base_attr.data))
    for (ti, weight) in enumerate(influences)
        w = _morph_active_weight(weight, ti)
        w == 0.0 && continue
        name = _morph_tangent_symbol(ti)
        has_attribute(g, name) || continue
        attr = get_attribute(g, name)
        _apply_morph_attribute3_attr_dispatch!(
            out, attr, w, name, g.n_vertices, base_attr.item_size)
    end
    return _normalize_attribute3!(out, g.n_vertices, base_attr.item_size)
end

function apply_morph_tangents!(out::Vector{Float64}, g::BufferGeometry,
                               influences::AbstractVector{<:Real})
    _validate_geometry_vertex_count(g, "apply_morph_tangents")
    has_attribute(g, :tangent) || (empty!(out); return out)
    base_attr = get_attribute(g, :tangent)
    if !(base_attr.item_size >= 3 &&
         g.n_vertices <= typemax(Int) ÷ base_attr.item_size &&
         length(base_attr.data) >= g.n_vertices * base_attr.item_size)
        resize!(out, length(base_attr.data))
        length(base_attr.data) > 0 && copyto!(out, 1, base_attr.data, 1, length(base_attr.data))
        return out
    end
    _validate_morph_vec3_targets(g, influences, Val(:tangent))
    return _apply_morph_tangents_validated!(out, g, influences, base_attr)
end

const _MORPH_POSITION_PREFIX = "morphPosition"

# Zero-based target index `k` of a `morphPosition<k>` name, spelled as
# `_morph_position_symbol` spells it (no leading zeros), else -1. Only those
# names can be reached by a morph influence. The interned symbol's bytes are
# read in place so bounding volumes stay allocation-free; a shorter name stops
# at its NUL terminator, which never matches the prefix.
function _morph_position_index(name::Symbol)
    ptr = Base.unsafe_convert(Ptr{UInt8}, name)
    prefix_length = ncodeunits(_MORPH_POSITION_PREFIX)
    for i in 1:prefix_length
        unsafe_load(ptr, i) == codeunit(_MORPH_POSITION_PREFIX, i) || return -1
    end
    i = prefix_length + 1
    first_digit = unsafe_load(ptr, i)
    UInt8('0') <= first_digit <= UInt8('9') || return -1
    first_digit == UInt8('0') && return unsafe_load(ptr, i + 1) == 0x00 ? 0 : -1
    k = 0
    while true
        c = unsafe_load(ptr, i)
        c == 0x00 && return k
        UInt8('0') <= c <= UInt8('9') || return -1
        digit = Int(c - UInt8('0'))
        # No influence vector can reach an index beyond typemax(Int).
        k <= (typemax(Int) - digit) ÷ 10 || return -1
        k = 10k + digit
        i += 1
    end
end

# The morph position target with the smallest index above `after`, as
# `(index, name)`, or `(-1, name)` when none is left. three.js grows the
# bounding box target by target in `morphAttributes.position` order, and each
# step can depend on the previous ones, so targets are visited by index.
function _next_morph_position_target(g::BufferGeometry, after::Int)
    best = -1
    best_name = :morphPosition
    for name in keys(g.attributes)
        k = _morph_position_index(name)
        if k > after && (best < 0 || k < best)
            best = k
            best_name = name
        end
    end
    return best, best_name
end

function _morph_delta_bounds(attr::BufferAttribute, name::Symbol, n_vertices::Int)
    _validate_morph_position_attribute(attr, name, n_vertices)
    delta_box = Box3()::Box3{Float64}
    @inbounds for vi in 1:n_vertices
        base = 3vi - 2
        delta_box = box3_expand_by_point(delta_box, Vec3(
            _morph_attribute_value(attr, base, name),
            _morph_attribute_value(attr, base + 1, name),
            _morph_attribute_value(attr, base + 2, name)))
    end
    return delta_box
end

function _morph_bounding_radius(radius::Float64, center::Vec3{Float64},
                                g::BufferGeometry, attr::BufferAttribute,
                                name::Symbol)
    @inbounds for vi in 1:g.n_vertices
        base = 3vi - 2
        p = get_vertex(g, vi) + Vec3(_morph_attribute_value(attr, base, name),
                                     _morph_attribute_value(attr, base + 1, name),
                                     _morph_attribute_value(attr, base + 2, name))
        radius = max(radius, norm(p - center))
    end
    return radius
end

function _position_bounding_box(g::BufferGeometry)
    box = Box3()
    @inbounds for vi in 1:g.n_vertices
        box = box3_expand_by_point(box, get_vertex(g, vi))
    end
    return box
end

function _compute_bounding_box_validated(g::BufferGeometry)
    box = _position_bounding_box(g)
    # BufferGeometry.js:671-695 with morphTargetsRelative: Diff3D morph
    # position targets are deltas, so each one grows the box by the extent of
    # its deltas. Visited in index order because a target whose delta extent
    # does not contain zero can move both box corners.
    k = -1
    while true
        k, name = _next_morph_position_target(g, k)
        k < 0 && break
        attr = g.attributes[name]
        # Assert per branch so the concrete result is never boxed.
        delta_box = attr isa BufferAttribute{Float64} ?
            _morph_delta_bounds(attr, name, g.n_vertices)::Box3{Float64} :
            _morph_delta_bounds(attr, name, g.n_vertices)::Box3{Float64}
        box = box3_expand_by_point(box, box.min + delta_box.min)
        box = box3_expand_by_point(box, box.max + delta_box.max)
    end
    return box
end

@inline function _geometry_midpoint(a::Float64, b::Float64)
    a == b && return a
    return _stable_midpoint(a, b)
end

"""
    compute_bounding_box(geo)

Axis-aligned bounding box of the geometry (three.js `computeBoundingBox`). Like
three.js with relative morph targets, each `morphPosition<k>` attribute grows
the box by the extent of its deltas, in target order, so every pose whose
influences lie in `[0, 1]` stays inside it. A malformed target raises an
`ArgumentError`.
"""
function compute_bounding_box(g::BufferGeometry)
    _validate_geometry_vertices(g, "compute_bounding_box")
    g.n_vertices == 0 && return Box3()
    return _compute_bounding_box_validated(g)
end

"""
    compute_bounding_sphere(geo)

Bounding sphere centred on the bounding-box centre (three.js
`computeBoundingSphere`). Its radius covers every vertex and, for each
`morphPosition<k>` attribute, every vertex displaced by its full delta.
"""
function compute_bounding_sphere(g::BufferGeometry)
    _validate_geometry_vertices(g, "compute_bounding_sphere")
    g.n_vertices == 0 && return BoundingSphere(Vec3(), 0.0)
    return _bounding_sphere_validated(g, true)
end

# Bounds of the positions alone, for the CPU renderers' frustum culling. They
# cull the geometry they draw, whose positions already carry the mesh's morph
# pose (a morph proxy), so these bounds are exact; including every morph target
# would cost a pass per target per frame and make an unused malformed target an
# error at render time.
function _compute_position_bounding_sphere(g::BufferGeometry)
    _validate_geometry_vertices(g, "compute_bounding_sphere")
    g.n_vertices == 0 && return BoundingSphere(Vec3(), 0.0)
    return _bounding_sphere_validated(g, false)
end

function _bounding_sphere_validated(g::BufferGeometry, include_morph_targets::Bool)
    box = include_morph_targets ? _compute_bounding_box_validated(g) :
          _position_bounding_box(g)
    center = Vec3(
        _geometry_midpoint(box.min.x, box.max.x),
        _geometry_midpoint(box.min.y, box.max.y),
        _geometry_midpoint(box.min.z, box.max.z),
    )
    radius = 0.0
    @inbounds for vi in 1:g.n_vertices
        d = get_vertex(g, vi) - center
        radius = max(radius, norm(d))
    end
    include_morph_targets || return BoundingSphere(center, radius)
    # BufferGeometry.js:747-773 (box) and 790-816 (radius)
    for (name, attr) in g.attributes
        _morph_position_index(name) >= 0 || continue
        radius = attr isa BufferAttribute{Float64} ?
            _morph_bounding_radius(radius, center, g, attr, name)::Float64 :
            _morph_bounding_radius(radius, center, g, attr, name)::Float64
    end
    return BoundingSphere(center, radius)
end

function get_vertex(g::BufferGeometry, i::Int)
    idx = (i - 1) * 3
    Vec3(g.positions[idx+1], g.positions[idx+2], g.positions[idx+3])
end

function get_normal(g::BufferGeometry, i::Int)
    idx = (i - 1) * 3
    Vec3(g.normals[idx+1], g.normals[idx+2], g.normals[idx+3])
end

function get_face(g::BufferGeometry, i::Int)
    idx = (i - 1) * 3
    (g.indices[idx+1], g.indices[idx+2], g.indices[idx+3])
end

function compute_face_normal(g::BufferGeometry, face_idx::Int)
    i1, i2, i3 = get_face(g, face_idx)
    v1 = get_vertex(g, i1)
    v2 = get_vertex(g, i2)
    v3 = get_vertex(g, i3)
    triangle_normal(Triangle(v1, v2, v3))
end

# Face ranges of the draw groups, each checked to lie within the faces.
function _group_face_ranges(g::BufferGeometry, context::String)
    ranges = Vector{UnitRange{Int}}(undef, length(g.groups))
    for (k, (start, count, _)) in enumerate(g.groups)
        last_face = _geometry_checked_add(start, count - 1,
                                          "$context group range")
        (count == 0 || (start >= 1 && last_face <= g.n_faces)) ||
            throw(ArgumentError(
                "$context group $k must lie within the geometry's faces"))
        ranges[k] = start:last_face
    end
    return ranges
end

# Faces visited by `compute_tangents!`: the draw groups when present
# (BufferGeometry.js:923-944), otherwise every face.
function _tangent_face_ranges(g::BufferGeometry)
    isempty(g.groups) && return [1:g.n_faces]
    return _group_face_ranges(g, "compute_tangents!")
end

@inline _tangent_vec3(data::Vector{Float64}, vi::Int) =
    @inbounds Vec3(data[3vi - 2], data[3vi - 1], data[3vi])

"""
    compute_tangents!(geo)

Compute per-vertex tangents from positions, normals, and UVs and store them as
the 4-component `:tangent` attribute (`x, y, z, handedness`), following three.js
`BufferGeometry.computeTangents`. Each face adds its UV-aligned `s` and `t`
directions to its three vertices; a face whose UV determinant has no finite
reciprocal is skipped. Each vertex tangent is then Gram-Schmidt orthogonalized
against its normal and normalized (a zero result stays zero), and the
handedness is `-1` when `cross(normal, tangent)` points against the summed `t`
direction, else `1`. Only the faces of the draw groups are visited when `geo`
has groups; vertices no visited face references keep the tangent they already
had (zero for a newly created attribute).

The geometry must be indexed and carry a normal and a UV for every vertex;
otherwise an `ArgumentError` is thrown. An existing `Float64` tangent attribute
with item size 4 and one entry per vertex is updated in place; any other
`:tangent` attribute is replaced. Returns `geo`.
"""
function compute_tangents!(g::BufferGeometry)
    _validate_triangle_geometry_indices(g, "compute_tangents!")
    n = g.n_vertices
    (g.n_faces > 0 && !isempty(g.indices)) ||
        throw(ArgumentError("compute_tangents! requires an indexed triangle geometry"))
    length(g.normals) >= 3n ||
        throw(ArgumentError("compute_tangents! requires a normal for every vertex"))
    length(g.uvs) >= 2n ||
        throw(ArgumentError("compute_tangents! requires a UV for every vertex"))
    face_ranges = _tangent_face_ranges(g)

    positions, normals, uvs, indices = g.positions, g.normals, g.uvs, g.indices
    zero_vec = Vec3(0.0, 0.0, 0.0)
    tan1 = fill(zero_vec, n)
    tan2 = fill(zero_vec, n)
    # BufferGeometry.js:888-921 `handleTriangle`.
    for faces in face_ranges, f in faces
        a, b, c = indices[3f - 2], indices[3f - 1], indices[3f]
        va = _tangent_vec3(positions, a)
        vb = _tangent_vec3(positions, b) - va
        vc = _tangent_vec3(positions, c) - va
        @inbounds begin
            uax, uay = uvs[2a - 1], uvs[2a]
            ubx, uby = uvs[2b - 1] - uax, uvs[2b] - uay
            ucx, ucy = uvs[2c - 1] - uax, uvs[2c] - uay
        end
        r = 1.0 / (ubx * ucy - ucx * uby)
        # three.js silently ignores degenerate UV triangles.
        isfinite(r) || continue
        sdir = (vb * ucy + vc * (-uby)) * r
        tdir = (vc * ubx + vb * (-ucx)) * r
        @inbounds begin
            tan1[a] += sdir; tan1[b] += sdir; tan1[c] += sdir
            tan2[a] += tdir; tan2[b] += tdir; tan2[c] += tdir
        end
    end

    existing = get(g.attributes, :tangent, nothing)
    tangent = if existing isa BufferAttribute{Float64} && existing.item_size == 4 &&
                 length(existing.data) == 4n
        existing.data
    else
        data = zeros(Float64, 4n)
        g.attributes[:tangent] = BufferAttribute(data, 4)
        data
    end
    # BufferGeometry.js:956-994 `handleVertex`.
    for faces in face_ranges, f in faces, corner in 0:2
        v = indices[3f - 2 + corner]
        nrm = _tangent_vec3(normals, v)
        t = tan1[v]
        tmp = normalize(t - nrm * dot(nrm, t))
        w = dot(cross(nrm, t), tan2[v]) < 0.0 ? -1.0 : 1.0
        @inbounds begin
            tangent[4v - 3] = tmp.x
            tangent[4v - 2] = tmp.y
            tangent[4v - 1] = tmp.z
            tangent[4v] = w
        end
    end
    return g
end

# ========================== Box Geometry ==========================

function _geometry_segment_count(name::String, value)
    value isa Bool &&
        throw(ArgumentError("$name must be a positive integer"))
    try
        n = Int(value)
        n >= 1 || throw(ArgumentError("$name must be at least 1"))
        n <= _GEOMETRY_MAX_SUBDIVISIONS ||
            throw(ArgumentError(
                "$name must not exceed $_GEOMETRY_MAX_SUBDIVISIONS"))
        return n
    catch err
        err isa ArgumentError && rethrow()
        throw(ArgumentError("$name must be a positive integer"))
    end
end

function _box_write_vertex!(positions::Vector{Float64}, normals_arr::Vector{Float64},
                            uvs_arr::Vector{Float64}, dst::Int, p, n, u, v)
    pbase = 3dst - 2
    ubase = 2dst - 1
    positions[pbase] = p.x
    positions[pbase + 1] = p.y
    positions[pbase + 2] = p.z
    normals_arr[pbase] = n.x
    normals_arr[pbase + 1] = n.y
    normals_arr[pbase + 2] = n.z
    uvs_arr[ubase] = u
    uvs_arr[ubase + 1] = v
    return nothing
end

# BoxGeometry.js:99-150 `buildPlane`: a (grid_x + 1) × (grid_y + 1) vertex grid
# with `vector[u] = x * udir`, `vector[v] = y * vdir`, `vector[w] = depth / 2`.
# `u`, `v`, `w` are axis numbers (1 = x, 2 = y, 3 = z).
@inline _box_axis_vec(u::Int, v::Int, w::Int, a::Float64, b::Float64, c::Float64) =
    Vec3(u == 1 ? a : v == 1 ? b : c, u == 2 ? a : v == 2 ? b : c, u == 3 ? a : v == 3 ? b : c)

function _box_build_plane!(positions::Vector{Float64}, normals_arr::Vector{Float64},
                           uvs_arr::Vector{Float64}, indices::Vector{Int},
                           vi::Int, out::Int, u::Int, v::Int, w::Int,
                           udir::Float64, vdir::Float64, width::Float64,
                           height::Float64, depth::Float64, grid_x::Int, grid_y::Int)
    segment_width = width / grid_x
    segment_height = height / grid_y
    width_half = width / 2
    height_half = height / 2
    depth_half = depth / 2
    row = grid_x + 1
    # BoxGeometry.js:131 orients each side by the sign of its signed offset,
    # so a negative dimension keeps the normals pointing away from the center
    # and a zero one gives -1.
    n = _box_axis_vec(u, v, w, 0.0, 0.0, depth > 0 ? 1.0 : -1.0)
    dst = vi
    for iy in 0:grid_y
        y = iy * segment_height - height_half
        for ix in 0:grid_x
            x = ix * segment_width - width_half
            dst += 1
            _box_write_vertex!(positions, normals_arr, uvs_arr, dst,
                               _box_axis_vec(u, v, w, x * udir, y * vdir, depth_half),
                               n, ix / grid_x, 1 - iy / grid_y)
        end
    end
    for iy in 0:(grid_y - 1), ix in 0:(grid_x - 1)
        a = vi + ix + row * iy + 1
        b = vi + ix + row * (iy + 1) + 1
        c = vi + (ix + 1) + row * (iy + 1) + 1
        d = vi + (ix + 1) + row * iy + 1
        indices[out] = a
        indices[out + 1] = b
        indices[out + 2] = d
        indices[out + 3] = b
        indices[out + 4] = c
        indices[out + 5] = d
        out += 6
    end
    return dst, out
end

"""
    BoxGeometry(; width=1, height=1, depth=1, width_segments=1, height_segments=1,
                depth_segments=1)

Axis-aligned box centred on the origin (three.js `BoxGeometry`). Each side is a
separate grid of vertices with flat normals, built in three.js's order (+x,
-x, +y, -y, +z, -z) with its vertex layout, UVs and triangles, so indices and
raycast `face_index` values match three.js. three.js's per-side draw groups are
not added.
"""
function BoxGeometry(; width=1.0, height=1.0, depth=1.0,
                     width_segments=1, height_segments=1, depth_segments=1)
    params = (; width, height, depth, width_segments, height_segments, depth_segments)
    width = _geometry_finite_float(width, "BoxGeometry width")
    height = _geometry_finite_float(height, "BoxGeometry height")
    depth = _geometry_finite_float(depth, "BoxGeometry depth")
    ws = _geometry_segment_count("width_segments", width_segments)
    hs = _geometry_segment_count("height_segments", height_segments)
    ds = _geometry_segment_count("depth_segments", depth_segments)

    # Vertices are duplicated per face so each face keeps flat normals and UVs.
    n_verts = 2 * ((ws + 1) * (hs + 1) +
                   (ws + 1) * (ds + 1) +
                   (ds + 1) * (hs + 1))
    n_faces = 4 * (ws * hs + ws * ds + ds * hs)
    position_len, uv_len, index_len =
        _geometry_mesh_buffer_lengths(n_verts, n_faces, "BoxGeometry")
    positions = Vector{Float64}(undef, position_len)
    normals_arr = Vector{Float64}(undef, position_len)
    uvs_arr = Vector{Float64}(undef, uv_len)
    indices = Vector{Int}(undef, index_len)

    vi = 0
    out = 1
    # BoxGeometry.js:63-68: px, nx, py, ny, pz, nz.
    for (u, v, w, udir, vdir, sw, sh, sd, gx, gy) in (
            (3, 2, 1, -1.0, -1.0, depth, height, width, ds, hs),
            (3, 2, 1, 1.0, -1.0, depth, height, -width, ds, hs),
            (1, 3, 2, 1.0, 1.0, width, depth, height, ws, ds),
            (1, 3, 2, 1.0, -1.0, width, depth, -height, ws, ds),
            (1, 2, 3, 1.0, -1.0, width, height, depth, ws, hs),
            (1, 2, 3, -1.0, -1.0, width, height, -depth, ws, hs))
        vi, out = _box_build_plane!(positions, normals_arr, uvs_arr, indices, vi, out,
                                    u, v, w, udir, vdir, sw, sh, sd, gx, gy)
    end

    geo = BufferGeometry(positions, normals_arr, uvs_arr, indices, n_verts, n_faces)
    _with_parameters(geo, params)
end

# Coerce a segment-count keyword to an Int >= lo, finite-safe. A non-finite
# (NaN/Inf) or absurdly large value would throw InexactError in Int(floor(...));
# clamp into the generator subdivision range first and map non-finite to the
# minimum.
function _clamp_seg(s::Real, lo::Int, label::String)
    s isa Bool && throw(ArgumentError("$label must be numeric"))
    sf = try
        Float64(s)
    catch
        throw(ArgumentError("$label must be numeric"))
    end
    return isfinite(sf) ?
           Int(floor(clamp(sf, Float64(lo),
                           Float64(_GEOMETRY_MAX_SUBDIVISIONS)))) : lo
end
_clamp_seg(s, lo::Int, label::String) = throw(ArgumentError("$label must be numeric"))
@inline _clamp_seg(s, lo::Int) = _clamp_seg(s, lo, "segment count")

# ========================== Sphere Geometry ==========================

function SphereGeometry(; radius=1.0, width_segments=32, height_segments=16,
                        phi_start=0.0, phi_length=2π, theta_start=0.0, theta_length=π)
    params = (; radius, width_segments, height_segments, phi_start, phi_length, theta_start,
                theta_length)
    radius = _geometry_finite_float(radius, "SphereGeometry radius")
    phi_start = _geometry_finite_float(phi_start, "SphereGeometry phi_start")
    phi_length = _geometry_finite_float(phi_length, "SphereGeometry phi_length")
    theta_start = _geometry_finite_float(theta_start, "SphereGeometry theta_start")
    theta_length = _geometry_finite_float(theta_length, "SphereGeometry theta_length")
    theta_end = min(theta_start + theta_length, Float64(π))
    # three.js only collapses (skips) the pole triangles of a sweep reaching a pole.
    top_pole = theta_start <= 0
    bottom_pole = theta_end == Float64(π)
    # Clamp to a valid minimum (matching three.js), else degenerate counts produce
    # an empty/NaN sphere from a plausible call.
    width_segments = _clamp_seg(width_segments, 3, "SphereGeometry width_segments")
    height_segments = _clamp_seg(height_segments, 2, "SphereGeometry height_segments")
    n_verts = (height_segments + 1) * (width_segments + 1)
    n_faces = 2 * width_segments * height_segments -
              ((top_pole ? 1 : 0) + (bottom_pole ? 1 : 0)) * width_segments
    position_len, uv_len, index_len =
        _geometry_mesh_buffer_lengths(n_verts, n_faces, "SphereGeometry")
    positions = Vector{Float64}(undef, position_len)
    normals_arr = Vector{Float64}(undef, position_len)
    uvs_arr = Vector{Float64}(undef, uv_len)
    indices = Vector{Int}(undef, index_len)

    for j in 0:height_segments
        v = j / height_segments
        θ = theta_start + v * theta_length
        # SphereGeometry.js:81-82 places each ring at y = radius * cos(theta)
        # with ringRadius = sqrt(radius^2 - y^2), which is never negative:
        # sweeps outside [0, pi] fold back onto the sphere and a negative
        # radius mirrors only y. The same operations make a pole ring exactly
        # zero, so pole vertices coincide as in three.js. A radius whose square
        # overflows or leaves the normal range (three.js gets NaN, or a sphere
        # collapsed onto the y axis) uses the equivalent |radius| * |sin(theta)|.
        cosθ = cos(θ)
        y = radius * cosθ
        radius_sq = radius * radius
        ring_radius = isfinite(radius_sq) && radius_sq >= floatmin(Float64) ?
                      sqrt(radius_sq - y * y) : abs(radius) * abs(sin(θ))
        # three.js centers each pole vertex's u between its ring neighbours.
        u_offset = j == 0 && theta_start == 0 ? 0.5 / width_segments :
                   j == height_segments && bottom_pole ? -0.5 / width_segments : 0.0
        for i in 0:width_segments
            u = i / width_segments
            ϕ = phi_start + u * phi_length
            sinϕ = sin(ϕ)
            cosϕ = cos(ϕ)

            x = -ring_radius * cosϕ
            z = ring_radius * sinϕ

            # SphereGeometry.js:113 normalizes the vertex (Vector3.normalize
            # multiplies by 1 / length); a zero radius leaves zero normals.
            length_sq = x * x + y * y + z * z
            nl = isfinite(length_sq) && length_sq >= floatmin(Float64) ?
                 sqrt(length_sq) : hypot(x, y, z)
            nx, ny, nz = x, y, z
            if nl > 0
                inverse = 1 / nl
                nx *= inverse; ny *= inverse; nz *= inverse
            end

            vi = j * (width_segments + 1) + i + 1
            pbase = 3vi - 2
            ubase = 2vi - 1
            positions[pbase] = x
            positions[pbase + 1] = y
            positions[pbase + 2] = z
            normals_arr[pbase] = nx
            normals_arr[pbase + 1] = ny
            normals_arr[pbase + 2] = nz
            uvs_arr[ubase] = u + u_offset
            uvs_arr[ubase + 1] = 1.0 - v
        end
    end

    out = 1
    for j in 0:height_segments-1
        for i in 0:width_segments-1
            a = j * (width_segments + 1) + i + 1
            b = a + 1
            c = a + (width_segments + 1)
            d = c + 1

            # SphereGeometry.js:134-140 names these b, a, c, d and emits
            # (a, b, d), (b, c, d).
            if j != 0 || !top_pole
                indices[out] = b
                indices[out + 1] = a
                indices[out + 2] = d
                out += 3
            end
            if j != height_segments - 1 || !bottom_pole
                indices[out] = a
                indices[out + 1] = c
                indices[out + 2] = d
                out += 3
            end
        end
    end

    geo = BufferGeometry(positions, normals_arr, uvs_arr, indices, n_verts, n_faces)
    _with_parameters(geo, params)
end

# ========================== Plane Geometry ==========================

function PlaneGeometry(; width=1.0, height=1.0, width_segments=1, height_segments=1)
    params = (; width, height, width_segments, height_segments)
    width = _geometry_finite_float(width, "PlaneGeometry width")
    height = _geometry_finite_float(height, "PlaneGeometry height")
    # Clamp segment counts (matching SphereGeometry/three.js) so a 0 cannot make
    # the per-segment step a 0/0 = NaN that silently poisons positions/UVs.
    width_segments = _clamp_seg(width_segments, 1, "PlaneGeometry width_segments")
    height_segments = _clamp_seg(height_segments, 1, "PlaneGeometry height_segments")
    n_verts = (width_segments + 1) * (height_segments + 1)
    n_faces = 2 * width_segments * height_segments
    position_len, uv_len, index_len =
        _geometry_mesh_buffer_lengths(n_verts, n_faces, "PlaneGeometry")
    positions = Vector{Float64}(undef, position_len)
    normals_arr = Vector{Float64}(undef, position_len)
    uvs_arr = Vector{Float64}(undef, uv_len)
    indices = Vector{Int}(undef, index_len)

    hw, hh = width/2, height/2
    for iy in 0:height_segments
        ty = iy / height_segments
        y = (1.0 - ty) * (-hh) + ty * hh
        for ix in 0:width_segments
            tx = ix / width_segments
            x = (1.0 - tx) * (-hw) + tx * hw
            vi = iy * (width_segments + 1) + ix + 1
            pbase = 3vi - 2
            ubase = 2vi - 1
            positions[pbase] = x
            positions[pbase + 1] = -y
            positions[pbase + 2] = 0.0
            normals_arr[pbase] = 0.0
            normals_arr[pbase + 1] = 0.0
            normals_arr[pbase + 2] = 1.0
            uvs_arr[ubase] = ix / width_segments
            uvs_arr[ubase + 1] = 1.0 - iy / height_segments
        end
    end

    # PlaneGeometry.js:85-95 splits each cell along its (ix, iy+1)-(ix+1, iy)
    # diagonal: (a, b, d), (b, c, d). The diagonal decides the surface shape
    # once vertices are displaced out of the plane (terrain, morph targets).
    out = 1
    for iy in 0:height_segments-1
        for ix in 0:width_segments-1
            a = iy * (width_segments + 1) + ix + 1
            d = a + 1
            b = a + (width_segments + 1)
            c = b + 1
            indices[out] = a
            indices[out + 1] = b
            indices[out + 2] = d
            indices[out + 3] = b
            indices[out + 4] = c
            indices[out + 5] = d
            out += 6
        end
    end

    geo = BufferGeometry(positions, normals_arr, uvs_arr, indices, n_verts, n_faces)
    _with_parameters(geo, params)
end

# ========================== Cylinder Geometry ==========================

function CylinderGeometry(; radius_top=1.0, radius_bottom=1.0, height=1.0,
                           radial_segments=32, height_segments=1, open_ended=false,
                           theta_start=0.0, theta_length=2π)
    params = (; radius_top, radius_bottom, height, radial_segments, height_segments,
                open_ended, theta_start, theta_length)
    theta_start = _geometry_finite_float(theta_start, "CylinderGeometry theta_start")
    theta_length = _geometry_finite_float(theta_length, "CylinderGeometry theta_length")
    radius_top = _geometry_finite_float(radius_top, "CylinderGeometry radius_top")
    radius_bottom = _geometry_finite_float(radius_bottom, "CylinderGeometry radius_bottom")
    height = _geometry_finite_float(height, "CylinderGeometry height")
    # CylinderGeometry.js only floors the counts, so any count >= 1 is kept;
    # clamp 0 to 1 so it cannot produce 0/0 = NaN geometry (see PlaneGeometry).
    radial_segments = _clamp_seg(radial_segments, 1, "CylinderGeometry radial_segments")
    height_segments = _clamp_seg(height_segments, 1, "CylinderGeometry height_segments")
    side_vertices = (height_segments + 1) * (radial_segments + 1)
    top_cap = !open_ended && radius_top > 0
    bottom_cap = !open_ended && radius_bottom > 0
    cap_count = (top_cap ? 1 : 0) + (bottom_cap ? 1 : 0)
    # three.js omits the side triangles that collapse onto a zero-radius pole.
    top_side = radius_top > 0
    bottom_side = radius_bottom > 0
    n_verts = side_vertices + cap_count * (radial_segments + 2)
    n_faces = 2 * radial_segments * height_segments + cap_count * radial_segments -
              ((top_side ? 0 : 1) + (bottom_side ? 0 : 1)) * radial_segments
    position_len, uv_len, index_len =
        _geometry_mesh_buffer_lengths(n_verts, n_faces, "CylinderGeometry")
    positions = Vector{Float64}(undef, position_len)
    normals_arr = Vector{Float64}(undef, position_len)
    uvs_arr = Vector{Float64}(undef, uv_len)
    indices = Vector{Int}(undef, index_len)
    vi = 0

    half_h = height / 2
    # Normalize `(1, (radius_bottom-radius_top)/height)` without first forming
    # an overflowing radius difference or quotient. Preserve the established
    # radial fallback for a zero-height, degenerate cylinder.
    side_radial, side_y = if height == 0.0
        (1.0, 0.0)
    else
        h_component, radius_component = _geometry_unit_delta2(
            0.0, radius_top, height, radius_bottom)
        height_sign = sign(height)
        (h_component * height_sign, radius_component * height_sign)
    end

    # Side
    for y_seg in 0:height_segments
        v = y_seg / height_segments
        r = _stable_lerp(radius_top, radius_bottom, v)
        y_pos = half_h - v * height

        for x_seg in 0:radial_segments
            u = x_seg / radial_segments
            θ = u * theta_length + theta_start
            sinθ = sin(θ)
            cosθ = cos(θ)

            x = r * sinθ
            z = r * cosθ

            nx = side_radial * sinθ
            ny = side_y
            nz = side_radial * cosθ
            nl = hypot(nx, ny, nz)
            nx /= nl; ny /= nl; nz /= nl

            vi += 1
            pbase = 3vi - 2
            ubase = 2vi - 1
            positions[pbase] = x
            positions[pbase + 1] = y_pos
            positions[pbase + 2] = z
            normals_arr[pbase] = nx
            normals_arr[pbase + 1] = ny
            normals_arr[pbase + 2] = nz
            uvs_arr[ubase] = u
            uvs_arr[ubase + 1] = 1.0 - v
        end
    end

    # CylinderGeometry.js:156-178 walks columns outermost and splits each
    # quad along its lower-left/upper-right diagonal: (a, b, d), (b, c, d).
    out = 1
    for x_seg in 0:radial_segments-1
        for y_seg in 0:height_segments-1
            a = y_seg * (radial_segments + 1) + x_seg + 1
            d = a + 1
            b = a + (radial_segments + 1)
            c = b + 1
            if top_side || y_seg != 0
                indices[out] = a
                indices[out + 1] = b
                indices[out + 2] = d
                out += 3
            end
            if bottom_side || y_seg != height_segments - 1
                indices[out] = b
                indices[out + 1] = c
                indices[out + 2] = d
                out += 3
            end
        end
    end

    # Caps
    if !open_ended
        for cap_index in 1:2
            cap_y = cap_index == 1 ? half_h : -half_h
            cap_r = cap_index == 1 ? radius_top : radius_bottom
            cap_ny = cap_index == 1 ? 1.0 : -1.0
            cap_r > 0 || continue   # skip degenerate zero-radius cap (e.g. cone apex)
            center_idx = vi + 1
            vi += 1
            pbase = 3vi - 2
            ubase = 2vi - 1
            positions[pbase] = 0.0
            positions[pbase + 1] = cap_y
            positions[pbase + 2] = 0.0
            normals_arr[pbase] = 0.0
            normals_arr[pbase + 1] = cap_ny
            normals_arr[pbase + 2] = 0.0
            uvs_arr[ubase] = 0.5
            uvs_arr[ubase + 1] = 0.5

            for x_seg in 0:radial_segments
                u = x_seg / radial_segments
                θ = u * theta_length + theta_start
                sinθ = sin(θ)
                cosθ = cos(θ)
                x = cap_r * sinθ
                z = cap_r * cosθ

                vi += 1
                pbase = 3vi - 2
                ubase = 2vi - 1
                positions[pbase] = x
                positions[pbase + 1] = cap_y
                positions[pbase + 2] = z
                normals_arr[pbase] = 0.0
                normals_arr[pbase + 1] = cap_ny
                normals_arr[pbase + 2] = 0.0
                uvs_arr[ubase] = cosθ * 0.5 + 0.5
                uvs_arr[ubase + 1] = sinθ * 0.5 * cap_ny + 0.5
            end

            # CylinderGeometry.js:272-287: (i, i + 1, c) on top, (i + 1, i, c)
            # on the bottom, with this generator's single shared center c.
            for x_seg in 0:radial_segments-1
                curr = center_idx + 1 + x_seg
                next_v = curr + 1
                if cap_ny > 0
                    indices[out] = curr
                    indices[out + 1] = next_v
                else
                    indices[out] = next_v
                    indices[out + 1] = curr
                end
                indices[out + 2] = center_idx
                out += 3
            end
        end
    end

    geo = BufferGeometry(positions, normals_arr, uvs_arr, indices, vi, n_faces)
    _with_parameters(geo, params)
end

# ========================== Cone Geometry ==========================

function ConeGeometry(; radius=1.0, height=1.0, radial_segments=32, height_segments=1,
                       open_ended=false, theta_start=0.0, theta_length=2π)
    params = (; radius, height, radial_segments, height_segments, open_ended, theta_start,
                theta_length)
    radius = _geometry_finite_float(radius, "ConeGeometry radius")
    height = _geometry_finite_float(height, "ConeGeometry height")
    geo = CylinderGeometry(; radius_top=0.0, radius_bottom=radius, height=height,
                           radial_segments=radial_segments, height_segments=height_segments,
                           open_ended=open_ended, theta_start=theta_start,
                           theta_length=theta_length)
    _with_parameters(geo, params)
end

# ========================== Torus Geometry ==========================

function TorusGeometry(; radius=1.0, tube=0.4, radial_segments=12, tubular_segments=48,
                       arc=2π, theta_start=0.0, theta_length=2π)
    params = (; radius, tube, radial_segments, tubular_segments, arc, theta_start,
                theta_length)
    radius = _geometry_finite_float(radius, "TorusGeometry radius")
    tube = _geometry_finite_float(tube, "TorusGeometry tube")
    arc = _geometry_finite_float(arc, "TorusGeometry arc")
    theta_start = _geometry_finite_float(theta_start, "TorusGeometry theta_start")
    theta_length = _geometry_finite_float(theta_length, "TorusGeometry theta_length")
    _geometry_check_abs_sum(radius, tube, "TorusGeometry")
    # TorusGeometry.js only floors the counts, so any count >= 1 is kept;
    # clamp 0 to 1 so it cannot produce 0/0 = NaN geometry (see PlaneGeometry).
    radial_segments = _clamp_seg(radial_segments, 1, "TorusGeometry radial_segments")
    tubular_segments = _clamp_seg(tubular_segments, 1, "TorusGeometry tubular_segments")
    n_verts = (radial_segments + 1) * (tubular_segments + 1)
    n_faces = 2 * radial_segments * tubular_segments
    position_len, uv_len, index_len =
        _geometry_mesh_buffer_lengths(n_verts, n_faces, "TorusGeometry")
    positions = Vector{Float64}(undef, position_len)
    normals_arr = Vector{Float64}(undef, position_len)
    uvs_arr = Vector{Float64}(undef, uv_len)
    indices = Vector{Int}(undef, index_len)
    tube_direction = sign(tube)

    for j in 0:radial_segments
        vj = j / radial_segments
        v = theta_start + vj * theta_length
        cosv = cos(v)
        sinv = sin(v)
        r_tube = radius + tube * cosv
        for i in 0:tubular_segments
            ui = i / tubular_segments
            u = ui * arc
            cosu = cos(u)
            sinu = sin(u)
            vi = j * (tubular_segments + 1) + i + 1
            pbase = 3vi - 2
            ubase = 2vi - 1

            x = r_tube * cosu
            y = r_tube * sinu
            z = tube * sinv

            # Recovering the normal as `position - ring_center` loses a small
            # tube completely when the major radius is very large. Its analytic
            # direction is independent of the major radius.
            nx = tube_direction * cosv * cosu
            ny = tube_direction * cosv * sinu
            nz = tube_direction * sinv
            nl = hypot(nx, ny, nz)
            if nl > 0
                nx /= nl; ny /= nl; nz /= nl
            end

            positions[pbase] = x
            positions[pbase + 1] = y
            positions[pbase + 2] = z
            normals_arr[pbase] = nx
            normals_arr[pbase + 1] = ny
            normals_arr[pbase + 2] = nz
            uvs_arr[ubase] = ui
            uvs_arr[ubase + 1] = vj
        end
    end

    out = 1
    for j in 1:radial_segments
        for i in 1:tubular_segments
            # TorusGeometry.js:113-121: (a, b, d), (b, c, d) with a/d on ring j.
            a = j * (tubular_segments + 1) + i
            b = (j - 1) * (tubular_segments + 1) + i
            c = b + 1
            d = a + 1
            indices[out] = a
            indices[out + 1] = b
            indices[out + 2] = d
            indices[out + 3] = b
            indices[out + 4] = c
            indices[out + 5] = d
            out += 6
        end
    end

    geo = BufferGeometry(positions, normals_arr, uvs_arr, indices, n_verts, n_faces)
    _with_parameters(geo, params)
end

# ========================== TorusKnot Geometry ==========================

@inline function _torus_knot_phase(frequency::Float64, parameter::Float64)
    turns = frequency * parameter
    phase = turns * (2pi)
    return isfinite(phase) ? phase : rem(turns, 1.0) * (2pi)
end

function _torus_knot_point(radius::Float64, p_val::Float64,
                           q_val::Float64, parameter::Float64)
    p_phase = _torus_knot_phase(p_val, parameter)
    q_phase = _torus_knot_phase(q_val, parameter)
    half_radius = radius * 0.5
    radial = half_radius * (2.0 + cos(q_phase))
    point = Vec3(radial * cos(p_phase), radial * sin(p_phase),
                 half_radius * sin(q_phase))
    return point, p_phase, q_phase
end

function _torus_knot_tangent(radius::Float64, p_val::Float64,
                             q_val::Float64, p_phase::Float64,
                             q_phase::Float64)
    half_radius = radius * 0.5
    radial = half_radius * (2.0 + cos(q_phase))
    radial_derivative = -half_radius * q_val * sin(q_phase)
    tangent = Vec3(
        radial_derivative * cos(p_phase) -
            radial * p_val * sin(p_phase),
        radial_derivative * sin(p_phase) +
            radial * p_val * cos(p_phase),
        half_radius * q_val * cos(q_phase),
    )
    tangent_length = norm(tangent)
    if isfinite(tangent_length) && tangent_length > 0.0
        return tangent / tangent_length
    end
    return setprecision(BigFloat, 256) do
        half = BigFloat(radius) / 2
        p = BigFloat(p_val)
        q = BigFloat(q_val)
        cp = BigFloat(cos(p_phase))
        sp = BigFloat(sin(p_phase))
        cq = BigFloat(cos(q_phase))
        sq = BigFloat(sin(q_phase))
        r = half * (2 + cq)
        dr = -half * q * sq
        dx = dr * cp - r * p * sp
        dy = dr * sp + r * p * cp
        dz = half * q * cq
        length_big = sqrt(dx * dx + dy * dy + dz * dz)
        iszero(length_big) && return Vec3(0.0, 0.0, 1.0)
        Vec3(Float64(dx / length_big), Float64(dy / length_big),
             Float64(dz / length_big))
    end
end

function _torus_knot_frame(tangent::Vec3{Float64}, center::Vec3{Float64})
    seed = normalize(center)
    binormal = cross(tangent, seed)
    if iszero(norm(binormal))
        axis = abs(tangent.z) < 0.9 ? Vec3(0.0, 0.0, 1.0) :
               Vec3(0.0, 1.0, 0.0)
        binormal = cross(tangent, axis)
    end
    binormal = normalize(binormal)
    normal = cross(binormal, tangent)
    return normal, binormal
end

@inline function _torus_knot_unit_point(p_phase::Float64, q_phase::Float64)
    radial = 0.5 * (2.0 + cos(q_phase))
    return Vec3(radial * cos(p_phase), radial * sin(p_phase), 0.5 * sin(q_phase))
end

# TorusKnotGeometry.js:87-100 builds the tube frame from a secant of the curve:
# T = P2 - P1 and N = P2 + P1 with P2 0.01 further along `u = p * phase`, then
# B = T x N and N = B x T. The frame is evaluated on the unit-radius curve
# (it only depends on the sign of `radius`) so a large radius cannot overflow
# P1 + P2. When three.js's construction is not finite or degenerates, the
# analytic tangent frame is used instead.
function _torus_knot_secant_frame(radius::Float64, p_val::Float64,
                                  q_val::Float64, p_phase::Float64,
                                  q_phase::Float64, center::Vec3{Float64})
    zero_vec = Vec3(0.0, 0.0, 0.0)
    # three.js normalizes the all-zero frame of a zero-radius knot to zeros.
    iszero(radius) && return zero_vec, zero_vec
    dq = (q_val / p_val) * 0.01
    if isfinite(dq)
        a = _torus_knot_unit_point(p_phase, q_phase)
        b = _torus_knot_unit_point(p_phase + 0.01, q_phase + dq)
        tangent = b - a
        binormal = cross(tangent, b + a)
        normal = cross(binormal, tangent)
        binormal_length = norm(binormal)
        normal_length = norm(normal)
        if binormal_length > 0.0 && normal_length > 0.0 &&
           isfinite(binormal_length) && isfinite(normal_length)
            # Negating the curve negates T and N + P but leaves B unchanged.
            normal_sign = radius > 0.0 ? 1.0 : -1.0
            return normal * (normal_sign / normal_length),
                   binormal / binormal_length
        end
    end
    tangent = _torus_knot_tangent(radius, p_val, q_val, p_phase, q_phase)
    return _torus_knot_frame(tangent, center)
end

function TorusKnotGeometry(; radius=1.0, tube=0.4, tubular_segments=64,
                            radial_segments=8, p_val=2, q_val=3)
    params = (; radius, tube, tubular_segments, radial_segments, p_val, q_val)
    radius = _geometry_finite_float(radius, "TorusKnotGeometry radius")
    tube = _geometry_finite_float(tube, "TorusKnotGeometry tube")
    abs(radius) <= (floatmax(Float64) - abs(tube)) / 1.5 ||
        throw(ArgumentError(
            "TorusKnotGeometry generated positions exceed the Float64 range"))
    p_val = _geometry_finite_float(
        _geometry_nonzero_finite_scalar(
            p_val, "TorusKnotGeometry p_val"),
        "TorusKnotGeometry p_val")
    !iszero(p_val) ||
        throw(ArgumentError(
            "TorusKnotGeometry p_val must be representable as non-zero Float64"))
    q_val = _geometry_finite_float(
        _geometry_finite_scalar(q_val, "TorusKnotGeometry q_val"),
        "TorusKnotGeometry q_val")
    # TorusKnotGeometry.js only floors the counts, so any count >= 1 is kept;
    # clamp 0 to 1 so i/tubular_segments or j/radial_segments cannot be 0/0 = NaN.
    tubular_segments = _clamp_seg(tubular_segments, 1, "TorusKnotGeometry tubular_segments")
    radial_segments = _clamp_seg(radial_segments, 1, "TorusKnotGeometry radial_segments")
    n_verts = (tubular_segments + 1) * (radial_segments + 1)
    n_faces = 2 * tubular_segments * radial_segments
    position_len, uv_len, index_len =
        _geometry_mesh_buffer_lengths(n_verts, n_faces, "TorusKnotGeometry")
    positions = Vector{Float64}(undef, position_len)
    normals_arr = Vector{Float64}(undef, position_len)
    uvs_arr = Vector{Float64}(undef, uv_len)
    indices = Vector{Int}(undef, index_len)

    for i in 0:tubular_segments
        ui = i / tubular_segments
        p1, p_phase, q_phase = _torus_knot_point(
            radius, p_val, q_val, ui)
        N_vec, B_vec = _torus_knot_secant_frame(
            radius, p_val, q_val, p_phase, q_phase, p1)

        for j in 0:radial_segments
            vj = j / radial_segments
            v = vj * 2π
            cx = -tube * cos(v)          # three.js TorusKnotGeometry.js phase
            cy = tube * sin(v)
            px = p1.x + cx * N_vec.x + cy * B_vec.x
            py = p1.y + cx * N_vec.y + cy * B_vec.y
            pz = p1.z + cx * N_vec.z + cy * B_vec.z

            # Use the already available local displacement. Subtracting it
            # back from a large knot position can erase the tube by cancellation.
            nx = cx * N_vec.x + cy * B_vec.x
            ny = cx * N_vec.y + cy * B_vec.y
            nz = cx * N_vec.z + cy * B_vec.z
            nl = hypot(nx, ny, nz)
            if nl > 0
                nx /= nl; ny /= nl; nz /= nl
            end
            isfinite(px) && isfinite(py) && isfinite(pz) ||
                throw(ArgumentError(
                    "TorusKnotGeometry generated non-finite positions"))
            isfinite(nx) && isfinite(ny) && isfinite(nz) ||
                throw(ArgumentError(
                    "TorusKnotGeometry generated non-finite normals"))

            vi = i * (radial_segments + 1) + j + 1
            pbase = 3vi - 2
            ubase = 2vi - 1
            positions[pbase] = px
            positions[pbase + 1] = py
            positions[pbase + 2] = pz
            normals_arr[pbase] = nx
            normals_arr[pbase + 1] = ny
            normals_arr[pbase + 2] = nz
            uvs_arr[ubase] = ui
            uvs_arr[ubase + 1] = vj
        end
    end

    out = 1
    for i in 1:tubular_segments
        for j in 1:radial_segments
            a = (i - 1) * (radial_segments + 1) + j
            b = i * (radial_segments + 1) + j
            c = b + 1
            d = a + 1
            indices[out] = a
            indices[out + 1] = b
            indices[out + 2] = d
            indices[out + 3] = b
            indices[out + 4] = c
            indices[out + 5] = d
            out += 6
        end
    end

    geo = BufferGeometry(positions, normals_arr, uvs_arr, indices, n_verts, n_faces)
    _with_parameters(geo, params)
end

# ========================== Ring Geometry ==========================

function RingGeometry(; inner_radius=0.5, outer_radius=1.0, theta_segments=32, phi_segments=1,
                      theta_start=0.0, theta_length=2π)
    params = (; inner_radius, outer_radius, theta_segments, phi_segments, theta_start,
                theta_length)
    inner_radius = _geometry_finite_float(inner_radius, "RingGeometry inner_radius")
    outer_radius = _geometry_finite_float(outer_radius, "RingGeometry outer_radius")
    theta_start = _geometry_finite_float(theta_start, "RingGeometry theta_start")
    theta_length = _geometry_finite_float(theta_length, "RingGeometry theta_length")
    if !iszero(outer_radius)
        isfinite(inner_radius / outer_radius) ||
            throw(ArgumentError(
                "RingGeometry radii produce unrepresentable UV coordinates"))
    end
    # Clamp segment counts so a 0 cannot produce NaN geometry (see PlaneGeometry).
    theta_segments = _clamp_seg(theta_segments, 3, "RingGeometry theta_segments")
    phi_segments = _clamp_seg(phi_segments, 1, "RingGeometry phi_segments")
    n_verts = (phi_segments + 1) * (theta_segments + 1)
    n_faces = 2 * theta_segments * phi_segments
    position_len, uv_len, index_len =
        _geometry_mesh_buffer_lengths(n_verts, n_faces, "RingGeometry")
    positions = Vector{Float64}(undef, position_len)
    normals_arr = Vector{Float64}(undef, position_len)
    uvs_arr = Vector{Float64}(undef, uv_len)
    indices = Vector{Int}(undef, index_len)
    uvd = outer_radius == 0 ? 1.0 : outer_radius

    for j in 0:phi_segments
        v = j / phi_segments
        r = (1.0 - v) * inner_radius + v * outer_radius
        for i in 0:theta_segments
            u = i / theta_segments
            θ = theta_start + u * theta_length
            x = r * cos(θ)
            y = r * sin(θ)
            vi = j * (theta_segments + 1) + i + 1
            pbase = 3vi - 2
            ubase = 2vi - 1
            positions[pbase] = x
            positions[pbase + 1] = y
            positions[pbase + 2] = 0.0
            normals_arr[pbase] = 0.0
            normals_arr[pbase + 1] = 0.0
            normals_arr[pbase + 2] = 1.0
            # outer_radius==0 is a degenerate ring (x=y=0); avoid 0/0=NaN UVs.
            uvs_arr[ubase] = (x / uvd + 1) / 2
            uvs_arr[ubase + 1] = (y / uvd + 1) / 2
        end
    end

    # RingGeometry.js:108-124: (a, b, d), (b, c, d) with b/c on the next ring.
    out = 1
    for j in 0:phi_segments-1
        for i in 0:theta_segments-1
            a = j * (theta_segments + 1) + i + 1
            d = a + 1
            b = a + (theta_segments + 1)
            c = b + 1
            indices[out] = a
            indices[out + 1] = b
            indices[out + 2] = d
            indices[out + 3] = b
            indices[out + 4] = c
            indices[out + 5] = d
            out += 6
        end
    end

    geo = BufferGeometry(positions, normals_arr, uvs_arr, indices, n_verts, n_faces)
    _with_parameters(geo, params)
end

# ========================== Circle Geometry ==========================

function CircleGeometry(; radius=1.0, segments=32, theta_start=0.0, theta_length=2π)
    params = (; radius, segments, theta_start, theta_length)
    radius = _geometry_finite_float(radius, "CircleGeometry radius")
    theta_start = _geometry_finite_float(theta_start, "CircleGeometry theta_start")
    theta_length = _geometry_finite_float(theta_length, "CircleGeometry theta_length")
    # Clamp segments so a 0 cannot make the angular step a 0/0 = NaN (see PlaneGeometry).
    segments = _clamp_seg(segments, 3, "CircleGeometry segments")
    n_verts = segments + 2
    n_faces = segments
    position_len, uv_len, index_len =
        _geometry_mesh_buffer_lengths(n_verts, n_faces, "CircleGeometry")
    positions = Vector{Float64}(undef, position_len)
    normals_arr = Vector{Float64}(undef, position_len)
    uvs_arr = Vector{Float64}(undef, uv_len)
    indices = Vector{Int}(undef, index_len)
    positions[1] = 0.0
    positions[2] = 0.0
    positions[3] = 0.0
    normals_arr[1] = 0.0
    normals_arr[2] = 0.0
    normals_arr[3] = 1.0
    uvs_arr[1] = 0.5
    uvs_arr[2] = 0.5

    for i in 0:segments
        θ = theta_start + i / segments * theta_length
        cosθ = cos(θ)
        sinθ = sin(θ)
        vi = i + 2
        pbase = 3vi - 2
        ubase = 2vi - 1
        positions[pbase] = radius * cosθ
        positions[pbase + 1] = radius * sinθ
        positions[pbase + 2] = 0.0
        normals_arr[pbase] = 0.0
        normals_arr[pbase + 1] = 0.0
        normals_arr[pbase + 2] = 1.0
        uvs_arr[ubase] = cosθ * 0.5 + 0.5
        uvs_arr[ubase + 1] = sinθ * 0.5 + 0.5
    end

    out = 1
    for i in 1:segments
        # CircleGeometry.js:101-103: (i, i + 1, 0) in zero-based indices.
        indices[out] = i + 1
        indices[out + 1] = i + 2
        indices[out + 2] = 1
        out += 3
    end

    geo = BufferGeometry(positions, normals_arr, uvs_arr, indices, n_verts, n_faces)
    _with_parameters(geo, params)
end

# ========================== Icosahedron Geometry ==========================

const _ICOSAHEDRON_T = (1 + sqrt(5.0)) / 2

const _ICOSAHEDRON_BASE_VERTS = Vec3{Float64}[
    Vec3(-1.0,  _ICOSAHEDRON_T,  0.0),
    Vec3( 1.0,  _ICOSAHEDRON_T,  0.0),
    Vec3(-1.0, -_ICOSAHEDRON_T,  0.0),
    Vec3( 1.0, -_ICOSAHEDRON_T,  0.0),
    Vec3( 0.0, -1.0,  _ICOSAHEDRON_T),
    Vec3( 0.0,  1.0,  _ICOSAHEDRON_T),
    Vec3( 0.0, -1.0, -_ICOSAHEDRON_T),
    Vec3( 0.0,  1.0, -_ICOSAHEDRON_T),
    Vec3( _ICOSAHEDRON_T,  0.0, -1.0),
    Vec3( _ICOSAHEDRON_T,  0.0,  1.0),
    Vec3(-_ICOSAHEDRON_T,  0.0, -1.0),
    Vec3(-_ICOSAHEDRON_T,  0.0,  1.0),
]

# IcosahedronGeometry.js:34-39, one-based, in three.js's corner order.
const _ICOSAHEDRON_BASE_FACES = NTuple{3,Int}[
    (1,12,6), (1,6,2), (1,2,8), (1,8,11), (1,11,12),
    (2,6,10), (6,12,5), (12,11,3), (11,8,7), (8,2,9),
    (4,10,5), (4,5,3), (4,3,7), (4,7,9), (4,9,10),
    (5,10,6), (3,5,12), (7,3,11), (9,7,8), (10,9,2),
]

function IcosahedronGeometry(; radius=1.0, detail=0)
    params = (; radius, detail)
    radius = _geometry_finite_float(radius, "IcosahedronGeometry radius")
    detail = _geometry_nonnegative_int(detail, "IcosahedronGeometry detail")
    _with_parameters(PolyhedronGeometry(_ICOSAHEDRON_BASE_VERTS, _ICOSAHEDRON_BASE_FACES;
                                        radius=radius, detail=detail), params)
end

# ========================== Utility ==========================

function count_triangles(g::BufferGeometry)
    g.n_faces
end

"""
    merge_geometries(geos; with_groups=true)

Merge multiple `BufferGeometry` objects into one (for batching). The merged
positions, normals, UVs, indices, and carried-over named attributes contain each
input's logical `n_vertices`/`n_faces` payload; surplus backing-array elements
are ignored. Normals are retained only when every nonempty input supplies a
complete logical normal buffer; otherwise the merged normals are left empty for
downstream recomputation. UVs follow the same all-or-empty rule. When
`with_groups=true` (default), a draw group is appended per input geometry
recording which faces came from which sub-mesh:
`(start, count, material_index)` with 1-based `start`, `count` equal to that
input's face count, and `material_index` equal to its 0-based position in `geos`.
Inputs that contribute no faces are skipped so empty groups are not emitted.
"""
function merge_geometries(geos::Vector{BufferGeometry}; with_groups::Bool=true)
    n_positions = 0
    n_normals = 0
    n_uvs = 0
    n_indices = 0
    total_verts = 0
    total_faces = 0
    merge_normals = true
    merge_uvs = true
    for g in geos
        _validate_triangle_geometry_indices(g, "merge_geometries")
        position_length = _geometry_checked_mul(
            g.n_vertices, 3, "merge_geometries positions length")
        merge_normals &= g.n_vertices == 0 ||
                         length(g.normals) >= position_length
        uv_length = _geometry_checked_mul(
            g.n_vertices, 2, "merge_geometries UV length")
        merge_uvs &= g.n_vertices == 0 || length(g.uvs) >= uv_length
        index_length = _geometry_checked_mul(
            g.n_faces, 3, "merge_geometries indices length")
        n_positions = _geometry_checked_add(
            n_positions, position_length, "merge_geometries positions length")
        n_indices = _geometry_checked_add(
            n_indices, index_length, "merge_geometries indices length")
        total_verts = _geometry_checked_add(
            total_verts, g.n_vertices, "merge_geometries vertex count")
        total_faces = _geometry_checked_add(
            total_faces, g.n_faces, "merge_geometries face count")
    end
    n_normals = merge_normals ? n_positions : 0
    n_uvs = merge_uvs ? _geometry_checked_mul(
        total_verts, 2, "merge_geometries UV length") : 0
    positions = Vector{Float64}(undef, n_positions)
    normals_arr = Vector{Float64}(undef, n_normals)
    uvs_arr = Vector{Float64}(undef, n_uvs)
    indices = Vector{Int}(undef, n_indices)
    offset = 0
    face_offset = 0
    groups = NTuple{3,Int}[]
    with_groups && sizehint!(groups, length(geos))
    pout = 1
    nout = 1
    uout = 1
    iout = 1

    for (mat_idx, g) in enumerate(geos)
        position_length = 3 * g.n_vertices
        normal_length = merge_normals ? position_length : 0
        uv_length = merge_uvs ? 2 * g.n_vertices : 0
        index_length = 3 * g.n_faces
        copyto!(positions, pout, g.positions, 1, position_length)
        if merge_normals
            copyto!(normals_arr, nout, g.normals, 1, normal_length)
        end
        if merge_uvs
            copyto!(uvs_arr, uout, g.uvs, 1, uv_length)
        end
        @inbounds for slot in 1:index_length
            indices[iout] = g.indices[slot] + offset
            iout += 1
        end
        if with_groups && g.n_faces > 0
            # mat_idx is 1-based; material_index is 0-based (three.js convention).
            push!(groups, (face_offset + 1, g.n_faces, mat_idx - 1))
        end
        pout += position_length
        nout += normal_length
        uout += uv_length
        offset += g.n_vertices
        face_offset += g.n_faces
    end

    merged_groups = with_groups ? groups : NTuple{3,Int}[]
    merged = BufferGeometry(positions, normals_arr, uvs_arr, indices,
                            total_verts, total_faces,
                            Dict{Symbol, BufferAttribute}(), merged_groups)

    # Carry over named attributes present on every input with matching item_size.
    if !isempty(geos)
        for (name, attr) in geos[1].attributes
            keep = all(g -> has_attribute(g, name) &&
                            get_attribute(g, name).item_size == attr.item_size &&
                            length(get_attribute(g, name).data) >=
                                _geometry_checked_mul(
                                    g.n_vertices, attr.item_size,
                                    "merge_geometries attribute length"), geos)
            keep || continue
            data_length = 0
            for g in geos
                logical_length = _geometry_checked_mul(
                    g.n_vertices, attr.item_size,
                    "merge_geometries attribute length")
                data_length = _geometry_checked_add(
                    data_length, logical_length,
                    "merge_geometries attribute length")
            end
            data_type = eltype(attr.data)
            for g in geos
                data_type = promote_type(
                    data_type,
                    eltype(get_attribute(g, name).data))
            end
            data = Vector{data_type}(undef, data_length)
            out = 1
            for g in geos
                src = get_attribute(g, name).data
                logical_length = g.n_vertices * attr.item_size
                copyto!(data, out, src, 1, logical_length)
                out += logical_length
            end
            set_attribute!(merged, name, data, attr.item_size)
        end
    end

    return merged
end

@inline _merge_vertices_hash(value::Float64, multiplier::Float64, additive::Float64) =
    trunc(value * multiplier + additive) + 0.0

# The distinct quantized vertex keys of `merge_vertices` with an
# open-addressing index over them. Keys compare like `Dict{Vector{Float64},Int}`
# keys (`isequal` on every component) and get ids in order of first appearance.
# They are stored back to back in fixed-size blocks, so there is neither one
# heap array per distinct vertex nor a copy of all keys when the store grows.
const _MERGE_KEY_BLOCK_BITS = 10     # 1024 keys per block
const _MERGE_KEY_BLOCK_ROWS = 1 << _MERGE_KEY_BLOCK_BITS

mutable struct _MergeVertexKeys
    const key_length::Int
    const max_keys::Int                     # no more keys than vertices
    const blocks::Vector{Vector{Float64}}   # block -> its keys, back to back
    const hashes::Vector{UInt}              # key id -> hash of the key
    slots::Vector{Int}                      # open-addressing table of key ids, 0 = free
end

_MergeVertexKeys(key_length::Int, max_keys::Int) =
    _MergeVertexKeys(key_length, max_keys, Vector{Float64}[], UInt[], zeros(Int, 64))

# Equal for keys that are `isequal`: every NaN hashes alike, and the quantized
# components are never -0.0 (`_merge_vertices_hash` adds +0.0).
@inline function _merge_vertex_key_hash(key::Vector{Float64})
    h = 0x9e3779b97f4a7c15
    @inbounds for value in key
        bits = isnan(value) ? 0x7ff8000000000000 : reinterpret(UInt64, value)
        h = (h ⊻ bits) * 0x9e3779b97f4a7c15
        h ⊻= h >> 29
    end
    return h % UInt
end

function _merge_vertex_keys_grow!(table::_MergeVertexKeys)
    slots = zeros(Int, 2 * length(table.slots))
    mask = length(slots) - 1
    @inbounds for (id, h) in enumerate(table.hashes)
        slot = (h % Int) & mask
        while slots[slot + 1] != 0
            slot = (slot + 1) & mask
        end
        slots[slot + 1] = id
    end
    table.slots = slots
    return table
end

# Id of `key`, adding it as the next key when it is new.
function _merge_vertex_key_id!(table::_MergeVertexKeys, key::Vector{Float64})
    h = _merge_vertex_key_hash(key)
    key_length = table.key_length
    blocks = table.blocks
    slots = table.slots
    mask = length(slots) - 1
    slot = (h % Int) & mask
    @inbounds while true
        id = slots[slot + 1]
        id == 0 && break
        if table.hashes[id] == h
            block = blocks[((id - 1) >> _MERGE_KEY_BLOCK_BITS) + 1]
            base = ((id - 1) & (_MERGE_KEY_BLOCK_ROWS - 1)) * key_length
            same = true
            for c in 1:key_length
                isequal(block[base + c], key[c]) || (same = false; break)
            end
            same && return id
        end
        slot = (slot + 1) & mask
    end
    push!(table.hashes, h)
    id = length(table.hashes)
    row = (id - 1) & (_MERGE_KEY_BLOCK_ROWS - 1)
    if row == 0
        # A block holds the keys still possible, up to the block size.
        rows = min(_MERGE_KEY_BLOCK_ROWS, table.max_keys - id + 1)
        push!(blocks, Vector{Float64}(undef, rows * key_length))
    end
    copyto!(blocks[end], row * key_length + 1, key, 1, key_length)
    @inbounds slots[slot + 1] = id
    # Keep the table at most half full.
    2 * id > length(slots) && _merge_vertex_keys_grow!(table)
    return id
end

function _merge_vertices_attribute_data(data::AbstractVector, item_size::Int,
                                        n_vertices::Int, label)
    length(data) >= n_vertices * item_size ||
        throw(ArgumentError("merge_vertices $label must cover n_vertices"))
    return data
end

"""
    merge_vertices(geo; tolerance=1e-4)

Return a new indexed geometry in which vertices whose positions, normals, UVs,
and named attributes all agree within `tolerance` share one index (three.js
`BufferGeometryUtils.mergeVertices`). Morph-target attributes are carried along
from the first merged vertex but do not participate in the comparison. Faces,
draw groups, and the draw range are preserved; normals and UVs are kept only
when they cover every vertex.
"""
function merge_vertices(geo::BufferGeometry; tolerance::Real=1e-4)
    _validate_geometry_vertices(geo, "merge_vertices")
    _validate_geometry_index_values(geo, "merge_vertices", "indices")
    tol = _geometry_finite_float(tolerance, "merge_vertices tolerance")
    tol = max(tol, eps(Float64))
    n = geo.n_vertices
    use_normals = !isempty(geo.normals)
    use_uvs = !isempty(geo.uvs)
    use_normals && _merge_vertices_attribute_data(geo.normals, 3, n, "normals")
    use_uvs && _merge_vertices_attribute_data(geo.uvs, 2, n, "uvs")
    names = sort!(collect(keys(geo.attributes)))
    # The compared attributes as concretely typed columns, so the per-vertex
    # loop below does not dispatch on each attribute's element type.
    hashed_data = Vector{Float64}[]
    hashed_sizes = Int[]
    for name in names
        attr = geo.attributes[name]
        _merge_vertices_attribute_data(attr.data, attr.item_size, n, "attribute $name")
        startswith(String(name), "morph") && continue
        push!(hashed_data, attr.data isa Vector{Float64} ? attr.data : Float64.(attr.data))
        push!(hashed_sizes, attr.item_size)
    end

    half_tolerance = tol * 0.5
    multiplier = 10.0^log10(1 / tol)
    additive = half_tolerance * multiplier
    key_length = 3 + (use_normals ? 3 : 0) + (use_uvs ? 2 : 0) + sum(hashed_sizes; init=0)
    key = Vector{Float64}(undef, key_length)
    table = _MergeVertexKeys(key_length, n)
    positions, normals, uvs, indices = geo.positions, geo.normals, geo.uvs, geo.indices
    indexed = !isempty(indices)
    entries = indexed ? length(indices) : n
    sources = Int[]
    sizehint!(sources, n)
    new_indices = Vector{Int}(undef, entries)
    for entry in 1:entries
        src = indexed ? indices[entry] : entry
        k = 0
        for c in 1:3
            key[k += 1] = _merge_vertices_hash(positions[3src - 3 + c], multiplier, additive)
        end
        if use_normals
            for c in 1:3
                key[k += 1] = _merge_vertices_hash(normals[3src - 3 + c], multiplier, additive)
            end
        end
        if use_uvs
            for c in 1:2
                key[k += 1] = _merge_vertices_hash(uvs[2src - 2 + c], multiplier, additive)
            end
        end
        for (data, item_size) in zip(hashed_data, hashed_sizes)
            base = (src - 1) * item_size
            for c in 1:item_size
                key[k += 1] = _merge_vertices_hash(data[base + c], multiplier, additive)
            end
        end
        id = _merge_vertex_key_id!(table, key)
        id > length(sources) && push!(sources, src)
        new_indices[entry] = id
    end

    m = length(sources)
    gather(data, item_size) = begin
        out = similar(data, m * item_size)
        for (dst, src) in enumerate(sources)
            copyto!(out, (dst - 1) * item_size + 1, data, (src - 1) * item_size + 1, item_size)
        end
        out
    end
    attributes = Dict{Symbol,BufferAttribute}()
    for name in names
        attr = geo.attributes[name]
        attributes[name] = BufferAttribute(gather(attr.data, attr.item_size), attr.item_size)
    end
    return BufferGeometry(gather(geo.positions, 3),
                          use_normals ? gather(geo.normals, 3) : Float64[],
                          use_uvs ? gather(geo.uvs, 2) : Float64[],
                          new_indices, m, geo.n_faces, attributes,
                          copy(geo.groups), geo.draw_range)
end

# ===================== BufferGeometry utilities (three.js) =====================

function _vertex_attribute_cover(data::AbstractVector, item_size::Int, n_vertices::Int,
                                 context::String, label)
    length(data) >= _geometry_checked_mul(n_vertices, item_size, "$context $label length") ||
        throw(ArgumentError("$context $label must cover n_vertices"))
    return data
end

function _gather_vertex_data(data::AbstractVector, item_size::Int, entries::AbstractVector{Int})
    out = similar(data, length(entries) * item_size)
    @inbounds for (dst, src) in enumerate(entries)
        copyto!(out, (dst - 1) * item_size + 1, data, (src - 1) * item_size + 1, item_size)
    end
    return out
end

"""
    to_non_indexed(geometry) -> BufferGeometry

Return a copy of `geometry` in which every index entry has its own vertex
(three.js `BufferGeometry.toNonIndexed`). Positions, normals, UVs and every
named attribute (morph targets included) are gathered through the index, and
draw groups are copied; as in three.js the draw range is not. Triangle
geometry keeps one face per three consecutive vertices, with indices
`1:3n_faces`; for unindexed geometry (empty `indices`) the geometry itself is
returned, as three.js returns `this`. Line geometry with an index becomes
unindexed line geometry.

Normals, UVs and named attributes that do not cover `n_vertices` raise an
`ArgumentError`.
"""
function to_non_indexed(geo::BufferGeometry)
    _validate_triangle_geometry_indices(geo, "to_non_indexed")
    isempty(geo.indices) && return geo
    n = geo.n_vertices
    entries = geo.n_faces > 0 ? view(geo.indices, 1:3geo.n_faces) : geo.indices
    isempty(geo.normals) || _vertex_attribute_cover(geo.normals, 3, n, "to_non_indexed", "normals")
    isempty(geo.uvs) || _vertex_attribute_cover(geo.uvs, 2, n, "to_non_indexed", "uvs")
    for (name, attr) in geo.attributes
        _vertex_attribute_cover(attr.data, attr.item_size, n, "to_non_indexed", "attribute $name")
    end
    m = length(entries)
    attributes = Dict{Symbol,BufferAttribute}()
    for (name, attr) in geo.attributes
        attributes[name] = BufferAttribute(_gather_vertex_data(attr.data, attr.item_size, entries),
                                           attr.item_size)
    end
    return BufferGeometry(_gather_vertex_data(geo.positions, 3, entries),
                          isempty(geo.normals) ? Float64[] : _gather_vertex_data(geo.normals, 3, entries),
                          isempty(geo.uvs) ? Float64[] : _gather_vertex_data(geo.uvs, 2, entries),
                          geo.n_faces > 0 ? collect(1:m) : Int[], m, geo.n_faces,
                          attributes, copy(geo.groups))
end

# Vector3.normalize divides by `length() || 1`; the scaled length keeps the
# direction of normals whose squared length overflows or underflows.
@inline function _normalize_components(x::Float64, y::Float64, z::Float64)
    length_sq = x * x + y * y + z * z
    len = isfinite(length_sq) && length_sq >= floatmin(Float64) ? sqrt(length_sq) :
          hypot(x, y, z)
    iszero(len) && return x, y, z
    inverse = 1 / len
    return x * inverse, y * inverse, z * inverse
end

"""
    normalize_normals!(geometry) -> geometry

Scale every vertex normal to unit length (three.js
`BufferGeometry.normalizeNormals`); zero normals stay zero. Throws an
`ArgumentError` when the geometry has vertices but no normal for each of them.
"""
function normalize_normals!(geo::BufferGeometry)
    _validate_geometry_vertices(geo, "normalize_normals!")
    normals = geo.normals
    length(normals) >= 3geo.n_vertices ||
        throw(ArgumentError("normalize_normals! requires a normal for every vertex"))
    @inbounds for vi in 1:geo.n_vertices
        base = 3vi - 2
        normals[base], normals[base + 1], normals[base + 2] =
            _normalize_components(normals[base], normals[base + 1], normals[base + 2])
    end
    return geo
end

_point_z(p::Vec3) = p.z
_point_z(p::Vec2) = zero(p.x)

"""
    set_from_points!(geometry, points) -> geometry

Set vertex positions from a vector of `Vec3` or `Vec2` points (`z = 0`), as
three.js `BufferGeometry.setFromPoints` does. A geometry without vertices gets
one vertex per point (typically for a line, as faces and other attributes are
not created). Otherwise the first `length(points)` positions are overwritten;
more points than vertices raise an `ArgumentError` (three.js warns and drops
them). Points with non-finite coordinates raise an `ArgumentError`; the
geometry is checked before anything changes, so an error leaves it unmodified.
"""
function set_from_points!(geo::BufferGeometry, points::AbstractVector{<:Union{Vec2,Vec3}})
    _validate_geometry_vertices(geo, "set_from_points!")
    n_points = length(points)
    creates_vertices = geo.n_vertices == 0
    creates_vertices || n_points <= geo.n_vertices ||
        throw(ArgumentError("set_from_points! has $n_points points for " *
                            "$(geo.n_vertices) vertices"))
    values = Vector{Float64}(undef, _geometry_checked_mul(
        3, n_points, "set_from_points! position length"))
    for (i, p) in enumerate(points)
        base = 3i - 2
        values[base] = _geometry_finite_float(p.x, "set_from_points! point")
        values[base + 1] = _geometry_finite_float(p.y, "set_from_points! point")
        values[base + 2] = _geometry_finite_float(_point_z(p), "set_from_points! point")
    end
    if creates_vertices
        geo.positions = values
        geo.n_vertices = n_points
    else
        copyto!(geo.positions, 1, values, 1, length(values))
    end
    return geo
end

"""
    delete_attribute!(geometry, name::Symbol) -> geometry

Remove a vertex attribute (three.js `BufferGeometry.deleteAttribute`):
`:normal` empties the normals and `:uv` the UVs, and any other name removes
that named attribute. Removing an attribute that does not exist does nothing.
Positions define the vertices and cannot be deleted (`ArgumentError`).
"""
function delete_attribute!(geo::BufferGeometry, name::Symbol)
    name === :position &&
        throw(ArgumentError("delete_attribute! cannot remove the positions"))
    name === :normal && (geo.normals = Float64[])
    name === :uv && (geo.uvs = Float64[])
    delete!(geo.attributes, name)
    return geo
end

"""
    estimate_bytes_used(geometry) -> Int

Bytes held by the geometry's vertex and index arrays: positions, normals, UVs,
every named attribute and the indices (three.js
`BufferGeometryUtils.estimateBytesUsed`, which counts its typed arrays the same
way). Morph targets (the `morphPosition<k>`, `morphNormal<k>` and
`morphTangent<k>` attributes) are not counted, as three.js does not count
`geometry.morphAttributes`. Diff3D stores `Float64` coordinates and `Int`
indices, so the figure is larger than three.js's `Float32` estimate for the
same mesh.
"""
function estimate_bytes_used(geo::BufferGeometry)
    bytes = sizeof(geo.positions) + sizeof(geo.normals) + sizeof(geo.uvs) + sizeof(geo.indices)
    for (name, attr) in geo.attributes
        startswith(String(name), "morph") && continue
        bytes += sizeof(attr.data)
    end
    return bytes
end

"""
    merge_groups!(geometry) -> geometry

Reorder the faces so that draw groups with the same material index are
contiguous, then merge them (three.js `BufferGeometryUtils.mergeGroups`).
Groups are sorted by material index and then start, the faces of each group
are concatenated in that order (faces outside every group are dropped, faces in
overlapping groups repeat), and adjacent groups with the same material become
one. A geometry without groups is returned unchanged. Groups outside the faces
raise an `ArgumentError`.
"""
function merge_groups!(geo::BufferGeometry)
    _validate_triangle_geometry_indices(geo, "merge_groups!")
    isempty(geo.groups) && return geo
    ranges = _group_face_ranges(geo, "merge_groups!")
    # Array.prototype.sort is stable; sort a permutation the same way.
    order = sortperm(eachindex(geo.groups);
                     by=k -> (geo.groups[k][3], geo.groups[k][1]), alg=MergeSort)
    total = sum(k -> length(ranges[k]), order; init=0)
    indices = Vector{Int}(undef, _geometry_checked_mul(3, total, "merge_groups! index length"))
    out = 0
    for k in order, face in ranges[k]
        base = 3face - 3
        @inbounds for c in 1:3
            indices[out + c] = geo.indices[base + c]
        end
        out += 3
    end
    groups = NTuple{3,Int}[]
    start = 1
    for k in order
        _, count, material = geo.groups[k]
        if !isempty(groups) && groups[end][3] == material
            first_face, merged, _ = groups[end]
            groups[end] = (first_face, merged + count, material)
        else
            push!(groups, (start, count, material))
        end
        start += count
    end
    geo.indices = indices
    geo.n_faces = total
    geo.groups = groups
    return geo
end

"""
    to_triangles_draw_mode!(geometry, mode::Symbol) -> geometry

Convert triangle-strip or triangle-fan topology to a triangle list (three.js
`BufferGeometryUtils.toTrianglesDrawMode`). The strip or fan order is
`geometry.indices`, or the vertex order `1:n_vertices` when there are no
indices; `mode` is `:triangle_strip` or `:triangle_fan`, and `:triangles`
returns the geometry unchanged. A strip alternates the winding of odd
triangles as WebGL does, and a fan pivots on its first entry. The result has
`count - 2` faces and no draw groups. Fewer than three entries or an unknown
mode raise an `ArgumentError`.
"""
function to_triangles_draw_mode!(geo::BufferGeometry, mode::Symbol)
    mode === :triangles && return geo
    mode in (:triangle_strip, :triangle_fan) ||
        throw(ArgumentError("to_triangles_draw_mode! mode must be :triangles, " *
                            ":triangle_strip or :triangle_fan"))
    _validate_indexed_geometry(geo, "to_triangles_draw_mode!")
    source = isempty(geo.indices) ? collect(1:geo.n_vertices) : geo.indices
    count = length(source)
    count >= 3 ||
        throw(ArgumentError("to_triangles_draw_mode! needs at least three entries"))
    n_triangles = count - 2
    indices = Vector{Int}(undef, _geometry_checked_mul(3, n_triangles, "to_triangles_draw_mode! index length"))
    @inbounds for i in 1:n_triangles
        base = 3i - 2
        if mode === :triangle_fan
            indices[base], indices[base + 1], indices[base + 2] = source[1], source[i + 1], source[i + 2]
        elseif isodd(i)
            indices[base], indices[base + 1], indices[base + 2] = source[i], source[i + 1], source[i + 2]
        else
            indices[base], indices[base + 1], indices[base + 2] = source[i + 2], source[i + 1], source[i]
        end
    end
    geo.indices = indices
    geo.n_faces = n_triangles
    empty!(geo.groups)
    return geo
end

# BufferGeometryUtils.js toCreasedNormals hashes positions as
# Math.trunc(x * (1 + 1e-10) * 1e2); Math.trunc(-0.3) is -0, which compares
# equal to 0, so -0.0 folds into 0.0.
@inline _creased_hash(x::Float64) = trunc(x * ((1 + 1e-10) * 1e2)) + 0.0

"""
    to_creased_normals(geometry; crease_angle=π/3) -> BufferGeometry

Return an unindexed copy of `geometry` (see [`to_non_indexed`](@ref)) with
normals that are smooth across edges whose faces meet at less than
`crease_angle` radians and creased elsewhere (three.js
`BufferGeometryUtils.toCreasedNormals`). Corners at the same position (to two
decimal places, truncated as three.js does) share an averaging set; each
corner's normal is the normalized sum of the unit normals of the faces around
its position whose dot product with its own face normal exceeds
`cos(crease_angle)`.
"""
function to_creased_normals(geo::BufferGeometry; crease_angle::Real=π / 3)
    crease_dot = cos(_geometry_finite_float(crease_angle, "to_creased_normals crease_angle"))
    _validate_triangle_geometry_indices(geo, "to_creased_normals")
    geo.n_faces == 0 && geo.n_vertices == 0 && return BufferGeometry()
    geo.n_faces > 0 ||
        throw(ArgumentError("to_creased_normals requires triangle geometry"))
    result = to_non_indexed(geo)
    p = result.positions
    vertex_count = result.n_vertices
    face_count = vertex_count ÷ 3
    face_normals = Vector{Float64}(undef, 3face_count)
    @inbounds for f in 1:face_count
        f9 = 9f - 9
        ax, ay, az = p[f9 + 1], p[f9 + 2], p[f9 + 3]
        bx, by, bz = p[f9 + 4], p[f9 + 5], p[f9 + 6]
        cx, cy, cz = p[f9 + 7], p[f9 + 8], p[f9 + 9]
        v1x, v1y, v1z = cx - bx, cy - by, cz - bz
        v2x, v2y, v2z = ax - bx, ay - by, az - bz
        nx = v1y * v2z - v1z * v2y
        ny = v1z * v2x - v1x * v2z
        nz = v1x * v2y - v1y * v2x
        len = sqrt(nx * nx + ny * ny + nz * nz)
        inverse = 1 / (iszero(len) || isnan(len) ? 1.0 : len)
        face_normals[3f - 2] = nx * inverse
        face_normals[3f - 1] = ny * inverse
        face_normals[3f] = nz * inverse
    end
    ids = Vector{Int}(undef, vertex_count)
    lookup = Dict{NTuple{3,Float64},Int}()
    sizehint!(lookup, vertex_count)
    unique_count = 0
    @inbounds for i in 1:vertex_count
        key = (_creased_hash(p[3i - 2]), _creased_hash(p[3i - 1]), _creased_hash(p[3i]))
        # NaN !== NaN, so three.js never matches such a vertex.
        id = any(isnan, key) ? 0 : get(lookup, key, 0)
        if id == 0
            unique_count += 1
            id = unique_count
            any(isnan, key) || (lookup[key] = id)
        end
        ids[i] = id
    end
    offsets = zeros(Int, unique_count + 1)
    @inbounds for i in 1:vertex_count
        offsets[ids[i] + 1] += 1
    end
    offsets[1] = 1
    @inbounds for i in 1:unique_count
        offsets[i + 1] += offsets[i]
    end
    cursors = offsets[1:unique_count]
    bucket_faces = Vector{Int}(undef, vertex_count)
    @inbounds for f in 1:face_count, c in 0:2
        id = ids[3f - 2 + c]
        bucket_faces[cursors[id]] = f
        cursors[id] += 1
    end
    normals = Vector{Float64}(undef, 3vertex_count)
    @inbounds for f in 1:face_count
        nx, ny, nz = face_normals[3f - 2], face_normals[3f - 1], face_normals[3f]
        for c in 0:2
            i = 3f - 2 + c
            id = ids[i]
            sx = sy = sz = 0.0
            for k in offsets[id]:(offsets[id + 1] - 1)
                o = bucket_faces[k]
                ox, oy, oz = face_normals[3o - 2], face_normals[3o - 1], face_normals[3o]
                if nx * ox + ny * oy + nz * oz > crease_dot
                    sx += ox
                    sy += oy
                    sz += oz
                end
            end
            len = sqrt(sx * sx + sy * sy + sz * sz)
            inverse = 1 / (iszero(len) || isnan(len) ? 1.0 : len)
            normals[3i - 2] = sx * inverse
            normals[3i - 1] = sy * inverse
            normals[3i] = sz * inverse
        end
    end
    result.normals = normals
    return result
end
