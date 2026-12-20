# --------------------------------------------------------------------------
# Raycaster: ray-mesh intersection for picking and queries (three.js Raycaster).
# Uses the Möller–Trumbore algorithm against world-space triangles.
# --------------------------------------------------------------------------

"""
A picking result, the counterpart of a three.js `Raycaster` intersection.

- `distance`, `point`: world-space distance from the ray origin and hit point.
- `object`: the object that was hit.
- `face_index`: mesh face, point vertex, or the draw entry (index-buffer
  position, or vertex for non-indexed geometry) where a line segment starts,
  as three.js `index` (all 1-based); zero for a sprite.
- `instance_id`: 1-based instance for an `InstancedMesh`, otherwise `nothing`.
- `face`: 1-based vertex indices `(a, b, c)` of the hit triangle (three.js
  `face.a/b/c`); `nothing` for points, lines and sprites.
- `face_normal`: unit normal of the hit triangle in the object's local space
  (three.js `face.normal`), from its morphed or posed vertices.
- `normal`: the geometry's vertex normals interpolated at the hit, in local
  space and flipped to face the ray origin (three.js `normal`); `nothing` when
  the geometry has no normals.
- `uv`, `uv1`: first and second (`:uv2` attribute) texture coordinates
  interpolated at the hit; a sprite reports its quad `uv`.
- `barycoord`: barycentric weights of the hit for `face`'s three vertices.
- `distance_to_ray`: for points, the world-space distance from the vertex to
  the ray, in the same units as the world-space `point_threshold` (three.js
  `distanceToRay` is measured in the object's local space, so the two differ
  under a scaled world matrix).
"""
struct Intersection
    distance::Float64
    point::Vec3{Float64}
    object::AbstractObject3D
    face_index::Int
    instance_id::Union{Nothing,Int}
    face::Union{Nothing,NTuple{3,Int}}
    face_normal::Union{Nothing,Vec3{Float64}}
    normal::Union{Nothing,Vec3{Float64}}
    uv::Union{Nothing,Vec2{Float64}}
    uv1::Union{Nothing,Vec2{Float64}}
    barycoord::Union{Nothing,Vec3{Float64}}
    distance_to_ray::Union{Nothing,Float64}
end

Intersection(distance,point,object,face_index) =
    Intersection(distance,point,object,face_index,nothing)

Intersection(distance,point,object,face_index,instance_id) =
    Intersection(distance,point,object,face_index,instance_id,
                 nothing,nothing,nothing,nothing,nothing,nothing,nothing)

"""
Möller–Trumbore ray/triangle test. Returns the ray parameter `t > 0` at the
hit, or `nothing` if the ray misses. `dir` need not be normalised; `t` is then
in units of `dir`. `side` culls by winding like three.js `Ray.intersectTriangle`:
`:front` rejects backfaces, `:back` rejects frontfaces, `:double` accepts both.
"""
@inline function _ray_triangle_relative_determinant(
        dir::Vec3, a::Vec3, b::Vec3, c::Vec3)
    edge_b_direction = _direction_between(a, b)
    edge_c_direction = _direction_between(a, c)
    return dot(edge_b_direction,
               cross(normalize(dir), edge_c_direction))
end

@inline function _ray_triangle_determinant_visible(
        determinant, eps, side::Symbol)
    if side === :front
        return determinant > eps
    elseif side === :back
        return determinant < -eps
    end
    return abs(determinant) > eps
end

@inline function _ray_triangle_intersect_unchecked(origin::Vec3, dir::Vec3,
                                                   a::Vec3, b::Vec3, c::Vec3,
                                                   eps, side::Symbol)
    e1 = b - a; e2 = c - a
    p = cross(dir, e2)
    det = dot(e1, p)                             # det = -dot(dir, cross(e1, e2))
    relative_det = _ray_triangle_relative_determinant(dir, a, b, c)
    _ray_triangle_determinant_visible(relative_det, eps, side) ||
        return nothing
    inv_det = 1 / det
    tvec = origin - a
    u = dot(tvec, p) * inv_det
    (u < 0 || u > 1) && return nothing
    q = cross(tvec, e1)
    v = dot(dir, q) * inv_det
    (v < 0 || u + v > 1) && return nothing
    t = dot(e2, q) * inv_det
    return t > eps ? t : nothing
end

@inline _ray_float_vector_representation(v::Vec3{T}) where
        {T<:AbstractFloat} = (
    _float_difference_representation(zero(T), v.x),
    _float_difference_representation(zero(T), v.y),
    _float_difference_representation(zero(T), v.z),
)

@inline function _ray_triangle_intersect_unchecked(
        origin::Vec3{T}, dir::Vec3{T}, a::Vec3{T}, b::Vec3{T}, c::Vec3{T},
        eps, side::Symbol) where {T<:AbstractFloat}
    edge_b = _float_vector_difference(a, b)
    edge_c = _float_vector_difference(a, c)
    direction = _ray_float_vector_representation(dir)
    p = _float_representation_cross(direction, edge_c)
    determinant = _float_representation_dot(edge_b, p)
    determinant.nonzero || return nothing
    relative_det = _ray_triangle_relative_determinant(dir, a, b, c)
    _ray_triangle_determinant_visible(relative_det, eps, side) ||
        return nothing

    origin_offset = _float_vector_difference(a, origin)
    u = _float_representation_ratio(
        _float_representation_dot(origin_offset, p), determinant)
    (isfinite(u) && zero(T) <= u <= one(T)) || return nothing
    q = _float_representation_cross(origin_offset, edge_b)
    v = _float_representation_ratio(
        _float_representation_dot(direction, q), determinant)
    (isfinite(v) && v >= zero(T) && u + v <= one(T)) || return nothing
    t = _float_representation_ratio(
        _float_representation_dot(edge_c, q), determinant)
    return t > eps ? t : nothing
end

function ray_triangle_intersect(origin::Vec3, dir::Vec3, a::Vec3, b::Vec3, c::Vec3;
                                eps=1e-9, side::Symbol=:double)
    side in (:front, :back, :double) ||
        throw(ArgumentError("ray_triangle_intersect side must be one of :front, :back, or :double"))
    isfinite(eps) && eps >= 0 ||
        throw(ArgumentError("ray_triangle_intersect eps must be finite and non-negative"))
    _finite_vec3(origin) || throw(ArgumentError("ray_triangle_intersect origin must be finite"))
    _finite_vec3(dir) || throw(ArgumentError("ray_triangle_intersect direction must be finite"))
    (!iszero(dir.x) || !iszero(dir.y) || !iszero(dir.z)) ||
        throw(ArgumentError("ray_triangle_intersect direction must be non-zero"))
    (_finite_vec3(a) && _finite_vec3(b) && _finite_vec3(c)) ||
        throw(ArgumentError("ray_triangle_intersect triangle vertices must be finite"))
    return _ray_triangle_intersect_unchecked(origin, dir, a, b, c, eps, side)
end

mutable struct Raycaster
    ray::Ray{Float64}
    near::Float64
    far::Float64
    layers::Layers           # only objects sharing a channel are tested (three.js Raycaster.layers)
    point_threshold::Float64 # world-space pick radius for PointsObject vertices (three.js params.Points.threshold)
    line_threshold::Float64  # world-space pick radius for Line/LineSegments segments (three.js params.Line.threshold)
    skinning_matrices::Vector{Mat4{Float64}}
    morph_positions::Vector{Vec3{Float64}}
    worlds::Vector{Mat4{Float64}}  # per-depth world-matrix traversal stack
    camera::Union{Nothing,AbstractCamera}
    vertex_codes::Vector{UInt8}             # lateral pre-filter scratch, one per vertex
    skinned_positions::Vector{Vec3{Float64}} # posed skin vertices, one per vertex
    hits::Vector{Intersection}              # per-cast hit scratch; `raycast` returns a copy
end

Raycaster(ray,near,far,layers,point_threshold,line_threshold,
          skinning_matrices,morph_positions) =
    Raycaster(ray,near,far,layers,point_threshold,line_threshold,
              skinning_matrices,morph_positions,Mat4{Float64}[],nothing)

Raycaster(ray,near,far,layers,point_threshold,line_threshold,
          skinning_matrices,morph_positions,worlds,camera) =
    Raycaster(ray,near,far,layers,point_threshold,line_threshold,
              skinning_matrices,morph_positions,worlds,camera,
              UInt8[],Vec3{Float64}[],Intersection[])

function Raycaster(ray::Ray{Float64}, near::Float64, far::Float64,
                   layers::Layers, point_threshold::Float64,
                   line_threshold::Float64)
    n, f = _raycaster_range(near, far)
    normalized_ray = Ray(_raycaster_vec3(ray.origin, "origin"),
                         _raycaster_direction(ray.direction))
    return Raycaster(normalized_ray, n, f, layers,
                     _raycaster_threshold(point_threshold, "point_threshold"),
                     _raycaster_threshold(line_threshold, "line_threshold"),
                     Mat4{Float64}[], Vec3{Float64}[], Mat4{Float64}[], nothing)
end

_finite_vec3(v::Vec3) = isfinite(v.x) && isfinite(v.y) && isfinite(v.z)

function _raycaster_vec3(v::Vec3, label::AbstractString)
    out = Vec3(Float64(v.x), Float64(v.y), Float64(v.z))
    _finite_vec3(out) || throw(ArgumentError("Raycaster $label must be finite"))
    return out
end

function _raycaster_direction(dir::Vec3)
    d = _raycaster_vec3(dir, "direction")
    # Normalizing an already normalized vector can move it by an ulp, so a
    # raycaster revalidated on every `raycast` would drift between calls. A
    # direction whose squared length is within rounding of one (normalized
    # output is within 3 ulps) is kept as is, which makes this idempotent.
    abs(d.x * d.x + d.y * d.y + d.z * d.z - 1.0) <= 8 * eps(Float64) && return d
    scale = max(abs(d.x), abs(d.y), abs(d.z))
    scale > 0.0 || throw(ArgumentError("Raycaster direction must be finite and non-zero"))
    scaled = d / scale
    len = norm(scaled)
    isfinite(len) && len > 0.0 ||
        throw(ArgumentError("Raycaster direction must be finite and non-zero"))
    return scaled / len
end

function _raycaster_range(near, far)
    near isa Real && !(near isa Bool) ||
        throw(ArgumentError("Raycaster near must be finite and non-negative"))
    far isa Real && !(far isa Bool) ||
        throw(ArgumentError("Raycaster far must be greater than or equal to near"))
    n = Float64(near)
    f = Float64(far)
    isfinite(n) && n >= 0.0 ||
        throw(ArgumentError("Raycaster near must be finite and non-negative"))
    !isnan(f) || throw(ArgumentError("Raycaster far must not be NaN"))
    f >= n || throw(ArgumentError("Raycaster far must be greater than or equal to near"))
    return n, f
end

function _raycaster_threshold(value, label::AbstractString)
    value isa Real && !(value isa Bool) ||
        throw(ArgumentError("Raycaster $label must be finite and non-negative"))
    t = Float64(value)
    isfinite(t) && t >= 0.0 ||
        throw(ArgumentError("Raycaster $label must be finite and non-negative"))
    return t
end

function _validate_raycaster!(rc::Raycaster)
    origin = _raycaster_vec3(rc.ray.origin, "origin")
    direction = _raycaster_direction(rc.ray.direction)
    near, far = _raycaster_range(rc.near, rc.far)
    point_threshold = _raycaster_threshold(
        rc.point_threshold, "point_threshold")
    line_threshold = _raycaster_threshold(
        rc.line_threshold, "line_threshold")
    rc.ray = Ray(origin, direction)
    rc.near = near
    rc.far = far
    rc.point_threshold = point_threshold
    rc.line_threshold = line_threshold
    return nothing
end

Raycaster(origin::Vec3, dir::Vec3; near=0.0, far=Inf,
          layers::Layers=Layers(),
          point_threshold=1.0, line_threshold=1.0,
          camera::Union{Nothing,AbstractCamera}=nothing) = begin
    n, f = _raycaster_range(near, far)
    Raycaster(Ray(_raycaster_vec3(origin, "origin"), _raycaster_direction(dir)),
              n, f, layers,
              _raycaster_threshold(point_threshold, "point_threshold"),
              _raycaster_threshold(line_threshold, "line_threshold"),
              Mat4{Float64}[],Vec3{Float64}[],Mat4{Float64}[],camera)
end

const _OBJECT_LAYER_STORE = WeakKeyDict{AbstractObject3D, Layers}()
const _OBJECT_LAYER_LOCK = ReentrantLock()
const _DEFAULT_OBJECT_LAYER_MASK = UInt32(1)
# Set, under the lock, before the first entry is stored and never cleared.
# While it is false every object has the default mask, so the per-object
# lookups made by each raycast and each render skip the global lock, which
# would otherwise serialize independent work on different threads.
const _OBJECT_LAYER_STORE_USED = Threads.Atomic{Bool}(false)

"""
Layers mask attached to `obj`. The built-in scene-graph nodes, lights and
cameras store it in a `layers` field; for other `AbstractObject3D` types
without one (user-defined nodes), `object_layers` initializes persistent
channel-0 state.
"""
function object_layers(obj::AbstractObject3D)
    hasfield(typeof(obj), :layers) && return getfield(obj, :layers)
    lock(_OBJECT_LAYER_LOCK)
    try
        _OBJECT_LAYER_STORE_USED[] = true
        return get!(_OBJECT_LAYER_STORE, obj) do
            Layers()
        end
    finally
        unlock(_OBJECT_LAYER_LOCK)
    end
end

function _object_layer_mask(obj::AbstractObject3D)
    hasfield(typeof(obj), :layers) && return getfield(obj, :layers).mask
    _OBJECT_LAYER_STORE_USED[] || return _DEFAULT_OBJECT_LAYER_MASK
    lock(_OBJECT_LAYER_LOCK)
    try
        layers = get(_OBJECT_LAYER_STORE, obj, nothing)
        return layers === nothing ? _DEFAULT_OBJECT_LAYER_MASK : layers.mask
    finally
        unlock(_OBJECT_LAYER_LOCK)
    end
end

@inline _layers_test_object(obj::AbstractObject3D, layers::Layers) =
    (_object_layer_mask(obj) & layers.mask) != 0

@inline _object_matches_layer_mask(obj::AbstractObject3D, ::Nothing) = true
@inline _object_matches_layer_mask(obj::AbstractObject3D, mask::UInt32) =
    (_object_layer_mask(obj) & mask) != 0

