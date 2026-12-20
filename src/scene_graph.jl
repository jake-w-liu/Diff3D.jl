# --------------------------------------------------------------------------
# Scene graph: Object3D, Scene, Group, Mesh, Line, Points
# Mutable structs matching three.js API semantics.
# --------------------------------------------------------------------------

abstract type AbstractObject3D end

# ========================== Layers ==========================
# three.js channel bitmask. Default: channel 0 enabled (mask = 1).

mutable struct Layers
    mask::UInt32
end
Layers() = Layers(UInt32(1))

# Supertype of `AnimationClip` (defined with the animation system, after the
# scene graph), so nodes can hold their clip list.
abstract type _AbstractAnimationClip end

# three.js Object3D.DEFAULT_UP, the initial `up` of every node.
const _DEFAULT_OBJECT_UP = Vec3(0.0, 1.0, 0.0)

# Object3D state that three.js keeps on every node but Diff3D nodes did not
# have in 2.1. It lives out of line (one pointer, `nothing` until a property is
# assigned or read) so nodes, which renderers also build per frame as proxies,
# keep their 2.1 size and construction cost. Cameras keep their own `up` field.
mutable struct _Object3DState
    @atomic uuid::Union{Nothing,String}
    @atomic user_data::Union{Nothing,Dict{String,Any}}
    @atomic animations::Union{Nothing,Vector{_AbstractAnimationClip}}
    up::Vec3{Float64}
    pivot::Union{Nothing,Vec3{Float64}}
    frustum_culled::Bool  # three.js Object3D.frustumCulled (default true)
    # three.js castShadow / receiveShadow (default false) of a drawable node
    # type without fields of its own for them (Sprite; lines and points
    # receive_shadow).
    cast_shadow::Bool
    receive_shadow::Bool
    listeners::Union{Nothing,Dict{Symbol,Vector{Any}}}
end

_Object3DState() = _Object3DState(nothing, nothing, nothing, _DEFAULT_OBJECT_UP, nothing, true,
                                  false, false, nothing)

# Value of the trailing `_object3d` field for a node built from an older
# positional field list.
const _OBJECT3D_FIELD_DEFAULTS = (nothing,)

# three.js Scene state that Diff3D scenes did not have before 2.1 (Scene.js:
# `environment`, `environmentIntensity`, `environmentRotation`, a texture
# `background`, `backgroundIntensity`, `backgroundBlurriness`,
# `backgroundRotation`). Like `_Object3DState` it lives out of line and is
# created on first assignment. `environment` is a `CubeTexture` or `nothing`
# and `background_texture` a `Texture`, a `CubeTexture` or `nothing` (typed
# `Any`: textures load after the scene graph; the setters validate them). A
# colour background stays in the Scene's `background` field.
mutable struct _SceneState
    environment::Any
    environment_intensity::Float64
    environment_rotation::Euler{Float64}
    background_texture::Any
    background_intensity::Float64
    background_blurriness::Float64
    background_rotation::Euler{Float64}
end

_SceneState() = _SceneState(nothing, 1.0, Euler(), nothing, 1.0, 0.0, Euler())

mutable struct Object3D <: AbstractObject3D
    position::Vec3{Float64}
    rotation::Euler{Float64}
    scale::Vec3{Float64}
    parent::Union{Nothing, AbstractObject3D}
    children::Vector{AbstractObject3D}
    visible::Bool
    name::String
    id::Int
    render_order::Float64  # three.js Object3D.renderOrder
    layers::Layers         # three.js Object3D.layers
    # three.js Object3D state added after 2.1 (`uuid`, `user_data`,
    # `animations`, `up`, `pivot`), held out of line and created on first assignment so
    # nodes keep their 2.1 size; read and set it as properties.
    @atomic _object3d::Union{Nothing,_Object3DState}
end

# Field layout before the out-of-line Object3D state (`uuid`, `user_data`,
# `animations`, `up`) was added (three.js defaults).
Object3D(args::Vararg{Any,10}) = Object3D(args..., _OBJECT3D_FIELD_DEFAULTS...)

# Field layouts before `render_order` and `layers` were added (three.js
# defaults 0 and channel 0 only).
Object3D(args::Vararg{Any,8}) = Object3D(args..., 0.0, Layers())
Object3D(args::Vararg{Any,9}) = Object3D(args..., Layers())

# Global ID counter
const _OBJECT_ID_COUNTER = Threads.Atomic{Int}(0)

@inline function _next_id!(counter::Threads.Atomic{Int})
    current = counter[]
    while current != typemax(Int)
        next = current + 1
        observed = Threads.atomic_cas!(counter, current, next)
        observed == current && return next
        current = observed
    end
    throw(OverflowError("Object3D ID counter exhausted"))
end

_next_id() = _next_id!(_OBJECT_ID_COUNTER)

function Object3D(; name="")
    Object3D(Vec3(), Euler(), Vec3(1.0, 1.0, 1.0),
             nothing, AbstractObject3D[], true, name, _next_id())
end

function add!(parent::AbstractObject3D, child::AbstractObject3D)
    _link_child!(parent, child) && _emit_child_added!(parent, child)
    return parent
end

function _check_child_link(parent::AbstractObject3D, child::AbstractObject3D)
    parent === child && throw(ArgumentError("Object3D cannot be added as a child of itself"))
    _is_ancestor(child, parent) &&
        throw(ArgumentError("Object3D cannot be added to one of its descendants"))
    return nothing
end

# Returns true on a new parent link. Reordering a child within its existing
# parent leaves the link and any LOD levels for that child in place.
function _link_child!(parent::AbstractObject3D, child::AbstractObject3D)
    _check_child_link(parent, child)
    old_parent = get_parent(child)
    children = get_children(parent)
    if old_parent === parent
        index = findfirst(candidate -> candidate === child, children)
        index === nothing || deleteat!(children, index)
    elseif old_parent !== nothing
        remove!(old_parent, child)
        # A removal listener may have moved either node before returning.
        get_parent(child) === nothing ||
            throw(ArgumentError("a removal listener reparented the child during add!"))
        _check_child_link(parent, child)
    end
    push!(children, child)
    set_parent!(child, parent)
    return old_parent !== parent
end

function _is_ancestor(candidate::AbstractObject3D, obj::AbstractObject3D)
    p = get_parent(obj)
    while p !== nothing
        p === candidate && return true
        p = get_parent(p)
    end
    return false
end

function remove!(parent::AbstractObject3D, child::AbstractObject3D)
    children = get_children(parent)
    idx = findfirst(c -> c === child, children)
    if idx !== nothing
        deleteat!(children, idx)
        set_parent!(child, nothing)
        _forget_child!(parent, child)
        _emit_child_removed!(parent, child)
    end
    return parent
end

_forget_child!(::AbstractObject3D, ::AbstractObject3D) = nothing
_forget_all_children!(::AbstractObject3D) = nothing

# Default accessors for Object3D fields — subtypes override via their own fields
get_position(o::Object3D) = o.position
get_rotation(o::Object3D) = o.rotation
get_scale(o::Object3D) = o.scale
get_children(o::Object3D) = o.children
get_parent(o::Object3D) = o.parent
is_visible(o::Object3D) = o.visible
set_parent!(o::Object3D, p) = (o.parent = p)

@noinline function _throw_object_transform(kind::Symbol, label::Symbol)
    throw(ArgumentError("$kind $label must have finite components"))
end

@inline function _validate_object_transform(obj::AbstractObject3D)
    kind = nameof(typeof(obj))
    position = get_position(obj)
    isfinite(position.x) && isfinite(position.y) && isfinite(position.z) ||
        _throw_object_transform(kind, :position)
    rotation = get_rotation(obj)
    isfinite(rotation.x) && isfinite(rotation.y) && isfinite(rotation.z) ||
        _throw_object_transform(kind, :rotation)
    scale = get_scale(obj)
    isfinite(scale.x) && isfinite(scale.y) && isfinite(scale.z) ||
        _throw_object_transform(kind, :scale)
    pivot = _object_pivot(obj)
    pivot === nothing || (isfinite(pivot.x) && isfinite(pivot.y) && isfinite(pivot.z)) ||
        _throw_object_transform(kind, :pivot)
    return nothing
end

# three.js Object3D.pivot: `nothing` (three.js null) or the point rotation and
# scale act about, read from the node's state without creating it.
@inline function _object_pivot(obj::AbstractObject3D)
    hasfield(typeof(obj), :pivot) && return getfield(obj, :pivot)
    state = _object3d_state(obj)
    return state === nothing ? nothing : state.pivot
end

# three.js Object3D.frustumCulled (default true), read from the node's state
# without creating it. A renderer that culls skips the test for a node that
# sets it false (WebGLRenderer.js projectObject, WebGLShadowMap.js
# renderObject: `! object.frustumCulled || object.intersectsFrustum(...)`).
@inline function _object_frustum_culled(obj::AbstractObject3D)
    hasfield(typeof(obj), :frustum_culled) && return getfield(obj, :frustum_culled)::Bool
    state = _object3d_state(obj)
    return state === nothing ? true : state.frustum_culled
