# --------------------------------------------------------------------------
# Material types mirroring three.js material hierarchy.
# --------------------------------------------------------------------------

abstract type AbstractMaterial end

@noinline function _throw_material_unit_interval(name::Symbol)
    throw(ArgumentError("material $name must be finite and between 0 and 1"))
end

@inline function _validated_material_unit_interval(value, name::Symbol)
    value isa Bool && _throw_material_unit_interval(name)
    result = Float64(value)
    isfinite(result) && 0.0 <= result <= 1.0 ||
        _throw_material_unit_interval(name)
    return result
end

@noinline function _throw_material_nonnegative(name::Symbol)
    throw(ArgumentError("material $name must be finite and non-negative"))
end

@inline function _validated_material_nonnegative(value, name::Symbol)
    value isa Bool && _throw_material_nonnegative(name)
    result = Float64(value)
    isfinite(result) && result >= 0.0 || _throw_material_nonnegative(name)
    return result
end

@noinline function _throw_material_at_least_one(name::Symbol)
    throw(ArgumentError("material $name must be finite and at least 1"))
end

@inline function _validated_material_at_least_one(value, name::Symbol)
    value isa Bool && _throw_material_at_least_one(name)
    result = Float64(value)
    isfinite(result) && result >= 1.0 || _throw_material_at_least_one(name)
    return result
end

@noinline function _throw_material_finite(name::Symbol)
    throw(ArgumentError("material $name must be finite"))
end

@inline function _validated_material_finite(value, name::Symbol)
    value isa Bool && _throw_material_finite(name)
    result = Float64(value)
    isfinite(result) || _throw_material_finite(name)
    return result
end

@noinline function _throw_material_color(name::Symbol)
    throw(ArgumentError("material $name must be a Color3 with finite components"))
end

@inline function _validated_material_color(value, name::Symbol)
    value isa Color3 || _throw_material_color(name)
    color = convert(Color3{Float64}, value)
    isfinite(color.r) && isfinite(color.g) && isfinite(color.b) ||
        _throw_material_color(name)
    return color
end

@inline function _validated_material_side(side)
    (side === :front || side === :back || side === :double) ||
        throw(ArgumentError("material side must be one of :front, :back, or :double"))
    return side
end

@inline _validated_material_opacity(value) =
    _validated_material_unit_interval(value, :opacity)
@inline _validated_material_alpha_test(value) =
    _validated_material_unit_interval(value, :alpha_test)
@inline _validated_material_metalness(value) =
    _validated_material_unit_interval(value, :metalness)
@inline _validated_material_roughness(value) =
    _validated_material_unit_interval(value, :roughness)
# three.js `normalScale` / `clearcoatNormalScale` are Vector2s that multiply the
# tangent-space x and y of the sampled normal (normal_fragment_maps.glsl.js:
# `mapN.xy *= normalScale`); a negative y flips a left-handed normal map. A
# Real stays stored as one Float64 applied to both axes, as before; a Vec2 is
# stored per axis.
const _MaterialNormalScale = Union{Float64,Vec2{Float64}}

@inline function _validated_material_normal_scale_value(value, name::Symbol)
    value isa Vec2 &&
        return Vec2{Float64}(_validated_material_finite(value.x, name),
                             _validated_material_finite(value.y, name))
    value isa Real && return _validated_material_finite(value, name)
    throw(ArgumentError("material $name must be a finite Real or a Vec2 with finite components"))
end
@inline _validated_material_normal_scale(value) =
    _validated_material_normal_scale_value(value, :normal_scale)
@inline _validated_material_clearcoat_normal_scale(value) =
    _validated_material_normal_scale_value(value, :clearcoat_normal_scale)
@inline _validated_material_emissive_intensity(value) =
    _validated_material_finite(value, :emissive_intensity)
@inline _validated_material_ao_map_intensity(value) =
    _validated_material_finite(value, :ao_map_intensity)
@inline _validated_material_light_map_intensity(value) =
    _validated_material_finite(value, :light_map_intensity)
@inline _validated_material_env_map_intensity(value) =
    _validated_material_finite(value, :env_map_intensity)
@inline _validated_material_sprite_rotation(value) =
    _validated_material_finite(value, :rotation)

@inline _validate_material_parameters(::AbstractMaterial) = nothing

# ========================== Blending ==========================

const _BLENDING_MODES = (:none, :normal, :additive, :subtractive, :multiply, :custom)
const _BLEND_EQUATIONS = (:add, :subtract, :reverse_subtract, :min, :max)
const _BLEND_FACTORS = (:zero, :one, :src_color, :one_minus_src_color, :src_alpha,
                        :one_minus_src_alpha, :dst_alpha, :one_minus_dst_alpha,
                        :dst_color, :one_minus_dst_color, :src_alpha_saturate,
                        :constant_color, :one_minus_constant_color,
                        :constant_alpha, :one_minus_constant_alpha)

"""
    MaterialBlending(; blending=:normal, blend_equation=:add,
                     blend_src=:src_alpha, blend_dst=:one_minus_src_alpha,
                     blend_equation_alpha=nothing, blend_src_alpha=nothing,
                     blend_dst_alpha=nothing, blend_color=Color3(0.0, 0.0, 0.0),
                     blend_alpha=0.0, premultiplied_alpha=false)

Framebuffer blending of a material: three.js `Material.blending`, `blendEquation`,
`blendSrc`, `blendDst`, their `*Alpha` variants, `blendColor`, `blendAlpha` and
`premultipliedAlpha`, with the three.js defaults. Every material keyword
constructor that can blend accepts these keywords and stores the result in its
`blending` field; [`material_blending`](@ref) reads it.

`blending` selects the mode (`NoBlending` … `CustomBlending`): `:none`,
`:normal`, `:additive`, `:subtractive`, `:multiply` or `:custom`. The fixed modes
use the factors `WebGLState.setBlending` installs; `:subtractive` and `:multiply`
exist only with `premultiplied_alpha=true` (three.js reports an error otherwise),
so other combinations raise `ArgumentError`. `:custom` uses `blend_equation`
(`:add`, `:subtract`, `:reverse_subtract`, `:min`, `:max`) and the factors
`blend_src`/`blend_dst` (`:zero`, `:one`, `:src_color`, `:one_minus_src_color`,
`:src_alpha`, `:one_minus_src_alpha`, `:dst_alpha`, `:one_minus_dst_alpha`,
`:dst_color`, `:one_minus_dst_color`, `:src_alpha_saturate`, `:constant_color`,
`:one_minus_constant_color`, `:constant_alpha`, `:one_minus_constant_alpha`);
`blend_color` and `blend_alpha` are the constant colour and alpha. As in WebGL, a
constant-colour factor cannot be paired with a constant-alpha factor in one
`blend_src`/`blend_dst` pair. `premultiplied_alpha=true` multiplies the fragment
colour by its alpha before blending (premultiplied_alpha_fragment.glsl.js).

As in three.js, a material blends when it is `transparent` or when its mode is
not `:normal` (WebGLState.setMaterial). The CPU renderers draw such materials in
their back-to-front blended pass; `render_pooled!` and `render_tiled!` skip them
as they skip transparent meshes, and `soft_render_scene` rejects a mode other
than `:normal`.

Render targets have no alpha channel, so a destination alpha is 1, as in three.js's
default opaque canvas (`alpha: false`): `:dst_alpha` is one,
`:one_minus_dst_alpha` and the colour part of `:src_alpha_saturate` are zero, and
the `*_alpha` equation and factors, which only write destination alpha, have no
visible effect. Fixed-point framebuffer semantics apply to every mode other than
default `:normal` blending: source, destination, constants and result are clamped
to `[0, 1]`.
"""
struct MaterialBlending
    mode::Symbol
    equation::Symbol
    src::Symbol
    dst::Symbol
    equation_alpha::Union{Nothing,Symbol}
    src_alpha::Union{Nothing,Symbol}
    dst_alpha::Union{Nothing,Symbol}
    color::Color3{Float64}
    alpha::Float64
    premultiplied_alpha::Bool

    function MaterialBlending(mode::Symbol, equation::Symbol, src::Symbol, dst::Symbol,
                              equation_alpha::Union{Nothing,Symbol},
                              src_alpha::Union{Nothing,Symbol},
                              dst_alpha::Union{Nothing,Symbol},
                              color::Color3, alpha, premultiplied_alpha::Bool)
        mode in _BLENDING_MODES ||
            throw(ArgumentError("blending must be one of $(join(_BLENDING_MODES, ", "))"))
        _validated_blend_equation(equation, :blend_equation)
        _validated_blend_factor(src, :blend_src)
        _validated_blend_factor(dst, :blend_dst)
        equation_alpha === nothing ||
            _validated_blend_equation(equation_alpha, :blend_equation_alpha)
        src_alpha === nothing || _validated_blend_factor(src_alpha, :blend_src_alpha)
        dst_alpha === nothing || _validated_blend_factor(dst_alpha, :blend_dst_alpha)
        if (mode === :subtractive || mode === :multiply) && !premultiplied_alpha
            # WebGLState.setBlending:682-688 reports an error and leaves the
            # previous blend function in place.
            throw(ArgumentError("blending :$mode requires premultiplied_alpha=true"))
        end
        if mode === :custom
            # WebGL 1.0 §6.13 / WebGL 2.0 §5.14.4: INVALID_OPERATION.
            _blend_constant_kind(src) * _blend_constant_kind(dst) == 2 &&
                throw(ArgumentError(
                    "blend_src and blend_dst cannot combine a constant-color and a constant-alpha factor"))
        end
        blend_color = _validated_material_color(color, :blend_color)
        blend_alpha = _validated_material_finite(alpha, :blend_alpha)
        return new(mode, equation, src, dst, equation_alpha, src_alpha, dst_alpha,
                   blend_color, blend_alpha, premultiplied_alpha)
    end
end

MaterialBlending(; blending=:normal, blend_equation=:add, blend_src=:src_alpha,
                 blend_dst=:one_minus_src_alpha, blend_equation_alpha=nothing,
                 blend_src_alpha=nothing, blend_dst_alpha=nothing,
                 blend_color=Color3(0.0, 0.0, 0.0), blend_alpha=0.0,
                 premultiplied_alpha=false) =
    _material_blending_keywords(blending, blend_equation, blend_src, blend_dst,
                                blend_equation_alpha, blend_src_alpha, blend_dst_alpha,
                                blend_color, blend_alpha, premultiplied_alpha)

Base.:(==)(a::MaterialBlending, b::MaterialBlending) =
    a.mode === b.mode && a.equation === b.equation && a.src === b.src &&
    a.dst === b.dst && a.equation_alpha === b.equation_alpha &&
    a.src_alpha === b.src_alpha && a.dst_alpha === b.dst_alpha &&
    a.color == b.color && a.alpha == b.alpha &&
    a.premultiplied_alpha == b.premultiplied_alpha
Base.hash(b::MaterialBlending, h::UInt) =
    hash((b.mode, b.equation, b.src, b.dst, b.equation_alpha, b.src_alpha,
          b.dst_alpha, b.color.r, b.color.g, b.color.b, b.alpha,
          b.premultiplied_alpha), hash(MaterialBlending, h))

@inline _blend_constant_kind(factor::Symbol) =
    (factor === :constant_color || factor === :one_minus_constant_color) ? 1 :
    (factor === :constant_alpha || factor === :one_minus_constant_alpha) ? 2 : 0

function _validated_blend_equation(value::Symbol, name::Symbol)
    value in _BLEND_EQUATIONS ||
        throw(ArgumentError("$name must be one of $(join(_BLEND_EQUATIONS, ", "))"))
    return value
end

function _validated_blend_factor(value::Symbol, name::Symbol)
    value in _BLEND_FACTORS ||
        throw(ArgumentError("$name must be one of $(join(_BLEND_FACTORS, ", "))"))
    return value
end

const _DEFAULT_MATERIAL_BLENDING =
    MaterialBlending(:normal, :add, :src_alpha, :one_minus_src_alpha, nothing,
                     nothing, nothing, Color3(0.0, 0.0, 0.0), 0.0, false)

# Keyword front end shared by the material constructors. `blending` may also be
# a complete `MaterialBlending` (as when a material is copied); the separate
# keywords must then keep their defaults.
function _material_blending_keywords(blending, blend_equation, blend_src, blend_dst,
                                     blend_equation_alpha, blend_src_alpha,
                                     blend_dst_alpha, blend_color, blend_alpha,
                                     premultiplied_alpha)
    if blending isa MaterialBlending
        (blend_equation === :add && blend_src === :src_alpha &&
         blend_dst === :one_minus_src_alpha && blend_equation_alpha === nothing &&
         blend_src_alpha === nothing && blend_dst_alpha === nothing &&
         blend_color == Color3(0.0, 0.0, 0.0) && blend_alpha == 0.0 &&
         premultiplied_alpha === false) ||
            throw(ArgumentError(
                "pass either a MaterialBlending as `blending` or the separate blend keywords"))
        return blending
    end
    blending isa Symbol ||
        throw(ArgumentError("blending must be a Symbol or a MaterialBlending"))
    premultiplied_alpha isa Bool ||
        throw(ArgumentError("premultiplied_alpha must be a Bool"))
    blend_equation isa Symbol || throw(ArgumentError("blend_equation must be a Symbol"))
    blend_src isa Symbol || throw(ArgumentError("blend_src must be a Symbol"))
    blend_dst isa Symbol || throw(ArgumentError("blend_dst must be a Symbol"))
    for (name, value) in ((:blend_equation_alpha, blend_equation_alpha),
                          (:blend_src_alpha, blend_src_alpha),
                          (:blend_dst_alpha, blend_dst_alpha))
        value === nothing || value isa Symbol ||
            throw(ArgumentError("$name must be a Symbol or nothing"))
    end
    blend_alpha isa Real && !(blend_alpha isa Bool) ||
        throw(ArgumentError("blend_alpha must be a real number"))
    return MaterialBlending(blending, blend_equation, blend_src, blend_dst,
                            blend_equation_alpha, blend_src_alpha, blend_dst_alpha,
                            blend_color isa Color3 ? blend_color :
                                _throw_material_color(:blend_color),
                            blend_alpha, premultiplied_alpha)
end

"""
    material_blending(material) -> MaterialBlending

Return the framebuffer blending of `material` (see [`MaterialBlending`](@ref)).
Materials without a `blending` field, such as `ShaderMaterial`, use the three.js
default `NormalBlending`.
"""
material_blending(m::AbstractMaterial) =
    hasfield(typeof(m), :blending) ? getfield(m, :blending)::MaterialBlending :
    _DEFAULT_MATERIAL_BLENDING

# three.js blends a material whose mode is not NormalBlending even when it is
# not `transparent` (WebGLState.setMaterial:765-767).
@inline _material_forces_blending(m::AbstractMaterial) =
    material_blending(m).mode !== :normal

# ========================== Material base state ==========================

# three.js depth-function constants (NeverDepth … NotEqualDepth, constants.js)
# in the order of their numeric values 0…7; WebGLState.setFunc maps each to the
# gl.depthFunc of the same name.
const _DEPTH_FUNCS = (:never, :always, :less, :lequal, :equal, :gequal, :greater,
                      :notequal)
const _SHADOW_SIDES = (:front, :back, :double)
const _STENCIL_OPS = (:keep, :zero, :replace, :increment, :decrement, :invert,
                      :increment_wrap, :decrement_wrap)
const _DEFAULT_STENCIL_STATE = (false, 0xff, :always, 0x00, 0xff, :keep, :keep, :keep)

# A material's `state` field holds a reference to its MaterialState rather
# than the state inline: the abstract field type keeps it one pointer wide, so
# a material (and the box of an immutable one such as LineBasicMaterial) grows
# by 8 bytes, which the GC size classes absorb, instead of by the state's 64.
# Materials with the default state share `_DEFAULT_MATERIAL_STATE`; `===`,
# `hash` and `==` of materials still compare the state by value.
abstract type _MaterialStateRef end