function _filter_object_layers!(objects::Vector, worlds, mask::Union{Nothing,UInt32})
    mask === nothing && return objects
    output = 0
    for i in eachindex(objects)
        object = objects[i]
        _object_matches_layer_mask(object, mask) || continue
        output += 1
        objects[output] = object
        worlds === nothing || (worlds[output] = worlds[i])
    end
    resize!(objects, output)
    worlds === nothing || resize!(worlds, output)
    return objects
end

# Distance from point `p` to the ray, and the ray parameter `t` (in units of the
# ray direction `d`, which `Raycaster` keeps normalised) at the closest approach.
# Returns `(t, dist)`; the projection is clamped to `t >= 0` so points behind the
# origin report their straight-line distance to the origin (three.js behaviour).
function _ray_point_distance(o::Vec3, d::Vec3, p::Vec3)
    w = p - o
    t = dot(w, d)
    if t < 0
        return (zero(t), norm(w))
    end
    closest = o + d * t
    return (t, norm(p - closest))
end

@inline function _ray_representation_sqrt(
        value::_FloatRepresentation{T}) where {T<:AbstractFloat}
    value.nonzero || return zero(T)
    value.mantissa >= zero(T) || return T(NaN)
    mantissa = value.mantissa
    exponent = value.exponent
    if isodd(exponent)
        mantissa *= 2
        exponent -= 1
    end
    return ldexp(sqrt(mantissa), div(exponent, 2))
end

@inline function _ray_residual_distance(offset, direction, parameter)
    T = typeof(parameter)
    parameter_representation =
        _float_difference_representation(zero(T), parameter)
    residual = (
        _float_representation_add(
            offset[1],
            _float_representation_negate(_float_representation_multiply(
                direction[1], parameter_representation))),
        _float_representation_add(
            offset[2],
            _float_representation_negate(_float_representation_multiply(
                direction[2], parameter_representation))),
        _float_representation_add(
            offset[3],
            _float_representation_negate(_float_representation_multiply(
                direction[3], parameter_representation))),
    )
    return _ray_representation_sqrt(
        _float_representation_dot(residual, residual))
end

function _ray_point_distance(
        o::Vec3{T}, d::Vec3{T}, p::Vec3{T}) where {T<:AbstractFloat}
    direction = _ray_float_vector_representation(d)
    direction_squared = _float_representation_dot(direction, direction)
    direction_squared.nonzero || return (zero(T), T(NaN))
    offset = _float_vector_difference(o, p)
    parameter = _float_representation_ratio(
        _float_representation_dot(offset, direction), direction_squared)
    if parameter < zero(T)
        return (zero(T), _ray_representation_sqrt(
            _float_representation_dot(offset, offset)))
    end
    return (parameter, _ray_residual_distance(
        offset, direction, parameter))
end

# Shortest distance between the ray (origin `o`, unit dir `d`) and the segment
# `[a, b]`, plus the ray parameter `t_ray >= 0` at the closest approach on the
# ray and the point `seg_pt` on the segment. Closed-form minimisation of
# |o + t*d - (a + s*seg)|^2 over t >= 0, s in [0,1] (cf. three.js
# `Ray.distanceSqToSegment`), returning the unsquared distance.
function _ray_segment_distance(o::Vec3, d::Vec3, a::Vec3, b::Vec3)
    seg = b - a
    B = dot(d, seg)            # d·seg
    C = dot(seg, seg)          # seg·seg = |seg|^2 (A = d·d = 1, d is unit)
    w0 = o - a
    D = dot(d, w0)             # d·(o-a)
    E = dot(seg, w0)           # seg·(o-a)
    denom = C - B * B          # A*C - B^2 with A = 1; >= 0 (Cauchy–Schwarz)
    if denom > eps(Float64) * (C + one(C))
        s_seg = (E - B * D) / denom        # = (A*E - B*D)/denom with A = 1
    else
        # Ray parallel to the segment: every point of the overlap is equally
        # close, and three.js `Ray.distanceSqToSegment` (Ray.js:274-277)
        # reports the segment end farthest along the ray.
        s_seg = B < 0 ? zero(C) : one(C)
    end
    s_seg = clamp(s_seg, zero(s_seg), one(s_seg))
    # Closest ray parameter for the clamped segment point. If it falls behind
    # the origin, clamp t to 0 and re-solve s on that face: project the ray
    # ORIGIN onto the segment (three.js `Ray.distanceSqToSegment` region case).
    seg_pt = a + seg * s_seg
    raw_t = dot(seg_pt - o, d)
    if raw_t < 0
        t_ray = zero(raw_t)
        s_seg = clamp(C > 0 ? E / C : zero(C), zero(C), one(C))
        seg_pt = a + seg * s_seg
    else
        t_ray = raw_t
    end
    ray_pt = o + d * t_ray
    return (t_ray, norm(ray_pt - seg_pt), seg_pt)
end

function _ray_segment_distance(
        o::Vec3{T}, d::Vec3{T}, a::Vec3{T},
        b::Vec3{T}) where {T<:AbstractFloat}
    direction = _ray_float_vector_representation(d)
    segment = _float_vector_difference(a, b)
    origin_offset = _float_vector_difference(a, o)
    direction_squared = _float_representation_dot(direction, direction)
    segment_squared = _float_representation_dot(segment, segment)
    direction_squared.nonzero ||
        return (zero(T), T(NaN), Vec3(T(NaN), T(NaN), T(NaN)))

    if segment_squared.nonzero
        perpendicular = _float_representation_cross(direction, segment)
        denominator = _float_representation_dot(perpendicular, perpendicular)
        if denominator.nonzero
            # Project the origin and segment perpendicular to the ray.
            # The cross products retain separation for tiny segments and
            # for segments tilted only slightly away from the ray.
            origin_perpendicular = _float_representation_cross(direction, origin_offset)
            numerator = _float_representation_dot(perpendicular, origin_perpendicular)
            segment_parameter =
                _float_representation_ratio(numerator, denominator)
        else
            # Parallel: the segment end farthest along the ray, as three.js
            # `Ray.distanceSqToSegment` does (Ray.js:274-277).
            along = _float_representation_dot(direction, segment)
            segment_parameter = along.mantissa < zero(T) ? zero(T) : one(T)
        end
        segment_parameter =
            clamp(segment_parameter, zero(T), one(T))
    else
        segment_parameter = zero(T)
    end

    segment_point = line3_at(Line3(a, b), segment_parameter)
    ray_offset = _float_vector_difference(o, segment_point)
    ray_parameter = _float_representation_ratio(
        _float_representation_dot(ray_offset, direction),
        direction_squared,
    )
    if ray_parameter < zero(T)
        ray_parameter = zero(T)
        if segment_squared.nonzero
            segment_offset =
                _float_representation_dot(segment, origin_offset)
            segment_parameter = clamp(
                _float_representation_ratio(
                    segment_offset, segment_squared),
                zero(T),
                one(T),
            )
            segment_point = line3_at(Line3(a, b), segment_parameter)
            ray_offset = _float_vector_difference(o, segment_point)
        end
    end
    distance = _ray_residual_distance(
        ray_offset, direction, ray_parameter)
    return (ray_parameter, distance, segment_point)
end

# three.js Mesh.raycast culls in the object's local space. Triangles are tested
# here in world space, where a mirroring (negative-determinant) transform
# reverses the winding, so the culled side must be swapped to match.
@inline function _raycast_world_side(side::Symbol, world::Mat4)
    side === :double && return side
    _mat4_linear_orientation_sign(world) < 0 || return side
    return side === :front ? :back : :front
end

# Exact power-of-two rescaling. `ldexp` on each component stays exact where a
# multiplier ldexp(1.0, k) would overflow (k > 1023, i.e. subnormal inputs).
@inline _hit_ldexp(v::Vec3{Float64}, k::Int) =
    Vec3(ldexp(v.x, k), ldexp(v.y, k), ldexp(v.z, k))

@inline _hit_max_abs(v::Vec3{Float64}) = max(abs(v.x), abs(v.y), abs(v.z))

# three.js Triangle.getInterpolatedAttribute for flat attribute storage.
@inline function _hit_interpolate2(data::AbstractVector, stride::Int, i1::Int,
                                   i2::Int, i3::Int, w::Vec3{Float64})
    b1 = (i1 - 1) * stride
    b2 = (i2 - 1) * stride
    b3 = (i3 - 1) * stride
    return @inbounds Vec2(
        Float64(data[b1 + 1]) * w.x + Float64(data[b2 + 1]) * w.y + Float64(data[b3 + 1]) * w.z,
        Float64(data[b1 + 2]) * w.x + Float64(data[b2 + 2]) * w.y + Float64(data[b3 + 2]) * w.z)
end

@inline function _hit_interpolate_attribute2(attribute::BufferAttribute, i1::Int, i2::Int,
                                             i3::Int, w::Vec3{Float64})
    data = attribute.data
    stride = attribute.item_size
    data isa Vector{Float64} && return _hit_interpolate2(data, stride, i1, i2, i3, w)
    data isa Vector{Float32} && return _hit_interpolate2(data, stride, i1, i2, i3, w)
    return _hit_interpolate2(data, stride, i1, i2, i3, w)
end

@inline function _hit_interpolate3(data::AbstractVector, i1::Int, i2::Int,
                                   i3::Int, w::Vec3{Float64})
    b1 = 3i1 - 3
    b2 = 3i2 - 3
    b3 = 3i3 - 3
    return @inbounds Vec3(
        Float64(data[b1 + 1]) * w.x + Float64(data[b2 + 1]) * w.y + Float64(data[b3 + 1]) * w.z,
        Float64(data[b1 + 2]) * w.x + Float64(data[b2 + 2]) * w.y + Float64(data[b3 + 2]) * w.z,
        Float64(data[b1 + 3]) * w.x + Float64(data[b2 + 3]) * w.y + Float64(data[b3 + 3]) * w.z)
end

# (c - b) × (a - b) with the edges rescaled by a common power of two, so the
# product neither overflows nor underflows at extreme coordinates. Only its
# direction is used.
@inline function _hit_scaled_face_cross(a::Vec3{Float64}, b::Vec3{Float64},
                                        c::Vec3{Float64})
    e1 = c - b
    e2 = a - b
    magnitude = max(_hit_max_abs(e1), _hit_max_abs(e2))
    (isfinite(magnitude) && magnitude > 0.0) || return Vec3(0.0, 0.0, 0.0)
    k = -exponent(magnitude)
    return cross(_hit_ldexp(e1, k), _hit_ldexp(e2, k))
end

# three.js Triangle.getNormal: normalize((c - b) × (a - b)), zero if degenerate.
@inline _hit_triangle_normal(a::Vec3{Float64}, b::Vec3{Float64}, c::Vec3{Float64}) =
    _hit_unit(_hit_scaled_face_cross(a, b, c))

# Unit vector along `v`, zero for a zero or non-finite `v`. The exact
# power-of-two prescale keeps tiny and huge vectors from under/overflowing.
@inline function _hit_unit(v::Vec3{Float64})
    magnitude = _hit_max_abs(v)
    (isfinite(magnitude) && magnitude > 0.0) || return Vec3(0.0, 0.0, 0.0)
    w = _hit_ldexp(v, -exponent(magnitude))
    return w / sqrt(dot(w, w))
end

# Hit record for triangle `face` of `geo` (vertices i1, i2, i3), mirroring
# three.js checkGeometryIntersection (src/objects/Mesh.js). `a, b, c` are the
# world-space vertices that were intersected and `m` maps the object's local
# space to world. `local_triangle` holds the local vertices when known;
# otherwise (posed skins) the local face normal is pulled back from world
# space through `m`, since (M e₁) × (M e₂) = det(M) M⁻ᵀ (e₁ × e₂).
function _triangle_intersection(obj, distance::Float64, rc::Raycaster,
                                face::Int, instance_id, geo::BufferGeometry,
                                i1::Int, i2::Int, i3::Int, a::Vec3{Float64},
                                b::Vec3{Float64}, c::Vec3{Float64},
                                weights::Vec3{Float64}, local_triangle,
                                m::Mat4{Float64})
    o = rc.ray.origin
    d = rc.ray.direction
    point = o + d * distance
    n = geo.n_vertices
    uv = length(geo.uvs) >= 2n ? _hit_interpolate2(geo.uvs, 2, i1, i2, i3, weights) : nothing
    uv1_attribute = _uv2_attribute(geo)
    # Attributes are stored with an abstract element type; the barrier keeps
    # the interpolated value concrete instead of boxing it.
    uv1 = uv1_attribute === nothing ? nothing :
          _hit_interpolate_attribute2(uv1_attribute, i1, i2, i3, weights)::Vec2{Float64}
    if local_triangle === nothing
        e = m.e
        world_normal = _hit_scaled_face_cross(a, b, c)
        pulled = Vec3(e[1] * world_normal.x + e[2] * world_normal.y + e[3] * world_normal.z,
                      e[5] * world_normal.x + e[6] * world_normal.y + e[7] * world_normal.z,
                      e[9] * world_normal.x + e[10] * world_normal.y + e[11] * world_normal.z)
        pulled = _mat4_linear_orientation_sign(m) < 0 ? -pulled : pulled
        face_normal = _hit_unit(pulled)
    else
        la, lb, lc = local_triangle
        face_normal = _hit_triangle_normal(la, lb, lc)
    end
    normal = nothing
    if length(geo.normals) >= 3n
        interpolated = _hit_interpolate3(geo.normals, i1, i2, i3, weights)
        local_direction = mat4_transform_direction(mat4_inverse(m), d)
        normal = dot(interpolated, local_direction) > 0.0 ? -interpolated : interpolated
    end
    return Intersection(distance, point, obj, face, instance_id, (i1, i2, i3),
                        face_normal, normal, uv, uv1, weights, nothing)
end

# three.js r186 Ray.intersectTriangle (src/math/Ray.js): the watertight test of
# Woop, Benthin and Wald (JCGT 2(1), 2013). The shear makes an edge shared by
# two triangles evaluate identically for both, so a ray through an edge or a
# corner hits instead of slipping between them, and edges are inclusive.
# Returns the ray parameter `t >= 0` and barycentric weights, or `nothing`. `side`
# culls like three.js checkIntersection: `:front` passes (a, b, c) with
# backface culling, `:back` passes (c, b, a) with culling, `:double` neither.
@inline function _ray_triangle_watertight(origin::Vec3{Float64}, dir::Vec3{Float64},
                                          a::Vec3{Float64}, b::Vec3{Float64},
                                          c::Vec3{Float64}, side::Symbol)
    if side === :back
        hit = _ray_triangle_watertight(origin, dir, c, b, a, true)
        hit === nothing && return nothing
        t, weights = hit
        return t, Vec3(weights.z, weights.y, weights.x)
    end
    return _ray_triangle_watertight(origin, dir, a, b, c, side === :front)