end

# three.js castShadow / receiveShadow of a drawable that holds them in its
# state (a Sprite, and `receive_shadow` of lines and points), read without
# creating the state.
@inline function _object_state_cast_shadow(obj::AbstractObject3D)
    state = _object3d_state(obj)
    return state === nothing ? false : state.cast_shadow
end

@inline function _object_state_receive_shadow(obj::AbstractObject3D)
    state = _object3d_state(obj)
    return state === nothing ? false : state.receive_shadow
end

# `_validate_object_transform` without raising.
@inline function _object_transform_finite(obj::AbstractObject3D)
    position = get_position(obj)
    rotation = get_rotation(obj)
    scale = get_scale(obj)
    pivot = _object_pivot(obj)
    return isfinite(position.x) && isfinite(position.y) && isfinite(position.z) &&
           isfinite(rotation.x) && isfinite(rotation.y) && isfinite(rotation.z) &&
           isfinite(scale.x) && isfinite(scale.y) && isfinite(scale.z) &&
           (pivot === nothing || (isfinite(pivot.x) && isfinite(pivot.y) && isfinite(pivot.z)))
end

"""
    compute_local_matrix(object) -> Mat4

The node's matrix in its parent's frame (three.js `Object3D.updateMatrix`):
`T(position) * R(rotation) * S(scale)`, or with a `pivot`
`T(position) * T(pivot) * R * S * T(-pivot)`, so rotation and scale act about
the pivot point (three.js r186 `Object3D.pivot`). Every world matrix the
renderers, raycasting, bounds and exports use is built from it.
"""
function compute_local_matrix(obj::AbstractObject3D)
    _validate_object_transform(obj)
    pos = get_position(obj)
    rot = get_rotation(obj)
    scl = get_scale(obj)
    q = quat_from_euler(rot.x, rot.y, rot.z; order=rot.order)
    composed = mat4_compose(pos, q, scl)
    # Keep pivot adjustment in the same body as matrix composition for inlining.
    local_matrix = _compose_matches_product(composed, quat_to_mat4(q), scl) ? composed :
        mat4_translation(pos.x, pos.y, pos.z) * quat_to_mat4(q) *
        mat4_scaling(scl.x, scl.y, scl.z)
    return _apply_pivot(local_matrix, _object_pivot(obj))
end

@inline _apply_pivot(m::Mat4, ::Nothing) = m

# Object3D.updateMatrix (Object3D.js:1148-1160): the translation column gains
# pivot - (R*S) * pivot, with the same operation order as three.js.
@inline function _apply_pivot(m::Mat4, pivot::Vec3)
    e = m.e
    px, py, pz = pivot.x, pivot.y, pivot.z
    e = Base.setindex(e, e[13] + (px - e[1] * px - e[5] * py - e[9] * pz), 13)
    e = Base.setindex(e, e[14] + (py - e[2] * px - e[6] * py - e[10] * pz), 14)
    e = Base.setindex(e, e[15] + (pz - e[3] * px - e[7] * py - e[11] * pz), 15)
    return typeof(m)(e)
end

# The direct composition equals T * R * S bit for bit unless a scaled rotation
# entry overflows or underflows; those rare inputs keep the product's rounding.
@inline function _compose_matches_product(composed::Mat4, rotation::Mat4, scale::Vec3)
    @inbounds for column in 1:3, row in 1:3
        index = (column - 1) * 4 + row
        value = composed.e[index]
        factor = column == 1 ? scale.x : column == 2 ? scale.y : scale.z
        isfinite(value) && !issubnormal(value) || return false
        iszero(value) && !iszero(rotation.e[index]) && !iszero(factor) && return false
    end
    return true
end

function compute_world_matrix(obj::AbstractObject3D)
    local_mat = compute_local_matrix(obj)
    p = get_parent(obj)
    if p === nothing
        return local_mat
    else
        return compute_world_matrix(p) * local_mat
    end
end

macro _compute_world_matrix_method(T, parent_types...)
    branch = :(compute_world_matrix(p) * local_mat)
    for parent_type in reverse(parent_types)
        branch = quote
            if p isa $parent_type
                compute_world_matrix(p) * local_mat
            else
                $branch
            end
        end
    end

    esc(quote
        function compute_world_matrix(obj::$T)::Mat4{Float64}
            local_mat = compute_local_matrix(obj)
            p = obj.parent
            if p === nothing
                local_mat
            else
                $branch
            end
        end
    end)
end

# ========================== Fog ==========================

abstract type AbstractFog end

@noinline function _throw_scene_color(label::String)
    throw(ArgumentError("$label must be a Color3 with finite components"))
end

@inline function _validated_scene_color(value, label::String)
    value isa Color3 || _throw_scene_color(label)
    color = convert(Color3{Float64}, value)
    isfinite(color.r) && isfinite(color.g) && isfinite(color.b) ||
        _throw_scene_color(label)
    return color
end

function _validated_fog_range(near, far)
    near isa Real && !(near isa Bool) ||
        throw(ArgumentError("Fog near must be finite and non-negative"))
    far isa Real && !(far isa Bool) ||
        throw(ArgumentError("Fog far must be finite and greater than near"))
    near_value = Float64(near)
    far_value = Float64(far)
    isfinite(near_value) && near_value >= 0.0 ||
        throw(ArgumentError("Fog near must be finite and non-negative"))
    isfinite(far_value) && far_value > near_value ||
        throw(ArgumentError("Fog far must be finite and greater than near"))
    return near_value, far_value
end

struct Fog <: AbstractFog
    color::Color3{Float64}
    near::Float64
    far::Float64

    function Fog(color, near, far)
        near_value, far_value = _validated_fog_range(near, far)
        return new(_validated_scene_color(color, "Fog color"),
                   near_value, far_value)
    end
end

Fog(; color=Color3(1.0, 1.0, 1.0), near=1.0, far=1000.0) =
    Fog(color, near, far)

function _validated_fog_density(density)
    density isa Real && !(density isa Bool) ||
        throw(ArgumentError("FogExp2 density must be finite and non-negative"))
    value = Float64(density)
    isfinite(value) && value >= 0.0 ||
        throw(ArgumentError("FogExp2 density must be finite and non-negative"))
    return value
end

struct FogExp2 <: AbstractFog
    color::Color3{Float64}
    density::Float64

    function FogExp2(color, density)
        return new(_validated_scene_color(color, "FogExp2 color"),
                   _validated_fog_density(density))
    end
end

FogExp2(; color=Color3(1.0, 1.0, 1.0), density=0.00025) =
    FogExp2(color, density)

@inline _validate_fog(::Nothing) = nothing

@inline function _validate_fog(fog::Fog)
    _validated_scene_color(fog.color, "Fog color")
    _validated_fog_range(fog.near, fog.far)
    return nothing
end

@inline function _validate_fog(fog::FogExp2)
    _validated_scene_color(fog.color, "FogExp2 color")
    _validated_fog_density(fog.density)
    return nothing
end

# ========================== Scene ==========================

mutable struct Scene <: AbstractObject3D
    position::Vec3{Float64}
    rotation::Euler{Float64}
    scale::Vec3{Float64}
    parent::Union{Nothing, AbstractObject3D}
    children::Vector{AbstractObject3D}
    visible::Bool
    name::String
    id::Int
    background::Color3{Float64}
    fog::Union{Nothing, AbstractFog}
    render_order::Float64  # three.js Object3D.renderOrder
    layers::Layers         # three.js Object3D.layers
    # three.js Object3D state added after 2.1 (`uuid`, `user_data`,
    # `animations`, `up`, `pivot`), held out of line and created on first assignment so
    # nodes keep their 2.1 size; read and set it as properties.
    @atomic _object3d::Union{Nothing,_Object3DState}
    # three.js Scene state added in 2.1 (`environment`, `environment_intensity`,
    # `environment_rotation`), out of line like `_object3d` and read and set
    # as properties.
    @atomic _scene::Union{Nothing,_SceneState}
end

# Field layout before the out-of-line Scene state was added (three.js defaults).
Scene(args::Vararg{Any,13}) = Scene(args..., nothing)

# Field layout before the out-of-line Object3D state (`uuid`, `user_data`,
# `animations`, `up`) was added (three.js defaults).
Scene(args::Vararg{Any,12}) = Scene(args..., _OBJECT3D_FIELD_DEFAULTS...)

# Field layouts before `render_order` and `layers` were added (three.js
# defaults 0 and channel 0 only).
Scene(args::Vararg{Any,10}) = Scene(args..., 0.0, Layers())
Scene(args::Vararg{Any,11}) = Scene(args..., Layers())

