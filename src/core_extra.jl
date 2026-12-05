# --------------------------------------------------------------------------
# three.js core data members: the BufferAttribute accessor API and typed
# attribute constructors, BufferGeometry metadata, morph-target dictionaries,
# skinning/skeleton/LOD members, curve JSON, texture metadata and animation
# JSON. Struct fields live with their types; this file holds the functions.
# --------------------------------------------------------------------------

# ============================ BufferAttribute ============================

# Storing a number into a JavaScript typed array converts it with the
# ECMAScript ToInt8/ToUint8/.../ToUint32 rules (truncate toward zero, wrap
# modulo 2^N, NaN and ±Infinity give 0) or rounds it to Float32 / to three.js's
# half float. Element types without a typed-array counterpart use Julia's
# `convert`, which raises for a value the type cannot hold.
@inline function _js_wrap_integer(::Type{T}, value) where {T<:Union{Int8,Int16,Int32,UInt8,UInt16,UInt32}}
    x = Float64(value)
    isfinite(x) || return zero(T)
    bits = 8 * sizeof(T)
    modulus = 2.0^bits
    m = mod(trunc(x), modulus)  # exact: both operands are integers below 2^53
    T <: Signed && m >= modulus / 2 && (m -= modulus)
    return T(m)
end

@inline _attribute_store(::Type{T}, value::Real) where {T<:Union{Int8,Int16,Int32,UInt8,UInt16,UInt32}} =
    _js_wrap_integer(T, value)
@inline _attribute_store(::Type{Float32}, value::Real) = Float32(value)
@inline _attribute_store(::Type{Float16}, value::Real) = reinterpret(Float16, to_half_float(value))
# Integer element types without a typed-array counterpart (Int64, UInt64, ...)
# hold only the integers in their range.
@inline function _attribute_store(::Type{T}, value::Real) where {T<:Integer}
    isinteger(value) && typemin(T) <= value <= typemax(T) || _throw_attribute_store(T, value)
    return T(value)
end
@inline _attribute_store(::Type{T}, value::Real) where {T} = convert(T, value)
@noinline _throw_attribute_store(::Type{T}, value) where {T} =
    throw(ArgumentError("attribute value $value cannot be stored as $T"))
@noinline _throw_attribute_value(value) =
    throw(ArgumentError("attribute values must be real numbers, got $(typeof(value))"))
@inline _attribute_real(value::Real) = value
@inline _attribute_real(value) = _throw_attribute_value(value)

# ECMAScript ToUint8Clamp (Uint8ClampedArray stores): NaN gives 0, values are
# clamped to [0, 255] and rounded half to even.
@inline function _js_uint8_clamp(value)
    x = Float64(_attribute_real(value))
    isnan(x) && return 0x00
    return UInt8(round(clamp(x, 0.0, 255.0), RoundNearest))
end

# Only integer codes are normalized: three.js MathUtils.denormalize/normalize
# pass Float32 values through, and the constructor rejects other types.
const _NormalizedInteger = Union{Int8,Int16,Int32,UInt8,UInt16,UInt32}
@inline _attribute_decode(a::BufferAttribute{T}, raw) where {T<:_NormalizedInteger} =
    a.normalized ? denormalize_component(raw, T) : raw
@inline _attribute_decode(::BufferAttribute, raw) = raw
@inline function _attribute_encode(a::BufferAttribute{T}, value) where {T<:_NormalizedInteger}
    x = _attribute_real(value)
    return _attribute_store(T, a.normalized ? normalize_component(x, T) : x)
end
@inline _attribute_encode(::BufferAttribute{T}, value) where {T} =
    _attribute_store(T, _attribute_real(value))

@noinline _throw_attribute_index(index, count) =
    throw(ArgumentError("attribute item index $index is outside 1:$count"))
@noinline _throw_attribute_component(component, item_size) =
    throw(ArgumentError("attribute component $component is outside 1:$item_size"))

function _attribute_offset(a::BufferAttribute, index::Integer, component::Integer)
    a.item_size >= 1 || throw(ArgumentError("attribute item_size must be positive"))
    count = attribute_count(a)
    1 <= index <= count || _throw_attribute_index(index, count)
    1 <= component <= a.item_size || _throw_attribute_component(component, a.item_size)
    return (Int(index) - 1) * a.item_size + Int(component)
end

"""
    attribute_count(attribute::BufferAttribute) -> Int

Number of items in `attribute` (three.js `BufferAttribute.count`,
`array.length / itemSize`). The data length must be a multiple of `item_size`
and `item_size` must be positive; otherwise `ArgumentError`.
"""
function attribute_count(a::BufferAttribute)
    a.item_size >= 1 || throw(ArgumentError("attribute item_size must be positive"))
    rem(length(a.data), a.item_size) == 0 ||
        throw(ArgumentError("attribute data length is not a multiple of its item_size"))
    return length(a.data) ÷ a.item_size
end

"""
    attribute_get_component(attribute, index, component)
    attribute_get_x(attribute, index), attribute_get_y(…), attribute_get_z(…), attribute_get_w(…)

Component `component` (1-based; x, y, z, w are 1-4) of item `index`
(1-based) of `attribute` (three.js `getComponent(index - 1, component - 1)`
and `getX`..`getW`). A `normalized` attribute decodes its integer code with
three.js `MathUtils.denormalize` (see [`denormalize_component`](@ref)) and
returns a `Float64`; otherwise the stored element is returned unchanged. An
index or component outside the attribute raises `ArgumentError` (three.js
reads past the item or returns `undefined` there).
"""
attribute_get_component(a::BufferAttribute, index::Integer, component::Integer) =
    _attribute_decode(a, a.data[_attribute_offset(a, index, component)])

"""
    attribute_set_component!(attribute, index, component, value) -> attribute
    attribute_set_x!(attribute, index, x), attribute_set_y!(…), attribute_set_z!(…), attribute_set_w!(…)
    attribute_set_xy!(attribute, index, x, y), attribute_set_xyz!(…), attribute_set_xyzw!(…)

Store components of item `index` (1-based) of `attribute` (three.js
`setComponent`, `setX`..`setW`, `setXY`, `setXYZ`, `setXYZW`). A `normalized`
attribute first encodes each value with three.js `MathUtils.normalize` (see
[`normalize_component`](@ref)). The value is then stored the way the matching
JavaScript typed array stores a number: integer element types truncate toward
zero and wrap modulo 2^N (NaN and ±Inf store 0), `Float32` rounds to the
nearest `Float32`, and `Float16` uses three.js `DataUtils.toHalfFloat` (see
[`to_half_float`](@ref)). Other integer element types (`Int64`, ...) take only
integers in their range, other element types use `convert`; a value that
cannot be stored, or one that is not a real number, raises `ArgumentError`.
"""
function attribute_set_component!(a::BufferAttribute, index::Integer, component::Integer, value)
    a.data[_attribute_offset(a, index, component)] = _attribute_encode(a, value)
    return a
end

for (k, getter, setter) in ((1, :attribute_get_x, :attribute_set_x!),
                            (2, :attribute_get_y, :attribute_set_y!),
                            (3, :attribute_get_z, :attribute_set_z!),
                            (4, :attribute_get_w, :attribute_set_w!))
    @eval $getter(a::BufferAttribute, index::Integer) = attribute_get_component(a, index, $k)
    @eval $setter(a::BufferAttribute, index::Integer, value) =
        attribute_set_component!(a, index, $k, value)
    @eval @doc (@doc attribute_get_component) $getter
    @eval @doc (@doc attribute_set_component!) $setter
end

function attribute_set_xy!(a::BufferAttribute, index::Integer, x, y)
    o = _attribute_offset(a, index, 2) - 2
    a.data[o + 1] = _attribute_encode(a, x)
    a.data[o + 2] = _attribute_encode(a, y)
    return a
end

function attribute_set_xyz!(a::BufferAttribute, index::Integer, x, y, z)
    o = _attribute_offset(a, index, 3) - 3
    a.data[o + 1] = _attribute_encode(a, x)
    a.data[o + 2] = _attribute_encode(a, y)
    a.data[o + 3] = _attribute_encode(a, z)
    return a
end

function attribute_set_xyzw!(a::BufferAttribute, index::Integer, x, y, z, w)
    o = _attribute_offset(a, index, 4) - 4
    a.data[o + 1] = _attribute_encode(a, x)
    a.data[o + 2] = _attribute_encode(a, y)
    a.data[o + 3] = _attribute_encode(a, z)
    a.data[o + 4] = _attribute_encode(a, w)
    return a
end
@doc (@doc attribute_set_component!) attribute_set_xy!
@doc (@doc attribute_set_component!) attribute_set_xyz!
@doc (@doc attribute_set_component!) attribute_set_xyzw!

"""
    attribute_copy_at!(dest, index1, source, index2) -> dest

Copy the stored elements of item `index2` of `source` into item `index1` of
`dest` (both 1-based; three.js `copyAt(index1 - 1, source, index2 - 1)`).
`dest.item_size` elements are copied raw, without normalizing or decoding,
and converted as the destination typed array would convert them. The source
item must hold at least `dest.item_size` elements; otherwise `ArgumentError`
(three.js reads the following item, or `undefined`, there).
"""
function attribute_copy_at!(dest::BufferAttribute{T}, index1::Integer,
                            source::BufferAttribute, index2::Integer) where {T}
    o1 = _attribute_offset(dest, index1, 1) - 1
    o2 = _attribute_offset(source, index2, 1) - 1
    o2 + dest.item_size <= length(source.data) ||
        throw(ArgumentError("attribute_copy_at!: the source item has fewer than $(dest.item_size) elements"))
    @inbounds for i in 1:dest.item_size
        dest.data[o1 + i] = _attribute_store(T, _attribute_real(source.data[o2 + i]))
    end
    return dest
end

"""
    attribute_copy_array!(attribute, array) -> attribute

Store the elements of `array` into the first `length(array)` elements of
`attribute.data`, raw (three.js `copyArray`, `TypedArray.set`): no
normalization, and the typed-array conversion described in
[`attribute_set_component!`](@ref). An array longer than the attribute's data
raises `ArgumentError` (a `RangeError` in JavaScript).
"""
function attribute_copy_array!(a::BufferAttribute{T}, array::AbstractVector) where {T}
    length(array) <= length(a.data) ||
        throw(ArgumentError("attribute_copy_array!: $(length(array)) elements do not fit an attribute of $(length(a.data))"))
    for (i, value) in enumerate(array)
        a.data[i] = _attribute_store(T, _attribute_real(value))
    end
    return a
end

function _attribute_require_item_size(a::BufferAttribute, n::Int, name::String)
    a.item_size >= n ||
        throw(ArgumentError("$name needs an attribute with at least $n components, got $(a.item_size)"))
    return attribute_count(a)
end