"""
    MaterialState(; name="", visible=true, tone_mapped=true, color_write=true,
                  depth_func=:lequal, polygon_offset=false,
                  polygon_offset_factor=0.0, polygon_offset_units=0.0,
                  shadow_side=nothing, clip_intersection=false,
                  clip_shadows=true, dithering=false, fog=true,
                  alpha_to_coverage=false, stencil_write=false,
                  stencil_write_mask=0xff, stencil_func=:always, stencil_ref=0x00,
                  stencil_func_mask=0xff, stencil_fail=:keep, stencil_z_fail=:keep,
                  stencil_z_pass=:keep)

The three.js `Material` base properties (src/materials/Material.js) that a
Diff3D material keeps in its `state` field. Every material keyword constructor
accepts these keywords and stores them here. `ShaderMaterial` accepts the
stencil keywords and uses defaults for the other base properties.
[`material_state`](@ref) reads them.

- `name`: the material's name (`Material.name`); glTF files carry it both ways.
- `visible`: an invisible material draws nothing and casts no shadow
  (WebGLRenderer.projectObject and WebGLShadowMap.renderObject skip it);
  raycasting does not read it, as in three.js.
- `tone_mapped`: whether the browser export's tone mapping applies to this
  material's fragments (three.js `toneMapped`, WebGLPrograms.js:179). three.js
  tone-maps per material only when drawing to the screen; the CPU renderers
  draw to a `RenderTarget`, where three.js applies no tone mapping either
  (WebGLPrograms.js:181), and [`tone_map`](@ref) and [`output_pass`](@ref)
  tone-map the whole image as three.js's `OutputPass` does, whatever the
  materials' `toneMapped`.
- `color_write`: `false` keeps the colour buffer unchanged while depth is still
  tested and written (`gl.colorMask`).
- `depth_func`: the depth comparison, one of `:never`, `:always`, `:less`,
  `:lequal` (three.js default `LessEqualDepth`), `:equal`, `:gequal`,
  `:greater` and `:notequal`, comparing the fragment depth with the stored one.
- `stencil_write`: enables stencil testing and updates. `stencil_func` compares
  `stencil_ref & stencil_func_mask` with the stored value under the same mask
  using the comparison names of `depth_func`. `stencil_fail`, `stencil_z_fail`
  and `stencil_z_pass` select the update after a stencil failure, a depth
  failure, or a fragment pass. Operations are `:keep`, `:zero`, `:replace`,
  `:increment`, `:decrement`, `:invert`, `:increment_wrap` and `:decrement_wrap`.
  `stencil_write_mask` selects the bits an operation can change. The masks,
  reference and stored values are 8-bit unsigned integers.
- `polygon_offset`, `polygon_offset_factor`, `polygon_offset_units`: the GL
  polygon offset `factor·DZ + r·units` added to every fragment depth of a
  filled triangle or sprite (not lines or points, as `POLYGON_OFFSET_FILL`),
  with `DZ` the triangle's largest window-space depth slope per output pixel
  and `r = 2^-24`, the smallest resolvable window-depth difference of the
  24-bit depth buffer three.js's WebGL context requests; the CPU depth buffers
  use the same `r`. The offset depth is clamped to the depth range, and the
  far-plane clip uses the depth before the offset. Under `logarithmic_depth`
  with a perspective camera the offset has no effect, as in three.js, whose
  logarithmic depth writes `gl_FragDepth`.
- `shadow_side`: which faces the shadow pass rasterizes, `:front`, `:back`,
  `:double` or `nothing`. `nothing` keeps Diff3D's shadow pass, which draws
  every face of a caster (three.js draws the side opposite `side` instead).
- `clip_intersection`: `true` clips a fragment only when it is outside all of
  the material's `clipping_planes`, instead of outside any
  (clipping_planes_fragment.glsl.js); renderer planes always clip as a union.
- `clip_shadows`: whether the material's `clipping_planes` also clip its shadow
  caster. Diff3D's shadow pass has always applied them, so the default is
  `true` (three.js: `false`).
- `dithering`: adds three.js's dithering shift (dithering_pars_fragment.glsl.js:
  `±0.5/255` in output-encoded colour, chosen by the hash `rand(gl_FragCoord.xy)`
  of common.glsl.js, evaluated in `Float32` with an accurate `sin`). Which
  pixel gets which shift depends on the GPU's `sin`, whose precision GLSL does
  not specify (SwiftShader's differs by up to 2e-4, which the hash amplifies
  past 1), so only the amplitude and the uniform distribution of the shift
  match a given browser. It has no effect on `LineDashedMaterial`,
  `PointsMaterial`, `SpriteMaterial`, `MeshNormalMaterial` and
  `MeshDepthMaterial`, whose three.js shaders have no dithering.
- `fog`: `false` keeps the scene fog off this material. `MeshNormalMaterial` and
  `MeshDepthMaterial` have no fog in three.js and always store `false`.
- `alpha_to_coverage`: three.js `alphaToCoverage` (WebGLState.js:786-788 enables
  `SAMPLE_ALPHA_TO_COVERAGE`; WebGLPrograms.js:264 then drops the `OPAQUE`
  output, so the fragment alpha reaches the coverage unit). Under
  [`render_msaa!`](@ref) and `render_aa` the fragment's alpha decides how many
  of the supersampled frame's samples of its output pixel it covers:
  `min(n, floor(alpha·(n + 1)))` of the pixel's `n` samples, the thresholds of
  SwiftShader (Chromium's software GL) under 4x MSAA. An uncovered sample keeps
  its colour and depth, as a GL sample mask does, so the resolved pixel is the
  coverage-weighted average. A frame without multisampling ([`render!`](@ref),
  [`render_pooled!`](@ref), [`render_tiled!`](@ref), `render_msaa!` with
  `samples=1`, `soft_render_scene`) draws the fragment as without it, as GL
  does without sample buffers. The shadow pass tests the caster's map and
  alpha-map alpha against 0.5 instead of `alpha_test` (WebGLShadowMap.js:493).
  three.js also replaces the hard alpha test and clipping-plane test by a
  `smoothstep` over the screen derivative `fwidth` (alphatest_fragment.glsl.js,
  clipping_planes_fragment.glsl.js), which the CPU renderers do not form, so
  every renderer and the browser export raise an `ArgumentError` for an
  `alpha_to_coverage` material with `alpha_test > 0` or clipping planes
  (its own or the renderer's); `render_msaa!` also raises for one on a line,
  point, sprite or wireframe, whose rasterizers apply no sample mask.
"""
struct MaterialState <: _MaterialStateRef
    name::String
    visible::Bool
    tone_mapped::Bool
    color_write::Bool
    depth_func::Symbol
    polygon_offset::Bool
    polygon_offset_factor::Float64
    polygon_offset_units::Float64
    shadow_side::Union{Nothing,Symbol}
    clip_intersection::Bool
    clip_shadows::Bool
    dithering::Bool
    fog::Bool
    alpha_to_coverage::Bool
    stencil_write::Bool
    stencil_write_mask::UInt8
    stencil_func::Symbol
    stencil_ref::UInt8
    stencil_func_mask::UInt8
    stencil_fail::Symbol
    stencil_z_fail::Symbol
    stencil_z_pass::Symbol

    function MaterialState(name::AbstractString, visible::Bool, tone_mapped::Bool,
                           color_write::Bool, depth_func::Symbol,
                           polygon_offset::Bool, polygon_offset_factor,
                           polygon_offset_units,
                           shadow_side::Union{Nothing,Symbol},
                           clip_intersection::Bool, clip_shadows::Bool,
                           dithering::Bool, fog::Bool, alpha_to_coverage::Bool=false,
                           stencil=_DEFAULT_STENCIL_STATE)
        depth_func in _DEPTH_FUNCS ||
            throw(ArgumentError("depth_func must be one of $(join(_DEPTH_FUNCS, ", "))"))
        shadow_side === nothing || shadow_side in _SHADOW_SIDES ||
            throw(ArgumentError("shadow_side must be nothing or one of :front, :back, :double"))
        polygon_offset_factor isa Real ||
            throw(ArgumentError("polygon_offset_factor must be a finite real number"))
        polygon_offset_units isa Real ||
            throw(ArgumentError("polygon_offset_units must be a finite real number"))
        # `+ 0.0` stores -0.0 as 0.0, so `==` and `hash` agree.
        factor = _validated_material_finite(polygon_offset_factor, :polygon_offset_factor) + 0.0
        units = _validated_material_finite(polygon_offset_units, :polygon_offset_units) + 0.0
        return new(String(name), visible, tone_mapped, color_write, depth_func,
                   polygon_offset, factor, units, shadow_side, clip_intersection,
                   clip_shadows, dithering, fog, alpha_to_coverage,
                   _validated_stencil_state(stencil)...)
    end
end

@noinline _throw_material_state_bool(name::Symbol) =
    throw(ArgumentError("material $name must be a Bool"))

function _stencil_byte(value, label::Symbol)
    value isa Integer && !(value isa Bool) && 0 <= value <= 255 ||
        throw(ArgumentError("material $label must be an integer in [0, 255]"))
    return UInt8(value)
end

function _validated_stencil_state(stencil)
    write, write_mask, func, ref, func_mask, fail, z_fail, z_pass = stencil
    write isa Bool || _throw_material_state_bool(:stencil_write)
    func isa Symbol && func in _DEPTH_FUNCS ||
        throw(ArgumentError("stencil_func must be one of $(join(_DEPTH_FUNCS, ", "))"))
    for (name, op) in ((:stencil_fail, fail), (:stencil_z_fail, z_fail),
                       (:stencil_z_pass, z_pass))
        op isa Symbol && op in _STENCIL_OPS ||
            throw(ArgumentError("$name must be one of $(join(_STENCIL_OPS, ", "))"))
    end
    return (write, _stencil_byte(write_mask, :stencil_write_mask), func,
            _stencil_byte(ref, :stencil_ref), _stencil_byte(func_mask, :stencil_func_mask),
            fail, z_fail, z_pass)
end

_material_stencil_state(s::MaterialState) =
    (s.stencil_write, s.stencil_write_mask, s.stencil_func, s.stencil_ref,
     s.stencil_func_mask, s.stencil_fail, s.stencil_z_fail, s.stencil_z_pass)

function MaterialState(; name="", visible=true, tone_mapped=true, color_write=true,
                       depth_func=:lequal, polygon_offset=false,
                       polygon_offset_factor=0.0, polygon_offset_units=0.0,
                       shadow_side=nothing, clip_intersection=false,
                       clip_shadows=true, dithering=false, fog=true,
                       alpha_to_coverage=false, stencil_write=false, stencil_write_mask=0xff,
                       stencil_func=:always, stencil_ref=0x00, stencil_func_mask=0xff,
                       stencil_fail=:keep, stencil_z_fail=:keep, stencil_z_pass=:keep)
    return _material_state_keywords(name, visible, tone_mapped, color_write,
                                    depth_func, polygon_offset,
                                    polygon_offset_factor, polygon_offset_units,
                                    shadow_side, clip_intersection, clip_shadows,
                                    dithering, fog, alpha_to_coverage,
                                    (stencil_write, stencil_write_mask, stencil_func,
                                     stencil_ref, stencil_func_mask, stencil_fail,
                                     stencil_z_fail, stencil_z_pass))::MaterialState
end

Base.:(==)(a::MaterialState, b::MaterialState) =
    a.name == b.name && a.visible == b.visible && a.tone_mapped == b.tone_mapped &&
    a.color_write == b.color_write && a.depth_func === b.depth_func &&
    a.polygon_offset == b.polygon_offset &&
    a.polygon_offset_factor == b.polygon_offset_factor &&
    a.polygon_offset_units == b.polygon_offset_units &&
    a.shadow_side === b.shadow_side && a.clip_intersection == b.clip_intersection &&
    a.clip_shadows == b.clip_shadows && a.dithering == b.dithering && a.fog == b.fog &&
    a.alpha_to_coverage == b.alpha_to_coverage &&
    _material_stencil_state(a) == _material_stencil_state(b)
# `alpha_to_coverage` enters the hash only when set, so a state without it
# hashes as it did before the field existed.
function Base.hash(s::MaterialState, h::UInt)
    base = hash((s.name, s.visible, s.tone_mapped, s.color_write, s.depth_func,
                 s.polygon_offset, s.polygon_offset_factor, s.polygon_offset_units,
                 s.shadow_side, s.clip_intersection, s.clip_shadows, s.dithering, s.fog),
                hash(MaterialState, h))
    s.alpha_to_coverage && (base = hash(:alpha_to_coverage, base))
    stencil = _material_stencil_state(s)
    return stencil === _DEFAULT_STENCIL_STATE ? base : hash(stencil, base)
end

const _DEFAULT_MATERIAL_STATE =
    MaterialState("", true, true, true, :lequal, false, 0.0, 0.0, nothing, false,
                  true, false, true)
# MeshNormalMaterial and MeshDepthMaterial have no `fog` (WebGLPrograms useFog).
const _NO_FOG_MATERIAL_STATE =
    MaterialState("", true, true, true, :lequal, false, 0.0, 0.0, nothing, false,
                  true, false, false)

# Keyword front end shared by the material constructors; the default keywords
# return the shared default state without building a new one. The result is
# typed as the abstract `_MaterialStateRef` (behind an inference barrier), so
# it travels as the reference the material's field stores: a concretely typed
# MaterialState may be passed unboxed and boxed again into the field.
function _material_state_keywords(name, visible, tone_mapped, color_write, depth_func,
                                  polygon_offset, polygon_offset_factor,
                                  polygon_offset_units, shadow_side,
                                  clip_intersection, clip_shadows, dithering, fog,
                                  alpha_to_coverage=false, stencil=_DEFAULT_STENCIL_STATE)
    fog isa Bool || _throw_material_state_bool(:fog)
    if name isa AbstractString && isempty(name) && visible === true &&
       tone_mapped === true && color_write === true &&
       depth_func === :lequal && polygon_offset === false &&
       polygon_offset_factor isa Real && iszero(polygon_offset_factor) &&
       polygon_offset_units isa Real && iszero(polygon_offset_units) &&
       shadow_side === nothing && clip_intersection === false &&
       clip_shadows === true && dithering === false && alpha_to_coverage === false &&
       stencil === _DEFAULT_STENCIL_STATE
        # One return per constant: a phi of the two would be boxed again.
        fog && return Base.inferencebarrier(_DEFAULT_MATERIAL_STATE)::_MaterialStateRef
        return Base.inferencebarrier(_NO_FOG_MATERIAL_STATE)::_MaterialStateRef
    end
    name isa AbstractString || throw(ArgumentError("material name must be a string"))
    for (label, value) in ((:visible, visible), (:tone_mapped, tone_mapped),
                           (:color_write, color_write), (:polygon_offset, polygon_offset),
                           (:clip_intersection, clip_intersection),
                           (:clip_shadows, clip_shadows), (:dithering, dithering),
                           (:alpha_to_coverage, alpha_to_coverage))
        value isa Bool || _throw_material_state_bool(label)
    end
    depth_func isa Symbol || throw(ArgumentError("depth_func must be a Symbol"))
    shadow_side === nothing || shadow_side isa Symbol ||
        throw(ArgumentError("shadow_side must be nothing or a Symbol"))
    return Base.inferencebarrier(
        MaterialState(name, visible, tone_mapped, color_write, depth_func,
                      polygon_offset, polygon_offset_factor, polygon_offset_units,
                      shadow_side, clip_intersection, clip_shadows, dithering,
                      fog, alpha_to_coverage, stencil))::_MaterialStateRef
end

"""
    material_state(material) -> MaterialState

Return the three.js `Material` base state of `material` (see
[`MaterialState`](@ref)).
"""
material_state(m::AbstractMaterial) =
    hasfield(typeof(m), :state) ? getfield(m, :state)::MaterialState :
    _DEFAULT_MATERIAL_STATE

# Per-frame reads behind a function barrier: each returns an isbits value, so a
# call through an abstractly typed material does not box its result.
@noinline _material_visible(m::AbstractMaterial) = material_state(m).visible
@inline _material_visible(_) = true
@noinline _material_clip_intersection(m::AbstractMaterial) =
    material_state(m).clip_intersection

# `hasproperty` for a Diff3D material, whose properties are its fields (none of
# these types overloads getproperty or propertynames). Base scans the
# `propertynames` tuple, which past its 32-element tuple limit is not folded and
# allocates a copy on every call from a dynamic site; the unrolled test does
# not, so the `state` field adds no per-call cost to the larger materials. The
# method is defined for the package's own material types only (end of this
# file), so a user material type keeps Base's propertynames-based answer.
@generated function _material_field_check(m::AbstractMaterial, name::Symbol)
    checks = [:(name === $(QuoteNode(field)) && return true) for field in fieldnames(m)]
    return Expr(:block, checks..., :(return false))
end

# Rebuild `new` (a copy of `old` made through a keyword constructor that does
# not forward the base state) with `old`'s state.
@inline function _carry_material_state(new::M, old::M) where {M<:AbstractMaterial}
    hasfield(M, :state) || return new
    state = getfield(old, :state)::_MaterialStateRef
    getfield(new, :state) === state && return new
    return _with_material_state(new, state)
end

@generated function _with_material_state(m::M, state::_MaterialStateRef) where {M<:AbstractMaterial}
    args = [name === :state ? :state : :(getfield(m, $(QuoteNode(name))))
            for name in fieldnames(M)]
    return :($M($(args...)))
end

# ---------------- Environment maps on MeshBasic/Lambert/Phong ----------------
# three.js envmap_fragment.glsl.js: the cube-map texel along the reflected (or
# refracted) view ray is combined with the outgoing light by `combine`
# (Multiply/Mix/AddOperation) weighted by `reflectivity`.
const _ENV_COMBINE_MODES = (:multiply, :mix, :add)
const _ENVMAP_MODES = (:reflection, :refraction)

@noinline _throw_classic_envmap() = throw(ArgumentError(
    "envmap must be a CubeTexture or nothing; three.js envmap_fragment samples only cube maps here"))

# The renderers' material copies under a scene environment hold an internal
# `_SceneIrradiance` (shading.jl) here for Lambert and Phong.
@inline function _validated_classic_envmap(envmap)
    envmap === nothing || envmap isa CubeTexture || envmap isa _SceneIrradiance ||
        _throw_classic_envmap()
    return envmap
end

function _validated_env_combine(combine)
    combine isa Symbol && combine in _ENV_COMBINE_MODES ||
        throw(ArgumentError("combine must be one of $(_ENV_COMBINE_MODES); got $(repr(combine))"))
    return combine
end

function _validated_envmap_mode(mode)
    mode isa Symbol && mode in _ENVMAP_MODES ||
        throw(ArgumentError("envmap_mode must be one of $(_ENVMAP_MODES); got $(repr(mode))"))
    return mode
end

function _validated_env_scalar(value, name::Symbol)
    value isa Real && !(value isa Bool) && isfinite(value) ||
        throw(ArgumentError("$name must be a finite real number"))
    return Float64(value)
end

@inline function _validate_classic_env_fields(material)
    _validated_classic_envmap(material.envmap)
    _validated_env_combine(material.combine)
    _validated_env_scalar(material.reflectivity, :reflectivity)
    _validated_env_scalar(material.refraction_ratio, :refraction_ratio)
    _validated_envmap_mode(material.envmap_mode)
    return nothing
end

const _CLASSIC_ENV_DEFAULTS = (nothing, :multiply, 1.0, 0.98, :reflection)

# ---------------- Bump maps on the lit mesh materials ----------------
# three.js bumpMap / bumpScale (bumpmap_pars_fragment.glsl.js): the red channel
# of `bump_map` is a height field whose screen-space slope, scaled by
# `bump_scale`, tilts the shading normal (perturbNormalArb). Ignored when a
# normal map is set, as in normal_fragment_maps.glsl.js.
@noinline _throw_bump_map() = throw(ArgumentError("bump_map must be a Texture or nothing"))

@inline function _validated_bump_map(bump_map)
    bump_map === nothing || bump_map isa Texture || _throw_bump_map()
    return bump_map
end

@inline function _validate_bump_fields(material)
    _validated_bump_map(material.bump_map)
    _validated_env_scalar(material.bump_scale, :bump_scale)
    return nothing
end

# ---------------- Environment-map rotation ----------------
# three.js Material.envMapRotation (MeshBasic/Lambert/Phong/Standard/Physical):
# an Euler rotation of the environment map, sampled along R^T times the
# reflected ray (envmap_fragment.glsl.js:39, envmap_physical_pars_fragment.glsl.js:10,33).
const _EULER_ORDERS = (:XYZ, :YXZ, :ZXY, :ZYX, :YZX, :XZY)
const _DEFAULT_ENV_MAP_ROTATION = Euler(0.0, 0.0, 0.0, :XYZ)

@noinline _throw_env_map_rotation() = throw(ArgumentError(
    "env_map_rotation must be an Euler with finite real (Float64-convertible) angles and an order among $(_EULER_ORDERS)"))

# The field is typed `Any`, so a material stores one reference to its
# Euler{Float64} (+8 bytes, as `state` does) and boxed materials stay in their
# allocation size class; every default material shares one Euler.
_default_env_map_rotation() = Base.inferencebarrier(_DEFAULT_ENV_MAP_ROTATION)

@inline _env_map_rotation_valid(x::Float64, y::Float64, z::Float64, order::Symbol) =
    isfinite(x) && isfinite(y) && isfinite(z) && order in _EULER_ORDERS

# Keyword constructors take any finite Euler and store it as Euler{Float64},
# with -0.0 stored as 0.0. The keyword default is the concrete constant (a
# default behind an inference barrier would make the keyword call dispatch
# dynamically); it comes back here as the shared reference, behind the barrier
# like `_material_state_keywords`, so the field stores it without boxing a copy.
@inline function _validated_env_map_rotation(rotation)
    rotation === _DEFAULT_ENV_MAP_ROTATION && return _default_env_map_rotation()
    return _validated_env_map_rotation_value(rotation)
end

@noinline function _validated_env_map_rotation_value(@nospecialize(rotation))
    if rotation isa Euler{Float64}
        _env_map_rotation_valid(rotation.x, rotation.y, rotation.z, rotation.order) ||
            _throw_env_map_rotation()
        rotation.x === -0.0 || rotation.y === -0.0 || rotation.z === -0.0 ||
            return Base.inferencebarrier(rotation)
    end
    # The angles are stored as Float64, so only plain real numbers convert
    # (a ForwardDiff.Dual or other number type is rejected, not a MethodError).
    rotation isa Euler{<:Union{AbstractFloat,Integer,Rational}} || _throw_env_map_rotation()
    x = Float64(rotation.x) + 0.0
    y = Float64(rotation.y) + 0.0
    z = Float64(rotation.z) + 0.0
    _env_map_rotation_valid(x, y, z, rotation.order) || _throw_env_map_rotation()
    return Base.inferencebarrier(Euler(x, y, z, rotation.order))