function Scene(; background=Color3(0.0, 0.0, 0.0), fog=nothing, name="Scene",
               environment=nothing, environment_intensity=1.0,
               environment_rotation=Euler(), background_intensity=1.0,
               background_blurriness=0.0, background_rotation=Euler())
    fog === nothing || fog isa AbstractFog ||
        throw(ArgumentError("Scene fog must be nothing, Fog, or FogExp2"))
    _validate_fog(fog)
    textured = _scene_texture_background(background)
    color = textured ? Color3(0.0, 0.0, 0.0) :
            _validated_scene_color(background, "Scene background")
    scene = Scene(Vec3(), Euler(), Vec3(1.0, 1.0, 1.0),
                  nothing, AbstractObject3D[], true, name, _next_id(), color, fog)
    textured && (scene.background = background)
    environment === nothing || (scene.environment = environment)
    _scene_default_intensity(environment_intensity) ||
        (scene.environment_intensity = environment_intensity)
    _scene_default_rotation(environment_rotation) ||
        (scene.environment_rotation = environment_rotation)
    _scene_default_intensity(background_intensity) ||
        (scene.background_intensity = background_intensity)
    (background_blurriness isa Real && !(background_blurriness isa Bool) &&
     iszero(background_blurriness)) ||
        (scene.background_blurriness = background_blurriness)
    _scene_default_rotation(background_rotation) ||
        (scene.background_rotation = background_rotation)
    return scene
end

_scene_texture_background(value) = value isa Texture || value isa CubeTexture

# A keyword equal to the three.js default leaves the out-of-line state uncreated.
_scene_default_intensity(value) = value isa Real && !(value isa Bool) && value == 1
_scene_default_rotation(value) =
    value isa Euler && iszero(value.x) && iszero(value.y) && iszero(value.z) &&
    value.order === :XYZ

get_position(o::Scene) = o.position
get_rotation(o::Scene) = o.rotation
get_scale(o::Scene) = o.scale
get_children(o::Scene) = o.children
get_parent(o::Scene) = o.parent
is_visible(o::Scene) = o.visible
set_parent!(o::Scene, p) = (o.parent = p)

# ------------------------- Scene state -------------------------

# Scene properties held in `_SceneState` (three.js Scene.js).
const _SCENE_STATE_PROPERTIES = (:environment, :environment_intensity, :environment_rotation,
                                 :background_intensity, :background_blurriness,
                                 :background_rotation)

@inline _scene_state_property(name::Symbol) =
    name === :environment || name === :environment_intensity ||
    name === :environment_rotation || name === :background_intensity ||
    name === :background_blurriness || name === :background_rotation

@inline _scene_state(scene::Scene) = getfield(scene, :_scene)::Union{Nothing,_SceneState}

function _scene_state!(scene::Scene)
    current = @atomic scene._scene
    current === nothing || return current
    fresh = _SceneState()
    old, ok = @atomicreplace scene._scene nothing => fresh
    return ok ? fresh : old::_SceneState
end

Base.propertynames(scene::Scene, private::Bool=false) =
    (_object3d_propertynames(Scene)..., _SCENE_STATE_PROPERTIES...)

@inline function Base.getproperty(scene::Scene, name::Symbol)
    _scene_state_property(name) && return _scene_property(scene, name)
    name === :background && return _scene_background(scene)
    _object3d_state_property(scene, name) && return _object3d_property(scene, name)
    return getfield(scene, name)
end

@inline function Base.setproperty!(scene::Scene, name::Symbol, value)
    _scene_state_property(name) && return _set_scene_property!(scene, name, value)
    name === :background && return _set_scene_background!(scene, value)
    _object3d_state_property(scene, name) && return _set_object3d_property!(scene, name, value)
    return setfield!(scene, name, convert(fieldtype(Scene, name), value))
end

@inline function _scene_property(scene::Scene, name::Symbol)
    name === :environment && return _scene_environment(scene)
    name === :environment_intensity && return _scene_environment_intensity(scene)
    name === :environment_rotation && return _scene_environment_rotation(scene)
    name === :background_intensity && return _scene_background_intensity(scene)
    name === :background_blurriness && return _scene_background_blurriness(scene)
    return _scene_background_rotation(scene)
end

function _set_scene_property!(scene::Scene, name::Symbol, value)
    if name === :environment
        environment = _validated_scene_environment(value)
        (environment === nothing && _scene_state(scene) === nothing) && return value
        _scene_state!(scene).environment = environment
    elseif name === :environment_intensity
        _scene_state!(scene).environment_intensity =
            _validated_scene_intensity(value, "Scene environment_intensity")
    elseif name === :environment_rotation
        _scene_state!(scene).environment_rotation =
            _validated_scene_rotation(value, "Scene environment_rotation")
    elseif name === :background_intensity
        _scene_state!(scene).background_intensity =
            _validated_scene_intensity(value, "Scene background_intensity")
    elseif name === :background_blurriness
        # three.js stores any number: values <= 0 draw the sharp background
        # (WebGLBackground.js `backgroundBlurriness > 0`) and textureCubeUV
        # clamps the mip of larger ones, so values above 1 blur as 1 does.
        _scene_state!(scene).background_blurriness =
            _validated_scene_intensity(value, "Scene background_blurriness")
    else
        _scene_state!(scene).background_rotation =
            _validated_scene_rotation(value, "Scene background_rotation")
    end
    return value
end

# `scene.background`: the texture background when one is set (three.js
# `Scene.background` holding a Texture or CubeTexture), else the colour.
function _scene_background(scene::Scene)
    texture = _scene_background_texture(scene)
    return texture === nothing ? getfield(scene, :background) : texture
end

# Assigning a Texture or CubeTexture sets the texture background; assigning a
# colour sets the colour and removes any texture background.
function _set_scene_background!(scene::Scene, value)
    if _scene_texture_background(value)
        _validated_scene_background_texture(value)
        _scene_state!(scene).background_texture = value
        return value
    end
    setfield!(scene, :background, convert(fieldtype(Scene, :background), value))
    state = _scene_state(scene)
    state === nothing || (state.background_texture = nothing)
    return value
end

function _validated_scene_background_texture(texture)
    faces = texture isa CubeTexture ? texture.faces : (texture,)
    for face in faces
        data = face.data
        (size(data, 1) > 0 && size(data, 2) > 0 && size(data, 3) >= 3) ||
            throw(ArgumentError("Scene background texture data must be non-empty with at least 3 channels"))
    end
    return texture
end

@noinline _throw_scene_environment() = throw(ArgumentError(
    "Scene environment must be a CubeTexture or nothing (convert an equirectangular " *
    "Texture with equirectangular_to_cubemap)"))

function _validated_scene_environment(value)
    value === nothing && return nothing
    value isa CubeTexture || _throw_scene_environment()
    return value
end

function _validated_scene_intensity(value, label::String)
    (value isa Real && !(value isa Bool)) ||
        throw(ArgumentError("$label must be a finite real number"))
    intensity = Float64(value)
    isfinite(intensity) || throw(ArgumentError("$label must be a finite real number"))
    return intensity
end

const _SCENE_EULER_ORDERS = (:XYZ, :YXZ, :ZXY, :ZYX, :YZX, :XZY)

function _validated_scene_rotation(value, label::String)
    value isa Euler ||
        throw(ArgumentError("$label must be an Euler with finite angles"))
    rotation = Euler(Float64(value.x), Float64(value.y), Float64(value.z), value.order)
    (isfinite(rotation.x) && isfinite(rotation.y) && isfinite(rotation.z)) ||
        throw(ArgumentError("$label must be an Euler with finite angles"))
    rotation.order in _SCENE_EULER_ORDERS ||
        throw(ArgumentError("$label order must be one of $(_SCENE_EULER_ORDERS); got $(repr(rotation.order))"))
    return rotation
end

# The scene's environment map (three.js `Scene.environment`), read and set as
# `scene.environment`; the Scene docstring describes how renderers use it.
function _scene_environment(scene::Scene)
    state = _scene_state(scene)
    return state === nothing ? nothing : state.environment
end

@inline function _scene_environment_intensity(scene::Scene)
    state = _scene_state(scene)
    return state === nothing ? 1.0 : state.environment_intensity
end

@inline function _scene_environment_rotation(scene::Scene)
    state = _scene_state(scene)
    return state === nothing ? Euler() : state.environment_rotation
end

@inline function _scene_background_texture(scene::Scene)
    state = _scene_state(scene)
    return state === nothing ? nothing : state.background_texture
end

@inline function _scene_background_intensity(scene::Scene)
    state = _scene_state(scene)
    return state === nothing ? 1.0 : state.background_intensity
end

@inline function _scene_background_blurriness(scene::Scene)
    state = _scene_state(scene)
    return state === nothing ? 0.0 : state.background_blurriness
end