# Vector3.normalize divides by `length() || 1`.
@inline function _attribute_normalize3(x, y, z)
    len = sqrt(x * x + y * y + z * z)
    len = iszero(len) ? one(len) : len
    return x / len, y / len, z / len
end

"""
    attribute_apply_matrix3!(attribute, m::Mat3) -> attribute

Transform every item by `m` (three.js `applyMatrix3`): a 2-component item as
the point `(x, y, 1)` (Vector2.applyMatrix3), a 3-component item as a vector
(Vector3.applyMatrix3). Other item sizes are left unchanged, as in three.js.
Values are read and stored through the normalized accessors.
"""
function attribute_apply_matrix3!(a::BufferAttribute, m::Mat3)
    e = m.e
    if a.item_size == 2
        for i in 1:attribute_count(a)
            x, y = attribute_get_x(a, i), attribute_get_y(a, i)
            attribute_set_xy!(a, i, e[1] * x + e[4] * y + e[7], e[2] * x + e[5] * y + e[8])
        end
    elseif a.item_size == 3
        for i in 1:attribute_count(a)
            x, y, z = attribute_get_x(a, i), attribute_get_y(a, i), attribute_get_z(a, i)
            attribute_set_xyz!(a, i, e[1] * x + e[4] * y + e[7] * z,
                               e[2] * x + e[5] * y + e[8] * z,
                               e[3] * x + e[6] * y + e[9] * z)
        end
    end
    return a
end

"""
    attribute_apply_matrix4!(attribute, m::Mat4) -> attribute

Transform the first three components of every item as a point by `m`,
including the perspective divide (three.js `applyMatrix4`, Vector3.applyMatrix4).
A fourth component is left unchanged. The attribute needs at least three
components per item; otherwise `ArgumentError` (three.js reads the next
item's values for the missing ones).
"""
function attribute_apply_matrix4!(a::BufferAttribute, m::Mat4)
    e = m.e
    for i in 1:_attribute_require_item_size(a, 3, "attribute_apply_matrix4!")
        x, y, z = attribute_get_x(a, i), attribute_get_y(a, i), attribute_get_z(a, i)
        w = 1 / (e[4] * x + e[8] * y + e[12] * z + e[16])
        attribute_set_xyz!(a, i, (e[1] * x + e[5] * y + e[9] * z + e[13]) * w,
                           (e[2] * x + e[6] * y + e[10] * z + e[14]) * w,
                           (e[3] * x + e[7] * y + e[11] * z + e[15]) * w)
    end
    return a
end

"""
    attribute_apply_normal_matrix!(attribute, m::Mat3) -> attribute

Transform the first three components of every item by the normal matrix `m`
and normalize them (three.js `applyNormalMatrix`, Vector3.applyNormalMatrix;
a zero vector stays zero). Needs at least three components per item.
"""
function attribute_apply_normal_matrix!(a::BufferAttribute, m::Mat3)
    e = m.e
    for i in 1:_attribute_require_item_size(a, 3, "attribute_apply_normal_matrix!")
        x, y, z = attribute_get_x(a, i), attribute_get_y(a, i), attribute_get_z(a, i)
        attribute_set_xyz!(a, i, _attribute_normalize3(e[1] * x + e[4] * y + e[7] * z,
                                                       e[2] * x + e[5] * y + e[8] * z,
                                                       e[3] * x + e[6] * y + e[9] * z)...)
    end
    return a
end

"""
    attribute_transform_direction!(attribute, m::Mat4) -> attribute

Transform the first three components of every item as a direction by the
upper 3×3 block of `m` and normalize them (three.js `transformDirection`,
Vector3.transformDirection). Needs at least three components per item.
"""
function attribute_transform_direction!(a::BufferAttribute, m::Mat4)
    e = m.e
    for i in 1:_attribute_require_item_size(a, 3, "attribute_transform_direction!")
        x, y, z = attribute_get_x(a, i), attribute_get_y(a, i), attribute_get_z(a, i)
        attribute_set_xyz!(a, i, _attribute_normalize3(e[1] * x + e[5] * y + e[9] * z,
                                                       e[2] * x + e[6] * y + e[10] * z,
                                                       e[3] * x + e[7] * y + e[11] * z)...)
    end
    return a
end

"""
    clone(attribute::BufferAttribute) -> BufferAttribute

A new attribute with a copy of the data array, the same element type,
`item_size` and `normalized` flag (three.js `BufferAttribute.clone`).
"""
clone(a::BufferAttribute) = BufferAttribute(copy(a.data), a.item_size, a.normalized)

"""
    copy!(dest::BufferAttribute, source::BufferAttribute) -> dest

Replace the data of `dest` with a copy of the data of `source` (three.js
`BufferAttribute.copy`). `BufferAttribute` is immutable, so `dest` must
already have the element type, `item_size` and `normalized` flag of
`source`; otherwise `ArgumentError` (use [`clone`](@ref) for a new
attribute).
"""
function Base.copy!(dest::BufferAttribute{T}, source::BufferAttribute{S}) where {T,S}
    dest === source && return dest
    T === S ||
        throw(ArgumentError("copy!: attribute element types differ ($T and $S); use clone"))
    dest.item_size == source.item_size ||
        throw(ArgumentError("copy!: attribute item sizes differ ($(dest.item_size) and $(source.item_size)); use clone"))
    dest.normalized == source.normalized ||
        throw(ArgumentError("copy!: attribute normalized flags differ; use clone"))
    resize!(dest.data, length(source.data))
    copyto!(dest.data, source.data)
    return dest
end

"""
    set_attribute!(geometry, name::Symbol, attribute::BufferAttribute) -> geometry

Attach `attribute` to `geometry` under `name` (three.js `setAttribute`); the
geometry shares its data. A `normalized` attribute is decoded first: the
geometry stores a new `Float64` attribute holding the values three.js `getX`
returns (`normalized = false`), because the renderers, exporters and geometry
operations read attribute values directly. The `BufferGeometry` constructors
that take an attribute dictionary decode its normalized attributes the same
way; assigning a normalized attribute straight into `geometry.attributes`
bypasses this, and every consumer would read its raw integer codes. The item
size must be positive and divide the data length; otherwise `ArgumentError`.
"""
function set_attribute!(g::BufferGeometry, name::Symbol, a::BufferAttribute{T}) where {T}
    attribute_count(a)  # validates item_size and the data length
    g.attributes[name] = a.normalized ? _denormalized_attribute(a) : a
    return g
end

function _typed_attribute_values(::Type{T}, count::Integer) where {T}
    count >= 0 || throw(ArgumentError("attribute element count must be non-negative, got $count"))
    return zeros(T, count)
end
function _typed_attribute_values(::Type{T}, array::AbstractVector) where {T}
    out = Vector{T}(undef, length(array))
    for (i, value) in enumerate(array)
        out[i] = _attribute_store(T, _attribute_real(value))
    end
    return out
end

function _typed_attribute_values(::Type{UInt8}, array::AbstractVector, ::Val{:clamped})
    out = Vector{UInt8}(undef, length(array))
    for (i, value) in enumerate(array)
        out[i] = _js_uint8_clamp(value)
    end
    return out
end
_typed_attribute_values(::Type{UInt8}, count::Integer, ::Val{:clamped}) =
    _typed_attribute_values(UInt8, count)

for (name, T, js) in ((:Float32BufferAttribute, Float32, "Float32Array"),
                      (:Float16BufferAttribute, Float16, "Uint16Array of half floats"),
                      (:Uint32BufferAttribute, UInt32, "Uint32Array"),
                      (:Int32BufferAttribute, Int32, "Int32Array"),
                      (:Uint16BufferAttribute, UInt16, "Uint16Array"),
                      (:Int16BufferAttribute, Int16, "Int16Array"),
                      (:Uint8BufferAttribute, UInt8, "Uint8Array"),
                      (:Int8BufferAttribute, Int8, "Int8Array"))
    doc = """
        $name(array, item_size, normalized=false) -> BufferAttribute{$T}
        $name(count::Integer, item_size, normalized=false) -> BufferAttribute{$T}

    Attribute with `$T` elements (three.js `$name`, which stores a
    `$js`). Each value of `array` is converted as that typed array converts
    a number (see [`attribute_set_component!`](@ref)); an integer `count`
    gives `count` zeros.$(T === Float16 ? " `array` holds the numeric values, not half-float bit patterns as in three.js; a normalized `Float16` attribute raises `ArgumentError` (three.js decodes it with the `Uint16Array` scale)." : "")
    """
    @eval begin
        @doc $doc function $name(array::Union{Integer,AbstractVector}, item_size::Integer,
                                 normalized::Bool=false)
            return BufferAttribute(_typed_attribute_values($T, array), item_size, normalized)
        end
    end
end

"""
    Uint8ClampedBufferAttribute(array, item_size, normalized=false) -> BufferAttribute{UInt8}

Attribute with `UInt8` elements built as three.js `Uint8ClampedBufferAttribute`
builds its `Uint8ClampedArray`: each value is clamped to `[0, 255]` and
rounded half to even (NaN gives 0). Julia has no clamped element type, so
later setters store into the `UInt8` data with `Uint8Array` wrapping.
"""
function Uint8ClampedBufferAttribute(array::Union{Integer,AbstractVector}, item_size::Integer,
                                     normalized::Bool=false)
    return BufferAttribute(_typed_attribute_values(UInt8, array, Val(:clamped)), item_size, normalized)
end

# ============================ BufferGeometry ============================

"""
    geometry_uuid(geometry::BufferGeometry) -> String

The geometry's UUID (three.js `BufferGeometry.uuid`). It is generated with
[`generate_uuid`](@ref) on first use and stays the same afterwards; concurrent
first calls agree on one value. [`copy!`](@ref) keeps the destination's UUID
and [`clone`](@ref) gives a new one, as in three.js. Assign a specific UUID
with `@atomic geometry.uuid = id`.
"""
function geometry_uuid(g::BufferGeometry)
    current = @atomic g.uuid
    current === nothing || return current
    fresh = generate_uuid()
    old, ok = @atomicreplace g.uuid nothing => fresh
    return ok ? fresh : old::String
end

"""
    geometry_user_data(geometry::BufferGeometry) -> Dict{String,Any}

The geometry's user data dictionary (three.js `BufferGeometry.userData`),
created empty on first use. [`copy!`](@ref) and [`clone`](@ref) share it with
the source, as three.js `copy` assigns `userData` by reference. Replace it
with `@atomic geometry.user_data = dict`.
"""
function geometry_user_data(g::BufferGeometry)
    current = @atomic g.user_data
    current === nothing || return current
    fresh = Dict{String,Any}()
    old, ok = @atomicreplace g.user_data nothing => fresh
    return ok ? fresh : old::Dict{String,Any}
end