end

# Keyword rebuilds of a material (vertex colours, per-texel maps in shading.jl)
# pass the keywords they passed before `env_map_rotation` and the MeshBasic/
# Lambert `specular_map` existed; `old`'s values of those two fields are put
# back positionally, and only when they are not the defaults the keyword call
# gave `new`. A rebuild of a material that leaves them unset therefore makes the
# same keyword call, with the same allocation, as before they were added.
@inline function _carry_added_material_fields(new::M, old::M) where {M<:AbstractMaterial}
    if hasfield(M, :env_map_rotation)
        rotation = getfield(old, :env_map_rotation)
        rotation === getfield(new, :env_map_rotation) ||
            (new = _with_material_field(new, Val(:env_map_rotation), rotation::Euler{Float64}))
    end
    if M === MeshBasicMaterial || M === MeshLambertMaterial
        specular_map = getfield(old, :specular_map)
        specular_map === nothing ||
            (new = _with_material_field(new, Val(:specular_map), specular_map::Texture))
    end
    return new
end

@generated function _with_material_field(m::M, ::Val{name}, value) where {M<:AbstractMaterial,name}
    args = [field === name ? :value : :(getfield(m, $(QuoteNode(field))))
            for field in fieldnames(M)]
    return :($M($(args...)))
end

# The positional constructors store the field as given; renderers check it.
@inline function _check_stored_env_map_rotation(@nospecialize(rotation))
    rotation isa Euler{Float64} &&
        _env_map_rotation_valid(rotation.x, rotation.y, rotation.z, rotation.order) &&
        return nothing
    _throw_env_map_rotation()
end

@inline _env_map_rotation_active(rotation::Euler) =
    !(iszero(rotation.x) && iszero(rotation.y) && iszero(rotation.z))

# WebGLMaterials.js:245 uploads transpose(makeRotationFromEuler(envMapRotation)),
# premultiplied by the x mirror diag(-1, 1, 1) for a CubeTexture (:247-251),
# and the shaders sample envMapRotation * ray. Every Diff3D path already
# applies that mirror (or none, for the PMREM-like PBR lookup) to the world ray,
# so the rotation is R^T applied to the unmirrored ray first. Column-major 3x3.
function _env_map_rotation_matrix(rotation::Euler)
    e = mat4_rotation_from_euler(rotation).e
    # Column j of R^T is row j of R; `e` is column-major 4x4.
    return (e[1], e[5], e[9], e[2], e[6], e[10], e[3], e[7], e[11])
end

# The environment lookup direction with the material's envMapRotation applied.
# Without a rotation the direction is returned unchanged (bit for bit).
@inline function _env_map_rotate(material, direction::Vec3)
    hasfield(typeof(material), :env_map_rotation) || return direction
    rotation = getfield(material, :env_map_rotation)::Euler{Float64}
    _env_map_rotation_active(rotation) || return direction
    return _env_map_rotate_active(rotation, direction)
end

@noinline _env_map_rotate_active(rotation::Euler{Float64}, d::Vec3) =
    _env_map_apply(_env_map_rotation_matrix(rotation), d)

@inline function _env_map_apply(m::NTuple{9,Float64}, d::Vec3)
    return Vec3(m[1] * d.x + m[4] * d.y + m[7] * d.z,
                m[2] * d.x + m[5] * d.y + m[8] * d.z,
                m[3] * d.x + m[6] * d.y + m[9] * d.z)
end

# ---------------- Specular maps on MeshBasic/Lambert ----------------
# three.js specularMap (specularmap_fragment.glsl.js): the red channel of the
# texel is `specularStrength`, which scales the environment-map contribution
# (envmap_fragment.glsl.js: `specularStrength * reflectivity`). MeshBasic and
# MeshLambert have no specular lighting, so without an `envmap` the map has no
# effect (MeshPhong also scales its specular highlight by it).
@noinline _throw_specular_map() =
    throw(ArgumentError("specular_map must be a Texture or nothing"))

@inline function _validated_specular_map(specular_map)
    specular_map === nothing || specular_map isa Texture || _throw_specular_map()
    return specular_map
end

# ---------------- Displacement maps on the lit mesh materials ----------------
# three.js displacementMap / displacementScale / displacementBias
# (displacementmap_vertex.glsl.js): every vertex moves along its normalized
# normal by `map.r * displacement_scale + displacement_bias` before projection.
@noinline _throw_displacement_map() =
    throw(ArgumentError("displacement_map must be a Texture or nothing"))

@inline function _validated_displacement_map(displacement_map)
    displacement_map === nothing || displacement_map isa Texture || _throw_displacement_map()
    return displacement_map
end

@inline function _validate_displacement_fields(material)
    _validated_displacement_map(material.displacement_map)
    _validated_env_scalar(material.displacement_scale, :displacement_scale)
    _validated_env_scalar(material.displacement_bias, :displacement_bias)
    return nothing
end

@inline _material_displacement_active(material) =
    hasfield(typeof(material), :displacement_map) &&
    getfield(material, :displacement_map) isa Texture

const _DISPLACEMENT_DEFAULTS = (nothing, 1.0, 0.0)

# ---------------- Hashed alpha on the mesh materials ----------------
# three.js Material.alphaHash (alphahash_fragment.glsl.js): a fragment whose
# alpha is below a stable hashed threshold of its object-space position is
# discarded, giving order-independent stochastic transparency. The CPU
# renderers evaluate it per pixel; wireframes draw no fragments of their own
# here, so the combination is rejected.
@inline function _validated_alpha_hash(alpha_hash, wireframe)
    alpha_hash isa Bool || throw(ArgumentError("alpha_hash must be Bool"))
    alpha_hash && wireframe === true &&
        throw(ArgumentError("alpha_hash is not supported on wireframe materials"))
    return alpha_hash
end

@inline _material_alpha_hash(material) =
    hasfield(typeof(material), :alpha_hash) && getfield(material, :alpha_hash)::Bool

# Materials whose fragment work needs per-pixel screen derivatives.
@inline _material_needs_pixel_derivatives(material) =
    _material_bump_active(material) || _material_alpha_hash(material)

# A bump map tilts the normal per pixel, so its mesh is always shaded per
# pixel (three.js evaluates it per fragment even with flatShading).
@inline _material_bump_map(material) =
    hasfield(typeof(material), :bump_map) ? getfield(material, :bump_map) : nothing
@inline function _material_bump_active(material)
    bump = _material_bump_map(material)
    return bump isa Texture && _material_field(material, :normal_map) === nothing
end

# ========================== MeshBasicMaterial ==========================
# Unlit, flat color

struct MeshBasicMaterial <: AbstractMaterial
    color::Color3{Float64}
    opacity::Float64
    transparent::Bool
    wireframe::Bool
    side::Symbol  # :front, :back, :double
    map::Any      # optional albedo Texture
    alpha_map::Any
    ao_map::Any
    light_map::Any
    ao_map_intensity::Float64
    light_map_intensity::Float64
    vertex_colors::Bool   # modulate by geometry :color attribute when true
    alpha_test::Float64
    depth_test::Bool
    depth_write::Bool
    clipping_planes::Vector{Plane{Float64}}
    blending::MaterialBlending
    envmap::Any               # CubeTexture or nothing (envmap_fragment.glsl.js)
    combine::Symbol           # :multiply | :mix | :add (MultiplyOperation...)
    reflectivity::Float64
    refraction_ratio::Float64
    envmap_mode::Symbol       # :reflection | :refraction (Cube*Mapping)
    alpha_hash::Bool          # alphahash_fragment.glsl.js
    state::_MaterialStateRef  # three.js Material base properties (MaterialState)
    specular_map::Any         # Texture or nothing (specularmap_fragment.glsl.js)
    env_map_rotation::Any     # Euler{Float64}, three.js envMapRotation
end

function MeshBasicMaterial(; color=Color3(1.0, 1.0, 1.0), opacity=1.0,
                           transparent=false, wireframe=false, side=:front, map=nothing,
                           alpha_map=nothing, ao_map=nothing, light_map=nothing,
                           ao_map_intensity=1.0, light_map_intensity=1.0,
                           vertex_colors=false, alpha_test=0.0,
                           depth_test=true, depth_write=true,
                           clipping_planes=Plane{Float64}[],
                           blending=:normal, blend_equation=:add, blend_src=:src_alpha,
                           blend_dst=:one_minus_src_alpha, blend_equation_alpha=nothing,
                           blend_src_alpha=nothing, blend_dst_alpha=nothing,
                           blend_color=Color3(0.0, 0.0, 0.0), blend_alpha=0.0,
                           premultiplied_alpha=false,
        envmap=nothing, combine=:multiply, reflectivity=1.0, refraction_ratio=0.98,
        envmap_mode=:reflection, alpha_hash=false,
        name="", visible=true, tone_mapped=true, color_write=true,
        depth_func=:lequal, polygon_offset=false, polygon_offset_factor=0.0,
        polygon_offset_units=0.0, shadow_side=nothing, clip_intersection=false,
        clip_shadows=true, dithering=false, alpha_to_coverage=false,
        stencil_write=false, stencil_write_mask=0xff, stencil_func=:always,
        stencil_ref=0x00, stencil_func_mask=0xff, stencil_fail=:keep,
        stencil_z_fail=:keep, stencil_z_pass=:keep, fog=true, specular_map=nothing,
        env_map_rotation=_DEFAULT_ENV_MAP_ROTATION)
    MeshBasicMaterial(_validated_material_color(color, :color),
                      _validated_material_opacity(opacity), transparent, wireframe,
                      _validated_material_side(side), map, alpha_map,
                      ao_map, light_map,
                      _validated_material_ao_map_intensity(ao_map_intensity),
                      _validated_material_light_map_intensity(light_map_intensity),
                      vertex_colors,
                      _validated_material_alpha_test(alpha_test),
                      depth_test, depth_write,
                      _material_clipping_planes(clipping_planes),
                      _material_blending_keywords(blending, blend_equation, blend_src, blend_dst,
                                                  blend_equation_alpha, blend_src_alpha,
                                                  blend_dst_alpha, blend_color, blend_alpha,
                                                  premultiplied_alpha),
        _validated_classic_envmap(envmap), _validated_env_combine(combine),
        _validated_env_scalar(reflectivity, :reflectivity),
        _validated_env_scalar(refraction_ratio, :refraction_ratio),
        _validated_envmap_mode(envmap_mode),
        _validated_alpha_hash(alpha_hash, wireframe),
        _material_state_keywords(name, visible, tone_mapped, color_write,
            depth_func, polygon_offset, polygon_offset_factor, polygon_offset_units,
            shadow_side, clip_intersection, clip_shadows, dithering, fog, alpha_to_coverage,
            (stencil_write, stencil_write_mask, stencil_func, stencil_ref,
             stencil_func_mask, stencil_fail, stencil_z_fail, stencil_z_pass)),
        _validated_specular_map(specular_map),
        _validated_env_map_rotation(env_map_rotation))
end

function MeshBasicMaterial(color::Color3, opacity, transparent::Bool, wireframe::Bool,
                           side::Symbol, map, alpha_map, vertex_colors::Bool,
                           alpha_test, depth_test::Bool, depth_write::Bool)
    MeshBasicMaterial(_validated_material_color(color, :color),
                      _validated_material_opacity(opacity), transparent, wireframe,
                      _validated_material_side(side), map, alpha_map,
                      nothing, nothing, 1.0, 1.0, vertex_colors,
                      _validated_material_alpha_test(alpha_test),
                      depth_test, depth_write,
                      Plane{Float64}[])
end

MeshBasicMaterial(args::Vararg{Any,15}) =
    MeshBasicMaterial(args..., Plane{Float64}[])
MeshBasicMaterial(args::Vararg{Any,16}) =
    MeshBasicMaterial(args..., _DEFAULT_MATERIAL_BLENDING)
MeshBasicMaterial(args::Vararg{Any,17}) =
    MeshBasicMaterial(args..., _CLASSIC_ENV_DEFAULTS...)
MeshBasicMaterial(args::Vararg{Any,22}) =
    MeshBasicMaterial(args..., false)
MeshBasicMaterial(args::Vararg{Any,23}) =
    MeshBasicMaterial(args..., _DEFAULT_MATERIAL_STATE)
MeshBasicMaterial(args::Vararg{Any,24}) =
    MeshBasicMaterial(args..., nothing)
MeshBasicMaterial(args::Vararg{Any,25}) =
    MeshBasicMaterial(args..., _default_env_map_rotation())

@inline function _validate_material_parameters(material::MeshBasicMaterial)
    _check_stored_env_map_rotation(material.env_map_rotation)
    _validated_material_color(material.color, :color)
    _validated_material_ao_map_intensity(material.ao_map_intensity)
    _validated_material_light_map_intensity(material.light_map_intensity)
    _validate_classic_env_fields(material)
    _validated_specular_map(material.specular_map)
    return nothing
end

struct SpriteMaterial <: AbstractMaterial
    color::Color3{Float64}
    opacity::Float64
    transparent::Bool
    map::Any
    alpha_map::Any
    rotation::Float64
    size_attenuation::Bool
    alpha_test::Float64
    depth_test::Bool
    depth_write::Bool
    blending::MaterialBlending
    state::_MaterialStateRef  # three.js Material base properties (MaterialState)
end

SpriteMaterial(args::Vararg{Any,10}) = SpriteMaterial(args..., _DEFAULT_MATERIAL_BLENDING)
SpriteMaterial(args::Vararg{Any,11}) = SpriteMaterial(args..., _DEFAULT_MATERIAL_STATE)

function SpriteMaterial(color::Color3, opacity, transparent::Bool, map,
                        rotation, size_attenuation::Bool, depth_test::Bool,
                        depth_write::Bool)
    SpriteMaterial(_validated_material_color(color, :color),
                   _validated_material_opacity(opacity), transparent, map, nothing,
                   _validated_material_sprite_rotation(rotation),
                   size_attenuation, 0.0,
                   depth_test, depth_write)
end

# three.js SpriteMaterial blends by default (`this.transparent = true`).
function SpriteMaterial(; color=Color3(1.0, 1.0, 1.0), opacity=1.0,
                        transparent=true, map=nothing, alpha_map=nothing,
                        rotation=0.0, size_attenuation=true, alpha_test=0.0,
                        depth_test=true, depth_write=true,
        blending=:normal, blend_equation=:add, blend_src=:src_alpha,
        blend_dst=:one_minus_src_alpha, blend_equation_alpha=nothing,
        blend_src_alpha=nothing, blend_dst_alpha=nothing,
        blend_color=Color3(0.0, 0.0, 0.0), blend_alpha=0.0,
        premultiplied_alpha=false,
        name="", visible=true, tone_mapped=true, color_write=true,
        depth_func=:lequal, polygon_offset=false, polygon_offset_factor=0.0,
        polygon_offset_units=0.0, shadow_side=nothing, clip_intersection=false,
        clip_shadows=true, dithering=false, alpha_to_coverage=false,
        stencil_write=false, stencil_write_mask=0xff, stencil_func=:always,
        stencil_ref=0x00, stencil_func_mask=0xff, stencil_fail=:keep,
        stencil_z_fail=:keep, stencil_z_pass=:keep, fog=true)
    SpriteMaterial(_validated_material_color(color, :color),
                   _validated_material_opacity(opacity), transparent, map, alpha_map,
                   _validated_material_sprite_rotation(rotation), size_attenuation,
                   _validated_material_alpha_test(alpha_test),
                   depth_test, depth_write,
        _material_blending_keywords(blending, blend_equation, blend_src, blend_dst,
            blend_equation_alpha, blend_src_alpha, blend_dst_alpha, blend_color,
            blend_alpha, premultiplied_alpha),
        _material_state_keywords(name, visible, tone_mapped, color_write,
            depth_func, polygon_offset, polygon_offset_factor, polygon_offset_units,
            shadow_side, clip_intersection, clip_shadows, dithering, fog, alpha_to_coverage,
            (stencil_write, stencil_write_mask, stencil_func, stencil_ref,
             stencil_func_mask, stencil_fail, stencil_z_fail, stencil_z_pass)))
end

@inline function _validate_material_parameters(material::SpriteMaterial)
    _validated_material_color(material.color, :color)
    _validated_material_sprite_rotation(material.rotation)
    return nothing
end

# ========================== MeshLambertMaterial ==========================
# Diffuse-only (Lambertian)

struct MeshLambertMaterial <: AbstractMaterial
    color::Color3{Float64}
    emissive::Color3{Float64}
    opacity::Float64
    transparent::Bool
    wireframe::Bool
    side::Symbol
    map::Any
    normal_map::Any
    normal_scale::_MaterialNormalScale
    alpha_map::Any
    ao_map::Any
    emissive_map::Any
    emissive_intensity::Float64
    ao_map_intensity::Float64
    light_map_intensity::Float64
    vertex_colors::Bool   # modulate by geometry :color attribute when true
    light_map::Any        # baked indirect irradiance, added to the indirect diffuse light
    alpha_test::Float64
    depth_test::Bool
    depth_write::Bool
    clipping_planes::Vector{Plane{Float64}}
    blending::MaterialBlending
    envmap::Any               # CubeTexture or nothing (envmap_fragment.glsl.js)
    combine::Symbol           # :multiply | :mix | :add (MultiplyOperation...)
    reflectivity::Float64
    refraction_ratio::Float64
    envmap_mode::Symbol       # :reflection | :refraction (Cube*Mapping)
    bump_map::Any             # height Texture or nothing (bumpmap_pars_fragment)
    bump_scale::Float64
    displacement_map::Any     # height Texture or nothing (displacementmap_vertex)
    displacement_scale::Float64
    displacement_bias::Float64
    alpha_hash::Bool          # alphahash_fragment.glsl.js
    state::_MaterialStateRef  # three.js Material base properties (MaterialState)
    specular_map::Any         # Texture or nothing (specularmap_fragment.glsl.js)
    env_map_rotation::Any     # Euler{Float64}, three.js envMapRotation
end

MeshLambertMaterial(args::Vararg{Any,21}) =
    MeshLambertMaterial(args..., _DEFAULT_MATERIAL_BLENDING)
MeshLambertMaterial(args::Vararg{Any,22}) =
    MeshLambertMaterial(args..., _CLASSIC_ENV_DEFAULTS...)
MeshLambertMaterial(args::Vararg{Any,27}) =
    MeshLambertMaterial(args..., nothing, 1.0)
MeshLambertMaterial(args::Vararg{Any,29}) =
    MeshLambertMaterial(args..., _DISPLACEMENT_DEFAULTS...)
MeshLambertMaterial(args::Vararg{Any,32}) =
    MeshLambertMaterial(args..., false)
MeshLambertMaterial(args::Vararg{Any,33}) =
    MeshLambertMaterial(args..., _DEFAULT_MATERIAL_STATE)
MeshLambertMaterial(args::Vararg{Any,34}) =
    MeshLambertMaterial(args..., nothing)
MeshLambertMaterial(args::Vararg{Any,35}) =
    MeshLambertMaterial(args..., _default_env_map_rotation())