@inline function _scene_background_rotation(scene::Scene)
    state = _scene_state(scene)
    return state === nothing ? Euler() : state.background_rotation
end

# Object3D.copy, then the Scene part of three.js Scene.copy.
function _copy_object3d_state!(dest::Scene, source::Scene)
    invoke(_copy_object3d_state!, Tuple{AbstractObject3D,AbstractObject3D}, dest, source)
    return _copy_scene_state!(dest, source)
end

# three.js Scene.copy (Scene.js): a source background and environment are
# cloned into the destination (a destination keeps its own environment when
# the source has none; the colour background field is copied with the other
# fields), and the intensities, blurriness and rotations are copied.
function _copy_scene_state!(dest::Scene, source::Scene)
    from = _scene_state(source)
    (from === nothing && _scene_state(dest) === nothing) && return dest
    to = _scene_state!(dest)
    if from === nothing
        to.environment_intensity = 1.0
        to.environment_rotation = Euler()
        to.background_texture = nothing
        to.background_intensity = 1.0
        to.background_blurriness = 0.0
        to.background_rotation = Euler()
        return dest
    end
    from.environment === nothing || (to.environment = clone(from.environment))
    to.environment_intensity = from.environment_intensity
    to.environment_rotation = from.environment_rotation
    to.background_texture = from.background_texture === nothing ? nothing :
                            clone(from.background_texture)
    to.background_intensity = from.background_intensity
    to.background_blurriness = from.background_blurriness
    to.background_rotation = from.background_rotation
    return dest
end

# ========================== Group ==========================

mutable struct Group <: AbstractObject3D
    position::Vec3{Float64}
    rotation::Euler{Float64}
    scale::Vec3{Float64}
    parent::Union{Nothing, AbstractObject3D}
    children::Vector{AbstractObject3D}
    visible::Bool
    name::String
    id::Int
    render_order::Float64  # three.js Object3D.renderOrder
    layers::Layers         # three.js Object3D.layers
    # three.js Object3D state added after 2.1 (`uuid`, `user_data`,
    # `animations`, `up`, `pivot`), held out of line and created on first assignment so
    # nodes keep their 2.1 size; read and set it as properties.
    @atomic _object3d::Union{Nothing,_Object3DState}
end

# Field layout before the out-of-line Object3D state (`uuid`, `user_data`,
# `animations`, `up`) was added (three.js defaults).
Group(args::Vararg{Any,10}) = Group(args..., _OBJECT3D_FIELD_DEFAULTS...)

# Field layouts before `render_order` and `layers` were added (three.js
# defaults 0 and channel 0 only).
Group(args::Vararg{Any,8}) = Group(args..., 0.0, Layers())
Group(args::Vararg{Any,9}) = Group(args..., Layers())

function Group(; name="Group")
    Group(Vec3(), Euler(), Vec3(1.0, 1.0, 1.0),
          nothing, AbstractObject3D[], true, name, _next_id())
end

get_position(o::Group) = o.position
get_rotation(o::Group) = o.rotation
get_scale(o::Group) = o.scale
get_children(o::Group) = o.children
get_parent(o::Group) = o.parent
is_visible(o::Group) = o.visible
set_parent!(o::Group, p) = (o.parent = p)

# ========================== Mesh ==========================

mutable struct Mesh <: AbstractObject3D
    position::Vec3{Float64}
    rotation::Euler{Float64}
    scale::Vec3{Float64}
    parent::Union{Nothing, AbstractObject3D}
    children::Vector{AbstractObject3D}
    visible::Bool
    name::String
    id::Int
    geometry::Any  # BufferGeometry
    material::Any  # AbstractMaterial
    flat_shading::Union{Nothing, Bool}  # nothing = follow renderer default; true/false = override
    cast_shadow::Bool
    receive_shadow::Bool
    morph_target_influences::Vector{Float64}
    morph_target_names::Vector{String}
    render_order::Float64  # three.js Object3D.renderOrder
    _render_group_order::Union{Nothing, Float64}  # group order of a render proxy's source
    layers::Layers         # three.js Object3D.layers
    # three.js Object3D state added after 2.1 (`uuid`, `user_data`,
    # `animations`, `up`, `pivot`), held out of line and created on first assignment so
    # nodes keep their 2.1 size; read and set it as properties.
    @atomic _object3d::Union{Nothing,_Object3DState}
end

# Field layout before the out-of-line Object3D state (`uuid`, `user_data`,
# `animations`, `up`) was added (three.js defaults).
Mesh(args::Vararg{Any,18}) = Mesh(args..., _OBJECT3D_FIELD_DEFAULTS...)

# Field layouts before `render_order` and `layers` were added (three.js
# defaults 0 and channel 0 only).
Mesh(args::Vararg{Any,15}) = Mesh(args..., 0.0, nothing, Layers())
Mesh(args::Vararg{Any,17}) = Mesh(args..., Layers())

function Mesh(geometry, material; name="Mesh", flat_shading=nothing,
              cast_shadow::Bool=false, receive_shadow::Bool=false,
              morph_target_influences=Float64[], morph_target_names=String[])
    Mesh(Vec3(), Euler(), Vec3(1.0, 1.0, 1.0),
         nothing, AbstractObject3D[], true, name, _next_id(),
         geometry, material, flat_shading, cast_shadow, receive_shadow,
         collect(Float64, morph_target_influences),
         collect(String, morph_target_names))
end

get_position(o::Mesh) = o.position
get_rotation(o::Mesh) = o.rotation
get_scale(o::Mesh) = o.scale
get_children(o::Mesh) = o.children
get_parent(o::Mesh) = o.parent
is_visible(o::Mesh) = o.visible
set_parent!(o::Mesh, p) = (o.parent = p)
apply_morph_targets(mesh::Mesh) =
    apply_morph_targets(mesh.geometry, mesh.morph_target_influences)
apply_morph_normals(mesh::Mesh) =
    apply_morph_normals(mesh.geometry, mesh.morph_target_influences)
apply_morph_tangents(mesh::Mesh) =
    apply_morph_tangents(mesh.geometry, mesh.morph_target_influences)

object_casts_shadow(obj) =
    hasproperty(obj, :cast_shadow) ? Bool(getproperty(obj, :cast_shadow)) : false
object_receives_shadow(obj) =
    hasproperty(obj, :receive_shadow) ? Bool(getproperty(obj, :receive_shadow)) : false

# ========================== Line ==========================

mutable struct LineObject <: AbstractObject3D
    position::Vec3{Float64}
    rotation::Euler{Float64}
    scale::Vec3{Float64}
    parent::Union{Nothing, AbstractObject3D}
    children::Vector{AbstractObject3D}
    visible::Bool
    name::String
    id::Int
    geometry::Any
    material::Any
    morph_target_influences::Vector{Float64}
    morph_target_names::Vector{String}
    render_order::Float64  # three.js Object3D.renderOrder
    cast_shadow::Bool      # three.js Object3D.castShadow (default false)
    layers::Layers         # three.js Object3D.layers
    # three.js Object3D state added after 2.1 (`uuid`, `user_data`,
    # `animations`, `up`, `pivot`), held out of line and created on first assignment so
    # nodes keep their 2.1 size; read and set it as properties.
    @atomic _object3d::Union{Nothing,_Object3DState}
end

# Field layout before the out-of-line Object3D state (`uuid`, `user_data`,
# `animations`, `up`) was added (three.js defaults).
LineObject(args::Vararg{Any,15}) = LineObject(args..., _OBJECT3D_FIELD_DEFAULTS...)

# Field layouts before `render_order`, `cast_shadow` and `layers` were added
# (three.js defaults 0, false and channel 0 only).
LineObject(args::Vararg{Any,12}) = LineObject(args..., 0.0, false, Layers())
LineObject(args::Vararg{Any,13}) = LineObject(args..., false, Layers())
LineObject(args::Vararg{Any,14}) = LineObject(args..., Layers())

# Shared read-only defaults: the keyword constructors below `collect` them
# into each node's own vectors, so a default empty vector is not allocated
# only to be copied.
const _NO_MORPH_INFLUENCES = Float64[]
const _NO_MORPH_NAMES = String[]

function LineObject(geometry, material; name="Line",
                    morph_target_influences=_NO_MORPH_INFLUENCES,
                    morph_target_names=_NO_MORPH_NAMES,
                    cast_shadow::Bool=false)
    LineObject(Vec3(), Euler(), Vec3(1.0, 1.0, 1.0),
              nothing, AbstractObject3D[], true, name, _next_id(),
              geometry, material, collect(Float64, morph_target_influences),
              collect(String, morph_target_names), 0.0, cast_shadow)
end

function LineObject(position::Vec3{Float64}, rotation::Euler{Float64},
                    scale::Vec3{Float64},
                    parent::Union{Nothing, AbstractObject3D},
                    children::Vector{AbstractObject3D},
                    visible::Bool, name::String, id::Int, geometry, material)
    LineObject(position, rotation, scale, parent, children, visible, name, id,
               geometry, material, Float64[], String[])