"""
    geometry_parameters(geometry::BufferGeometry) -> Union{NamedTuple,Nothing}

The arguments the geometry generator was called with (three.js
`parameters`), keyed by the generator's argument names and holding the values
as passed (defaults filled in), or `nothing` for a geometry not built by a
generator. For a keyword generator, `BoxGeometry(; geometry_parameters(g)...)`
rebuilds the geometry. Generators record them: `BoxGeometry`,
`CapsuleGeometry`, `CircleGeometry`, `ConeGeometry`, `CylinderGeometry`,
`DodecahedronGeometry`, `IcosahedronGeometry`, `OctahedronGeometry`,
`TetrahedronGeometry`, `PolyhedronGeometry` (`vertices`, `faces`, `radius`,
`detail`), `PlaneGeometry`, `RingGeometry`, `SphereGeometry`,
`TorusGeometry`, `TorusKnotGeometry`, `LatheGeometry` (`points`, ...),
`TubeGeometry` (`path`, ...), `ShapeGeometry` and `ExtrudeGeometry`
(`shape`, ...), `ParametricGeometry` (`func`, `slices`, `stacks`),
`RoundedBoxGeometry`, `TextGeometry` (`font`, `text`, ...),
`wireframe_geometry` and `edges_geometry` (`geometry`, ...). As in three.js, in-place operations keep the parameters,
[`clone`](@ref) and [`copy!`](@ref) copy them, and operations that return a
new geometry (`to_non_indexed`, `merge_geometries`, ...) have none.
"""
geometry_parameters(g::BufferGeometry) = g.parameters

# three.js BufferGeometry.copy (src/core/BufferGeometry.js:1357-1462) copies
# `name`, assigns `userData` by reference and keeps the destination's uuid;
# each generator's copy() copies `parameters` (e.g. BoxGeometry.js:194-200).
function _copy_geometry_metadata!(dest::BufferGeometry, source::BufferGeometry)
    dest.name = source.name
    dest.parameters = source.parameters
    @atomic dest.user_data = geometry_user_data(source)
    return dest
end

# ============================ Morph targets ============================

# Number of morph targets of one kind (`prefix` is "morphPosition",
# "morphNormal" or "morphTangent"): one more than the largest 0-based index
# among the geometry's attributes named `<prefix><index>`.
function _geometry_morph_count(g::BufferGeometry, prefix::String)
    count = 0
    for name in keys(g.attributes)
        s = String(name)
        startswith(s, prefix) || continue
        digits = SubString(s, ncodeunits(prefix) + 1)
        (!isempty(digits) && all(isdigit, digits)) || continue
        index = tryparse(Int, digits)
        index === nothing && continue
        count = max(count, index + 1)
    end
    return count
end

_morph_object(obj) =
    hasproperty(obj, :morph_target_influences) && hasproperty(obj, :morph_target_names) ||
    throw(ArgumentError("$(typeof(obj)) has no morph targets"))

"""
    morph_target_dictionary(object) -> Dict{String,Int}

Morph target name → 1-based influence index of a `Mesh`, `SkinnedMesh`,
`LineObject`, `LineSegments`, `LineLoop` or `PointsObject` (three.js
`morphTargetDictionary`, whose values are 0-based). Target `i` is keyed by
`object.morph_target_names[i]`, or by `string(i - 1)` when that name is empty
or missing, as three.js keys an unnamed target by `String(m)`; with duplicate
names the later target wins, as in three.js `updateMorphTargets`. The
dictionary covers `max(length(names), length(influences))` targets and is
built from the object's state on each call.
"""
function morph_target_dictionary(obj::AbstractObject3D)
    _morph_object(obj)
    names = getproperty(obj, :morph_target_names)
    n = max(length(names), length(getproperty(obj, :morph_target_influences)))
    dict = Dict{String,Int}()
    for i in 1:n
        name = i <= length(names) && !isempty(names[i]) ? names[i] : string(i - 1)
        dict[name] = i
    end
    return dict
end

"""
    update_morph_targets!(object) -> object

Size the morph state of `object` to its geometry (three.js
`Mesh.updateMorphTargets`, also on Line and Points): when the geometry has
morph attributes, `morph_target_influences` becomes zeros, one per target, and
`morph_target_names` is resized to the same count, keeping the existing names
and naming new targets `string(i - 1)` (three.js `name || String(m)`); both
are new vectors, as three.js assigns new arrays. The
targets are counted on the `:morphPosition<i>` attributes, or on
`:morphNormal<i>` / `:morphTangent<i>` when there are no position targets
(three.js uses the first morph attribute array of the geometry). A geometry
without morph attributes leaves the object unchanged, as in three.js.
"""
function update_morph_targets!(obj::AbstractObject3D)
    _morph_object(obj)
    geo = getproperty(obj, :geometry)
    geo isa BufferGeometry ||
        throw(ArgumentError("update_morph_targets! needs an object with a BufferGeometry"))
    count = 0
    for prefix in ("morphPosition", "morphNormal", "morphTangent")
        count = _geometry_morph_count(geo, prefix)
        count > 0 && break
    end
    count == 0 && return obj
    count <= _GEOMETRY_MAX_SUBDIVISIONS ||
        throw(ArgumentError("update_morph_targets!: $count morph targets exceed the safety limit"))
    # three.js assigns new arrays rather than editing the old ones.
    old_names = getproperty(obj, :morph_target_names)
    names = String[i <= length(old_names) ? old_names[i] : string(i - 1) for i in 1:count]
    setproperty!(obj, :morph_target_influences, zeros(count))
    setproperty!(obj, :morph_target_names, names)
    return obj
end

# ===================== SkinnedMesh / Skeleton / LOD =====================

"""
    normalize_skin_weights!(mesh::SkinnedMesh) -> mesh

Scale each vertex's four skin weights so their absolute values sum to one
(three.js `SkinnedMesh.normalizeSkinWeights`, which divides by the Manhattan
length); a vertex whose weights are all zero gets `(1, 0, 0, 0)`.
"""
function normalize_skin_weights!(sm::SkinnedMesh)
    weights = sm.skin_weights
    @inbounds for i in eachindex(weights)
        w = weights[i]
        scale = 1.0 / (abs(w[1]) + abs(w[2]) + abs(w[3]) + abs(w[4]))
        weights[i] = scale == Inf ? (1.0, 0.0, 0.0, 0.0) :
                     (w[1] * scale, w[2] * scale, w[3] * scale, w[4] * scale)
    end
    return sm
end

function _skin_vertex_check(sm::SkinnedMesh, index::Integer)
    geo = _skinned_buffer_geometry(sm)
    1 <= index <= geo.n_vertices ||
        throw(ArgumentError("apply_bone_transform: vertex $index is outside 1:$(geo.n_vertices)"))
    n_bones = _validate_skeleton(sm.skeleton, "SkinnedMesh", "skeleton bind_inverses")
    _validate_object_matrix(sm.bind_matrix, "SkinnedMesh", "bind_matrix")
    length(sm.skin_indices) >= index && length(sm.skin_weights) >= index ||
        throw(ArgumentError("apply_bone_transform: the mesh has no skin data for vertex $index"))
    bones = sm.skin_indices[index]
    weights = sm.skin_weights[index]
    for k in 1:4
        iszero(weights[k]) && continue
        1 <= bones[k] <= n_bones ||
            throw(ArgumentError("SkinnedMesh skin_indices must reference skeleton bones"))
        isfinite(weights[k]) ||
            throw(ArgumentError("SkinnedMesh skin_weights must be finite"))
    end
    return bones, weights
end

"""
    apply_bone_transform(mesh::SkinnedMesh, vertex_index, vector::Vec3) -> Vec3
    apply_bone_transform(mesh::SkinnedMesh, vertex_index, vector::Vec4) -> Vec4

Deform `vector`, given in the mesh's local space, by the bones of vertex
`vertex_index` (1-based) in their current pose (three.js
`SkinnedMesh.applyBoneTransform`): it is moved into bind space by
`bind_matrix`, transformed by each weighted bone's world matrix times its
inverse bind matrix, and brought back by the inverse bind matrix (the mesh's
inverse world matrix in `:attached` mode). A `Vec3` is a point; a `Vec4` is
transformed in homogeneous coordinates and keeps its `w`, as in three.js. The
weighted sum is divided by the vertex's total weight, as
[`apply_skinning`](@ref) does (three.js leaves it undivided; the weights of a
valid skin sum to one).
"""
function apply_bone_transform(sm::SkinnedMesh, index::Integer, v::Vec3)
    bones, weights = _skin_vertex_check(sm, index)
    mats = _skinning_matrices(sm, :local)
    return _skin_position(mats, bones, weights, convert(Vec3{Float64}, v))
end

function apply_bone_transform(sm::SkinnedMesh, index::Integer, v::Vec4)
    bones, weights = _skin_vertex_check(sm, index)
    skeleton = sm.skeleton
    base = mat4_transform_vec4(sm.bind_matrix, convert(Vec4{Float64}, v))
    x = y = z = 0.0
    total = 0.0
    for k in 1:4
        w = weights[k]
        iszero(w) && continue
        b = bones[k]
        m = compute_world_matrix(skeleton.bones[b]) * skeleton.bind_inverses[b]
        t = mat4_transform_vec4(m, base)
        x += t.x * w
        y += t.y * w
        z += t.z * w
        total += w
    end
    total == 1.0 || iszero(total) || (x /= total; y /= total; z /= total)
    return mat4_transform_vec4(_skinned_bind_matrix_inverse(sm), Vec4(x, y, z, base.w))
end

"""
    compute_bounding_box(mesh::SkinnedMesh) -> Box3

Bounds of the posed vertices of `mesh` in its local space (three.js
`SkinnedMesh.computeBoundingBox` / `computeBoundingSphere`): every vertex
with the current morph influences and bone transform applied
([`apply_skinning`](@ref)). three.js stores the result on the mesh; here it
is returned and computed from the current pose on each call.
"""
function compute_bounding_box(sm::SkinnedMesh)
    box = Box3()
    for point in apply_skinning(sm)
        box = box3_expand_by_point(box, point)
    end
    return box
end

"""
    compute_bounding_sphere(mesh::SkinnedMesh) -> BoundingSphere

Bounding sphere of the posed vertices of `mesh` in its local space (three.js
`SkinnedMesh.computeBoundingSphere`), grown point by point from an empty
sphere as three.js `Sphere.expandByPoint` does; see
[`compute_bounding_box(::SkinnedMesh)`](@ref).
"""
compute_bounding_sphere(sm::SkinnedMesh) = _skinned_bounding_sphere(sm)