end

@inline function _ray_triangle_watertight(origin::Vec3{Float64}, dir::Vec3{Float64},
                                          a::Vec3{Float64}, b::Vec3{Float64},
                                          c::Vec3{Float64}, backface_culling::Bool)
    # The test is homogeneous in the vertex offsets (u, v, w are quadratic,
    # t_scaled cubic, t linear), so offsets are rescaled by an exact power of
    # two that keeps the products clear of overflow and underflow; the result
    # equals three.js's arithmetic wherever that does not overflow.
    shift = 0
    reach = max(_hit_max_abs(a), _hit_max_abs(b), _hit_max_abs(c),
                _hit_max_abs(origin))
    isfinite(reach) || return nothing
    if reach > 0x1p1020
        a = _hit_ldexp(a, -4); b = _hit_ldexp(b, -4); c = _hit_ldexp(c, -4)
        origin = _hit_ldexp(origin, -4)
        shift = 4
    end
    ao = a - origin
    bo = b - origin
    co = c - origin
    span = max(_hit_max_abs(ao), _hit_max_abs(bo), _hit_max_abs(co))
    span > 0.0 || return nothing
    k = exponent(span)
    ao = _hit_ldexp(ao, -k); bo = _hit_ldexp(bo, -k); co = _hit_ldexp(co, -k)
    shift += k
    dx, dy, dz = dir.x, dir.y, dir.z
    adx, ady, adz = abs(dx), abs(dy), abs(dz)
    # Project along the dominant direction axis kz; kx and ky swap when that
    # component is negative so the winding is preserved.
    if adx >= ady && adx >= adz
        dkz = dx; akz = ao.x; bkz = bo.x; ckz = co.x
        if dx >= 0.0
            dkx = dy; dky = dz
            akx = ao.y; aky = ao.z; bkx = bo.y; bky = bo.z; ckx = co.y; cky = co.z
        else
            dkx = dz; dky = dy
            akx = ao.z; aky = ao.y; bkx = bo.z; bky = bo.y; ckx = co.z; cky = co.y
        end
    elseif ady >= adz
        dkz = dy; akz = ao.y; bkz = bo.y; ckz = co.y
        if dy >= 0.0
            dkx = dz; dky = dx
            akx = ao.z; aky = ao.x; bkx = bo.z; bky = bo.x; ckx = co.z; cky = co.x
        else
            dkx = dx; dky = dz
            akx = ao.x; aky = ao.z; bkx = bo.x; bky = bo.z; ckx = co.x; cky = co.z
        end
    else
        dkz = dz; akz = ao.z; bkz = bo.z; ckz = co.z
        if dz >= 0.0
            dkx = dx; dky = dy
            akx = ao.x; aky = ao.y; bkx = bo.x; bky = bo.y; ckx = co.x; cky = co.y
        else
            dkx = dy; dky = dx
            akx = ao.y; aky = ao.x; bkx = bo.y; bky = bo.x; ckx = co.y; cky = co.x
        end
    end
    dkz == 0.0 && return nothing
    sx = dkx / dkz
    sy = dky / dkz
    sz = 1.0 / dkz
    ax = akx - sx * akz; ay = aky - sy * akz
    bx = bkx - sx * bkz; by = bky - sy * bkz
    cx = ckx - sx * ckz; cy = cky - sy * ckz
    # Each of u, v, w (hence det and t_scaled) is a sum of products of one
    # sheared x and one sheared y coordinate, and t_scaled is linear in the
    # z coordinates. Rescaling the x, y or z coordinates alone by an exact
    # power of two therefore leaves t unchanged (z by the factor tracked in
    # `shift`). After the span normalization a coordinate set far below 1
    # (under 2^-300) means a triangle far thinner along that axis than its
    # extent along the others; it is rescaled so u, v, w and t_scaled cannot
    # underflow to a spurious det == 0 or t == 0. Ordinary inputs never take
    # these branches, so their arithmetic is three.js's.
    x_reach = max(abs(ax), abs(bx), abs(cx))
    if 0.0 < x_reach < 0x1p-300
        j = -exponent(x_reach)
        ax = ldexp(ax, j); bx = ldexp(bx, j); cx = ldexp(cx, j)
    end
    y_reach = max(abs(ay), abs(by), abs(cy))
    if 0.0 < y_reach < 0x1p-300
        j = -exponent(y_reach)
        ay = ldexp(ay, j); by = ldexp(by, j); cy = ldexp(cy, j)
    end
    z_reach = max(abs(akz), abs(bkz), abs(ckz))
    if 0.0 < z_reach < 0x1p-300
        j = -exponent(z_reach)
        akz = ldexp(akz, j); bkz = ldexp(bkz, j); ckz = ldexp(ckz, j)
        shift -= j
    end
    u = cx * by - cy * bx
    v = ax * cy - ay * cx
    w = bx * ay - by * ax
    if backface_culling
        (u < 0.0 || v < 0.0 || w < 0.0) && return nothing
    else
        ((u < 0.0 || v < 0.0 || w < 0.0) && (u > 0.0 || v > 0.0 || w > 0.0)) &&
            return nothing
    end
    det = u + v + w
    det == 0.0 && return nothing
    t_scaled = sz * (u * akz + v * bkz + w * ckz)
    (det > 0.0 ? t_scaled < 0.0 : t_scaled > 0.0) && return nothing
    t = ldexp(t_scaled / det, shift)
    isfinite(t) || return nothing
    # The projected edge areas already carry the barycentric weights,
    # including for triangles too thin for a dot-product determinant.
    return t, Vec3(u / det, v / det, w / det)
end

# The ray in the local space of the affine world matrix `m`, as three.js
# Mesh.raycast does (`ray.applyMatrix4(matrixWorld.invert())`): returns
# `(origin, direction)`, `nothing` when `m` is projective (the caller then
# intersects in world space, where a projective map still carries triangles to
# triangles), or `missing` when `m` is singular (three.js inverts it to the
# zero matrix and finds no hits). The origin is mapped as M⁻¹(o - t), which
# subtracts the translation before the linear map, so a ray near a hugely
# translated object keeps its local precision. The direction is not
# normalized: only hit points, never ray parameters, leave the local frame.
@inline function _raycast_local_ray(rc::Raycaster, m::Mat4{Float64})
    e = m.e
    (e[4] == 0.0 && e[8] == 0.0 && e[12] == 0.0 && e[16] == 1.0) || return nothing
    inverse = mat4_inverse(m).e
    o = rc.ray.origin - Vec3(e[13], e[14], e[15])
    d = rc.ray.direction
    origin = Vec3(inverse[1] * o.x + inverse[5] * o.y + inverse[9] * o.z,
                  inverse[2] * o.x + inverse[6] * o.y + inverse[10] * o.z,
                  inverse[3] * o.x + inverse[7] * o.y + inverse[11] * o.z)
    direction = Vec3(inverse[1] * d.x + inverse[5] * d.y + inverse[9] * d.z,
                     inverse[2] * d.x + inverse[6] * d.y + inverse[10] * d.z,
                     inverse[3] * d.x + inverse[7] * d.y + inverse[11] * d.z)
    (_finite_vec3(origin) && _finite_vec3(direction) &&
     _hit_max_abs(direction) > 0.0) || return missing
    return origin, direction
end

# Lateral pre-filter for a local-space ray: the planes are built from the
# unit local direction and the vertices are classified untransformed.
function _raycast_local_lateral_codes!(rc::Raycaster, geo::BufferGeometry,
                                       positions, origin::Vec3{Float64},
                                       direction::Vec3{Float64})
    unit = _hit_unit(direction)
    filter = _ray_lateral_filter(origin, unit, Mat4{Float64}(), 0.0)
    return _ray_lateral_codes!(rc, geo, positions, filter)
end

# Triangles of `geo` (vertex `positions` or the geometry's own) under the
# object-to-world matrix `m`, culled by material `side` in local space like
# three.js Mesh._computeIntersections/checkIntersection (src/objects/Mesh.js):
# the hit is found on the local triangle, mapped back to world space, and its
# distance is measured there from the world ray origin.
function _raycast_triangles!(hits::Vector{Intersection}, rc::Raycaster, obj,
                             geo::BufferGeometry, positions, m::Mat4{Float64},
                             side::Symbol, instance_id)
    local_ray = _raycast_local_ray(rc, m)
    local_ray === missing && return hits
    local_ray === nothing &&
        return _raycast_world_triangles!(hits, rc, obj, geo, positions, m,
                                         side, instance_id)
    lo, ld = local_ray
    world_step = mat4_transform_direction(m, ld)
    codes = _raycast_local_lateral_codes!(rc, geo, positions, lo, ld)
    @inbounds for fi in _draw_face_range(geo)
        i1, i2, i3 = get_face(geo, fi)
        _ray_lateral_rejects(codes, i1, i2, i3) && continue
        a = _geometry_vertex(geo, positions, i1)
        b = _geometry_vertex(geo, positions, i2)
        c = _geometry_vertex(geo, positions, i3)
        hit = _ray_triangle_watertight(lo, ld, a, b, c, side)
        hit === nothing && continue
        t, weights = hit
        local_point = lo + ld * t
        point = mat4_transform_point(m, local_point)
        # three.js measures |point - origin|; the world step M·(ld t) is that
        # same vector without the cancellation of two far-from-zero points.
        distance = t * norm(world_step)
        rc.near <= distance <= rc.far || continue
        push!(hits, _local_triangle_intersection(obj, distance, point,
                                                 weights, ld, fi,
                                                 instance_id, geo, i1, i2, i3,
                                                 a, b, c))
    end
    return hits
end

# World-space fallback for projective matrices, which do not map a ray
# direction through `mat4_transform_direction`.
function _raycast_world_triangles!(hits::Vector{Intersection}, rc::Raycaster,
                                   obj, geo::BufferGeometry, positions,
                                   m::Mat4{Float64}, side::Symbol, instance_id)
    o = rc.ray.origin; d = rc.ray.direction
    world_side = _raycast_world_side(side, m)
    @inbounds for fi in _draw_face_range(geo)
        i1, i2, i3 = get_face(geo, fi)
        la = _geometry_vertex(geo, positions, i1)
        lb = _geometry_vertex(geo, positions, i2)
        lc = _geometry_vertex(geo, positions, i3)
        a = mat4_transform_point(m, la)
        b = mat4_transform_point(m, lb)
        c = mat4_transform_point(m, lc)
        hit = _ray_triangle_watertight(o, d, a, b, c, world_side)
        hit === nothing && continue
        t, weights = hit
        rc.near <= t <= rc.far || continue
        push!(hits, _triangle_intersection(obj, t, rc, fi, instance_id, geo,
                                           i1, i2, i3, a, b, c, weights,
                                           (la, lb, lc), m))
    end
    return hits
end

# Hit record for a local-space triangle hit (three.js checkGeometryIntersection):
# barycentric weights, face normal and the ray-facing interpolated normal all
# come from the local triangle and the local ray direction `ld`.
function _local_triangle_intersection(obj, distance::Float64, point::Vec3{Float64},
                                      weights::Vec3{Float64}, ld::Vec3{Float64},
                                      face::Int, instance_id, geo::BufferGeometry,
                                      i1::Int, i2::Int, i3::Int, a::Vec3{Float64},
                                      b::Vec3{Float64}, c::Vec3{Float64})
    n = geo.n_vertices
    uv = length(geo.uvs) >= 2n ? _hit_interpolate2(geo.uvs, 2, i1, i2, i3, weights) : nothing
    uv1_attribute = _uv2_attribute(geo)
    # Attributes are stored with an abstract element type; the barrier keeps
    # the interpolated value concrete instead of boxing it.
    uv1 = uv1_attribute === nothing ? nothing :
          _hit_interpolate_attribute2(uv1_attribute, i1, i2, i3, weights)::Vec2{Float64}
    face_normal = _hit_triangle_normal(a, b, c)
    normal = nothing
    if length(geo.normals) >= 3n
        interpolated = _hit_interpolate3(geo.normals, i1, i2, i3, weights)
        normal = dot(interpolated, ld) > 0.0 ? -interpolated : interpolated
    end
    return Intersection(distance, point, obj, face, instance_id, (i1, i2, i3),
                        face_normal, normal, uv, uv1, weights, nothing)
end

@inline function _raycast_morph_positions(rc::Raycaster, obj, geo::BufferGeometry)
    return _object_morph_positions(obj, geo, rc.morph_positions)
end

@inline function _raycast_skinned_vertex(sm::SkinnedMesh, geo::BufferGeometry,
                                         mats, morphed, vi::Int)
    p0 = morphed === nothing ? get_vertex(geo, vi) : morphed[vi]
    return _skin_position(mats, sm.skin_indices[vi], sm.skin_weights[vi], p0)
end

# Lateral pre-filter. Two orthogonal planes contain the ray; a primitive whose
# vertices all lie beyond the same plane by more than `pad` plus a rounding
# margin cannot meet the ray, so the exact test is skipped for it. The planes
# are pulled back through the affine matrix `m` (u = (Mᵀn)·p + n·(t - o)), so
# local vertices are classified without a world transform. The margin is 1e-9
# relative to the coordinate magnitudes involved, many orders above the
# rounding error of either computation, so the filter never rejects anything
# the exact test could accept; non-finite values disable it.
struct _RayLateralFilter
    au::Vec3{Float64}
    bu::Float64
    av::Vec3{Float64}
    bv::Float64
    linear_scale::Float64   # largest |entry| of the linear part of `m`
    offset_scale::Float64   # |translation|₁ + |ray origin|₁
    pad::Float64            # pick radius for points and lines, zero for triangles
end

_ray_lateral_filter(rc::Raycaster, m::Mat4{Float64}, pad::Float64) =
    _ray_lateral_filter(rc.ray.origin, rc.ray.direction, m, pad)