end

get_position(o::LineObject) = o.position
get_rotation(o::LineObject) = o.rotation
get_scale(o::LineObject) = o.scale
get_children(o::LineObject) = o.children
get_parent(o::LineObject) = o.parent
is_visible(o::LineObject) = o.visible
set_parent!(o::LineObject, p) = (o.parent = p)
apply_morph_targets(line::LineObject) =
    apply_morph_targets(line.geometry, line.morph_target_influences)

# ========================== Points ==========================

mutable struct PointsObject <: AbstractObject3D
    position::Vec3{Float64}
    rotation::Euler{Float64}
    scale::Vec3{Float64}
    parent::Union{Nothing, AbstractObject3D}
    children::Vector{AbstractObject3D}
    visible::Bool
    name::String
    id::Int
    geometry::Any
    material::Any
    morph_target_influences::Vector{Float64}
    morph_target_names::Vector{String}
    render_order::Float64  # three.js Object3D.renderOrder
    cast_shadow::Bool      # three.js Object3D.castShadow (default false)
    layers::Layers         # three.js Object3D.layers
    # three.js Object3D state added after 2.1 (`uuid`, `user_data`,
    # `animations`, `up`, `pivot`), held out of line and created on first assignment so
    # nodes keep their 2.1 size; read and set it as properties.
    @atomic _object3d::Union{Nothing,_Object3DState}
end

# Field layout before the out-of-line Object3D state (`uuid`, `user_data`,
# `animations`, `up`) was added (three.js defaults).
PointsObject(args::Vararg{Any,15}) = PointsObject(args..., _OBJECT3D_FIELD_DEFAULTS...)

# Field layouts before `render_order`, `cast_shadow` and `layers` were added
# (three.js defaults 0, false and channel 0 only).
PointsObject(args::Vararg{Any,12}) = PointsObject(args..., 0.0, false, Layers())
PointsObject(args::Vararg{Any,13}) = PointsObject(args..., false, Layers())
PointsObject(args::Vararg{Any,14}) = PointsObject(args..., Layers())

function PointsObject(geometry, material; name="Points",
                      morph_target_influences=_NO_MORPH_INFLUENCES,
                      morph_target_names=_NO_MORPH_NAMES,
                      cast_shadow::Bool=false)
    PointsObject(Vec3(), Euler(), Vec3(1.0, 1.0, 1.0),
                 nothing, AbstractObject3D[], true, name, _next_id(),
                 geometry, material, collect(Float64, morph_target_influences),
                 collect(String, morph_target_names), 0.0, cast_shadow)
end

function PointsObject(position::Vec3{Float64}, rotation::Euler{Float64},
                      scale::Vec3{Float64},
                      parent::Union{Nothing, AbstractObject3D},
                      children::Vector{AbstractObject3D},
                      visible::Bool, name::String, id::Int, geometry, material)
    PointsObject(position, rotation, scale, parent, children, visible, name, id,
                 geometry, material, Float64[], String[])
end

get_position(o::PointsObject) = o.position
get_rotation(o::PointsObject) = o.rotation
get_scale(o::PointsObject) = o.scale
get_children(o::PointsObject) = o.children
get_parent(o::PointsObject) = o.parent
is_visible(o::PointsObject) = o.visible
set_parent!(o::PointsObject, p) = (o.parent = p)
apply_morph_targets(points::PointsObject) =
    apply_morph_targets(points.geometry, points.morph_target_influences)

@_compute_world_matrix_method Object3D Scene Group Object3D Mesh LineObject PointsObject
@_compute_world_matrix_method Scene Scene Group Object3D Mesh LineObject PointsObject
@_compute_world_matrix_method Group Scene Group Object3D Mesh LineObject PointsObject
@_compute_world_matrix_method Mesh Scene Group Object3D Mesh LineObject PointsObject
@_compute_world_matrix_method LineObject Scene Group Object3D Mesh LineObject PointsObject
@_compute_world_matrix_method PointsObject Scene Group Object3D Mesh LineObject PointsObject

# ========================== Traversal ==========================

function traverse(obj::AbstractObject3D, callback::Function)
    callback(obj)
    for child in get_children(obj)
        traverse(child, callback)
    end
end

# Visibility-aware traversal: invisible nodes are skipped along with their
# entire subtree, matching three.js hierarchical visibility semantics.
function _count_meshes(obj::AbstractObject3D)
    is_visible(obj) || return 0
    n = obj isa Mesh ? 1 : 0
    @inbounds for child in get_children(obj)
        n += _count_meshes(child)
    end
    return n
end

function _fill_meshes!(meshes::Vector{Mesh}, obj::AbstractObject3D, i::Int)
    is_visible(obj) || return i
    if obj isa Mesh
        meshes[i] = obj
        i += 1
    end
    @inbounds for child in get_children(obj)
        i = _fill_meshes!(meshes, child, i)
    end
    return i
end

function _collect_meshes!(meshes::Vector{Mesh}, obj::AbstractObject3D)
    is_visible(obj) || return nothing
    obj isa Mesh && push!(meshes, obj)
    for child in get_children(obj)
        _collect_meshes!(meshes, child)
    end
    return nothing
end

function collect_meshes(scene::AbstractObject3D)
    meshes = Vector{Mesh}(undef, _count_meshes(scene))
    _fill_meshes!(meshes, scene, 1)
    return meshes
end

"""
    traverse_visible(object, callback)

Call `callback` on `object` and its descendants, skipping every invisible node
together with its subtree (three.js `Object3D.traverseVisible`).
"""
function traverse_visible(obj::AbstractObject3D, callback)
    is_visible(obj) || return nothing
    callback(obj)
    for child in get_children(obj)
        traverse_visible(child, callback)
    end
    return nothing
end

"""
    traverse_ancestors(object, callback)

Call `callback` on the parent of `object`, then on its parent and so on up to
the root; `object` itself is not visited (three.js
`Object3D.traverseAncestors`).
"""
function traverse_ancestors(obj::AbstractObject3D, callback)
    parent = get_parent(obj)
    while parent !== nothing
        callback(parent)
        parent = get_parent(parent)
    end
    return nothing
end

# ------------------------- Object3D state -------------------------

# Properties held in `_Object3DState` rather than in fields of the node.
const _OBJECT3D_STATE_PROPERTIES = (:uuid, :user_data, :animations, :up, :pivot,
                                    :frustum_culled)

# Whether `name` is read and set through the node's out-of-line state: a
# state property the node type does not store as a field of its own (cameras
# store `up`; a user-defined node type may store any of them). `cast_shadow`
# and `receive_shadow` belong to drawables, the node types with a `material`.
@inline _object3d_state_property(obj::AbstractObject3D, name::Symbol) =
    (name === :uuid || name === :user_data || name === :animations || name === :up ||
     name === :pivot || name === :frustum_culled ||
     ((name === :cast_shadow || name === :receive_shadow) &&
      hasfield(typeof(obj), :material) && hasfield(typeof(obj), :_object3d))) &&
    !hasfield(typeof(obj), name)

# A node's property names: its fields, then the state properties it reads
# through `getproperty` without a field of its own (`up`, `pivot` and
# `frustum_culled` read as their defaults on a node type without the state
# field; `uuid`, `user_data` and `animations` need it). One constant tuple per
# type, so `hasproperty(node, name)` with a literal `name` still folds when
# compiled.
@generated function _object3d_propertynames(::Type{T}) where {T<:AbstractObject3D}
    names = fieldnames(T)
    state = hasfield(T, :_object3d) ? _OBJECT3D_STATE_PROPERTIES :
            (:up, :pivot, :frustum_culled)
    if hasfield(T, :_object3d) && hasfield(T, :material)
        state = (state..., :cast_shadow, :receive_shadow)
    end
    return (names..., Tuple(name for name in state if !(name in names))...)
end

Base.propertynames(obj::AbstractObject3D, private::Bool=false) =
    _object3d_propertynames(typeof(obj))

@noinline _throw_object3d_state(obj::AbstractObject3D, name::Symbol) =
    throw(ArgumentError("$(nameof(typeof(obj))) has no `$name` property; a user-defined " *
                        "node type stores it in a field named `$name`, or holds " *
                        "`@atomic _object3d::Union{Nothing,Diff3D._Object3DState}`"))

# The node's state, or `nothing` while none has been created.
@inline _object3d_state(obj::AbstractObject3D) =
    hasfield(typeof(obj), :_object3d) ?
        getfield(obj, :_object3d)::Union{Nothing,_Object3DState} : nothing

@inline function _object3d_listeners(obj::AbstractObject3D)
    state = _object3d_state(obj)
    return state === nothing ? nothing : state.listeners
end