"""
    skeleton_pose!(skeleton::Skeleton) -> skeleton

Return every bone to its bind pose (three.js `Skeleton.pose`): bone `i` gets
the world matrix `inv(bind_inverses[i])`, and its position, rotation and scale
are set from its local matrix, the parent's bind world inverse times its own
when the parent is a `Bone`, otherwise that world matrix itself (three.js
ignores a non-bone parent's transform here). The rotation keeps its Euler
order.
"""
function skeleton_pose!(s::Skeleton)
    n = _validate_skeleton(s, "Skeleton", "bind_inverses")
    worlds = Vector{Mat4{Float64}}(undef, n)
    for i in 1:n
        worlds[i] = mat4_inverse(s.bind_inverses[i])
    end
    for i in 1:n
        bone = s.bones[i]
        parent = get_parent(bone)
        local_matrix = if parent isa Bone
            j = findfirst(b -> b === parent, s.bones)
            parent_world = j === nothing ? compute_world_matrix(parent) : worlds[j]
            mat4_inverse(parent_world) * worlds[i]
        else
            worlds[i]
        end
        position, quaternion, scale = mat4_decompose(local_matrix)
        bone.position = position
        bone.rotation = euler_from_quaternion(quaternion, bone.rotation.order)
        bone.scale = scale
    end
    return s
end

"""
    skinned_mesh_pose!(mesh::SkinnedMesh) -> mesh

Return the mesh's bones to their bind pose (three.js `SkinnedMesh.pose`,
which calls `skeleton.pose()`); see [`skeleton_pose!`](@ref).
"""
function skinned_mesh_pose!(sm::SkinnedMesh)
    skeleton_pose!(sm.skeleton)
    return sm
end

"""
    clone(skeleton::Skeleton) -> Skeleton

A skeleton over the same bones (three.js `Skeleton.clone`,
`new Skeleton(this.bones, this.boneInverses)`): the bone vector is a copy
holding the same `Bone` objects, and the `bind_inverses` vector is shared, as
three.js shares `boneInverses`.
"""
clone(s::Skeleton) = Skeleton(copy(s.bones), s.bind_inverses)

"""
    get_bone_by_name(skeleton::Skeleton, name) -> Union{Bone,Nothing}

The first bone of `skeleton` whose name is `name`, or `nothing` (three.js
`Skeleton.getBoneByName`, which returns `undefined`).
"""
function get_bone_by_name(s::Skeleton, name::AbstractString)
    for bone in s.bones
        bone.name == name && return bone
    end
    return nothing
end

"""
    lod_remove_level!(lod::LOD, distance) -> Bool

Remove the first level whose distance equals `distance` (three.js
`LOD.removeLevel`) and return whether one was found. The level's object is
removed from the LOD's children unless another level still shows it (Diff3D
keeps every level object a child; three.js removes the child regardless).
The automatic per-camera selection restarts, as after `add_lod_level!`.
"""
function lod_remove_level!(lod::LOD, distance::Real)
    d = Float64(distance)
    index = findfirst(level -> level.distance == d, lod.levels)
    index === nothing && return false
    object = lod.levels[index].object
    deleteat!(lod.levels, index)
    if !any(level -> level.object === object, lod.levels)
        children = get_children(lod)
        child_index = findfirst(candidate -> candidate === object, children)
        if child_index !== nothing
            deleteat!(children, child_index)
            set_parent!(object, nothing)
        end
    end
    empty!(lod._camera_levels)
    lod._manual_level = 0
    return true
end

"""
    lod_current_level(lod::LOD) -> Int
    lod_current_level(lod::LOD, camera) -> Int

1-based index of the level that the last update selected (three.js
`LOD.getCurrentLevel`, which is 0-based): for `camera`, the level its last
`lod_update!(lod, camera)` (or render) chose, falling back to the last
`lod_update!(lod, distance)`; without a camera, that distance update. Before
any selection it is `1`, as three.js starts at level 0, and `0` for an LOD
without levels. When one object is registered at several levels, the first
of them is reported.
"""
lod_current_level(lod::LOD) = _lod_current_index(lod, lod._manual_level)
lod_current_level(lod::LOD, camera::AbstractCamera) =
    _lod_current_index(lod, get(lod._camera_levels, camera, lod._manual_level))

function _lod_current_index(lod::LOD, id::Int)
    isempty(lod.levels) && return 0
    id == 0 && return 1
    index = findfirst(level -> level.object.id == id, lod.levels)
    return index === nothing ? 1 : index
end

# ============================ Curves and shapes ============================

"""
    shape_uuid(shape::Shape) -> String

The shape's UUID (three.js `Shape.uuid`), generated with
[`generate_uuid`](@ref) on first use and stable afterwards (concurrent first
calls agree). [`clone`](@ref) gives a new one, [`copy!`](@ref) keeps the
destination's, and [`curve_from_json`](@ref) restores the stored one.
"""
function shape_uuid(s::Shape)
    current = @atomic s.uuid
    current === nothing || return current
    fresh = generate_uuid()
    old, ok = @atomicreplace s.uuid nothing => fresh
    return ok ? fresh : old::String
end

"""
    get_curve_lengths(path) -> Vector{Float64}

Cumulative arc lengths of the pieces of a `CurvePath`, `Path` or `Shape`
(three.js `CurvePath.getCurveLengths`): entry `i` is the length of pieces
`1:i`, each measured with `get_length`. A path without pieces gives an empty
vector.
"""
function get_curve_lengths(c::_CompositeCurve)
    lengths = Vector{Float64}(undef, length(c.curves))
    sum = 0.0
    for (i, curve) in enumerate(c.curves)
        sum += get_length(curve)
        lengths[i] = sum
    end
    return lengths
end

"""
    clone(curve::Curve) -> Curve

A curve equal to `curve` that shares no mutable state with it (three.js
`Curve.clone`, `new this.constructor().copy(this)`). Point-valued curves are
immutable values, so the copy differs only in its point vectors; a
`CurvePath`, `Path` or `Shape` gets a clone of every piece (and a `Shape` of
every hole) and keeps `auto_close` and the current point, as three.js
`CurvePath.copy`, `Path.copy` and `Shape.copy` do. A cloned `Shape` has a new
UUID.
"""
clone(c::Curve) = isbitstype(typeof(c)) ? c :
    throw(ArgumentError("clone is not defined for $(typeof(c))"))
clone(c::SplineCurve) = SplineCurve(copy(c.points))
clone(c::CatmullRomCurve) = CatmullRomCurve(copy(c.points), c.curve_type, c.closed, c.tension)
clone(c::NURBSCurve) = NURBSCurve(c.degree, copy(c.knots), copy(c.control_points))
clone(c::CurvePath{P}) where {P} = copy!(CurvePath{P}(), c)
clone(c::Path) = copy!(Path(), c)
clone(c::Shape) = copy!(Shape(), c)

"""
    copy!(dest, source) -> dest  (CurvePath, Path, Shape)

Replace the pieces of `dest` with clones of the pieces of `source` and copy
`auto_close` (three.js `CurvePath.copy`), the current point for a `Path` or
`Shape` (`Path.copy`) and clones of the holes for a `Shape` (`Shape.copy`).
`dest` keeps its UUID. The other curve types are immutable values; use
[`clone`](@ref) for them.
"""
function Base.copy!(dest::CurvePath{P}, source::CurvePath{P}) where {P}
    dest === source && return dest
    dest.curves = Curve{P}[clone(c) for c in source.curves]
    dest.auto_close = source.auto_close
    return dest
end

function Base.copy!(dest::T, source::T) where {T<:_PenPath}
    dest === source && return dest
    dest.curves = Curve{Vec2{Float64}}[clone(c) for c in source.curves]
    dest.auto_close = source.auto_close
    dest.current_point = source.current_point
    if dest isa Shape
        dest.holes = Path[clone(h) for h in source.holes]
    end
    return dest
end

# ---- JSON (Curve.toJSON / fromJSON and the subclasses' overrides) ----

# Every Diff3D curve samples arc length with 200 divisions, three.js's
# default `arcLengthDivisions`.
function _curve_json_base(type::String)
    return Dict{String,Any}(
        "metadata" => Dict{String,Any}("version" => 4.7, "type" => "Curve",
                                       "generator" => "Curve.toJSON"),
        "arcLengthDivisions" => _CURVE_ARC_LENGTH_DIVISIONS,
        "type" => type)
end

_curve_json_array(p::Vec2) = Any[p.x, p.y]
_curve_json_array(p::Vec3) = Any[p.x, p.y, p.z]
_curve_json_array(p::Vec4) = Any[p.x, p.y, p.z, p.w]

function _curve_json_points!(data, names, points)
    for (name, p) in zip(names, points)
        data[name] = _curve_json_array(p)
    end
    return data
end

"""
    curve_to_json(curve) -> Dict{String,Any}

The three.js JSON object of `curve` (three.js `Curve.toJSON` and the
overrides of each subclass): `metadata`, `arcLengthDivisions` (200) and
`type`, plus `v0`..`v3` / `v1`, `v2` point arrays for the line and Bézier
curves, `aX`, `aY`, `xRadius`, `yRadius`, `aStartAngle`, `aEndAngle`,
`aClockwise`, `aRotation` for an `EllipseCurve` (also an `ArcCurve`, which
is an `EllipseCurve` here), `points` for a `SplineCurve`, `points`,
`closed`, `curveType` and `tension` for a `CatmullRomCurve` (three.js
`CatmullRomCurve3`), `degree`, `knots`, `controlPoints`, `startKnot` and
`endKnot` for a `NURBSCurve` (whose `type` is `"Curve"`, as three.js's
NURBSCurve leaves it), `autoClose` and the `curves` for a
`CurvePath`, plus `currentPoint` for a `Path`, plus `uuid` and the `holes`
for a `Shape`. The CurveExtras curves have no JSON form that three.js can
read back, so they raise `ArgumentError`. Serialize the dictionary with any
JSON writer; read it back with [`curve_from_json`](@ref).
"""
function curve_to_json end

for (T, type, names) in ((LineCurve, "LineCurve", ("v1", "v2")),
                         (LineCurve3, "LineCurve3", ("v1", "v2")),
                         (QuadraticBezierCurve, "QuadraticBezierCurve", ("v0", "v1", "v2")),
                         (QuadraticBezierCurve3, "QuadraticBezierCurve3", ("v0", "v1", "v2")),
                         (CubicBezierCurve, "CubicBezierCurve", ("v0", "v1", "v2", "v3")),
                         (CubicBezierCurve3, "CubicBezierCurve3", ("v0", "v1", "v2", "v3")))
    fields = Tuple(Symbol(n) for n in names)
    @eval curve_to_json(c::$T) =
        _curve_json_points!(_curve_json_base($type), $names,
                            ($((:(getfield(c, $(QuoteNode(f)))) for f in fields)...),))
end

function curve_to_json(c::EllipseCurve)
    data = _curve_json_base("EllipseCurve")
    data["aX"] = c.ax
    data["aY"] = c.ay
    data["xRadius"] = c.x_radius
    data["yRadius"] = c.y_radius
    data["aStartAngle"] = c.start_angle
    data["aEndAngle"] = c.end_angle
    data["aClockwise"] = c.clockwise
    data["aRotation"] = c.rotation
    return data