# `d` must be a unit vector.
function _ray_lateral_filter(o::Vec3{Float64}, d::Vec3{Float64},
                             m::Mat4{Float64}, pad::Float64)
    e = m.e
    (e[4] == 0.0 && e[8] == 0.0 && e[12] == 0.0 && e[16] == 1.0) || return nothing
    ax, ay, az = abs(d.x), abs(d.y), abs(d.z)
    helper = ax <= ay && ax <= az ? Vec3(1.0, 0.0, 0.0) :
             ay <= az ? Vec3(0.0, 1.0, 0.0) : Vec3(0.0, 0.0, 1.0)
    nu = normalize(cross(d, helper))
    nv = cross(d, nu)
    c1 = Vec3(e[1], e[2], e[3])
    c2 = Vec3(e[5], e[6], e[7])
    c3 = Vec3(e[9], e[10], e[11])
    t = Vec3(e[13], e[14], e[15])
    relative = t - o
    au = Vec3(dot(c1, nu), dot(c2, nu), dot(c3, nu))
    av = Vec3(dot(c1, nv), dot(c2, nv), dot(c3, nv))
    bu = dot(relative, nu)
    bv = dot(relative, nv)
    linear_scale = max(abs(e[1]), abs(e[2]), abs(e[3]), abs(e[5]), abs(e[6]),
                       abs(e[7]), abs(e[9]), abs(e[10]), abs(e[11]))
    offset_scale = abs(t.x) + abs(t.y) + abs(t.z) + abs(o.x) + abs(o.y) + abs(o.z)
    (_finite_vec3(au) && _finite_vec3(av) && isfinite(bu) && isfinite(bv) &&
     isfinite(linear_scale) && isfinite(offset_scale)) || return nothing
    return _RayLateralFilter(au, bu, av, bv, linear_scale, offset_scale, pad)
end

# Bit set of the half-spaces (u > s, u < -s, v > s, v < -s) holding `p`; a
# primitive is beyond a plane when the codes of all its vertices share a bit.
@inline function _ray_lateral_code(f::_RayLateralFilter, p::Vec3{Float64})
    u = dot(f.au, p) + f.bu
    v = dot(f.av, p) + f.bv
    slack = f.pad + 1.0e-9 * (f.pad + f.offset_scale +
                              f.linear_scale * (abs(p.x) + abs(p.y) + abs(p.z)))
    (isfinite(u) && isfinite(v) && isfinite(slack)) || return 0x00
    return (u > slack ? 0x01 : 0x00) | (u < -slack ? 0x02 : 0x00) |
           (v > slack ? 0x04 : 0x00) | (v < -slack ? 0x08 : 0x00)
end

# Codes for every vertex of `geo` (optionally morphed); `nothing` when the
# filter is unavailable for this matrix.
_ray_lateral_codes!(rc::Raycaster, geo::BufferGeometry, positions,
                    m::Mat4{Float64}, pad::Float64) =
    _ray_lateral_codes!(rc, geo, positions,
                        _ray_lateral_filter(rc, m, pad))

function _ray_lateral_codes!(rc::Raycaster, geo::BufferGeometry, positions,
                             filter::Union{Nothing,_RayLateralFilter})
    filter === nothing && return nothing
    codes = rc.vertex_codes
    n = geo.n_vertices
    length(codes) < n && resize!(codes, n)
    @inbounds for vi in 1:n
        codes[vi] = _ray_lateral_code(filter, _geometry_vertex(geo, positions, vi))
    end
    return codes
end

@inline _ray_lateral_rejects(::Nothing, i1::Int, i2::Int, i3::Int) = false
@inline _ray_lateral_rejects(codes::Vector{UInt8}, i1::Int, i2::Int, i3::Int) =
    @inbounds((codes[i1] & codes[i2] & codes[i3]) != 0x00)
@inline _ray_lateral_rejects(::Nothing, i1::Int, i2::Int) = false
@inline _ray_lateral_rejects(codes::Vector{UInt8}, i1::Int, i2::Int) =
    @inbounds((codes[i1] & codes[i2]) != 0x00)

# Build the world-space ray through normalized device coords (x,y ∈ [-1,1]).
function _camera_ray(camera::PerspectiveCamera, ndc_x, ndc_y)
    inv_vp = mat4_inverse(projection_matrix(camera) * view_matrix(camera))
    # NDC z=1 is the point at infinity when the perspective far plane is
    # infinite. Any finite interior depth lies on the same camera ray; 0.5
    # stays inside the clip interval and remains finite for both far modes.
    point = mat4_transform_point(inv_vp, Vec3(ndc_x, ndc_y, 0.5))
    origin = _raycaster_vec3(
        _camera_world_position(camera), "origin")
    return Ray(origin, _raycaster_direction(point - origin))
end

function _camera_ray(camera::AbstractCamera, ndc_x, ndc_y)
    projection = projection_matrix(camera)
    inv_vp = mat4_inverse(projection * view_matrix(camera))
    p_near = mat4_transform_point(inv_vp, Vec3(ndc_x, ndc_y, -1.0))
    p_far  = mat4_transform_point(inv_vp, Vec3(ndc_x, ndc_y, 1.0))
    # Orthographic rays share no apex; three.js Raycaster.setFromCamera puts
    # the origin in the camera plane by unprojecting NDC z =
    # projectionMatrix.elements[14] (view-space z = 0), so surfaces between the
    # camera and its near plane are hit too and distances start at the camera.
    origin = mat4_transform_point(inv_vp, Vec3(ndc_x, ndc_y, mat4_get(projection, 3, 4)))
    Ray(_raycaster_vec3(origin, "origin"), _raycaster_direction(p_far - p_near))
end

"""Aim through screen NDC `(x,y)` and retain the camera for sprite picking."""
function set_from_camera!(rc::Raycaster, camera::AbstractCamera, ndc_x, ndc_y)
    x = Float64(ndc_x)
    y = Float64(ndc_y)
    isfinite(x) && isfinite(y) ||
        throw(ArgumentError("set_from_camera! NDC coordinates must be finite"))
    rc.ray = _camera_ray(camera, x, y)
    rc.camera = camera
    return rc
end

# Conservative bounding-sphere rejection (three.js tests geometry.boundingSphere
# before any primitive). The sphere encloses the vertex AABB; any non-finite or
# non-affine quantity disables the shortcut instead of risking a missed hit.
function _raycast_local_bounds(geo::BufferGeometry, morphed_positions)
    n = geo.n_vertices
    n > 0 || return Vec3(NaN, NaN, NaN), Vec3(NaN, NaN, NaN)
    lo = hi = _geometry_vertex(geo, morphed_positions, 1)
    @inbounds for i in 2:n
        p = _geometry_vertex(geo, morphed_positions, i)
        lo = Vec3(min(lo.x, p.x), min(lo.y, p.y), min(lo.z, p.z))
        hi = Vec3(max(hi.x, p.x), max(hi.y, p.y), max(hi.z, p.z))
    end
    half = (hi - lo) * 0.5
    return lo + half, half
end

_raycast_bounds_miss(rc::Raycaster, geo::BufferGeometry, morphed_positions,
                     wm::Mat4, pad::Float64) =
    _raycast_bounds_miss(rc, _raycast_local_bounds(geo, morphed_positions), wm, pad)

function _raycast_bounds_miss(rc::Raycaster, bounds::NTuple{2,Vec3{Float64}},
                              wm::Mat4, pad::Float64)
    e = wm.e
    (e[4] == 0.0 && e[8] == 0.0 && e[12] == 0.0 && e[16] == 1.0) || return false
    local_center, half = bounds
    _finite_vec3(local_center) && _finite_vec3(half) || return false
    scale = _mat4_linear_max_scale(wm)
    center = mat4_transform_point(wm, local_center)
    radius = norm(half) * scale + pad
    origin = rc.ray.origin
    magnitude = norm(center) + norm(local_center) * scale + hypot(e[13], e[14], e[15])
    reach = radius + 1.0e-9 * (radius + norm(center - origin) + magnitude)
    isfinite(reach) && _finite_vec3(center) || return false
    _, gap = _ray_point_distance(origin, rc.ray.direction, center)
    return isfinite(gap) && gap > reach
end

function _raycast_points!(hits,rc::Raycaster,obj,geo::BufferGeometry,wm::Mat4,
                            morphed_positions,instance_id=nothing,bounds=nothing)
    o,d = rc.ray.origin,rc.ray.direction
    thr = rc.point_threshold
    bounds === nothing && (bounds = _raycast_local_bounds(geo, morphed_positions))
    _raycast_bounds_miss(rc, bounds, wm, thr) && return hits
    filter = _ray_lateral_filter(rc, wm, thr)
    @inbounds for entry in _draw_entry_range(geo)
        vi = _draw_vertex_index(geo, entry)
        local_point = _geometry_vertex(geo, morphed_positions, vi)
        filter === nothing || _ray_lateral_code(filter, local_point) == 0x00 || continue
        p = mat4_transform_point(wm, local_point)
        t, dist = _ray_point_distance(o, d, p)
        if dist < thr && rc.near <= t <= rc.far
            # Hit location is the closest ray point (three.js Points testPoint);
            # face_index = vertex index.
            push!(hits, Intersection(t, o + d * t, obj, vi, instance_id,
                                     nothing, nothing, nothing, nothing, nothing,
                                     nothing, dist))
        end
    end
    return hits
end

function _raycast_lines!(hits,rc::Raycaster,obj,geo::BufferGeometry,wm::Mat4,
                           morphed_positions,mode::Symbol,instance_id=nothing,bounds=nothing)
    o,d = rc.ray.origin,rc.ray.direction
    thr = rc.line_threshold
    # LineSegments: disjoint pairs. LineObject: consecutive vertices.
    # LineLoop closes the final vertex back to the first, matching three.js.
    step = mode === :lines ? 2 : 1
    entries = _draw_entry_range(geo)
    isempty(entries) && return hits
    bounds === nothing && (bounds = _raycast_local_bounds(geo, morphed_positions))
    _raycast_bounds_miss(rc, bounds, wm, thr) && return hits
    codes = _ray_lateral_codes!(rc, geo, morphed_positions, wm, thr)
    first_entry = first(entries)
    last_entry = last(entries)
    @inbounds for entry in first_entry:step:(last_entry - 1)
        vi1 = _draw_vertex_index(geo, entry)
        vi2 = _draw_vertex_index(geo, entry + 1)
        _ray_lateral_rejects(codes, vi1, vi2) && continue
        a = mat4_transform_point(wm, _geometry_vertex(geo, morphed_positions, vi1))
        b = mat4_transform_point(wm, _geometry_vertex(geo, morphed_positions, vi2))
        t, dist, seg_pt = _ray_segment_distance(o, d, a, b)
        if dist <= thr && rc.near <= t <= rc.far
            # face_index = the segment's first draw entry, which three.js
            # reports as `index: i` (Line.js checkIntersection); it is the
            # start vertex for non-indexed geometry.
            push!(hits, Intersection(t, seg_pt, obj, entry, instance_id))
        end
    end
    # three.js Line.raycast tests a LineLoop's closing segment (last entry back
    # to the first) for any non-empty range, including one or two vertices.
    if mode === :line_loop
        vi1 = _draw_vertex_index(geo, last_entry)
        vi2 = _draw_vertex_index(geo, first_entry)
        _ray_lateral_rejects(codes, vi1, vi2) && return hits
        a = mat4_transform_point(wm, _geometry_vertex(geo, morphed_positions, vi1))
        b = mat4_transform_point(wm, _geometry_vertex(geo, morphed_positions, vi2))
        t, dist, seg_pt = _ray_segment_distance(o, d, a, b)
        if dist <= thr && rc.near <= t <= rc.far
            push!(hits, Intersection(t, seg_pt, obj, last_entry, instance_id))
        end
    end
    return hits
end

# The camera and material fields are abstractly typed, so the quad is built
# behind a call that dispatches on both. The world matrix reaches that call through
# the raycaster's matrix stack: an isbits Mat4 passed through dynamic dispatch
# would be boxed for every sprite.
function _raycast_sprite!(hits,rc::Raycaster,obj::Sprite,wm::Mat4)
    camera = rc.camera
    camera === nothing && throw(ArgumentError(
        "Sprite picking requires a camera; call set_from_camera! or pass camera to Raycaster"))
    _validate_sprite_center(obj,"Sprite raycast")
    _validate_material_parameters(obj.material)
    push!(rc.worlds, convert(Mat4{Float64}, wm))
    try
        _raycast_sprite_quad!(hits, rc, obj, obj.material, camera)
    finally
        pop!(rc.worlds)
    end
    return hits
end

function _raycast_sprite_quad!(hits, rc::Raycaster, obj::Sprite, material,
                               camera::AbstractCamera)
    wm = @inbounds rc.worlds[end]
    a,b,c,d = _sprite_quad_corners(obj,material,camera,wm,view_matrix(camera))
    origin,direction = rc.ray.origin,rc.ray.direction
    first_hit = _ray_triangle_watertight(origin, direction, a, b, c, false)
    second_hit = _ray_triangle_watertight(origin, direction, a, c, d, false)
    first_hit !== nothing && first(first_hit) <= 1e-9 && (first_hit = nothing)
    second_hit !== nothing && first(second_hit) <= 1e-9 && (second_hit = nothing)
    use_first = first_hit !== nothing &&
                (second_hit === nothing || first(first_hit) <= first(second_hit))
    hit = use_first ? first_hit : second_hit
    hit === nothing && return hits
    distance, weights = hit
    rc.near <= distance <= rc.far || return hits
    point = origin + direction * distance
    # a, b, c, d have corner UVs (0,0), (1,0), (1,1), (0,1).
    uv = use_first ? Vec2(weights.y + weights.z, weights.z) :
                    Vec2(weights.y, weights.y + weights.z)
    push!(hits, Intersection(distance, point, obj, 0, nothing, nothing, nothing,
                             nothing, uv, nothing, nothing, nothing))
    return hits
end