@inline function _emit_child_added!(parent, child)
    _object3d_listeners(child) === nothing || _emit_event!(child, (type=:added,))
    _object3d_listeners(parent) === nothing ||
        _emit_event!(parent, (type=:childadded, child=child))
    return nothing
end

@inline function _emit_child_removed!(parent, child)
    _object3d_listeners(child) === nothing || _emit_event!(child, (type=:removed,))
    _object3d_listeners(parent) === nothing ||
        _emit_event!(parent, (type=:childremoved, child=child))
    return nothing
end

# The node's state, created on first use (concurrent callers get one state).
function _object3d_state!(obj::AbstractObject3D, name::Symbol)
    hasfield(typeof(obj), :_object3d) || _throw_object3d_state(obj, name)
    current = @atomic obj._object3d
    current === nothing || return current
    fresh = _Object3DState()
    old, ok = @atomicreplace obj._object3d nothing => fresh
    return ok ? fresh : old::_Object3DState
end

@inline function Base.getproperty(obj::AbstractObject3D, name::Symbol)
    _object3d_state_property(obj, name) && return _object3d_property(obj, name)
    return getfield(obj, name)
end

@inline function Base.setproperty!(obj::AbstractObject3D, name::Symbol, value)
    _object3d_state_property(obj, name) && return _set_object3d_property!(obj, name, value)
    return setfield!(obj, name, convert(fieldtype(typeof(obj), name), value))
end

function _object3d_property(obj::AbstractObject3D, name::Symbol)
    name === :uuid && return object_uuid(obj)
    name === :user_data && return object_user_data(obj)
    name === :animations && return object_animations(obj)
    name === :pivot && return _object_pivot(obj)
    name === :frustum_culled && return _object_frustum_culled(obj)
    name === :cast_shadow && return _object_state_cast_shadow(obj)
    name === :receive_shadow && return _object_state_receive_shadow(obj)
    return _object_up(obj)
end

function _set_object3d_property!(obj::AbstractObject3D, name::Symbol, value)
    if name === :uuid
        id = convert(String, value)
        @atomic _object3d_state!(obj, name).uuid = id
        return value
    elseif name === :user_data
        data = convert(Dict{String,Any}, value)
        @atomic _object3d_state!(obj, name).user_data = data
        return value
    elseif name === :animations
        clips = convert(Vector{_AbstractAnimationClip}, value)
        @atomic _object3d_state!(obj, name).animations = clips
        return value
    elseif name === :pivot
        pivot = value === nothing ? nothing : convert(Vec3{Float64}, value)
        _object3d_state!(obj, name).pivot = pivot
        return value
    elseif name === :frustum_culled
        value isa Bool || throw(ArgumentError("frustum_culled must be a Bool"))
        state = _object3d_state(obj)
        if state === nothing
            # The default needs no state: a node creates none until it differs.
            value && hasfield(typeof(obj), :_object3d) && return value
            state = _object3d_state!(obj, name)
        end
        state.frustum_culled = value
        return value
    elseif name === :cast_shadow || name === :receive_shadow
        value isa Bool || throw(ArgumentError("$name must be a Bool"))
        state = _object3d_state(obj)
        if state === nothing
            # The default (false) needs no state.
            value || return value
            state = _object3d_state!(obj, name)
        end
        name === :cast_shadow ? (state.cast_shadow = value) : (state.receive_shadow = value)
        return value
    end
    up = convert(Vec3{Float64}, value)
    _object3d_state!(obj, name).up = up
    return value
end

# Copy the source's state into the destination as three.js Object3D.copy does
# (Object3D.js:1605-1652): the destination keeps its uuid, `userData` is
# copied deeply (a JSON round trip there), `animations` is sliced, `up`,
# `pivot`, `frustumCulled`, `castShadow` and `receiveShadow` are copied.
# Listeners stay with the destination.
function _copy_object3d_state!(dest::AbstractObject3D, source::AbstractObject3D)
    hasfield(typeof(dest), :_object3d) || return dest
    from = _object3d_state(source)
    to = _object3d_state(dest)
    (from === nothing && to === nothing) && return dest
    state = _Object3DState(to === nothing ? nothing : (@atomic to.uuid),
                           from === nothing || (@atomic from.user_data) === nothing ?
                               nothing : deepcopy(@atomic from.user_data),
                           from === nothing || (@atomic from.animations) === nothing ?
                               nothing : copy(@atomic from.animations),
                           from === nothing ? _DEFAULT_OBJECT_UP : from.up,
                           from === nothing ? nothing : from.pivot,
                           from === nothing ? true : from.frustum_culled,
                           from === nothing ? false : from.cast_shadow,
                           from === nothing ? false : from.receive_shadow,
                           to === nothing ? nothing : to.listeners)
    @atomic dest._object3d = state
    return dest
end

"""
    object_uuid(object) -> String

The node's UUID (three.js `Object3D.uuid`), also read as `object.uuid`. It is
generated with [`generate_uuid`](@ref) on first use and stays the same
afterwards; concurrent first calls agree on one value. [`copy!`](@ref Base.copy!)
keeps the destination's UUID and [`clone`](@ref) gives the clone a new one, as
in three.js; `deepcopy` copies it, as it copies `id`. Assign a specific UUID
with `object.uuid = id`.
"""
function object_uuid(obj::AbstractObject3D)
    hasfield(typeof(obj), :uuid) && return getfield(obj, :uuid)
    state = _object3d_state!(obj, :uuid)
    current = @atomic state.uuid
    current === nothing || return current
    fresh = generate_uuid()
    old, ok = @atomicreplace state.uuid nothing => fresh
    return ok ? fresh : old::String
end

"""
    object_user_data(object) -> Dict{String,Any}

The node's user data dictionary (three.js `Object3D.userData`), also read as
`object.user_data`, created empty on first use. Renderers do not read it; the
FBX loader fills it, and [`save_gltf`](@ref) and [`load_gltf`](@ref) carry it
as node `extras` (GLTFExporter `serializeUserData`, GLTFLoader
`assignExtrasToUserData`); the WebGL and USDZ exports leave it out, as the
three.js USDZExporter does.
[`copy!`](@ref Base.copy!) and [`clone`](@ref) give the destination a deep copy
(`deepcopy`), as three.js `Object3D.copy` copies `userData` through a JSON
round trip. Replace it with `object.user_data = dict`.
"""
function object_user_data(obj::AbstractObject3D)
    hasfield(typeof(obj), :user_data) && return getfield(obj, :user_data)
    state = _object3d_state!(obj, :user_data)
    current = @atomic state.user_data
    current === nothing || return current
    fresh = Dict{String,Any}()
    old, ok = @atomicreplace state.user_data nothing => fresh
    return ok ? fresh : old::Dict{String,Any}
end

"""
    object_animations(object) -> Vector

The animation clips attached to the node (three.js `Object3D.animations`),
also read as `object.animations`, created empty on first use. As in three.js
the list is metadata: loaders put the clips they parse on the root they return
(the FBX and Collada loaders, as FBXLoader and ColladaLoader do), and nothing
plays them unless they are given to an animation mixer or a `WebGLExportCase`.
Elements are `AnimationClip`s; [`copy!`](@ref Base.copy!) and [`clone`](@ref)
give the destination a new list of the same clips (three.js
`animations.slice()`). Replace the list with `object.animations = clips`.
"""
function object_animations(obj::AbstractObject3D)
    hasfield(typeof(obj), :animations) && return getfield(obj, :animations)
    state = _object3d_state!(obj, :animations)
    current = @atomic state.animations
    current === nothing || return current
    fresh = _AbstractAnimationClip[]
    old, ok = @atomicreplace state.animations nothing => fresh
    return ok ? fresh : old::Vector{_AbstractAnimationClip}
end

# The `up` vector `look_at!` uses (three.js Object3D.up, default (0, 1, 0)).
@inline function _object_up(obj::AbstractObject3D)
    hasfield(typeof(obj), :up) && return convert(Vec3{Float64}, getfield(obj, :up))
    state = _object3d_state(obj)
    return state === nothing ? _DEFAULT_OBJECT_UP : state.up
end

# Never mutated or handed out: the value a lazily created `user_data` or
# `animations` stands for before it is created.
const _EMPTY_OBJECT_USER_DATA = Dict{String,Any}()
const _EMPTY_OBJECT_ANIMATIONS = _AbstractAnimationClip[]