end

function curve_to_json(c::SplineCurve)
    data = _curve_json_base("SplineCurve")
    data["points"] = Any[_curve_json_array(p) for p in c.points]
    return data
end

function curve_to_json(c::CatmullRomCurve)
    data = _curve_json_base("CatmullRomCurve3")
    data["points"] = Any[_curve_json_array(p) for p in c.points]
    data["closed"] = c.closed
    data["curveType"] = String(c.curve_type)
    data["tension"] = c.tension
    return data
end

# Diff3D's NURBSCurve evaluates over the whole knot vector: three.js's
# default startKnot = 0 and endKnot = knots.length - 1. three.js's
# NURBSCurve never sets `type`, so its JSON keeps Curve's "Curve".
function curve_to_json(c::NURBSCurve)
    data = _curve_json_base("Curve")
    data["degree"] = c.degree
    data["knots"] = Any[k for k in c.knots]
    data["controlPoints"] = Any[_curve_json_array(p) for p in c.control_points]
    data["startKnot"] = 0
    data["endKnot"] = length(c.knots) - 1
    return data
end

function _curve_path_json!(data, c::_CompositeCurve)
    data["autoClose"] = c.auto_close
    data["curves"] = Any[curve_to_json(piece) for piece in c.curves]
    return data
end

curve_to_json(c::CurvePath) = _curve_path_json!(_curve_json_base("CurvePath"), c)

function curve_to_json(c::Path)
    data = _curve_path_json!(_curve_json_base("Path"), c)
    data["currentPoint"] = _curve_json_array(c.current_point)
    return data
end

function curve_to_json(c::Shape)
    data = _curve_path_json!(_curve_json_base("Shape"), c)
    data["currentPoint"] = _curve_json_array(c.current_point)
    data["uuid"] = shape_uuid(c)
    data["holes"] = Any[curve_to_json(h) for h in c.holes]
    return data
end

curve_to_json(c::Curve) =
    throw(ArgumentError("curve_to_json: three.js has no JSON form for $(nameof(typeof(c)))"))

@noinline _throw_curve_json(msg) = throw(ArgumentError("curve_from_json: $msg"))

# Nesting bound for curve paths inside curve paths, so hostile JSON raises
# ArgumentError instead of overflowing the stack (three.js recurses without
# a bound and throws a RangeError).
const _CURVE_JSON_MAX_DEPTH = 256

function _curve_json_field(json::AbstractDict, key::String)
    haskey(json, key) || _throw_curve_json("missing \"$key\"")
    return json[key]
end

function _curve_json_number(json::AbstractDict, key::String)
    v = _curve_json_field(json, key)
    v isa Real && !(v isa Bool) || _throw_curve_json("\"$key\" must be a number")
    return Float64(v)
end

function _curve_json_bool(json::AbstractDict, key::String)
    v = _curve_json_field(json, key)
    v isa Bool || _throw_curve_json("\"$key\" must be a boolean")
    return v
end

function _curve_json_vec(v, n::Int, key::String)
    v isa AbstractVector && length(v) >= n ||
        _throw_curve_json("\"$key\" must be an array of $n numbers")
    for i in 1:n
        v[i] isa Real && !(v[i] isa Bool) || _throw_curve_json("\"$key\" must hold numbers")
    end
    n == 2 && return Vec2(Float64(v[1]), Float64(v[2]))
    n == 3 && return Vec3(Float64(v[1]), Float64(v[2]), Float64(v[3]))
    return Vec4(Float64(v[1]), Float64(v[2]), Float64(v[3]), Float64(v[4]))
end
_curve_json_vec(json::AbstractDict, key::String, n::Int) =
    _curve_json_vec(_curve_json_field(json, key), n, key)

function _curve_json_vecs(json::AbstractDict, key::String, n::Int)
    list = _curve_json_field(json, key)
    list isa AbstractVector || _throw_curve_json("\"$key\" must be an array")
    V = n == 2 ? Vec2{Float64} : n == 3 ? Vec3{Float64} : Vec4{Float64}
    return V[_curve_json_vec(p, n, key) for p in list]
end

"""
    curve_from_json(json::AbstractDict) -> Curve

The curve described by a three.js curve JSON object (three.js
`Curve.fromJSON` and the subclass overrides, with the class chosen by
`type`), as written by [`curve_to_json`](@ref) or three.js `toJSON`. An
`ArcCurve` becomes an `EllipseCurve`; `CatmullRomCurve3` a
`CatmullRomCurve`; a `"Curve"` (or `"NURBSCurve"`) with `degree`, `knots`
and `controlPoints` a `NURBSCurve`; a `CurvePath` is 3D when any piece is,
else 2D. A `Shape`
keeps the stored `uuid`. Diff3D curves always use 200 arc-length divisions and
a `NURBSCurve` evaluates over its whole knot vector, so another
`arcLengthDivisions`, `startKnot` or `endKnot` raises `ArgumentError`, as do
an unknown `type`, missing or malformed fields and curve paths nested more
than $(_CURVE_JSON_MAX_DEPTH) deep.
"""
curve_from_json(json::AbstractDict) = _curve_from_json(json, 0)

function _curve_from_json(json::AbstractDict, depth::Int)
    depth <= _CURVE_JSON_MAX_DEPTH ||
        _throw_curve_json("curve paths are nested more than $_CURVE_JSON_MAX_DEPTH deep")
    type = _curve_json_field(json, "type")
    type isa AbstractString || _throw_curve_json("\"type\" must be a string")
    if haskey(json, "arcLengthDivisions")
        divisions = _curve_json_number(json, "arcLengthDivisions")
        divisions == _CURVE_ARC_LENGTH_DIVISIONS ||
            _throw_curve_json("arcLengthDivisions $divisions is not supported (Diff3D curves use $_CURVE_ARC_LENGTH_DIVISIONS)")
    end
    type == "LineCurve" && return LineCurve(_curve_json_vec(json, "v1", 2), _curve_json_vec(json, "v2", 2))
    type == "LineCurve3" && return LineCurve3(_curve_json_vec(json, "v1", 3), _curve_json_vec(json, "v2", 3))
    type == "QuadraticBezierCurve" &&
        return QuadraticBezierCurve((_curve_json_vec(json, k, 2) for k in ("v0", "v1", "v2"))...)
    type == "QuadraticBezierCurve3" &&
        return QuadraticBezierCurve3((_curve_json_vec(json, k, 3) for k in ("v0", "v1", "v2"))...)
    type == "CubicBezierCurve" &&
        return CubicBezierCurve((_curve_json_vec(json, k, 2) for k in ("v0", "v1", "v2", "v3"))...)
    type == "CubicBezierCurve3" &&
        return CubicBezierCurve3((_curve_json_vec(json, k, 3) for k in ("v0", "v1", "v2", "v3"))...)
    if type == "EllipseCurve" || type == "ArcCurve"
        return EllipseCurve(_curve_json_number(json, "aX"), _curve_json_number(json, "aY"),
                            _curve_json_number(json, "xRadius"), _curve_json_number(json, "yRadius"),
                            _curve_json_number(json, "aStartAngle"), _curve_json_number(json, "aEndAngle"),
                            _curve_json_bool(json, "aClockwise"), _curve_json_number(json, "aRotation"))
    end
    type == "SplineCurve" && return SplineCurve(_curve_json_vecs(json, "points", 2))
    if type == "CatmullRomCurve3"
        curve_type = _curve_json_field(json, "curveType")
        curve_type isa AbstractString || _throw_curve_json("\"curveType\" must be a string")
        return CatmullRomCurve(_curve_json_vecs(json, "points", 3); curve_type=Symbol(curve_type),
                               closed=_curve_json_bool(json, "closed"),
                               tension=_curve_json_number(json, "tension"))
    end
    if type == "NURBSCurve" || (type == "Curve" && haskey(json, "degree"))
        degree = _curve_json_number(json, "degree")
        isinteger(degree) && 0 <= degree <= typemax(Int32) ||
            _throw_curve_json("\"degree\" must be a non-negative integer")
        knots_json = _curve_json_field(json, "knots")
        knots_json isa AbstractVector && all(k -> k isa Real && !(k isa Bool), knots_json) ||
            _throw_curve_json("\"knots\" must be an array of numbers")
        knots = Float64[k for k in knots_json]
        _curve_json_number(json, "startKnot") == 0 &&
            _curve_json_number(json, "endKnot") == length(knots) - 1 ||
            _throw_curve_json("a NURBSCurve must span its whole knot vector (startKnot 0, endKnot $(length(knots) - 1))")
        return NURBSCurve(Int(degree), knots, _curve_json_vecs(json, "controlPoints", 4))
    end
    type == "CurvePath" && return _curve_path_from_json(json, depth)
    type == "Path" && return _pen_path_from_json!(Path(), json, depth)
    if type == "Shape"
        shape = _pen_path_from_json!(Shape(), json, depth)
        id = _curve_json_field(json, "uuid")
        id isa AbstractString || _throw_curve_json("\"uuid\" must be a string")
        @atomic shape.uuid = String(id)
        holes = _curve_json_field(json, "holes")
        holes isa AbstractVector || _throw_curve_json("\"holes\" must be an array")
        for hole in holes
            hole isa AbstractDict || _throw_curve_json("each hole must be an object")
            push!(shape.holes, _pen_path_from_json!(Path(), hole, depth))
        end
        return shape
    end
    _throw_curve_json("unknown curve type $(repr(type))")
end

function _curve_json_pieces(json::AbstractDict, depth::Int)
    list = _curve_json_field(json, "curves")
    list isa AbstractVector || _throw_curve_json("\"curves\" must be an array")
    pieces = Curve[]
    for piece in list
        piece isa AbstractDict || _throw_curve_json("each curve must be an object")
        push!(pieces, _curve_from_json(piece, depth + 1))
    end
    return pieces
end

function _curve_path_from_json(json::AbstractDict, depth::Int)
    pieces = _curve_json_pieces(json, depth)
    P = any(c -> c isa Curve{Vec3{Float64}}, pieces) ? Vec3{Float64} : Vec2{Float64}
    all(c -> c isa Curve{P}, pieces) || _throw_curve_json("a CurvePath mixes 2D and 3D curves")
    return CurvePath{P}(Curve{P}[c for c in pieces]; auto_close=_curve_json_bool(json, "autoClose"))
end

function _pen_path_from_json!(path::_PenPath, json::AbstractDict, depth::Int)
    pieces = _curve_json_pieces(json, depth)
    all(c -> c isa Curve{Vec2{Float64}}, pieces) ||
        _throw_curve_json("a $(nameof(typeof(path))) holds 2D curves only")
    path.curves = Curve{Vec2{Float64}}[c for c in pieces]
    path.auto_close = _curve_json_bool(json, "autoClose")
    path.current_point = _curve_json_vec(json, "currentPoint", 2)
    return path