function MeshLambertMaterial(; color=Color3(1.0, 1.0, 1.0),
                              emissive=Color3(0.0, 0.0, 0.0),
                              opacity=1.0, transparent=false, wireframe=false, side=:front,
                              map=nothing, normal_map=nothing, normal_scale=1.0,
                              alpha_map=nothing, ao_map=nothing,
                              emissive_map=nothing, emissive_intensity=1.0,
                              ao_map_intensity=1.0, light_map_intensity=1.0,
                              vertex_colors=false,
                              light_map=nothing, alpha_test=0.0,
                              depth_test=true, depth_write=true,
                              clipping_planes=Plane{Float64}[],
        blending=:normal, blend_equation=:add, blend_src=:src_alpha,
        blend_dst=:one_minus_src_alpha, blend_equation_alpha=nothing,
        blend_src_alpha=nothing, blend_dst_alpha=nothing,
        blend_color=Color3(0.0, 0.0, 0.0), blend_alpha=0.0,
        premultiplied_alpha=false,
        envmap=nothing, combine=:multiply, reflectivity=1.0, refraction_ratio=0.98,
        envmap_mode=:reflection, bump_map=nothing, bump_scale=1.0,
        displacement_map=nothing, displacement_scale=1.0, displacement_bias=0.0, alpha_hash=false,
        name="", visible=true, tone_mapped=true, color_write=true,
        depth_func=:lequal, polygon_offset=false, polygon_offset_factor=0.0,
        polygon_offset_units=0.0, shadow_side=nothing, clip_intersection=false,
        clip_shadows=true, dithering=false, alpha_to_coverage=false,
        stencil_write=false, stencil_write_mask=0xff, stencil_func=:always,
        stencil_ref=0x00, stencil_func_mask=0xff, stencil_fail=:keep,
        stencil_z_fail=:keep, stencil_z_pass=:keep, fog=true, specular_map=nothing,
        env_map_rotation=_DEFAULT_ENV_MAP_ROTATION)
    MeshLambertMaterial(_validated_material_color(color, :color),
                        _validated_material_color(emissive, :emissive),
                        _validated_material_opacity(opacity),
                        transparent, wireframe,
                        _validated_material_side(side), map,
                        normal_map, _validated_material_normal_scale(normal_scale),
                        alpha_map, ao_map, emissive_map,
                        _validated_material_emissive_intensity(emissive_intensity),
                        _validated_material_ao_map_intensity(ao_map_intensity),
                        _validated_material_light_map_intensity(light_map_intensity),
                        vertex_colors,
                        light_map, _validated_material_alpha_test(alpha_test),
                        depth_test, depth_write,
                        _material_clipping_planes(clipping_planes),
        _material_blending_keywords(blending, blend_equation, blend_src, blend_dst,
            blend_equation_alpha, blend_src_alpha, blend_dst_alpha, blend_color,
            blend_alpha, premultiplied_alpha),
        _validated_classic_envmap(envmap), _validated_env_combine(combine),
        _validated_env_scalar(reflectivity, :reflectivity),
        _validated_env_scalar(refraction_ratio, :refraction_ratio),
        _validated_envmap_mode(envmap_mode),
        _validated_bump_map(bump_map), _validated_env_scalar(bump_scale, :bump_scale),
        _validated_displacement_map(displacement_map),
        _validated_env_scalar(displacement_scale, :displacement_scale),
        _validated_env_scalar(displacement_bias, :displacement_bias),
        _validated_alpha_hash(alpha_hash, wireframe),
        _material_state_keywords(name, visible, tone_mapped, color_write,
            depth_func, polygon_offset, polygon_offset_factor, polygon_offset_units,
            shadow_side, clip_intersection, clip_shadows, dithering, fog, alpha_to_coverage,
            (stencil_write, stencil_write_mask, stencil_func, stencil_ref,
             stencil_func_mask, stencil_fail, stencil_z_fail, stencil_z_pass)),
        _validated_specular_map(specular_map),
        _validated_env_map_rotation(env_map_rotation))
end

function MeshLambertMaterial(color::Color3, emissive::Color3, opacity, transparent::Bool,
                             wireframe::Bool, side::Symbol, map, alpha_map, ao_map,
                             emissive_map, emissive_intensity, vertex_colors::Bool,
                             light_map, alpha_test, depth_test::Bool, depth_write::Bool)
    MeshLambertMaterial(color, emissive, opacity, transparent, wireframe, side, map,
                        nothing, 1.0, alpha_map, ao_map, emissive_map,
                        emissive_intensity, 1.0, 1.0, vertex_colors, light_map,
                        alpha_test, depth_test, depth_write)
end

function MeshLambertMaterial(color::Color3, emissive::Color3, opacity, transparent::Bool,
                             wireframe::Bool, side::Symbol, map, normal_map,
                             normal_scale, alpha_map, ao_map, emissive_map,
                             emissive_intensity, vertex_colors::Bool, light_map,
                             alpha_test, depth_test::Bool, depth_write::Bool)
    MeshLambertMaterial(color, emissive, opacity, transparent, wireframe, side, map,
                        normal_map, _validated_material_normal_scale(normal_scale),
                        alpha_map, ao_map, emissive_map,
                        _validated_material_emissive_intensity(emissive_intensity),
                        1.0, 1.0, vertex_colors,
                        light_map, Float64(alpha_test), depth_test, depth_write)
end

function MeshLambertMaterial(color::Color3, emissive::Color3, opacity, transparent::Bool,
                             wireframe::Bool, side::Symbol, map, normal_map,
                             normal_scale, alpha_map, ao_map, emissive_map,
                             emissive_intensity, ao_map_intensity, light_map_intensity,
                             vertex_colors::Bool, light_map, alpha_test,
                             depth_test::Bool, depth_write::Bool)
    MeshLambertMaterial(_validated_material_color(color, :color),
                        _validated_material_color(emissive, :emissive),
                        _validated_material_opacity(opacity),
                        transparent, wireframe,
                        _validated_material_side(side), map,
                        normal_map, _validated_material_normal_scale(normal_scale),
                        alpha_map, ao_map, emissive_map,
                        _validated_material_emissive_intensity(emissive_intensity),
                        _validated_material_ao_map_intensity(ao_map_intensity),
                        _validated_material_light_map_intensity(light_map_intensity),
                        vertex_colors,
                        light_map, _validated_material_alpha_test(alpha_test),
                        depth_test, depth_write,
                        Plane{Float64}[])
end

function MeshLambertMaterial(color::Color3, emissive::Color3, opacity, transparent::Bool,
                             wireframe::Bool, side::Symbol, map, alpha_map, ao_map,
                             emissive_map, vertex_colors::Bool, light_map, alpha_test,
                             depth_test::Bool, depth_write::Bool)
    MeshLambertMaterial(color, emissive, opacity, transparent, wireframe, side, map,
                        nothing, 1.0, alpha_map, ao_map, emissive_map, 1.0,
                        1.0, 1.0, vertex_colors, light_map, alpha_test,
                        depth_test, depth_write)
end

function MeshLambertMaterial(color::Color3, emissive::Color3, opacity, transparent::Bool,
                             wireframe::Bool, side::Symbol, map, ao_map, emissive_map,
                             vertex_colors::Bool, light_map, depth_test::Bool,
                             depth_write::Bool)
    MeshLambertMaterial(color, emissive, opacity, transparent, wireframe, side, map,
                        nothing, 1.0, nothing, ao_map, emissive_map, 1.0,
                        1.0, 1.0, vertex_colors, light_map, 0.0,
                        depth_test, depth_write)
end

@inline function _validate_material_parameters(material::MeshLambertMaterial)
    _check_stored_env_map_rotation(material.env_map_rotation)
    _validated_material_color(material.color, :color)
    _validated_material_color(material.emissive, :emissive)
    _validated_material_normal_scale(material.normal_scale)
    _validated_material_emissive_intensity(material.emissive_intensity)
    _validated_material_ao_map_intensity(material.ao_map_intensity)
    _validated_material_light_map_intensity(material.light_map_intensity)
    _validate_classic_env_fields(material)
    _validate_bump_fields(material)
    _validate_displacement_fields(material)
    _validated_specular_map(material.specular_map)
    return nothing
end

# ========================== MeshPhongMaterial ==========================
# Blinn-Phong shading

const _PHONG_GLOSSINESS_EPS = 1e-4
# The browser shader uses the same epsilon in the inverse glossiness mapping,
# so larger exponents cannot be represented consistently across CPU, mapped,
# and WebGL paths.
const _PHONG_SHININESS_MAX = 2.0 / _PHONG_GLOSSINESS_EPS - 2.0
const _PHONG_SHININESS_FLOOR = 1e-4

@inline function _phong_shininess_from_glossiness(glossiness)
    g = clamp(Float64(glossiness), 0.0, 1.0)
    rough = 1.0 - g
    # glTF spec-gloss defines microfacet alpha as (1 - glossiness)^2; the
    # Blinn exponent relation alpha ~= sqrt(2 / (n + 2)) gives n below.
    return max(2.0 / max(rough^4, _PHONG_GLOSSINESS_EPS) - 2.0,
               _PHONG_SHININESS_FLOOR)
end

@inline function _phong_glossiness_from_shininess(shininess)
    n = max(Float64(shininess), _PHONG_SHININESS_FLOOR)
    return clamp(1.0 - (2.0 / (n + 2.0))^0.25, 0.0, 1.0)
end

@noinline function _throw_material_shininess()
    throw(ArgumentError(
        "material shininess must be finite and between 0 and 19998"))
end

@inline function _validated_material_shininess(value)
    value isa Bool && _throw_material_shininess()
    result = Float64(value)
    isfinite(result) && 0.0 <= result <= _PHONG_SHININESS_MAX ||
        _throw_material_shininess()
    return result
end

@noinline function _throw_material_phong_parameter_mismatch()
    throw(ArgumentError(
        "material shininess and glossiness must describe the same surface"))
end

@inline function _validate_material_phong_parameter_pair(shininess::Float64,
                                                          glossiness::Float64)
    expected = _phong_shininess_from_glossiness(glossiness)
    represented = max(shininess, _PHONG_SHININESS_FLOOR)
    tolerance = 64 * eps(Float64) * max(1.0, abs(expected))
    abs(represented - expected) <= tolerance ||
        _throw_material_phong_parameter_mismatch()
    return nothing
end

function _resolve_material_phong_parameters(shininess, glossiness)
    if shininess === nothing
        if glossiness === nothing
            return 30.0, _phong_glossiness_from_shininess(30.0)
        end
        resolved_glossiness =
            _validated_material_unit_interval(glossiness, :glossiness)
        return _phong_shininess_from_glossiness(resolved_glossiness),
               resolved_glossiness
    end
    resolved_shininess = _validated_material_shininess(shininess)
    if glossiness === nothing
        return resolved_shininess,
               _phong_glossiness_from_shininess(resolved_shininess)
    end
    resolved_glossiness =
        _validated_material_unit_interval(glossiness, :glossiness)
    _validate_material_phong_parameter_pair(resolved_shininess,
                                            resolved_glossiness)
    return resolved_shininess, resolved_glossiness
end

struct MeshPhongMaterial <: AbstractMaterial
    color::Color3{Float64}
    specular::Color3{Float64}
    emissive::Color3{Float64}
    shininess::Float64
    glossiness::Float64
    opacity::Float64
    transparent::Bool
    wireframe::Bool
    side::Symbol
    map::Any
    specular_map::Any
    glossiness_map::Any
    normal_map::Any
    normal_scale::_MaterialNormalScale
    alpha_map::Any
    ao_map::Any
    emissive_map::Any
    light_map::Any        # baked indirect irradiance, added to the indirect diffuse light
    vertex_colors::Bool   # modulate by geometry :color attribute when true
    alpha_test::Float64
    clipping_planes::Vector{Plane{Float64}}
    emissive_intensity::Float64
    ao_map_intensity::Float64
    light_map_intensity::Float64
    depth_test::Bool
    depth_write::Bool
    blending::MaterialBlending
    envmap::Any               # CubeTexture or nothing (envmap_fragment.glsl.js)
    combine::Symbol           # :multiply | :mix | :add (MultiplyOperation...)
    reflectivity::Float64
    refraction_ratio::Float64
    envmap_mode::Symbol       # :reflection | :refraction (Cube*Mapping)
    bump_map::Any             # height Texture or nothing (bumpmap_pars_fragment)
    bump_scale::Float64
    displacement_map::Any     # height Texture or nothing (displacementmap_vertex)
    displacement_scale::Float64
    displacement_bias::Float64
    alpha_hash::Bool          # alphahash_fragment.glsl.js
    state::_MaterialStateRef  # three.js Material base properties (MaterialState)
    env_map_rotation::Any     # Euler{Float64}, three.js envMapRotation
end

MeshPhongMaterial(args::Vararg{Any,26}) =
    MeshPhongMaterial(args..., _DEFAULT_MATERIAL_BLENDING)
MeshPhongMaterial(args::Vararg{Any,27}) =
    MeshPhongMaterial(args..., _CLASSIC_ENV_DEFAULTS...)
MeshPhongMaterial(args::Vararg{Any,32}) =
    MeshPhongMaterial(args..., nothing, 1.0)
MeshPhongMaterial(args::Vararg{Any,34}) =
    MeshPhongMaterial(args..., _DISPLACEMENT_DEFAULTS...)
MeshPhongMaterial(args::Vararg{Any,37}) =
    MeshPhongMaterial(args..., false)
MeshPhongMaterial(args::Vararg{Any,38}) =
    MeshPhongMaterial(args..., _DEFAULT_MATERIAL_STATE)
MeshPhongMaterial(args::Vararg{Any,39}) =
    MeshPhongMaterial(args..., _default_env_map_rotation())

function MeshPhongMaterial(; color=Color3(1.0, 1.0, 1.0),
                            # three.js `new Color(0x111111)` in the linear
                            # working space: srgb_to_linear(17 / 255).
                            specular=Color3(0.005605391621829108,
                                            0.005605391621829108,
                                            0.005605391621829108),
                            emissive=Color3(0.0, 0.0, 0.0),
                            shininess=nothing,
                            glossiness=nothing,
                            opacity=1.0,
                            transparent=false, wireframe=false, side=:front, map=nothing,
                            specular_map=nothing, glossiness_map=nothing,
                            normal_map=nothing, normal_scale=1.0, alpha_map=nothing,
                            ao_map=nothing, emissive_map=nothing, light_map=nothing,
                            vertex_colors=false, alpha_test=0.0, emissive_intensity=1.0,
                            ao_map_intensity=1.0, light_map_intensity=1.0,
                            clipping_planes=Plane{Float64}[],
                            depth_test=true, depth_write=true,
        blending=:normal, blend_equation=:add, blend_src=:src_alpha,
        blend_dst=:one_minus_src_alpha, blend_equation_alpha=nothing,
        blend_src_alpha=nothing, blend_dst_alpha=nothing,
        blend_color=Color3(0.0, 0.0, 0.0), blend_alpha=0.0,
        premultiplied_alpha=false,
        envmap=nothing, combine=:multiply, reflectivity=1.0, refraction_ratio=0.98,
        envmap_mode=:reflection, bump_map=nothing, bump_scale=1.0,
        displacement_map=nothing, displacement_scale=1.0, displacement_bias=0.0, alpha_hash=false,
        name="", visible=true, tone_mapped=true, color_write=true,
        depth_func=:lequal, polygon_offset=false, polygon_offset_factor=0.0,
        polygon_offset_units=0.0, shadow_side=nothing, clip_intersection=false,
        clip_shadows=true, dithering=false, alpha_to_coverage=false,
        stencil_write=false, stencil_write_mask=0xff, stencil_func=:always,
        stencil_ref=0x00, stencil_func_mask=0xff, stencil_fail=:keep,
        stencil_z_fail=:keep, stencil_z_pass=:keep, fog=true,
        env_map_rotation=_DEFAULT_ENV_MAP_ROTATION)
    resolved_shininess, resolved_glossiness =
        _resolve_material_phong_parameters(shininess, glossiness)
    MeshPhongMaterial(_validated_material_color(color, :color),
                      _validated_material_color(specular, :specular),
                      _validated_material_color(emissive, :emissive),
                      resolved_shininess,
                      resolved_glossiness, _validated_material_opacity(opacity),
                      transparent, wireframe,
                      _validated_material_side(side), map,
                      specular_map, glossiness_map, normal_map,
                      _validated_material_normal_scale(normal_scale),
                      alpha_map, ao_map, emissive_map,
                      light_map, vertex_colors,
                      _validated_material_alpha_test(alpha_test),
                      _material_clipping_planes(clipping_planes),
                      _validated_material_emissive_intensity(emissive_intensity),
                      _validated_material_ao_map_intensity(ao_map_intensity),
                      _validated_material_light_map_intensity(light_map_intensity),
                      depth_test, depth_write,
        _material_blending_keywords(blending, blend_equation, blend_src, blend_dst,
            blend_equation_alpha, blend_src_alpha, blend_dst_alpha, blend_color,
            blend_alpha, premultiplied_alpha),
        _validated_classic_envmap(envmap), _validated_env_combine(combine),
        _validated_env_scalar(reflectivity, :reflectivity),
        _validated_env_scalar(refraction_ratio, :refraction_ratio),
        _validated_envmap_mode(envmap_mode),
        _validated_bump_map(bump_map), _validated_env_scalar(bump_scale, :bump_scale),
        _validated_displacement_map(displacement_map),
        _validated_env_scalar(displacement_scale, :displacement_scale),
        _validated_env_scalar(displacement_bias, :displacement_bias),
        _validated_alpha_hash(alpha_hash, wireframe),
        _material_state_keywords(name, visible, tone_mapped, color_write,
            depth_func, polygon_offset, polygon_offset_factor, polygon_offset_units,
            shadow_side, clip_intersection, clip_shadows, dithering, fog, alpha_to_coverage,
            (stencil_write, stencil_write_mask, stencil_func, stencil_ref,
             stencil_func_mask, stencil_fail, stencil_z_fail, stencil_z_pass)),
        _validated_env_map_rotation(env_map_rotation))
end

function MeshPhongMaterial(color::Color3, specular::Color3, emissive::Color3, shininess,
                           opacity, transparent::Bool, wireframe::Bool, side::Symbol,
                           map, alpha_map, emissive_map, light_map, vertex_colors::Bool,
                           alpha_test, clipping_planes::Vector{Plane{Float64}},
                           emissive_intensity, depth_test::Bool, depth_write::Bool)
    MeshPhongMaterial(color=color, specular=specular, emissive=emissive,
                      shininess=shininess, opacity=opacity,
                      transparent=transparent, wireframe=wireframe, side=side,
                      map=map, alpha_map=alpha_map, emissive_map=emissive_map,
                      light_map=light_map, vertex_colors=vertex_colors,
                      alpha_test=alpha_test, clipping_planes=clipping_planes,
                      emissive_intensity=emissive_intensity,
                      depth_test=depth_test, depth_write=depth_write)
end

function MeshPhongMaterial(color::Color3, specular::Color3, emissive::Color3, shininess,
                           opacity, transparent::Bool, side::Symbol, map, alpha_map,
                           emissive_map, light_map, vertex_colors::Bool, alpha_test,
                           clipping_planes::Vector{Plane{Float64}},
                           emissive_intensity, depth_test::Bool, depth_write::Bool)
    MeshPhongMaterial(color=color, specular=specular, emissive=emissive,
                      shininess=shininess, opacity=opacity,
                      transparent=transparent, side=side, map=map,
                      alpha_map=alpha_map, emissive_map=emissive_map,
                      light_map=light_map, vertex_colors=vertex_colors,
                      alpha_test=alpha_test, clipping_planes=clipping_planes,
                      emissive_intensity=emissive_intensity,
                      depth_test=depth_test, depth_write=depth_write)