# Property match of the three.js getObjectByProperty / getObjectsByProperty
# test. It reads the state without creating it: a uuid that was never read or
# assigned matches no value (a later read generates a fresh random one), and
# an uncreated `user_data` or `animations` compares as the empty collection it
# stands for.
function _object_property_matches(obj::AbstractObject3D, name::Symbol, value)
    if _object3d_state_property(obj, name)
        name === :up && return isequal(_object_up(obj), value)
        name === :pivot && return isequal(_object_pivot(obj), value)
        name === :frustum_culled && return isequal(_object_frustum_culled(obj), value)
        name === :cast_shadow && return isequal(_object_state_cast_shadow(obj), value)
        name === :receive_shadow && return isequal(_object_state_receive_shadow(obj), value)
        state = _object3d_state(obj)
        current = state === nothing ? nothing :
                  name === :uuid ? (@atomic state.uuid) :
                  name === :user_data ? (@atomic state.user_data) :
                  (@atomic state.animations)
        if current === nothing
            name === :uuid && return false
            return isequal(name === :user_data ? _EMPTY_OBJECT_USER_DATA :
                           _EMPTY_OBJECT_ANIMATIONS, value)
        end
        return isequal(current, value)
    end
    return hasproperty(obj, name) && isequal(getproperty(obj, name), value)
end

"""
    get_object_by_property(root, name::Symbol, value) -> object or nothing

First node, in depth-first pre-order starting at `root` itself, whose
property `name` is equal (`isequal`) to `value` (three.js
`Object3D.getObjectByProperty`). Returns `nothing` when no node matches.
`name = :uuid` matches the [`object_uuid`](@ref) of nodes whose UUID has been
read or assigned.
"""
function get_object_by_property(obj::AbstractObject3D, name::Symbol, value)
    _object_property_matches(obj, name, value) && return obj
    for child in get_children(obj)
        found = get_object_by_property(child, name, value)
        found === nothing || return found
    end
    return nothing
end

"""
    get_object_by_name(root, name) -> object or nothing

First node named `name` in depth-first pre-order from `root` (three.js
`Object3D.getObjectByName`).
"""
get_object_by_name(obj::AbstractObject3D, name::AbstractString) =
    get_object_by_property(obj, :name, name)

"""
    get_object_by_id(root, id) -> object or nothing

Node with object id `id` in the subtree of `root` (three.js
`Object3D.getObjectById`).
"""
get_object_by_id(obj::AbstractObject3D, id::Integer) =
    get_object_by_property(obj, :id, id)

"""
    get_objects_by_property(root, name::Symbol, value, result=AbstractObject3D[]) -> result

Every node, in depth-first pre-order starting at `root` itself, whose property
`name` is equal (`isequal`) to `value`, appended to `result` (three.js
`Object3D.getObjectsByProperty`). The test is the one of
[`get_object_by_property`](@ref); `get_objects_by_property(root, :name, "a")`
finds every node named `"a"`.
"""
function get_objects_by_property(obj::AbstractObject3D, name::Symbol, value,
                                 result::AbstractVector=AbstractObject3D[])
    _object_property_matches(obj, name, value) && push!(result, obj)
    for child in get_children(obj)
        get_objects_by_property(child, name, value, result)
    end
    return result
end

"""
    remove_from_parent!(object) -> object

Detach `object` from its parent, if it has one (three.js
`Object3D.removeFromParent`).
"""
function remove_from_parent!(obj::AbstractObject3D)
    parent = get_parent(obj)
    parent === nothing || remove!(parent, obj)
    return obj
end

"""
    clear_children!(object) -> object

Remove every child of `object` (three.js `Object3D.clear`).
"""
function clear_children!(obj::AbstractObject3D)
    children = get_children(obj)
    if _has_listeners(_object3d_listeners(obj), :childremoved) ||
       any(child -> _has_listeners(_object3d_listeners(child), :removed), children)
        # As in three.js, listeners can edit the tree. Visit the original
        # children in order and let remove! handle ones already detached.
        for child in copy(children)
            remove!(obj, child)
        end
    else
        for child in children
            set_parent!(child, nothing)
        end
        empty!(children)
        _forget_all_children!(obj)
    end
    return obj
end

# ------------------------- Transform helpers -------------------------
# Diff3D stores an Euler rotation; three.js stores the equivalent quaternion
# and re-derives the Euler angles with the same order after each change.

@inline function _object_quaternion(obj::AbstractObject3D)
    rotation = get_rotation(obj)
    return quat_from_euler(rotation.x, rotation.y, rotation.z; order=rotation.order)
end

@noinline _throw_object_vector(label::String) =
    throw(ArgumentError("$label must be a Vec3 with finite components"))

@inline function _validated_object_vector(value, label::String)
    value isa Vec3 || _throw_object_vector(label)
    vector = convert(Vec3{Float64}, value)
    isfinite(vector.x) && isfinite(vector.y) && isfinite(vector.z) ||
        _throw_object_vector(label)
    return vector
end

@inline function _validated_object_scalar(value, label::String)
    value isa Real && !(value isa Bool) ||
        throw(ArgumentError("$label must be finite"))
    scalar = Float64(value)
    isfinite(scalar) || throw(ArgumentError("$label must be finite"))
    return scalar
end

function _set_object_quaternion!(obj::AbstractObject3D, q::Quaternion)
    _object_rotation_settable(obj)
    rotation = euler_from_quaternion(quat_normalize(q), get_rotation(obj).order)
    isfinite(rotation.x) && isfinite(rotation.y) && isfinite(rotation.z) ||
        throw(ArgumentError("$(nameof(typeof(obj))) rotation update is not finite"))
    obj.rotation = rotation
    return obj
end

# Hook for node types whose rendered orientation does not come from
# `rotation` (target-aimed cameras); see cameras.jl.
@inline _object_rotation_settable(::AbstractObject3D) = nothing

"""
    rotate_on_axis!(object, axis, angle) -> object

Rotate `object` by `angle` radians about the unit `axis` in its local space
(three.js `Object3D.rotateOnAxis`). The Euler order of `object.rotation` is
kept.
"""
function rotate_on_axis!(obj::AbstractObject3D, axis::Vec3, angle::Real)
    _validate_object_transform(obj)
    a = _validated_object_vector(axis, "rotate_on_axis! axis")
    q = quat_from_axis_angle(a, _validated_object_scalar(angle, "rotate_on_axis! angle"))
    return _set_object_quaternion!(obj, quat_multiply(_object_quaternion(obj), q))
end

"""
    rotate_on_world_axis!(object, axis, angle) -> object

Rotate `object` by `angle` radians about the unit `axis` given in its parent's
frame, which is world space for an unrotated parent (three.js
`Object3D.rotateOnWorldAxis`, which also assumes no rotated parent).
"""
function rotate_on_world_axis!(obj::AbstractObject3D, axis::Vec3, angle::Real)
    _validate_object_transform(obj)
    a = _validated_object_vector(axis, "rotate_on_world_axis! axis")
    q = quat_from_axis_angle(a, _validated_object_scalar(angle, "rotate_on_world_axis! angle"))
    return _set_object_quaternion!(obj, quat_multiply(q, _object_quaternion(obj)))
end

"""
    rotate_x!(object, angle) -> object

Rotate about the local x axis (three.js `Object3D.rotateX`).
"""
rotate_x!(obj::AbstractObject3D, angle::Real) =
    rotate_on_axis!(obj, Vec3(1.0, 0.0, 0.0), angle)

"""
    rotate_y!(object, angle) -> object

Rotate about the local y axis (three.js `Object3D.rotateY`).
"""
rotate_y!(obj::AbstractObject3D, angle::Real) =
    rotate_on_axis!(obj, Vec3(0.0, 1.0, 0.0), angle)

"""
    rotate_z!(object, angle) -> object

Rotate about the local z axis (three.js `Object3D.rotateZ`).
"""
rotate_z!(obj::AbstractObject3D, angle::Real) =
    rotate_on_axis!(obj, Vec3(0.0, 0.0, 1.0), angle)

"""
    translate_on_axis!(object, axis, distance) -> object

Move `object` by `distance` along the unit `axis` in its local (rotated)
frame (three.js `Object3D.translateOnAxis`).
"""
function translate_on_axis!(obj::AbstractObject3D, axis::Vec3, distance::Real)
    _validate_object_transform(obj)
    a = _validated_object_vector(axis, "translate_on_axis! axis")
    d = _validated_object_scalar(distance, "translate_on_axis! distance")
    position = get_position(obj) + quat_rotate_vector(_object_quaternion(obj), a) * d
    obj.position = _validated_object_vector(position, "translate_on_axis! position")
    return obj
end

"""
    translate_x!(object, distance) -> object

Move along the local x axis (three.js `Object3D.translateX`).
"""
translate_x!(obj::AbstractObject3D, distance::Real) =
    translate_on_axis!(obj, Vec3(1.0, 0.0, 0.0), distance)

"""
    translate_y!(object, distance) -> object

Move along the local y axis (three.js `Object3D.translateY`).
"""
translate_y!(obj::AbstractObject3D, distance::Real) =
    translate_on_axis!(obj, Vec3(0.0, 1.0, 0.0), distance)

"""
    translate_z!(object, distance) -> object

Move along the local z axis (three.js `Object3D.translateZ`).
"""
translate_z!(obj::AbstractObject3D, distance::Real) =
    translate_on_axis!(obj, Vec3(0.0, 0.0, 1.0), distance)