end

# ============================ Texture metadata ============================

"""
    texture_uuid(texture::Texture) -> String

The texture's UUID (three.js `Texture.uuid`), generated with
[`generate_uuid`](@ref) on first use and stable afterwards (concurrent first
calls agree). [`clone`](@ref) gives a new one and [`copy!`](@ref) keeps the
destination's. The texture's `name` field is three.js `Texture.name`. A
`CubeTexture` has no UUID: it is an immutable value identified by its faces
(two `CubeTexture(faces)` of the same faces are `===`, as in 2.0).
"""
function texture_uuid(t::Texture)
    current = @atomic t.uuid
    current === nothing || return current
    fresh = generate_uuid()
    old, ok = @atomicreplace t.uuid nothing => fresh
    return ok ? fresh : old::String
end

"""
    texture_user_data(texture::Texture) -> Dict{String,Any}

The texture's user data dictionary (three.js `Texture.userData`), created
empty on first use. [`copy!`](@ref) and [`clone`](@ref) give the copy a deep
copy, as three.js `Texture.copy` copies `userData` through JSON. Replace it
with `@atomic texture.user_data = dict`. A `CubeTexture` has no user data
(see [`texture_uuid`](@ref)).
"""
function texture_user_data(t::Texture)
    current = @atomic t.user_data
    current === nothing || return current
    fresh = Dict{String,Any}()
    old, ok = @atomicreplace t.user_data nothing => fresh
    return ok ? fresh : old::Dict{String,Any}
end

"""
    copy!(dest::Texture, source::Texture) -> dest

Make `dest` a copy of `source` (three.js `Texture.copy`): it shares the image
`data` and the mipmap images (in a new `mipmaps` vector), takes every sampling
setting, the UV transform, `name` and a deep copy of the user data, keeps its
own UUID and sets `needs_update`. three.js `DepthTexture.copy` gives the copy a
new image object holding the same size (it has no pixels on the CPU); a
Diff3D depth texture is a `Texture` and shares its depth values. A
`CubeTexture` is immutable; use [`clone`](@ref).
"""
function Base.copy!(dest::Texture, source::Texture)
    dest === source && return dest
    # Texture.js:474-521 (copy): the image is shared (`this.source =
    # source.source`), the mipmap list is a new array of the same images, the
    # settings are copied, userData is deep-copied through JSON, and
    # `needsUpdate = true` asks the browser runtime to upload the copy. The
    # destination keeps its uuid.
    for name in (:data, :wrap_s, :wrap_t, :filter, :min_filter, :mag_filter,
                 :colorspace, :offset, :repeat, :rotation, :center, :matrix,
                 :matrix_auto_update, :matrix_cache_key, :tex_coord, :max_anisotropy)
        setfield!(dest, name, getfield(source, name))
    end
    setfield!(dest, :mipmaps, copy(source.mipmaps))
    setfield!(dest, :needs_update, true)
    dest.name = source.name
    user_data = @atomic source.user_data
    @atomic dest.user_data = user_data === nothing ? nothing : deepcopy(user_data)
    return dest
end

"""
    clone(texture::Texture) -> Texture
    clone(texture::CubeTexture) -> CubeTexture

A new texture with a new UUID that shares the image data of `texture` and
copies everything else (three.js `Texture.clone`, `new
this.constructor().copy(this)`); see [`copy!`](@ref). `DataTexture`,
`CanvasTexture` and `DepthTexture` build `Texture`s, so this covers them. A
`CubeTexture` clone holds a clone of each face, so it shares the six images
(three.js shares `source`) but no face object.
"""
clone(t::Texture) = copy!(Texture(t.data), t)
clone(t::CubeTexture) = CubeTexture(map(clone, t.faces))

# ===================== Animation clips and keyframe tracks =====================

"""
    track_value_size(track) -> Int

Numbers per keyframe (three.js `KeyframeTrack.getValueSize`, the length of
`values` over the length of `times` in three.js's flat storage): 3 for a
`KeyframeTrack`, 1 for a `NumberKeyframeTrack`, 4 for a
`QuaternionKeyframeTrack`, the morph-target count for a
`MorphWeightsKeyframeTrack`, 1 for a `BooleanKeyframeTrack` and a
`StringKeyframeTrack`, and three times those for the cubic-spline
tracks, which three.js's GLTFLoader stores as in-tangent, value, out-tangent
triplets.
"""
track_value_size(::KeyframeTrack) = 3
track_value_size(::NumberKeyframeTrack) = 1
track_value_size(::_DiscreteTrack) = 1
track_value_size(::QuaternionKeyframeTrack) = 4
track_value_size(tr::MorphWeightsKeyframeTrack) = length(tr.values[1])
track_value_size(::CubicSplineKeyframeTrack) = 9
track_value_size(::CubicSplineQuaternionKeyframeTrack) = 12
track_value_size(tr::CubicSplineMorphWeightsKeyframeTrack) = 3 * length(tr.values[1])

"""
    clone(track::AbstractKeyframeTrack) -> track
    clone(clip::AnimationClip) -> AnimationClip

A track with new copies of its key vectors and the same target, property and
interpolation (three.js `KeyframeTrack.clone`, which keeps the track name and
so the binding), or a clip with clones of every track and the same settings
(three.js `AnimationClip.clone`).
"""
clone(tr::AbstractKeyframeTrack) = _track_subset(tr, collect(eachindex(tr.times)))
clone(clip::AnimationClip) =
    AnimationClip(clip.name, clip.duration, AbstractKeyframeTrack[clone(t) for t in clip.tracks],
                  clip.loop, clip.repetitions, clip.clamp_when_finished, clip.time_scale,
                  clip.blend_mode)

# three.js constants.js: InterpolateDiscrete, InterpolateLinear,
# InterpolateSmooth, InterpolateBezier; NormalAnimationBlendMode,
# AdditiveAnimationBlendMode.
const _INTERPOLATE_DISCRETE = 2300
const _INTERPOLATE_LINEAR = 2301
const _INTERPOLATE_SMOOTH = 2302
const _INTERPOLATE_BEZIER = 2303
const _NORMAL_BLEND_MODE = 2500
const _ADDITIVE_BLEND_MODE = 2501

@noinline _throw_track_json(msg) = throw(ArgumentError("track JSON: $msg"))

# PropertyBinding.findNode (src/animation/PropertyBinding.js): the root
# (empty name, its own name or uuid), then a bone of the root's skeleton, then
# the first node of the subtree in depth-first pre-order whose name or uuid
# matches.
function _find_track_node(root::AbstractObject3D, name::String)
    (isempty(name) || name == "." || name == root.name ||
     _object_property_matches(root, :uuid, name)) && return root
    if root isa SkinnedMesh
        bone = get_bone_by_name(root.skeleton, name)
        bone === nothing || return bone
    end
    return _find_track_subtree_node(root, name)
end

function _find_track_subtree_node(node::AbstractObject3D, name::String)
    for child in get_children(node)
        (_object_property_matches(child, :name, name) ||
         _object_property_matches(child, :uuid, name)) && return child
        found = _find_track_subtree_node(child, name)
        found === nothing || return found
    end
    return nothing
end

function _track_json_camel(s::AbstractString)
    parts = split(s, '_')
    return parts[1] * join(uppercasefirst.(parts[2:end]))
end

# three.js names of the Diff3D property symbols whose camel-case form is not
# the three.js (or Diff3D path) name.
const _TRACK_JSON_PROPERTY_NAMES = Dict(
    :iridescence_thickness_min => "iridescenceThicknessMinimum",
)

_track_json_property_name(property::Symbol) =
    get(() -> _track_json_camel(String(property)), _TRACK_JSON_PROPERTY_NAMES, property)

_quaternion_track(tr) = tr isa Union{QuaternionKeyframeTrack,CubicSplineQuaternionKeyframeTrack}

# The property part of a three.js track name for `tr` (after the node name).
function _track_json_property_path(tr::AbstractKeyframeTrack)
    target, property = tr.target, tr.property
    if _quaternion_track(tr) && (property === :rotation || property === :quaternion)
        return "quaternion"
    elseif property === :morph_target_influences
        path = "morphTargetInfluences"
    elseif (split = _split_texture_track_property(property)) !== nothing
        # PropertyBinding binds the object name `map` to material.map only.
        split[1] === :map || throw(ArgumentError(
            "track_to_json: three.js track names reach only material.map, not $(split[1])"))
        path = "map." * _track_json_camel(String(split[2]))
    elseif property === :material_rotation
        path = "material.rotation"
    elseif hasproperty(target, property)
        path = _track_json_property_name(property)
    else
        path = "material." * _track_json_property_name(property)
    end
    tr isa NumberKeyframeTrack || return path
    if !isempty(tr.morph_name)
        return path * "[" * tr.morph_name * "]"
    elseif tr.component > 0
        value = property === :morph_target_influences ? nothing :
                _original_property_value(target, property)
        index = if property === :morph_target_influences
            string(tr.component - 1)
        elseif value isa Color3
            tr.component <= 3 ? string("rgb"[tr.component]) : nothing
        elseif value isa Union{Vec2,Vec3,Vec4,Euler,Quaternion}
            tr.component <= 4 ? string("xyzw"[tr.component]) : nothing
        elseif value isa AbstractVector
            string(tr.component - 1)
        else
            nothing
        end
        index === nothing && throw(ArgumentError(
            "track_to_json: component $(tr.component) of $property has no three.js accessor"))
        return path * "[" * index * "]"
    end
    return path
end

# The track name, checked to parse back (three.js grammar, then the Diff3D
# property path) to the same node name and property. A track on `root` gets
# the empty node name, which PropertyBinding.findNode binds to the mixer root.
function _track_json_name(tr::AbstractKeyframeTrack, root)
    target = tr.target
    slot = target isa MaterialSlot
    owner = slot ? target.object : target
    node = owner === root ? "" : owner.name
    occursin(r"[\[\]:/]", node) && throw(ArgumentError(
        "track_to_json: node name $(repr(node)) holds a character three.js reserves ([]:/)"))
    path = _track_json_property_path(tr)
    if slot
        # PropertyBinding binds `material[i]` to one entry of a material array.
        startswith(path, "material.") || throw(ArgumentError(
            "track_to_json: three.js track names reach only properties of material[i] " *
            "itself, not $(repr(path))"))
        path = "material[" * string(target.index - 1) * "]" * path[9:end]
    end
    name = node * "." * path
    parsed = _track_name_parts(name)
    parsed !== nothing && something(parsed.node_name, "") == node || throw(ArgumentError(
        "track_to_json: three.js would not read the node name $(repr(node)) back from $(repr(name))"))
    property, component, morph_name =
        _parse_animation_property_path_named(target, _track_json_diff3d_path(parsed, slot))
    same_property = property === tr.property ||
        (_quaternion_track(tr) && _rotation_track_property(property) &&
         _rotation_track_property(tr.property))
    same_component = tr isa NumberKeyframeTrack ?
        (component == tr.component && morph_name == tr.morph_name) : component == 0
    same_property && same_component || throw(ArgumentError(
        "track_to_json: the name $(repr(name)) does not address $(tr.property) of its target"))
    return name