end

@noinline function _throw_material_clipping_plane(index::Int, suffix::String)
    throw(ArgumentError("material clipping plane $index $suffix"))
end

@inline function _validate_material_clipping_planes(clipping_planes)
    for (index, plane) in enumerate(clipping_planes)
        plane isa Plane || _throw_material_clipping_plane(index, "must be a Plane")
        normal = plane.normal
        nx = Float64(normal.x)
        ny = Float64(normal.y)
        nz = Float64(normal.z)
        constant = Float64(plane.constant)
        isfinite(nx) && isfinite(ny) && isfinite(nz) && isfinite(constant) ||
            _throw_material_clipping_plane(index, "must be finite")
    end
    return nothing
end

function _material_clipping_planes(clipping_planes)
    _validate_material_clipping_planes(clipping_planes)
    return [Plane(Vec3(Float64(p.normal.x), Float64(p.normal.y), Float64(p.normal.z)),
                  Float64(p.constant)) for p in clipping_planes]
end

function MeshPhongMaterial(color::Color3, specular::Color3, emissive::Color3, shininess,
                           opacity, transparent::Bool, side::Symbol, map, alpha_map,
                           light_map, vertex_colors::Bool, alpha_test, depth_test::Bool,
                           depth_write::Bool)
    MeshPhongMaterial(color=color, specular=specular, emissive=emissive,
                      shininess=shininess, opacity=opacity,
                      transparent=transparent, side=side, map=map,
                      alpha_map=alpha_map, light_map=light_map,
                      vertex_colors=vertex_colors, alpha_test=alpha_test,
                      depth_test=depth_test, depth_write=depth_write)
end

function MeshPhongMaterial(color::Color3, specular::Color3, emissive::Color3, shininess,
                           opacity, transparent::Bool, side::Symbol, map, alpha_map,
                           light_map, vertex_colors::Bool, alpha_test,
                           clipping_planes::Vector{Plane{Float64}},
                           depth_test::Bool, depth_write::Bool)
    MeshPhongMaterial(color=color, specular=specular, emissive=emissive,
                      shininess=shininess, opacity=opacity,
                      transparent=transparent, side=side, map=map,
                      alpha_map=alpha_map, light_map=light_map,
                      vertex_colors=vertex_colors, alpha_test=alpha_test,
                      clipping_planes=clipping_planes,
                      depth_test=depth_test, depth_write=depth_write)
end

function MeshPhongMaterial(color::Color3, specular::Color3, emissive::Color3, shininess,
                           opacity, transparent::Bool, side::Symbol, map, alpha_map,
                           light_map, alpha_test, depth_test::Bool, depth_write::Bool)
    MeshPhongMaterial(color=color, specular=specular, emissive=emissive,
                      shininess=shininess, opacity=opacity,
                      transparent=transparent, side=side, map=map,
                      alpha_map=alpha_map, light_map=light_map,
                      alpha_test=alpha_test, depth_test=depth_test,
                      depth_write=depth_write)
end

function MeshPhongMaterial(color::Color3, specular::Color3, emissive::Color3, shininess,
                           opacity, transparent::Bool, side::Symbol, map, light_map,
                           depth_test::Bool, depth_write::Bool)
    MeshPhongMaterial(color=color, specular=specular, emissive=emissive,
                      shininess=shininess, opacity=opacity,
                      transparent=transparent, side=side, map=map,
                      light_map=light_map, depth_test=depth_test,
                      depth_write=depth_write)
end

function MeshPhongMaterial(color::Color3, specular::Color3, emissive::Color3,
                           shininess, glossiness, opacity, transparent::Bool,
                           wireframe::Bool, side::Symbol, map, specular_map,
                           glossiness_map, normal_map, normal_scale, alpha_map,
                           ao_map, emissive_map, light_map, vertex_colors::Bool,
                           alpha_test, emissive_intensity, ao_map_intensity,
                           light_map_intensity, depth_test::Bool,
                           depth_write::Bool)
    resolved_shininess, resolved_glossiness =
        _resolve_material_phong_parameters(shininess, glossiness)
    MeshPhongMaterial(_validated_material_color(color, :color),
                      _validated_material_color(specular, :specular),
                      _validated_material_color(emissive, :emissive),
                      resolved_shininess,
                      resolved_glossiness,
                      _validated_material_opacity(opacity),
                      transparent, wireframe, _validated_material_side(side), map,
                      specular_map, glossiness_map, normal_map,
                      _validated_material_normal_scale(normal_scale), alpha_map,
                      ao_map, emissive_map, light_map, vertex_colors,
                      _validated_material_alpha_test(alpha_test),
                      Plane{Float64}[],
                      _validated_material_emissive_intensity(emissive_intensity),
                      _validated_material_ao_map_intensity(ao_map_intensity),
                      _validated_material_light_map_intensity(light_map_intensity),
                      depth_test, depth_write)
end

@inline function _validate_material_parameters(material::MeshPhongMaterial)
    _check_stored_env_map_rotation(material.env_map_rotation)
    _validated_material_color(material.color, :color)
    _validated_material_color(material.specular, :specular)
    _validated_material_color(material.emissive, :emissive)
    shininess = _validated_material_shininess(material.shininess)
    glossiness =
        _validated_material_unit_interval(material.glossiness, :glossiness)
    _validate_material_phong_parameter_pair(shininess, glossiness)
    _validated_material_normal_scale(material.normal_scale)
    _validated_material_emissive_intensity(material.emissive_intensity)
    _validated_material_ao_map_intensity(material.ao_map_intensity)
    _validated_material_light_map_intensity(material.light_map_intensity)
    _validate_classic_env_fields(material)
    _validate_bump_fields(material)
    _validate_displacement_fields(material)
    return nothing
end

# ========================== MeshStandardMaterial ==========================
# PBR (metallic-roughness workflow)

struct MeshStandardMaterial <: AbstractMaterial
    color::Color3{Float64}
    emissive::Color3{Float64}
    metalness::Float64
    roughness::Float64
    opacity::Float64
    transparent::Bool
    side::Symbol
    map::Any
    normal_map::Any
    normal_scale::_MaterialNormalScale
    roughness_map::Any
    metalness_map::Any
    alpha_map::Any
    ao_map::Any
    emissive_map::Any
    vertex_colors::Bool   # modulate by geometry :color attribute when true
    alpha_test::Float64
    envmap::Any           # optional CubeTexture for reflection (IBL specular)
    light_map::Any        # baked indirect irradiance, added to the indirect diffuse light
    emissive_intensity::Float64
    ao_map_intensity::Float64
    light_map_intensity::Float64
    env_map_intensity::Float64
    depth_test::Bool
    depth_write::Bool
    clipping_planes::Vector{Plane{Float64}}
    blending::MaterialBlending
    bump_map::Any             # height Texture or nothing (bumpmap_pars_fragment)
    bump_scale::Float64
    displacement_map::Any     # height Texture or nothing (displacementmap_vertex)
    displacement_scale::Float64
    displacement_bias::Float64
    alpha_hash::Bool          # alphahash_fragment.glsl.js
    wireframe::Bool           # draw triangle edges as lines (three.js wireframe)
    state::_MaterialStateRef  # three.js Material base properties (MaterialState)
    env_map_rotation::Any     # Euler{Float64}, three.js envMapRotation
end

function MeshStandardMaterial(; color=Color3(1.0, 1.0, 1.0),
                               emissive=Color3(0.0, 0.0, 0.0),
                               metalness=0.0, roughness=1.0,
                               opacity=1.0, transparent=false, side=:front,
                               map=nothing, normal_map=nothing, normal_scale=1.0,
                               roughness_map=nothing, metalness_map=nothing, alpha_map=nothing,
                               ao_map=nothing, emissive_map=nothing,
                               vertex_colors=false, alpha_test=0.0,
                               envmap=nothing, light_map=nothing,
                               emissive_intensity=1.0, ao_map_intensity=1.0,
                               light_map_intensity=1.0, env_map_intensity=1.0,
                               depth_test=true, depth_write=true,
                               clipping_planes=Plane{Float64}[],
        blending=:normal, blend_equation=:add, blend_src=:src_alpha,
        blend_dst=:one_minus_src_alpha, blend_equation_alpha=nothing,
        blend_src_alpha=nothing, blend_dst_alpha=nothing,
        blend_color=Color3(0.0, 0.0, 0.0), blend_alpha=0.0,
        premultiplied_alpha=false, bump_map=nothing, bump_scale=1.0,
        displacement_map=nothing, displacement_scale=1.0, displacement_bias=0.0, alpha_hash=false,
        wireframe=false, name="", visible=true, tone_mapped=true, color_write=true,
        depth_func=:lequal, polygon_offset=false, polygon_offset_factor=0.0,
        polygon_offset_units=0.0, shadow_side=nothing, clip_intersection=false,
        clip_shadows=true, dithering=false, alpha_to_coverage=false,
        stencil_write=false, stencil_write_mask=0xff, stencil_func=:always,
        stencil_ref=0x00, stencil_func_mask=0xff, stencil_fail=:keep,
        stencil_z_fail=:keep, stencil_z_pass=:keep, fog=true,
        env_map_rotation=_DEFAULT_ENV_MAP_ROTATION)
    MeshStandardMaterial(_validated_material_color(color, :color),
                         _validated_material_color(emissive, :emissive),
                         _validated_material_metalness(metalness),
                         _validated_material_roughness(roughness),
                         _validated_material_opacity(opacity), transparent,
                         _validated_material_side(side),
                         map, normal_map,
                         _validated_material_normal_scale(normal_scale),
                         roughness_map, metalness_map, alpha_map,
                         ao_map, emissive_map, vertex_colors,
                         _validated_material_alpha_test(alpha_test), envmap, light_map,
                         _validated_material_emissive_intensity(emissive_intensity),
                         _validated_material_ao_map_intensity(ao_map_intensity),
                         _validated_material_light_map_intensity(light_map_intensity),
                         _validated_material_env_map_intensity(env_map_intensity),
                         depth_test, depth_write,
                         _material_clipping_planes(clipping_planes),
        _material_blending_keywords(blending, blend_equation, blend_src, blend_dst,
            blend_equation_alpha, blend_src_alpha, blend_dst_alpha, blend_color,
            blend_alpha, premultiplied_alpha),
        _validated_bump_map(bump_map), _validated_env_scalar(bump_scale, :bump_scale),
        _validated_displacement_map(displacement_map),
        _validated_env_scalar(displacement_scale, :displacement_scale),
        _validated_env_scalar(displacement_bias, :displacement_bias),
        _validated_alpha_hash(alpha_hash, wireframe), wireframe,
        _material_state_keywords(name, visible, tone_mapped, color_write,
            depth_func, polygon_offset, polygon_offset_factor, polygon_offset_units,
            shadow_side, clip_intersection, clip_shadows, dithering, fog, alpha_to_coverage,
            (stencil_write, stencil_write_mask, stencil_func, stencil_ref,
             stencil_func_mask, stencil_fail, stencil_z_fail, stencil_z_pass)),
        _validated_env_map_rotation(env_map_rotation))
end

MeshStandardMaterial(args::Vararg{Any,25}) =
    MeshStandardMaterial(args..., Plane{Float64}[])
MeshStandardMaterial(args::Vararg{Any,26}) =
    MeshStandardMaterial(args..., _DEFAULT_MATERIAL_BLENDING)
MeshStandardMaterial(args::Vararg{Any,27}) =
    MeshStandardMaterial(args..., nothing, 1.0)
MeshStandardMaterial(args::Vararg{Any,29}) =
    MeshStandardMaterial(args..., _DISPLACEMENT_DEFAULTS...)
MeshStandardMaterial(args::Vararg{Any,32}) =
    MeshStandardMaterial(args..., false)
MeshStandardMaterial(args::Vararg{Any,33}) =
    MeshStandardMaterial(args..., false)
MeshStandardMaterial(args::Vararg{Any,34}) =
    MeshStandardMaterial(args..., _DEFAULT_MATERIAL_STATE)
MeshStandardMaterial(args::Vararg{Any,35}) =
    MeshStandardMaterial(args..., _default_env_map_rotation())

@inline function _validate_material_parameters(material::MeshStandardMaterial)
    _check_stored_env_map_rotation(material.env_map_rotation)
    _validated_material_color(material.color, :color)
    _validated_material_color(material.emissive, :emissive)
    _validated_material_metalness(material.metalness)
    _validated_material_roughness(material.roughness)
    _validated_material_normal_scale(material.normal_scale)
    _validated_material_emissive_intensity(material.emissive_intensity)
    _validated_material_ao_map_intensity(material.ao_map_intensity)
    _validated_material_light_map_intensity(material.light_map_intensity)
    _validated_material_env_map_intensity(material.env_map_intensity)
    _validate_bump_fields(material)
    _validate_displacement_fields(material)
    return nothing
end

# ========================== MeshNormalMaterial ==========================
# Maps normals to RGB

struct MeshNormalMaterial <: AbstractMaterial
    opacity::Float64
    transparent::Bool
    side::Symbol
    depth_test::Bool
    depth_write::Bool
    clipping_planes::Vector{Plane{Float64}}
    blending::MaterialBlending
    wireframe::Bool
    state::_MaterialStateRef  # three.js Material base properties (MaterialState)
end

function MeshNormalMaterial(; opacity=1.0, transparent=false, side=:front,
                            depth_test=true, depth_write=true,
                            clipping_planes=Plane{Float64}[],
        blending=:normal, blend_equation=:add, blend_src=:src_alpha,
        blend_dst=:one_minus_src_alpha, blend_equation_alpha=nothing,
        blend_src_alpha=nothing, blend_dst_alpha=nothing,
        blend_color=Color3(0.0, 0.0, 0.0), blend_alpha=0.0,
        premultiplied_alpha=false, wireframe=false,
        name="", visible=true, tone_mapped=true, color_write=true,
        depth_func=:lequal, polygon_offset=false, polygon_offset_factor=0.0,
        polygon_offset_units=0.0, shadow_side=nothing, clip_intersection=false,
        clip_shadows=true, dithering=false, alpha_to_coverage=false,
        stencil_write=false, stencil_write_mask=0xff, stencil_func=:always,
        stencil_ref=0x00, stencil_func_mask=0xff, stencil_fail=:keep,
        stencil_z_fail=:keep, stencil_z_pass=:keep)
    MeshNormalMaterial(_validated_material_opacity(opacity), transparent,
                       _validated_material_side(side),
                       depth_test, depth_write,
                       _material_clipping_planes(clipping_planes),
        _material_blending_keywords(blending, blend_equation, blend_src, blend_dst,
            blend_equation_alpha, blend_src_alpha, blend_dst_alpha, blend_color,
            blend_alpha, premultiplied_alpha), wireframe,
        _material_state_keywords(name, visible, tone_mapped, color_write,
            depth_func, polygon_offset, polygon_offset_factor, polygon_offset_units,
            shadow_side, clip_intersection, clip_shadows, dithering, false, alpha_to_coverage,
            (stencil_write, stencil_write_mask, stencil_func, stencil_ref,
             stencil_func_mask, stencil_fail, stencil_z_fail, stencil_z_pass)))
end

MeshNormalMaterial(args::Vararg{Any,5}) =
    MeshNormalMaterial(args..., Plane{Float64}[])
MeshNormalMaterial(args::Vararg{Any,6}) =
    MeshNormalMaterial(args..., _DEFAULT_MATERIAL_BLENDING)
MeshNormalMaterial(args::Vararg{Any,7}) =
    MeshNormalMaterial(args..., false)
MeshNormalMaterial(args::Vararg{Any,8}) =
    MeshNormalMaterial(args..., _NO_FOG_MATERIAL_STATE)

# ========================== LineBasicMaterial ==========================

struct LineBasicMaterial <: AbstractMaterial
    color::Color3{Float64}
    linewidth::Float64
    opacity::Float64
    depth_test::Bool
    depth_write::Bool
    blending::MaterialBlending
    state::_MaterialStateRef  # three.js Material base properties (MaterialState)
end

LineBasicMaterial(args::Vararg{Any,5}) =
    LineBasicMaterial(args..., _DEFAULT_MATERIAL_BLENDING)
LineBasicMaterial(args::Vararg{Any,6}) =
    LineBasicMaterial(args..., _DEFAULT_MATERIAL_STATE)

function LineBasicMaterial(; color=Color3(1.0, 1.0, 1.0), linewidth=1.0, opacity=1.0,
                           depth_test=true, depth_write=true,
        blending=:normal, blend_equation=:add, blend_src=:src_alpha,
        blend_dst=:one_minus_src_alpha, blend_equation_alpha=nothing,
        blend_src_alpha=nothing, blend_dst_alpha=nothing,
        blend_color=Color3(0.0, 0.0, 0.0), blend_alpha=0.0,
        premultiplied_alpha=false,
        name="", visible=true, tone_mapped=true, color_write=true,
        depth_func=:lequal, polygon_offset=false, polygon_offset_factor=0.0,
        polygon_offset_units=0.0, shadow_side=nothing, clip_intersection=false,
        clip_shadows=true, dithering=false, alpha_to_coverage=false,
        stencil_write=false, stencil_write_mask=0xff, stencil_func=:always,
        stencil_ref=0x00, stencil_func_mask=0xff, stencil_fail=:keep,
        stencil_z_fail=:keep, stencil_z_pass=:keep, fog=true)
    LineBasicMaterial(_validated_material_color(color, :color),
                      _line_material_width(linewidth),
                      _validated_material_opacity(opacity),
                      depth_test, depth_write,
        _material_blending_keywords(blending, blend_equation, blend_src, blend_dst,
            blend_equation_alpha, blend_src_alpha, blend_dst_alpha, blend_color,
            blend_alpha, premultiplied_alpha),
        _material_state_keywords(name, visible, tone_mapped, color_write,
            depth_func, polygon_offset, polygon_offset_factor, polygon_offset_units,
            shadow_side, clip_intersection, clip_shadows, dithering, fog, alpha_to_coverage,
            (stencil_write, stencil_write_mask, stencil_func, stencil_ref,
             stencil_func_mask, stencil_fail, stencil_z_fail, stencil_z_pass)))
end

@inline function _validate_material_parameters(material::LineBasicMaterial)
    _validated_material_color(material.color, :color)
    return nothing
end

function _line_material_positive(name::Symbol, value)
    value isa Bool &&
        throw(ArgumentError("$(name) must be a finite positive value"))
    x = Float64(value)
    isfinite(x) && x > 0.0 ||
        throw(ArgumentError("$(name) must be a finite positive value"))
    return x
end

function _line_material_width(value)
    width = _line_material_positive(:linewidth, value)
    width <= Float64(typemax(Int) ÷ 4) ||
        throw(ArgumentError("linewidth is too large"))
    return width
end

function _line_material_nonnegative(name::Symbol, value)
    value isa Bool &&
        throw(ArgumentError("$(name) must be a finite non-negative value"))
    x = Float64(value)
    isfinite(x) && x >= 0.0 ||
        throw(ArgumentError("$(name) must be a finite non-negative value"))
    return x
end