# Test a single object's own geometry against the ray, appending any hits to
# `hits`. Layers and visibility are already checked by the caller. Meshes and
# sprites use watertight triangle tests. Points use a per-vertex pick radius,
# and lines use a per-segment pick radius.
function _raycast_object!(hits::Vector{Intersection}, rc::Raycaster,
                          obj::AbstractObject3D, wm::Mat4{Float64})
    o = rc.ray.origin; d = rc.ray.direction
    obj isa InstancedMesh && _validate_instanced_mesh(obj, "raycast")
    if obj isa Mesh
        geo = _mesh_geometry(obj)
        _validate_triangle_geometry_indices(geo, "raycast")
        morphed_positions = _raycast_morph_positions(rc, obj, geo)
        _raycast_bounds_miss(rc, geo, morphed_positions, wm, 0.0) && return hits
        # Cull by material side like three.js Mesh.raycast (default :front).
        _raycast_triangles!(hits, rc, obj, geo, morphed_positions, wm,
                            material_side(_mesh_material(obj)), nothing)
    elseif obj isa InstancedMesh
        geo = _instanced_geometry(obj)
        triangle_mode = _instanced_triangle_drawable(obj)
        if triangle_mode
            _validate_triangle_geometry_indices(geo,"raycast")
        else
            _validate_indexed_geometry(geo,"raycast")
        end
        side = triangle_mode ? material_side(_instanced_material(obj)) : :double
        point_mode = _instanced_point_drawable(obj)
        bounds = _raycast_local_bounds(geo, nothing)
        @inbounds for (instance_index,im) in pairs(obj.instance_matrices)
            m = wm*im
            if triangle_mode
                _raycast_bounds_miss(rc, bounds, m, 0.0) && continue
                _raycast_triangles!(hits, rc, obj, geo, nothing, m, side,
                                    instance_index)
            elseif point_mode
                _raycast_points!(hits,rc,obj,geo,m,nothing,instance_index,bounds)
            else
                _raycast_lines!(hits,rc,obj,geo,m,nothing,obj.draw_mode,instance_index,bounds)
            end
        end
    elseif obj isa SkinnedMesh
        # Raycast the posed (skinned) geometry the rasterizer actually renders, so
        # a visibly-rendered skinned mesh is pickable (was silently skipped).
        geo = _skinned_buffer_geometry(obj)
        _validate_triangle_geometry_indices(geo, "raycast")
        _validate_skinned_mesh(obj, "SkinnedMesh")
        mats = _skinning_matrices!(rc.skinning_matrices, obj, :world)
        morphed_positions = _raycast_morph_positions(rc, obj, geo)
        side = _raycast_world_side(material_side(obj.material), wm)
        # Pose each vertex once (faces share vertices); skinned positions are
        # already in world space.
        posed = rc.skinned_positions
        resize!(posed, geo.n_vertices)
        @inbounds for vi in 1:geo.n_vertices
            posed[vi] = _raycast_skinned_vertex(obj, geo, mats, morphed_positions, vi)
        end
        codes = _ray_lateral_codes!(rc, geo, posed, Mat4{Float64}(), 0.0)
        @inbounds for fi in _draw_face_range(geo)
            i1, i2, i3 = get_face(geo, fi)
            _ray_lateral_rejects(codes, i1, i2, i3) && continue
            a = posed[i1]
            b = posed[i2]
            c = posed[i3]
            hit = _ray_triangle_watertight(o, d, a, b, c, side)
            hit === nothing && continue
            t, weights = hit
            rc.near <= t <= rc.far || continue
            push!(hits, _triangle_intersection(obj, t, rc, fi, nothing, geo,
                                               i1, i2, i3, a, b, c, weights,
                                               nothing, wm))
        end
    elseif obj isa PointsObject
        geo = _points_geometry(obj)
        _validate_indexed_geometry(geo,"raycast")
        morphed_positions = _raycast_morph_positions(rc,obj,geo)
        _raycast_points!(hits,rc,obj,geo,wm,morphed_positions)
    elseif obj isa LineObject || obj isa LineSegments || obj isa LineLoop
        geo = _line_geometry(obj)
        _validate_indexed_geometry(geo,"raycast")
        morphed_positions = _raycast_morph_positions(rc,obj,geo)
        mode = obj isa LineSegments ? :lines : obj isa LineLoop ? :line_loop : :line_strip
        _raycast_lines!(hits,rc,obj,geo,wm,morphed_positions,mode)
    elseif obj isa Sprite
        _raycast_sprite!(hits,rc,obj,wm)
    elseif obj isa LOD
        _raycast_lod!(hits,rc,obj,wm)
    end
    return hits
end

# three.js LOD.raycast: test only the level chosen for the ray-origin distance.
function _raycast_lod!(hits::Vector{Intersection}, rc::Raycaster, lod::LOD,
                       wm::Mat4{Float64})
    isempty(lod.levels) && return hits
    origin = Vec3(wm.e[13], wm.e[14], wm.e[15])
    level = lod_select(lod, min(distance(rc.ray.origin, origin), floatmax(Float64)))
    # The level is abstractly typed; its world matrix is computed behind the
    # dispatch, from the LOD matrix on the stack, so no Mat4 is boxed.
    push!(rc.worlds, wm)
    try
        _raycast_lod_level!(hits, rc, level)
    finally
        pop!(rc.worlds)
    end
    return hits
end

function _raycast_lod_level!(hits::Vector{Intersection}, rc::Raycaster,
                             level::AbstractObject3D)
    world = @inbounds(rc.worlds[end]) * compute_local_matrix(level)
    return _raycast_object!(hits, rc, level, world)
end

_raycast_object!(hits::Vector{Intersection}, rc::Raycaster, obj::AbstractObject3D) =
    _raycast_object!(hits, rc, obj, compute_world_matrix(obj))

# Parent world matrices live in a per-depth stack: passing an isbits Mat4
# through the dynamically dispatched child call would box it per object.
function _raycast_recursive_child!(hits::Vector{Intersection}, rc::Raycaster,
                                   child::AbstractObject3D,
                                   worlds::Vector{Mat4{Float64}}, depth::Int)
    child_world = @inbounds(worlds[depth]) * compute_local_matrix(child)
    return _raycast_recursive!(hits, rc, child, child_world, worlds, depth + 1)
end

function _raycast_recursive!(hits::Vector{Intersection}, rc::Raycaster,
                             obj::AbstractObject3D, world::Mat4{Float64},
                             worlds::Vector{Mat4{Float64}}=Mat4{Float64}[],
                             depth::Int=1)
    is_visible(obj) || return hits
    _layers_test_object(obj, rc.layers) && _raycast_object!(hits, rc, obj, world)
    children = get_children(obj)
    isempty(children) && return hits
    length(worlds) < depth && resize!(worlds, depth)
    @inbounds worlds[depth] = world
    for child in children
        is_visible(child) || continue
        _raycast_recursive_child!(hits, rc, child, worlds, depth)
    end
    return hits
end

function _raycast_recursive!(hits::Vector{Intersection}, rc::Raycaster,
                             obj::AbstractObject3D)
    return _raycast_recursive!(hits, rc, obj, compute_world_matrix(obj))
end

_intersection_distance_lt(a::Intersection, b::Intersection) =
    a.distance < b.distance

"""
    raycast(rc, root; recursive=true)

Intersect the ray with `root` and (when `recursive`) every descendant, returning
`Intersection`s sorted by distance (nearest first) and filtered to `[near, far]`.

Meshes use watertight triangle tests. `PointsObject` vertices and line
segments, including instanced draw modes, use the raycaster's
`point_threshold`/`line_threshold` pick radii (three.js `params.Points`/`Line`).
Instance hits carry a 1-based `instance_id`. Sprites use their camera-facing quad;
configure their camera with `set_from_camera!` or `Raycaster(...; camera=camera)`.
Objects whose layer mask shares no channel with `rc.layers` are skipped (their
children are still traversed when `recursive`). Invisible objects are skipped
hierarchically, matching the renderer: an object inside a `visible = false`
ancestor is not pickable. Like three.js `LOD.raycast`, an `LOD` itself tests the
level `lod_select` picks for the ray-origin distance; a recursive cast then also
visits the LOD's visible children, so that level can be reported twice.
"""
function raycast(rc::Raycaster, root::AbstractObject3D; recursive::Bool=true)
    _validate_raycaster!(rc)
    # Hits collect in the raycaster's scratch vector and are copied out at
    # their exact count: an Intersection is 256 bytes, and growing a fresh
    # vector by push! would reserve several of them even for a single hit.
    hits = rc.hits
    empty!(hits)
    try
        if recursive
            _visible_in_tree(root) &&
                _raycast_recursive!(hits, rc, root, compute_world_matrix(root),
                                    rc.worlds)
        else
            if _visible_in_tree(root) && _layers_test_object(root, rc.layers)
                _raycast_object!(hits, rc, root, compute_world_matrix(root))
            end
        end
        sort!(hits; lt=_intersection_distance_lt)
        return copy(hits)
    finally
        # Drop the scratch references so hit objects are not kept alive.
        empty!(hits)
    end
end

# ========================== Capsule and Octree ==========================
# three.js r186 examples/jsm/math/Capsule.js and examples/jsm/math/Octree.js.
# The geometric tests below repeat the three.js formulas operation by
# operation (Box3.intersectsTriangle, Ray.intersectBox/intersectTriangle,
# Triangle.getPlane/containsPoint, ...), so an octree built from the same
# triangles has the same subdivision and the same collision results.

"""
    Capsule(start=Vec3(0,0,0), finish=Vec3(0,1,0), radius=1.0)

Segment from `start` to `finish` swept by a sphere of `radius` (three.js
`Capsule`, examples/jsm/math/Capsule.js; three.js names the second point
`end`). Diff3D capsules are immutable values: [`capsule_translate`](@ref)
returns a new capsule, and three.js `set`, `copy` and `clone` are the
constructor and assignment. See [`capsule_center`](@ref) and
[`capsule_intersects_box`](@ref).
"""
struct Capsule{T<:Real}
    start::Vec3{T}
    finish::Vec3{T}
    radius::T
end

function Capsule(start::Vec3=Vec3(0.0, 0.0, 0.0), finish::Vec3=Vec3(0.0, 1.0, 0.0),
                 radius::Real=1.0)
    s, f = _promote_vec3s(start, finish)
    T = promote_type(typeof(s.x), typeof(radius))
    return Capsule{T}(convert(Vec3{T}, s), convert(Vec3{T}, f), convert(T, radius))
end

# Float64 copies of the query shapes the octree stores and compares.
_octree_f64(v::Vec3) = Vec3{Float64}(Float64(v.x), Float64(v.y), Float64(v.z))
_octree_f64(t::Triangle) = Triangle{Float64}(_octree_f64(t.a), _octree_f64(t.b), _octree_f64(t.c))
_octree_f64(b::Box3) = Box3{Float64}(_octree_f64(b.min), _octree_f64(b.max))
_octree_f64(r::Ray) = Ray{Float64}(_octree_f64(r.origin), _octree_f64(r.direction))
_octree_f64(s::BoundingSphere) = BoundingSphere{Float64}(_octree_f64(s.center), Float64(s.radius))
_octree_f64(c::Capsule) =
    Capsule{Float64}(_octree_f64(c.start), _octree_f64(c.finish), Float64(c.radius))

"""
    capsule_center(capsule) -> Vec3

Midpoint of the capsule's segment (three.js `Capsule.getCenter`).
"""
capsule_center(c::Capsule) =
    Vec3((c.finish.x + c.start.x) * 0.5, (c.finish.y + c.start.y) * 0.5,
         (c.finish.z + c.start.z) * 0.5)

"""
    capsule_translate(capsule, v) -> Capsule

The capsule moved by `v` (three.js `Capsule.translate`).
"""
capsule_translate(c::Capsule, v::Vec3) =
    Capsule(Vec3(c.start.x + v.x, c.start.y + v.y, c.start.z + v.z),
            Vec3(c.finish.x + v.x, c.finish.y + v.y, c.finish.z + v.z), c.radius)

# Capsule.js checkAABBAxis.
@inline _capsule_check_aabb_axis(p1x, p1y, p2x, p2y, minx, maxx, miny, maxy, radius) =
    (minx - p1x < radius || minx - p2x < radius) &&
    (p1x - maxx < radius || p2x - maxx < radius) &&
    (miny - p1y < radius || miny - p2y < radius) &&
    (p1y - maxy < radius || p2y - maxy < radius)

"""
    capsule_intersects_box(capsule, box::Box3) -> Bool

three.js `Capsule.intersectsBox`: a conservative test that the capsule's
segment, widened by its radius, overlaps `box` in each of the xy, xz and yz
projections. It can report an overlap for a capsule that only passes near a
box corner.
"""
function capsule_intersects_box(c::Capsule, box::Box3)
    s, e, r = c.start, c.finish, c.radius
    return _capsule_check_aabb_axis(s.x, s.y, e.x, e.y, box.min.x, box.max.x,
                                    box.min.y, box.max.y, r) &&
           _capsule_check_aabb_axis(s.x, s.z, e.x, e.z, box.min.x, box.max.x,
                                    box.min.z, box.max.z, r) &&
           _capsule_check_aabb_axis(s.y, s.z, e.y, e.z, box.min.y, box.max.y,
                                    box.min.z, box.max.z, r)
end

# Octree triangle: a reference, so a triangle shared by several cells is
# collected once, as three.js `indexOf` finds the same Triangle object, while
# two equal triangles added separately stay two triangles.
mutable struct _OctreeTriangle
    triangle::Triangle{Float64}
end

"""
    Octree(box=nothing)

Spatial index of world-space triangles for collision queries (three.js
`Octree`, examples/jsm/math/Octree.js). Fill it with
[`octree_from_graph_node`](@ref), or with [`octree_add_triangle!`](@ref)
followed by [`octree_build!`](@ref), then query it with
[`octree_ray_intersect`](@ref), [`octree_sphere_intersect`](@ref),
[`octree_capsule_intersect`](@ref) and [`octree_box_intersect`](@ref).

Building sets the cell `box` from the triangle `bounds` (its minimum lowered
by 0.01) and splits it into eight equal octants per level, keeping the
non-empty ones as `sub_trees` and splitting again an octant with more than
`triangles_per_leaf` (8) triangles while its level is below `max_level`
(16). An octant with only coincident copies of one triangle stays a leaf,
as does an octant whose bounds round to its parent's box. Two successive
splits that duplicate the entire triangle set across siblings also stop
subdivision of those copies. Queries still consider every triangle.
`layers` selects the meshes `octree_from_graph_node` reads. The fields
`box`, `bounds`, `layers`, `triangles_per_leaf`, `max_level` and `sub_trees`
are public; a cell's triangles are internal (three.js marks them private).
As in three.js, a cell's own `triangles_per_leaf` and `max_level` decide
whether its octants split, and the octants it creates start with the
defaults.
"""
mutable struct Octree
    box::Union{Nothing,Box3{Float64}}
    bounds::Box3{Float64}
    layers::Layers
    triangles_per_leaf::Int
    max_level::Int
    sub_trees::Vector{Octree}
    triangles::Vector{_OctreeTriangle}
end

Octree(box::Union{Nothing,Box3}=nothing) =
    Octree(box === nothing ? nothing : _octree_f64(box), Box3(), Layers(),
           8, 16, Octree[], _OctreeTriangle[])

function Base.show(io::IO, tree::Octree)
    print(io, "Octree(", length(tree.sub_trees), " sub-trees, ",
          length(tree.triangles), " triangles)")
end

@noinline _throw_octree(msg::AbstractString) = throw(ArgumentError(msg))

_octree_finite(v::Vec3) = isfinite(v.x) && isfinite(v.y) && isfinite(v.z)