end

# The Diff3D property path of a parsed three.js track name (relative to the
# MaterialSlot of `material[i]` when `slot`).
function _track_json_diff3d_path(parsed, slot::Bool=false)
    property = parsed.property_index === nothing ? parsed.property_name :
               parsed.property_name * "[" * parsed.property_index * "]"
    object = parsed.object_name
    object === nothing && return property
    slot && object == "material" && parsed.object_index !== nothing &&
        return "material." * property
    parsed.object_index === nothing || _throw_track_json(
        "indexed object $(object)[$(parsed.object_index)] is not supported")
    object == "material" && return "material." * property
    object == "map" && parsed.property_index === nothing && return "map." * property
    _throw_track_json("the object name $(repr(object)) is not supported")
end

_track_json_numbers(values::Vector{Float64}) = Any[v for v in values]
_track_json_numbers(values::Vector{Vec3{Float64}}) =
    Any[c for v in values for c in (v.x, v.y, v.z)]
_track_json_numbers(values::Vector{Quaternion{Float64}}) =
    Any[c for q in values for c in (q.x, q.y, q.z, q.w)]
_track_json_numbers(values::Vector{Vector{Float64}}) = Any[c for v in values for c in v]
_track_json_numbers(values::Union{Vector{Bool},Vector{String}}) = Any[v for v in values]

function _track_json_type(tr::AbstractKeyframeTrack)
    tr isa QuaternionKeyframeTrack && return "quaternion"
    tr isa BooleanKeyframeTrack && return "bool"
    tr isa StringKeyframeTrack && return "string"
    tr isa Union{NumberKeyframeTrack,MorphWeightsKeyframeTrack} && return "number"
    return _original_property_value(tr.target, tr.property) isa Color3 ? "color" : "vector"
end

# The interpolation code KeyframeTrack.toJSON writes (only when it differs
# from the track type's DefaultInterpolation: InterpolateDiscrete for bool and
# string tracks, InterpolateLinear for the others).
_track_json_interpolation(::_DiscreteTrack) = nothing
function _track_json_interpolation(tr::AbstractKeyframeTrack)
    mode = tr.interpolation
    mode === :step && return _INTERPOLATE_DISCRETE
    mode === :cubic && return _INTERPOLATE_SMOOTH
    mode === :bezier && return _INTERPOLATE_BEZIER
    return nothing
end

# KeyframeTrack.toJSON `settings` of a :bezier track: its tangent pairs, as
# flat arrays. A two-component property keeps two pairs per key (the z pair
# of Diff3D's Vec3 keys is dropped, as the key's third value is).
function _track_json_tangents(tangents::Vector{Float64}, vec2::Bool)
    vec2 || return Any[v for v in tangents]
    out = Any[]
    for i in 1:6:length(tangents)
        append!(out, (tangents[i], tangents[i + 1], tangents[i + 2], tangents[i + 3]))
    end
    return out
end

"""
    track_to_json(track; root=nothing) -> Dict{String,Any}

The three.js JSON object of `track` (three.js `KeyframeTrack.toJSON`):
`name` (the target's name, a dot and the three.js property path, e.g.
`"arm.quaternion"`, `"face.morphTargetInfluences[smile]"`,
`"cube.material.opacity"`, `"cube.position[y]"`, `"cube.map.offset"`), the
flat `times` and `values`, `type` (`"vector"`, `"color"` for a colour
property, `"number"` for a `NumberKeyframeTrack` and for a
`MorphWeightsKeyframeTrack`, whose keys hold one weight per morph target as in
three.js's GLTFLoader, `"quaternion"`, or `"bool"` and `"string"`, whose values
are JSON booleans and strings), and `interpolation` only when it is
not the type's default (never for bool and string tracks, which are always
InterpolateDiscrete; otherwise `2300` InterpolateDiscrete for `:step`, `2302` InterpolateSmooth
for `:cubic`, `2303` InterpolateBezier for `:bezier`, whose tangent pairs go
under `settings` as `inTangents` and `outTangents`). A target with an empty name, or the target `root` when that
keyword is given, gets an empty node name (e.g. `".quaternion"`), which
three.js binds to whatever root the mixer animates. The cubic-spline tracks (three.js keeps their interpolant
out of its JSON), a texture other than `map` and a node name that three.js
cannot read back raise `ArgumentError`.
"""
function track_to_json(tr::AbstractKeyframeTrack; root::Union{Nothing,AbstractObject3D}=nothing)
    tr isa _CubicSplineTrack && throw(ArgumentError(
        "track_to_json: three.js JSON has no form for a glTF cubic-spline track ($(nameof(typeof(tr))))"))
    # A two-component property (a texture offset, repeat or center) keeps
    # two numbers per key, as a three.js Vector2 track does.
    vec2 = tr isa KeyframeTrack && _original_property_value(tr.target, tr.property) isa Vec2
    values = vec2 ? Any[c for v in tr.values for c in (v.x, v.y)] : _track_json_numbers(tr.values)
    data = Dict{String,Any}(
        "name" => _track_json_name(tr, root),
        "times" => Any[t for t in tr.times],
        "values" => values,
        "type" => _track_json_type(tr))
    interpolation = _track_json_interpolation(tr)
    interpolation === nothing || (data["interpolation"] = interpolation)
    if interpolation == _INTERPOLATE_BEZIER
        data["settings"] = Dict{String,Any}(
            "inTangents" => _track_json_tangents(tr.in_tangents, vec2),
            "outTangents" => _track_json_tangents(tr.out_tangents, vec2))
    end
    return data
end

# A name-based track is already in three.js form; `root` does not apply.
function track_to_json(tr::NamedKeyframeTrack; root::Union{Nothing,AbstractObject3D}=nothing)
    data = Dict{String,Any}(
        "name" => tr.name,
        "times" => Any[t for t in tr.times],
        "values" => Any[v for v in tr.values],
        "type" => String(tr.value_type))
    tr.value_type === :bool || tr.value_type === :string || begin
        interpolation = tr.interpolation === :step ? _INTERPOLATE_DISCRETE :
                        tr.interpolation === :cubic ? _INTERPOLATE_SMOOTH :
                        tr.interpolation === :bezier ? _INTERPOLATE_BEZIER : nothing
        interpolation === nothing || (data["interpolation"] = interpolation)
        if interpolation == _INTERPOLATE_BEZIER
            data["settings"] = Dict{String,Any}("inTangents" => Any[v for v in tr.in_tangents],
                                                "outTangents" => Any[v for v in tr.out_tangents])
        end
    end
    return data
end

function _track_json_number_list(json::AbstractDict, key::String)
    haskey(json, key) || _throw_track_json("missing \"$key\"")
    list = json[key]
    list isa AbstractVector || _throw_track_json("\"$key\" must be an array")
    out = Vector{Float64}(undef, length(list))
    for (i, v) in enumerate(list)
        v isa Real && !(v isa Bool) || _throw_track_json("\"$key\" must hold numbers")
        out[i] = Float64(v)
    end
    return out
end

function _track_json_mode(code, family::Symbol)
    code === nothing && return family === :quaternion ? :slerp : :linear
    code isa Real && !(code isa Bool) && isinteger(code) ||
        _throw_track_json("\"interpolation\" must be an interpolation code")
    code == _INTERPOLATE_DISCRETE && return :step
    code == _INTERPOLATE_LINEAR && return family === :quaternion ? :slerp : :linear
    code == _INTERPOLATE_SMOOTH && family in (:vector, :number) && return :cubic
    code == _INTERPOLATE_SMOOTH &&
        _throw_track_json("InterpolateSmooth is not supported for $family tracks")
    code == _INTERPOLATE_BEZIER && family in (:vector, :number, :morph) && return :bezier
    code == _INTERPOLATE_BEZIER &&
        _throw_track_json("InterpolateBezier is not supported for $family tracks")
    _throw_track_json("unknown interpolation code $code")
end

# The "times" and "values" of a track JSON in the "keys" form
# (AnimationClip.js:464-471, AnimationUtils.flattenJSON at AnimationUtils.js:99-170):
# keys without a "value" are skipped; when the first value is an array every
# value's elements are appended, otherwise the values themselves. three.js
# writes them into the JSON; Diff3D leaves `json` as it is. A key that is not
# an object is skipped as three.js skips it; a null key, a null or object
# value, an array value among plain ones (or the reverse) and a value without
# a numeric "time" raise, where three.js throws a TypeError or builds NaN or
# garbage keys.
function _track_json_flatten_keys(json::AbstractDict)
    keys = get(json, "keys", nothing)
    keys isa AbstractVector ||
        _throw_track_json("a track needs \"times\" and \"values\", or a \"keys\" array")
    times = Any[]
    values = Any[]
    array_form = nothing
    for key in keys
        key === nothing && _throw_track_json("a key in \"keys\" is null")
        key isa AbstractDict && haskey(key, "value") || continue
        value = key["value"]
        (value === nothing || value isa AbstractDict) &&
            _throw_track_json("a key's \"value\" must be a number, boolean, string or array")
        array_form === nothing && (array_form = value isa AbstractVector)
        (value isa AbstractVector) == array_form || _throw_track_json(
            "the keys mix array values with single values")
        time = get(key, "time", nothing)
        time isa Real && !(time isa Bool) ||
            _throw_track_json("every key with a \"value\" needs a numeric \"time\"")
        push!(times, time)
        array_form ? append!(values, value) : push!(values, value)
    end
    flat = Dict{String,Any}(json)
    flat["times"] = times
    flat["values"] = values
    return flat
end