function _line_material_alias(primary, alias, default, primary_name::Symbol, alias_name::Symbol)
    if primary !== nothing && alias !== nothing
        throw(ArgumentError("pass only one of $(primary_name) or $(alias_name)"))
    end
    return primary !== nothing ? primary : alias !== nothing ? alias : default
end

# ========================== LineDashedMaterial ==========================

struct LineDashedMaterial <: AbstractMaterial
    color::Color3{Float64}
    linewidth::Float64
    scale::Float64
    dash_size::Float64
    gap_size::Float64
    opacity::Float64
    depth_test::Bool
    depth_write::Bool
    blending::MaterialBlending
    state::_MaterialStateRef  # three.js Material base properties (MaterialState)
end

LineDashedMaterial(args::Vararg{Any,8}) =
    LineDashedMaterial(args..., _DEFAULT_MATERIAL_BLENDING)
LineDashedMaterial(args::Vararg{Any,9}) =
    LineDashedMaterial(args..., _DEFAULT_MATERIAL_STATE)

function LineDashedMaterial(; color=Color3(1.0, 1.0, 1.0), linewidth=1.0,
                            scale=1.0, dash_size=nothing, gap_size=nothing,
                            dashSize=nothing, gapSize=nothing, opacity=1.0,
                            depth_test=true, depth_write=true,
        blending=:normal, blend_equation=:add, blend_src=:src_alpha,
        blend_dst=:one_minus_src_alpha, blend_equation_alpha=nothing,
        blend_src_alpha=nothing, blend_dst_alpha=nothing,
        blend_color=Color3(0.0, 0.0, 0.0), blend_alpha=0.0,
        premultiplied_alpha=false,
        name="", visible=true, tone_mapped=true, color_write=true,
        depth_func=:lequal, polygon_offset=false, polygon_offset_factor=0.0,
        polygon_offset_units=0.0, shadow_side=nothing, clip_intersection=false,
        clip_shadows=true, dithering=false, alpha_to_coverage=false,
        stencil_write=false, stencil_write_mask=0xff, stencil_func=:always,
        stencil_ref=0x00, stencil_func_mask=0xff, stencil_fail=:keep,
        stencil_z_fail=:keep, stencil_z_pass=:keep, fog=true)
    scale, dash, gap = _line_dash_parameters(scale,
        _line_material_alias(dash_size, dashSize, 3.0, :dash_size, :dashSize),
        _line_material_alias(gap_size, gapSize, 1.0, :gap_size, :gapSize))
    LineDashedMaterial(_validated_material_color(color, :color),
                       _line_material_width(linewidth),
                       scale,
                       dash, gap, _validated_material_opacity(opacity),
                       depth_test, depth_write,
        _material_blending_keywords(blending, blend_equation, blend_src, blend_dst,
            blend_equation_alpha, blend_src_alpha, blend_dst_alpha, blend_color,
            blend_alpha, premultiplied_alpha),
        _material_state_keywords(name, visible, tone_mapped, color_write,
            depth_func, polygon_offset, polygon_offset_factor, polygon_offset_units,
            shadow_side, clip_intersection, clip_shadows, dithering, fog, alpha_to_coverage,
            (stencil_write, stencil_write_mask, stencil_func, stencil_ref,
             stencil_func_mask, stencil_fail, stencil_z_fail, stencil_z_pass)))
end

function _line_dash_parameters(scale, dash_size, gap_size)
    dash = _line_material_nonnegative(:dash_size, dash_size)
    gap = _line_material_nonnegative(:gap_size, gap_size)
    dash > 0.0 || gap > 0.0 ||
        throw(ArgumentError("dash_size and gap_size cannot both be zero"))
    return _line_material_positive(:scale, scale), dash, gap
end

@inline function _validate_material_parameters(material::LineDashedMaterial)
    _validated_material_color(material.color, :color)
    _line_dash_parameters(material.scale, material.dash_size, material.gap_size)
    return nothing
end

# ========================== PointsMaterial ==========================

struct PointsMaterial <: AbstractMaterial
    color::Color3{Float64}
    size::Float64
    opacity::Float64
    transparent::Bool
    map::Any
    alpha_map::Any
    alpha_test::Float64
    size_attenuation::Bool
    depth_test::Bool
    depth_write::Bool
    blending::MaterialBlending
    state::_MaterialStateRef  # three.js Material base properties (MaterialState)
end

PointsMaterial(args::Vararg{Any,10}) =
    PointsMaterial(args..., _DEFAULT_MATERIAL_BLENDING)
PointsMaterial(args::Vararg{Any,11}) =
    PointsMaterial(args..., _DEFAULT_MATERIAL_STATE)

function PointsMaterial(; color=Color3(1.0, 1.0, 1.0), size=1.0, opacity=1.0,
                        transparent=false, map=nothing, alpha_map=nothing,
                        alpha_test=0.0, size_attenuation=true,
                        depth_test=true, depth_write=true,
        blending=:normal, blend_equation=:add, blend_src=:src_alpha,
        blend_dst=:one_minus_src_alpha, blend_equation_alpha=nothing,
        blend_src_alpha=nothing, blend_dst_alpha=nothing,
        blend_color=Color3(0.0, 0.0, 0.0), blend_alpha=0.0,
        premultiplied_alpha=false,
        name="", visible=true, tone_mapped=true, color_write=true,
        depth_func=:lequal, polygon_offset=false, polygon_offset_factor=0.0,
        polygon_offset_units=0.0, shadow_side=nothing, clip_intersection=false,
        clip_shadows=true, dithering=false, alpha_to_coverage=false,
        stencil_write=false, stencil_write_mask=0xff, stencil_func=:always,
        stencil_ref=0x00, stencil_func_mask=0xff, stencil_fail=:keep,
        stencil_z_fail=:keep, stencil_z_pass=:keep, fog=true)
    PointsMaterial(_validated_material_color(color, :color),
                   _point_material_size(size),
                   _validated_material_opacity(opacity), transparent,
                   map, alpha_map, _validated_material_alpha_test(alpha_test), size_attenuation,
                   depth_test, depth_write,
        _material_blending_keywords(blending, blend_equation, blend_src, blend_dst,
            blend_equation_alpha, blend_src_alpha, blend_dst_alpha, blend_color,
            blend_alpha, premultiplied_alpha),
        _material_state_keywords(name, visible, tone_mapped, color_write,
            depth_func, polygon_offset, polygon_offset_factor, polygon_offset_units,
            shadow_side, clip_intersection, clip_shadows, dithering, fog, alpha_to_coverage,
            (stencil_write, stencil_write_mask, stencil_func, stencil_ref,
             stencil_func_mask, stencil_fail, stencil_z_fail, stencil_z_pass)))
end

function PointsMaterial(color::Color3, size, opacity, transparent::Bool, map,
                        alpha_map, alpha_test, depth_test::Bool,
                        depth_write::Bool)
    PointsMaterial(_validated_material_color(color, :color),
                   _point_material_size(size),
                   _validated_material_opacity(opacity), transparent,
                   map, alpha_map, _validated_material_alpha_test(alpha_test), true,
                   depth_test, depth_write)
end

function PointsMaterial(color::Color3, size, opacity, transparent::Bool, map,
                        depth_test::Bool, depth_write::Bool)
    PointsMaterial(_validated_material_color(color, :color),
                   _point_material_size(size),
                   _validated_material_opacity(opacity), transparent,
                   map, nothing, 0.0, true, depth_test, depth_write)
end

@inline function _validate_material_parameters(material::PointsMaterial)
    _validated_material_color(material.color, :color)
    return nothing
end

function _point_material_size(value)
    value isa Bool &&
        throw(ArgumentError("point size must be finite and non-negative"))
    size = Float64(value)
    isfinite(size) && size >= 0.0 ||
        throw(ArgumentError("point size must be finite and non-negative"))
    size <= Float64(typemax(Int) ÷ 4) ||
        throw(ArgumentError("point size is too large"))
    return size
end

# ========================== MeshPhysicalMaterial ==========================
# PBR extended with a dielectric clearcoat lobe, transmission and IOR.

struct MeshPhysicalMaterial <: AbstractMaterial
    color::Color3{Float64}
    emissive::Color3{Float64}
    metalness::Float64
    roughness::Float64
    clearcoat::Float64
    clearcoat_roughness::Float64
    transmission::Float64
    ior::Float64
    opacity::Float64
    transparent::Bool
    side::Symbol
    envmap::Any           # optional CubeTexture for reflection (IBL specular)
    map::Any
    normal_map::Any
    normal_scale::_MaterialNormalScale
    roughness_map::Any
    metalness_map::Any
    ao_map::Any
    emissive_map::Any
    alpha_map::Any
    emissive_intensity::Float64
    ao_map_intensity::Float64
    light_map_intensity::Float64
    env_map_intensity::Float64
    alpha_test::Float64
    # --- three.js MeshPhysicalMaterial extensions (added last, keyword defaults) ---
    sheen::Float64                 # retroreflective sheen strength (0 = off)
    sheen_color::Color3{Float64}   # tint of the sheen lobe
    sheen_roughness::Float64       # Charlie-distribution roughness (1 = broad)
    iridescence::Float64           # thin-film interference blend (0 = off)
    iridescence_ior::Float64       # refractive index of the thin film
    iridescence_thickness::Float64 # film thickness in nanometres
    light_map::Any                 # baked indirect irradiance, added to the indirect diffuse light
    clearcoat_map::Any
    clearcoat_roughness_map::Any
    transmission_map::Any
    thickness::Float64
    thickness_map::Any
    attenuation_distance::Float64
    attenuation_color::Color3{Float64}
    sheen_color_map::Any
    sheen_roughness_map::Any
    iridescence_map::Any
    iridescence_thickness_map::Any
    specular_intensity::Float64
    specular_color::Color3{Float64}
    specular_intensity_map::Any
    specular_color_map::Any
    vertex_colors::Bool
    clearcoat_normal_map::Any
    clearcoat_normal_scale::_MaterialNormalScale
    dispersion::Float64
    anisotropy::Float64
    anisotropy_rotation::Float64
    anisotropy_map::Any
    depth_test::Bool
    depth_write::Bool
    clipping_planes::Vector{Plane{Float64}}
    iridescence_thickness_min::Float64 # mapped lower endpoint in nanometres
    blending::MaterialBlending
    bump_map::Any             # height Texture or nothing (bumpmap_pars_fragment)
    bump_scale::Float64
    displacement_map::Any     # height Texture or nothing (displacementmap_vertex)
    displacement_scale::Float64
    displacement_bias::Float64
    alpha_hash::Bool          # alphahash_fragment.glsl.js
    wireframe::Bool           # draw triangle edges as lines (three.js wireframe)
    state::_MaterialStateRef  # three.js Material base properties (MaterialState)
    env_map_rotation::Any     # Euler{Float64}, three.js envMapRotation
end

function MeshPhysicalMaterial(; color=Color3(1.0,1.0,1.0), emissive=Color3(0.0,0.0,0.0),
                               metalness=0.0, roughness=1.0, clearcoat=0.0,
                               clearcoat_roughness=0.0, transmission=0.0, ior=1.5,
                               opacity=1.0, transparent=false, side=:front, envmap=nothing,
                                map=nothing, normal_map=nothing, normal_scale=1.0,
                               roughness_map=nothing, metalness_map=nothing, ao_map=nothing, emissive_map=nothing,
                               alpha_map=nothing, emissive_intensity=1.0, ao_map_intensity=1.0,
                               light_map_intensity=1.0, env_map_intensity=1.0,
                               alpha_test=0.0,
                               sheen=0.0, sheen_color=Color3(0.0,0.0,0.0), sheen_roughness=1.0,
                               iridescence=0.0, iridescence_ior=1.3, iridescence_thickness=400.0,
                               iridescence_thickness_min=0.0,
                               light_map=nothing,
                               clearcoat_map=nothing, clearcoat_roughness_map=nothing,
                               transmission_map=nothing, thickness=0.0, thickness_map=nothing,
                               attenuation_distance=0.0,
                               attenuation_color=Color3(1.0,1.0,1.0),
                               sheen_color_map=nothing,
                               sheen_roughness_map=nothing, iridescence_map=nothing,
                               iridescence_thickness_map=nothing,
                               specular_intensity=1.0, specular_color=Color3(1.0,1.0,1.0),
                               specular_intensity_map=nothing, specular_color_map=nothing,
                               vertex_colors=false, clearcoat_normal_map=nothing,
                               clearcoat_normal_scale=1.0, dispersion=0.0,
                               anisotropy=0.0, anisotropy_rotation=0.0,
                               anisotropy_map=nothing,
                               depth_test=true, depth_write=true,
                               clipping_planes=Plane{Float64}[],
        blending=:normal, blend_equation=:add, blend_src=:src_alpha,
        blend_dst=:one_minus_src_alpha, blend_equation_alpha=nothing,
        blend_src_alpha=nothing, blend_dst_alpha=nothing,
        blend_color=Color3(0.0, 0.0, 0.0), blend_alpha=0.0,
        premultiplied_alpha=false, bump_map=nothing, bump_scale=1.0,
        displacement_map=nothing, displacement_scale=1.0, displacement_bias=0.0, alpha_hash=false,
        wireframe=false, name="", visible=true, tone_mapped=true, color_write=true,
        depth_func=:lequal, polygon_offset=false, polygon_offset_factor=0.0,
        polygon_offset_units=0.0, shadow_side=nothing, clip_intersection=false,
        clip_shadows=true, dithering=false, alpha_to_coverage=false,
        stencil_write=false, stencil_write_mask=0xff, stencil_func=:always,
        stencil_ref=0x00, stencil_func_mask=0xff, stencil_fail=:keep,
        stencil_z_fail=:keep, stencil_z_pass=:keep, fog=true,
        env_map_rotation=_DEFAULT_ENV_MAP_ROTATION)
    MeshPhysicalMaterial(_validated_material_color(color, :color),
                         _validated_material_color(emissive, :emissive),
                         _validated_material_metalness(metalness),
                         _validated_material_roughness(roughness),
                         _validated_material_unit_interval(clearcoat, :clearcoat),
                         _validated_material_unit_interval(clearcoat_roughness,
                                                           :clearcoat_roughness),
                         _validated_material_unit_interval(transmission, :transmission),
                         _validated_material_at_least_one(ior, :ior),
                         _validated_material_opacity(opacity), transparent,
                         _validated_material_side(side),
                          envmap, map, normal_map,
                          _validated_material_normal_scale(normal_scale),
                          roughness_map, metalness_map, ao_map,
                          emissive_map, alpha_map,
                          _validated_material_emissive_intensity(emissive_intensity),
                          _validated_material_ao_map_intensity(ao_map_intensity),
                          _validated_material_light_map_intensity(light_map_intensity),
                          _validated_material_env_map_intensity(env_map_intensity),
                          _validated_material_alpha_test(alpha_test),
                         _validated_material_unit_interval(sheen, :sheen),
                         _validated_material_color(sheen_color, :sheen_color),
                         _validated_material_unit_interval(sheen_roughness,
                                                           :sheen_roughness),
                         _validated_material_unit_interval(iridescence, :iridescence),
                         _validated_material_at_least_one(iridescence_ior,
                                                          :iridescence_ior),
                         _validated_material_nonnegative(iridescence_thickness,
                                                         :iridescence_thickness), light_map,
                         clearcoat_map, clearcoat_roughness_map, transmission_map,
                         _validated_material_nonnegative(thickness, :thickness), thickness_map,
                         _validated_material_attenuation_distance(attenuation_distance),
                         _validated_material_color(attenuation_color,
                                                   :attenuation_color),
                         sheen_color_map, sheen_roughness_map, iridescence_map,
                         iridescence_thickness_map,
                         _validated_material_unit_interval(specular_intensity,
                                                           :specular_intensity),
                         _validated_material_color(specular_color, :specular_color),
                         specular_intensity_map, specular_color_map, vertex_colors,
                         clearcoat_normal_map,
                         _validated_material_clearcoat_normal_scale(
                             clearcoat_normal_scale),
                         _validated_material_nonnegative(dispersion, :dispersion),
                         _validated_material_unit_interval(anisotropy, :anisotropy),
                         _validated_material_finite(anisotropy_rotation,
                                                    :anisotropy_rotation), anisotropy_map,
                         depth_test, depth_write,
                         _material_clipping_planes(clipping_planes),
                         _validated_material_nonnegative(iridescence_thickness_min,
                                                         :iridescence_thickness_min),
        _material_blending_keywords(blending, blend_equation, blend_src, blend_dst,
            blend_equation_alpha, blend_src_alpha, blend_dst_alpha, blend_color,
            blend_alpha, premultiplied_alpha),
        _validated_bump_map(bump_map), _validated_env_scalar(bump_scale, :bump_scale),
        _validated_displacement_map(displacement_map),
        _validated_env_scalar(displacement_scale, :displacement_scale),
        _validated_env_scalar(displacement_bias, :displacement_bias),
        _validated_alpha_hash(alpha_hash, wireframe), wireframe,
        _material_state_keywords(name, visible, tone_mapped, color_write,
            depth_func, polygon_offset, polygon_offset_factor, polygon_offset_units,
            shadow_side, clip_intersection, clip_shadows, dithering, fog, alpha_to_coverage,
            (stencil_write, stencil_write_mask, stencil_func, stencil_ref,
             stencil_func_mask, stencil_fail, stencil_z_fail, stencil_z_pass)),
        _validated_env_map_rotation(env_map_rotation))
end

MeshPhysicalMaterial(args::Vararg{Any,56}) =
    MeshPhysicalMaterial(args..., Plane{Float64}[])
MeshPhysicalMaterial(args::Vararg{Any,57}) =
    MeshPhysicalMaterial(args..., 0.0)
MeshPhysicalMaterial(args::Vararg{Any,58}) =
    MeshPhysicalMaterial(args..., _DEFAULT_MATERIAL_BLENDING)
MeshPhysicalMaterial(args::Vararg{Any,59}) =
    MeshPhysicalMaterial(args..., nothing, 1.0)
MeshPhysicalMaterial(args::Vararg{Any,61}) =
    MeshPhysicalMaterial(args..., _DISPLACEMENT_DEFAULTS...)
MeshPhysicalMaterial(args::Vararg{Any,64}) =
    MeshPhysicalMaterial(args..., false)
MeshPhysicalMaterial(args::Vararg{Any,65}) =
    MeshPhysicalMaterial(args..., false)
MeshPhysicalMaterial(args::Vararg{Any,66}) =
    MeshPhysicalMaterial(args..., _DEFAULT_MATERIAL_STATE)
MeshPhysicalMaterial(args::Vararg{Any,67}) =
    MeshPhysicalMaterial(args..., _default_env_map_rotation())