"""
    octree_add_triangle!(octree, triangle::Triangle) -> octree

Add a world-space triangle to the root cell and grow `octree.bounds` by its
corners (three.js `Octree.addTriangle`). Call [`octree_build!`](@ref) after
the last one. The corners must be finite.
"""
function octree_add_triangle!(tree::Octree, tri::Triangle)
    t = _octree_f64(tri)
    (_octree_finite(t.a) && _octree_finite(t.b) && _octree_finite(t.c)) ||
        _throw_octree("octree_add_triangle!: triangle corners must be finite")
    b = tree.bounds
    tree.bounds = Box3(Vec3(min(b.min.x, t.a.x, t.b.x, t.c.x), min(b.min.y, t.a.y, t.b.y, t.c.y),
                            min(b.min.z, t.a.z, t.b.z, t.c.z)),
                       Vec3(max(b.max.x, t.a.x, t.b.x, t.c.x), max(b.max.y, t.a.y, t.b.y, t.c.y),
                            max(b.max.z, t.a.z, t.b.z, t.c.z)))
    push!(tree.triangles, _OctreeTriangle(t))
    return tree
end

"""
    octree_calc_box!(octree) -> octree

Set `octree.box` to `octree.bounds` with its minimum lowered by 0.01 on each
axis (three.js `Octree.calcBox`, which offsets "to account for regular
grid").
"""
function octree_calc_box!(tree::Octree)
    b = tree.bounds
    tree.box = Box3(Vec3(b.min.x - 0.01, b.min.y - 0.01, b.min.z - 0.01), b.max)
    return tree
end

# Box3.getCenter.
@inline function _octree_box_center(box::Box3)
    (box.max.x < box.min.x || box.max.y < box.min.y || box.max.z < box.min.z) &&
        return Vec3(0.0, 0.0, 0.0)
    return Vec3((box.min.x + box.max.x) * 0.5, (box.min.y + box.max.y) * 0.5,
                (box.min.z + box.max.z) * 0.5)
end

@inline _octree_sub(a::Vec3, b::Vec3) = Vec3(a.x - b.x, a.y - b.y, a.z - b.z)
@inline _octree_add(a::Vec3, b::Vec3) = Vec3(a.x + b.x, a.y + b.y, a.z + b.z)
@inline _octree_scale(a::Vec3, s) = Vec3(a.x * s, a.y * s, a.z * s)
@inline _octree_dot(a::Vec3, b::Vec3) = a.x * b.x + a.y * b.y + a.z * b.z
@inline _octree_cross(a::Vec3, b::Vec3) =
    Vec3(a.y * b.z - a.z * b.y, a.z * b.x - a.x * b.z, a.x * b.y - a.y * b.x)
@inline _octree_length(a::Vec3) = sqrt(a.x * a.x + a.y * a.y + a.z * a.z)
@inline function _octree_distance_squared(a::Vec3, b::Vec3)
    dx = a.x - b.x
    dy = a.y - b.y
    dz = a.z - b.z
    return dx * dx + dy * dy + dz * dz
end
# Vector3.normalize: divideScalar(length() || 1), a multiply by the inverse.
@inline function _octree_normalize(a::Vec3)
    len = _octree_length(a)
    return _octree_scale(a, 1 / (len == 0 || isnan(len) ? 1.0 : len))
end

# Box3.js satForAxes for one axis.
@inline function _octree_sat_axis(ax, ay, az, v0::Vec3, v1::Vec3, v2::Vec3, ext::Vec3)
    r = ext.x * abs(ax) + ext.y * abs(ay) + ext.z * abs(az)
    p0 = v0.x * ax + v0.y * ay + v0.z * az
    p1 = v1.x * ax + v1.y * ay + v1.z * az
    p2 = v2.x * ax + v2.y * ay + v2.z * az
    return !(max(-max(p0, p1, p2), min(p0, p1, p2)) > r)
end

# Box3.intersectsTriangle (src/math/Box3.js intersectsTriangle, satForAxes).
function _octree_box_intersects_triangle(box::Box3, t::Triangle)
    (box.max.x < box.min.x || box.max.y < box.min.y || box.max.z < box.min.z) &&
        return false
    c = _octree_box_center(box)
    ext = _octree_sub(box.max, c)
    v0 = _octree_sub(t.a, c)
    v1 = _octree_sub(t.b, c)
    v2 = _octree_sub(t.c, c)
    f0 = _octree_sub(v1, v0)
    f1 = _octree_sub(v2, v1)
    f2 = _octree_sub(v0, v2)
    for f in (f0, f1, f2)
        _octree_sat_axis(0.0, -f.z, f.y, v0, v1, v2, ext) || return false
    end
    for f in (f0, f1, f2)
        _octree_sat_axis(f.z, 0.0, -f.x, v0, v1, v2, ext) || return false
    end
    for f in (f0, f1, f2)
        _octree_sat_axis(-f.y, f.x, 0.0, v0, v1, v2, ext) || return false
    end
    _octree_sat_axis(1.0, 0.0, 0.0, v0, v1, v2, ext) || return false
    _octree_sat_axis(0.0, 1.0, 0.0, v0, v1, v2, ext) || return false
    _octree_sat_axis(0.0, 0.0, 1.0, v0, v1, v2, ext) || return false
    n = _octree_cross(f0, f1)
    return _octree_sat_axis(n.x, n.y, n.z, v0, v1, v2, ext)
end

# Subdividing nine copies of a plane triangle can create billions of cells
# without ever separating a pair. Compare the corners in either winding.
@inline function _octree_same_corners(t::Triangle, u::Triangle)
    for (a,b,c) in ((u.a,u.b,u.c), (u.b,u.c,u.a), (u.c,u.a,u.b))
        t.a == a && ((t.b == b && t.c == c) || (t.b == c && t.c == b)) && return true
    end
    return false
end

"""
    octree_split!(octree, level) -> octree

Split `octree.box` into its eight octants and move every triangle of the
cell into each octant whose box it intersects; non-empty octants become
`sub_trees`, and those holding more than `triangles_per_leaf` triangles are
split again while `level < max_level` subject to the subdivision limits
described under [`Octree`](@ref). Throws
`ArgumentError` when the cell has no box yet (three.js returns without
splitting); [`octree_calc_box!`](@ref) gives it one.
"""
octree_split!(tree::Octree, level::Integer) = _octree_split!(tree, level, false)

function _octree_split!(tree::Octree, level::Integer, parent_duplicated::Bool)
    box = tree.box
    box === nothing &&
        _throw_octree("octree_split!: the octree has no box; call octree_calc_box! or octree_build!")
    half = _octree_scale(_octree_sub(box.max, box.min), 0.5)
    subs = Octree[]
    for x in 0:1, y in 0:1, z in 0:1
        mn = _octree_add(box.min, Vec3(x * half.x, y * half.y, z * half.z))
        push!(subs, Octree(Box3(mn, _octree_add(mn, half))))
    end
    n_parent = length(tree.triangles)
    # `while (triangle = this.triangles.pop())`: the last triangle first.
    while !isempty(tree.triangles)
        ot = pop!(tree.triangles)
        for sub in subs
            _octree_box_intersects_triangle(sub.box::Box3{Float64}, ot.triangle) &&
                push!(sub.triangles, ot)
        end
    end
    # Distinct triangles can also cover the same area. Repeatedly copying
    # the full set into several children grows exponentially. A cluster in
    # just one child still benefits from finer spatial subdivision.
    duplicates = count(sub -> length(sub.triangles) == n_parent, subs) > 1
    for sub in subs
        n = length(sub.triangles)
        n == 0 && continue
        copied = duplicates && n == n_parent
        if n > tree.triangles_per_leaf && level < tree.max_level && sub.box !== box &&
           !(parent_duplicated && copied)
            first_triangle = first(sub.triangles).triangle
            if n == 1 || !all(ot -> _octree_same_corners(first_triangle, ot.triangle), sub.triangles)
                _octree_split!(sub, level + 1, copied)
            end
        end
        push!(tree.sub_trees, sub)
    end
    return tree
end

"""
    octree_build!(octree) -> octree

[`octree_calc_box!`](@ref) then [`octree_split!`](@ref) from level 0
(three.js `Octree.build`).
"""
function octree_build!(tree::Octree)
    octree_calc_box!(tree)
    return octree_split!(tree, 0)
end

"""
    octree_clear!(octree) -> octree

Empty the octree: no box, empty bounds, no cells or triangles (three.js
`Octree.clear`).
"""
function octree_clear!(tree::Octree)
    tree.box = nothing
    tree.bounds = Box3()
    empty!(tree.sub_trees)
    empty!(tree.triangles)
    return tree
end

# Vector3.applyMatrix4, with the projective divide.
@inline function _octree_apply_matrix4(e, x, y, z)
    w = 1 / (e[4] * x + e[8] * y + e[12] * z + e[16])
    return Vec3((e[1] * x + e[5] * y + e[9] * z + e[13]) * w,
                (e[2] * x + e[6] * y + e[10] * z + e[14]) * w,
                (e[3] * x + e[7] * y + e[11] * z + e[15]) * w)
end

"""
    octree_from_graph_node(octree, root) -> octree
    octree_from_graph_node(root) -> Octree

Add a triangle for every three consecutive (de-indexed) positions of each
`Mesh`, `SkinnedMesh` and `InstancedMesh` in `root`'s subtree whose layers
share a channel with `octree.layers`, placed by the node's world matrix, then
[`octree_build!`](@ref) (three.js `Octree.fromGraphNode`). As in three.js,
invisible nodes are included, skinned meshes use their rest positions,
instanced meshes their geometry once, without instance matrices, and morph
targets, groups and draw ranges are ignored. A geometry whose position (or
index) count is not a multiple of three, whose position vector does not hold
`n_vertices` points, or whose indices name no vertex throws `ArgumentError`,
as does a triangle corner that is not finite.
"""
function octree_from_graph_node(tree::Octree, root::AbstractObject3D)
    traverse(root, obj -> _octree_add_mesh!(tree, obj))
    return octree_build!(tree)
end

octree_from_graph_node(root::AbstractObject3D) = octree_from_graph_node(Octree(), root)

_octree_add_mesh!(::Octree, ::AbstractObject3D) = nothing
function _octree_add_mesh!(tree::Octree, obj::Union{Mesh,SkinnedMesh,InstancedMesh})
    layers_test(tree.layers, object_layers(obj)) || return nothing
    geometry = obj.geometry
    geometry isa BufferGeometry ||
        _throw_octree("octree_from_graph_node needs a BufferGeometry on $(nameof(typeof(obj)))")
    e = (compute_world_matrix(obj)::Mat4{Float64}).e
    p = geometry.positions
    n = geometry.n_vertices
    length(p) == 3n || _throw_octree(
        "octree_from_graph_node: the geometry has $(length(p)) position values for $n vertices")
    vertex(i) = _octree_apply_matrix4(e, p[3i - 2], p[3i - 1], p[3i])
    if isempty(geometry.indices)
        n % 3 == 0 || _throw_octree(
            "octree_from_graph_node: a non-indexed mesh needs a multiple of three positions, got $n")
        for i in 1:3:n
            octree_add_triangle!(tree, Triangle(vertex(i), vertex(i + 1), vertex(i + 2)))
        end
    else
        idx = geometry.indices
        length(idx) % 3 == 0 || _throw_octree(
            "octree_from_graph_node: the index count must be a multiple of three")
        all(i -> 1 <= i <= n, idx) || _throw_octree(
            "octree_from_graph_node: every index must name one of the $n vertices (1-based)")
        for k in 1:3:length(idx)
            octree_add_triangle!(tree, Triangle(vertex(idx[k]), vertex(idx[k + 1]),
                                                vertex(idx[k + 2])))
        end
    end
    return nothing
end

# Ray.intersectBox as a hit test (Ray.intersectsBox).
function _octree_ray_intersects_box(ray::Ray, box::Box3)
    o = ray.origin
    invx = 1 / ray.direction.x
    invy = 1 / ray.direction.y
    invz = 1 / ray.direction.z
    if invx >= 0
        tmin = (box.min.x - o.x) * invx
        tmax = (box.max.x - o.x) * invx
    else
        tmin = (box.max.x - o.x) * invx
        tmax = (box.min.x - o.x) * invx
    end
    if invy >= 0
        tymin = (box.min.y - o.y) * invy
        tymax = (box.max.y - o.y) * invy
    else
        tymin = (box.max.y - o.y) * invy
        tymax = (box.min.y - o.y) * invy
    end
    (tmin > tymax || tymin > tmax) && return false
    (tymin > tmin || isnan(tmin)) && (tmin = tymin)
    (tymax < tmax || isnan(tmax)) && (tmax = tymax)
    if invz >= 0
        tzmin = (box.min.z - o.z) * invz
        tzmax = (box.max.z - o.z) * invz
    else
        tzmin = (box.max.z - o.z) * invz
        tzmax = (box.min.z - o.z) * invz
    end
    (tmin > tzmax || tzmin > tmax) && return false
    (tzmin > tmin || isnan(tmin)) && (tmin = tzmin)
    (tzmax < tmax || isnan(tmax)) && (tmax = tzmax)
    return !(tmax < 0)
end

# Sphere.intersectsBox = Box3.intersectsSphere (clampPoint, distanceToSquared).
@inline function _octree_sphere_intersects_box(s::BoundingSphere, box::Box3)
    c = s.center
    p = Vec3(max(box.min.x, min(box.max.x, c.x)), max(box.min.y, min(box.max.y, c.y)),
             max(box.min.z, min(box.max.z, c.z)))
    return _octree_distance_squared(p, c) <= s.radius * s.radius
end

@inline _octree_boxes_intersect(a::Box3, b::Box3) =
    !(b.max.x < a.min.x || b.min.x > a.max.x || b.max.y < a.min.y ||
      b.min.y > a.max.y || b.max.z < a.min.z || b.min.z > a.max.z)

# Octree.getRayTriangles/getSphereTriangles/getBoxTriangles/
# getCapsuleTriangles: the triangles of every leaf whose box `accepts`
# accepts, each once, in visiting order.
function _octree_collect!(out::Vector{_OctreeTriangle}, seen::Base.IdSet{_OctreeTriangle},
                          tree::Octree, accepts)
    for sub in tree.sub_trees
        accepts(sub.box::Box3{Float64}) || continue
        if !isempty(sub.triangles)
            for ot in sub.triangles
                ot in seen && continue
                push!(seen, ot)
                push!(out, ot)
            end
        else
            _octree_collect!(out, seen, sub, accepts)
        end
    end
    return out
end

_octree_candidates(tree::Octree, accepts) =
    _octree_collect!(_OctreeTriangle[], Base.IdSet{_OctreeTriangle}(), tree, accepts)