"""
    local_to_world(object, point) -> Vec3

Transform `point` from the local space of `object` to world space (three.js
`Object3D.localToWorld`).
"""
local_to_world(obj::AbstractObject3D, point::Vec3) =
    mat4_transform_point(compute_world_matrix(obj), point)

"""
    world_to_local(object, point) -> Vec3

Transform the world-space `point` into the local space of `object` (three.js
`Object3D.worldToLocal`).
"""
world_to_local(obj::AbstractObject3D, point::Vec3) =
    mat4_transform_point(mat4_inverse(compute_world_matrix(obj)), point)

"""
    get_world_position(object) -> Vec3

World-space position of `object` (three.js `Object3D.getWorldPosition`).
"""
function get_world_position(obj::AbstractObject3D)
    e = compute_world_matrix(obj).e
    return Vec3(e[13], e[14], e[15])
end

"""
    get_world_quaternion(object) -> Quaternion

Rotation part of the world matrix of `object`, from `mat4_decompose` (three.js
`Object3D.getWorldQuaternion`).
"""
get_world_quaternion(obj::AbstractObject3D) = mat4_decompose(compute_world_matrix(obj))[2]

"""
    get_world_scale(object) -> Vec3

Scale part of the world matrix of `object`, from `mat4_decompose` (three.js
`Object3D.getWorldScale`).
"""
get_world_scale(obj::AbstractObject3D) = mat4_decompose(compute_world_matrix(obj))[3]

"""
    get_world_direction(object) -> Vec3

Unit world direction of the local +z axis of `object` (three.js
`Object3D.getWorldDirection`). Cameras return their viewing direction, the
local -z axis, as three.js `Camera.getWorldDirection` does.
"""
function get_world_direction(obj::AbstractObject3D)
    e = compute_world_matrix(obj).e
    return normalize(Vec3(e[9], e[10], e[11]))
end

# Rotation part of a world matrix with the column scales removed
# (three.js Matrix4.extractRotation followed by Quaternion.setFromRotationMatrix).
_world_rotation_quaternion(world::Mat4) =
    quat_from_rotation_matrix(mat4_extract_rotation(world))

# three.js Object3D.lookAt (src/core/Object3D.js:609-643): cameras and lights
# point their -z axis at the target, other objects their +z axis.
function _look_at_quaternion(obj::AbstractObject3D, target::Vec3, up::Vec3,
                             eye_convention::Bool)
    _validate_object_transform(obj)
    world = compute_world_matrix(obj)
    position = Vec3(world.e[13], world.e[14], world.e[15])
    view = eye_convention ? mat4_look_at(position, target, up) :
                            mat4_look_at(target, position, up)
    q = quat_from_rotation_matrix(mat4_transpose(view))
    parent = get_parent(obj)
    parent === nothing && return q
    parent_rotation = _world_rotation_quaternion(compute_world_matrix(parent))
    return quat_multiply(quat_invert(quat_normalize(parent_rotation)), q)
end

"""
    look_at!(object, target; up=object.up) -> object

Rotate `object` so that its local +z axis points at the world-space `target`
(three.js `Object3D.lookAt`), accounting for the world transform of its
parent. The world up direction is the object's own `up` (three.js
`Object3D.up`, default `Vec3(0, 1, 0)`) unless `up` is given. Lights point
their -z axis at `target` as in three.js. Cameras have their own method that
also aims their `target`.
"""
function look_at!(obj::AbstractObject3D, target::Vec3; up::Vec3=_object_up(obj))
    point = _validated_object_vector(target, "look_at! target")
    up_vector = _validated_object_vector(up, "look_at! up")
    eye = obj isa AbstractLight
    return _set_object_quaternion!(obj, _look_at_quaternion(obj, point, up_vector, eye))
end

@noinline _throw_object_apply(label::String, what::String) =
    throw(ArgumentError("$label $what"))

function _validated_object_quaternion(q, label::String)
    q isa Quaternion || _throw_object_apply(label, "quaternion must be a Quaternion")
    all(isfinite, (q.x, q.y, q.z, q.w)) ||
        _throw_object_apply(label, "quaternion must have finite components")
    iszero(q.x) && iszero(q.y) && iszero(q.z) && iszero(q.w) &&
        _throw_object_apply(label, "quaternion must be non-zero")
    return quat_normalize(convert(Quaternion{Float64}, q))
end

# Store a decomposed local transform, keeping the Euler order.
function _set_object_trs!(obj::AbstractObject3D, position::Vec3, quaternion::Quaternion,
                          scale::Vec3, label::String)
    all(isfinite, (position.x, position.y, position.z, quaternion.x, quaternion.y,
                   quaternion.z, quaternion.w, scale.x, scale.y, scale.z)) ||
        _throw_object_apply(label, "produces a non-finite local transform")
    _object_rotation_settable(obj)
    rotation = euler_from_quaternion(quaternion, get_rotation(obj).order)
    obj.position = position
    obj.rotation = rotation
    obj.scale = scale
    return obj
end

"""
    apply_matrix4!(object, matrix::Mat4) -> object

Apply `matrix` to the node's local transform (three.js `Object3D.applyMatrix4`):
the local matrix is premultiplied by `matrix` and decomposed into `position`,
`rotation` (keeping its Euler order) and `scale`, so shear is dropped and a
singular product gives the identity rotation and unit scale, as three.js
`Matrix4.decompose` does. As in three.js the decomposed matrix includes a
`pivot`'s offset, which stays set and is applied again. Where the product has
shear three.js keeps the non-unit quaternion it extracts; Diff3D stores Euler
angles of the normalized rotation, so such results differ slightly. A camera
aimed by `target` and `up` (not allowed with a `pivot`) keeps that form:
its position, aim and up are those of the decomposed matrix, with the target at
the transformed target's distance. Raises `ArgumentError` for a matrix with
non-finite entries or a non-finite result, leaving `object` unchanged.
"""
function apply_matrix4!(obj::AbstractObject3D, matrix::Mat4)
    m = _validated_object_matrix(matrix, "apply_matrix4!")
    position, quaternion, scale = mat4_decompose(m * compute_local_matrix(obj))
    return _set_object_trs!(obj, position, quaternion, scale, "apply_matrix4!")
end

function _validated_object_matrix(matrix::Mat4, label::String)
    all(isfinite, matrix.e) || _throw_object_apply(label, "matrix entries must be finite")
    return convert(Mat4{Float64}, matrix)
end

"""
    apply_quaternion!(object, q::Quaternion) -> object

Premultiply the node's rotation by `q`, a rotation about the node's origin in
its parent's frame (three.js `Object3D.applyQuaternion`). `q` is normalized
first, since Diff3D stores the rotation as Euler angles; a camera aimed by
`target` and `up` has both rotated about its position. Raises `ArgumentError`
for a zero or non-finite `q`.
"""
function apply_quaternion!(obj::AbstractObject3D, q::Quaternion)
    rotation = _validated_object_quaternion(q, "apply_quaternion!")
    _validate_object_transform(obj)
    return _set_object_quaternion!(obj, quat_multiply(rotation, _object_quaternion(obj)))
end

"""
    attach!(parent, child) -> parent

Move `child` under `parent` using its current world transform (three.js
`Object3D.attach`). The new local transform is decomposed into position,
rotation (keeping the Euler order) and scale. Decomposition drops shear from
non-uniform ancestor scales. A set `pivot` stays in place and is applied
again after decomposition, as in [`apply_matrix4!`](@ref).
"""
function attach!(parent::AbstractObject3D, child::AbstractObject3D)
    position, rotation, scale = _attached_object_trs(parent, child)
    # A removal callback may throw or move the child elsewhere. Commit the
    # new local transform only after linking, before notifying addition listeners.
    linked = _link_child!(parent, child)
    child.position = position
    child.rotation = rotation
    child.scale = scale
    linked && _emit_child_added!(parent, child)
    return parent
end

function _attached_object_trs(parent::AbstractObject3D, child::AbstractObject3D)
    _check_child_link(parent, child)
    _validate_object_transform(child)
    old_parent = get_parent(child)
    parent_world = compute_world_matrix(parent)
    !iszero(_mat4_linear_orientation_sign(parent_world)) ||
        throw(ArgumentError("attach! parent world matrix must be invertible"))
    to_new = mat4_inverse(parent_world)
    old_parent === nothing || (to_new = to_new * compute_world_matrix(old_parent))
    position, quaternion, scale = mat4_decompose(to_new * compute_local_matrix(child))
    all(isfinite, (position.x, position.y, position.z, quaternion.x, quaternion.y,
                   quaternion.z, quaternion.w, scale.x, scale.y, scale.z)) ||
        throw(ArgumentError("attach! produces a non-finite local transform"))
    return position, euler_from_quaternion(quaternion, get_rotation(child).order), scale
end