@inline function _validate_material_parameters(material::MeshPhysicalMaterial)
    _check_stored_env_map_rotation(material.env_map_rotation)
    _validated_material_color(material.color, :color)
    _validated_material_color(material.emissive, :emissive)
    _validated_material_color(material.sheen_color, :sheen_color)
    _validated_material_color(material.attenuation_color, :attenuation_color)
    _validated_material_color(material.specular_color, :specular_color)
    _validated_material_metalness(material.metalness)
    _validated_material_roughness(material.roughness)
    _validated_material_normal_scale(material.normal_scale)
    _validated_material_emissive_intensity(material.emissive_intensity)
    _validated_material_ao_map_intensity(material.ao_map_intensity)
    _validated_material_light_map_intensity(material.light_map_intensity)
    _validated_material_env_map_intensity(material.env_map_intensity)
    _validated_material_unit_interval(material.clearcoat, :clearcoat)
    _validated_material_unit_interval(material.clearcoat_roughness, :clearcoat_roughness)
    _validated_material_unit_interval(material.transmission, :transmission)
    _validated_material_at_least_one(material.ior, :ior)
    _validated_material_unit_interval(material.sheen, :sheen)
    _validated_material_unit_interval(material.sheen_roughness, :sheen_roughness)
    _validated_material_unit_interval(material.iridescence, :iridescence)
    _validated_material_at_least_one(material.iridescence_ior, :iridescence_ior)
    _validated_material_nonnegative(material.iridescence_thickness,
                                    :iridescence_thickness)
    _validated_material_nonnegative(material.iridescence_thickness_min,
                                    :iridescence_thickness_min)
    _validated_material_nonnegative(material.thickness, :thickness)
    _validated_material_nonnegative(material.attenuation_distance,
                                    :attenuation_distance)
    _validated_material_unit_interval(material.specular_intensity, :specular_intensity)
    _validated_material_nonnegative(material.dispersion, :dispersion)
    _validated_material_unit_interval(material.anisotropy, :anisotropy)
    _validated_material_finite(material.anisotropy_rotation, :anisotropy_rotation)
    _validated_material_clearcoat_normal_scale(material.clearcoat_normal_scale)
    _validate_bump_fields(material)
    _validate_displacement_fields(material)
    return nothing
end

# three.js uses `attenuationDistance = Infinity` (its default) for a volume
# without absorption; Diff3D stores that case as 0, which disables attenuation.
@inline function _validated_material_attenuation_distance(value)
    value isa Real && !(value isa Bool) && value == Inf && return 0.0
    return _validated_material_nonnegative(value, :attenuation_distance)
end

# ========================== MeshToonMaterial ==========================
# Cel-shaded diffuse. Without a gradient map the light term follows three.js
# getGradientIrradiance (gradientmap_pars_fragment.glsl.js): 0.7 below the
# half-Lambert coordinate 0.7, 1.0 above it. `gradient_steps` opts into
# Diff3D's quantized N·L bands instead; the stored value 0 means it was not
# requested.

# Keyword path: `nothing` (the default) selects the three.js gradient; an
# explicit value must be a positive band count.
function _toon_gradient_steps(gradient_steps)
    gradient_steps === nothing && return 0
    steps = Int(gradient_steps)
    steps > 0 || throw(ArgumentError("gradient_steps must be positive"))
    return steps
end

# Field path (positional constructor, clone, property animation): also accepts
# the stored 0 that marks the three.js default gradient.
function _toon_stored_gradient_steps(gradient_steps)
    gradient_steps === nothing && return 0
    steps = Int(gradient_steps)
    steps >= 0 || throw(ArgumentError("gradient_steps must be positive"))
    return steps
end

function _toon_gradient_map(gradient_map)
    gradient_map === nothing && return nothing
    gradient_map isa Texture && return gradient_map
    throw(ArgumentError("gradient_map must be a Texture or nothing"))
end

"""
    MeshToonMaterial(; color=Color3(1, 1, 1), gradient_steps=nothing,
                     gradient_map=nothing, kwargs...)

Cel-shaded (three.js `MeshToonMaterial`) diffuse material. Each direct light
contributes `irradiance * light * color / pi`, where `irradiance` comes from the
half-Lambert coordinate `N·L * 0.5 + 0.5`: the red channel of `gradient_map`
when one is given, otherwise three.js's default two-tone gradient (0.7 below
the coordinate 0.7, 1.0 above it; gradientmap_pars_fragment.glsl.js). The CPU
renderers draw that step without the derivative-width smoothing three.js
applies at the band edge. An explicit positive `gradient_steps` instead
selects Diff3D's quantized bands `ceil(max(N·L, 0) * steps) / steps`; the
stored `gradient_steps` is 0 when no band count was requested. The other
keywords (maps, intensities, opacity, side, clipping planes, vertex colours
and blending) follow the other lit materials.
"""
struct MeshToonMaterial <: AbstractMaterial
    color::Color3{Float64}
    emissive::Color3{Float64}
    gradient_steps::Int
    gradient_map::Any
    map::Any
    normal_map::Any
    normal_scale::_MaterialNormalScale
    alpha_map::Any
    ao_map::Any
    light_map::Any
    emissive_map::Any
    emissive_intensity::Float64
    ao_map_intensity::Float64
    light_map_intensity::Float64
    alpha_test::Float64
    opacity::Float64
    transparent::Bool
    side::Symbol
    depth_test::Bool
    depth_write::Bool
    clipping_planes::Vector{Plane{Float64}}
    vertex_colors::Bool   # modulate by geometry :color attribute when true
    blending::MaterialBlending
    wireframe::Bool
    state::_MaterialStateRef  # three.js Material base properties (MaterialState)

    function MeshToonMaterial(color::Color3, emissive::Color3, gradient_steps,
                              gradient_map, map, normal_map, normal_scale,
                              alpha_map, ao_map, light_map, emissive_map,
                              emissive_intensity, ao_map_intensity,
                              light_map_intensity, alpha_test, opacity,
                              transparent::Bool, side::Symbol, depth_test::Bool,
                              depth_write::Bool, clipping_planes,
                              vertex_colors::Bool=false,
                              blending::MaterialBlending=_DEFAULT_MATERIAL_BLENDING,
                              wireframe=false,
                              state::MaterialState=_DEFAULT_MATERIAL_STATE)
        new(_validated_material_color(color, :color),
            _validated_material_color(emissive, :emissive),
            _toon_stored_gradient_steps(gradient_steps), _toon_gradient_map(gradient_map),
            map, normal_map, _validated_material_normal_scale(normal_scale),
            alpha_map, ao_map, light_map, emissive_map,
            _validated_material_emissive_intensity(emissive_intensity),
            _validated_material_ao_map_intensity(ao_map_intensity),
            _validated_material_light_map_intensity(light_map_intensity),
            _validated_material_alpha_test(alpha_test),
            _validated_material_opacity(opacity),
            transparent, _validated_material_side(side), depth_test, depth_write,
            _material_clipping_planes(clipping_planes), vertex_colors, blending,
            wireframe, state)
    end
end

function MeshToonMaterial(; color=Color3(1.0,1.0,1.0), emissive=Color3(0.0,0.0,0.0),
                           gradient_steps=nothing, gradient_map=nothing, map=nothing,
                           normal_map=nothing, normal_scale=1.0,
                           alpha_map=nothing, ao_map=nothing, light_map=nothing,
                           emissive_map=nothing, emissive_intensity=1.0,
                           ao_map_intensity=1.0, light_map_intensity=1.0,
                           alpha_test=0.0, opacity=1.0,
                           transparent=false, side=:front,
                           depth_test=true, depth_write=true,
                           clipping_planes=Plane{Float64}[], vertex_colors=false,
        blending=:normal, blend_equation=:add, blend_src=:src_alpha,
        blend_dst=:one_minus_src_alpha, blend_equation_alpha=nothing,
        blend_src_alpha=nothing, blend_dst_alpha=nothing,
        blend_color=Color3(0.0, 0.0, 0.0), blend_alpha=0.0,
        premultiplied_alpha=false, wireframe=false,
        name="", visible=true, tone_mapped=true, color_write=true,
        depth_func=:lequal, polygon_offset=false, polygon_offset_factor=0.0,
        polygon_offset_units=0.0, shadow_side=nothing, clip_intersection=false,
        clip_shadows=true, dithering=false, alpha_to_coverage=false,
        stencil_write=false, stencil_write_mask=0xff, stencil_func=:always,
        stencil_ref=0x00, stencil_func_mask=0xff, stencil_fail=:keep,
        stencil_z_fail=:keep, stencil_z_pass=:keep, fog=true)
    MeshToonMaterial(color, emissive, _toon_gradient_steps(gradient_steps),
                     gradient_map, map, normal_map,
                     normal_scale, alpha_map, ao_map, light_map, emissive_map,
                     emissive_intensity, ao_map_intensity, light_map_intensity,
                     alpha_test, opacity, transparent, side, depth_test, depth_write,
                     clipping_planes, vertex_colors,
        _material_blending_keywords(blending, blend_equation, blend_src, blend_dst,
            blend_equation_alpha, blend_src_alpha, blend_dst_alpha, blend_color,
            blend_alpha, premultiplied_alpha), wireframe,
        _material_state_keywords(name, visible, tone_mapped, color_write,
            depth_func, polygon_offset, polygon_offset_factor, polygon_offset_units,
            shadow_side, clip_intersection, clip_shadows, dithering, fog, alpha_to_coverage,
            (stencil_write, stencil_write_mask, stencil_func, stencil_ref,
             stencil_func_mask, stencil_fail, stencil_z_fail, stencil_z_pass)))
end

function MeshToonMaterial(color::Color3, emissive::Color3, gradient_steps,
                          gradient_map, map, normal_map, normal_scale,
                          alpha_map, ao_map, light_map, emissive_map,
                          emissive_intensity, ao_map_intensity,
                          light_map_intensity, alpha_test, opacity,
                          transparent::Bool, side::Symbol, depth_test::Bool,
                          depth_write::Bool)
    MeshToonMaterial(color, emissive, gradient_steps, gradient_map, map, normal_map,
                     normal_scale, alpha_map, ao_map, light_map, emissive_map,
                     emissive_intensity, ao_map_intensity, light_map_intensity,
                     alpha_test, opacity, transparent, side, depth_test, depth_write,
                     Plane{Float64}[])
end

function MeshToonMaterial(color::Color3, emissive::Color3, gradient_steps,
                          gradient_map, map, alpha_map, emissive_map,
                          emissive_intensity, alpha_test, opacity,
                          transparent::Bool, side::Symbol, depth_test::Bool,
                          depth_write::Bool, clipping_planes)
    MeshToonMaterial(color, emissive, gradient_steps, gradient_map, map, nothing,
                     1.0, alpha_map, nothing, nothing, emissive_map,
                     emissive_intensity, 1.0, 1.0, alpha_test, opacity,
                     transparent, side, depth_test, depth_write, clipping_planes)
end

function MeshToonMaterial(color::Color3, emissive::Color3, gradient_steps,
                          gradient_map, map, alpha_map, emissive_map,
                          emissive_intensity, alpha_test, opacity,
                          transparent::Bool, side::Symbol, depth_test::Bool,
                          depth_write::Bool)
    MeshToonMaterial(color, emissive, gradient_steps, gradient_map, map, alpha_map,
                     emissive_map, emissive_intensity, alpha_test, opacity, transparent,
                     side, depth_test, depth_write, Plane{Float64}[])
end

function MeshToonMaterial(color::Color3, emissive::Color3, gradient_steps,
                          gradient_map, map, alpha_map, alpha_test, opacity,
                          transparent::Bool, side::Symbol, depth_test::Bool,
                          depth_write::Bool)
    MeshToonMaterial(color, emissive, gradient_steps, gradient_map, map, alpha_map,
                     nothing, 1.0, alpha_test, opacity, transparent, side,
                     depth_test, depth_write)
end

function MeshToonMaterial(color::Color3, emissive::Color3, gradient_steps,
                          gradient_map, opacity, transparent::Bool,
                          side::Symbol, depth_test::Bool, depth_write::Bool)
    MeshToonMaterial(color, emissive, gradient_steps, gradient_map, nothing, nothing,
                     nothing, 1.0, 0.0, opacity, transparent, side, depth_test,
                     depth_write)
end

function MeshToonMaterial(color::Color3, emissive::Color3, gradient_steps,
                          opacity, transparent::Bool, side::Symbol,
                          depth_test::Bool, depth_write::Bool)
    MeshToonMaterial(color, emissive, gradient_steps, nothing, nothing, nothing,
                     nothing, 1.0, 0.0, opacity, transparent, side, depth_test,
                     depth_write)
end

@inline function _validate_material_parameters(material::MeshToonMaterial)
    _validated_material_color(material.color, :color)
    _validated_material_color(material.emissive, :emissive)
    _validated_material_normal_scale(material.normal_scale)
    _validated_material_emissive_intensity(material.emissive_intensity)
    _validated_material_ao_map_intensity(material.ao_map_intensity)
    _validated_material_light_map_intensity(material.light_map_intensity)
    return nothing
end

# ========================== MeshMatcapMaterial ==========================
# Material-capture shading: appearance baked into a sphere image indexed by the
# view-space normal. `matcap` is an optional texture; without one a procedural
# view-facing falloff is used.

struct MeshMatcapMaterial <: AbstractMaterial
    color::Color3{Float64}
    matcap::Any
    map::Any
    normal_map::Any
    normal_scale::_MaterialNormalScale
    alpha_map::Any
    alpha_test::Float64
    wireframe::Bool
    opacity::Float64
    transparent::Bool
    side::Symbol
    depth_test::Bool
    depth_write::Bool
    clipping_planes::Vector{Plane{Float64}}
    blending::MaterialBlending
    state::_MaterialStateRef  # three.js Material base properties (MaterialState)
end

function MeshMatcapMaterial(; color=Color3(1.0,1.0,1.0), matcap=nothing,
                             map=nothing, normal_map=nothing, normal_scale=1.0,
                             alpha_map=nothing, alpha_test=0.0, wireframe=false,
                             opacity=1.0, transparent=false, side=:front,
                             depth_test=true, depth_write=true,
                             clipping_planes=Plane{Float64}[],
        blending=:normal, blend_equation=:add, blend_src=:src_alpha,
        blend_dst=:one_minus_src_alpha, blend_equation_alpha=nothing,
        blend_src_alpha=nothing, blend_dst_alpha=nothing,
        blend_color=Color3(0.0, 0.0, 0.0), blend_alpha=0.0,
        premultiplied_alpha=false,
        name="", visible=true, tone_mapped=true, color_write=true,
        depth_func=:lequal, polygon_offset=false, polygon_offset_factor=0.0,
        polygon_offset_units=0.0, shadow_side=nothing, clip_intersection=false,
        clip_shadows=true, dithering=false, alpha_to_coverage=false,
        stencil_write=false, stencil_write_mask=0xff, stencil_func=:always,
        stencil_ref=0x00, stencil_func_mask=0xff, stencil_fail=:keep,
        stencil_z_fail=:keep, stencil_z_pass=:keep, fog=true)
    MeshMatcapMaterial(_validated_material_color(color, :color), matcap, map, normal_map,
                       _validated_material_normal_scale(normal_scale), alpha_map,
                       _validated_material_alpha_test(alpha_test),
                       wireframe, _validated_material_opacity(opacity), transparent,
                       _validated_material_side(side), depth_test, depth_write,
                       _material_clipping_planes(clipping_planes),
        _material_blending_keywords(blending, blend_equation, blend_src, blend_dst,
            blend_equation_alpha, blend_src_alpha, blend_dst_alpha, blend_color,
            blend_alpha, premultiplied_alpha),
        _material_state_keywords(name, visible, tone_mapped, color_write,
            depth_func, polygon_offset, polygon_offset_factor, polygon_offset_units,
            shadow_side, clip_intersection, clip_shadows, dithering, fog, alpha_to_coverage,
            (stencil_write, stencil_write_mask, stencil_func, stencil_ref,
             stencil_func_mask, stencil_fail, stencil_z_fail, stencil_z_pass)))
end

function MeshMatcapMaterial(color::Color3, matcap, map, normal_map, normal_scale,
                            alpha_map, alpha_test, wireframe::Bool, opacity,
                            transparent::Bool, side::Symbol, depth_test::Bool,
                            depth_write::Bool)
    MeshMatcapMaterial(_validated_material_color(color, :color), matcap, map, normal_map,
                       _validated_material_normal_scale(normal_scale), alpha_map,
                       _validated_material_alpha_test(alpha_test),
                       wireframe, _validated_material_opacity(opacity), transparent,
                       _validated_material_side(side), depth_test, depth_write,
                       Plane{Float64}[])
end

function MeshMatcapMaterial(color::Color3, matcap, opacity, transparent::Bool,
                            side::Symbol, depth_test::Bool, depth_write::Bool,
                            clipping_planes)
    MeshMatcapMaterial(_validated_material_color(color, :color), matcap, nothing, nothing,
                       1.0, nothing, 0.0, false,
                       _validated_material_opacity(opacity), transparent,
                       _validated_material_side(side), depth_test, depth_write,
                       _material_clipping_planes(clipping_planes))
end

MeshMatcapMaterial(args::Vararg{Any,7}) =
    MeshMatcapMaterial(args..., Plane{Float64}[])

MeshMatcapMaterial(args::Vararg{Any,13}) =
    MeshMatcapMaterial(args..., Plane{Float64}[])
MeshMatcapMaterial(args::Vararg{Any,14}) =
    MeshMatcapMaterial(args..., _DEFAULT_MATERIAL_BLENDING)
MeshMatcapMaterial(args::Vararg{Any,15}) =
    MeshMatcapMaterial(args..., _DEFAULT_MATERIAL_STATE)

@inline function _validate_material_parameters(material::MeshMatcapMaterial)
    _validated_material_color(material.color, :color)
    _validated_material_normal_scale(material.normal_scale)
    return nothing
end

# ========================== MeshDepthMaterial ==========================
# Renders normalized camera-space depth. `:basic` displays near → bright;
# packed modes encode depth into color channels for depth-texture style output.

function _depth_packing_symbol(depth_packing)
    (depth_packing === :basic ||
     (depth_packing isa AbstractString && depth_packing == "basic")) &&
        return :basic
    (depth_packing === :rgba ||
     (depth_packing isa AbstractString && depth_packing == "rgba")) &&
        return :rgba
    (depth_packing === :rgb ||
     (depth_packing isa AbstractString && depth_packing == "rgb")) &&
        return :rgb
    (depth_packing === :rg ||
     (depth_packing isa AbstractString && depth_packing == "rg")) &&
        return :rg
    throw(ArgumentError("depth_packing must be one of :basic, :rgba, :rgb, or :rg"))
end

function _validated_depth_material_params(near, far)
    near isa Bool &&
        throw(ArgumentError("MeshDepthMaterial near must be finite and non-negative"))
    far isa Bool &&
        throw(ArgumentError("MeshDepthMaterial far must be finite and greater than near"))
    n = Float64(near)
    fr = Float64(far)
    isfinite(n) && n >= 0.0 ||
        throw(ArgumentError("MeshDepthMaterial near must be finite and non-negative"))
    isfinite(fr) && fr > n ||
        throw(ArgumentError("MeshDepthMaterial far must be finite and greater than near"))
    return n, fr
end

struct MeshDepthMaterial <: AbstractMaterial
    near::Float64
    far::Float64
    depth_packing::Symbol
    map::Any
    alpha_map::Any
    alpha_test::Float64
    wireframe::Bool
    opacity::Float64
    transparent::Bool
    side::Symbol
    depth_test::Bool
    depth_write::Bool
    clipping_planes::Vector{Plane{Float64}}
    blending::MaterialBlending
    state::_MaterialStateRef  # three.js Material base properties (MaterialState)
end

function MeshDepthMaterial(near::Real, far::Real, opacity::Real, transparent::Bool,
                           side::Symbol, depth_test::Bool, depth_write::Bool)
    n, fr = _validated_depth_material_params(near, far)
    MeshDepthMaterial(n, fr, :basic, nothing, nothing, 0.0,
                      false, _validated_material_opacity(opacity), transparent,
                      _validated_material_side(side), depth_test,
                      depth_write, Plane{Float64}[])