_octree_triangle_values(cands::Vector{_OctreeTriangle}) =
    Triangle{Float64}[ot.triangle for ot in cands]

"""
    octree_ray_triangles(octree, ray) -> Vector{Triangle}
    octree_sphere_triangles(octree, sphere::BoundingSphere) -> Vector{Triangle}
    octree_box_triangles(octree, box::Box3) -> Vector{Triangle}
    octree_capsule_triangles(octree, capsule) -> Vector{Triangle}

The triangles of every leaf cell whose box the ray, sphere, box or capsule
reaches, each once, in the order three.js `Octree.getRayTriangles`,
`getSphereTriangles`, `getBoxTriangles` and `getCapsuleTriangles` collect
them (the capsule test is [`capsule_intersects_box`](@ref)).
"""
function octree_ray_triangles(tree::Octree, ray::Ray)
    r = _octree_f64(ray)
    return _octree_triangle_values(_octree_candidates(tree, b -> _octree_ray_intersects_box(r, b)))
end

@doc (@doc octree_ray_triangles)
function octree_sphere_triangles(tree::Octree, sphere::BoundingSphere)
    s = _octree_f64(sphere)
    return _octree_triangle_values(
        _octree_candidates(tree, b -> _octree_sphere_intersects_box(s, b)))
end

@doc (@doc octree_ray_triangles)
function octree_box_triangles(tree::Octree, box::Box3)
    q = _octree_f64(box)
    return _octree_triangle_values(_octree_candidates(tree, b -> _octree_boxes_intersect(q, b)))
end

@doc (@doc octree_ray_triangles)
function octree_capsule_triangles(tree::Octree, capsule::Capsule)
    c = _octree_f64(capsule)
    return _octree_triangle_values(_octree_candidates(tree, b -> capsule_intersects_box(c, b)))
end

# Triangle.getPlane = Plane.setFromCoplanarPoints(a, b, c): (normal, constant).
@inline function _octree_triangle_plane(t::Triangle)
    n = _octree_normalize(_octree_cross(_octree_sub(t.c, t.b), _octree_sub(t.a, t.b)))
    return n, -_octree_dot(t.a, n)
end

@inline _octree_plane_distance(n::Vec3, constant, p::Vec3) = _octree_dot(n, p) + constant

# Triangle.containsPoint via Triangle.getBarycoord.
function _octree_triangle_contains(t::Triangle, p::Vec3)
    v0 = _octree_sub(t.c, t.a)
    v1 = _octree_sub(t.b, t.a)
    v2 = _octree_sub(p, t.a)
    dot00 = _octree_dot(v0, v0)
    dot01 = _octree_dot(v0, v1)
    dot02 = _octree_dot(v0, v2)
    dot11 = _octree_dot(v1, v1)
    dot12 = _octree_dot(v1, v2)
    denom = dot00 * dot11 - dot01 * dot01
    denom == 0 && return false
    inv = 1 / denom
    u = (dot11 * dot02 - dot01 * dot12) * inv
    v = (dot00 * dot12 - dot01 * dot02) * inv
    x = 1 - u - v
    return x >= 0 && v >= 0 && x + v <= 1
end

# Octree.js lineToLineClosestPoints (EPS = 1e-10).
function _octree_line_closest_points(s1::Vec3, e1::Vec3, s2::Vec3, e2::Vec3)
    r = _octree_sub(e1, s1)
    s = _octree_sub(e2, s2)
    w = _octree_sub(s2, s1)
    a = _octree_dot(r, s)
    b = _octree_dot(r, r)
    c = _octree_dot(s, s)
    d = _octree_dot(s, w)
    e = _octree_dot(r, w)
    divisor = b * c - a * a
    if abs(divisor) < 1e-10
        d1 = -d / c
        d2 = (a - d) / c
        if abs(d1 - 0.5) < abs(d2 - 0.5)
            t1 = 0.0
            t2 = d1
        else
            t1 = 1.0
            t2 = d2
        end
    else
        t1 = (d * a + e * c) / divisor
        t2 = (t1 * a - d) / c
    end
    t2 = max(0.0, min(1.0, t2))
    t1 = max(0.0, min(1.0, t1))
    return _octree_add(_octree_scale(r, t1), s1), _octree_add(_octree_scale(s, t2), s2)
end

@inline _octree_edges(t::Triangle) = ((t.a, t.b), (t.b, t.c), (t.c, t.a))

"""
    octree_triangle_capsule_intersect(octree, capsule, triangle)
        -> Union{Nothing, NamedTuple{(:normal, :point, :depth)}}
    octree_triangle_sphere_intersect(octree, sphere::BoundingSphere, triangle)
    octree_triangle_box_intersect(octree, box::Box3, triangle)

Contact of one shape with one triangle, or `nothing` (three.js
`Octree.triangleCapsuleIntersect`, `triangleSphereIntersect` and
`triangleBoxIntersect`, which return `false`): `normal` is the direction to
push the shape out, `point` the contact point and `depth` the penetration.
They read nothing from `octree`; the argument keeps the three.js method form.
"""
function octree_triangle_capsule_intersect(::Octree, capsule::Capsule, tri::Triangle)
    t = _octree_f64(tri)
    cap = _octree_f64(capsule)
    n, constant = _octree_triangle_plane(t)
    radius = cap.radius
    s, e = cap.start, cap.finish
    d1 = _octree_plane_distance(n, constant, s) - radius
    d2 = _octree_plane_distance(n, constant, e) - radius
    ((d1 > 0 && d2 > 0) || (d1 < -radius && d2 < -radius)) && return nothing
    delta = abs(d1 / (abs(d1) + abs(d2)))
    # Vector3.lerp.
    point = Vec3(s.x + (e.x - s.x) * delta, s.y + (e.y - s.y) * delta,
                 s.z + (e.z - s.z) * delta)
    _octree_triangle_contains(t, point) &&
        return (normal=n, point=point, depth=abs(min(d1, d2)))
    r2 = radius * radius
    for (a, b) in _octree_edges(t)
        p1, p2 = _octree_line_closest_points(s, e, a, b)
        if _octree_distance_squared(p1, p2) < r2
            return (normal=_octree_normalize(_octree_sub(p1, p2)), point=p2,
                    depth=radius - sqrt(_octree_distance_squared(p1, p2)))
        end
    end
    return nothing
end

@doc (@doc octree_triangle_capsule_intersect)
function octree_triangle_box_intersect(::Octree, box::Box3, tri::Triangle)
    t = _octree_f64(tri)
    q = _octree_f64(box)
    (max(t.a.x, t.b.x, t.c.x) < q.min.x || min(t.a.x, t.b.x, t.c.x) > q.max.x ||
     max(t.a.y, t.b.y, t.c.y) < q.min.y || min(t.a.y, t.b.y, t.c.y) > q.max.y ||
     max(t.a.z, t.b.z, t.c.z) < q.min.z || min(t.a.z, t.b.z, t.c.z) > q.max.z) &&
        return nothing
    _octree_box_intersects_triangle(q, t) || return nothing
    n, constant = _octree_triangle_plane(t)
    corner = Vec3(n.x > 0 ? q.min.x : q.max.x, n.y > 0 ? q.min.y : q.max.y,
                  n.z > 0 ? q.min.z : q.max.z)
    distance = _octree_plane_distance(n, constant, corner)
    # addScaledVector(normal, distance).
    point = Vec3(corner.x + n.x * distance, corner.y + n.y * distance,
                 corner.z + n.z * distance)
    return (normal=n, point=point, depth=-distance)
end

@doc (@doc octree_triangle_capsule_intersect)
function octree_triangle_sphere_intersect(::Octree, sphere::BoundingSphere, tri::Triangle)
    t = _octree_f64(tri)
    sph = _octree_f64(sphere)
    n, constant = _octree_triangle_plane(t)
    c = sph.center
    abs(_octree_plane_distance(n, constant, c)) <= sph.radius || return nothing
    depth = abs(_octree_plane_distance(n, constant, c) - sph.radius)
    r2 = sph.radius * sph.radius - depth * depth
    # Plane.projectPoint: addScaledVector(normal, -distanceToPoint).
    dc = -_octree_plane_distance(n, constant, c)
    plain = Vec3(c.x + n.x * dc, c.y + n.y * dc, c.z + n.z * dc)
    _octree_triangle_contains(t, c) &&
        return (normal=n, point=plain,
                depth=abs(_octree_plane_distance(n, constant, c) - sph.radius))
    for (a, b) in _octree_edges(t)
        # Line3.closestPointToPoint(plainPoint, clamp = true).
        start_p = _octree_sub(plain, a)
        start_end = _octree_sub(b, a)
        param = _octree_dot(start_end, start_p) / _octree_dot(start_end, start_end)
        param = max(0.0, min(1.0, param))
        q = _octree_add(_octree_scale(start_end, param), a)
        d = _octree_distance_squared(q, c)
        d < r2 && return (normal=_octree_normalize(_octree_sub(c, q)), point=q,
                          depth=sph.radius - sqrt(d))
    end
    return nothing
end

"""
    octree_box_intersect(octree, box::Box3) -> Union{Nothing, NamedTuple{(:normal, :depth)}}

Push `box` out of every candidate triangle it touches, one after the other,
and return the total push as a unit `normal` and its length `depth`, or
`nothing` without contact (three.js `Octree.boxIntersect`). The candidates
are the triangles of the cells the original `box` reaches.
"""
function octree_box_intersect(tree::Octree, box::Box3)
    q = _octree_f64(box)
    moved = q
    hit = false
    for ot in _octree_candidates(tree, b -> _octree_boxes_intersect(q, b))
        result = octree_triangle_box_intersect(tree, moved, ot.triangle)
        result === nothing && continue
        hit = true
        push = _octree_scale(result.normal, result.depth)
        moved = Box3(_octree_add(moved.min, push), _octree_add(moved.max, push))
    end
    hit || return nothing
    v = _octree_sub(_octree_box_center(moved), _octree_box_center(q))
    return (normal=_octree_normalize(v), depth=_octree_length(v))
end

"""
    octree_sphere_intersect(octree, sphere::BoundingSphere)
        -> Union{Nothing, NamedTuple{(:normal, :depth)}}

As [`octree_box_intersect`](@ref) for a sphere (three.js
`Octree.sphereIntersect`): each contact moves the sphere's centre.
"""
function octree_sphere_intersect(tree::Octree, sphere::BoundingSphere)
    s = _octree_f64(sphere)
    moved = s
    hit = false
    for ot in _octree_candidates(tree, b -> _octree_sphere_intersects_box(s, b))
        result = octree_triangle_sphere_intersect(tree, moved, ot.triangle)
        result === nothing && continue
        hit = true
        moved = BoundingSphere(_octree_add(moved.center,
                                           _octree_scale(result.normal, result.depth)),
                               moved.radius)
    end
    hit || return nothing
    v = _octree_sub(moved.center, s.center)
    return (normal=_octree_normalize(v), depth=_octree_length(v))
end

"""
    octree_capsule_intersect(octree, capsule) -> Union{Nothing, NamedTuple{(:normal, :depth)}}

As [`octree_box_intersect`](@ref) for a [`Capsule`](@ref) (three.js
`Octree.capsuleIntersect`, the collision query of three.js's
games_fps example).
"""
function octree_capsule_intersect(tree::Octree, capsule::Capsule)
    c = _octree_f64(capsule)
    moved = c
    hit = false
    for ot in _octree_candidates(tree, b -> capsule_intersects_box(c, b))
        result = octree_triangle_capsule_intersect(tree, moved, ot.triangle)
        result === nothing && continue
        hit = true
        moved = capsule_translate(moved, _octree_scale(result.normal, result.depth))
    end
    hit || return nothing
    v = _octree_sub(capsule_center(moved), capsule_center(c))
    return (normal=_octree_normalize(v), depth=_octree_length(v))
end

# Ray.intersectTriangle with backface culling (src/math/Ray.js
# intersectTriangle): the hit point, or nothing.
function _octree_ray_triangle(ray::Ray, a::Vec3, b::Vec3, c::Vec3)
    o = ray.origin
    dx, dy, dz = ray.direction.x, ray.direction.y, ray.direction.z
    aox = a.x - o.x; aoy = a.y - o.y; aoz = a.z - o.z
    bo_x = b.x - o.x; boy = b.y - o.y; boz = b.z - o.z
    cox = c.x - o.x; coy = c.y - o.y; coz = c.z - o.z
    adx = abs(dx); ady = abs(dy); adz = abs(dz)
    if adx >= ady && adx >= adz
        dkz = dx; akz = aox; bkz = bo_x; ckz = cox
        if dx >= 0
            dkx = dy; dky = dz
            akx = aoy; aky = aoz; bkx = boy; bky = boz; ckx = coy; cky = coz
        else
            dkx = dz; dky = dy
            akx = aoz; aky = aoy; bkx = boz; bky = boy; ckx = coz; cky = coy
        end
    elseif ady >= adz
        dkz = dy; akz = aoy; bkz = boy; ckz = coy
        if dy >= 0
            dkx = dz; dky = dx
            akx = aoz; aky = aox; bkx = boz; bky = bo_x; ckx = coz; cky = cox
        else
            dkx = dx; dky = dz
            akx = aox; aky = aoz; bkx = bo_x; bky = boz; ckx = cox; cky = coz
        end
    else
        dkz = dz; akz = aoz; bkz = boz; ckz = coz
        if dz >= 0
            dkx = dx; dky = dy
            akx = aox; aky = aoy; bkx = bo_x; bky = boy; ckx = cox; cky = coy
        else
            dkx = dy; dky = dx
            akx = aoy; aky = aox; bkx = boy; bky = bo_x; ckx = coy; cky = cox
        end
    end
    dkz == 0 && return nothing
    sx = dkx / dkz; sy = dky / dkz; sz = 1 / dkz
    ax = akx - sx * akz; ay = aky - sy * akz
    bx = bkx - sx * bkz; by = bky - sy * bkz
    cx = ckx - sx * ckz; cy = cky - sy * ckz
    u = cx * by - cy * bx
    v = ax * cy - ay * cx
    w = bx * ay - by * ax
    (u < 0 || v < 0 || w < 0) && return nothing
    det = u + v + w
    det == 0 && return nothing
    t_scaled = sz * (u * akz + v * bkz + w * ckz)
    (det > 0 ? t_scaled < 0 : t_scaled > 0) && return nothing
    t = t_scaled / det
    # Ray.at: origin.addScaledVector(direction, t).
    return Vec3(o.x + dx * t, o.y + dy * t, o.z + dz * t)
end