# The NamedKeyframeTrack of a three.js track JSON object
# (AnimationClip.parseKeyframeTrack), its times scaled by `time_scale`.
function _named_track_from_json(json::AbstractDict, time_scale::Float64)
    haskey(json, "type") && json["type"] isa AbstractString ||
        _throw_track_json("\"type\" must be a string")
    type = try
        _named_track_value_type(json["type"])
    catch err
        err isa ArgumentError || rethrow()
        _throw_track_json("unsupported track type $(repr(json["type"]))")
    end
    # AnimationClip.parseKeyframeTrack reads "keys" only without "times".
    haskey(json, "times") || (json = _track_json_flatten_keys(json))
    settings = get(json, "settings", nothing)
    has_tangents = settings isa AbstractDict &&
        (haskey(settings, "inTangents") || haskey(settings, "outTangents"))
    name = get(json, "name", nothing)
    name isa AbstractString || _throw_track_json("\"name\" must be a string")
    _track_name_parts(name) === nothing &&
        _throw_track_json("cannot parse the track name $(repr(name))")
    times = _track_json_number_list(json, "times")
    time_scale == 1.0 || (times .*= time_scale)
    if type === :bool || type === :string
        # BooleanKeyframeTrack and StringKeyframeTrack take no interpolation
        # argument (their constructors drop it: always InterpolateDiscrete),
        # and nothing reads tangents on them.
        has_tangents && _throw_track_json("Bezier tangents (\"settings\") on a $type track")
        haskey(json, "values") && json["values"] isa AbstractVector ||
            _throw_track_json("\"values\" must be an array")
        raw = json["values"]
        length(raw) == length(times) && !isempty(times) ||
            _throw_track_json("a $type track needs one value per key")
        if type === :string
            all(v -> v isa AbstractString, raw) || _throw_track_json("\"values\" must hold strings")
            return NamedKeyframeTrack{String}(String(name), type, times,
                                              String[String(v) for v in raw], :step,
                                              Float64[], Float64[])
        end
        all(v -> v isa Bool, raw) || _throw_track_json("\"values\" must hold booleans")
        return NamedKeyframeTrack{Bool}(String(name), type, times, Bool[v for v in raw], :step,
                                        Float64[], Float64[])
    end
    values = _track_json_number_list(json, "values")
    n = length(times)
    n > 0 || _throw_track_json("a track needs at least one keyframe")
    length(values) % n == 0 && length(values) > 0 ||
        _throw_track_json("the value count must be a positive multiple of the key count")
    code = get(json, "interpolation", nothing)
    bezier = code isa Real && !(code isa Bool) && code == _INTERPOLATE_BEZIER
    # AnimationClip.parseKeyframeTrack keeps `settings` (AnimationUtils.hasTangents:
    # both arrays) on any track, but only InterpolateBezier reads them, and a
    # Bezier track without them is linear in three.js; Diff3D keeps tangents
    # only on :bezier tracks and needs them there.
    has_tangents && !bezier && _throw_track_json(
        "Bezier tangents (\"settings\") on a track whose interpolation is not InterpolateBezier")
    if bezier
        settings isa AbstractDict && haskey(settings, "inTangents") &&
            haskey(settings, "outTangents") || _throw_track_json(
                "an InterpolateBezier track needs \"settings\" with \"inTangents\" and \"outTangents\"")
        in_tangents = _track_json_number_list(settings, "inTangents")
        out_tangents = _track_json_number_list(settings, "outTangents")
        length(in_tangents) == 2 * length(values) && length(out_tangents) == 2 * length(values) ||
            _throw_track_json("Bezier tangents need two numbers per value")
        # AnimationClip.parse scales the track by the frame time, and
        # KeyframeTrack.scale scales the tangent times with the keys.
        if time_scale != 1.0
            for tangents in (in_tangents, out_tangents), i in 1:2:length(tangents)
                tangents[i] *= time_scale
            end
        end
    else
        in_tangents = Float64[]
        out_tangents = Float64[]
    end
    family = type === :color ? :vector : type
    family === :quaternion && length(values) != 4 * n &&
        _throw_track_json("a quaternion track holds 4 values per key")
    return NamedKeyframeTrack{Float64}(String(name), type, times, values,
                                       _track_json_mode(code, family),
                                       in_tangents, out_tangents)
end

# A JSON track bound against `root`; a name that does not bind raises.
function _track_from_json(json::AbstractDict, root::AbstractObject3D, time_scale::Float64)
    named = _named_track_from_json(json, time_scale)
    bound = _bind_named_track(named, root)
    bound isa _UnresolvedTrack &&
        _throw_track_json("the track $(repr(named.name)) does not bind: $(bound.reason)")
    return bound
end

"""
    track_from_json(json::AbstractDict, root) -> AbstractKeyframeTrack
    track_from_json(json::AbstractDict) -> NamedKeyframeTrack

The track described by a three.js track JSON object (three.js
`AnimationClip.parseKeyframeTrack`, as written by `KeyframeTrack.toJSON` or
[`track_to_json`](@ref)). Without `root` it is a [`NamedKeyframeTrack`](@ref)
holding the JSON's name, value type, times, values, interpolation and
tangents. With `root` the track is bound to the object its name addresses
under `root`, as [`clip_bind`](@ref) binds it (three.js `PropertyBinding`: an
empty node name or the root's name or [`object_uuid`](@ref) is the root, then
a bone of a skinned root's skeleton, then the first node of that name or UUID
in depth-first order, then
`.material`, `.material[i]`, `.map`, `.bones[name]` and the property). Bound
`number` tracks become `NumberKeyframeTrack`s, or a
`MorphWeightsKeyframeTrack` on a whole `morphTargetInfluences` array;
`vector` and `color` tracks become `KeyframeTrack`s (two values per key, as
`track_to_json` writes them, only for a two-component property such as a
texture offset; the third component is zero); `quaternion` tracks become
`QuaternionKeyframeTrack`s; `bool`/`boolean` and `string` tracks become
`BooleanKeyframeTrack`s and `StringKeyframeTrack`s (JSON booleans and strings,
one per key), which are discrete whatever `interpolation` says, as three.js's
constructors ignore it. Missing `interpolation` is linear (slerp for a
quaternion), `2300` is `:step`, `2302` is `:cubic` (number and vector tracks),
`2303` is `:bezier` (number, vector and morph-weight tracks), whose tangents
come from `settings.inTangents`/`settings.outTangents` (two numbers per
value; required, and their times are scaled with the keys by a clip's `fps`).
Without `times`, the track's `keys` give its times and values, as
`AnimationUtils.flattenJSON` reads them: each key with a `value` adds its
`time` and its value (the elements of an array value), keys without a `value`
are skipped, and other `keys` entries that are not objects are ignored; the
JSON itself is left unchanged. A null key, a value that is null or an object,
keys mixing array and single values, a value without a numeric `time` and a
track with neither `times` nor `keys` raise `ArgumentError` (three.js throws a
`TypeError` or builds NaN keys). `settings` on a track that is not
InterpolateBezier, and,
with `root`, a name that does not bind (see [`clip_bind`](@ref)) raise
`ArgumentError`.
"""
track_from_json(json::AbstractDict, root::AbstractObject3D) = _track_from_json(json, root, 1.0)
track_from_json(json::AbstractDict) = _named_track_from_json(json, 1.0)

"""
    clip_to_json(clip; uuid=generate_uuid(), user_data=Dict{String,Any}(), root=nothing) -> Dict{String,Any}

The three.js JSON object of `clip` (three.js `AnimationClip.toJSON`): `name`,
`duration`, `tracks` (each [`track_to_json`](@ref)), `uuid`, `blendMode`
(`2500` NormalAnimationBlendMode or `2501` AdditiveAnimationBlendMode) and
`userData` (a JSON string). A Diff3D `AnimationClip` stores no uuid or user
data, so they come from the keywords. A track on `root` is written with an
empty node name (see [`track_to_json`](@ref)), so a clip read with
[`clip_from_json`](@ref)`(json, root)` writes back the same track names.
`loop`, `repetitions`,
`clamp_when_finished` and `time_scale` are playback defaults that three.js
clips do not have; they are not written.
"""
function clip_to_json(clip::AnimationClip; uuid::AbstractString=generate_uuid(),
                      user_data::AbstractDict=Dict{String,Any}(),
                      root::Union{Nothing,AbstractObject3D}=nothing)
    return Dict{String,Any}(
        "name" => clip.name,
        "duration" => clip.duration,
        "tracks" => Any[track_to_json(t; root=root) for t in clip.tracks],
        "uuid" => String(uuid),
        "blendMode" => clip.blend_mode === :additive ? _ADDITIVE_BLEND_MODE : _NORMAL_BLEND_MODE,
        "userData" => sprint(_gltfx_json, user_data))
end

"""
    clip_from_json(json::AbstractDict; root=nothing) -> AnimationClip
    clip_from_json(json::AbstractDict, root) -> AnimationClip

The clip described by a three.js clip JSON object (three.js
`AnimationClip.parse`). three.js clips are name-based: without `root` the
tracks are [`NamedKeyframeTrack`](@ref)s ([`track_from_json`](@ref) without a
root), which a mixer binds against its root or [`clip_bind`](@ref) binds;
with `root` (as a keyword or positionally) the tracks are bound against it in
the same step, and a track that does not bind raises `ArgumentError`. Track
times are multiplied by `1 / fps` when the JSON has a nonzero `fps` (three.js
`1 / (json.fps || 1)`, so `0` is ignored; a negative or non-finite `fps`
raises `ArgumentError`); a missing or negative `duration` is the latest last
key; a missing `name` is `""`; `blendMode` `2501` makes an additive clip and a
missing one a normal clip. The JSON's `uuid` and `userData` are not kept (a
Diff3D `AnimationClip` has no such fields); read them from the dictionary.
"""
function clip_from_json(json::AbstractDict; root::Union{Nothing,AbstractObject3D}=nothing)
    name = get(json, "name", "")
    name isa AbstractString || _throw_track_json("clip \"name\" must be a string")
    fps = get(json, "fps", nothing)
    fps === nothing || (fps isa Real && !(fps isa Bool) && isfinite(fps) && fps >= 0) ||
        _throw_track_json("clip \"fps\" must be a non-negative number")
    # AnimationClip.parse: frameTime = 1 / (json.fps || 1).
    time_scale = fps === nothing || iszero(fps) ? 1.0 : 1.0 / Float64(fps)
    list = get(json, "tracks", nothing)
    list isa AbstractVector || _throw_track_json("clip \"tracks\" must be an array")
    tracks = AbstractKeyframeTrack[]
    for item in list
        item isa AbstractDict || _throw_track_json("each track must be an object")
        named = _named_track_from_json(item, time_scale)
        if root === nothing
            push!(tracks, named)
        else
            bound = _bind_named_track(named, root)
            bound isa _UnresolvedTrack &&
                _throw_track_json("the track $(repr(named.name)) does not bind: $(bound.reason)")
            push!(tracks, bound)
        end
    end
    mode = get(json, "blendMode", nothing)
    blend = if mode === nothing || mode == _NORMAL_BLEND_MODE
        :normal
    elseif mode == _ADDITIVE_BLEND_MODE
        :additive
    else
        _throw_track_json("unknown blendMode $(repr(mode))")
    end
    duration = get(json, "duration", -1)
    duration isa Real && !(duration isa Bool) || _throw_track_json("clip \"duration\" must be a number")
    return duration < 0 ? AnimationClip(String(name), tracks; blend_mode=blend) :
           AnimationClip(String(name), duration, tracks; blend_mode=blend)
end

clip_from_json(json::AbstractDict, root::AbstractObject3D) = clip_from_json(json; root=root)