end

function MeshDepthMaterial(near::Real, far::Real, depth_packing, opacity::Real,
                           transparent::Bool, side::Symbol, depth_test::Bool,
                           depth_write::Bool)
    n, fr = _validated_depth_material_params(near, far)
    MeshDepthMaterial(n, fr, _depth_packing_symbol(depth_packing),
                      nothing, nothing, 0.0, false,
                      _validated_material_opacity(opacity), transparent,
                      _validated_material_side(side), depth_test, depth_write,
                      Plane{Float64}[])
end

function MeshDepthMaterial(; near=0.1, far=100.0, depth_packing=:basic,
                           map=nothing, alpha_map=nothing, alpha_test=0.0,
                           wireframe=false,
                           opacity=1.0, transparent=false, side=:front,
                           depth_test=true, depth_write=true,
                           clipping_planes=Plane{Float64}[],
        blending=:normal, blend_equation=:add, blend_src=:src_alpha,
        blend_dst=:one_minus_src_alpha, blend_equation_alpha=nothing,
        blend_src_alpha=nothing, blend_dst_alpha=nothing,
        blend_color=Color3(0.0, 0.0, 0.0), blend_alpha=0.0,
        premultiplied_alpha=false,
        name="", visible=true, tone_mapped=true, color_write=true,
        depth_func=:lequal, polygon_offset=false, polygon_offset_factor=0.0,
        polygon_offset_units=0.0, shadow_side=nothing, clip_intersection=false,
        clip_shadows=true, dithering=false, alpha_to_coverage=false,
        stencil_write=false, stencil_write_mask=0xff, stencil_func=:always,
        stencil_ref=0x00, stencil_func_mask=0xff, stencil_fail=:keep,
        stencil_z_fail=:keep, stencil_z_pass=:keep)
    n, fr = _validated_depth_material_params(near, far)
    MeshDepthMaterial(n, fr, _depth_packing_symbol(depth_packing),
                      map, alpha_map, _validated_material_alpha_test(alpha_test), wireframe,
                      _validated_material_opacity(opacity), transparent,
                      _validated_material_side(side),
                      depth_test, depth_write,
                      _material_clipping_planes(clipping_planes),
        _material_blending_keywords(blending, blend_equation, blend_src, blend_dst,
            blend_equation_alpha, blend_src_alpha, blend_dst_alpha, blend_color,
            blend_alpha, premultiplied_alpha),
        _material_state_keywords(name, visible, tone_mapped, color_write,
            depth_func, polygon_offset, polygon_offset_factor, polygon_offset_units,
            shadow_side, clip_intersection, clip_shadows, dithering, false, alpha_to_coverage,
            (stencil_write, stencil_write_mask, stencil_func, stencil_ref,
             stencil_func_mask, stencil_fail, stencil_z_fail, stencil_z_pass)))
end

MeshDepthMaterial(args::Vararg{Any,12}) =
    MeshDepthMaterial(args..., Plane{Float64}[])
MeshDepthMaterial(args::Vararg{Any,13}) =
    MeshDepthMaterial(args..., _DEFAULT_MATERIAL_BLENDING)
MeshDepthMaterial(args::Vararg{Any,14}) =
    MeshDepthMaterial(args..., _NO_FOG_MATERIAL_STATE)

@inline _validate_depth_material(_) = nothing

@inline function _validate_depth_material(material::MeshDepthMaterial)
    _validated_depth_material_params(material.near, material.far)
    return nothing
end

# ========================== ShadowMaterial ==========================

"""
    ShadowMaterial(; color=Color3(0.0, 0.0, 0.0), opacity=1.0, transparent=true,
                   side=:front, depth_test=true, depth_write=true, blending=:normal,
                   ..., name="", visible=true, fog=true, ...)

A transparent shadow receiver (three.js `ShadowMaterial`, src/materials/ShadowMaterial.js):
every fragment has the colour `color` and the alpha `opacity · (1 - shadow)`, where
`shadow` is the product of the shadow visibilities of every shadow-casting
`DirectionalLight`, `SpotLight` and `PointLight` at the fragment (three.js
`getShadowMask`, shadowmask_pars_fragment.glsl.js), so the surface shows only where
shadows fall on it. Lighting, light intensity and the surface orientation do not enter;
`LightShadow.intensity` does, through each visibility. A mesh with
`receive_shadow = false`, and every mesh when shadows are off (`render!(...;
shadows=false)`, the default), has visibility 1 and draws nothing visible.

The defaults are three.js's: black, `transparent = true` (drawn in the blended pass),
`fog = true` (the scene fog mixes into the colour, the alpha is kept). The blend
keywords of [`MaterialBlending`](@ref) and the base-state keywords of
[`MaterialState`](@ref) apply; `dithering` has no effect, as shadow.glsl.js has no
dithering chunk. As in three.js, whose shadow shader includes no clipping chunk,
neither material nor renderer clipping planes clip this material, and it has no map,
alpha test or wireframe. With `transparent = false` (and `:normal` blending) the alpha
is unused and the surface is drawn in `color` like an opaque material.

Every CPU renderer shades it per pixel whatever the mesh's `flat_shading` (the shadow is
evaluated per fragment). `render!`, `render_msaa!` and `save_webgl_html` draw it on a
`Mesh`, `SkinnedMesh` or triangle `InstancedMesh` (instance colours do not apply: the
shader reads no colour attribute); `render_pooled!` and `render_tiled!`, which have no
shadow maps, skip it, as they skip every transparent mesh, and draw it in `color` when it
is opaque. A line, point or sprite object with this material, `soft_render_scene` (which
has no shadow maps) and `save_gltf` (glTF has no shadow-catcher material) raise
`ArgumentError`. A `ShadowMaterial` mesh casts shadows like any other mesh when
`cast_shadow` is set (WebGLShadowMap.js renderObject draws every visible caster).
"""
struct ShadowMaterial <: AbstractMaterial
    color::Color3{Float64}
    opacity::Float64
    transparent::Bool
    side::Symbol
    depth_test::Bool
    depth_write::Bool
    blending::MaterialBlending
    state::_MaterialStateRef  # three.js Material base properties (MaterialState)
end

function ShadowMaterial(; color=Color3(0.0, 0.0, 0.0), opacity=1.0, transparent=true,
                        side=:front, depth_test=true, depth_write=true,
        blending=:normal, blend_equation=:add, blend_src=:src_alpha,
        blend_dst=:one_minus_src_alpha, blend_equation_alpha=nothing,
        blend_src_alpha=nothing, blend_dst_alpha=nothing,
        blend_color=Color3(0.0, 0.0, 0.0), blend_alpha=0.0,
        premultiplied_alpha=false,
        name="", visible=true, tone_mapped=true, color_write=true,
        depth_func=:lequal, polygon_offset=false, polygon_offset_factor=0.0,
        polygon_offset_units=0.0, shadow_side=nothing, clip_intersection=false,
        clip_shadows=true, dithering=false, alpha_to_coverage=false,
        stencil_write=false, stencil_write_mask=0xff, stencil_func=:always,
        stencil_ref=0x00, stencil_func_mask=0xff, stencil_fail=:keep,
        stencil_z_fail=:keep, stencil_z_pass=:keep, fog=true)
    transparent isa Bool || throw(ArgumentError("ShadowMaterial transparent must be a Bool"))
    depth_test isa Bool || throw(ArgumentError("ShadowMaterial depth_test must be a Bool"))
    depth_write isa Bool || throw(ArgumentError("ShadowMaterial depth_write must be a Bool"))
    ShadowMaterial(_validated_material_color(color, :color),
                   _validated_material_opacity(opacity), transparent,
                   _validated_material_side(side), depth_test, depth_write,
        _material_blending_keywords(blending, blend_equation, blend_src, blend_dst,
            blend_equation_alpha, blend_src_alpha, blend_dst_alpha, blend_color,
            blend_alpha, premultiplied_alpha),
        _material_state_keywords(name, visible, tone_mapped, color_write,
            depth_func, polygon_offset, polygon_offset_factor, polygon_offset_units,
            shadow_side, clip_intersection, clip_shadows, dithering, fog, alpha_to_coverage,
            (stencil_write, stencil_write_mask, stencil_func, stencil_ref,
             stencil_func_mask, stencil_fail, stencil_z_fail, stencil_z_pass)))
end

@inline function _validate_material_parameters(material::ShadowMaterial)
    _validated_material_color(material.color, :color)
    return nothing
end

# ========================== MeshDistanceMaterial ==========================

@noinline _throw_distance_material_range() = throw(ArgumentError(
    "MeshDistanceMaterial near_distance and far_distance must be finite reals with near_distance < far_distance"))

function _validated_distance_material_range(near, far)
    (near isa Real && !(near isa Bool) && far isa Real && !(far isa Bool)) ||
        _throw_distance_material_range()
    n = Float64(near)
    f = Float64(far)
    (isfinite(n) && isfinite(f) && n < f) || _throw_distance_material_range()
    return n, f
end

"""
    MeshDistanceMaterial(; reference_position=Vec3(0.0, 0.0, 0.0), near_distance=1.0,
                         far_distance=1000.0, map=nothing, alpha_map=nothing,
                         alpha_test=0.0, displacement_map=nothing,
                         displacement_scale=1.0, displacement_bias=0.0, side=:front,
                         depth_test=true, depth_write=true,
                         clipping_planes=Plane{Float64}[], name="", visible=true, ...)

The material three.js draws point-light shadow maps with (src/materials/MeshDistanceMaterial.js,
ShaderLib distance.glsl.js:32-54): every fragment writes `(d, 0, 0)` with alpha 1, where
`d = clamp((|p - reference_position| - near_distance) / (far_distance - near_distance), 0, 1)`
is the normalised distance of the fragment's world position `p` to the reference position
(world units; `near_distance < far_distance`, both finite). three.js takes the reference
position and the distances from the light whose shadow it renders (WebGLMaterials.js
refreshUniformsDistance: the light's world position and its shadow camera's `near` and
`far`); Diff3D stores them on the material so the material can be drawn in any pass. The
defaults are three.js's uniform defaults (ShaderLib.js: the origin, 1 and 1000).

`map` and `alpha_map` (a [`Texture`](@ref) or `nothing`) only cut the surface: as in
distance.glsl.js, the fragment alpha is `map.a · alpha_map.g` (each factor 1 without its
map) and a fragment whose alpha is below `alpha_test` (in `[0, 1]`) is discarded; the
texture colours never reach the output. `displacement_map` moves each vertex along its
normal by `map.r · displacement_scale + displacement_bias` before the distance is taken
(displacementmap_vertex.glsl.js), as for the other mesh materials, and is rejected on
instanced meshes as they are. Casters with this material cut and displace their shadows
by the same values.

The value is written as is: distance.glsl.js has no tone mapping, colour-space, fog or
dithering chunk, so neither scene fog nor `dithering` affects it (the material has no `fog`).
Material and renderer clipping planes clip it (the shader has the clipping chunks). The
base-state keywords of [`MaterialState`](@ref) apply.

Every CPU renderer evaluates it per pixel whatever the mesh's `flat_shading`. It is drawn on
a `Mesh` or `SkinnedMesh` by `render!`, `render_msaa!`, `render_pooled!`, `render_tiled!`
and `save_webgl_html`, and on a triangle `InstancedMesh` by `render!`, `render_msaa!` and
`save_webgl_html` (instance colours do not apply, as the shader reads no colour).
`render_pooled!` and `render_tiled!`, which shade instanced meshes per face, a line,
point or sprite object with it, `soft_render_scene` (which shades per face) and
`save_gltf` (glTF has no such material) raise `ArgumentError`. A mesh with this material
casts shadows like any other mesh.
"""
struct MeshDistanceMaterial <: AbstractMaterial
    reference_position::Vec3{Float64}
    near_distance::Float64
    far_distance::Float64
    map::Any                  # Texture or nothing (map_fragment: alpha only)
    alpha_map::Any            # Texture or nothing (alphamap_fragment)
    alpha_test::Float64
    displacement_map::Any     # height Texture or nothing (displacementmap_vertex)
    displacement_scale::Float64
    displacement_bias::Float64
    side::Symbol
    depth_test::Bool
    depth_write::Bool
    clipping_planes::Vector{Plane{Float64}}
    state::_MaterialStateRef  # three.js Material base properties (MaterialState)
end

@noinline _throw_distance_material_texture(name::Symbol) = throw(ArgumentError(
    "MeshDistanceMaterial $name must be a Texture or nothing"))

function MeshDistanceMaterial(; reference_position=Vec3(0.0, 0.0, 0.0),
                              near_distance=1.0, far_distance=1000.0, map=nothing,
                              alpha_map=nothing, alpha_test=0.0, displacement_map=nothing,
                              displacement_scale=1.0, displacement_bias=0.0, side=:front,
                              depth_test=true, depth_write=true,
                              clipping_planes=Plane{Float64}[],
        name="", visible=true, tone_mapped=true, color_write=true,
        depth_func=:lequal, polygon_offset=false, polygon_offset_factor=0.0,
        polygon_offset_units=0.0, shadow_side=nothing, clip_intersection=false,
        clip_shadows=true, dithering=false, alpha_to_coverage=false,
        stencil_write=false, stencil_write_mask=0xff, stencil_func=:always,
        stencil_ref=0x00, stencil_func_mask=0xff, stencil_fail=:keep,
        stencil_z_fail=:keep, stencil_z_pass=:keep)
    reference_position isa Vec3 ||
        throw(ArgumentError("MeshDistanceMaterial reference_position must be a Vec3"))
    reference = Vec3{Float64}(reference_position.x, reference_position.y, reference_position.z)
    (isfinite(reference.x) && isfinite(reference.y) && isfinite(reference.z)) ||
        throw(ArgumentError("MeshDistanceMaterial reference_position must be finite"))
    near, far = _validated_distance_material_range(near_distance, far_distance)
    (map === nothing || map isa Texture) || _throw_distance_material_texture(:map)
    (alpha_map === nothing || alpha_map isa Texture) ||
        _throw_distance_material_texture(:alpha_map)
    depth_test isa Bool || throw(ArgumentError("MeshDistanceMaterial depth_test must be a Bool"))
    depth_write isa Bool || throw(ArgumentError("MeshDistanceMaterial depth_write must be a Bool"))
    MeshDistanceMaterial(reference, near, far, map, alpha_map,
                         _validated_material_alpha_test(alpha_test),
                         _validated_displacement_map(displacement_map),
                         _validated_env_scalar(displacement_scale, :displacement_scale),
                         _validated_env_scalar(displacement_bias, :displacement_bias),
                         _validated_material_side(side),
                         depth_test, depth_write, _material_clipping_planes(clipping_planes),
        _material_state_keywords(name, visible, tone_mapped, color_write,
            depth_func, polygon_offset, polygon_offset_factor, polygon_offset_units,
            shadow_side, clip_intersection, clip_shadows, dithering, false, alpha_to_coverage,
            (stencil_write, stencil_write_mask, stencil_func, stencil_ref,
             stencil_func_mask, stencil_fail, stencil_z_fail, stencil_z_pass)))
end

@inline function _validate_material_parameters(material::MeshDistanceMaterial)
    _validated_distance_material_range(material.near_distance, material.far_distance)
    r = material.reference_position
    (isfinite(r.x) && isfinite(r.y) && isfinite(r.z)) ||
        throw(ArgumentError("MeshDistanceMaterial reference_position must be finite"))
    (material.map === nothing || material.map isa Texture) ||
        _throw_distance_material_texture(:map)
    (material.alpha_map === nothing || material.alpha_map isa Texture) ||
        _throw_distance_material_texture(:alpha_map)
    _validated_material_alpha_test(material.alpha_test)
    _validate_displacement_fields(material)
    return nothing
end

# The CPU renderers evaluate ShadowMaterial and MeshDistanceMaterial per
# fragment of a triangle mesh (or triangle InstancedMesh) only.
@noinline _throw_fragment_material_object(material, object) = throw(ArgumentError(
    "$(nameof(typeof(material))) is drawn only on a Mesh, SkinnedMesh or triangle InstancedMesh; got a $(nameof(typeof(object)))"))
@inline _material_shaded_per_fragment(::AbstractMaterial) = false
@inline _material_shaded_per_fragment(::Union{ShadowMaterial,MeshDistanceMaterial}) = true
@inline _fragment_material_drawable(object) =
    object isa Union{Mesh,SkinnedMesh} ||
    (object isa InstancedMesh && object.draw_mode === :triangles)

# ========================== ShaderMaterial ==========================
# GLSL strings are metadata; CPU shading executes `program` when supplied.
# Browser export rejects this material because it cannot execute that callback.

struct ShaderMaterial <: AbstractMaterial
    vertex_shader::String
    fragment_shader::String
    uniforms::Dict{String, Any}
    program::Any   # optional CPU fragment program: (normal, view_dir, position, uniforms) -> Color3
    side::Symbol
    depth_test::Bool
    depth_write::Bool
    state::_MaterialStateRef
end

ShaderMaterial(args::Vararg{Any,7}) = ShaderMaterial(args..., _DEFAULT_MATERIAL_STATE)

function ShaderMaterial(; vertex_shader="", fragment_shader="", uniforms=Dict{String,Any}(),
                         program=nothing, side=:front, depth_test=true, depth_write=true,
                         stencil_write=false, stencil_write_mask=0xff, stencil_func=:always,
                         stencil_ref=0x00, stencil_func_mask=0xff, stencil_fail=:keep,
                         stencil_z_fail=:keep, stencil_z_pass=:keep)
    ShaderMaterial(vertex_shader, fragment_shader, uniforms, program,
        _validated_material_side(side), depth_test, depth_write,
        _material_state_keywords("", true, true, true, :lequal, false, 0.0, 0.0,
            nothing, false, true, false, true, false,
            (stencil_write, stencil_write_mask, stencil_func, stencil_ref,
             stencil_func_mask, stencil_fail, stencil_z_fail, stencil_z_pass)))
end

Base.hasproperty(m::Union{MeshBasicMaterial,SpriteMaterial,MeshLambertMaterial,
                          MeshPhongMaterial,MeshStandardMaterial,MeshNormalMaterial,
                          LineBasicMaterial,LineDashedMaterial,PointsMaterial,
                          MeshPhysicalMaterial,MeshToonMaterial,MeshMatcapMaterial,
                          MeshDepthMaterial,ShaderMaterial,ShadowMaterial,
                          MeshDistanceMaterial},
                 name::Symbol) = _material_field_check(m, name)

# Whether the material's three.js shader includes dithering_fragment: the
# basic (also LineBasicMaterial), lambert, phong, standard/physical, toon and
# matcap shaders do; the dashed-line, points, sprite, normal and depth shaders
# do not (ShaderLib/*.glsl.js), so `dithering` has no effect on those materials.
_material_shader_dithers(::AbstractMaterial) = true
_material_shader_dithers(::Union{LineDashedMaterial,PointsMaterial,SpriteMaterial,
                                 MeshNormalMaterial,MeshDepthMaterial,
                                 ShadowMaterial,MeshDistanceMaterial}) = false
@noinline _material_dithers(m::AbstractMaterial) =
    material_state(m).dithering && _material_shader_dithers(m)