"""
    octree_ray_intersect(octree, ray::Ray)
        -> Union{Nothing, NamedTuple{(:distance, :triangle, :position)}}

Nearest front-facing triangle the ray hits among the candidate cells
(three.js `Octree.rayIntersect`, which culls back faces): its distance from
the ray origin, the `Triangle` and the hit `position`, or `nothing` without
a hit. As in three.js, the first of equally distant hits wins and hits at
1e100 or farther are not reported.
"""
function octree_ray_intersect(tree::Octree, ray::Ray)
    r = _octree_f64(ray)
    distance = 1e100
    best = Triangle(Vec3(0.0, 0.0, 0.0), Vec3(0.0, 0.0, 0.0), Vec3(0.0, 0.0, 0.0))
    position = Vec3(0.0, 0.0, 0.0)
    for ot in _octree_candidates(tree, b -> _octree_ray_intersects_box(r, b))
        t = ot.triangle
        p = _octree_ray_triangle(r, t.a, t.b, t.c)
        p === nothing && continue
        offset = _octree_sub(p, r.origin)
        nd = _octree_length(offset)
        if distance > nd
            position = _octree_add(offset, r.origin)
            distance = nd
            best = t
        end
    end
    return distance < 1e100 ? (distance=distance, triangle=best, position=position) : nothing
end

# ------------------------------ OBB ------------------------------
# three.js examples/jsm/math/OBB.js (r186). The geometric tests repeat the
# three.js operations in the same order (Vector3.dot without the cancellation
# fallback of Diff3D `dot`).

"""
    OBB(center=Vec3(0, 0, 0), half_size=Vec3(0, 0, 0), rotation=Mat3())

Oriented bounding box (three.js `OBB`, examples/jsm/math/OBB.js): a box of
half extents `half_size` along the columns of the rotation matrix
`rotation`, centred at `center`. Immutable; the three.js methods are the
functions [`obb_from_box3`](@ref), [`obb_size`](@ref),
[`obb_clamp_point`](@ref), [`obb_contains_point`](@ref),
[`obb_intersects_box3`](@ref), [`obb_intersects_sphere`](@ref),
[`obb_intersects_obb`](@ref), [`obb_intersects_plane`](@ref),
[`obb_intersect_ray`](@ref), [`obb_intersects_ray`](@ref) and
[`obb_apply_matrix4`](@ref); `==` is three.js `equals`.
"""
struct OBB{T<:Real}
    center::Vec3{T}
    half_size::Vec3{T}
    rotation::Mat3{T}
end

function OBB(center::Vec3=Vec3(0.0, 0.0, 0.0), half_size::Vec3=Vec3(0.0, 0.0, 0.0),
             rotation::Mat3=Mat3())
    T = promote_type(_vec3_eltype(center), _vec3_eltype(half_size), eltype(rotation.e))
    return OBB{T}(convert(Vec3{T}, center), convert(Vec3{T}, half_size),
                  convert(Mat3{T}, rotation))
end

Base.:(==)(a::OBB, b::OBB) =
    a.center == b.center && a.half_size == b.half_size && a.rotation.e == b.rotation.e

# Matrix3.extractBasis: the three columns.
@inline _obb_basis(m::Mat3) = (Vec3(m.e[1], m.e[2], m.e[3]), Vec3(m.e[4], m.e[5], m.e[6]),
                               Vec3(m.e[7], m.e[8], m.e[9]))

"""
    obb_from_box3(box::Box3) -> OBB

OBB equal to the axis-aligned `box`: its centre, half its size and the
identity rotation (three.js `OBB.fromBox3`; an empty box gives a zero-size
OBB at the origin, as `Box3.getCenter`/`getSize` do).
"""
function obb_from_box3(box::Box3)
    c = box3_center(box)
    s = box3_size(box)
    return OBB(c, s * 0.5, Mat3())
end

"""
    obb_size(obb::OBB) -> Vec3

Full extents `2 * half_size` (three.js `OBB.getSize`).
"""
obb_size(obb::OBB) = obb.half_size * 2

"""
    obb_clamp_point(obb::OBB, point::Vec3) -> Vec3

Point of `obb` closest to `point` (three.js `OBB.clampPoint`).
"""
function obb_clamp_point(obb::OBB, point::Vec3)
    h = obb.half_size
    v = point - obb.center
    xa, ya, za = _obb_basis(obb.rotation)
    target = obb.center
    x = clamp(_octree_dot(v, xa), -h.x, h.x)
    target = target + xa * x
    y = clamp(_octree_dot(v, ya), -h.y, h.y)
    target = target + ya * y
    z = clamp(_octree_dot(v, za), -h.z, h.z)
    return target + za * z
end

"""
    obb_contains_point(obb::OBB, point::Vec3) -> Bool

Whether `point` lies in `obb`, boundary included (three.js
`OBB.containsPoint`).
"""
function obb_contains_point(obb::OBB, point::Vec3)
    v = point - obb.center
    xa, ya, za = _obb_basis(obb.rotation)
    return abs(_octree_dot(v, xa)) <= obb.half_size.x && abs(_octree_dot(v, ya)) <= obb.half_size.y &&
           abs(_octree_dot(v, za)) <= obb.half_size.z
end

"""
    obb_intersects_sphere(obb::OBB, sphere::BoundingSphere) -> Bool

Whether `sphere` touches `obb` (three.js `OBB.intersectsSphere`).
"""
function obb_intersects_sphere(obb::OBB, sphere::BoundingSphere)
    p = obb_clamp_point(obb, sphere.center)
    d = p - sphere.center
    return d.x * d.x + d.y * d.y + d.z * d.z <= sphere.radius * sphere.radius
end

"""
    obb_intersects_obb(a::OBB, b::OBB; epsilon=eps(Float64)) -> Bool

Separating-axis test of two OBBs over the 15 candidate axes (three.js
`OBB.intersectsOBB`, after Ericson, Real-Time Collision Detection 4.4.1).
`epsilon` is added to every `|R[i][j]|` so that near-parallel edge pairs do
not produce a spurious separating axis; it must be finite and non-negative.
"""
function obb_intersects_obb(a::OBB, b::OBB; epsilon::Real=eps(Float64))
    (isfinite(epsilon) && epsilon >= 0) ||
        throw(ArgumentError("obb_intersects_obb epsilon must be finite and non-negative"))
    ae = (a.half_size.x, a.half_size.y, a.half_size.z)
    be = (b.half_size.x, b.half_size.y, b.half_size.z)
    au = _obb_basis(a.rotation)
    bu = _obb_basis(b.rotation)
    R = ntuple(k -> _octree_dot(au[(k - 1) ÷ 3 + 1], bu[(k - 1) % 3 + 1]), 9)
    r(i, j) = R[3i + j + 1]
    v = b.center - a.center
    t = (_octree_dot(v, au[1]), _octree_dot(v, au[2]), _octree_dot(v, au[3]))
    A = ntuple(k -> abs(R[k]) + epsilon, 9)
    ar(i, j) = A[3i + j + 1]
    for i in 0:2
        ra = ae[i + 1]
        rb = be[1] * ar(i, 0) + be[2] * ar(i, 1) + be[3] * ar(i, 2)
        abs(t[i + 1]) > ra + rb && return false
    end
    for i in 0:2
        ra = ae[1] * ar(0, i) + ae[2] * ar(1, i) + ae[3] * ar(2, i)
        rb = be[i + 1]
        abs(t[1] * r(0, i) + t[2] * r(1, i) + t[3] * r(2, i)) > ra + rb && return false
    end
    # L = A0 x B0 .. A2 x B2, as written out in OBB.js
    ra = ae[2] * ar(2, 0) + ae[3] * ar(1, 0); rb = be[2] * ar(0, 2) + be[3] * ar(0, 1)
    abs(t[3] * r(1, 0) - t[2] * r(2, 0)) > ra + rb && return false
    ra = ae[2] * ar(2, 1) + ae[3] * ar(1, 1); rb = be[1] * ar(0, 2) + be[3] * ar(0, 0)
    abs(t[3] * r(1, 1) - t[2] * r(2, 1)) > ra + rb && return false
    ra = ae[2] * ar(2, 2) + ae[3] * ar(1, 2); rb = be[1] * ar(0, 1) + be[2] * ar(0, 0)
    abs(t[3] * r(1, 2) - t[2] * r(2, 2)) > ra + rb && return false
    ra = ae[1] * ar(2, 0) + ae[3] * ar(0, 0); rb = be[2] * ar(1, 2) + be[3] * ar(1, 1)
    abs(t[1] * r(2, 0) - t[3] * r(0, 0)) > ra + rb && return false
    ra = ae[1] * ar(2, 1) + ae[3] * ar(0, 1); rb = be[1] * ar(1, 2) + be[3] * ar(1, 0)
    abs(t[1] * r(2, 1) - t[3] * r(0, 1)) > ra + rb && return false
    ra = ae[1] * ar(2, 2) + ae[3] * ar(0, 2); rb = be[1] * ar(1, 1) + be[2] * ar(1, 0)
    abs(t[1] * r(2, 2) - t[3] * r(0, 2)) > ra + rb && return false
    ra = ae[1] * ar(1, 0) + ae[2] * ar(0, 0); rb = be[2] * ar(2, 2) + be[3] * ar(2, 1)
    abs(t[2] * r(0, 0) - t[1] * r(1, 0)) > ra + rb && return false
    ra = ae[1] * ar(1, 1) + ae[2] * ar(0, 1); rb = be[1] * ar(2, 2) + be[3] * ar(2, 0)
    abs(t[2] * r(0, 1) - t[1] * r(1, 1)) > ra + rb && return false
    ra = ae[1] * ar(1, 2) + ae[2] * ar(0, 2); rb = be[1] * ar(2, 1) + be[2] * ar(2, 0)
    abs(t[2] * r(0, 2) - t[1] * r(1, 2)) > ra + rb && return false
    return true
end

"""
    obb_intersects_box3(obb::OBB, box::Box3) -> Bool

[`obb_intersects_obb`](@ref) with [`obb_from_box3`](@ref)`(box)` (three.js
`OBB.intersectsBox3`).
"""
obb_intersects_box3(obb::OBB, box::Box3) = obb_intersects_obb(obb, obb_from_box3(box))

"""
    obb_intersects_plane(obb::OBB, plane::Plane) -> Bool

Whether `plane` meets `obb`: the signed distance of the centre,
`dot(normal, center) + constant`, lies within the box's projected radius
(Ericson 5.2.3). three.js r186 `OBB.intersectsPlane` (OBB.js:387) subtracts
`plane.constant` instead, which contradicts its own `Plane` convention
(`Plane.distanceToPoint` adds it, and `Box3.intersectsPlane` disagrees with
`OBB.intersectsPlane` on the same axis-aligned box); Diff3D uses the `Plane`
convention, so the two agree for planes through the origin and otherwise
differ.
"""
function obb_intersects_plane(obb::OBB, plane::Plane)
    xa, ya, za = _obb_basis(obb.rotation)
    n = plane.normal
    r = obb.half_size.x * abs(_octree_dot(n, xa)) + obb.half_size.y * abs(_octree_dot(n, ya)) +
        obb.half_size.z * abs(_octree_dot(n, za))
    d = _octree_dot(n, obb.center) + plane.constant
    return abs(d) <= r
end

# Matrix4.setFromMatrix3 followed by setPosition(center).
@inline function _obb_matrix4(obb::OBB)
    m = obb.rotation.e
    z = zero(m[1])
    c = obb.center
    return Mat4((m[1], m[2], m[3], z, m[4], m[5], m[6], z, m[7], m[8], m[9], z,
                 c.x, c.y, c.z, one(z)))
end

"""
    obb_intersect_ray(obb::OBB, ray::Ray) -> Union{Vec3, Nothing}

First intersection of `ray` with the surface of `obb`, or `nothing` on a
miss. A ray that starts inside the box returns its exit point (three.js
`OBB.intersectRay`).
"""
function obb_intersect_ray(obb::OBB, ray::Ray)
    s = obb_size(obb)
    h = s * 0.5
    box = Box3(Vec3(0.0, 0.0, 0.0) - h, Vec3(0.0, 0.0, 0.0) + h)  # setFromCenterAndSize
    matrix = _obb_matrix4(obb)
    local_ray = ray_apply_matrix4(ray, mat4_inverse(matrix))
    p = ray_intersect_box(local_ray, box)
    p === nothing && return nothing
    return mat4_transform_point(matrix, p)
end

"""
    obb_intersects_ray(obb::OBB, ray::Ray) -> Bool

Whether `ray` hits `obb` (three.js `OBB.intersectsRay`).
"""
obb_intersects_ray(obb::OBB, ray::Ray) = obb_intersect_ray(obb, ray) !== nothing

"""
    obb_apply_matrix4(obb::OBB, m::Mat4) -> OBB

three.js `OBB.applyMatrix4`, meant for keeping an object's local OBB in step
with its world matrix: with `sx, sy, sz` the lengths of the first three
columns of `m` and `Rm` those columns divided by them (the first negated when
`det(m) < 0`), the result has rotation `obb.rotation * Rm`, half sizes scaled
by `(sx, sy, sz)` and the translation of `m` added to the centre. Like three.js
it does not rotate or scale the centre, so it is the exact image of the box
only when `obb.center` is the origin (and, under non-uniform scale,
`obb.rotation` is the identity). For `det(m) < 0` three.js stores a negative
`half_size.x` (OBB.js:520), which makes `containsPoint` fail everywhere;
Diff3D keeps it positive, the same box. Throws `ArgumentError` when a column
of `m` has zero length.
"""
function obb_apply_matrix4(obb::OBB, m::Mat4)
    e = m.e
    sx = sqrt(e[1] * e[1] + e[2] * e[2] + e[3] * e[3])
    sy = sqrt(e[5] * e[5] + e[6] * e[6] + e[7] * e[7])
    sz = sqrt(e[9] * e[9] + e[10] * e[10] + e[11] * e[11])
    (iszero(sx) || iszero(sy) || iszero(sz)) &&
        throw(ArgumentError("obb_apply_matrix4 needs a matrix whose 3x3 columns are non-zero"))
    signed_sx = mat4_determinant(m) < 0 ? -sx : sx
    ix = 1 / signed_sx
    iy = 1 / sy
    iz = 1 / sz
    rm = Mat3((e[1] * ix, e[2] * ix, e[3] * ix, e[5] * iy, e[6] * iy, e[7] * iy,
               e[9] * iz, e[10] * iz, e[11] * iz))
    h = obb.half_size
    return OBB(obb.center + Vec3(e[13], e[14], e[15]), Vec3(h.x * sx, h.y * sy, h.z * sz),
               obb.rotation * rm)
end
